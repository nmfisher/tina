//! In-process componentization of dart2wasm modules: the compile
//! service's standard path, replacing the `wt-aot` wasm_tools componentize
//! subprocess. A Rust port of the Dart componentizer in wasm.dart's
//! `pkg/wasm_tools` (`compiler/transform.dart`, `abi/linker.dart`,
//! `components/*.dart`), driven by the same inputs: the core module
//! dart2wasm produced, the pinned ABI json witgen produced for the
//! standard world, and `runtime_helpers.wasm`.
//!
//! What comes out is the same component the Dart toolchain assembles: the
//! runtime helpers instantiated as `libc`, the transformed program
//! instantiated against it and against a `component` instance of canon
//! lowerings (the WIT imports plus the embedder's implicit imports —
//! stdout streams, stack-trace capture, randomness, `canon context.get`),
//! and the plugin interface exported as an instance of lifted functions.
//!
//! Where the Dart toolchain would hand a plugin a host dependency this
//! host's admission refuses (`wasi:clocks/*`, `wasi:random/random`,
//! `wasm:dart/timeline`), the port fails the compile with the reason
//! instead of building a component that cannot load.

pub mod abi;
pub mod component;
pub mod core;

use std::collections::HashSet;

use abi::{
    Abi, AbiFunction, AbiInterface, AbiJson, CanonicalOptions, ImportResolution, ImportedFunction,
    PrimitiveKind, TypeKind,
};
use component::Linker;
use core::{bodies, CoreModule, ImportKind, Transform};

type Result<T> = std::result::Result<T, String>;

/// The componentizer's inputs.
pub struct Inputs<'a> {
    /// dart2wasm's output module.
    pub core_module: &'a [u8],
    /// The witgen ABI json pinned for the standard world.
    pub abi_json: &'a [u8],
    /// `runtime_helpers.wasm` (the Dart toolchain's libc).
    pub runtime_helpers: &'a [u8],
    /// The world the ABI was generated for (`plugin-component`).
    pub world: &'a str,
}

/// What the componentizer did, for the compile log and the tests.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Report {
    /// The `dart.*` imports rewired to the embedder's own exports.
    pub rewired: Vec<String>,
    /// The imports replaced by appended stubs.
    pub stubbed: Vec<String>,
    /// The imports renamed into the `component`/`libc` instances.
    pub renamed: Vec<String>,
    /// The `component.*` imports wired into the component instance.
    pub wired: Vec<String>,
    /// The interfaces the component imports.
    pub imports: Vec<String>,
    pub core_module_bytes: usize,
    pub component_bytes: usize,
}

/// Componentizes [inputs]; returns the component bytes and the report.
pub fn componentize(inputs: &Inputs<'_>) -> Result<(Vec<u8>, Report)> {
    let json: AbiJson = serde_json::from_slice(inputs.abi_json)
        .map_err(|error| format!("the ABI json is not the witgen document: {error}"))?;
    let mut abi = Abi::from_json(&json, inputs.world)?;
    let module = CoreModule::parse(inputs.core_module)?;
    let mut report = Report {
        core_module_bytes: inputs.core_module.len(),
        ..Report::default()
    };
    let transformed = transform(module, &mut abi, &mut report)?;
    // Diagnostics: TINA_COMPONENTIZE_DUMP=<dir> keeps the intermediates.
    if let Some(dir) = std::env::var_os("TINA_COMPONENTIZE_DUMP") {
        let _ = std::fs::create_dir_all(&dir);
        let _ = std::fs::write(std::path::Path::new(&dir).join("core.transformed.wasm"), &transformed);
    }
    let component = assemble(&abi, inputs.runtime_helpers, transformed, &mut report)?;
    if let Some(dir) = std::env::var_os("TINA_COMPONENTIZE_DUMP") {
        let _ = std::fs::write(std::path::Path::new(&dir).join("component.wasm"), &component);
    }
    report.component_bytes = component.len();
    Ok((component, report))
}

/// `ModuleTransformer.transform`: rewire the embedder's `dart.*` imports,
/// register the implicit component imports, prune exports, and add the
/// start wrapper. Returns the transformed module.
fn transform(module: CoreModule, abi: &mut Abi, report: &mut Report) -> Result<Vec<u8>> {
    let mut transform = Transform::new(module);
    patch_imports(&mut transform, abi, report)?;
    // Every exported ABI function, its post-return, the async callback,
    // and the component's resource destructors survive; nothing else does.
    let mut expected: Vec<String> = Vec::new();
    for export in &abi.exports {
        for function in &export.functions {
            expected.push(function.exported_name.clone());
            if function.options.uses_callback {
                expected.push("callback".into());
            }
            if let Some(post_return) = &function.options.post_return {
                expected.push(post_return.clone());
            }
        }
    }
    transform.keep_only_exports(&expected)?;
    run_main_on_instantiation(&mut transform)?;
    transform.finish()
}

