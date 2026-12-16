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
    Primitive, PrimitiveKind, TypeKind,
};
use component::Linker;
use core::{bodies, CoreModule, ImportKind, Transform};

type Result<T> = std::result::Result<T, String>;

/// One extra core module the program imports by name (the C fixture:
/// `@pragma('wasm:import', 'fixture.fix_count')` lowers to a core import
/// `fixture.fix_count`, and dart2wasm's FFI transform lowers an `@Native`
/// external under `@DefaultAsset('package:x/x.dart')` to
/// `package:x/x.dart.fix_count`; the linker instantiates the module
/// passed under that name and passes it to the program).
#[derive(Clone, Copy)]
pub struct ExtraModule<'a> {
    /// The import module name (`fixture` in `fixture.fix_count`).
    pub name: &'a str,
    /// The core module bytes.
    pub bytes: &'a [u8],
}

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
    /// Extra core modules the program imports, each under its own module
    /// name. They are instantiated in dependency order (an extra module
    /// may import another extra module by name, or the runtime helpers as
    /// `libc` / `env`) and passed to the program instantiation.
    pub extra_modules: &'a [ExtraModule<'a>],
    /// Whether the component may import `wasi:clocks`. The packaged host
    /// refuses those imports at plugin admission, so the compile service
    /// keeps the old "the host does not admit" failure; the case runner
    /// serves them (WASI p3), so the standalone packaging tool admits
    /// them. Unused clocks are stubbed either way.
    pub admit_clocks: bool,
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
    /// The extra core modules instantiated, in instantiation order.
    pub extra_modules: Vec<String>,
    /// The memory imports wired to the shared runtime-helpers memory
    /// (`libc`'s `memory`), the memory the C modules are instantiated
    /// with: `ffi.memory` (dart:ffi's linear memory).
    pub shared_memories: Vec<String>,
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

    // The whole link is validated before anything is built: the module
    // names, every import on every edge (the program's and every extra
    // module's, against the runtime helpers under both of its aliases and
    // against the siblings), and the shared-memory layout contract. A bad
    // link fails here — before an output component or a success report
    // exists — so nothing downstream can run an older artifact.
    let runtime = CoreModule::parse(inputs.runtime_helpers)?;
    let extras = parse_extras(inputs.extra_modules)?;
    // The names the program imports a memory through, other than `libc`:
    // dart:ffi's `ffi` in 3.14. Each resolves to the runtime memory
    // provider, which fixes the one memory the program's pointers
    // address — for every module.
    let memory_names = memory_providers(&module);
    check_module_names(&extras)?;
    check_link(&module, &extras, &runtime)?;
    check_address_space(&module, &extras)?;
    check_layouts(&extras)?;
    check_order(&extras)?;

    let transformed = transform(module, &mut abi, &mut report, &extras, inputs.admit_clocks)?;
    // Diagnostics: TINA_COMPONENTIZE_DUMP=<dir> keeps the intermediates.
    if let Some(dir) = std::env::var_os("TINA_COMPONENTIZE_DUMP") {
        let _ = std::fs::create_dir_all(&dir);
        let _ = std::fs::write(std::path::Path::new(&dir).join("core.transformed.wasm"), &transformed);
    }
    let component = assemble(
        &abi,
        inputs.runtime_helpers,
        transformed,
        &extras,
        &memory_names,
        &mut report,
    )?;
    if let Some(dir) = std::env::var_os("TINA_COMPONENTIZE_DUMP") {
        let _ = std::fs::write(std::path::Path::new(&dir).join("component.wasm"), &component);
    }
    // The final artifact is validated with a wasm validator whose feature
    // set matches the host's compile profile: a link that assembles but
    // cannot load is a packaging failure, not a runtime surprise.
    validate_component(&component)?;
    report.component_bytes = component.len();
    Ok((component, report))
}

/// One extra core module, parsed once for the whole componentize: the
/// transform/instantiation view plus the layout facts the shared-memory
/// contract checks.
struct Extra<'a> {
    name: &'a str,
    bytes: &'a [u8],
    core: CoreModule,
    layout: Layout,
}

fn parse_extras<'a>(modules: &[ExtraModule<'a>]) -> Result<Vec<Extra<'a>>> {
    modules
        .iter()
        .map(|extra| {
            let core = CoreModule::parse(extra.bytes)?;
            let layout = Layout::inspect(extra.bytes)?;
            Ok(Extra {
                name: extra.name,
                bytes: extra.bytes,
                core,
                layout,
            })
        })
        .collect()
}

/// The module names the instantiation arguments already use: an extra
/// module under one of them would shadow the provider the program (or the
/// linker) resolves the name to.
const RESERVED_MODULE_NAMES: &[&str] = &["libc", "component", "dart", "env"];

