import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';

/// Builds `../fixture.c` into a native shared library and declares it as
/// the code asset backing `src/c_fixture_native.dart` — the same
/// `@DefaultAsset` + `@Native` loading style dart_notcurses uses (no
/// `DynamicLibrary.open`, no path logic).
void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) return;

    final packageRoot = input.packageRoot;
    final source = File.fromUri(packageRoot).parent.uri.resolve('fixture.c');
    if (!File.fromUri(source).existsSync()) {
      throw StateError('fixture.c not found at $source');
    }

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
