import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'file_system.dart';
import 'permissions.dart';
import 'sandbox_violation.dart';
import 'tool_boundary.dart';
import 'tools_plugin_surface.dart';
import 'write_directories.dart';

/// Thrown by [SandboxedFileSystem] when an operation is refused. Tools catch
/// this and surface it verbatim via `ToolResult.error`; callers should not
/// need to handle it.
///
/// This is the refusal that reaches the model: [message] is the reason,
/// safe to show the user — it never includes the resolved real path of a
/// sensitive tree, only the path the tool passed in.
export 'sandbox_violation.dart';

/// A [FileSystem] decorator — the **enforcement boundary**.
///
/// No tool declares permissions and no guard sits in the loop: the model is
/// free to try any tool, and the thing that refuses is the filesystem the
/// tool was handed, resolved **per call**. Every read and write goes through
/// here, so one decorator covers every file operation; the refusal comes
/// back to the model as that call's tool result.
///
/// The resource resolver allows workspace reads, requests a human grant for
/// the first workspace write, and checks saved external path grants. The mode
/// selects a human or model reviewer for uncovered external access. Asking is
/// fail-closed. Legacy embedders may still use [decideOperation] and [grants]
/// without the shared [authorization] resolver.
///
/// Structural checks that need no mode and no table are kept verbatim, and
/// they apply to reads too: canonicalization resolves the project root and
/// every target to their real paths (so `../` and symlink escapes are
/// caught), the Tina data tree (`~/.tina/*`) is denied outright, and a
/// broken symlink is rejected because containment cannot be verified.
/// Tools whose walk cannot go through the seam (ls's listing, glob's
/// enumerate, stat) additionally assert their runtime `path` param via
/// [validatePath] in their own `execute()`.
class SandboxedFileSystem implements FileSystem, ToolBoundary, ToolSandboxView {
  FileSystem _inner;
  String _projectRoot;
  String _tinaDir;

  /// The session permission mode. Mutable so a host can flip a live session
  /// between [PermissionMode.approve] and [PermissionMode.auto]; each
  /// call reads whatever is current.
  PermissionMode mode;

  /// Who answers a resource access request. Null means asks deny — fail
  /// closed. The filesystem never blocks on the approver beyond this call.
  Approver? approver;

  /// Shared resolver for every access, including quiet workspace reads.
  Approver? authorization;
  int Function()? policyRevision;

  /// The session's remembered "always" answers, as exact canonical paths. The approver's
  /// [Approval.always] causes a [remember] here; a host may also
  /// pre-seed grants to widen a grant deliberately.
  final FileGrants grants;
  WriteDirectories? writeDirectories;
  bool Function(String)? protectedPath;
  bool Function(String)? readablePath;
  final _readGrants = FileGrants();
  bool readGrantsAllow(String path) => _readGrants.allows(path);

  // Only temporary files created by this sandbox inherit the target grant.
  // This permits atomic replacement without approving unrelated siblings.
  final Map<String, String> _temporaryTargets = {};

  static final Object _workspaceReadOnly = Object();

  /// Speculative batches may read only ordinary workspace files. A path
  /// that changes or resolves outside the workspace fails before any ask.
  Future<T> workspaceReadOnly<T>(Future<T> Function() body) =>
      runZoned(body, zoneValues: {_workspaceReadOnly: this});

  /// Each operation gets a separate zone carrying its exact approved target.
  /// Nested operations can use active enclosing approvals without sharing
  /// their own approvals with sibling operations. Explicit expiry also covers
  /// async work that inherits the zone but outlives the operation.
  static final Object _authorizedOps = Object();

  /// Check the boundary once, without retaining an operation-scoped grant.
  Future<void> authorize(FileOp op, String path) => guard(op, path);

  /// Runs [body] with [op] at the canonical [path] pre-authorized: any
  /// [guard] with the same operation and resolved target inside [body] —
  /// however deeply nested through the seam — is a no-op. Structural checks
  /// still run on every interior guard; only the table/approver step is
  /// skipped, and only for the exact authorized target.
  ///
  /// The target comes from the decision itself: resolving the input again
  /// after approval could silently grant a different symlink target.
  Future<T> authorizeOperation<T>(
      FileOp op, String path, Future<T> Function() body) async {
    final target = await _authorizeTarget(op, path);
    final scope = _AuthorizationScope(
        this, op, target, Zone.current[_authorizedOps] as _AuthorizationScope?);
    try {
      return await runZoned(body, zoneValues: {_authorizedOps: scope});
    } finally {
      scope.active = false;
    }
  }

