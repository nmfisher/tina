import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import 'release_checker.dart';

final _log = Logger('tina.self_update');

/// How an [installRelease] attempt ended. Callers map these to user-facing
/// messages; [success] means the new bundle is live.
enum UpdateResult {
  /// New bundle swapped into place — the user should restart tina.
  success,

  /// No asset matches this platform (or the running binary isn't a bundle
  /// install) — point the user at the Releases page.
  unsupported,

  /// We know there's an update but can't replace the installation (not a
  /// bundle install, unwritable location) — print manual instructions.
  manualRequired,

  /// The update failed. [UpdateError.message] carries the reason and, if
  /// restoring the previous installation also failed, its backup path.
  failed,
}

/// The failure detail accompanying [UpdateResult.failed].
class UpdateError implements Exception {
  UpdateError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// The release asset target slug for the running platform, matching
/// tool/build_bundle.sh's matrix — or null where tina doesn't ship bundles.
///
/// `Platform.version` embeds the host ABI the running SDK was built for
/// (e.g. `3.9.0 (...) on "linux_x64"`) — the same answer dart:ffi's `Abi`
/// gave, without importing a library that does not exist under wasm (where
/// the self-update flow cannot run anyway; unknown shapes answer null).
String? targetForCurrentPlatform() {
  final host = RegExp(r'on "(\w+)"').firstMatch(Platform.version)?.group(1);
  switch (host) {
    case 'macos_arm64':
      return 'macos-arm64';
    case 'linux_x64':
      return 'linux-x64';
    case 'linux_arm64':
      return 'linux-arm64';
    default:
      return null;
  }
}

/// Marker file present in a bundle root the updater may replace. A purely
/// structural `<root>/bin/tina` walk can land on a shared prefix like
/// `~/.local`; before the marker existed, an update renamed the whole
/// directory aside and the next launch swept it away — destroying everything
/// else installed there (v0.7.1, 2026-09-20). The marker plus the contents
/// check in [isOwnedBundleRoot] make a swap possible only into a directory
/// that exists exclusively for tina.
const bundleMarkerName = '.tina-bundle';

final _tinaLibEntry = RegExp(
    r'^lib(tina|notcurses)|^libdart[a-zA-Z0-9_.-]*\.so$|^libsqlite3\.(so|dylib)$');

/// Whether [root] is a directory the updater owns outright: it carries
/// [bundleMarkerName], holds `bin/tina`, and contains nothing beyond tina's
/// own files — `bin/` with only `tina` in it, `lib/` with only tina,
/// notcurses, SQLite and Dart's AOT snapshot libraries, and dotfiles.
/// Anything else (a shared prefix like
/// `~/.local`, foreign tools in `bin/`, a legacy unmarked install) fails
/// this check and must never be renamed, replaced, or deleted by the
/// updater.
bool isOwnedBundleRoot(String root) {
  FileSystemEntityType type(String path) =>
      FileSystemEntity.typeSync(path, followLinks: false);
  try {
    if (type(root) != FileSystemEntityType.directory ||
        type(p.join(root, 'bin', 'tina')) != FileSystemEntityType.file ||
        type(p.join(root, bundleMarkerName)) != FileSystemEntityType.file) {
      return false;
    }
    for (final entry in Directory(root).listSync(followLinks: false)) {
      switch (p.basename(entry.path)) {
        case 'bin':
          if (entry is! Directory ||
              entry
                  .listSync(followLinks: false)
                  .any((e) => e is! File || p.basename(e.path) != 'tina')) {
            return false;
          }
        case 'lib':
          if (entry is! Directory ||
              entry.listSync(followLinks: false).any(
                    (e) =>
                        e is! File ||
                        !_tinaLibEntry.hasMatch(p.basename(e.path)),
                  )) {
            return false;
          }
        default:
          if (entry is! File || !p.basename(entry.path).startsWith('.'))
            return false;
      }
    }
  } on FileSystemException {
    return false;
  }
  return true;
}

/// The structural bundle-root candidate for the running process
/// (`<root>/bin/tina` shape), without the ownership check —
/// [installRelease] layers ownership on top so an unowned candidate gets a
/// distinct, actionable refusal instead of a generic manualRequired.
String? bundleRootCandidateForCurrentProcess({String? resolvedExecutable}) {
  String exe;
  try {
    // The installed launcher lives in a shared bin directory. Resolve it to
    // the private bundle before deriving the root or checking ownership.
    exe = File(resolvedExecutable ?? Platform.resolvedExecutable)
        .resolveSymbolicLinksSync();
  } on FileSystemException {
    // A still-running process can retry an update after the live bundle
    // has been moved aside. A missing path is only a candidate if the
    // updater's owned backup is present.
    exe = File(resolvedExecutable ?? Platform.resolvedExecutable).absolute.path;
    final root = p.dirname(p.dirname(exe));
    if (!isOwnedBundleRoot('$root.old')) return null;
  }
  if (p.basename(exe) != 'tina') return null;
  final binDir = p.dirname(exe);
  if (p.basename(binDir) != 'bin') return null;
  return p.dirname(binDir);
}

/// The bundle root the updater may replace: the running binary's
/// `<…>/bin/tina` layout — but only when that root is exclusively tina's
/// ([isOwnedBundleRoot]). Null when the layout doesn't look like an
/// extracted release bundle at all (e.g. `dart run`, where
/// resolvedExecutable is the VM), or when the candidate root is shared with
/// other tools' files.
String? bundleRootForCurrentProcess({String? resolvedExecutable}) {
  final candidate = bundleRootCandidateForCurrentProcess(
    resolvedExecutable: resolvedExecutable,
  );
  if (candidate == null || !isOwnedBundleRoot(candidate)) return null;
  return candidate;
}

/// Downloads and installs [release] over the running installation: thin
/// compose of [prepareUpdate] + [PreparedUpdate.install] for callers that
/// want one shot with no prompt in between.
Future<UpdateResult> installRelease(
  ReleaseInfo release, {
  required void Function(String line) notice,
  http.Client? client,
  String? bundleRootOverride,
  String? workDirOverride,
  Future<File> Function()? archiveSupplier,
}) async {
  final prepared = await prepareUpdate(
    release,
    notice: notice,
    client: client,
    bundleRootOverride: bundleRootOverride,
    workDirOverride: workDirOverride,
    archiveSupplier: archiveSupplier,
  );
  return switch (prepared) {
    UpdatePrepareUnsupported() => UpdateResult.unsupported,
    UpdatePrepareManualRequired() => UpdateResult.manualRequired,
    UpdatePrepareFailure() => UpdateResult.failed,
    UpdatePrepareReady ready => _installAndDiscard(ready.update, notice),
  };
}

Future<UpdateResult> _installAndDiscard(
    PreparedUpdate update, void Function(String) notice) async {
  try {
    return await update.install(notice: notice);
  } finally {
    update.discard();
  }
}

/// How a [prepareUpdate] attempt ended. Only [UpdatePrepareReady] carries
/// something forward; the others logged their reason via `notice` already.
sealed class UpdatePrepareOutcome {
  const UpdatePrepareOutcome();
}

/// Download/verify/extract failed midway; nothing changed on disk.
class UpdatePrepareFailure extends UpdatePrepareOutcome {
  const UpdatePrepareFailure();
}

/// No asset matches this platform — point the user at the Releases page.
class UpdatePrepareUnsupported extends UpdatePrepareOutcome {
  const UpdatePrepareUnsupported();
}

/// Can't replace the installation (not a bundle install, unwritable or
/// unowned location) — the caller prints manual instructions.
class UpdatePrepareManualRequired extends UpdatePrepareOutcome {
  const UpdatePrepareManualRequired();
}

/// Ready to swap: the archive downloaded, checksum-verified, extracted, and
/// ownership-checked.
class UpdatePrepareReady extends UpdatePrepareOutcome {
  const UpdatePrepareReady(this.update);
  final PreparedUpdate update;
}

/// A downloaded, verified, extracted-but-not-installed update. `/update`
/// reaches this state before prompting, so a declined confirm costs nothing
/// and an accepted one starts at the swap.
class PreparedUpdate {
  PreparedUpdate._({
    required this.tag,
    required this.bundle,
    required this.bundleRoot,
    required this.workDir,
  });

