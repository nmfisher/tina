//! The in-process componentizer (`host/src/componentize.rs`): the Dart
//! componentizer of wasm.dart's `wasm_tools` (its `compiler/transform.dart`
//! + `abi/linker.dart` + `components/*.dart`), ported so the compile
//! service's standard path assembles the component without a subprocess.
//!
//! Ungated: the ABI reader over the pinned standard-world document, and
//! the core-module transform on a hand-built module (imports removed and
//! their call sites redirected, exports pruned, the start wrapper
//! appended, the name section re-indexed) — validated by wasmtime.
//!
//! Gated on the toolchain (pinned Dart 3.14 SDK + a wasm.dart checkout;
//! `TINA_WASM_AUTHOR_SLICE=require` turns a missing one into a failure):
//! the greet fixture compiles with ZERO `bin/dart` invocations and ZERO
//! wasm_tools subprocesses, loads through the real boundary and answers
//! `run` and `echo`; and with `TINA_WASM_COMPONENTIZE_BIN` pointing at the
//! reference AOT bundle, the old subprocess path and the new in-process
//! path are compiled side by side and must both load and behave.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Instant;

use tina_wasm_host::compile_service::{CompileService, CompileServiceConfig, stamp_embedder_abi};
use tina_wasm_host::componentize::abi::{Abi, AbiJson, ImportResolution};
use tina_wasm_host::componentize::core::{bodies, CoreModule, Transform};
use tina_wasm_host::componentize::component::Linker;
use tina_wasm_host::componentize::{componentize, memory_providers, ExtraModule, Inputs};
use tina_wasm_host::plugin_loader::{EchoBroker, PluginBoundary, PluginPolicy};

const ABI_JSON: &[u8] = include_bytes!(
    "../toolchain/bindings/plugin-component/generated/tina_plugin_probe_plugin_component.json"
);

fn policy() -> PluginPolicy {
    PluginPolicy {
        allow_engine_service_import: true,
        allow_engine_service_call: false,
    }
}

// --- ungated ----------------------------------------------------------------

#[test]
fn the_embedded_abi_reads_the_standard_world() {
    let json: AbiJson = serde_json::from_slice(ABI_JSON).expect("the pinned document parses");
    let abi = Abi::from_json(&json, "plugin-component").expect("the standard world");
    // The two imports the generated bindings wired: the engine-service
    // call and the service handle drop.
    assert_eq!(abi.imports.len(), 2);
    assert_eq!(abi.imports[0].import_name, "_import0");
    assert!(matches!(
        &abi.imports[0].resolution,
        ImportResolution::InstanceFunction { interface, function }
            if interface == "tina:plugin-probe/engine-service@0.1.0" && function == "call"
    ));
    assert!(abi.imports[0].lower_options.uses_memory);
    assert!(abi.imports[0].lower_options.uses_strings);
    assert!(matches!(
        &abi.imports[1].resolution,
        ImportResolution::ResourceDrop { .. }
    ));
    // The plugin interface exports its six functions through the six
    // component_N core exports the bindings define (`on-input` is
    // component_2; the names after it shifted when it landed in #115).
    assert_eq!(abi.exports.len(), 1);
    let plugin = &abi.exports[0];
    assert_eq!(plugin.interface, "tina:plugin-probe/plugin@0.1.0");
    let wired: Vec<(&str, &str)> = plugin
        .functions
        .iter()
        .map(|function| (function.name.as_str(), function.exported_name.as_str()))
        .collect();
    assert_eq!(
        wired,
        [
            ("describe", "component_1"),
            ("execute-tool", "component_5"),
            ("list-tools", "component_4"),
            ("on-input", "component_2"),
            ("release-plugin", "component_3"),
            ("run", "component_0"),
        ]
    );
    // Interfaces carry their full extern names, the `use`d service handle
    // included.
    let engine = &abi.interfaces["tina:plugin-probe/engine-service@0.1.0"];
    assert_eq!(
        engine
            .exported_types
            .iter()
            .map(|(name, _)| name.as_str())
            .collect::<Vec<_>>(),
        ["service", "service-error"]
    );
    assert_eq!(
        engine
            .exported_functions
            .iter()
            .map(|(name, _)| name.as_str())
            .collect::<Vec<_>>(),
        ["call"]
    );
    // A world the document does not describe is refused by name.
    let other = Abi::from_json(&json, "not-a-world");
    assert!(other.is_err());
}

/// A hand-built core module for the transform: two function imports
/// (`env.a`, `env.b`, both `(i32) -> ()`), three defined functions
/// (`f2: (i32) -> ()` calling both, `f3: (i32) -> ()` calling `b`, and
/// `main: ((ref $args)) -> ()`), exports for all three, and a name
/// section naming all five. `$args` is an array type so the start
/// wrapper's `array.new_fixed` is valid.
fn hand_built_module() -> Vec<u8> {
    fn uleb(out: &mut Vec<u8>, value: u32) {
        let mut remaining = value;
        loop {
            let byte = (remaining & 0x7f) as u8;
            remaining >>= 7;
            if remaining == 0 {
                out.push(byte);
                return;
            }
            out.push(byte | 0x80);
        }
    }
    fn name(out: &mut Vec<u8>, text: &str) {
        uleb(out, text.len() as u32);
        out.extend_from_slice(text.as_bytes());
    }
    fn section(out: &mut Vec<u8>, id: u8, payload: &[u8]) {
        out.push(id);
        uleb(out, payload.len() as u32);
        out.extend_from_slice(payload);
    }
    let mut module = b"\0asm\x01\0\0\0".to_vec();
    // types: 0 = (array i32), 1 = ((ref 0)) -> (), 2 = (i32) -> (), 3 = () -> ()
    section(
        &mut module,
        1,
        &[4, 0x5e, 0x7f, 0x00, 0x60, 1, 0x64, 0x00, 0x00, 0x60, 1, 0x7f, 0x00, 0x60, 0, 0],
    );
    // imports: env.a (type 2), env.b (type 2)
    let mut imports = vec![2];
    name(&mut imports, "env");
    name(&mut imports, "a");
    imports.extend_from_slice(&[0, 2]);
    name(&mut imports, "env");
    name(&mut imports, "b");
    imports.extend_from_slice(&[0, 2]);
    section(&mut module, 2, &imports);
    // functions: f2 (type 2), f3 (type 2), main (type 1)
    section(&mut module, 3, &[3, 2, 2, 1]);
    // exports: "f2" -> 2, "extra" -> 3, "main" -> 4
    let mut exports = vec![3];
    name(&mut exports, "f2");
    exports.extend_from_slice(&[0, 2]);
    name(&mut exports, "extra");
    exports.extend_from_slice(&[0, 3]);
    name(&mut exports, "main");
    exports.extend_from_slice(&[0, 4]);
    section(&mut module, 7, &exports);
    // code: f2 = i32.const 0; call a; i32.const 0; call f3; end.
    //       f3 = local.get 0; call b; end.  main = end (drops its argv).
    let f2 = [0x00, 0x41, 0x00, 0x10, 0x00, 0x41, 0x00, 0x10, 0x03, 0x0b];
    let f3 = [0x00, 0x20, 0x00, 0x10, 0x01, 0x0b];
    let main = [0x00, 0x0b];
    let mut code = vec![3, f2.len() as u8];
    code.extend_from_slice(&f2);
    code.push(f3.len() as u8);
    code.extend_from_slice(&f3);
    code.push(main.len() as u8);
    code.extend_from_slice(&main);
    section(&mut module, 10, &code);
    // names: the `name` custom section (no subsection count), its
    // function-name subsection (id 1) naming the five indices.
    let mut names = Vec::new();
    name(&mut names, "name");
    let mut function_names = vec![5];
    for (index, text) in [(0, "a"), (1, "b"), (2, "f2"), (3, "extra"), (4, "main")] {
        function_names.push(index);
        name(&mut function_names, text);
    }
    names.push(1);
    names.push(function_names.len() as u8);
    names.extend_from_slice(&function_names);
    section(&mut module, 0, &names);
    module
}

