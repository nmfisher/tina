//! The wasm authoring vertical slice: write a Dart plugin, compile it HERE,
//! load it into the host's real registry, unload it through the dispose
//! lifecycle, recompile with a change, reload, and prove the generation
//! counter advanced.
//!
//! Two tests:
//!
//! * `committed_greet_fixture_loads_runs_and_releases` — plain `cargo test`
//!   everywhere: the committed `greet.component.wasm` fixture loads through
//!   the real boundary, greets, and releases.
//! * `authored_plugin_writes_compiles_loads_unloads_recompiles_reloads` —
//!   needs the toolchain (pinned Dart 3.14 SDK + a wasm.dart checkout with
//!   `pkg/wasm_tools`); it skips with a loud line when either is absent, so
//!   plain `cargo test` never flakes CI:
//!
//! ```sh
//! cargo test --offline --test wasm_author_slice
//! ```
//!
//! The toolchain roots are `TINA_STABLE_DART_SDK` and `TINA_WASM_DART_HOME`
//! (defaults `~/stable-sdk/dart-sdk`, `~/wasm.dart`); set
//! `TINA_WASM_AUTHOR_SLICE=require` to turn a missing toolchain into a
//! failure instead of a skip.

use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Arc;
use std::time::{Duration, Instant};

use tina_wasm_host::plugin_loader::{
    plugin_engine_config, verify_embedder_abi, EchoBroker, PluginBoundary, PluginLimits,
    PluginPolicy,
};
use tina_wasm_host::tina_plugin::{plugin_engine, TinaPluginRuntime};

const PLUGIN_ID: &str = "example/greet";
const GREETING_V1: &str = "'Hello, $name'";
const GREETING_V2: &str = "'Hello again, $name!'";

struct Toolchain {
    dart_sdk: PathBuf,
    wasm_home: PathBuf,
}

/// The same skip pattern as the browser smoke test: absent toolchain, loud
/// skip. `TINA_WASM_AUTHOR_SLICE=require` flips the skip into a failure.
fn toolchain() -> Option<Toolchain> {
    let home = std::env::var("HOME").unwrap_or_default();
    let dart_sdk = std::env::var_os("TINA_STABLE_DART_SDK")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(&home).join("stable-sdk/dart-sdk"));
    let wasm_home = std::env::var_os("TINA_WASM_DART_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(&home).join("wasm.dart"));
    let present = dart_sdk.join("bin/dart").is_file()
        && wasm_home
            .join("pkg/wasm_tools/bin/wasm_tools.dart")
            .is_file();
    if present {
        return Some(Toolchain {
            dart_sdk,
            wasm_home,
        });
    }
    let message = format!(
        "skipping: no authoring toolchain (dart: {:?}, wasm.dart: {:?}); \
         set TINA_STABLE_DART_SDK / TINA_WASM_DART_HOME",
        dart_sdk, wasm_home
    );
    if std::env::var_os("TINA_WASM_AUTHOR_SLICE").as_deref() == Some(std::ffi::OsStr::new("require"))
    {
        panic!("{message}");
    }
    eprintln!("{message}");
    None
}

/// A writable copy of the plugin fixture plus its build script paths.
struct SliceWorkspace {
    root: PathBuf,
    plugin_dir: PathBuf,
}

