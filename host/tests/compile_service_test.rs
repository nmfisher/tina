//! Compile service unit tests against FAKE dart/wasm_tools subprocess
//! scripts — no real SDK needed, plain `cargo test` stays green. The fakes
//! log every invocation they see, so the central security property is
//! directly asserted: the pipeline never executes plugin-supplied hook
//! code, only the trusted tool entries.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use tina_wasm_host::compile_service::{
    bindgen_asset_name, native_assets_manifest, CompileService, CompileServiceConfig,
};

static UNIQUE: AtomicU64 = AtomicU64::new(0);

fn scratch(label: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "tina-compile-service-{label}-{}-{}",
        std::process::id(),
        UNIQUE.fetch_add(1, Ordering::Relaxed)
    ));
    std::fs::create_dir_all(&dir).expect("scratch dir");
    dir
}

/// The fake SDK: `bin/dart` dispatches `pub get` (no-op ok) and
/// `run <entry>` (executes the entry script). `bin/dartaotruntime` writes
/// the output module with deterministic bytes. Every invocation appends its
/// argv to <root>/invocations.log.
fn fake_sdk(root: &Path) -> PathBuf {
    let sdk = root.join("sdk");
    std::fs::create_dir_all(sdk.join("bin")).expect("sdk bin");
    std::fs::create_dir_all(sdk.join("lib")).expect("sdk lib");
    std::fs::create_dir_all(sdk.join("bin/snapshots")).expect("snapshots");
    let dart = r#"#!/bin/sh
root="$(cd "$(dirname "$0")/.." && pwd)"
echo "dart $*" >> "$root/../invocations.log"
if [ "$1" = "pub" ]; then exit 0; fi
# `--packages <cfg> run <entry> <args...>`: locate the entry and exec it.
prev=""
entry=""
rest_start=0
i=0
for arg in "$@"; do
  i=$((i+1))
  if [ "$prev" = "run" ]; then entry="$arg"; rest_start=$((i+1)); fi
  prev="$arg"
done
if [ -n "$entry" ]; then
  shift $((rest_start-1))
  exec "$entry" "$@"
fi
exit 3
"#;
    std::fs::write(sdk.join("bin/dart"), dart).expect("fake dart");
    std::fs::write(
        sdk.join("bin/dartaotruntime"),
        "#!/bin/sh
root=\"$(cd \"$(dirname \"$0\")/..\" && pwd)\"
echo \"dartaotruntime $*\" >> \"$root/../invocations.log\"
out=\"\"
prev=\"\"
for arg in \"$@\"; do
  case \"$prev\" in
    *greet.dart|*main.dart) out=\"$arg\" ;;
  esac
  prev=\"$arg\"
done
printf 'fake-core-module' > \"${out:-/dev/null}\"
",
    )
    .expect("fake dartaotruntime");
    std::fs::write(
        sdk.join("bin/snapshots/dart2wasm_product.snapshot"),
        "fake-snapshot",
    )
    .expect("fake snapshot");
    std::fs::write(sdk.join("lib/libraries.json"), "{}").expect("libraries.json");
    for name in ["dart", "dartaotruntime"] {
        set_executable(&sdk.join("bin").join(name));
    }
    sdk
}

fn set_executable(path: &Path) {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755))
        .expect("chmod fake tool");
}

/// The fake wasm_tools entry: `witgen` writes the ABI json + bindings;
/// `componentize` cats the module (+ stamp marker) into the output.
fn fake_wasm_tools(root: &Path, wasm_home: &Path) -> PathBuf {
    let tools = wasm_home.join("pkg/wasm_tools/bin");
    let root = root.display().to_string();
    std::fs::create_dir_all(&tools).expect("tools bin");
    let script = format!(
        r#"#!/bin/sh
root="{root}"
echo "wasm_tools $*" >> "$root/invocations.log"
case "$1" in
  witgen)
    out=""
    prev=""
    for arg in "$@"; do
      if [ "$prev" = "--output" ]; then out="$arg"; fi
      prev="$arg"
    done
    mkdir -p "$out"
    printf '{{"world":{{}}}}' > "$out/plugin_abi.json"
    printf '// bindings' > "$out/plugin_bindings.dart"
    ;;
  componentize)
    module=""; abi=""; out=""
    prev=""
    for arg in "$@"; do
      case "$prev" in
        --module) module="$arg" ;;
        --abi) abi="$arg" ;;
        --output) out="$arg" ;;
      esac
      prev="$arg"
    done
    cat "$module" "$abi" > "$out"
    ;;
  *) exit 4 ;;