#[test]
fn the_transform_rewires_imports_reindexes_and_appends_the_start() {
    let module = CoreModule::parse(&hand_built_module()).expect("parses");
    assert_eq!(module.imports().len(), 2);
    assert_eq!(module.imported_functions(), 2);
    assert_eq!(module.exports().len(), 3);
    assert_eq!(module.code_bodies().len(), 3);
    let mut transform = Transform::new(module);
    // env.a is rewired to the defined f2 (old index 2, same signature);
    // env.b to an appended stub of b's own type.
    transform.remove_function_import(0, 2).expect("a -> f2");
    let stub = transform
        .append_function(2, bodies::empty(), "bStub")
        .expect("stub");
    assert_eq!(stub, 5, "appended functions index after imports + defined");
    transform.remove_function_import(1, stub).expect("b -> stub");
    transform.keep_only_exports(&["f2".to_owned(), "main".to_owned()]).expect("exports");
    // The start wrapper calls main by its OLD index (4) with an empty
    // argv of the array type; the unit type lookup finds type 3.
    let unit = transform.ensure_unit_function_type();
    assert_eq!(unit, 3);
    let start = transform
        .append_function(unit, bodies::component_start(None, 0, 4), "_componentStart")
        .expect("start");
    transform.set_start(start);
    let output = transform.finish().expect("transforms");

    let engine = wasmtime::Engine::new(&tina_wasm_host::plugin_loader::plugin_engine_config())
        .expect("engine");
    wasmtime::Module::validate(&engine, &output).expect("the rewritten module validates");

    let rewritten = CoreModule::parse(&output).expect("re-parses");
    assert!(rewritten.imports().is_empty(), "both function imports removed");
    assert_eq!(rewritten.imported_functions(), 0);
    assert_eq!(rewritten.defined_function_type(0), Some(2), "f2 first");
    assert_eq!(rewritten.defined_function_type(1), Some(2), "f3 second");
    assert_eq!(rewritten.defined_function_type(2), Some(1), "main third");
    assert_eq!(rewritten.defined_function_type(3), Some(2), "stub keeps b's type");
    assert_eq!(rewritten.defined_function_type(4), Some(3), "start wrapper");
    assert_eq!(rewritten.start(), Some(4));
    let exports: Vec<_> = rewritten.exports().iter().map(|(n, _, _)| n.as_str()).collect();
    assert_eq!(exports, ["f2", "main"]);
    // The code bodies: f2 now calls itself (import a -> f2) and f3; f3
    // calls the stub; the start wrapper calls main.
    let bodies = rewritten.code_bodies();
    assert_eq!(bodies.len(), 5);
    assert_eq!(
        &bodies[0][1..],
        &[0x41, 0x00, 0x10, 0x00, 0x41, 0x00, 0x10, 0x01, 0x0b],
        "f2: i32.const 0; call f2 (import a rewired); i32.const 0; call f3"
    );
    assert_eq!(&bodies[1][1..], &[0x20, 0x00, 0x10, 0x03, 0x0b],
        "f3: local.get 0; call stub"
    );
    assert_eq!(&bodies[4][1..], &[0xfb, 0x08, 0x00, 0x00, 0x10, 0x02, 0x0b][..], "start: array.new_fixed; call main");
    // The name section kept every surviving function's name (f3 lost
    // its export, not its name), re-indexed, dropped the removed imports'
    // names, and names the appended functions.
    let names = rewritten.function_names();
    assert_eq!(
        names,
        [
            (0, "f2".to_owned()),
            (1, "extra".to_owned()),
            (2, "main".to_owned()),
            (3, "bStub".to_owned()),
            (4, "_componentStart".to_owned())
        ]
    );
}

// --- gated: the real toolchain -----------------------------------------------

struct Toolchain {
    dart_sdk: PathBuf,
    wasm_home: PathBuf,
    /// A view of the SDK with `bin/dart` replaced by a failing recorder:
    /// if anything on the standard path invoked it, the compile fails and
    /// the log names the call.
    shim: PathBuf,
    shim_log: PathBuf,
}

