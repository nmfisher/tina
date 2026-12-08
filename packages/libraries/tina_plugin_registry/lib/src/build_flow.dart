/// The build-then-reload orchestration, shared by every surface that
/// triggers a local plugin build — the TUI's `/plugins build` command
/// and the engine's agent-facing `plugin_build` tool (one
/// implementation, two surfaces; commit 24 built the TUI half, commit
/// 25 added the tool half). Deliberately free of `dart:io` so the wasm
/// engine's plugin can import it: every filesystem and process touch
/// lives behind the injected seams.
///
/// The sequence:
///
/// 1. compile the source dir (the [PluginBuildFlow.buildArtifact] seam;
///    failures throw [PluginBuildException] with a clean, user-facing
///    message — missing toolchain, compiler error, absent entry point);
/// 2. local-trust consent, keyed by artifact hash ([LocalConsentBook]) —
///    first install of a hash prompts, the same hash does not, a changed
///    hash re-prompts; declining installs nothing and the previous
///    artifact stays;
/// 3. on consent (or an already-consented hash) install the prepared
///    artifact in the cache with origin `local`;
/// 4. when a plugin is attached, offer the reload (a NEW component
///    instance — in-instance state not written through the artifact's
///    persistence is lost) with the notice saying so; detached builds
///    install without reloading. No watcher, no polling.
library;

/// Thrown by a compile seam when the source targets a NON-standard WIT
/// world: the standard path (pre-generated bindings) refuses, and the
/// flow may offer the consented custom-world compile ([PluginBuildFlow
/// .customCompile]) instead.
final class PluginCustomWorldRequired implements Exception {
  const PluginCustomWorldRequired(this.message);
  final String message;

  @override
  String toString() => message;
}

/// What the host knows about its compiler add-on — the Dart-to-wasm
/// compiler the standard compile path runs as a separate, downloadable
/// library; a default install has none.
final class CompilerInstallInfo {
  const CompilerInstallInfo({
    required this.installed,
    required this.stale,
    required this.tag,
    required this.sizeBytes,
    required this.url,
  });

  /// A library is on disk (verified, or stale).
  final bool installed;

  /// On disk but not THIS host's add-on (tina updated): the host replaces
  /// it without asking.
  final bool stale;
  final String tag;
  final int sizeBytes;
  final String url;

  String get sizeDescription => sizeBytes <= 0
      ? ''
      : '~${(sizeBytes / (1024 * 1024)).ceil()} MB';
}

/// The compile could not run: no Dart toolchain (the compiler add-on is
/// not installed and the host runs without the dev flags). The flow
/// offers the consented download ([PluginBuildFlow.installCompiler]).
final class PluginCompilerInstallRequired implements Exception {
  const PluginCompilerInstallRequired(this.message, {this.info});
  final String message;
  final CompilerInstallInfo? info;

  @override
  String toString() => message;
}

/// A clean, user-facing build failure: what is missing and what to do,
/// never a stack trace.
final class PluginBuildException implements Exception {
  const PluginBuildException(this.message, {this.stderr});
  final String message;
  final String? stderr;

  @override
  String toString() => stderr == null || stderr!.trim().isEmpty
      ? message
      : '$message\ncompiler output:\n$stderr';
}

/// A successful local build and its cache destination.
final class LocalPluginBuild {
  const LocalPluginBuild({
    required this.name,
    required this.version,
    required this.hash,
    required this.componentPath,
    required this.builtAt,
    this.install,
    this.consentQuestion,
  });

  final String name;

  /// `local-<hash prefix>`: one version per artifact content.
  final String version;

  /// The artifact's sha256 — the consent key.
  final String hash;
  final String componentPath;
  final DateTime builtAt;
  final Future<void> Function()? install;

  /// Replaces the consent prompt's default question when set: the compiler
  /// add-on's download ask rides the same human-only prompt as a build
  /// install, with its own words.
  final String? consentQuestion;
}

/// Local-trust consent, keyed by artifact hash: consent once per build,
/// re-prompt on hash change. The file-backed book
/// (`LocalPluginConsent` in `build.dart`) is the native
/// implementation; the interface keeps this file free of `dart:io` for
/// the wasm engine's tool surface.
abstract interface class LocalConsentBook {
  /// Whether this artifact hash still needs an explicit consent.
  bool needsConsent(String hash);

  /// Records the consent for [hash].
  void remember(String hash);
}

/// What one [PluginBuildFlow.run] produced, for callers that report the
/// outcome as data (the agent tool result) instead of only notices.
final class PluginBuildReport {
  const PluginBuildReport({
    this.build,
    this.failure,
    this.consentDeclined = false,
    this.attached = false,
    this.reloaded = false,
  });

  /// The installed artifact, when the build succeeded.
  final LocalPluginBuild? build;

  /// The clean failure message when the build failed.
  final String? failure;

  /// The consent prompt was answered No: nothing was installed and the
  /// previous artifact stays attached.
  final bool consentDeclined;

