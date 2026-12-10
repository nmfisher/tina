//! Compile service unit tests against FAKE dart/wasm_tools subprocess
//! scripts — no real SDK needed, plain `cargo test` stays green. The fakes
//! log every invocation they see, so the central security property is
//! directly asserted: the pipeline never executes plugin-supplied hook
//! code, only the trusted tool entries.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use sha2::{Digest, Sha256};
use tina_wasm_host::compile_service::{
    SdkLibraries, bindgen_asset_name, native_assets_manifest, CompileService, CompileServiceConfig,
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
    let dart = r#"#!/bin/bash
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
        "#!/bin/bash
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
printf '\000asm\015\000\001\000fake-core-module' > \"${out:-/dev/null}\"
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
        r#"#!/bin/bash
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
    out=""
    prev=""
    for arg in "$@"; do
      case "$prev" in
        --output) out="$arg" ;;
      esac
      prev="$arg"
    done
    printf %s 'AGFzbQ0AAQAADgR0ZXN0ZmFrZS1jb3Jl' | base64 -d > "$out"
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

/// sha256 (hex) of [data], matching the service's pin computation.
fn sha256_hex(data: &[u8]) -> String {
    let digest = Sha256::digest(data);
    digest.iter().map(|byte| format!("{byte:02x}")).collect()
}

/// The fake bindings fixture: generated/ with the bindings, and a
/// world.sha256 pin matching the fake plugin's wit/plugin.wit content.
fn fake_bindings(root: &Path, wit_bytes: &[u8]) -> PathBuf {
    let dir = root.join("toolchain/bindings/plugin-component");
    std::fs::create_dir_all(dir.join("generated")).expect("bindings dir");
    std::fs::write(dir.join("generated/plugin_bindings.dart"), "// bindings")
        .expect("bindings dart");
    std::fs::write(dir.join("generated/plugin_abi.json"), "{}").expect("bindings json");
    // The ABI json sits where the embedded bindings put it; the real
    // standard-world document, so the in-process componentizer reads a
    // real ABI and the fake module is what it refuses.
    std::fs::write(
        dir.join("generated/tina_plugin_probe_plugin_component.json"),
        include_bytes!("../toolchain/bindings/plugin-component/generated/tina_plugin_probe_plugin_component.json"),
    )
    .expect("abi json");
    std::fs::write(dir.join("world.sha256"), format!("{}\n", sha256_hex(wit_bytes)))
        .expect("pin");
    dir
}

/// The fake toolchain with the fake AOT componentize bundle: the fake
/// dart2wasm emits a token module the in-process componentizer could not
/// assemble, so the fake-pipeline tests take the subprocess route.
fn service_with_timeout(root: &Path, timeout: std::time::Duration) -> CompileService {
    let bundle = fake_aot_bundle(root);
    let mut config = service_config(root, timeout);
    config.componentize_bin = Some(bundle);
    CompileService::new(config)
}

/// The fake toolchain WITHOUT a bundle: the standard path componentizes
/// in-process.
fn service_in_process(root: &Path) -> CompileService {
    CompileService::new(service_config(root, std::time::Duration::from_secs(10)))
}

fn service_config(root: &Path, timeout: std::time::Duration) -> CompileServiceConfig {
    let wasm_home = root.join("wasm.dart");
    std::fs::create_dir_all(&wasm_home).expect("wasm home");
    fake_wasm_tools(root, &wasm_home);
    // The standard path: bindings pinned to the fake plugin's WIT bytes.
    let wit = std::fs::read(root.join("plugin/wit/plugin.wit")).expect("fake wit");
    let bindings_dir = fake_bindings(root, &wit);
    CompileServiceConfig {
        dart_sdk: fake_sdk(root),
        wasm_home,
        work_root: root.join("work"),
        step_timeout: timeout,
        bindings_dir: Some(bindings_dir),
        allow_custom_wit: false,
        allowed_source_roots: Vec::new(),
        componentize_bin: None,
        compiler_library: None,
        isolation_exe: None,
        in_child: false,
    }
}