impl Toolchain {
    fn present() -> Option<Toolchain> {
        let home = std::env::var("HOME").unwrap_or_default();
        let dart_sdk = std::env::var_os("TINA_STABLE_DART_SDK")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(&home).join("stable-sdk/dart-sdk"));
        let wasm_home = std::env::var_os("TINA_WASM_DART_HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(&home).join("wasm.dart"));
        let present = dart_sdk.join("bin/dartaotruntime").is_file()
            && dart_sdk.join("bin/snapshots/dart2wasm_product.snapshot").is_file()
            && wasm_home.join("pkg/wasm_components/lib/wasm_components.dart").is_file()
            && wasm_home
                .join("pkg/wasm_tools/assets/runtime_helpers.wasm")
                .is_file();
        if present {
            let shim = std::env::temp_dir().join(format!("tina-componentize-shim-{}", std::process::id()));
            let shim_log = shim.join("invocations.log");
            return Some(Toolchain { dart_sdk, wasm_home, shim, shim_log });
        }
        let message = format!(
            "skipping: no authoring toolchain (dart: {:?}, wasm.dart: {:?}); set \
             TINA_STABLE_DART_SDK / TINA_WASM_DART_HOME",
            dart_sdk, wasm_home
        );
        if std::env::var_os("TINA_WASM_AUTHOR_SLICE").as_deref() == Some(std::ffi::OsStr::new("require")) {
            panic!("{message}");
        }
        eprintln!("{message}");
        None
    }

    /// Materializes the shim SDK: `bin/dart` is a recorder that fails;
    /// everything else is the real SDK.
    fn shim_sdk(&self) -> PathBuf {
        let _ = std::fs::remove_dir_all(&self.shim);
        std::fs::create_dir_all(self.shim.join("bin/snapshots")).expect("shim bin");
        symlink(&self.dart_sdk.join("lib"), &self.shim.join("lib"));
        symlink(&self.dart_sdk.join("bin/dartaotruntime"), &self.shim.join("bin/dartaotruntime"));
        symlink(
            &self.dart_sdk.join("bin/snapshots/dart2wasm_product.snapshot"),
            &self.shim.join("bin/snapshots/dart2wasm_product.snapshot"),
        );
        let dart = format!(
            "#!/bin/bash\necho \"dart $*\" >> {}\necho \"bin/dart was invoked on the standard path: $*\" >&2\nexit 97\n",
            self.shim_log.display()
        );
        std::fs::write(self.shim.join("bin/dart"), dart).expect("shim dart");
        set_executable(&self.shim.join("bin/dart"));
        self.shim.clone()
    }

    fn shim_wasm_home(&self) -> PathBuf {
        let home = self.shim.join("wasm.dart");
        std::fs::create_dir_all(home.join("pkg/wasm_tools/bin")).expect("shim wasm home");
        std::fs::create_dir_all(home.join("pkg/wasm_tools/assets")).expect("shim assets");
        symlink(&self.wasm_home.join("pkg/wasm_components"), &home.join("pkg/wasm_components"));
        symlink(
            &self.wasm_home.join("pkg/wasm_tools/assets/runtime_helpers.wasm"),
            &home.join("pkg/wasm_tools/assets/runtime_helpers.wasm"),
        );
        // The JIT wasm_tools entry: recorded and refused like bin/dart.
        let tools = format!(
            "#!/bin/bash\necho \"wasm_tools $*\" >> {}\nexit 97\n",
            self.shim_log.display()
        );
        std::fs::write(home.join("pkg/wasm_tools/bin/wasm_tools.dart"), tools).expect("shim tools");
        set_executable(&home.join("pkg/wasm_tools/bin/wasm_tools.dart"));
        home
    }

    fn invocations(&self) -> String {
        std::fs::read_to_string(&self.shim_log).unwrap_or_default()
    }
}

fn symlink(target: &Path, link: &Path) {
    #[cfg(unix)]
    std::os::unix::fs::symlink(target, link).unwrap_or_else(|error| panic!("symlink {}: {error}", link.display()));
    #[cfg(not(unix))]
    panic!("the shim needs symlinks");
}

fn set_executable(path: &Path) {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).expect("chmod");
}

fn fixture_source(root: &Path) -> PathBuf {
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("testdata/wasm_author_slice/plugin");
    let source = root.join("plugin");
    copy_dir(&fixture, &source);
    source
}

fn copy_dir(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).expect("dir");
    for entry in std::fs::read_dir(from).expect("fixture dir") {
        let entry = entry.expect("entry");
        let target = to.join(entry.file_name());
        if entry.file_type().expect("type").is_dir() {
            copy_dir(&entry.path(), &target);
        } else {
            std::fs::copy(entry.path(), target).expect("copy");
        }
    }
}

fn component_imports(component: &[u8]) -> Vec<String> {
    let mut imports = Vec::new();
    let mut pos = 8;
    while pos < component.len() {
        let id = component[pos];
        let (size, after) = read_uleb(component, pos + 1);
        let mut p = after;
        let end = after + size as usize;
        if id == 10 {
            let (count, after) = read_uleb(component, p);
            p = after;
            for _ in 0..count {
                assert_eq!(component[p], 0, "import name tag");
                p += 1;
                let (length, after) = read_uleb(component, p);
                p = after;
                imports.push(String::from_utf8_lossy(&component[p..p + length as usize]).into_owned());
                p += length as usize + 2; // sort + index (one byte each here)
            }
        }
        pos = end;
    }
    imports
}

fn read_uleb(bytes: &[u8], pos: usize) -> (u32, usize) {
    let mut value = 0u32;
    let mut shift = 0;
    let mut pos = pos;
    loop {
        let byte = bytes[pos];
        pos += 1;
        value |= u32::from(byte & 0x7f) << shift;
        if byte < 0x80 {
            return (value, pos);
        }
        shift += 7;
    }
}

