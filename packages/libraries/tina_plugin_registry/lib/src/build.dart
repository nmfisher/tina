/// Local plugin builds: compile a Dart-authored plugin source directory
/// with the local Dart SDK's wasm-component pipeline, then install the
/// artifact into the existing plugin cache with a LOCAL origin marker.
///
/// The toolchain-present path (owner decision): no in-binary compiler,
/// no registry round-trip. A locally-built artifact skips REGISTRY
/// signature verification — its trust is the user's explicit consent,
/// keyed by artifact hash ([LocalPluginConsent]; re-prompt on hash
/// change) — while the capability/policy gate is unchanged: the same
/// parsed-entry vocabulary and consent flow as registry installs.
///
/// Pure seams for tests: [PluginCompiler] is injectable and the
/// toolchain locator returns null instead of spawning anything.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;

import 'build_flow.dart';
import 'host_abi_none.dart' if (dart.library.ffi) 'host_abi_ffi.dart';
import 'plugin_cache.dart';

/// What one compiler invocation produced.
final class PluginCompileOutcome {
  const PluginCompileOutcome({
    required this.exitCode,
    this.stdout = '',
    this.stderr = '',
    this.outputBytes,
  });

  final int exitCode;
  final String stdout;
  final String stderr;

  /// The artifact bytes when the compiler reports success and the
  /// output file exists; null otherwise.
  final List<int>? outputBytes;
}

/// One compilation: [source] directory in, component bytes out at
/// [output]. A missing toolchain or a failing compile throws
/// [PluginBuildException] with a clean, user-facing message.
typedef PluginCompiler = Future<PluginCompileOutcome> Function(
    Directory source, File output);

/// Locates the `dart` executable on `PATH`. Returns null when absent —
/// the caller turns that into a [PluginBuildException] naming the fix.
String? locateDart({Map<String, String>? environment}) {
  final path = (environment ?? Platform.environment)['PATH'] ?? '';
  for (final dir in path.split(Platform.isWindows ? ';' : ':')) {
    if (dir.isEmpty) continue;
    for (final name in const ['dart', 'dart.exe']) {
      final candidate = File('$dir${Platform.pathSeparator}$name');
      if (candidate.existsSync()) return candidate.path;
    }
  }
  return null;
}

/// The wasm.dart checkout root: `TINA_WASM_DART_HOME`, else `~/wasm.dart`.
/// The tool packages (wasm_tools, wasm_components) are pinned there — the
/// same sources the host compile service runs.
String? locateWasmHome({Map<String, String>? environment}) {
  final env = environment ?? Platform.environment;
  final override = env['TINA_WASM_DART_HOME'];
  if (override != null && override.trim().isNotEmpty) {
    return override.trim();
  }
  final home = env['HOME'] ?? env['USERPROFILE'];
  if (home == null || home.isEmpty) return null;
  final candidate = '$home${Platform.pathSeparator}wasm.dart';
  return Directory(candidate).existsSync() ? candidate : null;
}