  Future<String>? _rootFuture;
  Future<String>? _tinaFuture;

  SandboxedFileSystem(
    this._inner, {
    required String workspaceRoot,
    required Directory tinaDir,
    this.mode = PermissionMode.approve,
    this.approver,
    FileGrants? grants,
  })  : _projectRoot = workspaceRoot,
        _tinaDir = tinaDir.path,
        grants = grants ?? FileGrants();

  /// The project root the boundary was built with. Structural checks
  /// ([validatePath], [assertWithinProject]) always use it; the session
  /// table uses it too, and [reRoot] re-points everything at once.
  String get projectRoot => _projectRoot;

  /// Swap the boundary to a different project root at runtime. Structural
  /// root caches are dropped so the next check re-resolves the new root.
  void reRoot(String workspaceRoot) {
    _projectRoot = workspaceRoot;
    _rootFuture = null;
  }

  /// Swap the underlying filesystem at runtime (seam for hosts that resolve
  /// the inner implementation late).
  void reinner(FileSystem inner) {
    _inner = inner;
  }

  /// The Tina data dir this boundary denies. Structural, so also [reRoot]ed
  /// only when a host genuinely moves it (rare); see [reTina].
  String get tinaDirPath => _tinaDir;

  /// Re-point the denied Tina data tree (see [reRoot]).
  void reTina(Directory tinaDir) {
    _tinaDir = tinaDir.path;
    _tinaFuture = null;
  }

  /// Real, symlink-resolved project root. Resolved lazily and cached.
  Future<String> get _realRoot =>
      _rootFuture ??= resolveCanonical(_projectRoot);

  /// Real, symlink-resolved Tina data dir. Resolved lazily and cached; if the
  /// dir doesn't exist yet, the walk-up resolves its existing ancestor (home)
  /// and re-joins the `/.tina` tail, so the tree is denied before it's ever
  /// created.
  Future<String> get _realTina => _tinaFuture ??= resolveCanonical(_tinaDir);

  @override
  Future<bool> fileExists(String path) => _inner.fileExists(path);

  @override
  Future<bool> directoryExists(String path) => _inner.directoryExists(path);

  @override
  Future<List<int>> readFileBytes(String path) async {
    await guard(FileOp.read, path);
    return _inner.readFileBytes(path);
  }

  @override
  Future<String> readFileString(String path) async {
    await guard(FileOp.read, path);
    return _inner.readFileString(path);
  }

  @override
  Future<void> writeFile(String path, String content) async {
    await guard(FileOp.write, path);
    return _inner.writeFile(path, content);
  }

  @override
  Future<void> createDirectory(String path, {bool recursive = false}) async {
    await guard(FileOp.write, path);
    return _inner.createDirectory(path, recursive: recursive);
  }

  @override
  Future<void> rename(String from, String to) async {
    await guard(
        _temporaryTargets.containsKey(await resolveCanonical(from))
            ? FileOp.write
            : FileOp.delete,
        from);
    await guard(FileOp.write, to);
    return _inner.rename(from, to);
  }

  @override
  Future<void> delete(String path) async {
    await guard(
        _temporaryTargets.containsKey(await resolveCanonical(path))
            ? FileOp.write
            : FileOp.delete,
        path);
    try {
      await _inner.delete(path);
    } finally {
      _temporaryTargets.remove(await resolveCanonical(path));
    }
  }

  @override
  Future<String> createTempFile({required String near}) async {
    // The temp lives in the same dir as `near`; guard `near` as a write so a
    // temp can't be staged outside the root / inside tina.
    final approvedTarget = await _authorizeTarget(FileOp.write, near);
    final tmp = await _inner.createTempFile(near: near);
    _temporaryTargets[await resolveCanonical(tmp)] = approvedTarget;
    return tmp;
  }

  /// The one decision point, per call: structural checks first (canonical
  /// resolution, Tina-tree denial, broken symlinks), then the operation ×
  /// mode table ([decideOperation]) with the current [mode]. A granted or
  /// allowed verdict passes; an ask goes to the [approver] — no approver, or a
  /// refusal, throws [SandboxViolation] whose message is the reason the
  /// model will read.
  ///
  /// Re-entrance within one authorized tool operation ([authorizeOperation])
  /// skips only the table/approver step for the authorized target; structural
  /// checks always run.
  Future<void> guard(FileOp op, String path) async {
    await _authorizeTarget(op, path);
  }