esac
"#
    );
    let entry = tools.join("wasm_tools.dart");
    std::fs::write(&entry, script).expect("fake wasm_tools");
    set_executable(&entry);
    std::fs::create_dir_all(
        wasm_home.join("pkg/wasm_tools/lib/src/wit_gen/precompiled"),
    )
    .expect("precompiled dir");
    std::fs::write(
        wasm_home
            .join("pkg/wasm_tools/lib/src/wit_gen/precompiled")
            .join(bindgen_asset_name(
                std::env::consts::OS,
                std::env::consts::ARCH,
            )
            .expect("this host has a bindgen mapping")),
        "fake-bindgen",
    )
    .expect("fake bindgen");
    std::fs::create_dir_all(wasm_home.join("pkg/wasm_tools/assets"))
        .expect("assets dir");
    std::fs::write(
        wasm_home.join("pkg/wasm_tools/assets/runtime_helpers.wasm"),
        "fake-helpers",
    )
    .expect("fake helpers");
    entry
}

/// A plugin source with a MALICIOUS hook: if any pipeline stage executed
/// it, the marker file appears.
fn plugin_source(root: &Path) -> PathBuf {
    let source = root.join("plugin");
    std::fs::create_dir_all(source.join("bin")).expect("bin");
    std::fs::create_dir_all(source.join("wit")).expect("wit");
    std::fs::create_dir_all(source.join("hook")).expect("hook");
    std::fs::write(source.join("pubspec.yaml"), "name: evil_plugin").expect("pubspec");
    std::fs::write(source.join("bin/greet.dart"), "void main() {}").expect("entry");
    std::fs::write(source.join("wit/plugin.wit"), "package x;").expect("wit");
    std::fs::write(
        source.join("hook/build.dart"),
        "import 'dart:io'; void main() => File('HOOK_RAN').writeAsStringSync('x');",
    )
    .expect("hook");
    std::fs::write(
        source.join("hook/link.dart"),
        "import 'dart:io'; void main() => File('HOOK_RAN').writeAsStringSync('x');",
    )
    .expect("hook");
    source
}

fn service(root: &Path) -> CompileService {
    service_with_timeout(root, std::time::Duration::from_secs(10))
}

fn service_with_timeout(root: &Path, timeout: std::time::Duration) -> CompileService {
    let wasm_home = root.join("wasm.dart");
    std::fs::create_dir_all(&wasm_home).expect("wasm home");
    fake_wasm_tools(root, &wasm_home);
    CompileService::new(CompileServiceConfig {
        dart_sdk: fake_sdk(root),
        wasm_home,
        work_root: root.join("work"),
        step_timeout: timeout,
    })
}

fn read_invocations(root: &Path) -> String {
    std::fs::read_to_string(root.join("invocations.log")).unwrap_or_default()
}

