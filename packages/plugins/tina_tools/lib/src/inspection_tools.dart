import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:tina_core/tina_core.dart';

import 'binary_kind.dart';
import 'bash_tool.dart' show isExecutableFile;
import 'file_system.dart';
import 'glob.dart';
import 'os_sandbox_runner.dart';
import 'process_runner.dart';
import 'process_tool_base.dart';
import 'sandboxed_file_system.dart';
import 'sandbox_home.dart';
import 'tool_descriptions.dart';
import 'tool_file_system.dart';
import 'tool_input.dart';

// Prefer the system Git for built-in inspections. It is a certified reader
// on hosts that ship it, even if a custom PATH Git is unusable in confinement.
String get _inspectionGit =>
    isExecutableFile('/usr/bin/git') ? '/usr/bin/git' : 'git';

/// The local search tool avoids a subprocess and repeated authorization for
/// every workspace text search. Git's enumeration honors ignore rules when
/// available. A filesystem walk is the fallback for non-Git workspaces.
final class SearchTool extends ProcessToolBase {
  SearchTool(
      {required this.sandbox,
      required this.runner,
      required this.workspaceRoot})
      : _routes = ToolFileSystem.of(sandbox, workspaceRoot: workspaceRoot);

  final SandboxedFileSystem sandbox;
  @override
  final ProcessRunner runner;
  final String workspaceRoot;
  final ToolFileSystem _routes;

  @override
  ToolSchema get schema => const ToolSchema(
          name: 'search',
          describe: describeSearch,
          description:
              'Search source text by literal string or regular expression. '
              'Returns file paths and line numbers with bounded context. Honors '
              'Git ignore rules when available, skips hidden/build dirs and binaries; '
              'use path and glob to narrow the search.',
          inputSchema: {
            'type': 'object',
            'properties': {
              'query': {'type': 'string'},
              'path': {'type': 'string'},
              'glob': {
                'type': 'string',
                'description': 'File pattern, e.g. **/*.dart'
              },
              'regex': {'type': 'boolean'},
              'case_sensitive': {'type': 'boolean'},
              'context': {'type': 'integer', 'minimum': 0, 'maximum': 5},
              'max_results': {'type': 'integer', 'minimum': 1, 'maximum': 200},
            },
            'required': ['query'],
          });