/// The default compiler: the host compile service's pipeline, driven as
/// local subprocesses with the SAME trusted tool entries the host uses —
/// `wasm_tools witgen` (bindgen over the plugin's WIT), dart2wasm directly
/// (compiler.dart's flag set), `wasm_tools componentize` (hook-free
/// assembly + embedder-ABI stamp). This is NOT the chain reimplemented in
/// Dart app code: every transform runs inside the wasm_tools tool, and
/// plugin-supplied hook code never executes (that hole is why the host
/// service exists).
///
/// A package with portable hooks in `lib/component.dart` uses the same
/// component compiler as the bundled release. Explicit WIT programs supply
/// `pubspec.yaml`, `bin/<entry>.dart`, `wit/plugin.wit` (world
/// plugin-component by default), and optionally a world name in `wit/world`.
PluginCompiler trustedWasmCompiler({
  String? dartExecutable,
  String? wasmHome,
  Map<String, String>? environment,
}) {
  return (source, output) async {
    final dart = dartExecutable ?? locateDart(environment: environment);
    if (dart == null) {
      throw const PluginBuildException(
          'no Dart SDK found on PATH — plugins build needs the dart '
          'executable to compile a wasm component; install the Dart SDK '
          '(https://dart.dev/get-dart) or add it to PATH');
    }
    final home = wasmHome ?? locateWasmHome(environment: environment);
    if (home == null) {
      throw const PluginBuildException(
          'no wasm.dart checkout found — the plugin pipeline needs '
          'pkg/wasm_tools (set TINA_WASM_DART_HOME to the checkout)');
    }
    if (_hasPortableEntry(source)) {
      final host = (environment ?? Platform.environment)['TINA_WASM_HOST'];
      return _compilePortable(source, output, dart, home,
          host == null || host.isEmpty ? 'tina-wasm-host' : host);
    }
    final entry = _entryPoint(source);
    if (entry == null) {
      throw PluginBuildException(
          'no plugin entry point in ${source.path}: expected '
          'lib/component.dart or bin/<name>.dart');
    }
    final wit = File('${source.path}${Platform.pathSeparator}wit'
        '${Platform.pathSeparator}plugin.wit');
    if (!wit.existsSync()) {
      throw PluginBuildException(
          'no WIT contract in ${source.path}: the component pipeline '
          'compiles against wit/plugin.wit (world plugin-component)');
    }
    final work = Directory.systemTemp.createTempSync('tina-plugin-build-');
    try {
      Future<ProcessResult> runTool(String step, List<String> arguments) async {
        final result =
            await Process.run(dart, arguments, workingDirectory: work.path);
        if (result.exitCode != 0) {
          throw PluginBuildException(
              'plugin compilation failed at $step (exit ${result.exitCode})',
              stderr: result.stderr is String
                  ? result.stderr as String
                  : result.stderr.toString());
        }
        return result;
      }

      // The guest package builds in its OWN scratch copy: pub get +
      // generated bindings never touch the source dir.
      await _copyDir(source, work);
      final selection = File.fromUri(work.uri.resolve('wit/world'));
      final world = selection.existsSync()
          ? selection.readAsStringSync().trim()
          : 'plugin-component';
      if (world != 'plugin-component' && world != 'input-inspector-component') {
        throw PluginBuildException('Unsupported plugin world "$world"');
      }
      File('${work.path}${Platform.pathSeparator}pubspec_overrides.yaml')
          .writeAsStringSync('dependency_overrides:\n'
              '  wasm_components:\n'
              '    path: $home${Platform.pathSeparator}pkg'
              '${Platform.pathSeparator}wasm_components\n'
              '  wasm_tools:\n'
              '    path: $home${Platform.pathSeparator}pkg'
              '${Platform.pathSeparator}wasm_tools\n');
      final packageConfig = '${work.path}${Platform.pathSeparator}.dart_tool'
          '${Platform.pathSeparator}package_config.json';
      await runTool(
        'pub get',
        ['pub', 'get', '--offline'],
      );
      // The precompiled-bindgen branch serves wit_bindgen_dart through
      // native assets; write a fresh manifest (the checkout's own can
      // point into a cleaned dartdev temp dir) — the same workaround the
      // host service applies.
      final nativeAssets = File(
          '${work.path}${Platform.pathSeparator}.dart_tool'
          '${Platform.pathSeparator}native_assets.yaml');
      await nativeAssets.parent.create(recursive: true);
      nativeAssets.writeAsStringSync(_nativeAssetsManifest(wasmHome: home));
      await runTool('witgen', [
        '--packages=$packageConfig',
        'run',
        '$home${Platform.pathSeparator}pkg${Platform.pathSeparator}'
            'wasm_tools${Platform.pathSeparator}bin'
            '${Platform.pathSeparator}wasm_tools.dart',
        'witgen',
        '--input',
        '${work.path}${Platform.pathSeparator}wit'
            '${Platform.pathSeparator}plugin.wit',
        '--output',
        '${work.path}${Platform.pathSeparator}generated',
        '--world',
        world,
      ]);
      final generated =
          Directory('${work.path}${Platform.pathSeparator}generated');
      final abiJson = generated
          .listSync()
          .whereType<File>()
          .where((file) => file.path.endsWith('.json'))
          .toList();
      if (abiJson.length != 1) {
        throw PluginBuildException(
            'witgen produced ${abiJson.length} ABI files; expected exactly '
            'one');
      }
      final libDir = Directory(
          '${work.path}${Platform.pathSeparator}lib${Platform.pathSeparator}'
          'src${Platform.pathSeparator}generated');
      libDir.createSync(recursive: true);
      for (final file in generated.listSync().whereType<File>()) {
        if (file.path.endsWith('.dart')) {
          file.copySync('${libDir.path}${Platform.pathSeparator}'
              '${file.uri.pathSegments.last}');
        }
      }

      // dart2wasm, directly — compiler.dart's exact flags; the
      // intermediate module is named app.dart2.wasm so the
      // sourceMappingURL section matches the host service's output.
      final binDir = File(dart).parent.path;
      // libraries.json lives at the SDK ROOT (bin/'s parent): a standard
      // SDK layout is <sdk>/bin/dart beside <sdk>/lib/libraries.json —
      // there is no bin/lib.
      final sdkRoot = File(binDir).parent.path;
      // The STAGED entry compiles (the copy under work/): the package
      // config, generated bindings and base URI are all work/-relative —
      // aiming dart2wasm at the source dir's entry would resolve imports
      // against a foreign package layout.
      final stagedEntry = _entryPoint(work);
      if (stagedEntry == null) {
        throw PluginBuildException(
            'the staged plugin lost its entry point: bin/<name>.dart was '
            'not preserved into the build scratch dir');
      }
      final coreModule = '${work.path}${Platform.pathSeparator}app.dart2.wasm';
      // Uri.directory already yields the trailing-slash file URI the
      // embedder reads as Uri.base.
      final binUri = Uri.directory(stagedEntry.parent.path).toString();
      final dart2wasm = await Process.run(
        File('$binDir${Platform.pathSeparator}dartaotruntime').existsSync()
            ? '$binDir${Platform.pathSeparator}dartaotruntime'
            : dart,
        [
          '$binDir${Platform.pathSeparator}snapshots'
              '${Platform.pathSeparator}dart2wasm_product.snapshot',
          '--libraries-spec',
          '$sdkRoot${Platform.pathSeparator}lib'
              '${Platform.pathSeparator}libraries.json',
          '--packages',
          packageConfig,
          '--standalone',
          '--enable-experimental-wasm-interop',
          '--no-minify',
          '--no-strip-wasm',
          '-O0',
          '-Ddart.wasm.baseUri=$binUri',
          '-Ddart.wasm.isWindows=${Platform.isWindows}',
          stagedEntry.path,
          coreModule,
          '--recorded-uses',
          '${work.path}${Platform.pathSeparator}recorded_uses.json',
        ],
        workingDirectory: work.path,
      );
      if (dart2wasm.exitCode != 0) {
        throw PluginBuildException(
            'plugin compilation failed at dart2wasm '
            '(exit ${dart2wasm.exitCode})',
            stderr: dart2wasm.stderr is String
                ? dart2wasm.stderr as String
                : dart2wasm.stderr.toString());
      }
      await runTool('componentize', [
        '--packages=$packageConfig',
        'run',
        '$home${Platform.pathSeparator}pkg${Platform.pathSeparator}'
            'wasm_tools${Platform.pathSeparator}bin'
            '${Platform.pathSeparator}wasm_tools.dart',
        'componentize',
        '--module',
        coreModule,
        '--abi',
        abiJson.single.path,
        '--runtime-helpers',
        '$home${Platform.pathSeparator}pkg${Platform.pathSeparator}'
            'wasm_tools${Platform.pathSeparator}assets'
            '${Platform.pathSeparator}runtime_helpers.wasm',
        '--output',
        output.path,
      ]);
      final bytes = output.existsSync() && output.lengthSync() > 0
          ? output.readAsBytesSync()
          : null;
      return PluginCompileOutcome(
        exitCode: 0,
        stdout: 'witgen + dart2wasm + componentize ok',
        stderr: '',
        outputBytes: bytes,
      );
    } finally {
      work.deleteSync(recursive: true);
    }
  };
}

