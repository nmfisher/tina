//! The component half of the componentizer: a port of wasm_tools'
//! `ComponentBuilder` (`components/component.dart` + `definition.dart`)
//! and `Linker` (`abi/linker.dart`) over the ABI model.
//!
//! The builder records definitions in creation order and groups
//! consecutive same-kind definitions into sections at serialization time,
//! assigning every index space (types, component functions, core
//! functions, instances, core instances, memories, modules) in creation
//! order — the discipline the Dart componentizer uses, and what keeps
//! alias targets valid: a definition only ever refers to indices created
//! before it.
//!
//! Types are defined in one of two places: the component's top level
//! (lift signatures, the exported instance's type exports, canon
//! primitives' payload types) or the private index space of an instance
//! type under construction (`Target::Instance`), where `use`d types
//! arrive as `alias outer` of the top-level alias. The link-time state
//! is a stack of instance types because building one may import another.

use std::collections::HashMap;

use super::abi::{Abi, AbiFunction, CanonicalOptions, Primitive, PrimitiveKind, TypeId, TypeKind};
use super::core::{CoreModule, ImportKind};

type Result<T> = std::result::Result<T, String>;

/// The index spaces a definition can extend.
#[derive(Default)]
struct Counters {
    core_function: u32,
    component_function: u32,
    ty: u32,
    instance: u32,
    core_instance: u32,
    memory: u32,
    module: u32,
}

/// A component or core sort, as the alias/export encodings spell it.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Sort {
    CoreFunction,
    CoreMemory,
    ComponentFunction,
    ComponentType,
    ComponentInstance,
}

impl Sort {
    fn serialize(self, out: &mut Vec<u8>) {
        match self {
            Sort::CoreFunction => out.extend_from_slice(&[0x00, 0x00]),
            Sort::CoreMemory => out.extend_from_slice(&[0x00, 0x02]),
            Sort::ComponentFunction => out.push(0x01),
            Sort::ComponentType => out.push(0x03),
            Sort::ComponentInstance => out.push(0x05),
        }
    }

    fn next(self, counters: &mut Counters) -> u32 {
        let slot = match self {
            Sort::CoreFunction => &mut counters.core_function,
            Sort::CoreMemory => &mut counters.memory,
            Sort::ComponentFunction => &mut counters.component_function,
            Sort::ComponentType => &mut counters.ty,
            Sort::ComponentInstance => &mut counters.instance,
        };
        let index = *slot;
        *slot += 1;
        index
    }
}

enum Definition {
    /// A top-level type entry: the deftype bytes, no tag.
    Type(Vec<u8>),
    Canon(Vec<u8>),
    Import { name: String, instance_type: u32 },
    Alias { sort: Sort, target: AliasTarget },
    CoreModule(Vec<u8>),
    CoreInstantiate { module: u32, args: Vec<(String, u32)> },
    CoreInlineExports(Vec<(String, u8, u32)>),
    InstanceInlineExports(Vec<(String, Sort, u32)>),
    Export { name: String, sort: Sort, index: u32 },
}

enum AliasTarget {
    /// `0x00 <instance> "<name>"`: an export of a component instance.
    InstanceExport { instance: u32, name: String },
    /// `0x01 <instance> "<name>"`: an export of a core instance.
    CoreInstanceExport { instance: u32, name: String },
}

/// The canonical options of one lift/lower, already resolved to indices.
#[derive(Default)]
struct Options {
    utf16: bool,
    memory: Option<u32>,
    realloc: Option<u32>,
    post_return: Option<u32>,
    async_: bool,
    callback: Option<u32>,
}

impl Options {
    fn serialize(&self, out: &mut Vec<u8>) {
        out.push(
            self.utf16 as u8
                + self.memory.is_some() as u8
                + self.realloc.is_some() as u8
                + self.post_return.is_some() as u8
                + self.async_ as u8
                + self.callback.is_some() as u8,
        );
        if self.utf16 {
            out.push(0x01);
        }
        if let Some(memory) = self.memory {
            out.push(0x03);
            write_uleb(out, memory);
        }
        if let Some(realloc) = self.realloc {
            out.push(0x04);
            write_uleb(out, realloc);
        }
        if let Some(post_return) = self.post_return {
            out.push(0x05);
            write_uleb(out, post_return);
        }
        if self.async_ {
            out.push(0x06);
        }
        if let Some(callback) = self.callback {
            out.push(0x07);
            write_uleb(out, callback);
        }
    }
}

#[derive(Default)]
pub struct ComponentBuilder {
    definitions: Vec<Definition>,
    counters: Counters,
}

impl ComponentBuilder {
    pub fn new() -> ComponentBuilder {
        ComponentBuilder::default()
    }

    fn alias(&mut self, sort: Sort, target: AliasTarget) -> u32 {
        let index = sort.next(&mut self.counters);
        self.definitions.push(Definition::Alias { sort, target });
        index
    }

    fn define_module(&mut self, wasm: Vec<u8>) -> u32 {
        let index = self.counters.module;
        self.counters.module += 1;
        self.definitions.push(Definition::CoreModule(wasm));
        index
    }

    fn core_instantiate(&mut self, module: u32, args: Vec<(String, u32)>) -> u32 {
        let index = self.counters.core_instance;
        self.counters.core_instance += 1;
        self.definitions.push(Definition::CoreInstantiate { module, args });
        index
    }

