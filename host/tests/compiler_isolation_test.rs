//! Process isolation for the compiler add-on, against STUB children: the
//! parent's side of the protocol (`--internal-compile`, the result file,
//! the timeout) is exercised with scripts standing in for the re-exec'd
//! host, so `cargo test` needs no add-on and no SDK — and the central
//! property is directly asserted: a child that hangs, crashes or fails
//! leaves the parent alive and reporting.
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use tina_wasm_host::compile_service::{
    CompileService, CompileServiceConfig, DEFAULT_STEP_TIMEOUT,
};

static UNIQUE: AtomicU64 = AtomicU64::new(0);

fn scratch(label: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "tina-compiler-isolation-{label}-{}-{}",
        std::process::id(),
        UNIQUE.fetch_add(1, Ordering::Relaxed)
    ));
    std::fs::create_dir_all(&dir).expect("scratch dir");
    dir
}

/// A minimal plugin source: enough for the pipeline's staging and entry
/// discovery; the add-on path returns to the child before any of it matters
/// in the parent, and the in-process refusals happen at pub-get / witgen.
fn plugin_source(root: &Path, extra_dependency: bool) -> PathBuf {
    let source = root.join("plugin");
    std::fs::create_dir_all(source.join("bin")).expect("bin");
    std::fs::create_dir_all(source.join("wit")).expect("wit");
    std::fs::write(source.join("bin/main.dart"), "void main() {}\n").expect("entry");
    std::fs::write(source.join("wit/plugin.wit"), "package other; world w {}\n").expect("wit");
    let pubspec = if extra_dependency {
        "name: needs_pub\nenvironment:\n  sdk: ^3.5.0\ndependencies:\n  path: ^1.9.0\n"
    } else {
        "name: standard_shape\nenvironment:\n  sdk: ^3.5.0\n"
    };
    std::fs::write(source.join("pubspec.yaml"), pubspec).expect("pubspec");
    source
}

/// The stub child: records its argv, then behaves as `$STUB_DIR/mode` says.
///   ok     — writes the output file and a success result
///   fail   — writes a failure result (compiler_missing: true)
///   crash  — exits 3 with a message, no result (a dead VM)
///   hang   — sleeps far past any step timeout
fn stub_child(root: &Path, mode: &'static str) -> PathBuf {
    let stub = root.join("child.sh");
    std::fs::write(root.join("mode"), mode).expect("mode");
    std::fs::write(
        &stub,
        r#"#!/bin/bash
# A stand-in for `tina-wasm-host --internal-compile`: same protocol, scripted.
dir="$(cd "$(dirname "$0")" && pwd)"
printf '%s\n' "$*" >> "$dir/invocations"
source=""; output=""; result=""
while [ $# -gt 0 ]; do
  case "$1" in
    --source) source="$2"; shift 2 ;;
    --output) output="$2"; shift 2 ;;
    --result) result="$2"; shift 2 ;;
    *) shift ;;
  esac
done
case "$(cat "$dir/mode")" in
  ok)
    printf 'stub-component' > "$output"
    printf '{"ok":true,"artifact":"%s","sha256":"%s","duration_ms":1,"steps":["stub: 1 ms"]}' \
      "$output" "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" > "$result"
    echo "stub: dart2wasm diagnostics on stderr" >&2
    ;;
  fail)
    printf '{"ok":false,"step":"dart2wasm","detail":"stub: dart2wasm exited with code 254","custom_world_required":false,"compiler_missing":true}' > "$result"
    ;;
  crash)
    echo "stub: the Dart VM died" >&2
    exit 3
    ;;
  hang)
    sleep 120
    ;;
esac
"#,
    )
    .expect("stub script");
    let mut permissions = std::fs::metadata(&stub).expect("stub metadata").permissions();
    #[allow(clippy::permissions_set_readonly_false)]
    permissions.set_readonly(false);
    std::fs::set_permissions(&stub, permissions).expect("stub executable");
    Command::new("chmod").arg("+x").arg(&stub).status().expect("chmod");
    stub
}