  /// The release this update came from (e.g. `v0.8.18`).
  final String tag;

  /// The extracted new bundle (marker written, ownership-checked).
  final Directory bundle;

  /// The installation root this update would replace.
  final String bundleRoot;

  /// Scratch dir holding [bundle]; swept by [install]/[discard].
  final Directory workDir;

  /// Swap the new bundle into place over [bundleRoot] (old renamed to
  /// `<root>.old`, removed on a later launch). A failed swap is noticed
  /// and returns [UpdateResult.failed] after attempting rollback.
  Future<UpdateResult> install({
    required void Function(String line) notice,
  }) async {
    try {
      return await _swapBundle(bundle, Directory(bundleRoot), notice);
    } on UpdateError catch (e) {
      notice('update failed: ${e.message}');
      return UpdateResult.failed;
    } catch (e) {
      _log.fine('update failed', e);
      notice('update failed: $e');
      return UpdateResult.failed;
    }
  }

  /// Drop the update without touching the installation.
  void discard() {
    try {
      if (workDir.existsSync()) workDir.deleteSync(recursive: true);
    } catch (_) {}
  }
}

/// Downloads, verifies, and extracts [release] — everything up to (but not
/// including) the bundle swap.
///
/// Sequence: pick the platform asset → download to [workDir] (a temp scratch
/// dir) → verify the `*.sha256` asset when one exists → extract with system
/// `tar` → ownership-check the extracted bundle. [notice] receives progress
/// lines for the chat stream.
///
/// The [bundleRootOverride] / [workDirOverride] / [archiveSupplier] seams
/// exist for tests; production calls take the defaults.
Future<UpdatePrepareOutcome> prepareUpdate(
  ReleaseInfo release, {
  required void Function(String line) notice,
  http.Client? client,
  String? bundleRootOverride,
  String? workDirOverride,
  Future<File> Function()? archiveSupplier,
}) async {
  if (!RegExp(r'^v?[0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?$')
      .hasMatch(release.tag)) {
    notice('update failed: invalid release tag');
    return const UpdatePrepareFailure();
  }
  final target = targetForCurrentPlatform();
  final assetName =
      target == null ? null : 'tina-${release.tag}-$target.tar.gz';
  final assetUrl = assetName == null ? null : release.assetUrls[assetName];
  if (target == null || assetUrl == null) {
    return const UpdatePrepareUnsupported();
  }

  final candidate =
      bundleRootOverride ?? bundleRootCandidateForCurrentProcess();
  if (candidate == null) return const UpdatePrepareManualRequired();
  final bundleRoot = Directory(candidate).absolute.path;
  final initialRoot = Directory(bundleRoot);
  if (_isMissing(bundleRoot) && isOwnedBundleRoot('$bundleRoot.old')) {
    try {
      _withUpdateLock(initialRoot, () => _restoreMissingBundle(initialRoot));
    } catch (error) {
      notice('update failed: $error');
      return const UpdatePrepareFailure();
    }
  }
  if (!isOwnedBundleRoot(bundleRoot)) {
    notice(
      '$candidate is not an exclusively-tina directory (missing '
      '$bundleMarkerName, or it holds files that aren\'t tina\'s) — the '
      'updater will not replace it. Re-run the latest install.sh to migrate '
      'tina to a private bundle and enable /update.',
    );
    return const UpdatePrepareManualRequired();
  }
  final ownsClient = client == null;
  final http_ = client ?? http.Client();
  Directory? scratch;
  var ready = false;
  try {
    // 1. Download (or let the test supplier provide) the archive.
    final workDir = workDirOverride == null
        ? await initialRoot.parent.createTemp('.tina-update-')
        : await Directory(workDirOverride).create(recursive: true);
    scratch = workDir;
    final archive = await (archiveSupplier ??
        () async {
          notice('downloading $assetName…');
          final resp = await http_
              .get(Uri.parse(assetUrl))
              .timeout(const Duration(minutes: 3));
          if (resp.statusCode != 200) {
            throw UpdateError('download failed: HTTP ${resp.statusCode}');
          }
          final f = File(p.join(workDir.path, assetName));
          await f.writeAsBytes(resp.bodyBytes);
          return f;
        })();

    // A release without a verifiable checksum must use manual installation.
    final checksumUrl = release.assetUrls['$assetName.sha256'];
    if (checksumUrl == null)
      throw UpdateError('missing checksum for $assetName');
    notice('verifying checksum…');
    final response = await http_
        .get(Uri.parse(checksumUrl))
        .timeout(const Duration(seconds: 30));
    if (response.statusCode != 200)
      throw UpdateError(
          'checksum download failed: HTTP ${response.statusCode}');
    final expected = RegExp(r'^[0-9a-fA-F]{64}(?:\s|$)')
        .firstMatch(response.body.trim())
        ?.group(0)
        ?.trim()
        .toLowerCase();
    final actual = await _sha256(archive);
    if (expected == null || actual == null || expected != actual)
      throw UpdateError('checksum mismatch for $assetName');
    await _validateArchive(archive);

    // 3. Extract. The tarball contains a top-level `bundle/` dir.
    final extracted = Directory(p.join(workDir.path, 'x'));
    await extracted.create(recursive: true);
    final tar = await Process.run('tar', [
      'xzf',
      archive.absolute.path,
      '-C',
      extracted.path,
    ]);
    if (tar.exitCode != 0) {
      throw UpdateError('extraction failed: ${tar.stderr}');
    }
    final newBundle = Directory(p.join(extracted.path, 'bundle'));
    if (!File(p.join(newBundle.path, 'bin', 'tina')).existsSync()) {
      throw UpdateError('archive layout unexpected: no bundle/bin/tina');
    }
    final marker = File(p.join(newBundle.path, bundleMarkerName));
    if (FileSystemEntity.isLinkSync(marker.path)) {
      throw UpdateError('archive layout unexpected: linked bundle marker');
    }
    marker.writeAsStringSync('tina bundle root\n');
    if (!isOwnedBundleRoot(newBundle.path)) {
      throw UpdateError('archive is not an exclusively-tina bundle');
    }

    // 4. Ready: everything is verified; the caller decides whether to swap.
    ready = true;
    return UpdatePrepareReady(
      PreparedUpdate._(
        tag: release.tag,
        bundle: newBundle,
        bundleRoot: bundleRoot,
        workDir: workDir,
      ),
    );
  } on UpdateError catch (e) {
    notice('update failed: ${e.message}');
    return const UpdatePrepareFailure();
  } catch (e) {
    _log.fine('update failed', e);
    notice('update failed: $e');
    return const UpdatePrepareFailure();
  } finally {
    if (ownsClient) http_.close();
    if (!ready && scratch != null && scratch.existsSync()) {
      try {
        scratch.deleteSync(recursive: true);
      } catch (_) {}
    }
  }
}

// Check names AND types before tar can write anything. A bundle has a flat,
// closed layout; links, devices, duplicate names and traversal are refused.
Future<void> _validateArchive(File archive) async {
  final names = await Process.run('tar', ['tzf', archive.absolute.path]);
  final types = await Process.run('tar', ['tvzf', archive.absolute.path]);
  if (names.exitCode != 0 || types.exitCode != 0)
    throw UpdateError('cannot read archive');
  final entries = (names.stdout as String).trim().split('\n');
  final details = (types.stdout as String).trim().split('\n');
  final allowed = RegExp(
      r'^bundle(?:/|/bin/?|/lib/?|/bin/tina|/\.[a-zA-Z0-9_-]+|/lib/lib(?:tina|notcurses)[a-zA-Z0-9_.-]*|/lib/libdart[a-zA-Z0-9_.-]*\.so|/lib/libsqlite3\.(?:so|dylib))$');
  final seen = <String>{};
  if (entries.length != details.length || !entries.contains('bundle/bin/tina'))
    throw UpdateError('archive layout unexpected');
  for (var i = 0; i < entries.length; i++) {
    final name = entries[i];
    final normalized =
        name.endsWith('/') ? name.substring(0, name.length - 1) : name;
    final directory = normalized == 'bundle' ||
        normalized == 'bundle/bin' ||
        normalized == 'bundle/lib';
    if (!allowed.hasMatch(name) ||
        !seen.add(normalized) ||
        !details[i].startsWith(directory ? 'd' : '-')) {
      throw UpdateError('archive contains an unsafe path or entry type');
    }
  }
}

Future<UpdateResult> _swapBundle(
  Directory newBundle,
  Directory bundleRoot,
  void Function(String) notice,
) async {
  _withUpdateLock(bundleRoot, () {
    _restoreMissingBundle(bundleRoot);
    if (!isOwnedBundleRoot(bundleRoot.path)) {
      throw UpdateError('${bundleRoot.path} is not an exclusively-tina bundle');
    }
    if (!isOwnedBundleRoot(newBundle.path)) {
      throw UpdateError('the staged update bundle is missing or invalid');
    }
    final old = Directory('${bundleRoot.path}.old');
    try {
      if (!_isMissing(old.path)) {
        if (!isOwnedBundleRoot(old.path)) {
          throw UpdateError(
              'a foreign ${old.path} exists; refusing to delete it — remove '
              'it by hand, then update again');
        }
        old.deleteSync(recursive: true);
      }
      bundleRoot.renameSync(old.path);
    } on FileSystemException catch (error) {
      throw UpdateError('cannot move the current installation aside: $error');
    }
    try {
      newBundle.renameSync(bundleRoot.path);
    } on FileSystemException catch (installError) {
      try {
        if (!_isMissing(bundleRoot.path)) {
          throw UpdateError('the installation path is occupied');
        }
        _restoreMissingBundle(bundleRoot);
      } catch (rollbackError) {
        throw UpdateError(
          'install failed: $installError. Restoring the previous installation '
          'also failed: $rollbackError. Backup path: ${old.path}',
        );
      }
      throw UpdateError('install failed; previous installation restored: $installError');
    }
  });
  notice(
    'installed ${p.basename(bundleRoot.path)} update — '
    'restart tina to finish',
  );
  return UpdateResult.success;
}

bool _isMissing(String path) =>
    FileSystemEntity.typeSync(path, followLinks: false) ==
    FileSystemEntityType.notFound;

void _restoreMissingBundle(Directory root) {
  if (!_isMissing(root.path)) return;
  final backup = Directory('${root.path}.old');
  if (!isOwnedBundleRoot(backup.path)) {
    throw UpdateError('no recoverable backup at ${backup.path}');
  }
  try {
    backup.renameSync(root.path);
  } on FileSystemException catch (error) {
    throw UpdateError('cannot restore ${backup.path} to ${root.path}: $error');
  }
}

void _withUpdateLock(Directory root, void Function() action) {
  final lock = File('${root.path}.update-lock');
  final type = FileSystemEntity.typeSync(lock.path, followLinks: false);
  if (type != FileSystemEntityType.notFound &&
      type != FileSystemEntityType.file) {
    throw UpdateError('invalid update lock at ${lock.path}');
  }
  // Keep the lock outside either bundle and keep the inode between updates.
  final handle = lock.openSync(mode: FileMode.append);
  try {
    try {
      handle.lockSync(FileLock.exclusive);
    } on FileSystemException {
      throw UpdateError('cannot lock ${lock.path}; another update may be running');
    }
    action();
  } finally {
    handle.closeSync();
  }
}

/// SHA-256 via the system hasher (`shasum` on macOS, `sha256sum` on Linux) —
/// avoids a crypto dependency for one digest. Null when no hasher is available.
Future<String?> _sha256(File f) async {
  for (final cmd in const [
    ('shasum', ['-a', '256']),
    ('sha256sum', <String>[]),
  ]) {
    ProcessResult r;
    try {
      r = await Process.run(cmd.$1, [...cmd.$2, f.absolute.path]);
    } on ProcessException {
      continue;
    }
    if (r.exitCode == 0) {
      final hex = RegExp(
        r'^[0-9a-fA-F]{64}',
      ).firstMatch((r.stdout as String).trim())?.group(0);
      if (hex != null) return hex.toLowerCase();
    }
  }
  return null;
}

/// Best-effort removal of a `<bundle>.old` left by a previous update. Called
/// on startup, a launch after the swap (the old bundle is only safe to delete
/// once no process is running from it — which a fresh launch guarantees for
/// the updater's process, and close enough for stragglers given it's
/// best-effort).
void cleanupStaleOldBundle({String? bundleRootOverride}) {
  try {
    final root = bundleRootOverride ?? bundleRootForCurrentProcess();
    if (root == null) return;
    final old = Directory('$root.old');
    if (!isOwnedBundleRoot(root) || !old.existsSync()) return;
    // Sweep only what an earlier tina update left behind. A `<root>.old`
    // created by anything else — another tool's backup convention, a user's
    // own mv — is never ours to delete.
    if (!isOwnedBundleRoot(old.path)) {
      _log.fine('leaving ${old.path} alone: not a tina bundle');
      return;
    }
    _withUpdateLock(Directory(root), () {
      if (isOwnedBundleRoot(root) && isOwnedBundleRoot(old.path)) {
        old.deleteSync(recursive: true);
      }
    });
  } catch (e) {
    _log.fine('stale .old bundle cleanup failed', e);
  }
}