    fn core_inline_exports(&mut self, exports: Vec<(String, u8, u32)>) -> u32 {
        let index = self.counters.core_instance;
        self.counters.core_instance += 1;
        self.definitions.push(Definition::CoreInlineExports(exports));
        index
    }

    pub fn instance(&mut self, exports: Vec<(String, Sort, u32)>) -> u32 {
        let index = self.counters.instance;
        self.counters.instance += 1;
        self.definitions.push(Definition::InstanceInlineExports(exports));
        index
    }

    pub fn export(&mut self, name: &str, sort: Sort, index: u32) {
        // A component export introduces another index for the exported item.
        sort.next(&mut self.counters);
        self.definitions.push(Definition::Export {
            name: name.to_owned(),
            sort,
            index,
        });
    }

    fn import_instance(&mut self, name: &str, instance_type: u32) -> u32 {
        let index = self.counters.instance;
        self.counters.instance += 1;
        self.definitions.push(Definition::Import {
            name: name.to_owned(),
            instance_type,
        });
        index
    }

    fn add_type(&mut self, deftype: Vec<u8>) -> u32 {
        let index = self.counters.ty;
        self.counters.ty += 1;
        self.definitions.push(Definition::Type(deftype));
        index
    }

    fn canon(&mut self, bytes: Vec<u8>) {
        self.definitions.push(Definition::Canon(bytes));
    }

    /// `canon lower <component function> <options>`; returns the core
    /// function it creates.
    fn canon_lower(&mut self, function: u32, options: &Options) -> u32 {
        let created = self.counters.core_function;
        self.counters.core_function += 1;
        let mut bytes = vec![0x01, 0x00];
        write_uleb(&mut bytes, function);
        options.serialize(&mut bytes);
        self.canon(bytes);
        created
    }

    /// `canon lift <core function> <options> <type>`; returns the
    /// component function it creates.
    fn canon_lift(&mut self, core: u32, ty: u32, options: &Options) -> u32 {
        let created = self.counters.component_function;
        self.counters.component_function += 1;
        let mut bytes = vec![0x00, 0x00];
        write_uleb(&mut bytes, core);
        options.serialize(&mut bytes);
        write_uleb(&mut bytes, ty);
        self.canon(bytes);
        created
    }

    /// A canon primitive: the serialized opcode (operands resolved), and
    /// its options only for the primitives that take them (the stream/
    /// future reads and writes; resource.drop, stream.new, context.get
    /// and the drops carry none). Returns the core function it creates.
    fn canon_primitive(&mut self, opcode: Vec<u8>, options: Option<&Options>) -> u32 {
        let created = self.counters.core_function;
        self.counters.core_function += 1;
        let mut bytes = opcode;
        if let Some(options) = options {
            options.serialize(&mut bytes);
        }
        self.canon(bytes);
        created
    }

    pub fn finish(self) -> Vec<u8> {
        let mut out = vec![0x00, 0x61, 0x73, 0x6d, 0x0d, 0x00, 0x01, 0x00];
        let mut section: Option<(u8, u32, Vec<u8>)> = None;
        fn flush(section: &mut Option<(u8, u32, Vec<u8>)>, out: &mut Vec<u8>) {
            if let Some((id, count, body)) = section.take() {
                let mut payload = Vec::new();
                write_uleb(&mut payload, count);
                payload.extend_from_slice(&body);
                out.push(id);
                write_uleb(out, payload.len() as u32);
                out.extend_from_slice(&payload);
            }
        }
        for definition in self.definitions {
            // A core module section is the module's raw bytes under the
            // section size — no count, tag or length (the nested parser
            // reads the header where the payload starts).
            if let Definition::CoreModule(wasm) = &definition {
                flush(&mut section, &mut out);
                out.push(1);
                write_uleb(&mut out, wasm.len() as u32);
                out.extend_from_slice(wasm);
                continue;
            }
            let (id, bytes) = match &definition {
                Definition::CoreModule(_) => unreachable!(),
                Definition::Type(deftype) => (7, deftype.clone()),
                Definition::Canon(bytes) => (8, bytes.clone()),
                Definition::Import { name, instance_type } => {
                    let mut bytes = vec![0x00];
                    write_name(&mut bytes, name);
                    bytes.push(0x05);
                    write_uleb(&mut bytes, *instance_type);
                    (10, bytes)
                }
                Definition::Alias { sort, target } => {
                    let mut bytes = Vec::new();
                    sort.serialize(&mut bytes);
                    match target {
                        AliasTarget::InstanceExport { instance, name } => {
                            bytes.push(0x00);
                            write_uleb(&mut bytes, *instance);
                            write_name(&mut bytes, name);
                        }
                        AliasTarget::CoreInstanceExport { instance, name } => {
                            bytes.push(0x01);
                            write_uleb(&mut bytes, *instance);
                            write_name(&mut bytes, name);
                        }
                    }
                    (6, bytes)
                }
                Definition::CoreInstantiate { module, args } => {
                    let mut bytes = vec![0x00];
                    write_uleb(&mut bytes, *module);
                    write_uleb(&mut bytes, args.len() as u32);
                    for (name, instance) in args {
                        write_name(&mut bytes, name);
                        bytes.push(0x12);
                        write_uleb(&mut bytes, *instance);
                    }
                    (2, bytes)
                }
                Definition::CoreInlineExports(exports) => {
                    let mut bytes = vec![0x01];
                    write_uleb(&mut bytes, exports.len() as u32);
                    for (name, kind, index) in exports {
                        write_name(&mut bytes, name);
                        bytes.push(*kind);
                        write_uleb(&mut bytes, *index);
                    }
                    (2, bytes)
                }
                Definition::InstanceInlineExports(exports) => {
                    let mut bytes = vec![0x01];
                    write_uleb(&mut bytes, exports.len() as u32);
                    for (name, sort, index) in exports {
                        bytes.push(0x00);
                        write_name(&mut bytes, name);
                        sort.serialize(&mut bytes);
                        write_uleb(&mut bytes, *index);
                    }
                    (5, bytes)
                }
                Definition::Export { name, sort, index } => {
                    let mut bytes = vec![0x00];
                    write_name(&mut bytes, name);
                    sort.serialize(&mut bytes);
                    write_uleb(&mut bytes, *index);
                    bytes.push(0x00);
                    (11, bytes)
                }
            };
            match &mut section {
                Some((current, count, body)) if *current == id => {
                    *count += 1;
                    body.extend_from_slice(&bytes);
                }
                _ => {
                    flush(&mut section, &mut out);
                    section = Some((id, 1, bytes));
                }
            }
        }
        flush(&mut section, &mut out);
        out
    }
}