fn addon_config(root: &Path, stub: &Path, timeout: Duration) -> CompileServiceConfig {
    CompileServiceConfig {
        // No dev toolchain: the add-on path.
        dart_sdk: PathBuf::new(),
        wasm_home: PathBuf::new(),
        work_root: root.join("work"),
        step_timeout: timeout,
        bindings_dir: None,
        allow_custom_wit: false,
        allowed_source_roots: Vec::new(),
        componentize_bin: None,
        compiler_library: Some(root.join("libtina_dart_compiler.so")),
        isolation_exe: Some(stub.to_path_buf()),
        in_child: false,
    }
}

fn invocations(root: &Path) -> Vec<String> {
    std::fs::read_to_string(root.join("invocations"))
        .unwrap_or_default()
        .lines()
        .map(str::to_owned)
        .collect()
}

#[test]
fn the_addon_path_runs_in_a_child_and_reads_its_result() {
    let root = scratch("ok");
    let stub = stub_child(&root, "ok");
    let source = plugin_source(&root, false);
    let output = root.join("out/plugin.component.wasm");
    let service = CompileService::new(addon_config(&root, &stub, DEFAULT_STEP_TIMEOUT));
    let outcome = service.compile(&source, &output).expect("the child's success");
    assert_eq!(outcome.artifact, output);
    assert_eq!(outcome.sha256, "a".repeat(64));
    assert_eq!(outcome.steps, vec!["stub: 1 ms"], "the child's timings travel back");
    assert_eq!(
        std::fs::read_to_string(&output).unwrap(),
        "stub-component",
        "the child wrote the artifact at the path it was given"
    );
    // The protocol as the child saw it: every path absolute, the library
    // and the work root forwarded, no --custom on the standard path.
    let invocations = invocations(&root);
    assert_eq!(invocations.len(), 1);
    let args = invocations[0].split_whitespace().collect::<Vec<_>>();
    assert_eq!(args[0], "--internal-compile");
    for (flag, value) in [
        ("--source", source.to_string_lossy().into_owned()),
        ("--output", output.to_string_lossy().into_owned()),
        ("--compiler-lib", root.join("libtina_dart_compiler.so").to_string_lossy().into_owned()),
        ("--work-root", root.join("work").to_string_lossy().into_owned()),
    ] {
        let position = args.iter().position(|a| *a == flag).unwrap_or_else(|| panic!("{flag} forwarded"));
        assert_eq!(args[position + 1], value, "{flag} value");
    }
    assert!(args.iter().all(|a| *a != "--custom"), "the standard path is not --custom");
    assert!(args.iter().any(|a| *a == "--result"), "the result file is named");
    assert!(
        !root.join("out/plugin.compile-result.json").exists(),
        "the result file is consumed"
    );
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn a_failing_child_surfaces_its_detail_and_flags() {
    let root = scratch("fail");
    let stub = stub_child(&root, "fail");
    let source = plugin_source(&root, false);
    let service = CompileService::new(addon_config(&root, &stub, DEFAULT_STEP_TIMEOUT));
    let failure = service.compile(&source, &root.join("out/component.wasm")).expect_err("the child failed");
    assert!(failure.compiler_missing, "the child's flag travels back");
    assert!(!failure.custom_world_required);
    assert_eq!(failure.step, "dart2wasm");
    assert!(
        failure.detail.contains("dart2wasm") && failure.detail.contains("254"),
        "the child's detail travels back: {}",
        failure.detail
    );
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn a_crashed_child_is_a_failure_not_a_dead_host() {
    let root = scratch("crash");
    let stub = stub_child(&root, "crash");
    let source = plugin_source(&root, false);
    let service = CompileService::new(addon_config(&root, &stub, DEFAULT_STEP_TIMEOUT));
    let failure = service.compile(&source, &root.join("out/component.wasm")).expect_err("the child died");
    assert!(!failure.compiler_missing);
    assert!(failure.detail.contains("died"), "{}", failure.detail);
    assert!(failure.detail.contains("the Dart VM died"), "the child's stderr is in the detail: {}", failure.detail);
    // The parent is this process: it is demonstrably still running.
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn a_hung_child_dies_by_timeout_with_the_parent_alive() {
    let root = scratch("hang");
    let stub = stub_child(&root, "hang");
    let source = plugin_source(&root, false);
    let started = Instant::now();
    {
        let service = CompileService::new(addon_config(&root, &stub, Duration::from_secs(1)));
        let failure = service.compile(&source, &root.join("out/component.wasm")).expect_err("the child hung");
        assert!(failure.detail.contains("timed out after"), "{}", failure.detail);
        assert!(failure.detail.contains("--internal-compile"), "the command is named: {}", failure.detail);
    }
    assert!(started.elapsed() < Duration::from_secs(20), "the timeout, not the sleep, ended the wait");
    // The parent is alive and the next compile works (a fresh child).
    std::fs::write(root.join("mode"), "ok").expect("mode");
    let service = CompileService::new(addon_config(&root, &stub, DEFAULT_STEP_TIMEOUT));
    service.compile(&source, &root.join("out/component.wasm")).expect("alive after the kill");
    assert_eq!(invocations(&root).len(), 2, "two children were spawned");
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn without_a_library_the_parent_never_spawns() {
    let root = scratch("no-lib");
    let stub = stub_child(&root, "ok");
    let source = plugin_source(&root, false);
    let mut config = addon_config(&root, &stub, DEFAULT_STEP_TIMEOUT);
    config.compiler_library = None;
    let service = CompileService::new(config);
    let failure = service.compile(&source, &root.join("out/component.wasm")).expect_err("no toolchain");
    assert!(failure.compiler_missing, "the distinct marker for the consent flow");
    assert_eq!(failure.step, "dart2wasm");
    assert!(invocations(&root).is_empty(), "no child without a library to hand it");
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn the_dev_toolchain_takes_precedence_over_isolation() {
    // With a dart_sdk configured, the parent runs the subprocess pipeline
    // itself: the isolation_exe is never spawned (the fake SDK here fails
    // late, which is enough to prove the child stayed out of it).
    let root = scratch("dev");
    let stub = stub_child(&root, "ok");
    let source = plugin_source(&root, false);
    let mut config = addon_config(&root, &stub, DEFAULT_STEP_TIMEOUT);
    config.dart_sdk = root.join("no-such-sdk");
    let service = CompileService::new(config);
    let failure = service.compile(&source, &root.join("out/component.wasm")).expect_err("the fake SDK cannot run");
    assert!(!failure.compiler_missing);
    assert!(invocations(&root).is_empty(), "the dev path never isolates");
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn the_child_refuses_what_only_the_dev_toolchain_can_do() {
    // In the child (in_child = true, the library named), the pipeline runs
    // in-process and refuses, with the way out, the two paths that need
    // `dart`: a pubspec beyond the standard shape (pub get) and a custom
    // WIT world (witgen).
    let root = scratch("refusals");
    let mut config = addon_config(&root, &root.join("unused"), DEFAULT_STEP_TIMEOUT);
    config.in_child = true;
    config.allow_custom_wit = true;
    let service = CompileService::new(config);

    let pub_get = plugin_source(&root, true);
    let failure = service.compile(&pub_get, &root.join("out/a.component.wasm")).expect_err("needs pub get");
    assert_eq!(failure.step, "pub-get");
    assert!(failure.detail.contains("--plugin-compile-dart-sdk"), "{}", failure.detail);

    // The custom-world path's pub-get (witgen needs wasm_tools resolved)
    // comes first in the pipeline, so that is where the add-on child
    // refuses it — naming witgen as the reason.
    let custom = plugin_source(&root, false);
    let failure = service.compile_custom(&custom, &root.join("out/b.component.wasm")).expect_err("custom world");
    assert_eq!(failure.step, "pub-get");
    assert!(failure.detail.contains("witgen") && failure.detail.contains("--plugin-compile-dart-sdk"), "{}", failure.detail);
    assert!(invocations(&root).is_empty(), "in the child, nothing spawns");
    std::fs::remove_dir_all(&root).ok();
}