  /// Whether a plugin was attached when the build completed.
  final bool attached;

  /// Whether the reload ran (only meaningful with [attached]).
  final bool reloaded;

  /// Whether an artifact was installed.
  bool get built => build != null;
}

/// The build-then-reload orchestration over injected seams, separated
/// from every surface so the consent/reload/notice semantics are
/// testable without a TUI and callable from the engine's tool path.
final class PluginBuildFlow {
  PluginBuildFlow({
    required this.buildArtifact,
    required this.consent,
    required this.prompt,
    required this.notice,
    required this.reload,
    required this.attached,
    this.customCompile,
    this.installCompiler,
  });

  /// Compiles and returns the build, or throws
  /// [PluginBuildException] with a clean, user-facing message.
  final Future<LocalPluginBuild> Function(String sourcePath) buildArtifact;

  /// The hash-keyed local consent book.
  final LocalConsentBook consent;

  /// The consent prompt for a new artifact hash.
  final Future<bool> Function(LocalPluginBuild build) prompt;

  /// Status lines for the transcript.
  final void Function(String text) notice;

  /// Offers the reload (only called when [attached]).
  final Future<void> Function() reload;

  /// Whether a plugin is currently attached to the session.
  final bool Function() attached;

  /// The consented custom-world compile (witgen): the seam ASKS the
  /// human itself (humanOnly) before compiling. Null → a non-standard
  /// world is a clean failure.
  final Future<LocalPluginBuild> Function(String sourcePath)? customCompile;

  /// The consented compiler-add-on download: the seam ASKS the human
  /// itself (humanOnly) unless [CompilerInstallInfo.stale], downloads,
  /// verifies and installs, then returns; the flow retries the build
  /// once. Throws [PluginBuildException] when declined or failed. Null →
  /// a missing add-on is a clean failure naming `tina compiler install`.
  final Future<void> Function(CompilerInstallInfo info)? installCompiler;

  Future<PluginBuildReport> run(String sourcePath) async {
    // Not final: the custom-world catch assigns after a throwing try.
    LocalPluginBuild build;
    try {
      build = await buildArtifact(sourcePath);
    } on PluginCompilerInstallRequired catch (required) {
      final installCompiler = this.installCompiler;
      final info = required.info;
      if (installCompiler == null || info == null) {
        final message =
            'the Dart compiler add-on is not installed: run `tina compiler '
            'install` (it downloads the Dart-to-wasm compiler, verified '
            'against the digest built into this tina)';
        notice('plugins build failed: $message');
        return PluginBuildReport(failure: message);
      }
      if (info.stale) {
        notice('the Dart compiler add-on is out of date for this tina: '
            'replacing it with ${info.tag}');
      } else {
        notice('the Dart compiler add-on is not installed: asking to '
            'download ${info.tag} (${info.sizeDescription})');
      }
      try {
        await installCompiler(info);
      } on PluginBuildException catch (error) {
        notice('plugins build failed: $error');
        return PluginBuildReport(failure: '$error');
      }
      notice('the Dart compiler add-on ${info.tag} is installed; '
          'compiling again');
      try {
        build = await buildArtifact(sourcePath);
      } on PluginBuildException catch (error) {
        notice('plugins build failed: $error');
        return PluginBuildReport(failure: '$error');
      }
    } on PluginCustomWorldRequired {
      final customCompile = this.customCompile;
      if (customCompile == null) {
        final message = 'the source targets a non-standard WIT world and this '
            'composition cannot run the consented custom-world compile';
        notice('plugins build failed: $message');
        return PluginBuildReport(failure: message);
      }
      notice('the source targets a non-standard WIT world: the custom '
          'compile runs witgen after consent');
      try {
        build = await customCompile(sourcePath);
      } on PluginBuildException catch (error) {
        notice('plugins build failed: $error');
        return PluginBuildReport(failure: '$error');
      }
    } on PluginBuildException catch (error) {
      notice('plugins build failed: $error');
      return PluginBuildReport(failure: '$error');
    }

    if (consent.needsConsent(build.hash)) {
      final approved = await prompt(build);
      if (!approved) {
        notice('plugins build: consent declined — the previous artifact '
            'stays attached and nothing was installed');
        return PluginBuildReport(build: build, consentDeclined: true);
      }
      consent.remember(build.hash);
    }
    await build.install?.call();

    notice('plugins build: ${build.name} ${build.version} installed '
        '(origin local, hash ${build.hash.substring(0, 12)}…)');

    if (!attached()) {
      notice('plugin not attached: the artifact is installed and mounts on '
          'the next session (or /plugins reload when one is)');
      return PluginBuildReport(build: build, attached: false);
    }
    notice('reloading the plugin: a reload is a NEW component instance — '
        'in-instance state not written through the artifact\'s persistence '
        'is lost');
    await reload();
    return PluginBuildReport(build: build, attached: true, reloaded: true);
  }
}