/// Where a type definition lands.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Target {
    /// The component's top-level type section.
    Top,
    /// The instance type under construction (the top of the stack).
    Instance,
}

/// An instance type under construction: its private index space.
struct InstanceTypeBuilder {
    interface: String,
    bytes: Vec<u8>,
    /// Every declaration: types, aliases, type exports, function exports.
    count: u32,
    /// The instance type's type index space: type entries, aliases and
    /// TYPE export declarations (a function export takes no index) — the
    /// same rule wasm-encoder's `InstanceType` counts by.
    type_count: u32,
    existing: HashMap<TypeKey, u32>,
}

/// Dedup key: world types by identity, primitives by kind (the Dart
/// reader shares its primitive objects, so they dedup too).
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
enum TypeKey {
    Type(TypeId),
    Primitive(Primitive),
}

/// The link-time state: the component under construction, the runtime
/// helpers instance (`libc`), the program instance, and the memoized
/// aliases, imports and types.
pub struct Linker {
    component: ComponentBuilder,
    abi: Abi,
    libc: Option<u32>,
    program: Option<u32>,
    /// Interfaces the component imports (instance indices).
    imported_instances: HashMap<String, u32>,
    /// Instance types built so far, by interface.
    interface_types: HashMap<String, u32>,
    top_level_types: HashMap<TypeKey, u32>,
    libc_memory: Option<u32>,
    libc_realloc: Option<u32>,
    program_exports: HashMap<String, u32>,
    instance_types: Vec<InstanceTypeBuilder>,
}

impl Linker {
    pub fn new(abi: Abi) -> Linker {
        Linker {
            component: ComponentBuilder::new(),
            abi,
            libc: None,
            program: None,
            imported_instances: HashMap::new(),
            interface_types: HashMap::new(),
            top_level_types: HashMap::new(),
            libc_memory: None,
            libc_realloc: None,
            program_exports: HashMap::new(),
            instance_types: Vec::new(),
        }
    }

    pub fn builder(&mut self) -> &mut ComponentBuilder {
        &mut self.component
    }

    pub fn abi(&self) -> &Abi {
        &self.abi
    }

    pub fn into_component(self) -> Vec<u8> {
        self.component.finish()
    }

    /// Defines the runtime helpers module, instantiates it as `libc`, and
    /// defines the program module. Returns (libc instance, program module).
    pub fn stage_modules(&mut self, runtime_helpers: &[u8], program: Vec<u8>) -> (u32, u32) {
        let libc_module = self.component.define_module(runtime_helpers.to_vec());
        let libc = self.component.core_instantiate(libc_module, Vec::new());
        self.libc = Some(libc);
        let program_module = self.component.define_module(program);
        (libc, program_module)
    }

    /// Instantiates the program module against `libc` and the component
    /// instance [component_instance] (the inline exports of its
    /// `component.*` imports), plus the extra core instances the program
    /// imports by name (`fixture` for the C module).
    pub fn instantiate_program(
        &mut self,
        program_module: u32,
        libc: u32,
        component_instance: u32,
        extra_args: &[(String, u32)],
    ) -> u32 {
        let mut args = vec![
            ("libc".to_owned(), libc),
            ("component".to_owned(), component_instance),
        ];
        args.extend(extra_args.iter().cloned());
        let program = self.component.core_instantiate(program_module, args);
        self.program = Some(program);
        program
    }

    /// Defines an extra core module (the C fixture) without instantiating
    /// it; [Self::instantiate_module] turns it into an instance.
    pub fn define_extra_module(&mut self, wasm: Vec<u8>) -> u32 {
        self.component.define_module(wasm)
    }

    /// Instantiates a core module with `(import module name, instance)`
    /// arguments. Used for the extra modules: the program then imports
    /// their exports by module name.
    pub fn instantiate_module(&mut self, module: u32, args: Vec<(String, u32)>) -> u32 {
        self.component.core_instantiate(module, args)
    }