fn check_module_names(extras: &[Extra<'_>]) -> Result<()> {
    for (index, extra) in extras.iter().enumerate() {
        if RESERVED_MODULE_NAMES.contains(&extra.name) {
            return Err(format!(
                "extra module name {} is reserved ({}): the runtime helpers, the \
                 component instance and the SDK imports are wired by the linker \
                 itself; pass the C module under its own name",
                extra.name,
                RESERVED_MODULE_NAMES.join(", ")
            ));
        }
        if extras[..index].iter().any(|other| other.name == extra.name) {
            return Err(format!(
                "duplicate extra module name {}: pass each module once",
                extra.name
            ));
        }
    }
    Ok(())
}

fn no_provider(consumer: &str, import: &core::Import) -> String {
    format!(
        "{consumer} imports {}.{}, which no module provides: pass the providing \
         module with --module <name>=<file> (the runtime helpers are `libc`/`env`)",
        import.module, import.name
    )
}

/// Every import on every edge, checked against its provider before any
/// instantiation: the program's imports and each extra module's, with the
/// runtime helpers reachable under both `libc` and `env`. A provider that
/// is valid for one import is checked again for the next — a missing
/// second symbol from a valid provider is still a broken link.
fn check_link(program: &CoreModule, extras: &[Extra<'_>], runtime: &CoreModule) -> Result<()> {
    for import in program.imports() {
        // `dart.*` and `component.*` are the transform's to resolve
        // (rewired, stubbed or lowered); they never reach instantiation.
        match import.module.as_str() {
            "dart" | "component" => continue,
            "libc" | "env" => {
                validate_import(program, "the program", import, "the runtime helpers", runtime)?
            }
            // A memory imported under any OTHER name is the memory the
            // program's pointers address (dart:ffi's `ffi.memory`), and
            // its provider is the runtime helpers — whatever the name,
            // and whether or not a module of that name is linked (that
            // module's functions join the same instantiation argument in
            // `assemble`; it cannot bring its own memory, see
            // `check_address_space`).
            _ if matches!(import.kind, ImportKind::Memory(_)) => {
                // The name may also be a linked module's: its FUNCTIONS join
                // the memory provider's instance — the runtime helpers'
                // memory plus them, one instance for the whole name (the
                // merge in `Linker::memory_argument`) — and nothing else
                // does. Everything the module exports must fit that, checked
                // here so the merge can never drop or duplicate an export
                // silently; a memory of its own is the address-space case,
                // which `check_address_space` names right after this.
                if let Some(extra) = extras.iter().find(|extra| extra.name == import.module) {
                    if extra.core.exported_function("memory").is_some() {
                        return Err(format!(
                            "extra module {} exports a function named memory: the program \
                             imports its memory through that name, and the provider instance \
                             already exports the runtime memory as memory — two exports of one \
                             name. Rename the function",
                            import.module
                        ));
                    }
                    if extra.core.export(&import.name).is_some_and(|(kind, _)| kind != 2) {
                        validate_import(
                            program,
                            "the program",
                            import,
                            &format!("extra module {}", import.module),
                            &extra.core,
                        )?;
                        continue;
                    }
                    for (export, kind, _) in extra.core.exports() {
                        if *kind == 0 || (*kind == 2 && export == "memory") {
                            continue;
                        }
                        return Err(format!(
                            "extra module {} exports a {} named {}: the program imports its \
                             memory through that name, and the provider instance carries the \
                             runtime memory and the module's functions only — a {} cannot be \
                             merged into it. Drop the export, or give the module a name of its \
                             own",
                            import.module,
                            export_kind_name(*kind),
                            export,
                            export_kind_name(*kind)
                        ));
                    }
                }
                // The provider instance exports its memory under ONE name:
                // `memory`, the runtime helpers' export, which
                // `Linker::memory_argument` builds the merged instance
                // around. A memory imported under any other name has
                // nothing to meet it — here or at instantiation — so it is
                // named now rather than left for component validation.
                if import.name != "memory" {
                    return Err(format!(
                        "the program imports a memory as {}.{}: the provider for that name \
                         is the runtime helpers, which export their memory as {}.memory and \
                         under no other name",
                        import.module, import.name, import.module
                    ));
                }
                validate_import(program, "the program", import, "the runtime helpers", runtime)?
            }
            name => {
                let Some(extra) = extras.iter().find(|extra| extra.name == name) else {
                    return Err(no_provider("the program", import));
                };
                validate_import(
                    program,
                    "the program",
                    import,
                    &format!("extra module {name}"),
                    &extra.core,
                )?;
            }
        }
    }
    for extra in extras {
        for import in extra.core.imports() {
            if import.module == extra.name {
                return Err(format!(
                    "extra module {} imports itself ({}.{}): rename one side of the mapping",
                    extra.name, import.module, import.name
                ));
            }
            match import.module.as_str() {
                "libc" | "env" => validate_import(
                    &extra.core,
                    &format!("extra module {}", extra.name),
                    import,
                    "the runtime helpers",
                    runtime,
                )?,
                name => {
                    let Some(provider) = extras.iter().find(|other| other.name == name) else {
                        return Err(no_provider(&format!("extra module {}", extra.name), import));
                    };
                    validate_import(
                        &extra.core,
                        &format!("extra module {}", extra.name),
                        import,
                        &format!("extra module {name}"),
                        &provider.core,
                    )?;
                }
            }
        }
    }
    Ok(())
}

/// One import against one provider: the export must exist, be of the same
/// kind, and have a compatible type (function signature or memory limits).
fn validate_import(
    consumer: &CoreModule,
    consumer_name: &str,
    import: &core::Import,
    provider_name: &str,
    provider: &CoreModule,
) -> Result<()> {
    let what = format!(
        "{consumer_name} imports {}.{}",
        import.module, import.name
    );
    match &import.kind {
        ImportKind::Func(type_index) => {
            let (params, results) = consumer.function_type(*type_index)?;
            let Some(export) = provider.exported_function(&import.name) else {
                return Err(format!(
                    "{what}: no function export named {} in {provider_name}",
                    import.name
                ));
            };
            let export_type = provider.defined_function_type(export).ok_or_else(|| {
                format!(
                    "{what}: {provider_name} re-exports {} rather than defining it",
                    import.name
                )
            })?;
            let (export_params, export_results) = provider.function_type(export_type)?;
            if params != export_params || results != export_results {
                return Err(format!(
                    "{what}: the function export {} in {provider_name} has signature \
                     {:?} -> {:?}, but the import needs {:?} -> {:?}",
                    import.name, export_params, export_results, params, results
                ));
            }
        }
        ImportKind::Memory(wanted) => {
            let Some((kind, index)) = provider.export(&import.name) else {
                return Err(format!(
                    "{what}: no export named {} in {provider_name}",
                    import.name
                ));
            };
            if kind != 2 {
                return Err(format!(
                    "{what}: {} is exported by {provider_name} as a {}, not a memory",
                    import.name,
                    export_kind_name(kind)
                ));
            }
            let Some(actual) = provider.memory_type(index) else {
                return Err(format!(
                    "{what}: the memory export {} in {provider_name} is out of range",
                    import.name
                ));
            };
            if !actual.satisfies(wanted) {
                return Err(format!(
                    "{what}: the memory export {} in {provider_name} is {}, which does \
                     not satisfy the import ({})",
                    import.name,
                    actual.describe(),
                    wanted.describe()
                ));
            }
        }
        ImportKind::Table | ImportKind::Global | ImportKind::Tag => {
            return Err(format!(
                "{what}: the componentizer wires functions and memories only; a {} import \
                 is not supported",
                import_kind_name(&import.kind)
            ));
        }
    }
    Ok(())
}

fn export_kind_name(kind: u8) -> &'static str {
    match kind {
        0 => "function",
        1 => "table",
        2 => "memory",
        3 => "global",
        4 => "tag",
        _ => "unknown export",
    }
}

fn import_kind_name(kind: &ImportKind) -> &'static str {
    match kind {
        ImportKind::Func(_) => "function",
        ImportKind::Memory(_) => "memory",
        ImportKind::Table => "table",
        ImportKind::Global => "global",
        ImportKind::Tag => "tag",
    }
}

