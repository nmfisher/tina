import 'settings_file_writer.dart';
import 'wasi_tool_file_system.dart';

/// [SettingsFileWriter] over the workspace preopen: the whole content to
/// `<path>.tmp` first, then one rename over the target (WASI's
/// `descriptor.rename-at`), so a boot never reads a half-written settings
/// file. The parent directory is made if the workspace has no `.tina`
/// yet.
final class WasiSettingsFileWriter implements SettingsFileWriter {
  WasiSettingsFileWriter(this._files);

  final WasiToolFileSystem _files;

  @override
  Future<void> replace(String path, String contents) async {
    await _files.createDirectory(_parentOf(path), recursive: true);
    await _files.writeFile('$path.tmp', contents);
    await _files.rename('$path.tmp', path);
  }
}

String _parentOf(String path) {
  final slash = path.lastIndexOf('/');
  return slash <= 0 ? '.' : path.substring(0, slash);
}