/// The fake AOT wasm_tools bundle (`--plugin-compile-componentize-bin`):
/// `componentize` writes the same minimal module the JIT fake does.
fn fake_aot_bundle(root: &Path) -> PathBuf {
    let log = root.join("invocations.log");
    let bin = root.join("aot-bundle/bin");
    std::fs::create_dir_all(&bin).expect("bundle bin");
    let script = format!(
        "#!/bin/bash\necho \"aot-bundle $*\" >> {}\nout=\"\"\nprev=\"\"\nfor arg in \"$@\"; do \
         case \"$prev\" in --output) out=\"$arg\" ;; esac; prev=\"$arg\"; done\n \
         printf %s 'AGFzbQ0AAQAADgR0ZXN0ZmFrZS1jb3Jl' | base64 -d > \"${{out:-/dev/null}}\"\n",
        log.display()
    );
    let entry = bin.join("wasm_tools");
    std::fs::write(&entry, script).expect("fake aot bundle");
    set_executable(&entry);
    entry
}

fn service_with_timeout_and_aot(root: &Path, timeout: std::time::Duration) -> CompileService {
    service_with_timeout(root, timeout)
}

fn read_invocations(root: &Path) -> String {
    std::fs::read_to_string(root.join("invocations.log")).unwrap_or_default()
}

