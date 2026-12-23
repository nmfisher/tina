import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'sandbox_home.dart';

/// Successful, non-secret toolchain paths are workspace-local hints. They
/// never change the execution environment or grant access; the next command
/// goes through its usual authorization with any explicit overrides.
final class ToolchainHints {
  ToolchainHints(this.file, {required this.isProtected});
  final File file;
  final bool Function(String path) isProtected;
  static const programs = {
    'git',
    'rg',
    'dart',
    'flutter',
    'cmake',
    'ninja',
    'python3',
    'node',
    'gh',
    'emcc',
    'em++',
    'matc',
    'resgen',
    'java',
    'clang',
    'clang++',
    'make',
  };
  static const environment = {
    'PUB_CACHE',
    'EMSDK',
    'EMSDK_PYTHON',
    'JAVA_HOME',
    'ANDROID_HOME',
    'ANDROID_SDK_ROOT',
    'CARGO_HOME',
    'RUSTUP_HOME',
    'VIRTUAL_ENV',
  };

  bool _valid(String key, Object? value) {
    if (!programs.contains(key) && !environment.contains(key)) return false;
    if (value is! String ||
        !p.isAbsolute(value) ||
        value.length > 1024 ||
        value.contains(RegExp(r'[\x00-\x1f]'))) return false;
    try {
      final canonical = canonicalSandboxPath(value);
      return !isProtected(canonical) &&
          FileSystemEntity.typeSync(canonical) != FileSystemEntityType.notFound;
    } on FileSystemException {
      return false;
    }
  }

  Map<String, String> read() {
    try {
      if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          file.lengthSync() > 16000) return {};
      final raw = jsonDecode(file.readAsStringSync());
      if (raw is! Map) return {};
      return {
        for (final entry in raw.entries)
          if (entry.key is String && _valid(entry.key as String, entry.value))
            entry.key as String: entry.value as String
      };
    } on FileSystemException {
      return {};
    } on FormatException {
      return {};
    }
  }

  void remember(Map<String, dynamic> input) {
    final additions = <String, String>{};
    final executable = input['program'];
    if (executable is String &&
        programs.contains(p.basename(executable)) &&
        _valid(p.basename(executable), executable)) {
      additions[p.basename(executable)] = executable;
    }
    final env = input['env'];
    if (env is Map) {
      for (final entry in env.entries) {
        if (entry.key is String &&
            environment.contains(entry.key) &&
            _valid(entry.key as String, entry.value)) {
          additions[entry.key as String] = entry.value as String;
        }
      }
    }
    if (additions.isEmpty) return;
    RandomAccessFile? lock;
    Directory? temp;
    try {
      file.parent.createSync(recursive: true);
      final lockPath = '${file.path}.lock';
      if (FileSystemEntity.typeSync(lockPath, followLinks: false) ==
          FileSystemEntityType.link) return;
      lock = File(lockPath).openSync(mode: FileMode.append);
      lock.lockSync(FileLock.exclusive);
      final hints = read();
      if (additions.entries.every((entry) => hints[entry.key] == entry.value))
        return;
      hints.addAll(additions);
      temp = file.parent.createTempSync('.toolchain-hints-');
      File(p.join(temp.path, 'hints.json'))
          .writeAsStringSync(jsonEncode(hints), flush: true);
      File(p.join(temp.path, 'hints.json')).renameSync(file.path);
    } on FileSystemException {
      // A failed hint write must not disguise the successful command.
    } finally {
      try {
        temp?.deleteSync(recursive: true);
      } on FileSystemException {/* best effort */}
      try {
        lock?.closeSync();
      } on FileSystemException {/* best effort */}
    }
  }
}