/// Loads a stamped component through the real boundary and drives every
/// member the greet fixture implements.
fn assert_greet_behaves(bytes: &[u8], label: &str) {
    let mut boundary = PluginBoundary::new(
        wasmtime::Engine::new(&tina_wasm_host::plugin_loader::plugin_engine_config()).expect("engine"),
        Arc::new(EchoBroker),
    )
    .expect("boundary");
    let handle = boundary
        .load(bytes, policy())
        .unwrap_or_else(|error| panic!("{label}: load: {error:#}"));
    let descriptor = boundary.describe(handle).expect("describe");
    assert_eq!(descriptor.id, "example/greet", "{label}");
    let answer = boundary.run(handle, "Tina").expect("run").expect("ok");
    assert_eq!(answer, "Hello, Tina", "{label}");
    let tools = boundary.list_tools(handle).expect("tools");
    assert_eq!(tools.len(), 1, "{label}");
    assert_eq!(tools[0].name, "echo", "{label}");
    let echoed = boundary
        .execute_tool(handle, "echo", r#"{"text":"hi"}"#)
        .expect("execute")
        .expect("ok");
    assert_eq!(echoed, "echo: hi", "{label}");
    boundary.retire(handle).expect("retire");
    assert_eq!(boundary.stats().release_calls, 1, "{label}");
}

#[test]
fn the_standard_path_componentizes_in_process_with_zero_subprocesses() {
    let Some(toolchain) = Toolchain::present() else {
        return;
    };
    let root = std::env::temp_dir().join(format!("tina-componentize-e2e-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(&root).expect("root");
    let source = fixture_source(&root);
    let shim_sdk = toolchain.shim_sdk();
    let shim_home = toolchain.shim_wasm_home();
    let service = CompileService::new(CompileServiceConfig {
        dart_sdk: shim_sdk,
        wasm_home: shim_home,
        work_root: root.join("work"),
        step_timeout: std::time::Duration::from_secs(600),
        bindings_dir: None,
        allow_custom_wit: false,
        allowed_source_roots: Vec::new(),
        // No bundle: componentize is in-process.
        componentize_bin: None,
        compiler_library: None,
        isolation_exe: None,
        in_child: false,
    });
    let output = root.join("out/greet.component.wasm");
    std::fs::create_dir_all(output.parent().unwrap()).expect("out");
    let started = Instant::now();
    let outcome = service
        .compile(&source, &output)
        .unwrap_or_else(|failure| panic!("compile: {failure}"));
    eprintln!("in-process standard path ({:?} total): {:#?}", started.elapsed(), outcome.steps);
    // ZERO bin/dart and ZERO wasm_tools: the only step that ran a process
    // is dart2wasm (dartaotruntime + the product snapshot), and the shim
    // log proves nothing else was asked to.
    let invocations = toolchain.invocations();
    assert!(
        invocations.is_empty(),
        "the standard path invoked bin/dart or wasm_tools:\n{invocations}"
    );
    let steps = outcome.steps.join("\n");
    for expected in ["package-config:", "dart2wasm:", "componentize:", "stamp-abi:"] {
        assert!(steps.contains(expected), "step {expected} missing:\n{steps}");
    }
    assert!(steps.contains("(in-process"), "{steps}");
    assert!(!steps.contains("pub-get"), "{steps}");
    assert!(!root.join("work/package/pubspec_overrides.yaml").exists());
    // The artifact: stamped, admitted, and behaving.
    let bytes = std::fs::read(&outcome.artifact).expect("artifact");
    stamp_embedder_abi(&bytes).expect_err("already stamped once");
    // The import surface is the host's admitted vocabulary for a Dart
    // plugin: the WIT imports plus the embedder's implicit dependencies
    // (the order follows the module's own import order, which the SDK
    // platform dill's build orders differently from the libraries spec).
    let mut imports = component_imports(&bytes);
    imports.sort();
    assert_eq!(
        imports,
        [
            "tina:plugin-probe/engine-service@0.1.0",
            "tina:plugin-probe/service-types@0.1.0",
            "wasi:cli/stdout@0.3.0",
            "wasi:cli/types@0.3.0",
            "wasi:random/insecure@0.3.0",
            "wasm:dart/trace@1.0.0",
        ]
    );
    assert_greet_behaves(&bytes, "in-process");
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn the_reference_subprocess_path_and_the_in_process_path_agree() {
    let Some(toolchain) = Toolchain::present() else {
        return;
    };
    let Some(bundle) = std::env::var_os("TINA_WASM_COMPONENTIZE_BIN").map(PathBuf::from) else {
        eprintln!(
            "skipping: no reference componentize bundle; build one with \
             host/toolchain/build_componentize_aot.sh and set TINA_WASM_COMPONENTIZE_BIN"
        );
        return;
    };
    let root = std::env::temp_dir().join(format!("tina-componentize-ab-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(&root).expect("root");
    let source = fixture_source(&root);
    let config = |bundle: Option<PathBuf>, work: &str| CompileServiceConfig {
        dart_sdk: toolchain.dart_sdk.clone(),
        wasm_home: toolchain.wasm_home.clone(),
        work_root: root.join(work),
        step_timeout: std::time::Duration::from_secs(600),
        bindings_dir: None,
        allow_custom_wit: false,
        allowed_source_roots: Vec::new(),
        componentize_bin: bundle,
        compiler_library: None,
        isolation_exe: None,
        in_child: false,
    };
    std::fs::create_dir_all(root.join("out")).expect("out");
    let new_output = root.join("out/greet.in-process.component.wasm");
    let old_output = root.join("out/greet.reference.component.wasm");

    let started = Instant::now();
    let new = CompileService::new(config(None, "work-new"))
        .compile(&source, &new_output)
        .unwrap_or_else(|failure| panic!("in-process compile: {failure}"));
    eprintln!("A: in-process ({:?} total): {:#?}", started.elapsed(), new.steps);

    let started = Instant::now();
    let old = CompileService::new(config(Some(bundle), "work-old"))
        .compile(&source, &old_output)
        .unwrap_or_else(|failure| panic!("reference compile: {failure}"));
    eprintln!("B: reference subprocess ({:?} total): {:#?}", started.elapsed(), old.steps);

    // Both artifacts load and behave; the import surface is identical.
    let new_bytes = std::fs::read(&new.artifact).expect("new artifact");
    let old_bytes = std::fs::read(&old.artifact).expect("old artifact");
    assert_greet_behaves(&new_bytes, "in-process");
    assert_greet_behaves(&old_bytes, "reference");
    let new_imports = component_imports(&new_bytes);
    let old_imports = component_imports(&old_bytes);
    let mut sorted_new = new_imports.clone();
    let mut sorted_old = old_imports.clone();
    sorted_new.sort();
    sorted_old.sort();
    assert_eq!(sorted_new, sorted_old, "same imports either way");
    // Byte identity is not required (the component envelopes order their
    // sections differently: the reference lowers the DCE'd engine-service
    // call anyway and places the libc aliases first); the transformed
    // program modules inside ARE byte-identical. Reported for the record.
    eprintln!(
        "sizes: in-process {} bytes, reference {} bytes, identical bytes: {}",
        new_bytes.len(),
        old_bytes.len(),
        new_bytes == old_bytes
    );
    assert_ne!(new_output, old_output);
    assert_ne!(new_bytes, old_bytes, "the envelopes differ by construction");
    let _ = std::fs::remove_dir_all(&root);
}

// --- the link checks (PR #117 follow-up), the memory provider and the
// --- address space (PR #118) ---------------------------------------------------
//
// The packaging boundary's policy, exercised through the public
// `componentize`: every import on every edge against its provider, the
// module names, the shared-memory layout contract, the resolution of the
// program's memory imports (dart:ffi's, under whatever module name) to
// the runtime memory provider, and the address-space contract that
// follows from it. These are ungated — the modules are built from WAT and
// the runtime helpers are the committed asset — so they run without the
// Dart toolchain.

/// The real runtime helpers: the provider every C module is linked
/// against, and the module whose memory the layout contract protects.
const RUNTIME_HELPERS: &[u8] = include_bytes!("../toolchain/assets/runtime_helpers.wasm");

/// The fixture app's witgen document (committed): the world these link
/// tests package for. `componentize` reads it before the checks run.
const FIXTURE_ABI_JSON: &[u8] = include_bytes!(
    "../testdata/c_fixture/dart/lib/src/components/wasmdart_tests_fixture_app.json"
);

fn wat_module(source: &str) -> Vec<u8> {
    wat::parse_str(source).expect("the test module compiles")
}

/// Packages [program] with [extras] and requires the failure, with
/// [expected] somewhere in the message.
fn link_fails(program: &[u8], extras: &[(&str, Vec<u8>)], expected: &str) {
    let modules: Vec<ExtraModule<'_>> = extras
        .iter()
        .map(|(name, bytes)| ExtraModule { name, bytes })
        .collect();
    let error = componentize(&Inputs {
        core_module: program,
        abi_json: FIXTURE_ABI_JSON,
        runtime_helpers: RUNTIME_HELPERS,
        world: "fixture-app",
        extra_modules: &modules,
        admit_clocks: false,
    })
    .expect_err("the packaging step must reject the link");
    assert!(
        error.contains(expected),
        "the error must name the problem; expected {expected:?} in:\n  {error}"
    );
}

/// A program whose only extra-module import is `fixture.fix_count`, the
/// signature the fixture's `@pragma('wasm:import')` declaration lowers to.
fn program_importing_fix_count() -> Vec<u8> {
    wat_module(
        r#"(module
             (import "fixture" "fix_count" (func (param i32 i32) (result i32))))"#,
    )
}

/// A valid fixture module: exports `fix_count` with the imported
/// signature and imports only the runtime helpers' memory.
fn valid_fixture_module() -> Vec<u8> {
    wat_module(
        r#"(module
             (import "env" "memory" (memory 1))
             (func (export "fix_count") (param i32 i32) (result i32)
               i32.const 0))"#,
    )
}

#[test]
fn a_missing_export_fails_the_link_with_the_symbol() {
    link_fails(
        &program_importing_fix_count(),
        &[(
            "fixture",
            wat_module(
                r#"(module
                     (func (export "fix_fill") (param i32 i32) (result i32) i32.const 0))"#,
            ),
        )],
        "no function export named fix_count in extra module fixture",
    );
}

#[test]
fn a_missing_second_import_from_a_valid_provider_fails_the_link() {
    // `env.memory` is satisfied by the runtime helpers; `env.strlen` is
    // not. A check that stops at the first import from a seen provider
    // would let this through to instantiation.
    link_fails(
        &program_importing_fix_count(),
        &[(
            "fixture",
            wat_module(
                r#"(module
                     (import "env" "memory" (memory 1))
                     (import "env" "strlen" (func (param i32) (result i32)))
                     (func (export "fix_count") (param i32 i32) (result i32)
                       i32.const 0))"#,
            ),
        )],
        "no function export named strlen in the runtime helpers",
    );
}

#[test]
fn a_wrong_signature_fails_the_link_naming_both_signatures() {
    link_fails(
        &program_importing_fix_count(),
        &[(
            "fixture",
            wat_module(
                r#"(module
                     (func (export "fix_count") (param i32) (result i32) i32.const 0))"#,
            ),
        )],
        "has signature [i32] -> [i32], but the import needs [i32, i32] -> [i32]",
    );
}

#[test]
fn a_wrong_kind_fails_the_link() {
    // The program imports a memory; the module exports a function of that
    // name.
    link_fails(
        &wat_module(r#"(module (import "fixture" "mem" (memory 1)))"#),
        &[(
            "fixture",
            wat_module(r#"(module (func (export "mem")))"#),
        )],
        "is exported by extra module fixture as a function, not a memory",
    );
}

#[test]
fn an_incompatible_memory_type_fails_the_link_with_both_limits() {
    link_fails(
        &program_importing_fix_count(),
        &[(
            "fixture",
            wat_module(
                r#"(module
                     (import "env" "memory" (memory 100))
                     (func (export "fix_count") (param i32 i32) (result i32)
                       i32.const 0))"#,
            ),
        )],
        "the memory export memory in the runtime helpers is memory 17, which does not satisfy the import (memory 100)",
    );
}

#[test]
fn a_duplicate_module_name_fails_before_any_instantiation() {
    link_fails(
        &program_importing_fix_count(),
        &[
            ("fixture", valid_fixture_module()),
            ("fixture", valid_fixture_module()),
        ],
        "duplicate extra module name fixture",
    );
}

#[test]
fn a_reserved_module_name_fails() {
    link_fails(
        &program_importing_fix_count(),
        &[("libc", valid_fixture_module())],
        "extra module name libc is reserved",
    );
}

#[test]
fn a_dependency_cycle_fails_with_the_modules() {
    link_fails(
        &program_importing_fix_count(),
        &[
            (
                "fixture",
                wat_module(
                    r#"(module
                         (import "b" "tick" (func))
                         (func (export "fix_count") (param i32 i32) (result i32)
                           i32.const 0)
                         (func (export "tock")))"#,
                ),
            ),
            (
                "b",
                wat_module(
                    r#"(module
                         (import "fixture" "tock" (func))
                         (func (export "tick")))"#,
                ),
            ),
        ],
        "extra modules have a dependency cycle: fixture, b",
    );
}

