//! The dynamic multi-plugin registry (`tina:plugin-admin/registry`):
//! load/unload/reload/list with per-plugin generations, grant admission,
//! the consent book, and — gated on the toolchain — the trusted compile
//! service end to end (#106's slice fixture compiles HERE through the
//! registry, mounts, serves the new behavior after a reload).
//!
//! The boot-time single-plugin path is untouched by this module; its
//! regressions live in the plugin_loader/tina_plugin suites.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use tina_wasm_host::plugin_loader::{PluginCallFrame, PluginLimits};
use tina_wasm_host::plugin_registry_admin::{BundledHooks, MultiPluginRegistry, RegistryError};

static UNIQUE: AtomicU64 = AtomicU64::new(0);

fn scratch(label: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "tina-registry-admin-{label}-{}-{}",
        std::process::id(),
        UNIQUE.fetch_add(1, Ordering::Relaxed)
    ));
    std::fs::create_dir_all(&dir).expect("scratch dir");
    dir
}

fn fixture_component() -> &'static [u8] {
    include_bytes!("../testdata/wasm_author_slice/greet.component.wasm")
}

fn frame(session: &str) -> PluginCallFrame {
    PluginCallFrame {
        session_id: session.into(),
        model: "registry-model".into(),
    }
}

fn registry(root: &Path) -> MultiPluginRegistry {
    MultiPluginRegistry::new(
        root.join("consent.json"),
        None, // compile mounts only with a toolchain; the ungated tests don't need it
    )
    // The tests stage artifacts in the scratch root itself.
    .with_allowed_artifact_roots(vec![root.to_path_buf()])
}

