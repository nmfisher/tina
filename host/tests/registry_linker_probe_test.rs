//! The linker-admission probe: a component importing
//! `tina:plugin-admin/registry@0.1.0` (a subset — list-plugins) must
//! instantiate through `runner::build_linker`.
//!
//! This is the test that would have caught review blocker 1: the WIT
//! declared `list-plugins` while the linker bound `func_new("list", ...)`
//! — every REBUILT component (whose bindings import list-plugins) failed
//! instantiation, invisible while only fixture components from before
//! the registry existed were loaded. The probe below imports the
//! interface by its WIT name, so any linker-name drift breaks this test
//! immediately.

use wasmtime::component::Component;
use wasmtime::Store;

const PROBE_WAT: &str = r#"(component
  (type (;0;) (record (field "id" string) (field "plugin-id" string) (field "generation" u64) (field "open" bool) (field "origin" string) (field "artifact-hash" string)))
  (type (;1;) (instance
    (alias outer 1 0 (type (;0;)))
    (export (;1;) "entry" (type (eq 0)))
    (type (;2;) (variant (case "denied") (case "unavailable") (case "failed")))
    (export (;3;) "error" (type (eq 2)))
    (type (;4;) (list 1))
    (type (;5;) (result 4 (error 3)))
    (type (;6;) (func (result 5)))
    (export "list-plugins" (func (type 6)))
  )
  )
  (import "tina:plugin-admin/registry@0.1.0" (instance (;0;) (type 1)))
  (core module (;0;)
    (func (export "noop"))
  )
  (core instance (;0;) (instantiate 0))
  (alias core export 0 "noop" (core func (;0;)))
  (func (;0;) (canon lift (core func 0)))
  (export "run" (func 0))
)
"#;

/// Instantiation through the real linker is the admission gate for every
/// rebuilt engine component. No asserts on behavior: the assertion IS
/// `instantiate_async` returning Ok.
#[tokio::test]
async fn a_component_importing_the_registry_instantiates_through_the_linker() {
    let engine = wasmtime::Engine::new(
        &tina_wasm_host::plugin_loader::plugin_engine_config(),
    )
    .expect("engine");
    let component = Component::new(&engine, PROBE_WAT).expect("probe component compiles");

    let mut linker = tina_wasm_host::runner::build_linker(
        &engine,
        &None,
        &None,
        // An unconfigured registry: the bindings exist (the WIT surface),
        // the functions answer `unavailable` — instantiation is what this
        // test pins.
        &std::sync::Arc::new(
            tina_wasm_host::plugin_registry_admin::MultiPluginRegistry::new(
                std::env::temp_dir().join("tina-linker-probe-consent.json"),
                None,
            ),
        ),
    )
    .expect("linker builds");

    let mut store = Store::new(&engine, tina_wasm_host::runner::HostState::for_tests());
    linker
        .instantiate_async(&mut store, &component)
        .await
        .expect("a component importing tina:plugin-admin/registry instantiates: \
                 the linker names must match the WIT");
}

/// The duplicate-load rejection the Dart fake must mirror: the host
/// refuses a second load under one id (TOCTOU-safe), and the error is
/// `Failed` (not Denied — a duplicate id is not a permissions matter).
#[test]
fn duplicate_load_is_rejected_with_failed() {
    let root = std::env::temp_dir().join(format!(
        "tina-registry-dup-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .expect("clock")
            .as_nanos()
    ));
    std::fs::create_dir_all(&root).expect("scratch");
    let artifact = root.join("greet.component.wasm");
    std::fs::write(
        &artifact,
        include_bytes!("../testdata/wasm_author_slice/greet.component.wasm"),
    )
    .expect("fixture artifact");

    let registry = tina_wasm_host::plugin_registry_admin::MultiPluginRegistry::new(
        root.join("consent.json"),
        None,
    )
    .with_allowed_artifact_roots(vec![root.clone()]);

    registry
        .load("greet", &artifact, &[], "local")
        .expect("first load mounts");
    let second = registry.load("greet", &artifact, &[], "local");
    match second {
        Err(tina_wasm_host::plugin_registry_admin::RegistryError::Failed) => {}
        other => panic!("duplicate load must be Failed, got {other:?}"),
    }

    std::fs::remove_dir_all(&root).ok();
}