#[test]
fn a_self_import_fails() {
    link_fails(
        &program_importing_fix_count(),
        &[(
            "fixture",
            wat_module(
                r#"(module
                     (import "fixture" "ghost" (func))
                     (func (export "fix_count") (param i32 i32) (result i32)
                       i32.const 0))"#,
            ),
        )],
        "extra module fixture imports itself (fixture.ghost)",
    );
}

#[test]
fn a_sibling_import_is_checked_against_the_sibling() {
    // The sibling exists but does not export the name: the provider is
    // valid, the symbol is not.
    link_fails(
        &program_importing_fix_count(),
        &[
            (
                "fixture",
                wat_module(
                    r#"(module
                         (import "base" "divisor" (func (result i32)))
                         (func (export "fix_count") (param i32 i32) (result i32)
                           i32.const 0))"#,
                ),
            ),
            ("base", wat_module(r#"(module (func (export "other") (result i32) i32.const 2))"#)),
        ],
        "no function export named divisor in extra module base",
    );
}

#[test]
fn a_valid_reverse_ordered_pair_passes_the_link_checks() {
    // The consumer is passed before its provider; the link checks accept
    // the pair (and the instantiation order is the linker's job). The
    // packaging step still fails later — the hand-built program does not
    // implement the world — but not with a link error, which is what this
    // test pins.
    let extras = [
        (
            "fixture",
            wat_module(
                r#"(module
                     (import "env" "memory" (memory 1))
                     (import "base" "divisor" (func (result i32)))
                     (func (export "fix_count") (param i32 i32) (result i32)
                       i32.const 0))"#,
            ),
        ),
        (
            "base",
            wat_module(
                r#"(module
                     (import "env" "memory" (memory 1))
                     (func (export "divisor") (result i32) i32.const 2))"#,
            ),
        ),
    ];
    let modules: Vec<ExtraModule<'_>> = extras
        .iter()
        .map(|(name, bytes)| ExtraModule { name, bytes })
        .collect();
    let error = componentize(&Inputs {
        core_module: &program_importing_fix_count(),
        abi_json: FIXTURE_ABI_JSON,
        runtime_helpers: RUNTIME_HELPERS,
        world: "fixture-app",
        extra_modules: &modules,
        admit_clocks: false,
    })
    .expect_err("the hand-built program does not implement the world");
    for link_error in [
        "no module provides",
        "no function export named",
        "dependency cycle",
        "duplicate extra module name",
        "is reserved",
        "imports itself",
        "shared memory",
        "linear stack",
    ] {
        assert!(
            !error.contains(link_error),
            "the link checks must accept a valid reverse-ordered pair; got:\n  {error}"
        );
    }
}