#[test]
fn compiles_through_the_trusted_pipeline_and_never_runs_plugin_hooks() {
    let root = scratch("trusted");
    let source = plugin_source(&root);
    let service = service(&root);
    let output = root.join("out/greet.component.wasm");
    std::fs::create_dir_all(output.parent().expect("out parent")).expect("out dir");

    let outcome = service.compile(&source, &output);
    let outcome = match outcome {
        Ok(outcome) => outcome,
        Err(failure) => panic!("compile failed: {failure}"),
    };

    // The output is the hook-free assembly: the fake componentize emitted
    // a minimal wasm module; the Rust stamp appended the 24-byte section.
    let bytes = std::fs::read(&outcome.artifact).expect("artifact");
    assert!(
        bytes.starts_with(&[0x00, b'a', b's', b'm']),
        "the artifact must be assembled from the dart2wasm module"
    );
    assert!(outcome.sha256.len() == 64, "artifact hash reported");
    assert!(
        outcome
            .steps
            .iter()
            .any(|line| line.starts_with("componentize:")),
        "per-step timings recorded: {:?}",
        outcome.steps
    );
    let steps = outcome.steps.join(",");
    // No pub-get step and no witgen step: the standard world generates its
    // package_config.json in-process and stages the pre-generated
    // bindings instead.
    for expected in ["package-config", "dart2wasm", "componentize", "stamp-abi:"] {
        assert!(
            steps.contains(expected),
            "step {expected} missing from {steps}"
        );
    }
    assert!(!steps.contains("pub-get"), "no pub on the standard path: {steps}");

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
    // witgen must NOT run: the standard world stages pre-generated
    // bindings (the standard-path pipeline has no bindgen step at all).
    assert!(!log.contains("witgen"), "no witgen on the standard path: {log}");
    assert!(
        !log.contains("dart pub"),
        "no `bin/dart` on the standard path (pub get is gone): {log}"
    );
    assert!(log.contains("componentize"), "componentize ran: {log}");
    assert!(
        log.contains("dartaotruntime"),
        "dart2wasm ran directly: {log}"
    );

    // The generated resolution: the plugin itself, the configured
    // wasm.dart checkout's wasm_components, and the vendored meta — the
    // three packages the generated bindings need, and nothing else.
    let config: serde_json::Value = serde_json::from_str(
        &std::fs::read_to_string(root.join("work/package/.dart_tool/package_config.json"))
            .expect("generated package_config.json"),
    )
    .expect("valid json");
    assert_eq!(config["configVersion"], 2, "{config}");
    assert_eq!(config["generator"], "tina-wasm-host", "{config}");
    let names: Vec<&str> = config["packages"]
        .as_array()
        .expect("packages")
        .iter()
        .map(|package| package["name"].as_str().expect("named"))
        .collect();
    assert_eq!(names, ["evil_plugin", "wasm_components", "meta"], "{config}");
    let plugin = &config["packages"][0];
    assert_eq!(plugin["rootUri"], "../");
    assert_eq!(plugin["packageUri"], "lib/");
    assert!(plugin.get("languageVersion").is_none(), "{plugin}");
    let wasm_components = &config["packages"][1];
    assert_eq!(
        wasm_components["rootUri"],
        format!("file://{}/", root.join("wasm.dart/pkg/wasm_components").display()),
        "the runtime package points at the configured checkout"
    );
    let meta = &config["packages"][2];
    assert_eq!(
        meta["rootUri"],
        format!("file://{}/", root.join("work/embedded-packages/meta").display()),
        "meta is the vendored copy materialized from the host binary"
    );
    assert_eq!(meta["languageVersion"], "3.5");
    assert!(
        root.join("work/embedded-packages/meta/lib/meta.dart").is_file(),
        "the vendored meta package is materialized for dart2wasm"
    );
    assert!(
        !root.join("work/package/pubspec_overrides.yaml").exists(),
        "no pub machinery on the standard path"
    );

    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn a_hanging_subprocess_is_killed_at_the_step_budget() {
    let root = scratch("timeout");
    let _source = plugin_source(&root);
    let service = service_with_timeout(&root, std::time::Duration::from_millis(1500));
    // Replace the fake dartaotruntime with one that sleeps forever (the
    // dart2wasm step is the standard path's first subprocess).
    let dartaot = root.join("sdk/bin/dartaotruntime");
    std::fs::write(&dartaot, "#!/bin/bash\nsleep 60\nexit 0\n").expect("sleeping dartaotruntime");
    set_executable(&dartaot);
    let source = plugin_source(&root);
    let output = root.join("out/greet.component.wasm");
    std::fs::create_dir_all(output.parent().expect("out parent")).expect("out dir");

    let started = std::time::Instant::now();
    let failure = service
        .compile(&source, &output)
        .expect_err("the hanging step must fail");
    assert_eq!(failure.step, "dart2wasm");
    assert!(failure.detail.contains("timed out"), "{}", failure.detail);
    assert!(
        started.elapsed() < std::time::Duration::from_secs(10),
        "the kill must come from the budget, not the sleep ({:?})",
        started.elapsed()
    );
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn the_standard_path_needs_no_bin_dart() {
    // The point of the generated package_config.json: with `bin/dart`
    // gone entirely (pub get, `dart run`, hooks — every JIT entry), the
    // fake-toolchain standard path still compiles (the fake module needs
    // the bundle route here; the real in-process proof is the gated e2e).
    // dart2wasm is dartaotruntime + the product snapshot, which is all
    // that remains of the SDK.
    let root = scratch("no-bin-dart");
    let source = plugin_source(&root);
    let service = service_with_timeout_and_aot(&root, std::time::Duration::from_secs(10));
    std::fs::remove_file(root.join("sdk/bin/dart")).expect("removed dart");
    let output = root.join("out/greet.component.wasm");
    std::fs::create_dir_all(output.parent().expect("out parent")).expect("out dir");
    let outcome = service
        .compile(&source, &output)
        .expect("the standard path compiles without bin/dart");
    assert!(outcome.artifact.is_file());
    let log = read_invocations(&root);
    assert!(!log.contains("dart pub") && !log.contains("dart run"), "{log}");
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn a_missing_subprocess_fails_that_step_with_output() {
    let root = scratch("missing");
    let source = plugin_source(&root);
    let service = service(&root);
    std::fs::remove_file(root.join("sdk/bin/dartaotruntime")).expect("removed dartaotruntime");
    let output = root.join("out/greet.component.wasm");
    std::fs::create_dir_all(output.parent().expect("out parent")).expect("out dir");
    let failure = service
        .compile(&source, &output)
        .expect_err("a broken SDK must fail");
    assert_eq!(failure.step, "dart2wasm");
    assert!(failure.detail.contains("dartaotruntime"), "{}", failure.detail);
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn the_in_process_componentizer_refuses_a_non_dart2wasm_module() {
    // Without a bundle the componentize step is in-process. The fake
    // dart2wasm's token module is not dart2wasm output, so the step
    // fails with the componentizer's own diagnostic — and no subprocess
    // ran for componentize (the invocation log holds dart2wasm only).
    let root = scratch("in-process");
    let source = plugin_source(&root);
    let service = service_in_process(&root);
    let output = root.join("out/greet.component.wasm");
    std::fs::create_dir_all(output.parent().expect("out parent")).expect("out dir");
    let failure = service
        .compile(&source, &output)
        .expect_err("the token module is not componentizable");
    assert_eq!(failure.step, "componentize");
    assert!(
        failure.detail.contains("dart2wasm") || failure.detail.contains("WebAssembly"),
        "{}",
        failure.detail
    );
    let log = read_invocations(&root);
    assert!(log.contains("dartaotruntime"), "{log}");
    assert!(!log.contains("componentize") && !log.contains("dart run"), "{log}");
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn dart2wasm_takes_the_platform_dill_when_the_sdk_ships_one() {
    // dart2wasm 3.14 accepts `--platform <dill> --standalone` instead of
    // `--libraries-spec lib/libraries.json` + lib/: the SDK libraries
    // compiled once, not per compile. With the dill under the SDK the
    // invocation carries --platform and nothing else; without it, the
    // libraries spec as before.
    let root = scratch("platform-dill");
    let source = plugin_source(&root);
    let sdk = root.join("sdk");
    std::fs::create_dir_all(sdk.join("lib/_internal")).expect("dill dir");
    std::fs::write(sdk.join("lib/_internal/dart2wasm_standalone_platform.dill"), "fake-dill")
        .expect("fake dill");
    let with_dill = service(&root);
    let output = root.join("out/greet.component.wasm");
    std::fs::create_dir_all(output.parent().expect("out parent")).expect("out dir");
    with_dill.compile(&source, &output).expect("compiles");
    let log = read_invocations(&root);
    assert!(
        log.contains(&format!("--platform {}", sdk.join("lib/_internal/dart2wasm_standalone_platform.dill").display())),
        "{log}"
    );
    assert!(log.contains("--standalone"), "{log}");
    assert!(!log.contains("--libraries-spec"), "{log}");
    assert_eq!(with_dill.config().sdk_libraries(), SdkLibraries::PlatformDill);

    std::fs::remove_file(sdk.join("lib/_internal/dart2wasm_standalone_platform.dill")).expect("no dill");
    let output = root.join("out/greet2.component.wasm");
    let without_dill = service(&root);
    assert_eq!(without_dill.config().sdk_libraries(), SdkLibraries::LibrariesSpec);
    without_dill.compile(&source, &output).expect("compiles");
    let log = read_invocations(&root);
    assert!(log.contains("--libraries-spec"), "{log}");
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn a_plugin_with_extra_dependencies_falls_back_to_pub_get() {
    // Section 1b: a pubspec the generated config cannot satisfy keeps the
    // pub resolver (with the path overrides) exactly as before.
    let root = scratch("extra-deps");
    let source = plugin_source(&root);
    std::fs::write(
        source.join("pubspec.yaml"),
        "name: p\ndependencies:\n  wasm_components: ^0.1.0\n  path: ^1.9.0\n",
    )
    .expect("pubspec with an extra dep");
    let service = service(&root);
    let output = root.join("out/greet.component.wasm");
    std::fs::create_dir_all(output.parent().expect("out parent")).expect("out dir");
    let outcome = service.compile(&source, &output).expect("fallback compiles");
    let steps = outcome.steps.join(",");
    assert!(steps.contains("pub-get"), "{steps}");
    assert!(!steps.contains("package-config"), "{steps}");
    let log = read_invocations(&root);
    assert!(log.contains("dart pub get --offline"), "{log}");
    let overrides =
        std::fs::read_to_string(root.join("work/package/pubspec_overrides.yaml")).expect("overrides");
    assert!(overrides.contains("wasm_tools:"), "{overrides}");
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn an_exotic_pubspec_falls_back_to_pub_get() {
    let root = scratch("exotic");
    let source = plugin_source(&root);
    std::fs::write(
        source.join("pubspec.yaml"),
        "name: p\ndependencies: {wasm_components: ^0.1.0}\n",
    )
    .expect("flow-mapping pubspec");
    let service = service(&root);
    let output = root.join("out/greet.component.wasm");
    std::fs::create_dir_all(output.parent().expect("out parent")).expect("out dir");
    let outcome = service.compile(&source, &output).expect("fallback compiles");
    assert!(outcome.steps.iter().any(|line| line.starts_with("pub-get:")));
    std::fs::remove_dir_all(&root).ok();
}

/// The vendored `meta` is pinned per file (host/toolchain/dart-packages/
/// README.md carries the table and the pub.dev archive hash); an edit
/// without re-pinning fails here, like a stale bindings snapshot does.
#[test]
fn the_embedded_packages_are_pinned() {
    let sha = |bytes: &[u8]| -> String {
        Sha256::digest(bytes)
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect()
    };
    assert_eq!(
        sha(include_bytes!(
            "../toolchain/dart-packages/meta/lib/meta.dart"
        )),
        "79968b49fd76625bf420b706d532354e05cedc578ffdded0413c5e7bc0411862"
    );
    assert_eq!(
        sha(include_bytes!(
            "../toolchain/dart-packages/meta/lib/meta_meta.dart"
        )),
        "a0bc9324c61f02762f801c8aa8fea561c969e3567f010b0ea1897fe9b1eefb03"
    );
    assert_eq!(
        sha(include_bytes!(
            "../toolchain/dart-packages/meta/lib/dart2js.dart"
        )),
        "68127bd7e767b17e5ab3ffa6c37ec5b5cfa3a374ec487e9e29ff4db9908a6935"
    );
    // The vendored source declares what the embedded constants claim.
    let pubspec = include_str!("../toolchain/dart-packages/meta/pubspec.yaml");
    assert!(pubspec.contains("version: 1.19.0"), "{pubspec}");
    assert!(pubspec.contains("sdk: ^3.5.0"), "{pubspec}");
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

// --- Rust stamp-abi -------------------------------------------------------

use tina_wasm_host::compile_service::stamp_embedder_abi;

const WASM_HEADER: &[u8] = b"\0asm\r\0\x01\0";

/// Walks the component's section stream and rebuilds it WITHOUT the
/// embedder-abi custom section (the inverse of the stamp). Panics on a
/// malformed fixture — the committed component is trusted input here.
fn strip_embedder_abi(component: &[u8]) -> Vec<u8> {
    assert!(component.starts_with(WASM_HEADER));
    let mut out = component[..WASM_HEADER.len()].to_vec();
    let mut pos = WASM_HEADER.len();
    while pos < component.len() {
        let section_id = component[pos];
        let mut cursor = pos + 1;
        let length = read_uleb_test(component, &mut cursor);
        let end = cursor + length;
        let is_stamp = section_id == 0
            && component[cursor] == (b"tina.embedder-abi".len() as u8)
            && &component[cursor + 1..cursor + 1 + b"tina.embedder-abi".len()]
                == b"tina.embedder-abi"
            && end - (cursor + 1 + b"tina.embedder-abi".len()) == 4;
        if !is_stamp {
            out.extend_from_slice(&component[pos..end]);
        }
        pos = end;
    }
    out
}

fn read_uleb_test(data: &[u8], pos: &mut usize) -> usize {
    let mut value = 0usize;
    let mut shift = 0;
    loop {
        let byte = data[*pos];
        *pos += 1;
        value |= usize::from(byte & 0x7f) << shift;
        if byte < 0x80 {
            return value;
        }
        shift += 7;
    }
}

#[test]
fn the_rust_stamp_matches_the_dart_stamped_fixture_byte_for_byte() {
    // The committed greet fixture was stamped by the DART stamper
    // (wasm_tools stamp-abi, via the #106 slice chain).
    let fixture = include_bytes!("../testdata/wasm_author_slice/greet.component.wasm");
    // Sanity: exactly one stamp, payload = version 1 little-endian.
    let stripped = strip_embedder_abi(fixture);
    assert!(stripped.len() < fixture.len());
    // Re-stamping the stripped component with the RUST writer must
    // reproduce the committed bytes exactly.
    let restamped = stamp_embedder_abi(&stripped).expect("stamping works");
    assert_eq!(
        restamped, *fixture,
        "the Rust stamp must match the Dart stamper byte-for-byte"
    );
}

#[test]
fn stamping_twice_is_rejected() {
    let fixture = include_bytes!("../testdata/wasm_author_slice/greet.component.wasm");
    let error = stamp_embedder_abi(fixture).expect_err("already stamped");
    assert!(error.contains("already has an embedder-ABI stamp"), "{error}");
}

#[test]
fn malformed_modules_are_rejected_cleanly() {
    // Bad magic.
    let error = stamp_embedder_abi(b"not a wasm module at all")
        .expect_err("bad header rejected");
    assert!(error.contains("not a version-1 Wasm component"), "{error}");

    // Truncated section length (header then a partial section).
    let mut truncated = WASM_HEADER.to_vec();
    truncated.push(1); // section id, no length bytes
    let error = stamp_embedder_abi(&truncated).expect_err("truncated");
    assert!(error.contains("truncated section length"), "{error}");

    // Oversized LEB: five continuation bytes with the last above 0x0f.
    let mut oversized = WASM_HEADER.to_vec();
    oversized.extend_from_slice(&[1, 0x80, 0x80, 0x80, 0x80, 0x80, 0x10]);
    let error = stamp_embedder_abi(&oversized).expect_err("oversized");
    assert!(error.contains("oversized section length"), "{error}");

    // A section whose length runs past the end of the file.
    let mut exceeds = WASM_HEADER.to_vec();
    exceeds.extend_from_slice(&[1, 0x40, 1, 2, 3]);
    let error = stamp_embedder_abi(&exceeds).expect_err("exceeds");
    assert!(error.contains("section exceeds file"), "{error}");

    // A custom section whose name length exceeds the section body.
    let mut bad_name = WASM_HEADER.to_vec();
    bad_name.extend_from_slice(&[0, 4, 32, b'a', b'b', b'c']);
    let error = stamp_embedder_abi(&bad_name).expect_err("bad name");
    assert!(error.contains("custom section name exceeds section"), "{error}");
}

#[test]
fn the_service_pipelines_the_rust_stamp_not_a_dart_stamper() {
    // Fake-toolchain run: the componentize invocation must carry
    // --no-stamp-abi and the produced artifact must carry the stamp (the
    // Rust writer appended it — the fake componentize never stamps).
    let root = scratch("rust-stamp");
    let source = plugin_source(&root);
    let service = service(&root);
    let output = root.join("out/greet.component.wasm");
    std::fs::create_dir_all(output.parent().expect("out parent")).expect("out dir");

    let outcome = service
        .compile(&source, &output)
        .expect("compile works");
    let log = read_invocations(&root);
    assert!(
        log.contains("--no-stamp-abi"),
        "componentize must assemble unstamped: {log}"
    );
    assert!(
        !log.contains("wasm_tools stamp-abi"),
        "no Dart stamp subprocess: {log}"
    );
    // Standard world: witgen never runs — the pre-generated bindings are
    // staged instead.
    assert!(
        !log.contains("witgen"),
        "witgen must not run for standard-world plugins: {log}"
    );
    let staged = std::fs::read_to_string(
        root.join("work/package/lib/src/generated/plugin_bindings.dart"),
    )
    .expect("staged bindings");
    assert_eq!(staged, "// bindings");
    let bytes = std::fs::read(&outcome.artifact).expect("artifact");
    // Minimal wasm module + the 24-byte Rust stamp:
    // [0, payload=22, name=17, "tina.embedder-abi", 1,0,0,0].
    assert!(bytes.starts_with(&[0x00, b'a', b's', b'm']));
    let stamp = &bytes[bytes.len() - 24..];
    let mut expected = vec![0u8, 22, 17];
    expected.extend_from_slice(b"tina.embedder-abi");
    expected.extend_from_slice(&[1, 0, 0, 0]);
    assert_eq!(stamp, &expected, "the Rust stamp rides the artifact");
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn a_custom_wit_world_is_refused_without_the_launch_flag() {
    let root = scratch("custom-refused");
    let source = plugin_source(&root);
    let service = service(&root); // pins the standard fake world
    // A WIT world that does NOT match the pinned snapshot.
    std::fs::write(
        source.join("wit/plugin.wit"),
        "package tina:other@0.1.0; // custom world",
    )
    .expect("custom wit");
    let output = root.join("out/custom.component.wasm");
    std::fs::create_dir_all(output.parent().expect("out parent")).expect("out dir");
    let failure = service
        .compile(&source, &output)
        .expect_err("a custom world must refuse on the standard path");
    assert_eq!(failure.step, "witgen");
    assert!(
        failure.detail.contains("compile-custom"),
        "the refusal names the consented path: {}",
        failure.detail
    );
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn a_custom_wit_world_runs_witgen_only_with_the_flag() {
    let root = scratch("custom-allowed");
    let source = plugin_source(&root);
    let service = service(&root); // pins the standard fake world
    std::fs::write(
        source.join("wit/plugin.wit"),
        "package tina:other@0.1.0; // custom world",
    )
    .expect("custom wit");
    let _ = (&service, &source);
    let wasm_home = root.join("wasm.dart");
    std::fs::create_dir_all(&wasm_home).expect("wasm home");
    fake_wasm_tools(&root, &wasm_home);
    let service = CompileService::new(CompileServiceConfig {
        dart_sdk: fake_sdk(&root),
        wasm_home,
        work_root: root.join("work"),
        step_timeout: std::time::Duration::from_secs(10),
        bindings_dir: Some(root.join("toolchain/bindings/plugin-component")),
        allow_custom_wit: true,
        allowed_source_roots: Vec::new(),
        componentize_bin: Some(fake_aot_bundle(&root)),
        compiler_library: None,
        isolation_exe: None,
        in_child: false,
    });
    let output = root.join("out/custom.component.wasm");
    std::fs::create_dir_all(output.parent().expect("out parent")).expect("out dir");
    let outcome = service
        .compile_custom(&source, &output)
        .expect("the consented custom path compiles");
    let log = read_invocations(&root);
    assert!(log.contains("witgen"), "the rare path runs witgen: {log}");
    // The generated ABI json flows into componentize.
    assert!(outcome.steps.iter().any(|line| line.starts_with("componentize:")));
    std::fs::remove_dir_all(&root).ok();
}

/// The version guard: the committed pre-generated bindings must pin the
/// CURRENT standard world — changing plugin_probe/plugin.wit without
/// regenerating fails here.
#[test]
fn the_committed_bindings_pin_the_current_standard_world() {
    let source_wit =
        include_bytes!("../testdata/plugin_probe/plugin.wit");
    let pin = include_str!("../toolchain/bindings/plugin-component/world.sha256");
    assert_eq!(
        sha256_hex(source_wit),
        pin.trim(),
        "the bindings snapshot is stale: regenerate host/toolchain/bindings"
    );
    // The bindings and ABI json exist beside the pin.
    let manifest = include_bytes!(
        "../toolchain/bindings/plugin-component/generated/tina_plugin_probe_plugin_component.json"
    );
    assert!(!manifest.is_empty());
}

#[test]
fn inspector_and_legacy_sources_select_their_embedded_bindings() {
    let root = scratch("inspection-world");
    let source = plugin_source(&root);
    let mut config = service_config(&root, std::time::Duration::from_secs(10));
    config.bindings_dir = None;
    config.componentize_bin = Some(fake_aot_bundle(&root));
    let service = CompileService::new(config);
    let output = root.join("greet.component.wasm");
    let wit = source.join("wit/plugin.wit");
    let selection = source.join("wit/world");

    std::fs::write(&wit, include_bytes!("../testdata/wasm_author_slice/plugin/wit/plugin.wit")).unwrap();
    service.compile(&source, &output).expect("pre-inspection source still compiles");
    std::fs::write(&selection, "input-inspector-component\n").unwrap();
    assert!(service.compile(&source, &output).unwrap_err().custom_world_required);

    std::fs::write(&wit, include_bytes!("../testdata/plugin_probe/plugin.wit")).unwrap();
    service.compile(&source, &output).expect("inspector uses the standard compiler");
    let log = read_invocations(&root);
    assert!(log.contains("tina_plugin_probe_plugin_component.json"), "{log}");
    assert!(log.contains("tina_plugin_probe_input_inspector_component.json"), "{log}");
    assert!(!log.contains("wasm_tools witgen"), "{log}");

    std::fs::write(selection, "typo").unwrap();
    assert_eq!(service.compile(&source, &output).unwrap_err().step, "stage-bindings");
    std::fs::remove_dir_all(root).unwrap();
}

/// The containment check fails CLOSED: a path that cannot be
/// canonicalized is not provably inside the root, and a `..`-laden path
/// must never slip the lexical starts_with check via a raw-path fallback
/// (the old fallback answered TRUE for both shapes).
#[test]
fn is_within_fails_closed() {
    let root = scratch("is-within");
    let inside = root.join("inside.txt");
    std::fs::write(&inside, b"x").expect("inside file");
    assert!(tina_wasm_host::compile_service::is_within(&inside, &root));

    let outside = scratch("is-within-outside");
    let outside_file = outside.join("out.txt");
    std::fs::write(&outside_file, b"x").expect("outside file");
    assert!(!tina_wasm_host::compile_service::is_within(
        &outside_file, &root
    ));

    // Fail CLOSED: an unresolvable path (missing file) is not provably
    // inside — the old raw-path fallback answered TRUE here.
    assert!(!tina_wasm_host::compile_service::is_within(
        &root.join("does-not-exist"),
        &root
    ));
    // A `..`-laden path must not slip the check via the raw fallback
    // either.
    assert!(!tina_wasm_host::compile_service::is_within(
        &root.join("..").join("is-within-escape"),
        &root
    ));

    std::fs::remove_dir_all(&root).ok();
    std::fs::remove_dir_all(&outside).ok();
}

/// The vendored `wasm_components` (the add-on path's runtime package) is
/// pinned as a whole: sha256 over the sorted per-file digests
/// (host/toolchain/dart-packages/README.md).
#[test]
fn the_embedded_wasm_components_are_pinned() {
    const PINNED_TREE: &str =
        "49d7931c859a95ab9f6a6ce30b66a10745d9bd9f03f068fee67106d53ff5680b";
    let package = Path::new(env!("CARGO_MANIFEST_DIR")).join("toolchain/dart-packages/wasm_components");
    // The README's recipe: the files sorted BY PATH (the recipe sorts
    // `find`'s output), each rendered as "<sha256 of file>  <relative
    // path>" and newline-terminated, hashed as one stream.
    let mut files: Vec<(String, String)> = Vec::new();
    fn walk(dir: &Path, package: &Path, files: &mut Vec<(String, String)>) {
        for entry in std::fs::read_dir(dir).expect("read_dir") {
            let path = entry.expect("entry").path();
            if path.is_dir() {
                walk(&path, package, files);
            } else {
                let bytes = std::fs::read(&path).expect("file");
                files.push((
                    path.strip_prefix(package)
                        .expect("under the package")
                        .to_string_lossy()
                        .into_owned(),
                    sha256_hex(&bytes),
                ));
            }
        }
    }
    walk(&package, &package, &mut files);
    files.sort();
    let lines: Vec<String> = files
        .iter()
        .map(|(path, digest)| format!("{digest}  {path}"))
        .collect();
    assert_eq!(
        sha256_hex(format!("{}\n", lines.join("\n")).as_bytes()),
        PINNED_TREE,
        "the vendored wasm_components changed: update the README's digest and this pin together");
    // And what the host embedded is this directory: every file is in the
    // table the service materializes, with these bytes.
    let root = scratch("wasm-components-pin");
    let service = CompileService::new(CompileServiceConfig {
        work_root: root.clone(),
        ..CompileServiceConfig::default()
    });
    let materialized = service.wasm_components_root_for_test().expect("materialized");
    for (relative, digest) in &files {
        assert_eq!(
            sha256_hex(&std::fs::read(materialized.join(relative)).expect("materialized file")),
            *digest,
            "{relative}"
        );
    }
}

/// The embedded `runtime_helpers.wasm` (the add-on path's componentizer
/// runtime) is pinned by sha256.
#[test]
fn the_embedded_runtime_helpers_are_pinned() {
    const PINNED: &str = "ba527d99755b34e96f2613437d11a22426a5376c1ccf09240fa42b988383f84d";
    let bytes = std::fs::read(
        Path::new(env!("CARGO_MANIFEST_DIR")).join("toolchain/assets/runtime_helpers.wasm"),
    )
    .expect("runtime_helpers.wasm");
    assert_eq!(sha256_hex(&bytes), PINNED);
    assert!(bytes.starts_with(b"\0asm"), "a core module");
}