const RUNTIME_MATH_IMPORTS: &[&str] = &[
    "mathPow",
    "mathAtan2",
    "mathSin",
    "mathCos",
    "mathTan",
    "mathAcos",
    "mathAsin",
    "mathAtan",
    "mathExp",
    "mathLog",
];

/// The replacers for the SDK's `dart.*` externals the embedder implements
/// (`_ComponentImport` subclasses in transform.dart).
#[derive(Clone, Copy, PartialEq, Eq)]
enum Replacer {
    Random,
    Print,
    Clock,
    StackTrace,
    Timeline,
    DarkArts,
}

fn replacer_for(name: &str) -> Option<Replacer> {
    Some(match name {
        "randomInt" | "randomIntSecure" => Replacer::Random,
        "print" => Replacer::Print,
        "wasi_now" | "wasi_iana_id" | "wasi_monotonic_now" | "wasi_monotonic_getResolution"
        | "wasi_monotonic_waitFor" => Replacer::Clock,
        "stackTraceGetCurrent" | "stackTraceToString" => Replacer::StackTrace,
        "timelineStreamEnabled" | "reportTaskEvent" => Replacer::Timeline,
        "unboxExternRef" | "boxExternRef" | "getClassId" => Replacer::DarkArts,
        _ => return None,
    })
}