    /// A core instance with the given inline exports.
    /// A core instance with the given inline exports, all functions.
    pub fn core_inline_exports(&mut self, exports: Vec<(String, u32)>) -> u32 {
        self.component
            .core_inline_exports(exports.into_iter().map(|(name, index)| (name, 0x00, index)).collect())
    }

    /// A core instance with inline exports of mixed kinds: `(name, kind,
    /// index)` with the core export kind byte (0 = function, 2 = memory).
    pub fn core_inline_exports_kinds(&mut self, exports: Vec<(String, u8, u32)>) -> u32 {
        self.component.core_inline_exports(exports)
    }

    fn libc(&self) -> Result<u32> {
        self.libc
            .ok_or_else(|| "canonical options need the runtime helpers (libc) instance".to_owned())
    }

    /// The program module's libc-imported memory, aliased.
    pub fn libc_memory(&mut self) -> Result<u32> {
        if let Some(memory) = self.libc_memory {
            return Ok(memory);
        }
        let libc = self.libc()?;
        let memory = self.component.alias(
            Sort::CoreMemory,
            AliasTarget::CoreInstanceExport {
                instance: libc,
                name: "memory".into(),
            },
        );
        self.libc_memory = Some(memory);
        Ok(memory)
    }

    /// A function exported by an extra module's instance, aliased.
    pub fn extra_export(&mut self, instance: u32, name: &str) -> Result<u32> {
        Ok(self.component.alias(
            Sort::CoreFunction,
            AliasTarget::CoreInstanceExport {
                instance,
                name: name.to_owned(),
            },
        ))
    }

    /// The program instantiation's `ffi` argument — ONE per namespace,
    /// because the component model rejects two instantiation arguments
    /// with the same name.
    ///
    /// The namespace serves two masters: dart:ffi's `ffi.memory` (the
    /// linear memory its pointer loads and stores go through — in this
    /// component the runtime helpers', the one memory every C module is
    /// instantiated against) and, when a module is actually NAMED `ffi`,
    /// that module's function exports (the SDK's own `@Native` style,
    /// where the C module provides the memory and the symbols). They
    /// merge like this:
    ///
    /// * no `ffi` imports: no argument;
    /// * `ffi.memory` only: the runtime helpers' instance;
    /// * `ffi` functions only: the module named `ffi`'s instance;
    /// * a module named `ffi` that exports no memory, plus a `ffi.memory`
    ///   import: a synthetic instance — the runtime helpers' memory plus
    ///   the module's function exports;
    /// * a module named `ffi` that exports its OWN memory, plus a
    ///   `ffi.memory` import: rejected. The namespace's `memory` would
    ///   have to be both the runtime helpers' (where this component's C
    ///   modules allocate) and the module's own; one instance cannot
    ///   export two memories, and picking either silently would split the
    ///   address space.
    pub fn ffi_argument(
        &mut self,
        libc: u32,
        program: &CoreModule,
        ffi_extra: Option<(u32, &CoreModule)>,
    ) -> Result<Option<(String, u32)>> {
        let memory_import = program.imports().iter().find(|import| {
            import.module == "ffi" && matches!(import.kind, ImportKind::Memory(_))
        });
        let function_import = program.imports().iter().find(|import| {
            import.module == "ffi" && matches!(import.kind, ImportKind::Func(_))
        });
        let Some((instance, module)) = ffi_extra else {
            if let Some(import) = function_import {
                return Err(format!(
                    "the program imports ffi.{}, but no module named ffi provides it: \
                     pass it with --module ffi=<file> (the runtime helpers provide \
                     only ffi.memory)",
                    import.name
                ));
            }
            if memory_import.is_some() {
                return Ok(Some(("ffi".to_owned(), libc)));
            }
            return Ok(None);
        };
        match memory_import {
            None => Ok(Some(("ffi".to_owned(), instance))),
            Some(_) if module.exports().iter().any(|(name, kind, _)| name == "memory" && *kind == 2) => {
                Err(
                    "the program imports ffi.memory, but the module named ffi exports its \
                     own memory: the namespace cannot merge — its `memory` would have to be \
                     both the runtime helpers' (where this component's C modules allocate) \
                     and the module's own. Build the module against the shared memory \
                     (import it, do not export it) and the runtime provides ffi.memory"
                        .into(),
                )
            }
            Some(_) => {
                // The merge: the runtime helpers' memory plus the module's
                // function exports, one instance for the whole namespace.
                let memory = self.libc_memory()?;
                let mut exports: Vec<(String, u8, u32)> =
                    vec![("memory".to_owned(), 0x02, memory)];
                for (name, kind, _) in module.exports() {
                    if *kind == 0 {
                        let function = self.extra_export(instance, name)?;
                        exports.push((name.clone(), 0x00, function));
                    }
                }
                let merged = self.core_inline_exports_kinds(exports);
                Ok(Some(("ffi".to_owned(), merged)))
            }
        }
    }

    /// The runtime helpers' `dart_realloc`, aliased.
    pub fn libc_realloc(&mut self) -> Result<u32> {
        if let Some(realloc) = self.libc_realloc {
            return Ok(realloc);
        }
        let libc = self.libc()?;
        let realloc = self.component.alias(
            Sort::CoreFunction,
            AliasTarget::CoreInstanceExport {
                instance: libc,
                name: "dart_realloc".into(),
            },
        );
        self.libc_realloc = Some(realloc);
        Ok(realloc)
    }

