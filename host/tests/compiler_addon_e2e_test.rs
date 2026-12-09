//! The gated end-to-end: a plugin compiled, loaded, called, recompiled,
//! reloaded and unloaded with ONLY `tina-wasm-host` + the compiler add-on —
//! no SDK flags, no wasm.dart checkout, no dev overrides. The real host
//! binary is the isolation child (`CARGO_BIN_EXE_tina-wasm-host`), the real
//! add-on is `TINA_DART_COMPILER_LIB` (built by
//! `host/toolchain/build_dart_embedder.sh --with-compiler`); the Dart VM
//! runs inside the child, never in this test process.
//!
//! Skipped (with a note) unless `TINA_DART_COMPILER_LIB` names the library.
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use tina_wasm_host::compile_service::CompileServiceConfig;
use tina_wasm_host::plugin_registry_admin::MultiPluginRegistry;

static UNIQUE: AtomicU64 = AtomicU64::new(0);

fn scratch(label: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "tina-compiler-addon-e2e-{label}-{}-{}",
        std::process::id(),
        UNIQUE.fetch_add(1, Ordering::Relaxed)
    ));
    std::fs::create_dir_all(&dir).expect("scratch dir");
    dir
}

fn copy_dir(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).expect("dir");
    for entry in std::fs::read_dir(from).expect("read_dir") {
        let entry = entry.expect("entry");
        let target = to.join(entry.file_name());
        if entry.file_type().expect("file type").is_dir() {
            copy_dir(&entry.path(), &target);
        } else {
            std::fs::copy(entry.path(), &target).expect("copy");
        }
    }
}

fn frame(session: &str) -> tina_wasm_host::plugin_loader::PluginCallFrame {
    tina_wasm_host::plugin_loader::PluginCallFrame {
        session_id: session.into(),
        model: "addon-model".into(),
    }
}

fn addon_config(root: &Path, library: &Path) -> CompileServiceConfig {
    CompileServiceConfig {
        // Nothing dev about it: no SDK, no checkout.
        dart_sdk: PathBuf::new(),
        wasm_home: PathBuf::new(),
        work_root: root.join("work"),
        step_timeout: Duration::from_secs(300),
        bindings_dir: None,
        allow_custom_wit: false,
        allowed_source_roots: Vec::new(),
        componentize_bin: None,
        compiler_library: Some(library.to_path_buf()),
        // The real binary, re-exec'd exactly as the shipped host would.
        isolation_exe: Some(PathBuf::from(env!("CARGO_BIN_EXE_tina-wasm-host"))),
        in_child: false,
    }
}

#[test]
fn compile_load_call_recompile_reload_unload_with_only_the_host_and_the_addon() {
    let Some(library) = std::env::var_os("TINA_DART_COMPILER_LIB").map(PathBuf::from) else {
        eprintln!("skipping: set TINA_DART_COMPILER_LIB to a built libtina_dart_compiler");
        return;
    };
    assert!(library.is_file(), "TINA_DART_COMPILER_LIB={} is not a file", library.display());

    let root = scratch("e2e");
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("testdata/wasm_author_slice/plugin");
    let source = root.join("plugin");
    copy_dir(&fixture, &source);
    let registry = MultiPluginRegistry::new(
        root.join("consent.json"),
        Some(addon_config(&root, &library)),
    )
    .with_allowed_artifact_roots(vec![root.to_path_buf()]);

    // 1. Trusted compile, in the isolated child.
    let started = std::time::Instant::now();
    let outcome = registry.compile(&source).expect("the add-on compiles the fixture");
    eprintln!("add-on compile: {:?} ({})", started.elapsed(), outcome.artifact.display());
    assert_eq!(outcome.sha256.len(), 64);
    let bytes = std::fs::read(&outcome.artifact).expect("artifact");
    assert!(bytes.starts_with(b"\0asm"), "a component: {:?}", &bytes[..4]);

    // 2. Load, prompt, tool call.
    let view = registry
        .load("greet", &outcome.artifact, &[], "local")
        .expect("the freshly compiled component loads");
    assert_eq!(view.plugin_id, "example/greet");
    assert_eq!(registry.prompt("greet", frame("addon-session")).expect("prompt"), "Hello, prompt");
    let tools = registry.list_tools().expect("tools");
    assert_eq!(tools.len(), 1, "the fixture declares exactly echo");
    assert_eq!(tools[0].0, "greet__echo");
    let output = registry
        .execute_tool("greet__echo", r#"{"text":"through the add-on"}"#)
        .expect("no registry error")
        .expect("echo answers ok");
    assert_eq!(output, "echo: through the add-on");

    // 3. Recompile with a change; reload; the generation advances and the
    //    plugin serves the NEW behavior.
    let greet = source.join("bin/greet.dart");
    let text = std::fs::read_to_string(&greet).expect("greet.dart");
    let patched = text.replace("'Hello, $name'", "'Hello again, $name!'");
    assert_ne!(patched, text);
    std::fs::write(&greet, patched).expect("greeting rewritten");
    let outcome2 = registry.compile(&source).expect("second add-on compile");
    assert_ne!(outcome2.sha256, outcome.sha256, "the rebuild differs");
    let view = registry.reload("greet").expect("reload after recompile");
    assert_eq!(view.generation, 2, "generation advanced across the rebuild");
    assert_eq!(view.artifact_hash, outcome2.sha256);
    assert_eq!(
        registry.prompt("greet", frame("addon-session")).expect("v2 prompt"),
        "Hello again, prompt!"
    );

    // 4. Unload removes the tools.
    registry.unload("greet").expect("final unload");
    assert!(registry.list_tools().expect("tools after unload").is_empty());

    // Determinism of the isolated path: the same source compiles to the
    // same bytes again (the staged paths are fixed; nothing of the child
    // — pid, timing — leaks into the artifact).
    let outcome3 = registry.compile(&source).expect("third add-on compile");
    assert_eq!(outcome3.sha256, outcome2.sha256, "byte-identical rebuild");

    // The host process (this test) never loaded the add-on: it is not in
    // its dynamic section, and the compile happened in children.
    let maps = std::fs::read_to_string("/proc/self/maps").unwrap_or_default();
    assert!(
        !maps.contains("libtina_dart_compiler"),
        "the add-on must not be mapped into the parent"
    );

    std::fs::remove_dir_all(&root).ok();
}