fn patch_imports(transform: &mut Transform, abi: &mut Abi, report: &mut Report) -> Result<()> {
    let imports: Vec<_> = transform.imports().to_vec();
    let mut handled: HashSet<usize> = HashSet::new();
    // The `dart.*` imports the module still declares are the "is this
    // feature used" signal (dart2wasm drops them under DCE).
    let dart_used = |name: &str| {
        imports
            .iter()
            .any(|import| import.module == "dart" && import.name == name)
    };

    // First pass: the replacers, which register the implicit imports.
    for (index, import) in imports.iter().enumerate() {
        if import.module != "dart" {
            continue;
        }
        let Some(replacer) = replacer_for(&import.name) else {
            continue;
        };
        match replacer {
            Replacer::Random => {
                // `dart.randomInt` becomes a WASI insecure-random import
                // of the same core signature (a rename of the import).
                // The secure variant would need `wasi:random/random`,
                // which this host's admission refuses.
                if import.name == "randomIntSecure" {
                    return Err(
                        "the plugin uses dart:math's secure randomness (dart.randomIntSecure), \
                         which needs the wasi:random/random import the host does not admit"
                            .into(),
                    );
                }
                let interface = "wasi:random/insecure@0.3.0";
                abi.ensure_interface(interface);
                if abi.interfaces.get(interface).is_some_and(|candidate| candidate.exported_functions.is_empty()) {
                    let u8 = abi.push_type(TypeKind::Primitive(abi::Primitive::U8));
                    let bytes_result = abi.push_type(TypeKind::List(u8));
                    let u64 = abi.push_type(TypeKind::Primitive(abi::Primitive::U64));
                    abi.interfaces.insert(
                        interface.to_owned(),
                        AbiInterface {
                            full_name: interface.to_owned(),
                            exported_types: Vec::new(),
                            exported_functions: vec![
                                (
                                    "get-insecure-random-bytes".into(),
                                    AbiFunction {
                                        is_async: false,
                                        parameters: vec![("max-len".into(), u64)],
                                        result: Some(bytes_result),
                                    },
                                ),
                                (
                                    "get-insecure-random-u64".into(),
                                    AbiFunction {
                                        is_async: false,
                                        parameters: Vec::new(),
                                        result: Some(u64),
                                    },
                                ),
                            ],
                        },
                    );
                }
                // A new import at the end of the import list, the old
                // one's references patched to it (the Dart's shape).
                let import_name = format!("implicitImport_{}", import.name);
                let renamed = transform.append_import_like(index, "component", &import_name)?;
                transform.remove_function_import(index, renamed)?;
                abi.imports.push(ImportedFunction {
                    import_name: import_name.clone(),
                    lower_options: CanonicalOptions::default(),
                    resolution: ImportResolution::InstanceFunction {
                        interface: interface.to_owned(),
                        function: "get-insecure-random-u64".into(),
                    },
                    exists_in_program: true,
                });
                report.renamed.push(format!("dart.{} -> component.{import_name}", import.name));
                handled.insert(index);
            }
            Replacer::Print => {
                register_stdout(abi)?;
            }
            Replacer::Clock => {
                // Clocks: stubbed when the feature is unused; used, they
                // need wasi:clocks, which the host does not admit.
                let used = match import.name.as_str() {
                    "wasi_now" => dart_used("currentTime"),
                    "wasi_iana_id" => dart_used("timeZoneNameForClampedSeconds"),
                    "wasi_monotonic_now" => dart_used("monotonicClockTicks"),
                    "wasi_monotonic_getResolution" => {
                        dart_used("monotonicClockFrequency") || dart_used("monotonicClockTicks")
                    }
                    "wasi_monotonic_waitFor" => true,
                    _ => true,
                };
                if used {
                    return Err(format!(
                        "the plugin uses dart:io clocks (dart.{}), which need the \
                         wasi:clocks imports the host does not admit",
                        import.name
                    ));
                }
                let type_index = match &transform.module().imports()[index].kind {
                    ImportKind::Func(type_index) => *type_index,
                    _ => unreachable!(),
                };
                let returns_i64 = transform
                    .module()
                    .function_type(type_index)
                    .map(|(_, results)| results.len() == 1)
                    .unwrap_or(false);
                // Unnamed, as the Dart's clock stubs are.
                let target = transform.append_function(
                    type_index,
                    if returns_i64 { bodies::const_i64_zero() } else { bodies::empty() },
                    "",
                )?;
                transform.remove_function_import(index, target)?;
                report.stubbed.push(format!("dart.{}", import.name));
                handled.insert(index);
            }
            Replacer::StackTrace | Replacer::Timeline => {
                // Resolved for the whole module after the loop (the
                // declared component import exists whether or not a
                // `dart.*` import survived DCE).
            }
            Replacer::DarkArts => {
                // externref box/unbox and class ids against the embedder's
                // string wrapper struct.
                let wrapper = transform.module().externref_wrapper_struct()?;
                let type_index = match &transform.module().imports()[index].kind {
                    ImportKind::Func(type_index) => *type_index,
                    _ => unreachable!(),
                };
                let body = match import.name.as_str() {
                    "unboxExternRef" => bodies::externref_struct_get(wrapper, 2),
                    "getClassId" => bodies::externref_struct_get(wrapper, 0),
                    "boxExternRef" => bodies::externref_struct_new(wrapper),
                    _ => unreachable!(),
                };
                let target = transform.append_function(type_index, body, &format!("{}Impl", import.name))?;
                transform.remove_function_import(index, target)?;
                report.stubbed.push(format!("dart.{}", import.name));
                handled.insert(index);
            }
        }
    }

    resolve_stack_trace(transform, abi, report, &imports, &dart_used)?;
    resolve_timeline(transform, abi, report, &imports, &dart_used)?;

    // Second pass: everything else.
    let mut unused_component_imports: HashSet<String> =
        abi.imports.iter().map(|import| import.import_name.clone()).collect();
    for (index, import) in imports.iter().enumerate() {
        if handled.contains(&index) || transform.is_removed(index) {
            continue;
        }
        if import.module == "dart" && matches!(import.kind, ImportKind::Func(_)) {
            if let Some(export) = transform.module().exported_function(&import.name) {
                transform.remove_function_import(index, export)?;
                report.rewired.push(format!("dart.{} -> {}", import.name, import.name));
                continue;
            }
            if RUNTIME_MATH_IMPORTS.contains(&import.name.as_str()) {
                transform.rename_import(index, "libc", &format!("dart_{}", import.name))?;
                report.renamed.push(format!("dart.{} -> libc.dart_{}", import.name, import.name));
                continue;
            }
            return Err(format!(
                "unsupported SDK import dart.{}: the embedder implements neither it nor a stub",
                import.name
            ));
        }
        if import.module == "libc" {
            continue;
        }
        if import.module == "component" {
            // Implicit dependencies registered above resolve like any
            // other ABI import.
            if unused_component_imports.remove(&import.name) {
                if let Some(abi_import) = abi.imports.iter_mut().find(|candidate| candidate.import_name == import.name) {
                    abi_import.exists_in_program = true;
                }
                continue;
            }
            // The canon intrinsics pkg:wasm_components declares.
            if import.name.starts_with("canon.") {
                match import.name.as_str() {
                    "canon.context.get_i32_0" => {
                        abi.imports.push(ImportedFunction {
                            import_name: import.name.clone(),
                            lower_options: CanonicalOptions::default(),
                            resolution: ImportResolution::ContextGet { slot: 0 },
                            exists_in_program: true,
                        });
                        continue;
                    }
                    other => {
                        return Err(format!(
                            "unsupported canon intrinsic component.{other}"
                        ))
                    }
                }
            }
            return Err(format!(
                "import component.{} is not registered in the ABI",
                import.name
            ));
        }
        return Err(format!(
            "unsupported import {}.{}: the componentizer knows libc, component and dart",
            import.module, import.name
        ));
    }
    Ok(())
}