  @override
  Future<ToolResult> execute(Map<String, dynamic> input,
      {ProcessControl? control}) async {
    _RegexWorker? worker;
    try {
      final query = requiredString(input, 'query');
      final requestedRoot =
          _routes.resolve(optionalString(input, 'path') ?? workspaceRoot);
      final pattern = optionalString(input, 'glob');
      final limit = optionalInt(input, 'max_results') ?? 50;
      final context = optionalInt(input, 'context') ?? 0;
      if (query.length > 1000 ||
          limit < 1 ||
          limit > 200 ||
          context < 0 ||
          context > 5) {
        return ToolResult.error(
            'Search query or result/context limit is out of range');
      }
      final caseSensitive = optionalBool(input, 'case_sensitive') ?? true;
      final requestedRegex = input['regex'] == true;
      final regex = requestedRegex
          ? RegExp(query, caseSensitive: caseSensitive)
          : !caseSensitive
              ? RegExp(RegExp.escape(query), caseSensitive: false)
              : null;
      final refusal = await _routes.guard(FileOp.read, requestedRoot);
      if (refusal != null) return refusal;
      final root = canonicalSandboxPath(requestedRoot);
      final workspace = canonicalSandboxPath(workspaceRoot);
      final isFile = await sandbox.fileExists(root);
      if (!isFile && !await sandbox.directoryExists(root)) {
        return ToolResult.error('Search path does not exist: $root');
      }
      final files = isFile ? [p.basename(root)] : await _files(root, control);
      if (requestedRegex)
        worker = await _RegexWorker.start(query, caseSensitive);
      final output = StringBuffer();
      var matches = 0;
      var skipped = 0;
      for (final relative in files) {
        if (control?.isCancelled?.call() == true)
          return ToolResult.error('Search cancelled');
        if (!isFile &&
            relative
                .split('/')
                .any((part) => part.startsWith('.') || skipDirs.contains(part)))
          continue;
        if (pattern != null &&
            !fileGlobMatch(pattern, relative) &&
            !fileGlobMatch(pattern, p.basename(relative))) continue;
        final file = isFile ? root : p.join(root, relative);
        // Git can list tracked symlinks. Match the filesystem walk's rule
        // and never follow one (including intermediate path components).
        List<int> bytes;
        try {
          if (canonicalSandboxPath(file) != p.normalize(file)) continue;
          final content =
              await sandbox.authorizeOperation(FileOp.read, file, () async {
            if (!await sandbox.fileExists(file) ||
                await File(file).length() > 1024 * 1024) return null;
            return sandbox.readFileBytes(file);
          });
          if (content == null) {
            skipped++;
            continue;
          }
          bytes = content;
        } on SandboxViolation {
          skipped++;
          continue;
        } on ToolFsException {
          skipped++;
          continue;
        } on FileSystemException {
          skipped++;
          continue;
        }
        if (binaryKind(bytes) != null || bytes.take(512).contains(0)) continue;
        final lines = const LineSplitter()
            .convert(utf8.decode(bytes, allowMalformed: true));
        final found = worker != null
            ? await worker.find(lines, limit - matches, control?.whenCancelled)
            : _localMatches(lines, query, regex, limit - matches);
        for (final (index, position) in found) {
          for (var row = (index - context).clamp(0, lines.length);
              row <= (index + context).clamp(0, lines.length - 1);
              row++) {
            final text = lines[row];
            final start = row == index && position > 240 ? position - 240 : 0;
            final end = (start + 500).clamp(start, text.length);
            final preview =
                '${start > 0 ? '…' : ''}${text.substring(start, end)}${end < text.length ? '… (long line)' : ''}';
            output.writeln(
                '${p.relative(file, from: workspace)}:${row + 1}:${row == index ? ' ' : '- '}$preview');
          }
          matches++;
          if (matches >= limit || output.length >= 22000) {
            return ToolResult(
                '${boundedOutput(output.toString(), 24000)}\nSearch limit reached; narrow path/glob or query.');
          }
        }
      }
      if (skipped > 0)
        output.writeln(
            '($skipped files skipped: inaccessible, missing or larger than 1 MB)');
      return ToolResult(
          matches == 0 ? '(no matches)\n$output' : output.toString());
    } on ToolValidationException catch (error) {
      return ToolResult.error(error.message);
    } on FormatException catch (error) {
      return ToolResult.error(error.message);
    } on FileSystemException catch (error) {
      return ToolResult.error(error.message);
    } on TimeoutException {
      return ToolResult.error(
          'Regular expression timed out; use a narrower or simpler pattern.');
    } finally {
      await worker?.close();
    }
  }

  Future<List<String>> _files(String root, ProcessControl? control) async {
    // Only ask Git to enumerate the workspace, where the read operation has
    // already been authorized; external roots use the file boundary below.
    final workspace = canonicalSandboxPath(workspaceRoot);
    if (p.equals(root, workspace) || p.isWithin(workspace, root)) {
      final result = await runner.run((
        command: _inspectionGit,
        arguments: [
          'ls-files',
          '-z',
          '--cached',
          '--others',
          '--exclude-standard',
          '--',
          '.'
        ],
        workingDirectory: root,
        environment: null,
        stdin: null,
        timeout: const Duration(seconds: 10)
      ),
          control: ProcessControl(
              readOnlyRequested: true,
              isCancelled: control?.isCancelled,
              whenCancelled: control?.whenCancelled));
      if (result is CommandCompleted && result.exitCode == 0) {
        if (result.stdout.startsWith('[earlier output truncated]')) {
          throw const FormatException(
              'Git file enumeration was too large; narrow the search path.');
        }
        return result.stdout
            .split('\u0000')
            .where((file) =>
                file.isNotEmpty &&
                !p.isAbsolute(file) &&
                !file.split('/').contains('..'))
            .toSet()
            .toList()
          ..sort();
      }
    }
    return walkFiles(root)..sort();
  }
}