bool _hasPortableEntry(Directory source) =>
    File.fromUri(source.uri.resolve('lib/component.dart')).existsSync() &&
    !File.fromUri(source.uri.resolve('wit/plugin.wit')).existsSync();

Future<PluginCompileOutcome> _compilePortable(Directory source, File output,
    String dart, String wasmHome, String host) async {
  final scratch = await Directory.systemTemp.createTemp('tina-component-');
  try {
    // Platform.resolvedExecutable also handles SDK launchers such as Flutter's.
    final probe = File.fromUri(scratch.uri.resolve('sdk.dart'));
    await probe.writeAsString("import 'dart:io';\n"
        "void main() => stdout.write(File(Platform.resolvedExecutable).parent.parent.path);");
    final sdk = await Process.run(dart, [probe.path]);
    if (sdk.exitCode != 0) {
      throw PluginBuildException('could not locate the Dart SDK',
          stderr: sdk.stderr.toString());
    }
    final result = File.fromUri(scratch.uri.resolve('result.json'));
    final run = await Process.run(host, [
      '--internal-compile',
      '--dart-sdk', sdk.stdout.toString().trim(),
      '--wasm-home', wasmHome,
      '--source', source.absolute.path,
      '--output', output.absolute.path,
      '--work-root', scratch.path,
      '--result', result.path,
    ]);
    if (run.exitCode != 0 || !await result.exists()) {
      throw PluginBuildException('component compiler failed (exit ${run.exitCode})',
          stderr: run.stderr.toString());
    }
    final report = jsonDecode(await result.readAsString()) as Map;
    if (report['ok'] != true) {
      throw PluginBuildException("plugin compilation failed at ${report['step']}",
          stderr: report['detail'].toString());
    }
    return PluginCompileOutcome(exitCode: 0, outputBytes: await output.readAsBytes());
  } on ProcessException catch (error) {
    throw PluginBuildException('could not run ${error.executable}: ${error.message}');
  } finally {
    await scratch.delete(recursive: true);
  }
}