/// `_StackTraceImports`: the embedder's declared capture import is
/// stubbed when no StackTrace is ever read, otherwise wired to the
/// host's `wasm:dart/trace` capture.
fn resolve_stack_trace(
    transform: &mut Transform,
    abi: &mut Abi,
    report: &mut Report,
    imports: &[core::Import],
    dart_used: &dyn Fn(&str) -> bool,
) -> Result<()> {
    let capture = "implicitImport_stackTraceCaptureUtf16";
    let declared = imports
        .iter()
        .position(|import| import.module == "component" && import.name == capture);
    if !dart_used("stackTraceGetCurrent") && !dart_used("stackTraceToString") {
        if let Some(position) = declared {
            let type_index = match &transform.module().imports()[position].kind {
                ImportKind::Func(type_index) => *type_index,
                _ => unreachable!(),
            };
            let target = transform.append_function(
                type_index,
                bodies::stack_trace_capture_stub(),
                "stackTraceCaptureStub",
            )?;
            transform.remove_function_import(position, target)?;
            report.stubbed.push(format!("component.{capture}"));
        }
        return Ok(());
    }
    let interface = "wasm:dart/trace@1.0.0";
    if !abi.interfaces.contains_key(interface) {
        let u32 = abi.push_type(TypeKind::Primitive(abi::Primitive::U32));
        let string = abi.push_type(TypeKind::Primitive(abi::Primitive::String));
        abi.interfaces.insert(
            interface.to_owned(),
            AbiInterface {
                full_name: interface.to_owned(),
                exported_types: Vec::new(),
                exported_functions: vec![(
                    "capture-utf16".into(),
                    AbiFunction {
                        is_async: false,
                        parameters: vec![("capacity".into(), u32)],
                        result: Some(string),
                    },
                )],
            },
        );
    }
    abi.imports.push(ImportedFunction {
        import_name: capture.into(),
        lower_options: CanonicalOptions {
            uses_memory: true,
            uses_strings: true,
            uses_realloc: true,
            ..CanonicalOptions::default()
        },
        resolution: ImportResolution::InstanceFunction {
            interface: interface.to_owned(),
            function: "capture-utf16".into(),
        },
        exists_in_program: declared.is_some(),
    });
    Ok(())
}

/// `_TimelineImports`: `wasm:dart/timeline` is not admitted by this host;
/// the declared sink import is stubbed when the timeline is unused, and
/// a plugin that uses it fails the compile instead of building an
/// unloadable component.
fn resolve_timeline(
    transform: &mut Transform,
    abi: &mut Abi,
    report: &mut Report,
    imports: &[core::Import],
    dart_used: &dyn Fn(&str) -> bool,
) -> Result<()> {
    let _ = abi;
    if dart_used("timelineStreamEnabled") || dart_used("reportTaskEvent") {
        return Err(
            "the plugin uses dart:developer's timeline, which needs the \
             wasm:dart/timeline import the host does not admit"
                .into(),
        );
    }
    let report_import = "implicitImport_timelineReportTaskEvent";
    if let Some(position) = imports
        .iter()
        .position(|import| import.module == "component" && import.name == report_import)
    {
        let type_index = match &transform.module().imports()[position].kind {
            ImportKind::Func(type_index) => *type_index,
            _ => unreachable!(),
        };
        let target = transform.append_function(
            type_index,
            bodies::const_i32_zero(),
            "timelineReportStub",
        )?;
        transform.remove_function_import(position, target)?;
        report.stubbed.push(format!("component.{report_import}"));
    }
    Ok(())
}