// --- the shared-memory contract ----------------------------------------------

#[test]
fn an_active_data_segment_in_the_shared_memory_is_rejected() {
    // The collision reproduction's shape: a module that keeps static data
    // in the memory it imports. Two such modules overwrite each other's
    // data at instantiation; the conservative contract rejects the layout
    // before anything is instantiated.
    link_fails(
        &program_importing_fix_count(),
        &[(
            "fixture",
            wat_module(
                r#"(module
                     (import "env" "memory" (memory 1))
                     (func (export "fix_count") (param i32 i32) (result i32)
                       i32.const 0)
                     (data (i32.const 1024) "\02\00\00\00"))"#,
            ),
        )],
        "writes static data into the shared memory",
    );
}

#[test]
fn a_linear_stack_in_a_shared_memory_module_is_rejected() {
    // A mutable global the code reads: the stack-pointer convention. The
    // module imports the shared memory, so its stack's placement is
    // uncoordinated.
    link_fails(
        &program_importing_fix_count(),
        &[(
            "fixture",
            wat_module(
                r#"(module
                     (import "env" "memory" (memory 1))
                     (global $sp (mut i32) i32.const 65536)
                     (func (export "fix_count") (param i32 i32) (result i32)
                       (global.get $sp)
                       i32.load
                       ))"#,
            ),
        )],
        "uses a linear stack",
    );
}

#[test]
fn a_module_with_its_own_memory_is_not_subject_to_the_shared_contract() {
    // Defines its own memory (imports none): its data and stack are its
    // own, so the layout checks leave it alone. The packaging step still
    // fails later on the hand-built program, but not with a layout error.
    let extras = [(
        "fixture",
        wat_module(
            r#"(module
                 (memory 1)
                 (global $sp (mut i32) i32.const 0)
                 (func (export "fix_count") (param i32 i32) (result i32)
                   (global.get $sp)
                   i32.load)
                 (data (i32.const 0) "\02\00\00\00"))"#,
        ),
    )];
    let modules: Vec<ExtraModule<'_>> = extras
        .iter()
        .map(|(name, bytes)| ExtraModule { name, bytes })
        .collect();
    let error = componentize(&Inputs {
        core_module: &program_importing_fix_count(),
        abi_json: FIXTURE_ABI_JSON,
        runtime_helpers: RUNTIME_HELPERS,
        world: "fixture-app",
        extra_modules: &modules,
        admit_clocks: false,
    })
    .expect_err("the hand-built program does not implement the world");
    assert!(
        !error.contains("shared memory") && !error.contains("linear stack"),
        "a module that owns its memory is outside the contract; got:\n  {error}"
    );
}

// --- the validator -----------------------------------------------------------

#[test]
fn the_validator_features_match_the_host_compile_profile() {
    // Mirrors host/src/compile_profile.rs: the features the host's engine
    // enables are the features the assembled component is validated with,
    // so "assembles" means "loads".
    let features = tina_wasm_host::componentize::wasm_features();
    for flag in [
        wasmparser::WasmFeatures::GC,
        wasmparser::WasmFeatures::FUNCTION_REFERENCES,
        wasmparser::WasmFeatures::EXCEPTIONS,
        wasmparser::WasmFeatures::COMPONENT_MODEL,
        wasmparser::WasmFeatures::CM_ASYNC,
        wasmparser::WasmFeatures::CM_MORE_ASYNC_BUILTINS,
    ] {
        assert!(
            features.contains(flag),
            "the validator must accept everything the host compiles: {flag:?} is off"
        );
    }
}

