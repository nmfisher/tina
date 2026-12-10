//! The linker-admission probe: a component importing the FULL
//! `tina:plugin-admin/registry@0.1.0` interface (all members) plus
//! the full `tina:plugin-host/session@0.1.0` interface must instantiate
//! through `runner::build_linker`.
//!
//! This is the test that would have caught review blocker 1 (round 1):
//! the WIT declared `list-plugins` while the linker bound
//! `func_new("list", ...)` — every REBUILT component (whose bindings
//! import list-plugins) failed instantiation, invisible while only
//! fixture components from before the registry existed were loaded. It
//! is also the test that would have caught the round-2 blocker: the WIT
//! grew `list-tools`/`execute-tool` and the multi-registry implemented
//! them, but `build_linker` bound neither — the same silent gap, one
//! interface evolution later. The probe imports every member by its WIT
//! name, so ANY linker-name drift or missing binding breaks this test
//! immediately.
//!
//! The probe pins NAMES, not shapes: the linker's `func_new` bindings
//! are type-polymorphic (they adapt to the import type the component
//! declares), so each imported function carries the empty func type and
//! the assertion stays `instantiate_async` returning Ok.

use wasmtime::component::Component;
use wasmtime::Store;

/// The members of `tina:plugin-admin/registry@0.1.0` with their
/// concurrency: the heavy ops are async (bound with `func_new_concurrent`),
/// the consent pair is sync (`func_new`). An async linker binding MUST be
/// imported as an async component function, so the probe's shapes carry
/// the real concurrency.
const REGISTRY_MEMBERS: &[(&str, bool)] = &[
    ("compile", true),
    ("compile-custom", true),
    ("load", true),
    ("unload", true),
    ("reload", true),
    ("list-plugins", true),
    ("list-tools", true),
    ("execute-tool", true),
    ("prompt", true),
    ("on-input", true),
    ("declare-bundled", false),
    ("consented", false),
    ("remember-consent", false),
    ("compiler-install-info", true),
    ("install-compiler", true),
];

/// The three members of `tina:plugin-host/session@0.1.0`.
const SESSION_MEMBERS: &[(&str, bool)] = &[
    ("open", false),
    ("on-prompt", true),
    ("close", false),
];

fn probe_wat() -> String {
    // Each instance type declares an empty (possibly async) func type per
    // concurrency and exports every member against it — self-contained,
    // no outer aliases. The names are the contract (see the module docs).
    let mut instance_type = |members: &[(&str, bool)]| -> String {
        let mut text = String::from("(instance\n    (type (;0;) (func))\n    (type (;1;) (func async))\n");
        for (member, is_async) in members {
            let type_index = if *is_async { 1 } else { 0 };
            text.push_str(&format!(
                "    (export \"{member}\" (func (type {type_index})))\n"
            ));
        }
        text.push_str("  )");
        text
    };
    format!(
        r#"(component
  (type (;0;) {})
  (type (;1;) {})
  (import "tina:plugin-admin/registry@0.1.0" (instance (;0;) (type 0)))
  (import "tina:plugin-host/session@0.1.0" (instance (;1;) (type 1)))
  (core module (;0;)
    (func (export "noop"))
  )
  (core instance (;0;) (instantiate 0))
  (alias core export 0 "noop" (core func (;0;)))
  (func (;0;) (canon lift (core func 0)))
  (export "run" (func 0))
)
"#,
        instance_type(REGISTRY_MEMBERS),
        instance_type(SESSION_MEMBERS),
    )
}

/// Instantiation through the real linker is the admission gate for every
/// rebuilt engine component. No asserts on behavior: the assertion IS
/// `instantiate_async` returning Ok.
#[tokio::test]
async fn a_component_importing_the_full_admin_surface_instantiates_through_the_linker()
{
    let engine = wasmtime::Engine::new(
        &tina_wasm_host::plugin_loader::plugin_engine_config(),
    )
    .expect("engine");
    let component = Component::new(&engine, probe_wat())
        .expect("probe component compiles");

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
        .expect("a component importing the full tina:plugin-admin/registry \
                 and tina:plugin-host/session surfaces instantiates: the \
                 linker must bind every WIT member by name");
}

/// The probe's import-name lists must themselves stay pinned to the WIT:
/// a member added to the WIT without updating the probe would silently
/// shrink the admission gate again. These counts are the drift alarm for
/// the probe source itself.
#[test]
fn the_probe_imports_every_member_of_both_interfaces() {
    assert_eq!(REGISTRY_MEMBERS.len(), 15, "registry members drifted");
    assert_eq!(SESSION_MEMBERS.len(), 3, "session members drifted");
    for (member, _) in REGISTRY_MEMBERS {
        assert!(
            probe_wat().contains(&format!("\"{member}\"")),
            "probe WAT lost registry member {member}"
        );
    }
    for (member, _) in SESSION_MEMBERS {
        assert!(
            probe_wat().contains(&format!("\"{member}\"")),
            "probe WAT lost session member {member}"
        );
    }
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