/// `_PrintImports`: the stdout machinery the embedder declares
/// (`tmp_print.dart`), registered so the declared ones resolve. The
/// stream and future primitives the embedder uses ride along, as in the
/// Dart transformer: the module declares whichever its DCE kept.
fn register_stdout(abi: &mut Abi) -> Result<()> {
    let types_index = abi.ensure_interface("wasi:cli/types@0.3.0");
    let error_code = abi.push_owned_type(
        TypeKind::Enum(vec!["io".into(), "illegal-byte-sequence".into(), "pipe".into()]),
        types_index,
        "error-code",
    );
    abi.interfaces.get_mut("wasi:cli/types@0.3.0").expect("just ensured").exported_types =
        vec![("error-code".into(), error_code)];
    // `wasi:cli/stdout` sees `error-code` as a `use` of the types
    // interface: an alias, which is what makes the named type valid in
    // an imported instance type.
    let error_code_ref = abi.push_imported_type(types_index, "error-code", error_code);
    let stdout_index = abi.ensure_interface("wasi:cli/stdout@0.3.0");
    let u8 = abi.push_type(TypeKind::Primitive(abi::Primitive::U8));
    let stream_u8 = abi.push_type(TypeKind::Stream(Some(u8)));
    let write_result = abi.push_type(TypeKind::Result { ok: None, err: Some(error_code_ref) });
    let write_future = abi.push_type(TypeKind::Future(Some(write_result)));
    abi.interfaces.get_mut("wasi:cli/stdout@0.3.0").expect("just ensured").exported_functions =
        vec![(
            "write-via-stream".into(),
            // A plain function returning a future (the Dart's encoding of
            // wasi's `async func`): the canonical ABI of `async` lowering
            // is a sync core call producing the future handle.
            AbiFunction {
                is_async: false,
                parameters: vec![("data".into(), stream_u8)],
                result: Some(write_future),
            },
        )];
    let _ = stdout_index;
    let register = |abi: &mut Abi, name: &str, resolution: ImportResolution, options: CanonicalOptions| {
        if abi.imports.iter().any(|import| import.import_name == name) {
            return;
        }
        abi.imports.push(ImportedFunction {
            import_name: name.into(),
            lower_options: options,
            resolution,
            exists_in_program: true,
        });
    };
    register(
        abi,
        "implicitImport_stdoutWriteViaStream",
        ImportResolution::InstanceFunction {
            interface: "wasi:cli/stdout@0.3.0".into(),
            function: "write-via-stream".into(),
        },
        CanonicalOptions::default(),
    );
    let async_memory = || CanonicalOptions {
        is_async: true,
        uses_memory: true,
        ..CanonicalOptions::default()
    };
    register(
        abi,
        "implicitImport_stdoutStreamNew",
        ImportResolution::PrimitiveType { primitive: PrimitiveKind::StreamNew, ty: stream_u8 },
        CanonicalOptions::default(),
    );
    register(
        abi,
        "implicitImport_stdoutStreamWrite",
        ImportResolution::PrimitiveType { primitive: PrimitiveKind::StreamWrite, ty: stream_u8 },
        async_memory(),
    );
    register(
        abi,
        "implicitImport_stdoutStreamRead",
        ImportResolution::PrimitiveType { primitive: PrimitiveKind::StreamRead, ty: stream_u8 },
        async_memory(),
    );
    register(
        abi,
        "implicitImport_stdoutStreamDropReadable",
        ImportResolution::PrimitiveType { primitive: PrimitiveKind::StreamDropReadable, ty: stream_u8 },
        CanonicalOptions::default(),
    );
    register(
        abi,
        "implicitImport_stdoutStreamDropWritable",
        ImportResolution::PrimitiveType { primitive: PrimitiveKind::StreamDropWritable, ty: stream_u8 },
        CanonicalOptions::default(),
    );
    register(
        abi,
        "implicitImport_stdoutFutureNew",
        ImportResolution::PrimitiveType { primitive: PrimitiveKind::FutureNew, ty: write_future },
        CanonicalOptions::default(),
    );
    register(
        abi,
        "implicitImport_stdoutFutureWrite",
        ImportResolution::PrimitiveType { primitive: PrimitiveKind::FutureWrite, ty: write_future },
        async_memory(),
    );
    register(
        abi,
        "implicitImport_stdoutFutureRead",
        ImportResolution::PrimitiveType { primitive: PrimitiveKind::FutureRead, ty: write_future },
        async_memory(),
    );
    register(
        abi,
        "implicitImport_stdoutFutureDropReadable",
        ImportResolution::PrimitiveType { primitive: PrimitiveKind::FutureDropReadable, ty: write_future },
        CanonicalOptions::default(),
    );
    register(
        abi,
        "implicitImport_stdoutFutureDropWritable",
        ImportResolution::PrimitiveType { primitive: PrimitiveKind::FutureDropWritable, ty: write_future },
        CanonicalOptions::default(),
    );
    Ok(())
}