/// The component builder's instance/export encoding: a second exported
/// instance refers to its OWN instance, not the first one's. (Re-homed
/// from `component.rs`: the shared source is compiled by the standalone
/// crate too, which has no wasmtime; the host crate keeps the test.)
#[test]
fn a_second_export_refers_to_its_own_instance() {
    use tina_wasm_host::componentize::component::{ComponentBuilder, Sort};
    use wasmtime::component::{types::ComponentItem, Component};
    use wasmtime::Engine;

    let mut builder = ComponentBuilder::new();
    let first = builder.instance(vec![]);
    builder.export("first", Sort::ComponentInstance, first);
    let second = builder.instance(vec![("child".into(), Sort::ComponentInstance, first)]);
    builder.export("second", Sort::ComponentInstance, second);

    let engine = Engine::default();
    let component = Component::new(&engine, builder.finish()).unwrap();
    let ty = component.component_type();
    let export = ty.get_export(&engine, "second").unwrap();
    let ComponentItem::ComponentInstance(instance) = export.ty else {
        panic!("expected an exported interface");
    };
    assert!(instance.exports(&engine).any(|(name, _)| name == "child"));
}

// --- the memory provider and the address space (PR #118) ---------------------
//
// The program imports a memory under a module name that is not the
// runtime helpers' — dart:ffi's `ffi` in 3.14, whatever the SDK's FFI
// support calls it. That name resolves to the runtime memory provider
// (the one memory every C module is instantiated against), and the
// program's pointers address it. `link_fails` drives the checks through
// the public `componentize`; `program_component` drives the instantiation
// the way `assemble` does and requires the component to load.

/// Links [program] with [extras] (`(name, bytes)`) the way `assemble`
/// does — each extra instantiated against the runtime helpers, then ONE
/// program argument per module name, with a memory-provider name getting
/// the runtime helpers' instance merged with the extra of that name —
/// and returns the component.
fn program_component(program: &[u8], extras: &[(&str, &[u8])]) -> Result<Vec<u8>, String> {
    let json: AbiJson =
        serde_json::from_slice(FIXTURE_ABI_JSON).expect("the pinned document parses");
    let abi = Abi::from_json(&json, "fixture-app")?;
    let info = CoreModule::parse(program)?;
    let memory_names = memory_providers(&info);
    let mut linker = Linker::new(abi);
    let (libc, program_module) = linker.stage_modules(RUNTIME_HELPERS, program.to_vec());
    let mut instances: Vec<(String, u32, CoreModule)> = Vec::new();
    for (name, bytes) in extras {
        let core = CoreModule::parse(bytes)?;
        let args = core
            .imports()
            .iter()
            .filter(|import| matches!(import.module.as_str(), "libc" | "env"))
            .map(|import| (import.module.clone(), libc))
            .collect();
        let module = linker.define_extra_module(bytes.to_vec());
        instances.push(((*name).to_owned(), linker.instantiate_module(module, args), core));
    }
    let mut args = Vec::new();
    for (name, instance, core) in &instances {
        if memory_names.contains(name) {
            args.push(linker.memory_argument(libc, name, Some((*instance, core)))?);
        } else {
            args.push((name.clone(), *instance));
        }
    }
    for name in &memory_names {
        if !instances.iter().any(|(existing, _, _)| existing == name) {
            args.push(linker.memory_argument(libc, name, None)?);
        }
    }
    let component_instance = linker.core_inline_exports(vec![]);
    linker.instantiate_program(program_module, libc, component_instance, &args);
    Ok(linker.into_component())
}

fn assert_loads(component: &[u8]) {
    wasmtime::component::Component::new(&wasmtime::Engine::default(), component)
        .expect("the component parses and validates");
}

/// A program importing the runtime memory AND a function through the
/// same name, the way an asset-less `@Native` binding would.
fn ffi_program() -> Vec<u8> {
    wat_module(
        r#"(module
             (import "ffi" "memory" (memory 1))
             (import "ffi" "fix_count" (func (param i32 i32) (result i32))))"#,
    )
}

/// The fixture's shape under the name `ffi`: exports the function,
/// imports the shared memory (no memory of its own).
fn ffi_extra_importing_memory() -> Vec<u8> {
    wat_module(
        r#"(module
             (import "env" "memory" (memory 1))
             (func (export "fix_count") (param i32 i32) (result i32) i32.const 0))"#,
    )
}

#[test]
fn the_memory_provider_name_merges_the_runtime_memory_with_a_module_of_that_name() {
    // Before PR #118's finding 3 this produced two arguments named `ffi`
    // and the component was rejected at load ("duplicate module
    // instantiation argument named `ffi`").
    let component = program_component(&ffi_program(), &[("ffi", &ffi_extra_importing_memory())])
        .expect("the name merges");
    assert_loads(&component);
}

#[test]
fn without_a_module_of_that_name_the_runtime_helpers_provide_the_memory() {
    let program = wat_module(r#"(module (import "ffi" "memory" (memory 1)))"#);
    let component = program_component(&program, &[]).expect("the runtime provides ffi.memory");
    assert_loads(&component);
}

#[test]
fn the_memory_provider_resolution_does_not_depend_on_the_name_ffi() {
    // dart:ffi's import module name is the SDK's choice; the resolution
    // is "a memory import under a name that is not the runtime helpers'
    // own", whatever the name.
    let program = wat_module(r#"(module (import "sdk.pointers" "memory" (memory 1)))"#);
    let component = program_component(&program, &[]).expect("any name resolves to the runtime");
    assert_loads(&component);
}

#[test]
fn function_imports_through_the_memory_provider_name_need_a_module_of_that_name() {
    // The runtime helpers provide the memory under that name, not
    // functions: `ffi.fix_count` has no provider unless a module named
    // `ffi` is linked (an asset-less `@Native` names that module).
    link_fails(
        &wat_module(
            r#"(module
                 (import "ffi" "memory" (memory 1))
                 (import "ffi" "fix_count" (func (param i32 i32) (result i32))))"#,
        ),
        &[],
        "the program imports ffi.fix_count, which no module provides",
    );
}

#[test]
fn a_module_of_the_memory_provider_name_provides_the_functions() {
    let program = wat_module(
        r#"(module (import "ffi" "fix_count" (func (param i32 i32) (result i32))))"#,
    );
    let component = program_component(&program, &[("ffi", &ffi_extra_importing_memory())])
        .expect("the module provides it");
    assert_loads(&component);
}

#[test]
fn the_memory_import_is_validated_against_the_runtime_helpers_under_any_name() {
    // The import wants 100 pages; the runtime helpers export 17.
    link_fails(
        &wat_module(r#"(module (import "sdk.pointers" "memory" (memory 100)))"#),
        &[],
        "the program imports sdk.pointers.memory: the memory export memory in the runtime \
         helpers is memory 17, which does not satisfy the import (memory 100)",
    );
}

// --- the address-space contract ----------------------------------------------

#[test]
fn a_module_with_its_own_memory_behind_the_program_s_pointers_is_rejected() {
    // The review's reproduction: the fixture rebuilt with a private
    // memory packaged fine, reported the shared `ffi.memory`, and trapped
    // out of bounds in `fix_count` — the module's loads and stores hit
    // its own 64 KB memory, not the one the pointers address. A packaging
    // failure now, naming the module, the memory and the pointer memory.
    let private = wat_module(
        r#"(module
             (memory 1)
             (func (export "fix_count") (param i32 i32) (result i32) i32.const 0))"#,
    );
    link_fails(
        &ffi_program_with_fixture(),
        &[("fixture", private)],
        "extra module fixture defines its own linear memory (memory 0), but the program's \
         pointers address the shared runtime memory (it imports ffi.memory, which the \
         runtime helpers provide)",
    );
}

/// The fixture's real shape: the program imports dart:ffi's memory, the
/// fixture's functions through the asset-id module name, and its own
/// heap from `libc`.
fn ffi_program_with_fixture() -> Vec<u8> {
    wat_module(
        r#"(module
             (import "ffi" "memory" (memory 0))
             (import "libc" "memory" (memory 17))
             (import "fixture" "fix_count" (func (param i32 i32) (result i32))))"#,
    )
}