  Future<String> _authorizeTarget(FileOp op, String path) async {
    final target = await resolveCanonical(path);
    await assertOutsideTina(target);
    final approvedTarget = _temporaryTargets[target] ?? target;
    await assertOutsideTina(approvedTarget);
    if (identical(Zone.current[_workspaceReadOnly], this)) {
      if (op != FileOp.read)
        throw SandboxViolation('Batch reads cannot write files');
      await assertWithinProject(approvedTarget);
    }
    final authorized = Zone.current[_authorizedOps] as _AuthorizationScope?;
    if (authorized?.allows(this, op, approvedTarget) == true) {
      return approvedTarget;
    }
    if (authorization == null &&
        op == FileOp.write &&
        mode != PermissionMode.readOnly &&
        writeDirectories?.allows(approvedTarget) == true) {
      return approvedTarget;
    }
    final request = (op: op, path: approvedTarget);
    final decision = authorization != null
        ? (verdict: ToolVerdict.ask, reason: 'Access to $approvedTarget')
        : op == FileOp.read &&
                mode != PermissionMode.yolo &&
                readablePath?.call(approvedTarget) == false &&
                !_readGrants.allows(approvedTarget)
            ? (
                verdict: ToolVerdict.ask,
                reason:
                    'allow read outside the sandbox (${p.basename(approvedTarget)})?'
              )
            : decideOperation(
                request,
                mode,
                projectRoot: await _realRoot,
                grants: grants,
              );
    switch (decision.verdict) {
      case ToolVerdict.allow:
        return approvedTarget;
      case ToolVerdict.deny:
        throw SandboxViolation(decision.reason);
      case ToolVerdict.ask:
        final approver = authorization ?? this.approver;
        if (approver == null) {
          throw SandboxViolation('${decision.reason} — denied: no approver '
              'is wired to approve it');
        }
        final approval = await approver(request, decision.reason);
        if (approval != Approval.no &&
            (await resolveCanonical(path) != target)) {
          throw SandboxViolation(
              'Path changed while awaiting approval: ${p.basename(path)}');
        }
        switch (approval) {
          case Approval.yes:
            return approvedTarget;
          case Approval.always:
            (op == FileOp.read ? _readGrants : grants)
                .rememberExact(approvedTarget);
            return approvedTarget;
          case Approval.no:
            throw SandboxViolation('${decision.reason} — denied by the user');
        }
    }
  }

  /// Both structural checks, in order: must be within the project root AND
  /// must not land in the Tina tree. Either throws [SandboxViolation].
  ///
  /// The containment check for tools whose walk the seam can't cover (ls's
  /// listing, glob's enumerate, stat): those tools call this in their
  /// `Tool.execute` with the same [SandboxedFileSystem] they were handed.
  /// It is the pre-table part of [guard] — mode-free and ask-free by
  /// design, so a host using it directly keeps the old containment
  /// semantics exactly.
  Future<void> validatePath(String path) async {
    final target = await resolveCanonical(path);
    await assertWithinProject(target);
    await assertOutsideTina(target);
  }

  /// Rejects any real path not equal-to/under the real project root. Resolves
  /// the root lazily; a path that resolves outside it (via `../` or a symlink
  /// escape) throws.
  Future<void> assertWithinProject(String target) async {
    final root = await _realRoot;
    if (!_isUnder(target, root)) {
      throw SandboxViolation(
          'Path escapes the project root: ${p.basename(target)}');
    }
  }

  /// Rejects any real path under the real Tina data dir. A symlinked
  /// `~/.tina` is still protected because both sides are canonicalized.
  Future<void> assertOutsideTina(String target) async {
    if (protectedPath?.call(target) == true) {
      throw SandboxViolation(
          'Access to protected credential/config path is blocked: ${p.basename(target)}');
    }
    final tina = await _realTina;
    if (_isUnder(target, tina)) {
      throw SandboxViolation(
          'Access to the Tina data tree is blocked: ${p.basename(target)}');
    }
  }
}