impl Drop for SliceWorkspace {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

fn slice_workspace(label: &str) -> SliceWorkspace {
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("testdata/wasm_author_slice");
    let root = std::env::temp_dir().join(format!(
        "tina-wasm-author-slice-{}-{}",
        label,
        std::process::id()
    ));
    let plugin_dir = root.join("plugin");
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(&plugin_dir).expect("scratch plugin dir");
    copy_dir(&fixture.join("plugin"), &plugin_dir);
    SliceWorkspace { root, plugin_dir }
}

fn copy_dir(from: &Path, to: &Path) {
    for entry in std::fs::read_dir(from).expect("fixture dir readable") {
        let entry = entry.expect("fixture entry");
        let target = to.join(entry.file_name());
        if entry.file_type().expect("fixture entry type").is_dir() {
            std::fs::create_dir_all(&target).expect("scratch subdir");
            copy_dir(&entry.path(), &target);
        } else {
            std::fs::copy(entry.path(), &target).expect("scratch file");
        }
    }
}

/// Runs the committed compile-chain script. Returns the built bytes and the
/// wall-clock time of one full compile (the in-session recompile datum).
fn build(
    toolchain: &Toolchain,
    workspace: &SliceWorkspace,
    output: &Path,
) -> (Vec<u8>, Duration) {
    let script = Path::new(env!("CARGO_MANIFEST_DIR")).join("tool/build_plugin.sh");
    let started = Instant::now();
    let result = Command::new(&script)
        .arg(&workspace.plugin_dir)
        .arg(output)
        .env("TINA_STABLE_DART_SDK", &toolchain.dart_sdk)
        .env("TINA_WASM_DART_HOME", &toolchain.wasm_home)
        // Parallel tests each get their own scratch: the script's work
        // directory is single-writer by design (byte-reproducible builds).
        .env("TINA_PLUGIN_BUILD_WORK", workspace.root.join("build-work"))
        .output()
        .expect("build_plugin.sh runs");
    let elapsed = started.elapsed();
    assert!(
        result.status.success(),
        "build_plugin.sh failed ({elapsed:?}):\n{}",
        String::from_utf8_lossy(&result.stderr)
    );
    eprintln!(
        "authoring slice: full compile chain took {elapsed:?} ({output:?})"
    );
    (std::fs::read(output).expect("built component"), elapsed)
}

/// Rewrites the greeting line in the guest source, as a plugin author would.
fn recompile_with_new_greeting(workspace: &SliceWorkspace) {
    let source = workspace.plugin_dir.join("bin/greet.dart");
    let text = std::fs::read_to_string(&source).expect("greet.dart readable");
    let patched = text.replace(GREETING_V1, GREETING_V2);
    assert_ne!(patched, text, "greeting line not found in greet.dart");
    std::fs::write(&source, patched).expect("greet.dart rewritten");
}

fn policy() -> PluginPolicy {
    // greet imports the engine-service interface (the probe world demands
    // it) but grants itself no calls.
    PluginPolicy {
        allow_engine_service_import: true,
        allow_engine_service_call: false,
    }
}

fn boundary() -> PluginBoundary {
    let engine =
        wasmtime::Engine::new(&plugin_engine_config()).expect("plugin engine");
    PluginBoundary::new(engine, Arc::new(EchoBroker)).expect("plugin boundary")
}

fn frame(session: &str) -> tina_wasm_host::plugin_loader::PluginCallFrame {
    tina_wasm_host::plugin_loader::PluginCallFrame {
        session_id: session.into(),
        model: "slice-model".into(),
    }
}

#[test]
fn committed_greet_fixture_loads_runs_and_releases() {
    let bytes = include_bytes!("../testdata/wasm_author_slice/greet.component.wasm");
    verify_embedder_abi(bytes).expect("the committed fixture carries the ABI stamp");
    let mut boundary = boundary();
    let handle = boundary.load(bytes, policy()).expect("fixture loads");
    let descriptor = boundary.describe(handle).expect("fixture describes");
    assert_eq!(descriptor.id, PLUGIN_ID);
    let answer = boundary
        .run(handle, "slice")
        .expect("fixture runs")
        .expect("greet answers ok");
    assert_eq!(answer, "Hello, slice");
    boundary.retire(handle).expect("fixture unloads");
    let stats = boundary.stats();
    assert_eq!(stats.release_calls, 1, "release-plugin ran on unload");
    assert_eq!(stats.legacy_unloads, 0, "not a legacy artifact");
    assert_eq!(stats.instances_alive, 0, "teardown freed the instance");
}

#[test]
fn authored_plugin_writes_compiles_loads_unloads_recompiles_and_reloads() {
    let Some(toolchain) = toolchain() else {
        return;
    };
    let workspace = slice_workspace("boundary");
    let v1_path = workspace.root.join("greet-v1.component.wasm");
    let v2_path = workspace.root.join("greet-v2.component.wasm");

    // 1-2. write (fixture) + compile HERE.
    let (v1, first_build) = build(&toolchain, &workspace, &v1_path);
    verify_embedder_abi(&v1).expect("the freshly compiled component is ABI-stamped");

    // 3. load + greet through the real boundary.
    let mut boundary = boundary();
    let handle_v1 = boundary.load(&v1, policy()).expect("v1 loads");
    let descriptor = boundary.describe(handle_v1).expect("v1 describes");
    assert_eq!(descriptor.id, PLUGIN_ID);
    let answer = boundary
        .run(handle_v1, "Tina")
        .expect("v1 runs")
        .expect("greet answers ok");
    assert_eq!(answer, "Hello, Tina", "the authored greeting flows through");

    // 4. unload via the dispose lifecycle: the guest's release-plugin export
    //    is invoked exactly once.
    boundary.retire(handle_v1).expect("v1 unloads");
    let stats = boundary.stats();
    assert_eq!(stats.release_calls, 1, "release-plugin ran on unload");
    assert_eq!(stats.legacy_unloads, 0, "the guest implements release-plugin");
    assert!(
        boundary.run(handle_v1, "Tina").is_err(),
        "the unloaded handle must be stale"
    );

    // 5. recompile with a change, reload, assert the NEW answer on the SAME
    //    boundary.
    recompile_with_new_greeting(&workspace);
    let (v2, second_build) = build(&toolchain, &workspace, &v2_path);
    assert_ne!(v1, v2, "a greeting change must change the artifact");
    let handle_v2 = boundary.load(&v2, policy()).expect("v2 loads");
    let answer = boundary
        .run(handle_v2, "Tina")
        .expect("v2 runs")
        .expect("greet answers ok");
    assert_eq!(
        answer, "Hello again, Tina!",
        "the reloaded plugin serves the new behavior"
    );
    boundary.retire(handle_v2).expect("v2 unloads");
    let stats = boundary.stats();
    assert_eq!(stats.release_calls, 2, "one graceful unload per generation");
    eprintln!(
        "authoring slice: build v1 {first_build:?}, rebuild v2 {second_build:?} \
         — in-session recompile is viable at this cost"
    );
}

/// The lease-level generation proof: the runtime registry (the object the
/// Dart engine side drives) exposes generations publicly, and
/// `watching_artifact` re-reads the file on every open — the compile-on-load
/// dev loop the slice feeds.
#[test]
fn runtime_registry_generations_advance_across_a_rebuild() {
    let Some(toolchain) = toolchain() else {
        return;
    };
    let workspace = slice_workspace("runtime");
    let artifact = workspace.root.join("greet-runtime.component.wasm");

    // Generation 1: authored v1 — build BEFORE the watching runtime exists
    // (watching_artifact reads the artifact eagerly).
    let (v1, _) = build(&toolchain, &workspace, &artifact);
    let engine = plugin_engine().expect("engine");
    let limits = || PluginLimits {
        call_deadline: Duration::from_secs(10),
        ..PluginLimits::default()
    };
    let runtime =
        TinaPluginRuntime::watching_artifact(engine, artifact.clone(), false, limits())
            .expect("watching runtime");
    let lease1 = runtime.open().expect("first open");
    let (_, generation1) = runtime
        .instance_info(&lease1)
        .expect("live lease carries its generation");
    let section = runtime
        .on_prompt(&lease1, frame("slice-session"))
        .expect("v1 prompt");
    assert_eq!(section, "Hello, prompt");
    runtime.close(&lease1).expect("graceful dispose");
    assert_eq!(
        runtime.disposed_generation_of(&lease1),
        Some(generation1),
        "the disposed lease remembers its generation"
    );
    assert_eq!(runtime.stats().release_calls, 1);
    assert_eq!(runtime.stats().legacy_unloads, 0);

    // Recompile with a change; the same runtime picks the new bytes up on
    // open (watching_artifact).
    recompile_with_new_greeting(&workspace);
    let (v2, _) = build(&toolchain, &workspace, &artifact);
    assert_ne!(v1, v2);
    let lease2 = runtime.open().expect("second open");
    let (_, generation2) = runtime
        .instance_info(&lease2)
        .expect("reloaded lease carries its generation");
    assert_eq!(
        generation2,
        generation1 + 1,
        "GENERATION COUNTER ADVANCED across the rebuild"
    );
    let section = runtime
        .on_prompt(&lease2, frame("slice-session"))
        .expect("v2 prompt");
    assert_eq!(
        section, "Hello again, prompt!",
        "the new generation serves the new behavior"
    );

    // The old generation is gone: using the disposed lease is a loud
    // post-Disposed violation, denied before any guest code runs.
    assert!(
        matches!(
            runtime.on_prompt(&lease1, frame("slice-session")),
            Err(tina_wasm_host::tina_plugin::TinaPluginError::Denied)
        ),
        "the old generation's lease must be dead"
    );
    runtime.close(&lease2).expect("second dispose");
    assert_eq!(runtime.disposed_generation_of(&lease2), Some(generation2));
    assert_eq!(runtime.stats().release_calls, 2);
    assert_eq!(runtime.stats().instances_alive, 0, "all generations torn down");
}