    /// A core function exported by the program instance, aliased.
    pub fn program_export(&mut self, name: &str) -> Result<u32> {
        if let Some(index) = self.program_exports.get(name) {
            return Ok(*index);
        }
        let program = self
            .program
            .ok_or_else(|| "the program instance is not instantiated yet".to_owned())?;
        let index = self.component.alias(
            Sort::CoreFunction,
            AliasTarget::CoreInstanceExport {
                instance: program,
                name: name.to_owned(),
            },
        );
        self.program_exports.insert(name.to_owned(), index);
        Ok(index)
    }

    fn interface(&self, name: &str) -> Result<&super::abi::AbiInterface> {
        self.abi.interfaces.get(name).ok_or_else(|| {
            format!(
                "interface {name:?} is not in the ABI (has: {})",
                self.abi.interfaces.keys().cloned().collect::<Vec<_>>().join(", ")
            )
        })
    }

    /// The full name of interface [index] in the ABI's world.
    fn interface_name(&self, index: usize) -> Result<String> {
        self.abi
            .interface_names
            .get(index)
            .cloned()
            .ok_or_else(|| format!("interface {index} is not in the ABI"))
    }

    /// The component instance imported for [interface] (its instance type
    /// is built on first use).
    fn import_instance(&mut self, interface: &str) -> Result<u32> {
        if let Some(index) = self.imported_instances.get(interface) {
            return Ok(*index);
        }
        let ty = self.interface_type(interface)?;
        let index = self.component.import_instance(interface, ty);
        self.imported_instances.insert(interface.to_owned(), index);
        Ok(index)
    }

    /// A type exported by an imported interface, aliased to the top level.
    fn import_type(&mut self, interface: &str, name: &str) -> Result<u32> {
        let instance = self.import_instance(interface)?;
        Ok(self.component.alias(
            Sort::ComponentType,
            AliasTarget::InstanceExport {
                instance,
                name: name.to_owned(),
            },
        ))
    }

    /// The (interface, export name) a `use`d type is imported from.
    fn imported_type(&self, ty: TypeId) -> Result<(String, String)> {
        let TypeKind::Imported { interface, .. } = &self.abi.types[ty].kind else {
            return Err(format!("type {ty} is not an imported type"));
        };
        let name = self.abi.types[ty]
            .name
            .clone()
            .ok_or_else(|| format!("imported type {ty} has no name"))?;
        Ok((self.interface_name(*interface)?, name))
    }

    /// A resource type: aliased from its owning interface's instance.
    /// (Resources the component itself defines need the resource-wrapper
    /// machinery the Dart linker has and this port deliberately does not:
    /// the standard plugin world defines none.)
    fn resolve_resource(&mut self, resource: TypeId) -> Result<u32> {
        if let Some(index) = self.top_level_types.get(&TypeKey::Type(resource)) {
            return Ok(*index);
        }
        let index = self.resolve_resource_uncached(resource)?;
        self.top_level_types
            .insert(TypeKey::Type(resource), index);
        Ok(index)
    }

    fn resolve_resource_uncached(&mut self, resource: TypeId) -> Result<u32> {
        let (interface, name) = match &self.abi.types[resource].kind {
            TypeKind::Imported { .. } => self.imported_type(resource)?,
            TypeKind::Resource => {
                // A resource named directly: its owner interface exports it.
                let owner = self.abi.types[resource]
                    .owner
                    .ok_or_else(|| format!("resource type {resource} has no owner"))?;
                let name = self.abi.types[resource]
                    .name
                    .clone()
                    .ok_or_else(|| format!("resource type {resource} has no name"))?;
                (self.interface_name(owner)?, name)
            }
            _ => return Err(format!("type {resource} is not a resource")),
        };
        self.import_type(&interface, &name)
    }

    /// `_addType` for the top level: the lift signatures and the exported
    /// interface's type declarations.
    pub fn map_type(&mut self, ty: TypeId) -> Result<u32> {
        self.add_type(Target::Top, ty)
    }