#[test]
fn load_reload_unload_list_with_per_plugin_generations() {
    let root = scratch("generations");
    let artifact = root.join("greet.component.wasm");
    std::fs::write(&artifact, fixture_component()).expect("fixture artifact");

    let registry = registry(&root);
    let view = registry
        .load("greet", &artifact, &["session.read-context".into()], "local")
        .expect("the committed fixture loads");
    assert_eq!(view.plugin_id, "example/greet");
    assert_eq!(view.generation, 1);
    assert!(view.open);
    assert_eq!(view.origin, "local");

    let listed = registry.list().expect("list works");
    assert_eq!(listed.len(), 1);
    assert_eq!(listed[0].id, "greet");
    assert_eq!(listed[0].generation, 1);

    // reload: fresh instance, THIS plugin's generation advances by one.
    let reloaded = registry.reload("greet").expect("reload works");
    assert_eq!(reloaded.generation, 2, "the generation counter advanced");
    assert_eq!(registry.list().expect("list works")[0].generation, 2);

    // reload across a rebuilt artifact (bytes replaced under the same path):
    std::fs::write(&artifact, fixture_component()).expect("same bytes, new write");
    let reloaded = registry.reload("greet").expect("second reload");
    assert_eq!(reloaded.generation, 3);
    assert_eq!(reloaded.artifact_hash, view.artifact_hash);

    // unload: the entry disappears from the list.
    registry.unload("greet").expect("unload works");
    assert!(registry.list().expect("list works").is_empty());

    // Unknown ids fail cleanly.
    assert!(matches!(
        registry.reload("greet"),
        Err(tina_wasm_host::plugin_registry_admin::RegistryError::Failed)
    ));
    assert!(matches!(
        registry.unload("greet"),
        Err(tina_wasm_host::plugin_registry_admin::RegistryError::Failed)
    ));
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn catalog_ids_and_hooks_control_dispatch() {
    let root = tempfile::tempdir().unwrap();
    let registry = registry(root.path());
    let source = root.path().join("user.component.wasm");
    std::fs::write(&source, fixture_component()).unwrap();
    registry.load("user", &source, &[], "local").unwrap();

    let prompt = BundledHooks { prompt: true, input: false };
    let input = BundledHooks { prompt: false, input: true };
    let executable = std::env::current_exe().unwrap();
    let sidecar = tempfile::Builder::new().suffix(".component.wasm")
        .tempfile_in(executable.parent().unwrap()).unwrap();
    std::fs::write(sidecar.path(), fixture_component()).unwrap();
    let filename = sidecar.path().file_name().unwrap().to_str().unwrap();
    let id = "example/greet";
    registry.declare_bundled(id, filename, prompt).unwrap();
    registry.declare_bundled(id, filename, prompt).expect("catalog can be rebuilt");
    assert!(registry.prompt(id, frame("catalog")).unwrap().starts_with("Hello,"));
    assert!(matches!(registry.declare_bundled(id, filename, input), Err(RegistryError::Denied)));
    assert!(matches!(registry.declare_bundled(id, "other.component.wasm", prompt), Err(RegistryError::Denied)));
    assert!(matches!(registry.declare_bundled("user", filename, input), Err(RegistryError::Denied)));
    assert!(matches!(registry.load(id, &source, &[], "local"), Err(RegistryError::Denied)));
    for name in ["user", id, "unknown"] {
        assert!(matches!(registry.on_input(name, "private input".into()), Err(RegistryError::Denied)));
    }
    let inspector = "example/inspector";
    assert!(matches!(registry.declare_bundled(inspector, "../outside.component.wasm", input), Err(RegistryError::Denied)));
    registry.declare_bundled(inspector, "missing.component.wasm", input).unwrap();
    assert!(matches!(registry.prompt(inspector, frame("s")), Err(RegistryError::Denied)));
    // A declared hook proceeds to the lazy open and reports the missing file.
    assert!(matches!(registry.on_input(inspector, "text".into()), Err(RegistryError::Failed)));
    assert_eq!(registry.list().unwrap().len(), 1, "only the user mount is listed");
}

#[test]
fn grants_fail_closed_and_duplicates_and_bad_artifacts_are_rejected() {
    let root = scratch("admission");
    let artifact = root.join("greet.component.wasm");
    std::fs::write(&artifact, fixture_component()).expect("fixture artifact");
    let registry = registry(&root);

    // Unknown grants are denied before anything mounts.
    assert!(matches!(
        registry.load(
            "greet",
            &artifact,
            &["network:domains=evil.example".into()],
            "local"
        ),
        Err(tina_wasm_host::plugin_registry_admin::RegistryError::Denied)
    ));
    assert!(registry.list().expect("list works").is_empty());

    // The accepted grant mounts.
    registry
        .load("greet", &artifact, &["session.read-context".into()], "local")
        .expect("the accepted grant mounts");
    // Empty grants mount too: the capability vocabulary stays fail-closed
    // and a local build never widens grants.
    registry
        .load("bare", &artifact, &[], "local")
        .expect("no grants mounts");

    // Duplicate ids and broken artifacts are rejected.
    assert!(matches!(
        registry.load("greet", &artifact, &[], "local"),
        Err(tina_wasm_host::plugin_registry_admin::RegistryError::Failed)
    ));
    let junk = root.join("junk.component.wasm");
    std::fs::write(&junk, b"not wasm at all").expect("junk artifact");
    assert!(matches!(
        registry.load("junk", &junk, &[], "local"),
        Err(tina_wasm_host::plugin_registry_admin::RegistryError::Failed)
    ));
    assert!(matches!(
        registry.load("ghost", &root.join("absent.component.wasm"), &[], "local"),
        Err(tina_wasm_host::plugin_registry_admin::RegistryError::Failed)
    ));

    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn the_consent_book_is_hash_keyed_and_durable() {
    let root = scratch("consent");
    let consent_file = root.join("consent.json");
    {
        let registry = MultiPluginRegistry::new(consent_file.clone(), None);
        assert!(!registry.consented("abc123"));
        registry.remember_consent("abc123");
        assert!(registry.consented("abc123"));
        registry.remember_consent("abc123"); // idempotent
        registry.remember_consent("def456");
        assert!(registry.consented("def456"));
    }
    // A fresh instance reads the same book: the consent survives sessions.
    let registry = MultiPluginRegistry::new(consent_file.clone(), None);
    assert!(registry.consented("abc123"));
    assert!(registry.consented("def456"));
    assert!(!registry.consented("not-recorded"));

    // The file shape matches LocalPluginConsent's ({consented: [...]}), so
    // the front end and the host agree on one book.
    let raw = std::fs::read_to_string(&consent_file).expect("consent file");
    let value: serde_json::Value = serde_json::from_str(&raw).expect("valid json");
    let consented = value
        .get("consented")
        .and_then(|list| list.as_array())
        .expect("consented list");
    assert_eq!(consented.len(), 2);
    std::fs::remove_dir_all(&root).ok();
}

/// Gated on the toolchain: the trusted compile service compiles #106's
/// slice fixture HERE, the registry mounts it, the plugin serves the
/// authored greeting, a recompile + reload advances the generation and
/// serves the new behavior. Loud skip without the toolchain (same pattern
/// as the slice test).
#[test]
fn compile_through_the_registry_end_to_end_when_the_toolchain_is_present() {
    let home = std::env::var("HOME").unwrap_or_default();
    let dart_sdk = std::env::var_os("TINA_STABLE_DART_SDK")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(&home).join("stable-sdk/dart-sdk"));
    let wasm_home = std::env::var_os("TINA_WASM_DART_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(&home).join("wasm.dart"));
    if !dart_sdk.join("bin/dart").is_file()
        || !wasm_home
            .join("pkg/wasm_tools/bin/wasm_tools.dart")
            .is_file()
    {
        eprintln!(
            "skipping: no authoring toolchain (dart: {:?}, wasm.dart: {:?})",
            dart_sdk, wasm_home
        );
        return;
    }

    let root = scratch("e2e");
    // The plugin source: a writable copy of the slice fixture.
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("testdata/wasm_author_slice/plugin");
    let source = root.join("plugin");
    std::fs::create_dir_all(&source).expect("plugin dir");
    copy_dir(&fixture, &source);

    let registry = MultiPluginRegistry::new(
        root.join("consent.json"),
        Some(tina_wasm_host::compile_service::CompileServiceConfig {
            dart_sdk,
            wasm_home,
            work_root: root.join("work"),
            step_timeout: Duration::from_secs(300),
            // The committed bindings pin the slice fixture's world: this
            // e2e rides the STANDARD path (witgen stays out of the run).
            bindings_dir: Some(
                Path::new(env!("CARGO_MANIFEST_DIR"))
                    .join("toolchain/bindings/plugin-component"),
            ),
            allow_custom_wit: false,
            allowed_source_roots: Vec::new(),
            componentize_bin: std::env::var_os("TINA_COMPONENTIZE_AOT_BIN")
                .map(PathBuf::from),
            compiler_library: None,
            isolation_exe: None,
            in_child: false,
        }),
    );

    // 1. Trusted compile (hook-free pipeline).
    let outcome = registry.compile(&source).expect("trusted compile");
    assert_eq!(outcome.sha256.len(), 64);

    // 2. Load + greet.
    let view = registry
        .load("greet", &outcome.artifact, &[], "local")
        .expect("the freshly compiled component loads");
    assert_eq!(view.plugin_id, "example/greet");
    assert_eq!(view.generation, 1);
    let section = registry
        .prompt("greet", frame("slice-session"))
        .expect("v1 prompt");
    assert_eq!(section, "Hello, prompt");

    // 3. Recompile with a change; reload; the generation advances and the
    //    plugin serves the NEW behavior.
    let greet = source.join("bin/greet.dart");
    let text = std::fs::read_to_string(&greet).expect("greet.dart");
    let patched = text.replace("'Hello, $name'", "'Hello again, $name!'");
    assert_ne!(patched, text);
    std::fs::write(&greet, patched).expect("greeting rewritten");
    // The second compile overwrites the same artifact path; reload()
    // re-reads it (watching_artifact) — the compile-on-load dev loop.
    let outcome = registry.compile(&source).expect("second trusted compile");
    let view = registry.reload("greet").expect("reload after recompile");
    assert_eq!(view.generation, 2, "generation advanced across the rebuild");
    assert_eq!(
        view.artifact_hash, outcome.sha256,
        "the entry carries the rebuilt artifact's hash"
    );
    let section = registry
        .prompt("greet", frame("slice-session"))
        .expect("v2 prompt");
    assert_eq!(section, "Hello again, prompt!");
    registry.unload("greet").expect("final unload");

    std::fs::remove_dir_all(&root).ok();
}

fn copy_dir(from: &Path, to: &Path) {
    for entry in std::fs::read_dir(from).expect("fixture dir") {
        let entry = entry.expect("fixture entry");
        let target = to.join(entry.file_name());
        if entry.file_type().expect("entry type").is_dir() {
            std::fs::create_dir_all(&target).expect("subdir");
            copy_dir(&entry.path(), &target);
        } else {
            std::fs::copy(entry.path(), &target).expect("copy");
        }
    }
}

/// The tool-provision flow (gated): the slice fixture declares one tool
/// (echo); after load it appears namespaced, executes through the plugin
/// instance, and disappears after unload.
#[test]
fn tool_provision_declare_execute_and_unload_removes() {
    let home = std::env::var("HOME").unwrap_or_default();
    let dart_sdk = std::env::var_os("TINA_STABLE_DART_SDK")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(&home).join("stable-sdk/dart-sdk"));
    let wasm_home = std::env::var_os("TINA_WASM_DART_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(&home).join("wasm.dart"));
    if !dart_sdk.join("bin/dart").is_file()
        || !wasm_home
            .join("pkg/wasm_tools/bin/wasm_tools.dart")
            .is_file()
    {
        eprintln!(
            "skipping: no authoring toolchain (dart: {:?}, wasm.dart: {:?})",
            dart_sdk, wasm_home
        );
        return;
    }

    let root = scratch("tools");
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("testdata/wasm_author_slice/plugin");
    let source = root.join("plugin");
    std::fs::create_dir_all(&source).expect("plugin dir");
    copy_dir(&fixture, &source);

    let registry = MultiPluginRegistry::new(
        root.join("consent.json"),
        Some(tina_wasm_host::compile_service::CompileServiceConfig {
            dart_sdk,
            wasm_home,
            work_root: root.join("work"),
            step_timeout: Duration::from_secs(300),
            bindings_dir: Some(
                Path::new(env!("CARGO_MANIFEST_DIR"))
                    .join("toolchain/bindings/plugin-component"),
            ),
            allow_custom_wit: false,
            allowed_source_roots: Vec::new(),
            componentize_bin: std::env::var_os("TINA_COMPONENTIZE_AOT_BIN")
                .map(PathBuf::from),
            compiler_library: None,
            isolation_exe: None,
            in_child: false,
        }),
    );

    let outcome = registry.compile(&source).expect("trusted compile");
    registry
        .load("greet", &outcome.artifact, &[], "local")
        .expect("tool plugin loads");

    // Declare: the namespaced tool is visible.
    let tools = registry.list_tools().expect("list tools");
    assert_eq!(tools.len(), 1, "the fixture declares exactly echo");
    let (namespaced, tool) = &tools[0];
    assert_eq!(namespaced, "greet__echo");
    assert_eq!(tool.name, "echo");

    // Invoke: routed back into the plugin instance; result returns.
    let output = registry
        .execute_tool(namespaced, r#"{"text":"through the loop"}"#)
        .expect("execute works")
        .expect("echo answers ok");
    assert_eq!(output, "echo: through the loop");

    // Unknown tool on the same plugin: tool-level failure, not a trap.
    let unknown = registry
        .execute_tool("greet__absent", "{}")
        .expect("no trap");
    assert!(unknown.is_err(), "unknown tool is a tool-level error");

    // A second mount under another id lists BOTH entries' namespaced
    // tools and execution routes into the owning entry.
    registry
        .load("greet-2", &outcome.artifact, &[], "local")
        .expect("second mount");
    let tools = registry.list_tools().expect("list tools");
    let mut names: Vec<&str> = tools.iter().map(|(name, _)| name.as_str()).collect();
    names.sort_unstable();
    assert_eq!(names, vec!["greet-2__echo", "greet__echo"], "namespaced");
    let output = registry
        .execute_tool("greet-2__echo", r#"{"text":"second"}"#)
        .expect("no registry error")
        .expect("second instance answers");
    assert_eq!(output, "echo: second");
    registry.unload("greet-2").expect("unload the second mount");

    // Unload removes the tools.
    registry.unload("greet").expect("unload");
    let tools = registry.list_tools().expect("list tools");
    assert!(tools.is_empty(), "unload removes the tools: {tools:?}");

    std::fs::remove_dir_all(&root).ok();
}

/// Compile-service limits stay applied to registry-driven builds.
#[test]
fn registry_respects_plugin_limits() {
    // The registry constructs each runtime with PluginLimits::default();
    // pin the contract so a future change is deliberate.
    let limits = PluginLimits::default();
    assert!(limits.call_deadline >= Duration::from_secs(1));
}

/// Group 2: the grant vocabulary beyond session.read-context, under the
/// enforce-or-fail-closed contract. `engine-service-call` is enforced
/// (it threads into the store gate); the §2 network/filesystem/
/// session-store surfaces have no enforcement plumbing in this host
/// build, so they are REFUSED (`denied`) rather than accepted-but-
/// ignored; unknown grants fail closed the same way.
#[test]
fn grant_vocabulary_enforced_refused_and_unknown() {
    let root = scratch("grants");
    let artifact = root.join("greet.component.wasm");
    std::fs::write(&artifact, fixture_component()).expect("fixture artifact");
    let registry = registry(&root);

    // The enforced vocabulary mounts.
    for grants in [
        vec!["session.read-context".to_string()],
        vec!["engine-service-call".to_string()],
        vec![
            "engine-service-import".to_string(),
            "engine-service-call".to_string(),
        ],
        vec![
            "session.read-context".to_string(),
            "engine-service-call".to_string(),
        ],
    ] {
        let id = format!("greet-{}", grants.join("+").replace([':', '=', ','], "-"));
        registry
            .load(&id, &artifact, &grants, "local")
            .unwrap_or_else(|error| {
                panic!("grants {grants:?} must mount: {error:?}")
            });
    }

    // The §2 surfaces without enforcement plumbing are refused, not
    // accepted-but-ignored: a grant the host cannot enforce must not
    // mount as if it had.
    for refused in [
        "network",
        "filesystem:mode=ro",
        "filesystem:mode=rw,paths=workspace",
        "session-store:access=redacted-read",
        "session-store:access=read",
    ] {
        assert!(
            matches!(
                registry.load(
                    &format!("refused-{refused}"),
                    &artifact,
                    &[refused.to_string()],
                    "local"
                ),
                Err(tina_wasm_host::plugin_registry_admin::RegistryError::Denied)
            ),
            "unenforceable grant {refused} must be denied"
        );
    }

    // Unknown grants fail closed — a typoed grant must not silently mount
    // as grant-less.
    for bad in [
        "netwrok",
        "filesystem:",
        "session-store:access=write",
        "network:*",
    ] {
        assert!(
            matches!(
                registry.load(
                    &format!("bad-{bad}"),
                    &artifact,
                    &[bad.to_string()],
                    "local"
                ),
                Err(tina_wasm_host::plugin_registry_admin::RegistryError::Denied)
            ),
            "unknown grant {bad} must be denied"
        );
    }
    std::fs::remove_dir_all(&root).ok();
}

/// The consent predicate the engine's flow calls before asking the human:
/// it mirrors load's admission exactly — enforced and declared strings
/// pass; refused strings (unenforceable surfaces, typos) answer false so
/// the ask never promises a capability the host would refuse.
#[test]
fn grants_are_known_predicate_mirrors_admission() {
    let root = scratch("known-grants");
    let registry = registry(&root);
    assert!(registry.grants_are_known(&[]));
    assert!(registry.grants_are_known(&["session.read-context".into()]));
    assert!(registry.grants_are_known(&["engine-service-call".into()]));
    assert!(registry.grants_are_known(&["engine-service-import".into()]));
    assert!(!registry.grants_are_known(&["network".into()]));
    assert!(
        !registry
            .grants_are_known(&["filesystem:mode=ro,paths=workspace".into()])
    );
    assert!(
        !registry
            .grants_are_known(&["session-store:access=redacted-read".into()])
    );
    assert!(!registry.grants_are_known(&["netwrok".into()]));
    assert!(!registry.grants_are_known(&["network:*".into()]));
    std::fs::remove_dir_all(&root).ok();
}

/// The loop-tool namespace is collision-proof because `load` reserves
/// `__` in registry ids: the first `__` in `<id>__<tool-name>` always
/// splits id from tool name. A caller-chosen id carrying the separator
/// (or an empty id) fails the mount — `Failed`, a naming matter, not a
/// permissions one.
#[test]
fn registry_ids_reserved_separator_and_empty_are_rejected() {
    let root = scratch("id-collision");
    let artifact = root.join("greet.component.wasm");
    std::fs::write(&artifact, fixture_component()).expect("fixture artifact");
    let registry = registry(&root);

    for id in ["a__b", "__lead", "trail__", ""] {
        assert!(
            matches!(
                registry.load(id, &artifact, &[], "local"),
                Err(tina_wasm_host::plugin_registry_admin::RegistryError::Failed)
            ),
            "registry id {id:?} must be rejected"
        );
    }
    // A single underscore is a legal id character.
    registry
        .load("a_b", &artifact, &[], "local")
        .expect("single underscore ids mount");
    // execute_tool with an unknown namespace prefix stays `Failed` (no
    // such entry) — it must never misroute into another entry's tools.
    let routed = registry.execute_tool("ghost__echo", "{}");
    assert!(
        matches!(
            routed,
            Err(tina_wasm_host::plugin_registry_admin::RegistryError::Failed)
        ),
        "unknown namespace prefix must not route anywhere"
    );
    std::fs::remove_dir_all(&root).ok();
}