/// True when [child] is [parent] or lies under it, using normalized paths with
/// a trailing separator so `/foo` is not falsely "under" `/fo`.
bool _isUnder(String child, String parent) {
  final c = _withTrailing(p.normalize(child));
  final par = _withTrailing(p.normalize(parent));
  return c == par || c.startsWith(par);
}

String _withTrailing(String path) => path.endsWith('/') ? path : '$path/';

/// Resolve [path] to its real, absolute form with every symlink expanded — the
/// canonical path used for containment checks. Relative paths resolve against
/// the current directory.
///
/// For a path whose final components don't exist yet (a write target), we walk
/// up to the deepest existing ancestor, resolve *that*, and re-join the
/// non-existent tail — so `project/newdir/file` validates against the real
/// `project` root without throwing on the missing leaf. A valid symlink is
/// resolved to its target; a **broken** symlink throws [SandboxViolation] (no
/// resolvable target → containment can't be verified, so it's rejected).
Future<String> resolveCanonical(String path) async {
  final absolute = p.normalize(
    p.isAbsolute(path) ? path : p.join(Directory.current.path, path),
  );

  switch (FileSystemEntity.typeSync(absolute, followLinks: false)) {
    case FileSystemEntityType.link:
      // Symlink — valid or broken. resolveSymbolicLinks follows to the target;
      // throws FileSystemException if the link is broken.
      try {
        return await File(absolute).resolveSymbolicLinks();
      } on FileSystemException {
        throw SandboxViolation(
            'Broken symlink cannot be verified: ${p.basename(path)}');
      }
    case FileSystemEntityType.notFound:
      // Non-existent, non-link: walk up to the deepest existing ancestor,
      // resolve it, and re-join the missing tail.
      var cursor = absolute;
      while (FileSystemEntity.typeSync(cursor, followLinks: true) ==
          FileSystemEntityType.notFound) {
        final parent = p.dirname(cursor);
        if (parent == cursor) break; // filesystem root
        cursor = parent;
      }
      final realAncestor = await _resolveExisting(cursor);
      if (cursor.length == absolute.length) return realAncestor;
      return realAncestor + absolute.substring(cursor.length);
    default:
      // Existing file or directory: resolve directly.
      return _resolveExisting(absolute);
  }
}

/// Resolve an existing file or directory to its real path, dispatching on type
/// so we call the right `resolveSymbolicLinks`. Returns the path unchanged if
/// it somehow doesn't exist (shouldn't happen given the caller's guard).
Future<String> _resolveExisting(String path) async {
  // Resolve the REAL type (following links) so a symlinked ancestor is
  // resolved to its target, not returned unresolved.
  switch (FileSystemEntity.typeSync(path, followLinks: true)) {
    case FileSystemEntityType.directory:
      return Directory(path).resolveSymbolicLinks();
    case FileSystemEntityType.file:
      return File(path).resolveSymbolicLinks();
    default:
      // Broken link or raced-away path: containment can't be verified.
      throw SandboxViolation(
          'Broken or missing path cannot be verified: ${p.basename(path)}');
  }
}

/// An approval belongs to this boundary and this invocation, including when
/// another filesystem is called from the same zone or async work escapes it.
final class _AuthorizationScope {
  _AuthorizationScope(this.boundary, this.op, this.target, this.parent)
      : revision = boundary.policyRevision?.call(),
        newParents =
            op == FileOp.write ? _missingParents(target) : const <String>{};
  final Set<String> newParents;
  static Set<String> _missingParents(String target) {
    final paths = <String>{};
    var parent = p.dirname(target);
    while (!Directory(parent).existsSync()) {
      paths.add(parent);
      final next = p.dirname(parent);
      if (next == parent) break;
      parent = next;
    }
    return paths;
  }

  final int? revision;

  final SandboxedFileSystem boundary;
  final FileOp op;
  final String target;
  final _AuthorizationScope? parent;
  bool active = true;

  bool allows(SandboxedFileSystem boundary, FileOp op, String target) {
    var matches = false;
    for (_AuthorizationScope? scope = this;
        scope != null;
        scope = scope.parent) {
      // A nested operation cannot extend the lifetime of an inherited grant.
      if (!scope.active ||
          scope.revision != scope.boundary.policyRevision?.call()) return false;
      if (identical(scope.boundary, boundary) &&
          (scope.op == op || scope.op == FileOp.write && op == FileOp.read) &&
          (scope.target == target || scope.newParents.contains(target)))
        matches = true;
    }
    return matches;
  }
}