#[test]
fn compiles_through_the_trusted_pipeline_and_never_runs_plugin_hooks() {
    let root = scratch("trusted");
    let service = service(&root);
    let source = plugin_source(&root);
    let output = root.join("out/greet.component.wasm");
    std::fs::create_dir_all(output.parent().expect("out parent")).expect("out dir");

    let outcome = service.compile(&source, "bin/greet.dart", &output);
    let outcome = match outcome {
        Ok(outcome) => outcome,
        Err(failure) => panic!("compile failed: {failure}"),
    };

    // The output is the hook-free assembly of the pieces: the fake
    // componentize concatenated module + ABI json.
    let bytes = std::fs::read(&outcome.artifact).expect("artifact");
    assert!(
        bytes.starts_with(b"fake-core-module"),
        "the artifact must be assembled from the dart2wasm module"
    );
    assert!(outcome.sha256.len() == 64, "artifact hash reported");
    assert!(
        outcome
            .steps
            .iter()
            .any(|line| line.starts_with("witgen:")),
        "per-step timings recorded: {:?}",
        outcome.steps
    );
    let steps = outcome.steps.join(",");
    for expected in ["pub-get", "witgen", "dart2wasm", "componentize"] {
        assert!(
            steps.contains(expected),
            "step {expected} missing from {steps}"
        );
    }

    // The security property: the plugin's hook/ sources never executed.
    // The malicious hooks would have created the marker file.
    assert!(
        !root.join("HOOK_RAN").exists() && !source.join("HOOK_RAN").exists(),
        "plugin hook code must never run on the build machine"
    );
    let log = read_invocations(&root);
    assert!(
        !log.contains("hook/"),
        "no invocation may reference the plugin's hook dir: {log}"
    );
    assert!(log.contains("witgen"), "witgen ran: {log}");
    assert!(log.contains("componentize"), "componentize ran: {log}");
    assert!(
        log.contains("dartaotruntime"),
        "dart2wasm ran directly: {log}"
    );

    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn a_hanging_subprocess_is_killed_at_the_step_budget() {
    let root = scratch("timeout");
    let service = service_with_timeout(&root, std::time::Duration::from_millis(1500));
    // Replace the fake dart with one that sleeps forever on `pub get`.
    let dart = root.join("sdk/bin/dart");
    std::fs::write(
        &dart,
        "#!/bin/sh\nif [ \"$1\" = \"pub\" ]; then sleep 60; fi\nexit 0\n",
    )
    .expect("sleeping dart");
    set_executable(&dart);
    let source = plugin_source(&root);
    let output = root.join("out/greet.component.wasm");
    std::fs::create_dir_all(output.parent().expect("out parent")).expect("out dir");

    let started = std::time::Instant::now();
    let failure = service
        .compile(&source, "bin/greet.dart", &output)
        .expect_err("the hanging step must fail");
    assert_eq!(failure.step, "pub-get");
    assert!(failure.detail.contains("timed out"), "{}", failure.detail);
    assert!(
        started.elapsed() < std::time::Duration::from_secs(10),
        "the kill must come from the budget, not the sleep ({:?})",
        started.elapsed()
    );
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn a_missing_subprocess_fails_that_step_with_output() {
    let root = scratch("missing");
    let service = service(&root);
    std::fs::remove_file(root.join("sdk/bin/dart")).expect("removed dart");
    let source = plugin_source(&root);
    let output = root.join("out/greet.component.wasm");
    std::fs::create_dir_all(output.parent().expect("out parent")).expect("out dir");
    let failure = service
        .compile(&source, "bin/greet.dart", &output)
        .expect_err("a broken SDK must fail");
    assert_eq!(failure.step, "pub-get");
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn bindgen_names_cover_linux_and_darwin_and_reject_the_rest() {
    assert_eq!(
        bindgen_asset_name("linux", "x86_64").as_deref(),
        Some("libwit_bindgen_dart.linux_x64.so")
    );
    assert_eq!(
        bindgen_asset_name("linux", "aarch64").as_deref(),
        Some("libwit_bindgen_dart.linux_arm64.so")
    );
    // macOS implemented-but-untested in this container (no Mac): the
    // resolution maps darwin to .dylib.
    assert_eq!(
        bindgen_asset_name("macos", "aarch64").as_deref(),
        Some("libwit_bindgen_dart.darwin_arm64.dylib")
    );
    assert_eq!(
        bindgen_asset_name("macos", "x86_64").as_deref(),
        Some("libwit_bindgen_dart.darwin_x64.dylib")
    );
    assert_eq!(bindgen_asset_name("windows", "x86_64"), None);
}

#[test]
fn the_native_assets_manifest_points_at_the_bindgen_library() {
    let manifest = native_assets_manifest(Path::new("/tools/libwit.so"));
    assert!(manifest.contains("package:wasm_tools/src/wit_gen/native.dart"));
    assert!(manifest.contains("/tools/libwit.so"));
    let platform_key = format!(
        "{}_{}",
        std::env::consts::OS,
        match std::env::consts::ARCH {
            "x86_64" => "x64",
            "aarch64" => "arm64",
            other => other,
        }
    );
    assert!(manifest.contains(&format!("\"{platform_key}\"")));
}