// --- the shared-memory contract ---------------------------------------------

/// What one core module's bytes say about its use of a linear memory it
/// does not own, read structurally — a stripped build keeps the structure
/// and loses the names, so nothing here looks at a name.
#[derive(Debug, Default)]
struct Layout {
    /// The number of imported memories: memory indices below it belong to
    /// a provider (the runtime helpers or a sibling), so the module shares
    /// that memory with everyone else instantiated against it.
    imported_memories: u32,
    /// The number of memories the module DEFINES (its own address space).
    defined_memories: u32,
    /// The memory indices an active data segment writes at instantiation.
    active_data: Vec<u32>,
    /// The module's code reads or writes a mutable global: the linear
    /// stack convention (a stack pointer is a mutable global the function
    /// prologues read and write), i.e. a stack reservation whose placement
    /// nobody coordinated.
    touches_mutable_global: bool,
}

impl Layout {
    fn inspect(bytes: &[u8]) -> Result<Layout> {
        use wasmparser::{DataKind, Operator, Payload, TypeRef};

        let mut layout = Layout::default();
        let mut imported_globals = 0u32;
        let mut mutable_globals: HashSet<u32> = HashSet::new();
        for payload in wasmparser::Parser::new(0).parse_all(bytes) {
            let payload = payload.map_err(|error| format!("parsing the module: {error}"))?;
            match payload {
                Payload::ImportSection(reader) => {
                    for imports in reader {
                        let imports =
                            imports.map_err(|error| format!("parsing the imports: {error}"))?;
                        for entry in imports {
                            let (_, import) =
                                entry.map_err(|error| format!("parsing the imports: {error}"))?;
                            match import.ty {
                                TypeRef::Memory(_) => layout.imported_memories += 1,
                                TypeRef::Global(_) => imported_globals += 1,
                                _ => {}
                            }
                        }
                    }
                }
                Payload::GlobalSection(reader) => {
                    for (defined, global) in reader.into_iter().enumerate() {
                        let global =
                            global.map_err(|error| format!("parsing the globals: {error}"))?;
                        if global.ty.mutable {
                            mutable_globals.insert(imported_globals + defined as u32);
                        }
                    }
                }
                Payload::MemorySection(reader) => {
                    layout.defined_memories = reader.count();
                }
                Payload::DataSection(reader) => {
                    for data in reader {
                        let data = data.map_err(|error| format!("parsing the data segments: {error}"))?;
                        if let DataKind::Active { memory_index, .. } = data.kind {
                            layout.active_data.push(memory_index);
                        }
                    }
                }
                Payload::CodeSectionEntry(body) => {
                    let operators = body
                        .get_operators_reader()
                        .map_err(|error| format!("parsing the code: {error}"))?;
                    for operator in operators {
                        match operator.map_err(|error| format!("parsing the code: {error}"))? {
                            Operator::GlobalGet { global_index }
                            | Operator::GlobalSet { global_index }
                                if mutable_globals.contains(&global_index) =>
                            {
                                layout.touches_mutable_global = true;
                            }
                            _ => {}
                        }
                    }
                }
                _ => {}
            }
        }
        Ok(layout)
    }
}

