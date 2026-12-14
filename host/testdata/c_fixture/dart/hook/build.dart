import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';

/// Builds `../fixture.c` into a native shared library and declares it as
/// the code asset backing `src/c_fixture_native.dart` — the same
/// `@DefaultAsset` + `@Native` loading style dart_notcurses uses (no
/// `DynamicLibrary.open`, no path logic).
///
/// `fixture.c` and `fixture.h` are registered as the hook's dependencies:
/// the hook caches its output, so without them a source edit alone leaves
/// the cached library stale — `dart test` would keep exercising the old
/// C. With them, editing either file re-runs the hook (and a `#error` in
/// the header fails the build instead of being ignored).
void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) return;

    final packageRoot = input.packageRoot;
    final fixtureDir = File.fromUri(packageRoot).parent.uri;
    final source = fixtureDir.resolve('fixture.c');
    final header = fixtureDir.resolve('fixture.h');
    if (!File.fromUri(source).existsSync()) {
      throw StateError('fixture.c not found at $source');
    }
    if (!File.fromUri(header).existsSync()) {
      throw StateError('fixture.h not found at $header');
    }
    // Both inputs the compiler reads: the translation unit and the header
    // it includes. `dart test` and `dart build` re-run this hook when
    // either changes.
    output.dependencies.addAll([source, header]);

    final cc = Platform.environment['CC'] ?? 'cc';
    final libraryName = Platform.isWindows ? 'fixture.dll' : 'libfixture.so';
    final libraryFile = input.outputDirectory.resolve(libraryName);
    final result = await Process.run(cc, [
      '-shared',
      '-fPIC',
      '-O2',
      '-Wall',
      '-Wextra',
      '-o',
      libraryFile.toFilePath(),
      File.fromUri(source).path,
    ]);
    if (result.exitCode != 0) {
      throw StateError('cc failed (${result.exitCode}):\n${result.stderr}');
    }

    output.assets.code.add(
      CodeAsset(
        package: 'c_fixture',
        name: 'src/c_fixture_native.dart',
        linkMode: DynamicLoadingBundled(),
        file: libraryFile,
      ),
    );
  });
}