List<(int, int)> _localMatches(
    List<String> lines, String query, RegExp? regex, int limit) {
  final matches = <(int, int)>[];
  for (var index = 0; index < lines.length && matches.length < limit; index++) {
    final position = regex != null
        ? regex.firstMatch(lines[index])?.start ?? -1
        : lines[index].indexOf(query);
    if (position >= 0) matches.add((index, position));
  }
  return matches;
}

/// Dart's regular expressions can take exponential time. Execute arbitrary
/// patterns off the agent's isolate and terminate a stalled matcher. The
/// worker receives only text already read through the file sandbox.
final class _RegexWorker {
  _RegexWorker(this.isolate, this.port, this.replies, this.requests);
  final Isolate isolate;
  final ReceivePort port;
  final StreamIterator<dynamic> replies;
  final SendPort requests;

  static Future<_RegexWorker> start(String pattern, bool caseSensitive) async {
    final port = ReceivePort();
    final replies = StreamIterator(port);
    Isolate? isolate;
    try {
      isolate =
          await Isolate.spawn(_run, (port.sendPort, pattern, caseSensitive));
      final ready =
          await replies.moveNext().timeout(const Duration(seconds: 2));
      if (!ready || replies.current is! SendPort)
        throw const FormatException('Regular expression worker unavailable');
      return _RegexWorker(isolate, port, replies, replies.current as SendPort);
    } catch (_) {
      isolate?.kill(priority: Isolate.immediate);
      port.close();
      unawaited(replies.cancel());
      rethrow;
    }
  }

  static void _run((SendPort, String, bool) init) {
    final regex = RegExp(init.$2, caseSensitive: init.$3);
    final requests = ReceivePort();
    init.$1.send(requests.sendPort);
    requests.listen((message) {
      final (List<String> lines, int limit) = message as (List<String>, int);
      init.$1.send(_localMatches(lines, '', regex, limit));
    });
  }

  Future<List<(int, int)>> find(
      List<String> lines, int limit, Future<void>? cancelled) async {
    requests.send((lines, limit));
    final ready = await Future.any<bool>([
      replies.moveNext(),
      if (cancelled != null) cancelled.then((_) => false)
    ]).timeout(const Duration(seconds: 2));
    if (!ready) throw const FormatException('Search cancelled');
    return (replies.current as List).cast<(int, int)>();
  }

  Future<void> close() async {
    isolate.kill(priority: Isolate.immediate);
    port.close();
    await replies.cancel();
  }
}

/// Git inspection commands use the same sandboxed runner as exec.
final class GitInspectionTool extends ProcessToolBase {
  GitInspectionTool(
      {required this.runner,
      required this.workspaceRoot,
      required this.snapshot});
  @override
  final ProcessRunner runner;
  final String workspaceRoot;
  final bool snapshot;

  @override
  ToolSchema get schema => snapshot
      ? const ToolSchema(
          name: 'git_snapshot',
          description:
              'Inspect the current branch, upstream divergence, dirty files and recent commits in one call.',
          inputSchema: {
              'type': 'object',
              'properties': {
                'working_directory': {'type': 'string'}
              }
            })
      : const ToolSchema(
          name: 'git_search',
          description:
              'Search a Git revision for literal text or read a file at that revision. Specify exactly one of query or filePath.',
          inputSchema: {
              'type': 'object',
              'properties': {
                'ref': {'type': 'string'},
                'query': {'type': 'string'},
                'filePath': {'type': 'string'},
                'path': {'type': 'string'},
                'working_directory': {'type': 'string'},
                'max_output_chars': {
                  'type': 'integer',
                  'minimum': 1000,
                  'maximum': 64000
                },
              },
              'required': ['ref'],
            });

