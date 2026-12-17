// The restart gap: a plugin toggled on in Settings > Plugins (the panel's
// default scope is the session) came back off after the host restarted.
// Under wasm every settings write used to stay in the instance — the
// session layer is a map and the preloaded snapshot holds its writes in
// memory — and boot re-read files nothing had touched.
//
// These tests boot the real PreloadedSettingsBackend and ScopedSettings
// twice over the same "disk": a snapshot AppIo that copies the disk at
// boot and keeps its own writes (what PreloadedAppIo does), and a
// SettingsFileWriter that writes the disk back. They run on the plain VM
// because the backend no longer lives in the component-model library; what
// they cannot cover is the WASI writer itself (write + rename-at on the
// host filesystem) and the component boot — CI's.
import 'package:tina/src/app_io.dart';
import 'package:tina_settings/tina_settings.dart';
import 'package:tina_wasm/src/preloaded_settings_backend.dart';
import 'package:tina_wasm/src/settings_file_writer.dart';
import 'package:test/test.dart';

const globalPath = '/tina-config/config';
const workspacePath = '.tina/config';

/// The panel's plugin toggle definition (settings_catalog.dart's shape).
final toggle = SettingDefinition<bool>(
    id: 'tina/system-instruction/enabled',
    label: 'tina/system-instruction',
    description: 'The system instruction plugin',
    defaultValue: false,
    kind: SettingKind.toggle,
    applyAt: ApplyAt.restart,
    configPath: ['plugins', 'overrides', 'tina/system-instruction']);

final other = SettingDefinition<bool>(
    id: 'tina/memory/enabled',
    label: 'tina/memory',
    description: 'The memory plugin',
    defaultValue: true,
    kind: SettingKind.toggle,
    applyAt: ApplyAt.restart,
    configPath: ['plugins', 'overrides', 'tina/memory']);

/// A model setting: session-scope, not a plugin toggle — never mirrored.
final model = SettingDefinition<String>(
    id: 'tina/session/model',
    label: 'Model',
    description: 'The conversation model',
    defaultValue: 'm',
    kind: SettingKind.text,
    applyAt: ApplyAt.nextRequest,
    configPath: ['default', 'model']);

/// The disk, as a host filesystem would keep it across restarts.
final class Disk {
  final files = <String, String>{};
  final directories = <String>{'.tina'};
}

/// What PreloadedAppIo does at boot: a copy of the disk; reads from the
/// copy, writes to the copy only.
final class SnapshotAppIo implements AppIo {
  SnapshotAppIo(this.disk) : files = Map.of(disk.files);
  final Disk disk;
  final Map<String, String> files;
  @override
  String? env(String name) => null;
  @override
  String get homePath => '/tina-config';
  @override
  String get currentDirectory => '/workspace';
  @override
  bool exists(String path) => files.containsKey(path) || path == '.tina';
  @override
  bool isDirectory(String path) => path == '.tina';
  @override
  String? readTextIfExists(String path) => files[path];
  @override
  void createDirectory(String path, {bool recursive = false}) {}
  @override
  void writeText(String path, String contents) => files[path] = contents;
  @override
  void deleteFile(String path) => files.remove(path);
  @override
  void deleteTree(String path) {}
  @override
  void rename(String from, String to) {
    final contents = files.remove(from);
    if (contents != null) files[to] = contents;
  }

  @override
  T lockExclusive<T>(String path, T Function() body) => body();
  @override
  String createTempDirectory(String near, String prefix) => '/tmp/x';
  @override
  String absolute(String path) => path;
  @override
  String canonical(String path) => path;
  @override
  bool get canSecureFilePermissions => false;
  @override
  void secureFilePermissions(String path) {}
}

/// The writer as a filesystem would behave: temporary file, then rename.
final class DiskWriter implements SettingsFileWriter {
  DiskWriter(this.disk);
  final Disk disk;
  final writes = <String>[];
  Object? failWith;
  @override
  Future<void> replace(String path, String contents) async {
    if (failWith case final error?) throw error;
    writes.add(contents);
    disk.files['$path.tmp'] = contents;
    disk.files
      ..remove('$path.tmp')
      ..[path] = contents;
  }
}