Future<void> _copyDir(Directory from, Directory to) async {
  await to.create(recursive: true);
  await for (final entry in from.list()) {
    // Symlinks are refused, not followed: a guest package could point one
    // at an arbitrary host path and launder its contents into the build
    // inputs. Same rule as the host compile service's copy_dir (log and
    // skip) — and necessary because Dart's list() TYPES follow links, so
    // without this check a symlinked directory would recurse into its
    // target and a symlinked file would copy through.
    if (FileSystemEntity.isLinkSync(entry.path)) {
      stderr.writeln('plugin build: refusing symlink ${entry.path}');
      continue;
    }
    final target = '${to.path}${Platform.pathSeparator}'
        '${entry.uri.pathSegments.where((s) => s.isNotEmpty).last}';
    if (entry is Directory) {
      await _copyDir(entry, Directory(target));
    } else if (entry is File) {
      await entry.copy(target);
    }
  }
}

File? _entryPoint(Directory source) {
  final bin = Directory('${source.path}${Platform.pathSeparator}bin');
  if (!bin.existsSync()) return null;
  final main = File('${bin.path}${Platform.pathSeparator}main.dart');
  if (main.existsSync()) return main;
  final names = bin.listSync().whereType<File>().toList()..sort();
  for (final file in names) {
    if (file.path.endsWith('.dart')) return file;
  }
  return null;
}

/// A successful local build moved to `build_flow.dart`: the shared,
/// `dart:io`-free record both build surfaces report.

/// Builds and installs local plugin artifacts into the [cache].
final class PluginBuildService {
  PluginBuildService({
    required this.cache,
    PluginCompiler? compiler,
    DateTime Function()? now,
  })  : _compiler = compiler,
        _now = now ?? DateTime.now;

  final PluginCache cache;
  final PluginCompiler? _compiler;
  final DateTime Function() _now;

  /// Builds and installs an artifact for callers that already have consent.
  Future<LocalPluginBuild> build(Directory source, String name) async {
    final result = await prepare(source, name);
    await result.install!();
    return result;
  }