    fn add_type(&mut self, destination: Target, ty: TypeId) -> Result<u32> {
        let type_def = self.abi.types[ty].clone();
        let key = match &type_def.kind {
            TypeKind::Primitive(primitive) => TypeKey::Primitive(*primitive),
            _ => TypeKey::Type(ty),
        };
        let existing = match destination {
            Target::Top => self.top_level_types.get(&key).copied(),
            Target::Instance => self
                .instance_types
                .last()
                .and_then(|builder| builder.existing.get(&key).copied()),
        };
        if let Some(index) = existing {
            return Ok(index);
        }
        // Imported types and resources resolve through the top level.
        let outer = match &type_def.kind {
            TypeKind::Imported { interface, target } => {
                let same_interface = match destination {
                    Target::Top => false,
                    Target::Instance => self
                        .instance_types
                        .last()
                        .is_some_and(|builder| builder.interface == self.interface_name(*interface).unwrap_or_default()),
                };
                if same_interface {
                    // A `use` of the interface's own type: the local entry.
                    let local = self
                        .instance_types
                        .last()
                        .and_then(|builder| builder.existing.get(&TypeKey::Type(*target)).copied());
                    return local.ok_or_else(|| {
                        format!(
                            "interface {interface}: {:?} aliases a type declared later in the same interface",
                            type_def.name
                        )
                    });
                }
                if matches!(self.abi.types[*target].kind, TypeKind::Resource) {
                    Some(self.resolve_resource(*target)?)
                } else {
                    let (owner, name) = self.imported_type(ty)?;
                    Some(self.import_type(&owner, &name)?)
                }
            }
            TypeKind::Resource => Some(self.resolve_resource(ty)?),
            _ => None,
        };
        if let Some(outer) = outer {
            return match destination {
                Target::Top => {
                    self.top_level_types.insert(key, outer);
                    Ok(outer)
                }
                Target::Instance => {
                    // `alias outer 1 <outer>` into the instance type: the
                    // alias declaration tag, the type sort, the outer
                    // target, the depth, the index.
                    let builder = self
                        .instance_types
                        .last_mut()
                        .ok_or("no instance type under construction")?;
                    let mut entry = vec![0x02, 0x03, 0x02, 0x01];
                    write_uleb(&mut entry, outer);
                    let index = builder.type_count;
                    builder.type_count += 1;
                    builder.count += 1;
                    builder.bytes.extend_from_slice(&entry);
                    builder.existing.insert(key, index);
                    Ok(index)
                }
            };
        }
        let deftype = self.encode_deftype(destination, &type_def.kind)?;
        let index = match destination {
            Target::Top => self.component.add_type(deftype),
            Target::Instance => {
                let builder = self
                    .instance_types
                    .last_mut()
                    .ok_or("no instance type under construction")?;
                let mut entry = vec![0x01];
                entry.extend_from_slice(&deftype);
                let index = builder.type_count;
                builder.type_count += 1;
                builder.count += 1;
                builder.bytes.extend_from_slice(&entry);
                index
            }
        };
        match destination {
            Target::Top => {
                self.top_level_types.insert(key, index);
            }
            Target::Instance => {
                self.instance_types
                    .last_mut()
                    .expect("checked above")
                    .existing
                    .insert(key, index);
            }
        }
        Ok(index)
    }

    fn encode_deftype(&mut self, target: Target, kind: &TypeKind) -> Result<Vec<u8>> {
        let inner = |linker: &mut Self, ty: TypeId| linker.add_type(target, ty);
        let mut out = Vec::new();
        match kind {
            TypeKind::Primitive(primitive) => out.push(primitive.code()),
            TypeKind::Enum(cases) => {
                out.push(0x6d);
                write_uleb(&mut out, cases.len() as u32);
                for case in cases {
                    write_name(&mut out, case);
                }
            }
            TypeKind::Flags(flags) => {
                out.push(0x6e);
                write_uleb(&mut out, flags.len() as u32);
                for flag in flags {
                    write_name(&mut out, flag);
                }
            }
            TypeKind::Tuple(elements) => {
                out.push(0x6f);
                write_uleb(&mut out, elements.len() as u32);
                for element in elements {
                    write_uleb(&mut out, inner(self, *element)?);
                }
            }
            TypeKind::Record(fields) => {
                out.push(0x72);
                write_uleb(&mut out, fields.len() as u32);
                for (name, field) in fields {
                    write_name(&mut out, name);
                    write_uleb(&mut out, inner(self, *field)?);
                }
            }
            TypeKind::Variant(cases) => {
                out.push(0x71);
                write_uleb(&mut out, cases.len() as u32);
                for (name, case) in cases {
                    write_name(&mut out, name);
                    write_optional(&mut out, case.map(|case| inner(self, case)).transpose()?);
                    out.push(0x00); // no refines
                }
            }
            TypeKind::List(element) => {
                out.push(0x70);
                write_uleb(&mut out, inner(self, *element)?);
            }
            TypeKind::Option(element) => {
                out.push(0x6b);
                write_uleb(&mut out, inner(self, *element)?);
            }
            TypeKind::Result { ok, err } => {
                out.push(0x6a);
                write_optional(&mut out, ok.map(|part| inner(self, part)).transpose()?);
                write_optional(&mut out, err.map(|part| inner(self, part)).transpose()?);
            }
            TypeKind::Stream(element) => {
                out.push(0x66);
                write_optional(&mut out, element.map(|element| inner(self, element)).transpose()?);
            }
            TypeKind::Future(element) => {
                out.push(0x65);
                write_optional(&mut out, element.map(|element| inner(self, element)).transpose()?);
            }
            TypeKind::Handle { owned, resource } => {
                let resource = inner(self, *resource)?;
                out.push(if *owned { 0x69 } else { 0x68 });
                write_uleb(&mut out, resource);
            }
            TypeKind::Resource | TypeKind::Imported { .. } => {
                return Err("resources and imported types resolve through aliases".into())
            }
        }
        Ok(out)
    }

