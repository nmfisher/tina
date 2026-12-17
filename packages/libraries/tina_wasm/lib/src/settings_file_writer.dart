/// A settings file written to the host filesystem, so the next boot's
/// preload reads it back.
///
/// Under wasm the guest can persist exactly one settings file: the
/// workspace's `.tina/config`. The user's config tree is preopened
/// read-only, and the session layer lives only as long as the instance
/// does — so this is how a change made in Settings survives a restart.
library;

/// Whole-file replacement that a reader never sees half-done: the new
/// content goes to a temporary file beside the target first, then one
/// rename replaces it.
abstract interface class SettingsFileWriter {
  Future<void> replace(String path, String contents);
}