  /// Compiles [source] without touching the cache. The caller installs it
  /// after checking consent for the resulting hash.
  Future<LocalPluginBuild> prepare(Directory source, String name) async {
    if (!source.existsSync()) {
      throw PluginBuildException(
          'plugin source directory not found: ${source.path}');
    }
    final compiler = _compiler;
    if (compiler == null) {
      throw const PluginBuildException(
          'no compiler configured for plugin builds in this composition');
    }
    if (!_hasPortableEntry(source) && _entryPoint(source) == null) {
      throw PluginBuildException(
          'no plugin entry point in ${source.path}: expected '
          'lib/component.dart or bin/<name>.dart');
    }
    final staging = Directory.systemTemp.createTempSync('tina-plugin-build-');
    try {
      final output =
          File('${staging.path}${Platform.pathSeparator}component.wasm');
      final outcome = await compiler(source, output);
      final bytes = outcome.outputBytes;
      if (outcome.exitCode != 0 || bytes == null || bytes.isEmpty) {
        throw PluginBuildException(
            'plugin compilation failed (exit ${outcome.exitCode})',
            stderr: outcome.stderr);
      }
      final hash = crypto.sha256.convert(bytes).toString();
      final version = 'local-${hash.substring(0, 12)}';
      final builtAt = _now().toUtc();
      return LocalPluginBuild(
        name: name,
        version: version,
        hash: hash,
        componentPath: cache.componentFile(name, version).path,
        builtAt: builtAt,
        install: () => cache.install(
          name: name,
          version: version,
          componentBytes: bytes,
          grants: const [],
          deniedIds: const [],
          origin: 'local',
          artifactHash: hash,
          builtAt: builtAt,
        ),
      );
    } finally {
      staging.deleteSync(recursive: true);
    }
  }
}

/// Local-trust consent, keyed by artifact hash: consent once per build,
/// re-prompt on hash change. Persisted as a small JSON list under the
/// plugin cache root, so it survives sessions. The [LocalConsentBook]
/// interface (in `build_flow.dart`) is what the shared flow codes
/// against; this file-backed book is the native implementation.
final class LocalPluginConsent implements LocalConsentBook {
  LocalPluginConsent({required this.file});

  /// `<cache root>/local-consent.json`.
  final File file;

  Set<String>? _cache;

  /// Whether this artifact hash still needs an explicit consent.
  bool needsConsent(String hash) {
    _read();
    return !_cache!.contains(hash);
  }

  /// Records the consent for [hash] (durable, best-effort write).
  void remember(String hash) {
    _read();
    if (!_cache!.add(hash)) return;
    try {
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(
          jsonEncode({'consented': _cache!.toList()..sort()}),
          flush: true);
    } on Object {
      // A consent book that cannot persist re-prompts next session —
      // the safe direction; never blocks the session.
    }
  }

  void _read() {
    if (_cache != null) return;
    final stored = <String>{};
    try {
      if (file.existsSync()) {
        final decoded = jsonDecode(file.readAsStringSync());
        if (decoded is Map && decoded['consented'] is List) {
          stored.addAll((decoded['consented'] as List).whereType<String>());
        }
      }
    } on Object {
      // A damaged book reads as empty: re-prompt (safe direction).
    }
    _cache = stored;
  }
}


/// The native-assets manifest mapping witgen's bindgen asset to the
/// precompiled library for THIS host (linux .so, macOS .dylib). [wasmHome]
/// is the ALREADY-RESOLVED checkout — the wasmHome/environment parameters
/// of [trustedWasmCompiler] — never a fresh lookup against the raw
/// process environment, which ignored the injected seam and broke
/// TINA_WASM_DART_HOME overrides for the manifest alone.
String _nativeAssetsManifest({required String wasmHome}) {
  final bindgenName = hostBindgenLibraryName();
  final bindgenPath = _bindgenPath(bindgenName, wasmHome: wasmHome);
  return '{"format-version": [1, 0, 0], "native-assets": {'
      '"${hostNativeAssetsPlatformKey()}": '
      '{"package:wasm_tools/src/wit_gen/native.dart": '
      '["absolute", "$bindgenPath"]}}}';
}

String _bindgenPath(String fileName, {required String wasmHome}) {
  return '$wasmHome${Platform.pathSeparator}pkg'
      '${Platform.pathSeparator}wasm_tools'
      '${Platform.pathSeparator}lib${Platform.pathSeparator}src'
      '${Platform.pathSeparator}wit_gen${Platform.pathSeparator}precompiled'
      '${Platform.pathSeparator}$fileName';
}