/// `_runMainOnInstantiation`: a `_componentStart` function that runs the
/// original start, then `$invokeMain` with an empty argv array.
fn run_main_on_instantiation(transform: &mut Transform) -> Result<()> {
    let invoke_main = transform
        .module()
        .exported_function("$invokeMain")
        .ok_or("expected the compiled app to export $invokeMain")?;
    let type_index = transform
        .module()
        .defined_function_type(invoke_main)
        .ok_or("$invokeMain is not a defined function")?;
    let (params, _) = transform.module().function_type(type_index)?;
    let args_array = match params.first() {
        Some(core::ValType::Ref { index, .. }) => *index,
        _ => return Err("$invokeMain's parameter is not a typed reference".into()),
    };
    let old_start = transform.module().start();
    let unit = transform.ensure_unit_function_type();
    let start = transform.append_function(
        unit,
        bodies::component_start(old_start, args_array, invoke_main),
        "_componentStart",
    )?;
    transform.set_start(start);
    Ok(())
}

/// The component assembly (`ComponentCompiler.run`'s second half).
fn assemble(abi: &Abi, runtime_helpers: &[u8], program: Vec<u8>, report: &mut Report) -> Result<Vec<u8>> {
    let mut linker = Linker::new(abi.clone());
    let (libc, program_module) = linker.stage_modules(runtime_helpers, program);
    // The `component` instance: one inline export per ABI import the
    // module still declares, each a canon lowering.
    let mut inline: Vec<(String, u32)> = Vec::new();
    for import in linker.abi().imports.clone() {
        if !import.exists_in_program {
            continue;
        }
        let core = match &import.resolution {
            ImportResolution::InstanceFunction { interface, function } => {
                linker.lower_imported_function(interface, function, &import.lower_options)?
            }
            ImportResolution::ResourceDrop { resource } => linker.lower_resource_drop(*resource)?,
            ImportResolution::PrimitiveType { primitive, ty } => {
                linker.lower_primitive(*primitive, Some(*ty), &import.lower_options)?
            }
            ImportResolution::PrimitiveOptType { primitive, ty } => {
                linker.lower_primitive(*primitive, *ty, &import.lower_options)?
            }
            ImportResolution::ContextGet { slot } => linker.lower_context_get(*slot)?,
        };
        inline.push((import.import_name.clone(), core));
        report.wired.push(import.import_name);
    }
    let component_instance = linker.core_inline_exports(inline);
    linker.instantiate_program(program_module, libc, component_instance);
    let exports = linker.abi().exports.clone();
    for export in &exports {
        let instance = linker.instantiate_exported_interface(export)?;
        linker.export_instance(&export.interface, instance);
    }
    let component = linker.into_component();
    report.imports = list_imports(&component)?;
    Ok(component)
}

/// The component's import names (its import section), for the report.
fn list_imports(component: &[u8]) -> Result<Vec<String>> {
    let mut imports = Vec::new();
    let mut pos = 8;
    while pos < component.len() {
        let id = component[pos];
        let (size, after) = read_uleb(component, pos + 1)?;
        let mut p = after;
        let end = after + size as usize;
        if id == 10 {
            let count = read_uleb(component, p)?.0;
            p = read_uleb(component, p)?.1;
            for _ in 0..count {
                let tag = component[p];
                p += 1;
                if tag != 0 {
                    return Err("import name tag".into());
                }
                let (length, after) = read_uleb(component, p)?;
                p = after;
                imports.push(String::from_utf8_lossy(&component[p..p + length as usize]).into_owned());
                p += length as usize;
                // sort + index
                let sort = component[p];
                p += 1;
                let (_, after) = read_uleb(component, p)?;
                p = after;
                let _ = sort;
            }
        }
        pos = end;
    }
    Ok(imports)
}

fn read_uleb(bytes: &[u8], pos: usize) -> Result<(u32, usize)> {
    let mut value = 0u32;
    let mut shift = 0;
    let mut pos = pos;
    loop {
        let byte = *bytes.get(pos).ok_or("truncated LEB128")?;
        pos += 1;
        value |= u32::from(byte & 0x7f) << shift;
        if byte < 0x80 {
            return Ok((value, pos));
        }
        shift += 7;
    }
}