    /// The instance type of [interface]: its declared types (resources as
    /// `(type (sub resource))`, `use`d types as aliases) and functions.
    pub fn interface_type(&mut self, interface: &str) -> Result<u32> {
        if let Some(index) = self.interface_types.get(interface) {
            return Ok(*index);
        }
        let definition = self.interface(interface)?.clone();
        self.instance_types.push(InstanceTypeBuilder {
            interface: interface.to_owned(),
            bytes: Vec::new(),
            count: 0,
            type_count: 0,
            existing: HashMap::new(),
        });
        let built = (|| -> Result<Vec<u8>> {
            for (name, ty) in &definition.exported_types {
                let key = match &self.abi.types[*ty].kind {
                    TypeKind::Primitive(primitive) => TypeKey::Primitive(*primitive),
                    _ => TypeKey::Type(*ty),
                };
                let decl: Vec<u8> = if matches!(self.abi.types[*ty].kind, TypeKind::Resource) {
                    vec![0x03, 0x01]
                } else {
                    let index = self.add_type(Target::Instance, *ty)?;
                    let mut decl = vec![0x03, 0x00];
                    write_uleb(&mut decl, index);
                    decl
                };
                // The export declaration itself takes an index, and that
                // is the index later references use (the Dart's
                // `exportTypeEq` returns it).
                let mut entry = vec![0x04, 0x00];
                write_name(&mut entry, name);
                entry.extend_from_slice(&decl);
                let builder = self.instance_types.last_mut().expect("pushed above");
                builder.bytes.extend_from_slice(&entry);
                builder.existing.insert(key, builder.type_count);
                builder.type_count += 1;
                builder.count += 1;
            }
            for (name, function) in &definition.exported_functions {
                let ty = self.function_type(Target::Instance, function)?;
                let mut entry = vec![0x04, 0x00];
                write_name(&mut entry, name);
                entry.push(0x01);
                write_uleb(&mut entry, ty);
                let builder = self.instance_types.last_mut().expect("pushed above");
                builder.bytes.extend_from_slice(&entry);
                // A function export is a declaration but not a type index.
                builder.count += 1;
            }
            let builder = self.instance_types.last().expect("pushed above");
            Ok(builder.bytes.clone())
        })();
        let builder = self.instance_types.pop().expect("pushed above");
        let bytes = built?;
        let mut deftype = vec![0x42];
        write_uleb(&mut deftype, builder.count);
        deftype.extend_from_slice(&bytes);
        let index = self.component.add_type(deftype);
        self.interface_types.insert(interface.to_owned(), index);
        Ok(index)
    }

    /// A function type entry: `0x40|0x43 params results`.
    fn function_type(&mut self, target: Target, function: &AbiFunction) -> Result<u32> {
        let mut deftype = vec![if function.is_async { 0x43 } else { 0x40 }];
        write_uleb(&mut deftype, function.parameters.len() as u32);
        for (name, ty) in &function.parameters {
            write_name(&mut deftype, name);
            write_uleb(&mut deftype, self.add_type(target, *ty)?);
        }
        match &function.result {
            Some(ty) => {
                deftype.push(0x00);
                write_uleb(&mut deftype, self.add_type(target, *ty)?);
            }
            None => deftype.extend_from_slice(&[0x01, 0x00]),
        }
        match target {
            Target::Top => Ok(self.component.add_type(deftype)),
            Target::Instance => {
                let builder = self
                    .instance_types
                    .last_mut()
                    .ok_or("no instance type under construction")?;
                let mut entry = vec![0x01];
                entry.extend_from_slice(&deftype);
                let index = builder.type_count;
                builder.type_count += 1;
                builder.count += 1;
                builder.bytes.extend_from_slice(&entry);
                Ok(index)
            }
        }
    }

    fn resolve_options(&mut self, options: &CanonicalOptions) -> Result<Options> {
        let mut resolved = Options::default();
        if options.uses_memory {
            resolved.memory = Some(self.libc_memory()?);
        }
        if options.uses_realloc {
            resolved.realloc = Some(self.libc_realloc()?);
        }
        if options.uses_strings {
            resolved.utf16 = true;
        }
        if options.is_async {
            resolved.async_ = true;
        }
        if options.uses_callback {
            resolved.callback = Some(self.program_export("callback")?);
        }
        if let Some(post_return) = &options.post_return {
            resolved.post_return = Some(self.program_export(post_return)?);
        }
        Ok(resolved)
    }

    /// `canon lower` of a function imported from [interface].
    pub fn lower_imported_function(
        &mut self,
        interface: &str,
        function: &str,
        options: &CanonicalOptions,
    ) -> Result<u32> {
        let instance = self.import_instance(interface)?;
        let component_function = self.component.alias(
            Sort::ComponentFunction,
            AliasTarget::InstanceExport {
                instance,
                name: function.to_owned(),
            },
        );
        let resolved = self.resolve_options(options)?;
        Ok(self.component.canon_lower(component_function, &resolved))
    }

    /// `canon resource.drop <resource>`.
    pub fn lower_resource_drop(&mut self, resource: TypeId) -> Result<u32> {
        let ty = self.resolve_resource(resource)?;
        let mut opcode = vec![0x03];
        write_uleb(&mut opcode, ty);
        Ok(self.component.canon_primitive(opcode, None))
    }

    /// `canon context.get i32 <slot>`.
    pub fn lower_context_get(&mut self, slot: u32) -> Result<u32> {
        let mut opcode = vec![0x0a, 0x7f];
        write_uleb(&mut opcode, slot);
        Ok(self.component.canon_primitive(opcode, None))
    }

    /// `canon context.set i32 <slot>`.
    pub fn lower_context_set(&mut self, slot: u32) -> Result<u32> {
        let mut opcode = vec![0x0b, 0x7f];
        write_uleb(&mut opcode, slot);
        Ok(self.component.canon_primitive(opcode, None))
    }