  @override
  Future<ToolResult> execute(Map<String, dynamic> input,
      {ProcessControl? control}) async {
    try {
      final cwd = processWorkingDirectory(input, workspaceRoot);
      Future<ToolResult> git(List<String> args) => runRequest(
          (
            command: _inspectionGit,
            arguments: args,
            workingDirectory: cwd,
            environment: null,
            stdin: null,
            timeout: const Duration(seconds: 30),
          ),
          control: control,
          input: {
            'access': 'read-only',
            if (input.containsKey('max_output_chars'))
              'max_output_chars': input['max_output_chars']
          });
      if (snapshot) {
        final status = await git(['status', '--porcelain=v2', '--branch']);
        if (status.isError) return status;
        final log = await git(['log', '--oneline', '-8']);
        return ToolResult(
            boundedOutput(
                'Git status\n${status.content}\nRecent commits\n${log.content}',
                defaultOutputChars),
            isError: log.isError);
      }
      final ref = requiredString(input, 'ref');
      final file = optionalString(input, 'filePath');
      final query = optionalString(input, 'query');
      if (ref.startsWith('-') ||
          ref.contains(':') ||
          (file == null) == (query == null)) {
        return ToolResult.error(
            'Specify a revision and exactly one of filePath or query');
      }
      if (file != null) return await git(['show', '$ref:$file']);
      final path = optionalString(input, 'path');
      // `--` always: without it, a ref that happens to name a tracked
      // file (a branch called `readme`) makes git treat it as a path and
      // grep the working tree instead of the revision.
      final result = await git([
        'grep',
        '-n',
        '-F',
        '-e',
        query!,
        ref,
        '--',
        if (path != null) path
      ]);
      return result.content == 'exit code: 1'
          ? const ToolResult('(no matches in revision)')
          : result;
    } on ToolValidationException catch (error) {
      return ToolResult.error(error.message);
    }
  }
}

final class CheckEnvironmentTool extends ProcessToolBase {
  CheckEnvironmentTool(this.plan, this.describe,
      {required this.runner, this.hints});
  @override
  final ProcessRunner runner;
  final Map<String, String> Function()? hints;
  final SandboxPlan plan;
  final String Function() describe;
  @override
  ToolSchema get schema => const ToolSchema(
          name: 'check_environment',
          description:
              'Inspect configured toolchain paths and sandbox capabilities. Shows host-discovered executables and whether their paths are readable in the sandbox. Set versions to run approved read-only --version probes for the named programs.',
          inputSchema: {
            'type': 'object',
            'properties': {
              'versions': {'type': 'boolean'},
              'programs': {
                'type': 'array',
                'items': {'type': 'string'},
                'maxItems': 20
              }
            }
          });
  @override
  Future<ToolResult> execute(Map<String, dynamic> input,
      {ProcessControl? control}) async {
    final programs = input['programs'] ??
        [
          'git',
          'rg',
          'dart',
          'flutter',
          'cmake',
          'ninja',
          'python3',
          'node',
          'gh',
          'emcc'
        ];
    if (programs is! List ||
        programs.length > 20 ||
        programs
            .any((x) => x is! String || !RegExp(r'^[\w.+-]+$').hasMatch(x))) {
      return ToolResult.error(
          'programs must contain up to 20 executable names');
    }
    final out = StringBuffer('${describe()}\nPATH: ${plan.searchPath}\n');
    for (final program in programs.cast<String>()) {
      String? executable;
      for (final directory in plan.searchPath.split(':')) {
        final candidate = File(p.join(directory, program));
        try {
          final stat = candidate.statSync();
          if (stat.type == FileSystemEntityType.file && stat.mode & 0x49 != 0) {
            executable = candidate.resolveSymbolicLinksSync();
            break;
          }
        } on FileSystemException {
          continue;
        }
      }
      out.writeln(
          '$program: ${executable == null ? 'not on PATH' : '$executable (sandbox path ${plan.canRead(executable) ? 'readable' : 'requires access'})'}');
      if (input['versions'] == true && executable != null) {
        if (control?.isCancelled?.call() == true) break;
        final result = await runRequest(
            (
              command: executable,
              arguments: ['--version'],
              workingDirectory: plan.workspaceRoot,
              environment: null,
              stdin: null,
              timeout: const Duration(seconds: 10)
            ),
            control: control,
            input: const {'access': 'read-only', 'max_output_chars': 1000});
        out.writeln(boundedOutput(result.content, 500));
      }
    }
    out.writeln(
        'Configured environment names: ${plan.readEnvironment?.call().keys.join(', ') ?? ''}');
    final previous = hints?.call() ?? const <String, String>{};
    if (previous.isNotEmpty) {
      out.writeln('Previously successful toolchain paths:');
      for (final entry in previous.entries) {
        out.writeln('${entry.key}=${entry.value}');
      }
    }
    return ToolResult(out.toString());
  }
}