void main() {
  late Disk disk;
  setUp(() {
    disk = Disk()
      ..files[globalPath] = 'version = 1\n[default]\nprovider = "x"\n'
          ..directories.add('.tina');
  });

  /// One boot: the snapshot, the backend over it, the settings stack the
  /// panel writes through.
  ({ScopedSettings settings, DiskWriter writer, PreloadedSettingsBackend backend})
      boot() {
    final writer = DiskWriter(disk);
    final backend = PreloadedSettingsBackend(SnapshotAppIo(disk),
        globalPath: globalPath,
        workspacePath: workspacePath,
        workspaceWriter: writer,
        onPersistError: (error) => fail('the writer failed: $error'));
    final catalog = SettingCatalog()
      ..register(toggle)
      ..register(other)
      ..register(model);
    backend.bindCatalog(catalog);
    return (
      settings: ScopedSettings(catalog: catalog, backend: backend),
      writer: writer,
      backend: backend
    );
  }

  test('a plugin toggled on for the session is still on after a full restart',
      () async {
    final first = boot();
    expect(first.settings.read(toggle).value, isFalse);
    first.settings.update(SettingScope.session, {toggle.id: true});
    expect(first.settings.read(toggle).value, isTrue);
    expect(first.settings.read(toggle).source, SettingScope.session);
    await first.backend.flushWorkspace();

    // On disk: the workspace layer carries the toggle.
    expect(disk.files[workspacePath],
        contains("'tina/system-instruction' = true"));
    expect(disk.files.containsKey('$workspacePath.tmp'), isFalse);

    // The restart: a new boot reads the disk, not the previous instance.
    final second = boot();
    expect(second.settings.layer(SettingScope.session), isEmpty);
    expect(second.settings.read(toggle).value, isTrue);
    expect(second.settings.read(toggle).source, SettingScope.workspace);
  });

  test('and off again: both directions survive', () async {
    final first = boot();
    first.settings.update(SettingScope.session, {other.id: false});
    await first.backend.flushWorkspace();
    final second = boot();
    expect(second.settings.read(other).value, isFalse,
        reason: 'an explicit off in the workspace layer');
    expect(second.settings.read(other).source, SettingScope.workspace);
    second.settings.update(SettingScope.session, {other.id: true});
    await second.backend.flushWorkspace();
    final third = boot();
    expect(third.settings.read(other).value, isTrue);
  });

  test('restoring inheritance removes the mirrored entry', () async {
    final first = boot();
    first.settings.update(SettingScope.session, {toggle.id: true});
    await first.backend.flushWorkspace();
    expect(disk.files[workspacePath], contains('system-instruction'));
    // Ctrl-U on the toggle in the same session: the override goes, and
    // with it the workspace entry written for it.
    first.settings.update(SettingScope.session, const {}, remove: {toggle.id});
    await first.backend.flushWorkspace();
    expect(first.settings.read(toggle).value, isFalse);
    expect(disk.files[workspacePath], isNot(contains('system-instruction')));
  });

  test('a later boot resets the inherited toggle in the workspace scope',
      () async {
    final first = boot();
    first.settings.update(SettingScope.session, {toggle.id: true});
    await first.backend.flushWorkspace();
    final second = boot();
    // Here the value is inherited from the workspace layer: a session
    // reset has nothing to remove, the workspace one is the user's.
    second.settings.update(SettingScope.session, const {}, remove: {toggle.id});
    await second.backend.flushWorkspace();
    expect(second.settings.read(toggle).value, isTrue);
    expect(second.writer.writes, isEmpty);
    second.settings.update(SettingScope.workspace, const {}, remove: {toggle.id});
    await second.backend.flushWorkspace();
    expect(disk.files[workspacePath], isNot(contains('system-instruction')));
    final third = boot();
    expect(third.settings.read(toggle).value, isFalse);
    expect(third.settings.read(toggle).source, isNull);
  });

  test('change-gated: nothing is rewritten when the file would not change',
      () async {
    final first = boot();
    // A model choice is session-only: not a plugin toggle, nothing mirrored.
    first.settings.update(SettingScope.session, {model.id: 'other'});
    await first.backend.flushWorkspace();
    expect(first.writer.writes, isEmpty);

    first.settings.update(SettingScope.session, {toggle.id: true});
    await first.backend.flushWorkspace();
    expect(first.writer.writes, hasLength(1));

    // A resumed session re-applies the settings it saved: the same plugin
    // values against an empty session layer — the file already says so.
    final second = boot();
    second.settings.update(SettingScope.session, {toggle.id: true});
    await second.backend.flushWorkspace();
    expect(second.writer.writes, isEmpty,
        reason: 'not per resume, per turn or per tick');
    // A different value does write.
    second.settings.update(SettingScope.session, {toggle.id: false});
    await second.backend.flushWorkspace();
    expect(second.writer.writes, hasLength(1));
  });

  test('two quick toggles are written in order, the last one standing',
      () async {
    final first = boot();
    first.settings.update(SettingScope.session, {toggle.id: true});
    first.settings.update(SettingScope.session, {other.id: false});
    await first.backend.flushWorkspace();
    final text = disk.files[workspacePath]!;
    expect(text, contains("'tina/system-instruction' = true"));
    expect(text, contains("'tina/memory' = false"));
    final second = boot();
    expect(second.settings.read(toggle).value, isTrue);
    expect(second.settings.read(other).value, isFalse);
  });

  test('a failing write is reported and the session keeps working', () async {
    Object? reported;
    final writer = DiskWriter(disk)..failWith = StateError('disk full');
    final backend = PreloadedSettingsBackend(SnapshotAppIo(disk),
        globalPath: globalPath,
        workspacePath: workspacePath,
        workspaceWriter: writer,
        onPersistError: (error) => reported = error);
    final catalog = SettingCatalog()
      ..register(toggle)
      ..register(other)
      ..register(model);
    backend.bindCatalog(catalog);
    final settings = ScopedSettings(catalog: catalog, backend: backend);
    settings.update(SettingScope.session, {toggle.id: true});
    await backend.flushWorkspace();
    expect(reported, isA<StateError>());
    expect(settings.read(toggle).value, isTrue,
        reason: 'the snapshot is already updated; the toggle holds');
    // The workspace layer in memory still carries it for this instance.
    expect(backend.read(SettingScope.workspace)[toggle.id], isTrue);
  });
}