    /// A canon primitive with no payload type: `canon subtask.drop`,
    /// `canon waitable-set.new/drop`, `canon waitable.join`, and the sync
    /// `canon subtask.cancel`.
    pub fn lower_canon_primitive(&mut self, kind: PrimitiveKind) -> Result<u32> {
        let opcode = match kind {
            PrimitiveKind::SubtaskCancel => vec![0x06, 0x00],
            PrimitiveKind::SubtaskDrop => vec![0x0d],
            PrimitiveKind::WaitableSetNew => vec![0x1f],
            PrimitiveKind::WaitableSetDrop => vec![0x22],
            PrimitiveKind::WaitableJoin => vec![0x23],
            other => return Err(format!("{other:?} is not a payload-free canon primitive")),
        };
        Ok(self.component.canon_primitive(opcode, None))
    }

    /// A canon primitive over a type.
    pub fn lower_primitive(
        &mut self,
        kind: PrimitiveKind,
        payload: Option<TypeId>,
        options: &CanonicalOptions,
    ) -> Result<u32> {
        let (opcode, has_options) = match kind {
            PrimitiveKind::ResourceNew => (0x02, false),
            PrimitiveKind::StreamNew => (0x0e, false),
            PrimitiveKind::StreamRead => (0x0f, true),
            PrimitiveKind::StreamWrite => (0x10, true),
            PrimitiveKind::StreamDropReadable => (0x13, false),
            PrimitiveKind::StreamDropWritable => (0x14, false),
            PrimitiveKind::FutureNew => (0x15, false),
            PrimitiveKind::FutureRead => (0x16, true),
            PrimitiveKind::FutureWrite => (0x17, true),
            PrimitiveKind::FutureDropReadable => (0x1a, false),
            PrimitiveKind::FutureDropWritable => (0x1b, false),
            PrimitiveKind::TaskReturn => (0x09, true),
            PrimitiveKind::SubtaskCancel
            | PrimitiveKind::SubtaskDrop
            | PrimitiveKind::WaitableSetNew
            | PrimitiveKind::WaitableSetDrop
            | PrimitiveKind::WaitableJoin => (0x00, false),
        };
        if matches!(
            kind,
            PrimitiveKind::SubtaskCancel
                | PrimitiveKind::SubtaskDrop
                | PrimitiveKind::WaitableSetNew
                | PrimitiveKind::WaitableSetDrop
                | PrimitiveKind::WaitableJoin
        ) {
            return Err(format!("{kind:?} is payload-free; use lower_canon_primitive"));
        }
        let mut opcode = vec![opcode];
        if kind == PrimitiveKind::TaskReturn {
            // `task.return` takes an optional result: `0x00 <type>` for
            // one, `0x01 0x00` for none (the Dart componentizer's
            // `TaskReturn.serialize`).
            match payload {
                Some(payload) => {
                    let ty = self.map_type(payload)?;
                    opcode.push(0x00);
                    write_uleb(&mut opcode, ty);
                }
                None => opcode.extend_from_slice(&[0x01, 0x00]),
            }
        } else {
            let payload = payload.ok_or_else(|| format!("{kind:?} needs a type"))?;
            let ty = self.map_type(payload)?;
            write_uleb(&mut opcode, ty);
        }
        let resolved = if has_options {
            Some(self.resolve_options(options)?)
        } else {
            None
        };
        Ok(self.component.canon_primitive(opcode, resolved.as_ref()))
    }

    /// `canon lift` of a program export as the component function
    /// [function], with its type declared at the top level.
    pub fn lift(&mut self, core: u32, function: &AbiFunction, options: &CanonicalOptions) -> Result<u32> {
        let ty = self.function_type(Target::Top, function)?;
        let resolved = self.resolve_options(options)?;
        Ok(self.component.canon_lift(core, ty, &resolved))
    }

    /// The exported interface's instance: its declared types (except
    /// `use`d ones) and its lifted functions.
    pub fn instantiate_exported_interface(
        &mut self,
        export: &super::abi::ExportedInterface,
    ) -> Result<u32> {
        let definition = self.interface(&export.interface)?.clone();
        let mut exports: Vec<(String, Sort, u32)> = Vec::new();
        for (name, ty) in &definition.exported_types {
            match &self.abi.types[*ty].kind {
                TypeKind::Imported { .. } => continue,
                TypeKind::Resource => {
                    return Err(
                        "the plugin interface defines a resource; the in-process componentizer \
                         supports imported resources only"
                            .into(),
                    )
                }
                _ => {}
            }
            let index = self.map_type(*ty)?;
            exports.push((name.clone(), Sort::ComponentType, index));
        }
        for function in &export.functions {
            let core = self.program_export(&function.exported_name)?;
            let lifted = self.lift(core, &function.function, &function.options)?;
            exports.push((function.name.clone(), Sort::ComponentFunction, lifted));
        }
        Ok(self.component.instance(exports))
    }

    pub fn export_instance(&mut self, name: &str, instance: u32) {
        self.component.export(name, Sort::ComponentInstance, instance);
    }
}

/// The binary's optional type: `0x00` for none, `0x01 <type>` for some.
fn write_optional(out: &mut Vec<u8>, ty: Option<u32>) {
    match ty {
        Some(ty) => {
            out.push(0x01);
            write_uleb(out, ty);
        }
        None => out.push(0x00),
    }
}

fn write_uleb(out: &mut Vec<u8>, value: u32) {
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

fn write_name(out: &mut Vec<u8>, name: &str) {
    write_uleb(out, name.len() as u32);
    out.extend_from_slice(name.as_bytes());
}