#[test]
fn a_module_that_also_imports_the_shared_memory_is_still_rejected_when_it_defines_one() {
    // Two memories: the shared one and its own. Its own is an address
    // space the program's pointers do not address.
    let extra = wat_module(
        r#"(module
             (import "env" "memory" (memory 1))
             (memory 1)
             (func (export "fix_count") (param i32 i32) (result i32) i32.const 0))"#,
    );
    link_fails(
        &ffi_program_with_fixture(),
        &[("fixture", extra)],
        "extra module fixture defines its own linear memory (memory 1)",
    );
}

#[test]
fn a_module_named_like_the_memory_provider_with_its_own_memory_is_rejected() {
    // Its `memory` export would have to be the runtime's; it is its own.
    let extra = wat_module(
        r#"(module
             (memory (export "memory") 1)
             (func (export "fix_count") (param i32 i32) (result i32) i32.const 0))"#,
    );
    link_fails(
        &ffi_program(),
        &[("ffi", extra)],
        "extra module ffi defines its own linear memory (memory 0)",
    );
}

#[test]
fn a_memory_import_under_another_name_is_refused_at_the_link() {
    // The provider instance exports its memory as `<name>.memory` and
    // under no other name; an import spelled otherwise used to reach
    // component validation unnamed (review round 3).
    let program = wat_module(r#"(module (import "ffi" "heap" (memory 1)))"#);
    link_fails(
        &program,
        &[("ffi", ffi_extra_importing_memory())],
        "the program imports a memory as ffi.heap: the provider for that name is the runtime \
         helpers, which export their memory as ffi.memory",
    );
}

#[test]
fn a_function_named_memory_in_the_merged_module_is_refused() {
    // Its function `memory` would sit beside the runtime memory exported
    // as `memory` in one instance: two exports of one name.
    let extra = wat_module(
        r#"(module
             (import "env" "memory" (memory 1))
             (func (export "fix_count") (param i32 i32) (result i32) i32.const 0)
             (func (export "memory") (param i32 i32) (result i32) i32.const 0))"#,
    );
    link_fails(
        &ffi_program(),
        &[("ffi", extra)],
        "extra module ffi exports a function named memory",
    );
}

#[test]
fn a_global_export_in_the_merged_module_is_refused() {
    // The merge carries the runtime memory and the module's functions; a
    // global or table used to be dropped without a word.
    let extra = wat_module(
        r#"(module
             (import "env" "memory" (memory 1))
             (global $c (mut i32) (i32.const 0))
             (export "counter" (global $c))
             (func (export "fix_count") (param i32 i32) (result i32) i32.const 0))"#,
    );
    link_fails(
        &ffi_program(),
        &[("ffi", extra)],
        "extra module ffi exports a global named counter: the program imports its memory \
         through that name",
    );
}

#[test]
fn the_linker_refuses_to_merge_a_module_that_exports_its_own_memory() -> Result<(), String> {
    // Defense in depth behind the check above: `memory_argument` itself
    // never merges a memory export into the provider's instance.
    let json: AbiJson =
        serde_json::from_slice(FIXTURE_ABI_JSON).expect("the pinned document parses");
    let abi = Abi::from_json(&json, "fixture-app")?;
    let mut linker = Linker::new(abi);
    let (libc, _) = linker.stage_modules(RUNTIME_HELPERS, Vec::new());
    let extra = wat_module(
        r#"(module
             (memory (export "memory") 1)
             (func (export "fix_count") (param i32 i32) (result i32) i32.const 0))"#,
    );
    let module = linker.define_extra_module(extra.clone());
    let instance = linker.instantiate_module(module, vec![]);
    let error = linker
        .memory_argument(libc, "ffi", Some((instance, &CoreModule::parse(&extra)?)))
        .expect_err("a module with its own memory cannot join the provider");
    assert!(
        error.contains("exports its own memory"),
        "the rejection must name the conflict:\n  {error}"
    );
    Ok(())
}

#[test]
fn a_module_with_its_own_memory_is_fine_for_a_program_that_imports_none() {
    // No memory import, no pointers into a module: a self-contained
    // module is legitimate. (Not the case for a dart2wasm program, which
    // imports its own heap.)
    let extras = [(
        "fixture",
        wat_module(
            r#"(module
                 (memory 1)
                 (func (export "fix_count") (param i32 i32) (result i32) i32.const 0))"#,
        ),
    )];
    let modules: Vec<ExtraModule<'_>> = extras
        .iter()
        .map(|(name, bytes)| ExtraModule { name, bytes })
        .collect();
    let error = componentize(&Inputs {
        core_module: &program_importing_fix_count(),
        abi_json: FIXTURE_ABI_JSON,
        runtime_helpers: RUNTIME_HELPERS,
        world: "fixture-app",
        extra_modules: &modules,
        admit_clocks: false,
    })
    .expect_err("the hand-built program does not implement the world");
    assert!(
        !error.contains("defines its own linear memory"),
        "a program without a memory import passes no pointers into a module; got:\n  {error}"
    );
}