/// The conservative shared-memory contract for extra modules. The runtime
/// helpers export one linear memory and the allocator; every module
/// instantiated against it shares that memory with the runtime and with
/// the other modules. Nothing coordinates placement between independently
/// linked modules, so a module that assumes it owns addresses in the
/// shared memory can collide with the runtime's data or another module's:
///
/// * an **active data segment** writes static data at a fixed offset at
///   instantiation — two modules with the same layout overwrite each
///   other (the review's reproduction: two globals at the same byte, the
///   second initializer winning);
/// * a **linear stack** (a mutable global the prologues read and write)
///   reserves the addresses below its initial value — two stacks grow
///   through the same bytes.
///
/// The supported subset is the stackless, data-free module on the
/// caller's buffers and the runtime allocator (the fixture as built by
/// `build.sh`: `-Wl,-z,stack-size=0`, explicit exports, no data
/// segments). A module that does not import a memory is not shared and is
/// not checked. Coordinated placement (a relocating loader, or disjoint
/// data/stack ranges reserved through the runtime allocator) is outside
/// this contract; the supported workaround for several C sources is to
/// link their objects into ONE module with wasm-ld, which resolves the
/// C-to-C layout, and keep that module within the contract.
fn check_layouts(extras: &[Extra<'_>]) -> Result<()> {
    for extra in extras {
        for &memory in &extra.layout.active_data {
            if memory < extra.layout.imported_memories {
                return Err(format!(
                    "extra module {} writes static data into the shared memory (an active \
                     data segment targets memory {memory}, which it imports): its placement \
                     is not coordinated with the runtime allocator or the other modules, so \
                     another module's data can occupy the same bytes. Keep the module \
                     data-free (allocate through the runtime allocator), or link the C \
                     objects into one module with wasm-ld, which resolves the C-to-C layout",
                    extra.name
                ));
            }
        }
        if extra.layout.imported_memories > 0 && extra.layout.touches_mutable_global {
            return Err(format!(
                "extra module {} uses a linear stack while importing the shared memory (its \
                 code reads or writes a mutable global, the stack-pointer convention): the \
                 stack's placement is not coordinated with the runtime allocator or the other \
                 modules, so it can collide with their data or stacks. Build the module \
                 stackless (-Wl,-z,stack-size=0) on the caller's buffers, or link the C \
                 objects into one module with wasm-ld",
                extra.name
            ));
        }
    }
    Ok(())
}

/// The instantiation order, checked before anything is built: every extra
/// module's imports must be satisfiable by the runtime helpers or by a
/// sibling that comes before it, and a graph where no module is ready in
/// a round is a cycle. (`assemble` still instantiates in this order; the
/// check here is what makes a cycle a packaging failure — before an
/// output component exists — instead of a surprise after the transform.)
fn check_order(extras: &[Extra<'_>]) -> Result<()> {
    let mut ordered: HashSet<&str> = HashSet::new();
    let mut remaining: Vec<&Extra<'_>> = extras.iter().collect();
    while !remaining.is_empty() {
        let mut progressed = false;
        let mut deferred = Vec::new();
        for extra in remaining {
            // An import is satisfiable when its provider is not a sibling
            // (the runtime helpers, or a module `check_link` already
            // validated) or is a sibling ordered in an earlier round.
            let ready = extra.core.imports().iter().all(|import| {
                !extras.iter().any(|sibling| sibling.name == import.module)
                    || ordered.contains(import.module.as_str())
            });
            if ready {
                ordered.insert(extra.name);
                progressed = true;
            } else {
                deferred.push(extra);
            }
        }
        remaining = deferred;
        if !progressed {
            return Err(format!(
                "extra modules have a dependency cycle: {}",
                remaining.iter().map(|extra| extra.name).collect::<Vec<_>>().join(", ")
            ));
        }
    }
    Ok(())
}

/// The module names the program imports a memory through, other than
/// `libc` (the one argument the program instantiation always gets):
/// dart:ffi's `ffi` in 3.14, or `env`, the runtime helpers' other alias.
/// Each resolves to the runtime memory provider. In import order, without
/// repeats.
pub fn memory_providers(program: &CoreModule) -> Vec<String> {
    let mut names: Vec<String> = Vec::new();
    for import in program.imports() {
        if matches!(import.kind, ImportKind::Memory(_))
            && import.module != "libc"
            && !names.contains(&import.module)
        {
            names.push(import.module.clone());
        }
    }
    names
}

// --- the address-space contract ----------------------------------------------

/// The program's pointers (dart:ffi `Pointer<T>` values: i32 addresses)
/// are addresses in the memory its memory imports resolve to — the
/// runtime helpers'. A C module is only usable behind those pointers if
/// its own loads and stores hit the SAME memory: it must import it from
/// the runtime helpers (`libc`/`env`), as `build.sh` builds the fixture
/// (`-Wl,--import-memory`). A module that DEFINES a memory has its own
/// address space: a pointer the runtime allocator returns is out of
/// bounds or wrong inside it. The review's reproduction: the fixture
/// rebuilt with a private memory packaged fine, reported the shared
/// `ffi.memory`, and trapped out of bounds in `fix_count` — a packaging
/// failure is what it must be.
///
/// A program that imports no memory passes no pointers into a module, so
/// for it a self-contained module is fine (not the case for a dart2wasm
/// program: it imports its own heap).
fn check_address_space(program: &CoreModule, extras: &[Extra<'_>]) -> Result<()> {
    let memories = program
        .imports()
        .iter()
        .filter(|import| matches!(import.kind, ImportKind::Memory(_)))
        .collect::<Vec<_>>();
    let Some(pointer_memory) = memories
        .iter()
        .find(|import| !matches!(import.module.as_str(), "libc" | "env"))
        .or_else(|| memories.first())
    else {
        // No memory import at all: no pointer crosses into any module, so
        // there is no address space to share. A dart2wasm program always
        // imports its heap, so this branch cannot fire for one; it exists
        // for a core module that is not a dart2wasm program.
        return Ok(());
    };
    for extra in extras {
        if extra.layout.defined_memories > 0 {
            return Err(format!(
                "extra module {} defines its own linear memory (memory {}), but the \
                 program's pointers address the shared runtime memory (it imports \
                 {}.{}, which the runtime helpers provide): the module's loads and \
                 stores would hit a different address space, so a pointer the \
                 runtime allocator returns is out of bounds or wrong inside it. \
                 Build the module against the shared memory (import it: \
                 -Wl,--import-memory, so it imports env.memory or libc.memory)",
                extra.name,
                extra.layout.imported_memories,
                pointer_memory.module,
                pointer_memory.name
            ));
        }
    }
    Ok(())
}

// --- the final artifact ------------------------------------------------------

/// The wasm features the assembled component is validated with — the
/// host's compile profile (`host/src/compile_profile.rs`): Wasm GC,
/// function references and exceptions for the dart2wasm guest, and the
/// component model with its async lift/lower ABI and the more-async
/// builtins the components use (`future.write` and friends). Keeping them
/// in one place is what makes "assembles" mean "loads": a component that
/// needs a feature the host's engine does not enable fails here, with the
/// validator's reason, instead of at instantiation.
pub fn wasm_features() -> wasmparser::WasmFeatures {
    let mut features = wasmparser::WasmFeatures::default();
    features.set(wasmparser::WasmFeatures::CM_MORE_ASYNC_BUILTINS, true);
    features
}

fn validate_component(component: &[u8]) -> Result<()> {
    let mut validator = wasmparser::Validator::new_with_features(wasm_features());
    validator
        .validate_all(component)
        .map_err(|error| format!("the assembled component does not validate: {error}"))?;
    Ok(())
}

/// `ModuleTransformer.transform`: rewire the embedder's `dart.*` imports,
/// register the implicit component imports, prune exports, and add the
/// start wrapper. Returns the transformed module.
fn transform(
    module: CoreModule,
    abi: &mut Abi,
    report: &mut Report,
    extras: &[Extra<'_>],
    admit_clocks: bool,
) -> Result<Vec<u8>> {
    let mut transform = Transform::new(module);
    patch_imports(&mut transform, abi, report, extras, admit_clocks)?;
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

fn patch_imports(
    transform: &mut Transform,
    abi: &mut Abi,
    report: &mut Report,
    extras: &[Extra<'_>],
    admit_clocks: bool,
) -> Result<()> {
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
                // The Dart transform's clock handling: the monotonic
                // clock's `wait-for` is always registered (the async
                // event loop uses it), `now`/`get-resolution` only when
                // the corresponding dart:io API is used, and the system
                // clock / timezone only on `DateTime.now()` /
                // `timeZoneName`. Unused ones are stubbed so the component
                // keeps no host dependency it does not need.
                register_clock(abi, transform, report, index, import, &dart_used, admit_clocks)?;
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
        // The program's pointer memory (dart:ffi's `ffi.memory`, imported
        // by the dart:ffi intrinsics for pointer loads/stores — under
        // whatever module name the SDK's FFI support uses) is the shared
        // memory: the runtime helpers', the one every C module is
        // instantiated with. `check_link` validated the import against
        // it. The import keeps its name — the component model rejects two
        // imports of the same name, so it cannot be renamed to the
        // `libc.memory` the program already imports — and `assemble`
        // passes the runtime helpers' instance (merged with a module of
        // that name, if one is linked) under this name too.
        if matches!(import.kind, ImportKind::Memory(_)) {
            report.shared_memories.push(format!("{}.{}", import.module, import.name));
            continue;
        }
        // A C module: the program imports `fixture.fix_count` and the
        // linker instantiates the module named `fixture`, passing it to
        // the program. The import stays exactly as dart2wasm emitted it;
        // the symbol-to-module mapping is the module name, not glue. Its
        // export was checked against the module in `check_link`.
        if extras.iter().any(|extra| extra.name == import.module) {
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
                let resolution = match import.name.as_str() {
                    "canon.context.get_i32_0" => ImportResolution::ContextGet { slot: 0 },
                    "canon.context.set_i32_0" => ImportResolution::ContextSet { slot: 0 },
                    "canon.waitable-set.new" => ImportResolution::CanonPrimitive {
                        primitive: PrimitiveKind::WaitableSetNew,
                    },
                    "canon.waitable-set.drop" => ImportResolution::CanonPrimitive {
                        primitive: PrimitiveKind::WaitableSetDrop,
                    },
                    "canon.waitable.join" => ImportResolution::CanonPrimitive {
                        primitive: PrimitiveKind::WaitableJoin,
                    },
                    "canon.subtask.drop" => ImportResolution::CanonPrimitive {
                        primitive: PrimitiveKind::SubtaskDrop,
                    },
                    "canon.subtask.cancel" => ImportResolution::CanonPrimitive {
                        primitive: PrimitiveKind::SubtaskCancel,
                    },
                    "canon.future<void>.new"
                    | "canon.future<void>.read"
                    | "canon.future<void>.write"
                    | "canon.future<void>.drop-read"
                    | "canon.future<void>.drop-write" => {
                        let primitive = match import.name.as_str() {
                            "canon.future<void>.new" => PrimitiveKind::FutureNew,
                            "canon.future<void>.read" => PrimitiveKind::FutureRead,
                            "canon.future<void>.write" => PrimitiveKind::FutureWrite,
                            "canon.future<void>.drop-read" => PrimitiveKind::FutureDropReadable,
                            "canon.future<void>.drop-write" => PrimitiveKind::FutureDropWritable,
                            _ => unreachable!(),
                        };
                        ImportResolution::PrimitiveType {
                            primitive,
                            ty: abi.push_type(TypeKind::Future(None)),
                        }
                    }
                    other => {
                        return Err(format!(
                            "unsupported canon intrinsic component.{other}"
                        ))
                    }
                };
                abi.imports.push(ImportedFunction {
                    import_name: import.name.clone(),
                    lower_options: CanonicalOptions::default(),
                    resolution,
                    exists_in_program: true,
                });
                continue;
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

/// `_ClockImports`: the wasi:clocks imports the async runtime needs. The
/// monotonic clock's `wait-for` is always registered (the Dart event loop
/// uses it); `now`/`get-resolution` only when the corresponding dart:io
/// API is used, and the system clock / timezone only on `DateTime.now()`
/// / `timeZoneName`. Unused ones are stubbed so the component keeps no
/// host dependency it does not need.
fn register_clock(
    abi: &mut Abi,
    transform: &mut Transform,
    report: &mut Report,
    index: usize,
    import: &core::Import,
    dart_used: &dyn Fn(&str) -> bool,
    admit_clocks: bool,
) -> Result<()> {
    let used = match import.name.as_str() {
        "wasi_now" => dart_used("currentTime"),
        "wasi_iana_id" => dart_used("timeZoneNameForClampedSeconds"),
        "wasi_monotonic_now" => dart_used("monotonicClockTicks"),
        "wasi_monotonic_getResolution" => {
            dart_used("monotonicClockFrequency") || dart_used("monotonicClockTicks")
        }
        _ => true,
    };
    if used && !admit_clocks {
        return Err(format!(
            "the plugin uses dart:io clocks (dart.{}), which need the \
             wasi:clocks imports the host does not admit",
            import.name
        ));
    }
    let type_index = match &transform.module().imports()[index].kind {
        ImportKind::Func(type_index) => *type_index,
        _ => unreachable!("a dart.* import is a function"),
    };
    let stub = |transform: &mut Transform, report: &mut Report, body: Vec<u8>| -> Result<()> {
        let target = transform.append_function(type_index, body, "")?;
        transform.remove_function_import(index, target)?;
        report.stubbed.push(format!("dart.{}", import.name));
        Ok(())
    };
    match import.name.as_str() {
        "wasi_now" if dart_used("currentTime") => {
            register_system_clock(abi)?;
            rename_clock_import(
                abi,
                transform,
                report,
                index,
                import,
                "wasi:clocks/system-clock@0.3.0",
                "now",
                CanonicalOptions {
                    uses_memory: true,
                    ..CanonicalOptions::default()
                },
            )?;
        }
        "wasi_now" => stub(transform, report, bodies::empty())?,
        "wasi_iana_id" if dart_used("timeZoneNameForClampedSeconds") => {
            register_timezone(abi)?;
            rename_clock_import(
                abi,
                transform,
                report,
                index,
                import,
                "wasi:clocks/timezone@0.3.0",
                "iana-id",
                CanonicalOptions {
                    uses_memory: true,
                    uses_strings: true,
                    uses_realloc: true,
                    ..CanonicalOptions::default()
                },
            )?;
        }
        "wasi_iana_id" => stub(transform, report, bodies::empty())?,
        "wasi_monotonic_now" if dart_used("monotonicClockTicks") => {
            register_monotonic_clock(abi)?;
            rename_clock_import(
                abi,
                transform,
                report,
                index,
                import,
                "wasi:clocks/monotonic-clock@0.3.0",
                "now",
                CanonicalOptions::default(),
            )?;
        }
        "wasi_monotonic_now" => stub(transform, report, bodies::const_i64_zero())?,
        "wasi_monotonic_getResolution"
            if dart_used("monotonicClockFrequency") || dart_used("monotonicClockTicks") =>
        {
            register_monotonic_clock(abi)?;
            rename_clock_import(
                abi,
                transform,
                report,
                index,
                import,
                "wasi:clocks/monotonic-clock@0.3.0",
                "get-resolution",
                CanonicalOptions::default(),
            )?;
        }
        "wasi_monotonic_getResolution" => stub(transform, report, bodies::const_i64_zero())?,
        "wasi_monotonic_waitFor" => {
            register_monotonic_clock(abi)?;
            rename_clock_import(
                abi,
                transform,
                report,
                index,
                import,
                "wasi:clocks/monotonic-clock@0.3.0",
                "wait-for",
                CanonicalOptions {
                    is_async: true,
                    ..CanonicalOptions::default()
                },
            )?;
        }
        other => return Err(format!("unsupported dart clock import {other}")),
    }
    Ok(())
}

/// Renames one `dart.<clock>` import to `component.implicitImport_<clock>`
/// and registers its canon lowering in the ABI (the Dart transform's
/// `_ComponentImport` shape).
fn rename_clock_import(
    abi: &mut Abi,
    transform: &mut Transform,
    report: &mut Report,
    index: usize,
    import: &core::Import,
    interface: &str,
    function: &str,
    options: CanonicalOptions,
) -> Result<()> {
    let import_name = format!("implicitImport_{}", import.name);
    let renamed = transform.append_import_like(index, "component", &import_name)?;
    transform.remove_function_import(index, renamed)?;
    abi.imports.push(ImportedFunction {
        import_name: import_name.clone(),
        lower_options: options,
        resolution: ImportResolution::InstanceFunction {
            interface: interface.to_owned(),
            function: function.to_owned(),
        },
        exists_in_program: true,
    });
    report.renamed.push(format!("dart.{} -> component.{import_name}", import.name));
    Ok(())
}

/// `wasi:clocks/monotonic-clock@0.3.0`: `now`, `get-resolution`, and the
/// async `wait-for` the event loop's timers lower to.
fn register_monotonic_clock(abi: &mut Abi) -> Result<()> {
    const INTERFACE: &str = "wasi:clocks/monotonic-clock@0.3.0";
    abi.ensure_interface(INTERFACE);
    if abi
        .interfaces
        .get(INTERFACE)
        .is_some_and(|interface| !interface.exported_functions.is_empty())
    {
        return Ok(());
    }
    let u64 = abi.push_type(TypeKind::Primitive(Primitive::U64));
    abi.interfaces.insert(
        INTERFACE.to_owned(),
        AbiInterface {
            full_name: INTERFACE.to_owned(),
            exported_types: Vec::new(),
            exported_functions: vec![
                (
                    "now".into(),
                    AbiFunction {
                        is_async: false,
                        parameters: Vec::new(),
                        result: Some(u64),
                    },
                ),
                (
                    "get-resolution".into(),
                    AbiFunction {
                        is_async: false,
                        parameters: Vec::new(),
                        result: Some(u64),
                    },
                ),
                (
                    "wait-for".into(),
                    AbiFunction {
                        is_async: true,
                        parameters: vec![("how-long".into(), u64)],
                        result: None,
                    },
                ),
            ],
        },
    );
    Ok(())
}

/// `wasi:clocks/system-clock@0.3.0`: `now` returning an `instant` record
/// (`seconds: s64`, `nanoseconds: u32`).
fn register_system_clock(abi: &mut Abi) -> Result<()> {
    const INTERFACE: &str = "wasi:clocks/system-clock@0.3.0";
    let interface = abi.ensure_interface(INTERFACE);
    if abi
        .interfaces
        .get(INTERFACE)
        .is_some_and(|interface| !interface.exported_functions.is_empty())
    {
        return Ok(());
    }
    let s64 = abi.push_type(TypeKind::Primitive(Primitive::S64));
    let u32 = abi.push_type(TypeKind::Primitive(Primitive::U32));
    let instant = abi.push_owned_type(
        TypeKind::Record(vec![("seconds".into(), s64), ("nanoseconds".into(), u32)]),
        interface,
        "instant",
    );
    let definition = abi.interfaces.get_mut(INTERFACE).expect("just ensured");
    definition.exported_types = vec![("instant".into(), instant)];
    definition.exported_functions = vec![(
        "now".into(),
        AbiFunction {
            is_async: false,
            parameters: Vec::new(),
            result: Some(instant),
        },
    )];
    Ok(())
}

/// `wasi:clocks/timezone@0.3.0`: `iana-id` returning an optional string.
fn register_timezone(abi: &mut Abi) -> Result<()> {
    const INTERFACE: &str = "wasi:clocks/timezone@0.3.0";
    abi.ensure_interface(INTERFACE);
    if abi
        .interfaces
        .get(INTERFACE)
        .is_some_and(|interface| !interface.exported_functions.is_empty())
    {
        return Ok(());
    }
    let string = abi.push_type(TypeKind::Primitive(Primitive::String));
    let option = abi.push_type(TypeKind::Option(string));
    abi.interfaces.insert(
        INTERFACE.to_owned(),
        AbiInterface {
            full_name: INTERFACE.to_owned(),
            exported_types: Vec::new(),
            exported_functions: vec![(
                "iana-id".into(),
                AbiFunction {
                    is_async: false,
                    parameters: Vec::new(),
                    result: Some(option),
                },
            )],
        },
    );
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
fn assemble(
    abi: &Abi,
    runtime_helpers: &[u8],
    program: Vec<u8>,
    extras: &[Extra<'_>],
    memory_names: &[String],
    report: &mut Report,
) -> Result<Vec<u8>> {
    let mut linker = Linker::new(abi.clone());
    let (libc, program_module) = linker.stage_modules(runtime_helpers, program);

    // The extra core modules (the C fixture): instantiate in dependency
    // order, each against the instances it names and the runtime helpers.
    // A module that imports a not-yet-instantiated sibling is deferred one
    // round; no progress in a round is a cycle. Their imports were all
    // checked in `check_link`; this only resolves providers to instances.
    let mut instances: Vec<(String, u32)> = Vec::new();
    let mut pending: Vec<&Extra<'_>> = extras.iter().collect();
    while !pending.is_empty() {
        let mut progressed = false;
        let mut deferred = Vec::new();
        for extra in pending {
            match instantiation_args(&extra.core, extra.name, &instances, libc, extras)? {
                Some(args) => {
                    let module = linker.define_extra_module(extra.bytes.to_vec());
                    let instance = linker.instantiate_module(module, args);
                    instances.push((extra.name.to_owned(), instance));
                    report.extra_modules.push(extra.name.to_owned());
                    progressed = true;
                }
                None => deferred.push(extra),
            }
        }
        pending = deferred;
        if !progressed {
            return Err(format!(
                "extra modules have a dependency cycle: {}",
                pending.iter().map(|extra| extra.name).collect::<Vec<_>>().join(", ")
            ));
        }
    }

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
            ImportResolution::CanonPrimitive { primitive } => {
                linker.lower_canon_primitive(*primitive)?
            }
            ImportResolution::ContextGet { slot } => linker.lower_context_get(*slot)?,
            ImportResolution::ContextSet { slot } => linker.lower_context_set(*slot)?,
        };
        inline.push((import.import_name.clone(), core));
        report.wired.push(import.import_name);
    }
    let component_instance = linker.core_inline_exports(inline);
    // The program's instantiation arguments, ONE per module name it
    // imports through: `libc` (always passed, first), each extra module
    // under its name, and — for every other name the program imports a
    // MEMORY through (dart:ffi's `ffi` in 3.14) — the runtime memory
    // provider: the runtime helpers' instance, merged with the extra
    // module of that name when there is one (its functions; it cannot
    // define a memory, `check_address_space` saw to it). The component
    // model rejects two arguments with one name, so a name that is both
    // an extra module's and a memory provider gets the merged instance
    // only.
    let mut program_args: Vec<(String, u32)> = Vec::new();
    for (name, instance) in &instances {
        if memory_names.contains(name) {
            let extra = extras.iter().find(|extra| extra.name == *name).expect("instantiated extras are the parsed ones");
            program_args.push(linker.memory_argument(libc, name, Some((*instance, &extra.core)))?);
        } else {
            program_args.push((name.clone(), *instance));
        }
    }
    for name in memory_names {
        if instances.iter().any(|(existing, _)| existing == name) {
            continue;
        }
        program_args.push(linker.memory_argument(libc, name, None)?);
    }
    linker.instantiate_program(program_module, libc, component_instance, &program_args);

    let exports = linker.abi().exports.clone();
    for export in &exports {
        let instance = linker.instantiate_exported_interface(export)?;
        linker.export_instance(&export.interface, instance);
    }
    let component = linker.into_component();
    report.imports = list_imports(&component)?;
    Ok(component)
}

/// The core instantiation arguments for one extra module: its imports,
/// by module name, resolved against the extra instances already built
/// (`libc` and `env` both mean the runtime helpers). Every import was
/// already checked against its provider in `check_link`, so this only
/// deduplicates the arguments — one instance per provider name. `None`
/// means a sibling extra module is not instantiated yet and the caller
/// should defer this one.
fn instantiation_args(
    module: &CoreModule,
    name: &str,
    instances: &[(String, u32)],
    libc: u32,
    extras: &[Extra<'_>],
) -> Result<Option<Vec<(String, u32)>>> {
    let mut args: Vec<(String, u32)> = Vec::new();
    for import in module.imports() {
        // The deduplication is of the instantiation ARGUMENT, never of
        // the check: the first import from a provider adds it here, the
        // next ones were still validated in `check_link`.
        if args.iter().any(|(existing, _)| existing == &import.module) {
            continue;
        }
        if let Some((_, instance)) = instances
            .iter()
            .find(|(existing, _)| existing == &import.module)
        {
            args.push((import.module.clone(), *instance));
            continue;
        }
        if extras.iter().any(|extra| extra.name == import.module) {
            return Ok(None);
        }
        // The runtime helpers are the only other provider in this
        // component: `libc` by name, or `env`, the freestanding C
        // toolchain's conventional name for the module that owns memory
        // and the allocator.
        if import.module == "libc" || import.module == "env" {
            args.push((import.module.clone(), libc));
            continue;
        }
        return Err(no_provider(&format!("extra module {name}"), import));
    }
    Ok(Some(args))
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

