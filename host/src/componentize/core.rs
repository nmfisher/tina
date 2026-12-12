//! The core-module half of the componentizer: a port of wasm_tools'
//! `ModuleTransformer` (`compiler/transform.dart`) — the rewrite a
//! dart2wasm module needs before it can sit inside a component.
//!
//! What the transform does, and what this module therefore does:
//!
//! * `dart.*` imports the SDK declares but the embedder (pkg:wasm_components)
//!   implements in Dart are rewired: the import disappears and every
//!   `call`/`ref.func` referencing it is redirected to the embedder's
//!   same-named export (or to a stub the transform appends).
//! * imports that stay (`libc.*` from the runtime helpers, `component.*`
//!   from the component's own instance) are kept, some renamed.
//! * every export that is not a component export (`component_N`,
//!   `component_N_postreturn`) is dropped.
//! * a `_componentStart` function is appended and made the module's start:
//!   it runs the original start and then `$invokeMain` with an empty argv.
//!
//! Function indices shift when imports are removed, so every index-bearing
//! position is rewritten: code bodies, element segments, global
//! initializers and the `name` custom section. Bodies are re-encoded by
//! splicing — every instruction's bytes are copied verbatim except
//! `call`/`ref.func` operands, which are re-emitted from the remap — which
//! needs the instruction stream's shape (the length table below) but no
//! understanding of what the instructions do.

/// A parsed core module: the original bytes plus the section table and the
/// facts the transform needs from the type/import/export/function/start/
/// code sections.
pub struct CoreModule {
    bytes: Vec<u8>,
    sections: Vec<Section>,
    types: Vec<TypeEntry>,
    imports: Vec<Import>,
    /// Every memory in the module's memory index space: the imported ones
    /// (in import order) first, then the defined ones.
    memories: Vec<MemoryType>,
    /// Type index per defined function, in order.
    functions: Vec<u32>,
    exports: Vec<(String, u8, u32)>,
    start: Option<u32>,
    code: Vec<std::ops::Range<usize>>,
    /// (section payload range) for the sections rewritten in place.
    globals: Option<Section>,
    elems: Option<Section>,
    name_section: Option<usize>,
    /// Function names from the `name` custom section (subsection 1).
    function_names: Vec<(u32, String)>,
}

#[derive(Debug, Clone)]
struct Section {
    id: u8,
    /// Range of the payload (after the id and the size) in `bytes`.
    payload: std::ops::Range<usize>,
}

#[derive(Debug, Clone)]
pub struct Import {
    pub module: String,
    pub name: String,
    pub kind: ImportKind,
}

#[derive(Debug, Clone)]
pub enum ImportKind {
    Func(u32),
    Table,
    Memory(MemoryType),
    Global,
    Tag,
}

/// A core memory's type: its limits, index type and sharedness.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MemoryType {
    pub minimum: u64,
    pub maximum: Option<u64>,
    /// A 64-bit index type (`memory64`); wasm32's is 32-bit.
    pub memory64: bool,
    pub shared: bool,
}

impl MemoryType {
    /// Whether a memory of this type satisfies an import of `wanted`:
    /// the provider must supply at least the imported minimum, and when
    /// the import names a maximum the provider must not exceed it. The
    /// index type and sharedness are part of the type and must match.
    pub fn satisfies(&self, wanted: &MemoryType) -> bool {
        self.memory64 == wanted.memory64
            && self.shared == wanted.shared
            && self.minimum >= wanted.minimum
            && wanted.maximum.is_none_or(|maximum| {
                self.maximum.is_some_and(|own| own <= maximum)
            })
    }

    pub fn describe(&self) -> String {
        let mut text = format!("memory {}{}", self.minimum, if self.memory64 { " (64-bit)" } else { "" });
        if let Some(maximum) = self.maximum {
            text.push_str(&format!(" max {maximum}"));
        }
        if self.shared {
            text.push_str(" shared");
        }
        text
    }
}

#[derive(Debug, Clone)]
pub enum TypeEntry {
    Func {
        params: Vec<ValType>,
        results: Vec<ValType>,
    },
    Struct { fields: Vec<Field> },
    Array { field: Field },
}

#[derive(Clone, PartialEq, Eq)]
pub enum ValType {
    Num(u8),
    /// `(ref null? $type)`; the heap type is a type index.
    Ref { nullable: bool, index: u32 },
    /// A reference to an abstract heap type (funcref, externref, ...).
    AbstractRef { nullable: bool, code: u8 },
}

/// The wasm text names, so a signature mismatch in a diagnostic reads
/// `[i32, i32] -> [i32]` rather than a type-code dump.
impl std::fmt::Debug for ValType {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ValType::Num(0x7F) => write!(f, "i32"),
            ValType::Num(0x7E) => write!(f, "i64"),
            ValType::Num(0x7D) => write!(f, "f32"),
            ValType::Num(0x7C) => write!(f, "f64"),
            ValType::Num(0x7B) => write!(f, "v128"),
            ValType::Num(code) => write!(f, "num({code:#x})"),
            ValType::Ref { nullable, index } => {
                write!(f, "(ref {}${index})", if *nullable { "null " } else { "" })
            }
            ValType::AbstractRef { nullable, code } => write!(
                f,
                "(ref {}{code:#x})",
                if *nullable { "null " } else { "" }
            ),
        }
    }
}

#[derive(Debug, Clone)]
pub struct Field {
    pub ty: ValType,
    pub mutable: bool,
}

type Result<T> = std::result::Result<T, String>;

impl CoreModule {
    pub fn parse(bytes: &[u8]) -> Result<CoreModule> {
        if bytes.len() < 8 || &bytes[..4] != b"\0asm" || bytes[4..8] != [1, 0, 0, 0] {
            return Err("not a core WebAssembly module (bad header)".into());
        }
        let mut sections = Vec::new();
        let mut pos = 8;
        while pos < bytes.len() {
            let id = bytes[pos];
            let (size, after) = read_uleb(bytes, pos + 1)?;
            let start = after;
            let end = start
                .checked_add(size as usize)
                .filter(|end| *end <= bytes.len())
                .ok_or("section exceeds the module")?;
            sections.push(Section {
                id,
                payload: start..end,
            });
            pos = end;
        }
        let mut module = CoreModule {
            bytes: bytes.to_vec(),
            sections,
            types: Vec::new(),
            imports: Vec::new(),
            memories: Vec::new(),
            functions: Vec::new(),
            exports: Vec::new(),
            start: None,
            code: Vec::new(),
            globals: None,
            elems: None,
            name_section: None,
            function_names: Vec::new(),
        };
        module.parse_types()?;
        module.parse_imports()?;
        module.parse_memories()?;
        // Function section: type index per defined function.
        if let Some(section) = module.section(3) {
            let mut p = section.payload.start;
            let count = read_uleb_at(&module.bytes, &mut p)?;
            for _ in 0..count {
                module.functions.push(read_uleb_at(&module.bytes, &mut p)?);
            }
        }
        if let Some(section) = module.section(7) {
            let mut p = section.payload.start;
            let count = read_uleb_at(&module.bytes, &mut p)?;
            for _ in 0..count {
                let name = read_name_at(&module.bytes, &mut p)?;
                let kind = module.bytes[p];
                p += 1;
                let index = read_uleb_at(&module.bytes, &mut p)?;
                module.exports.push((name, kind, index));
            }
        }
        if let Some(section) = module.section(8) {
            let mut p = section.payload.start;
            module.start = Some(read_uleb_at(&module.bytes, &mut p)?);
        }
        if let Some(section) = module.section(10) {
            let mut p = section.payload.start;
            let count = read_uleb_at(&module.bytes, &mut p)?;
            for _ in 0..count {
                let size = read_uleb_at(&module.bytes, &mut p)? as usize;
                let start = p;
                let end = start
                    .checked_add(size)
                    .filter(|end| *end <= module.bytes.len())
                    .ok_or("function body exceeds the module")?;
                module.code.push(start..end);
                p = end;
            }
        }
        module.globals = module.section(6);
        module.elems = module.section(9);
        for (position, section) in module.sections.iter().enumerate() {
            if section.id == 0 {
                let mut p = section.payload.start;
                if read_name_at(&module.bytes, &mut p).ok().as_deref() == Some("name") {
                    module.name_section = Some(position);
                    module.function_names = read_function_names(&module.bytes, p..section.payload.end);
                }
            }
        }
        Ok(module)
    }

    fn section(&self, id: u8) -> Option<Section> {
        self.sections.iter().find(|s| s.id == id).cloned()
    }

    /// The module's imports.
    pub fn imports(&self) -> &[Import] {
        &self.imports
    }

    /// The module's exports: (name, kind, index).
    pub fn exports(&self) -> &[(String, u8, u32)] {
        &self.exports
    }

    /// The raw bytes of every function body, in order.
    pub fn code_bodies(&self) -> Vec<Vec<u8>> {
        self.code
            .iter()
            .map(|range| self.bytes[range.clone()].to_vec())
            .collect()
    }

    /// The function names the `name` custom section carries.
    pub fn function_names(&self) -> Vec<(u32, String)> {
        self.function_names.clone()
    }

    /// The number of imported functions (the defined functions' first index).
    pub fn imported_functions(&self) -> usize {
        self.imports
            .iter()
            .filter(|import| matches!(import.kind, ImportKind::Func(_)))
            .count()
    }

    pub fn start(&self) -> Option<u32> {
        self.start
    }

    /// The type index of a defined function.
    pub fn defined_function_type(&self, function: u32) -> Option<u32> {
        let position = function.checked_sub(self.imported_functions() as u32)?;
        self.functions.get(position as usize).copied()
    }

    /// The defined function index backing a function export, if any.
    pub fn exported_function(&self, name: &str) -> Option<u32> {
        self.exports
            .iter()
            .find(|(export, kind, _)| export == name && *kind == 0)
            .map(|(_, _, index)| *index)
            .filter(|index| *index as usize >= self.imported_functions())
    }

    /// A function type's signature.
    pub fn function_type(&self, index: u32) -> Result<(&[ValType], &[ValType])> {
        match self.types.get(index as usize) {
            Some(TypeEntry::Func { params, results }) => Ok((params, results)),
            _ => Err(format!("type {index} is not a function type")),
        }
    }

    /// The export named [name]: its kind byte (0 = function, 2 = memory,
    /// 1 = table, 3 = global) and its index in that kind's index space.
    pub fn export(&self, name: &str) -> Option<(u8, u32)> {
        self.exports
            .iter()
            .find(|(export, _, _)| export == name)
            .map(|(_, kind, index)| (*kind, *index))
    }

    /// The type of the memory at [index] in the module's memory index
    /// space (imported memories first, then defined).
    pub fn memory_type(&self, index: u32) -> Option<MemoryType> {
        self.memories.get(index as usize).copied()
    }

    /// The number of memories in the module's memory index space:
    /// the imported ones (in import order) plus the ones it defines.
    pub fn memory_count(&self) -> u32 {
        self.memories.len() as u32
    }

    /// The struct types with exactly three fields — a constant i32, a
    /// mutable i32 and a mutable externref — the embedder's
    /// `EmbedderStringImpl` shape (`_findExternRefWrapperType`).
    pub fn externref_wrapper_struct(&self) -> Result<u32> {
        self.types
            .iter()
            .enumerate()
            .find_map(|(index, entry)| match entry {
                TypeEntry::Struct { fields } if fields.len() == 3 => {
                    let class_id = &fields[0];
                    let hash_code = &fields[1];
                    let extern_ref = &fields[2];
                    (!class_id.mutable && class_id.ty == ValType::Num(0x7f)
                        && hash_code.mutable
                        && hash_code.ty == ValType::Num(0x7f)
                        && extern_ref.mutable
                        && extern_ref.ty == ValType::AbstractRef { nullable: true, code: 0x6f })
                    .then_some(index as u32)
                }
                _ => None,
            })
            .ok_or_else(|| "could not find the embedder's externref wrapper struct".to_owned())
    }

    fn parse_types(&mut self) -> Result<()> {
        let Some(section) = self.section(1) else {
            return Ok(());
        };
        let bytes = std::mem::take(&mut self.bytes);
        let result = (|| -> Result<()> {
            let mut p = section.payload.start;
            let count = read_uleb_at(&bytes, &mut p)?;
            let mut remaining = count;
            while remaining > 0 {
                if bytes[p] == 0x4e {
                    p += 1;
                    let group = read_uleb_at(&bytes, &mut p)?;
                    for _ in 0..group {
                        p = parse_subtype(&bytes, p, &mut self.types)?;
                    }
                    remaining -= group;
                } else {
                    p = parse_subtype(&bytes, p, &mut self.types)?;
                    remaining -= 1;
                }
            }
            Ok(())
        })();
        self.bytes = bytes;
        result
    }

    fn parse_imports(&mut self) -> Result<()> {
        let Some(section) = self.section(2) else {
            return Ok(());
        };
        let mut p = section.payload.start;
        let count = read_uleb_at(&self.bytes, &mut p)?;
        for _ in 0..count {
            let module = read_name_at(&self.bytes, &mut p)?;
            let name = read_name_at(&self.bytes, &mut p)?;
            let kind = match self.bytes[p] {
                0x00 => {
                    p += 1;
                    ImportKind::Func(read_uleb_at(&self.bytes, &mut p)?)
                }
                0x01 => {
                    p += 2; // table: reftype
                    p = skip_limits(&self.bytes, p)?;
                    ImportKind::Table
                }
                0x02 => {
                    p += 1;
                    let (memory, next) = read_limits(&self.bytes, p)?;
                    p = next;
                    ImportKind::Memory(memory)
                }
                0x03 => {
                    p += 1;
                    p = skip_valtype(&self.bytes, p)?;
                    p += 1; // mutability
                    ImportKind::Global
                }
                0x04 => {
                    p += 1;
                    p += 1; // tag attribute
                    read_uleb_at(&self.bytes, &mut p)?;
                    ImportKind::Tag
                }
                other => return Err(format!("unknown import kind {other:#x}")),
            };
            self.imports.push(Import { module, name, kind });
        }
        Ok(())
    }

    /// The memory section (5): the defined memories, after the imported
    /// ones in the index space.
    fn parse_memories(&mut self) -> Result<()> {
        let imported: Vec<MemoryType> = self
            .imports
            .iter()
            .filter_map(|import| match import.kind {
                ImportKind::Memory(memory) => Some(memory),
                _ => None,
            })
            .collect();
        let mut memories = imported;
        if let Some(section) = self.section(5) {
            let mut p = section.payload.start;
            let count = read_uleb_at(&self.bytes, &mut p)?;
            for _ in 0..count {
                let (memory, next) = read_limits(&self.bytes, p)?;
                p = next;
                memories.push(memory);
            }
        }
        self.memories = memories;
        Ok(())
    }
}

/// Function-name entries (the `name` section's subsection 1), tolerating
/// a missing or malformed section.
fn read_function_names(bytes: &[u8], range: std::ops::Range<usize>) -> Vec<(u32, String)> {
    let mut names = Vec::new();
    let mut p = range.start;
    while p < range.end {
        let id = bytes[p];
        p += 1;
        let Ok(size) = read_uleb_at(bytes, &mut p) else {
            break;
        };
        let end = p + size as usize;
        if id == 1 {
            let Ok(count) = read_uleb_at(bytes, &mut p) else {
                break;
            };
            for _ in 0..count {
                let Ok(index) = read_uleb_at(bytes, &mut p) else {
                    break;
                };
                let Ok(name) = read_name_at(bytes, &mut p) else {
                    break;
                };
                names.push((index, name));
            }
        }
        p = end;
    }
    names
}

/// The in-progress transform.
pub struct Transform {
    module: CoreModule,
    /// Per function import: removed (and where its call sites go) or renamed.
    import_actions: Vec<ImportAction>,
    appended: Vec<AppendedFunction>,
    appended_imports: Vec<AppendedImport>,
    /// The extended index space above the original functions, in creation
    /// order: true for an appended import, false for an appended function.
    virtual_slots: Vec<bool>,
    keep_exports: Option<Vec<String>>,
    start: Option<u32>,
    appended_type: Option<u32>,
}

#[derive(Debug, Clone, Default)]
enum ImportAction {
    #[default]
    Keep,
    Remove { redirect_to: u32 },
    Rename { module: String, name: String },
}

struct AppendedFunction {
    type_index: u32,
    body: Vec<u8>,
    name: String,
}

/// An import appended after the kept ones (the Dart transformer's way of
/// renaming an import: a new import at the end, the old one's references
/// patched to it — which is what keeps function indices identical to the
/// reference componentizer's).
struct AppendedImport {
    type_index: u32,
    module: String,
    name: String,
}

impl Transform {
    pub fn new(module: CoreModule) -> Transform {
        let import_actions = vec![ImportAction::Keep; module.imports.len()];
        Transform {
            module,
            import_actions,
            appended: Vec::new(),
            appended_imports: Vec::new(),
            virtual_slots: Vec::new(),
            keep_exports: None,
            start: None,
            appended_type: None,
        }
    }

    pub fn module(&self) -> &CoreModule {
        &self.module
    }

    pub fn imports(&self) -> &[Import] {
        &self.module.imports
    }

    /// Removes the function import [import] (its position in the import
    /// list) and redirects its call sites to [redirect_to], an "extended"
    /// old index (a defined function, or an appended function's virtual
    /// index from [Self::virtual_index]).
    pub fn remove_function_import(&mut self, import: usize, redirect_to: u32) -> Result<()> {
        match self.module.imports[import].kind {
            ImportKind::Func(_) => {}
            _ => return Err(format!("import {import} is not a function")),
        }
        self.import_actions[import] = ImportAction::Remove { redirect_to };
        Ok(())
    }

    pub fn rename_import(&mut self, import: usize, module: &str, name: &str) -> Result<()> {
        if matches!(self.import_actions[import], ImportAction::Remove { .. }) {
            return Err(format!("import {import} already removed"));
        }
        self.import_actions[import] = ImportAction::Rename {
            module: module.to_owned(),
            name: name.to_owned(),
        };
        Ok(())
    }

    /// Whether the function import at list position [import] is removed.
    pub fn is_removed(&self, import: usize) -> bool {
        matches!(self.import_actions[import], ImportAction::Remove { .. })
    }

    /// The extended index an appended function will have, given how many
    /// have been appended so far.
    pub fn virtual_index(&self) -> u32 {
        (self.module.imported_functions() + self.module.functions.len() + self.virtual_slots.len()) as u32
    }

    /// Appends a function import (after the kept imports) with the type of
    /// the function import at list position [of]; returns the extended
    /// index references to it use.
    pub fn append_import_like(&mut self, of: usize, module: &str, name: &str) -> Result<u32> {
        let type_index = match &self.module.imports[of].kind {
            ImportKind::Func(type_index) => *type_index,
            _ => return Err(format!("import {of} is not a function")),
        };
        let index = self.virtual_index();
        self.virtual_slots.push(true);
        self.appended_imports.push(AppendedImport {
            type_index,
            module: module.to_owned(),
            name: name.to_owned(),
        });
        Ok(index)
    }

    /// Appends a function with the given (existing) type index and body.
    pub fn append_function(&mut self, type_index: u32, body: Vec<u8>, name: &str) -> Result<u32> {
        if type_index as usize >= self.module.types.len() {
            return Err(format!("type {type_index} does not exist"));
        }
        let index = self.virtual_index();
        self.virtual_slots.push(false);
        self.appended.push(AppendedFunction {
            type_index,
            body,
            name: name.to_owned(),
        });
        Ok(index)
    }

    /// Appends a `() -> ()` function type if the module has none and
    /// returns its index.
    pub fn ensure_unit_function_type(&mut self) -> u32 {
        if let Some(existing) = self.module.types.iter().position(|entry| {
            matches!(entry, TypeEntry::Func { params, results } if params.is_empty() && results.is_empty())
        }) {
            return existing as u32;
        }
        if let Some(index) = self.appended_type {
            return index;
        }
        let index = self.module.types.len() as u32;
        self.module.types.push(TypeEntry::Func {
            params: Vec::new(),
            results: Vec::new(),
        });
        self.appended_type = Some(index);
        index
    }

    /// Keeps only these function exports (everything else is dropped).
    pub fn keep_only_exports(&mut self, names: &[String]) -> Result<()> {
        for name in names {
            if !self.module.exports.iter().any(|(export, _, _)| export == name) {
                return Err(format!("expected the compiled app to export {name:?}"));
            }
        }
        self.keep_exports = Some(names.to_vec());
        Ok(())
    }

    pub fn set_start(&mut self, index: u32) {
        self.start = Some(index);
    }

    /// The import-list position of the [function_index]th function import.
    fn function_import_position(&self, function_index: u32) -> Option<usize> {
        self.module
            .imports
            .iter()
            .enumerate()
            .filter(|(_, import)| matches!(import.kind, ImportKind::Func(_)))
            .map(|(position, _)| position)
            .nth(function_index as usize)
    }

    /// Whether [old] names a function import the transform removed.
    pub fn is_removed_import(&self, old: u32) -> bool {
        (old as usize) < self.module.imported_functions()
            && self
                .function_import_position(old)
                .is_some_and(|position| matches!(self.import_actions[position], ImportAction::Remove { .. }))
    }

    /// Maps an "extended" old index (imports, defined functions, then the
    /// appended functions) to its index in the transformed module.
    fn map_index(&self, old: u32) -> Result<u32> {
        let imported = self.module.imported_functions() as u32;
        let total = imported + self.module.functions.len() as u32;
        // Follow removals: a removed import's call sites go to its target.
        let mut current = old;
        let mut hops = 0;
        while current < imported {
            let position = self
                .function_import_position(current)
                .ok_or_else(|| format!("import index {current} out of range"))?;
            match &self.import_actions[position] {
                ImportAction::Remove { redirect_to } => {
                    current = *redirect_to;
                    hops += 1;
                    if hops > 16 {
                        return Err("import redirect cycle".into());
                    }
                }
                _ => break,
            }
        }
        let kept = self.kept_function_imports();
        if current < imported {
            // A kept import: its rank among the kept function imports.
            let mut rank = 0u32;
            let mut seen = 0u32;
            for (position, action) in self.import_actions.iter().enumerate() {
                if matches!(self.module.imports[position].kind, ImportKind::Func(_)) {
                    if seen == current {
                        return Ok(rank);
                    }
                    seen += 1;
                    if !matches!(action, ImportAction::Remove { .. }) {
                        rank += 1;
                    }
                }
            }
            return Err(format!("import index {current} out of range"));
        }
        if current < total {
            // Defined functions follow the kept and the appended imports.
            return Ok(kept + self.appended_imports.len() as u32 + (current - imported));
        }
        let appended = current - total;
        let Some(&is_import) = self.virtual_slots.get(appended as usize) else {
            return Err(format!("function index {current} out of range"));
        };
        // Appended imports sit right after the kept imports, before the
        // defined functions; appended functions after every defined one.
        if is_import {
            let import = self.virtual_slots[..appended as usize].iter().filter(|flag| **flag).count() as u32;
            Ok(kept + import)
        } else {
            let function = self.virtual_slots[..appended as usize].iter().filter(|flag| !**flag).count() as u32;
            Ok(kept + self.appended_imports.len() as u32 + self.module.functions.len() as u32 + function)
        }
    }

    fn kept_function_imports(&self) -> u32 {
        self.import_actions
            .iter()
            .zip(self.module.imports.iter())
            .filter(|(action, import)| {
                matches!(import.kind, ImportKind::Func(_))
                    && !matches!(action, ImportAction::Remove { .. })
            })
            .count() as u32
    }

    /// Serializes the transformed module.
    pub fn finish(self) -> Result<Vec<u8>> {
        let transform = &self;
        let map = |index: u32| transform.map_index(index);
        let mut out = Vec::with_capacity(self.module.bytes.len() + 4096);
        out.extend_from_slice(&self.module.bytes[..8]);
        // A start the original module lacked is inserted in section order
        // (after functions/globals/exports, before element/code/data).
        let had_start_section = self.module.sections.iter().any(|section| section.id == 8);
        let mut start_emitted = had_start_section;
        let write_start = |out: &mut Vec<u8>| -> Result<()> {
            if let Some(start) = self.start {
                let mut body = Vec::new();
                write_uleb(&mut body, map(start)?);
                write_section(out, 8, &body);
            }
            Ok(())
        };
        for (position, section) in self.module.sections.iter().enumerate() {
            let payload = &self.module.bytes[section.payload.clone()];
            if !start_emitted && section.id != 0 && section.id > 8 && self.start.is_some() {
                write_start(&mut out)?;
                start_emitted = true;
            }
            match section.id {
                1 => {
                    // Type section, with the appended unit function type.
                    let mut p = section.payload.start;
                    let count = read_uleb_at(&self.module.bytes, &mut p)?;
                    let rest = &self.module.bytes[p..section.payload.end];
                    let mut body = Vec::new();
                    write_uleb(&mut body, count + u32::from(self.appended_type.is_some()));
                    body.extend_from_slice(rest);
                    if self.appended_type.is_some() {
                        body.extend_from_slice(&[0x60, 0x00, 0x00]);
                    }
                    write_section(&mut out, 1, &body);
                }
                2 => {
                    // Import section: kept entries, renamed where asked.
                    let mut p = section.payload.start;
                    let count = read_uleb_at(&self.module.bytes, &mut p)?;
                    let mut entries = Vec::new();
                    for index in 0..count as usize {
                        let module = read_name_at(&self.module.bytes, &mut p)?;
                        let name = read_name_at(&self.module.bytes, &mut p)?;
                        let kind_start = p;
                        p = skip_import_desc(&self.module.bytes, p)?;
                        if matches!(self.import_actions[index], ImportAction::Remove { .. }) {
                            continue;
                        }
                        let mut entry = Vec::new();
                        match &self.import_actions[index] {
                            ImportAction::Rename { module, name } => {
                                write_name(&mut entry, module);
                                write_name(&mut entry, name);
                            }
                            _ => {
                                write_name(&mut entry, &module);
                                write_name(&mut entry, &name);
                            }
                        }
                        entry.extend_from_slice(&self.module.bytes[kind_start..p]);
                        entries.push(entry);
                    }
                    for appended in &self.appended_imports {
                        let mut entry = Vec::new();
                        write_name(&mut entry, &appended.module);
                        write_name(&mut entry, &appended.name);
                        entry.push(0x00);
                        write_uleb(&mut entry, appended.type_index);
                        entries.push(entry);
                    }
                    if entries.is_empty() {
                        continue;
                    }
                    let mut body = Vec::new();
                    write_uleb(&mut body, entries.len() as u32);
                    for entry in entries {
                        body.extend_from_slice(&entry);
                    }
                    write_section(&mut out, 2, &body);
                }
                3 => {
                    // Function section: type index per function, plus the
                    // appended functions.
                    let mut body = Vec::new();
                    write_uleb(
                        &mut body,
                        (self.module.functions.len() + self.appended.len()) as u32,
                    );
                    for type_index in &self.module.functions {
                        write_uleb(&mut body, *type_index);
                    }
                    for appended in &self.appended {
                        write_uleb(&mut body, appended.type_index);
                    }
                    write_section(&mut out, 3, &body);
                }
                6 => {
                    // Globals: the initializer expressions may hold ref.func.
                    let mut p = section.payload.start;
                    let count = read_uleb_at(&self.module.bytes, &mut p)?;
                    let mut body = Vec::new();
                    write_uleb(&mut body, count);
                    for _ in 0..count {
                        let type_start = p;
                        p = skip_valtype(&self.module.bytes, p)?;
                        p += 1; // mutability
                        body.extend_from_slice(&self.module.bytes[type_start..p]);
                        let expr_start = p;
                        p = rewrite_expr(&self.module.bytes, p, &mut body, &map)
                            .map_err(|error| self.diagnose(expr_start, error))?;
                    }
                    write_section(&mut out, 6, &body);
                }
                7 => {
                    // Exports: only the kept function exports, re-indexed.
                    let mut body = Vec::new();
                    let mut kept = Vec::new();
                    for (name, kind, index) in &self.module.exports {
                        let keep = match &self.keep_exports {
                            None => true,
                            Some(names) => names.contains(name),
                        };
                        if !keep {
                            continue;
                        }
                        let mut entry = Vec::new();
                        write_name(&mut entry, name);
                        entry.push(*kind);
                        write_uleb(&mut entry, map(*index)?);
                        kept.push(entry);
                    }
                    write_uleb(&mut body, kept.len() as u32);
                    for entry in kept {
                        body.extend_from_slice(&entry);
                    }
                    write_section(&mut out, 7, &body);
                }
                8 => {
                    if let Some(start) = self.start {
                        let mut body = Vec::new();
                        write_uleb(&mut body, map(start)?);
                        write_section(&mut out, 8, &body);
                    }
                    start_emitted = true;
                }
                9 => {
                    // Element segments: function index lists and expressions.
                    let mut body = Vec::new();
                    rewrite_elem_section(&self.module.bytes, section.payload.start, &mut body, &map)?;
                    write_section(&mut out, 9, &body);
                }
                10 => {
                    // Code: every body re-encoded, then the appended bodies.
                    let mut body = Vec::new();
                    write_uleb(&mut body, (self.module.code.len() + self.appended.len()) as u32);
                    for range in &self.module.code {
                        let mut encoded = Vec::new();
                        // The locals prefix is copied verbatim; the
                        // expression after it is rewritten.
                        let mut locals_end = range.start;
                        let locals = read_uleb_at(&self.module.bytes, &mut locals_end)?;
                        for _ in 0..locals {
                            read_uleb_at(&self.module.bytes, &mut locals_end)?;
                            locals_end = skip_valtype(&self.module.bytes, locals_end)?;
                        }
                        encoded.extend_from_slice(&self.module.bytes[range.start..locals_end]);
                        let before = encoded.len();
                        if let Err(error) = rewrite_expr(&self.module.bytes, locals_end, &mut encoded, &map) {
                            // Diagnose a desync: re-decode from the body start.
                            if std::env::var_os("TINA_COMPONENTIZE_TRACE").is_some() {
                                let mut p = range.start;
                                let locals = read_uleb_at(&self.module.bytes, &mut p)?;
                                for _ in 0..locals {
                                    read_uleb_at(&self.module.bytes, &mut p)?;
                                    p = skip_valtype(&self.module.bytes, p)?;
                                }
                                eprintln!("body {range:?}: {error}; locals end at {p}");
                                let mut depth = 0u32;
                                loop {
                                    let opcode = self.module.bytes[p];
                                    eprintln!("  {p}: {opcode:#04x} depth {depth}");
                                    match instruction_length(&self.module.bytes, p) {
                                        Ok(length) => {
                                            p += length;
                                            match opcode {
                                                0x02 | 0x03 | 0x04 | 0x06 | 0x1f => depth += 1,
                                                0x0b if depth == 0 => break,
                                                0x0b => depth -= 1,
                                                _ => {}
                                            }
                                        }
                                        Err(error) => {
                                            eprintln!("  {p}: FAIL {error}");
                                            break;
                                        }
                                    }
                                }
                            }
                            let _ = before;
                            return Err(error);
                        }
                        write_uleb(&mut body, encoded.len() as u32);
                        body.extend_from_slice(&encoded);
                    }
                    for appended in &self.appended {
                        // Appended bodies reference functions by extended
                        // old index too; their locals prefix is copied.
                        let mut p = 0;
                        let locals = read_uleb_at(&appended.body, &mut p)?;
                        let locals_start = p;
                        for _ in 0..locals {
                            read_uleb_at(&appended.body, &mut p)?;
                            p = skip_valtype(&appended.body, p)?;
                        }
                        let mut encoded = appended.body[..locals_start].to_vec();
                        encoded.extend_from_slice(&appended.body[locals_start..p]);
                        rewrite_expr(&appended.body, p, &mut encoded, &map)?;
                        write_uleb(&mut body, encoded.len() as u32);
                        body.extend_from_slice(&encoded);
                    }
                    write_section(&mut out, 10, &body);
                }
                0 => {
                    let mut p = section.payload.start;
                    let name = read_name_at(&self.module.bytes, &mut p)?;
                    if position == self.module.name_section.unwrap_or(usize::MAX) {
                        let body = self.rewrite_name_section(p..section.payload.end, &map)?;
                        let mut full = Vec::new();
                        write_name(&mut full, &name);
                        full.extend_from_slice(&body);
                        write_section(&mut out, 0, &full);
                    } else {
                        let mut p = section.payload.start;
                        let name = read_name_at(&self.module.bytes, &mut p)?;
                        match name.as_str() {
                            // binaryen's function hints carry function
                            // indices: re-index them for the functions
                            // that survive, exactly as the Dart serializer
                            // does (the removed imports' entries go).
                            "binaryen.removable.if.unused"
                            | "binaryen.js.called"
                            | "binaryen.inline" => {
                                let body = self.rewrite_binaryen_hints(p..section.payload.end, &map)?;
                                let mut full = Vec::new();
                                write_name(&mut full, &name);
                                full.extend_from_slice(&body);
                                write_section(&mut out, 0, &full);
                            }
                            _ => write_section(&mut out, 0, payload),
                        }
                    }
                }
                _ => write_section(&mut out, section.id, payload),
            }
        }
        if !start_emitted {
            write_start(&mut out)?;
        }
        Ok(out)
    }

    /// On a rewrite failure, optionally re-decode the expression from its
    /// start (TINA_COMPONENTIZE_TRACE) to show where the decoder desynced.
    fn diagnose(&self, expr_start: usize, error: String) -> String {
        trace_expression(&self.module.bytes, expr_start, error)
    }

    /// binaryen's function-hint sections (`binaryen.removable.if.unused`,
    /// `binaryen.inline`, `binaryen.js.called`): a count, then per entry
    /// `funcidx, numHints, (offset, hintLength, hint*)*`. The function
    /// index is re-indexed for the functions that survive; the removed
    /// imports' entries go, exactly as the Dart serializer does.
    fn rewrite_binaryen_hints(
        &self,
        range: std::ops::Range<usize>,
        map: &dyn Fn(u32) -> Result<u32>,
    ) -> Result<Vec<u8>> {
        let bytes = &self.module.bytes;
        let mut p = range.start;
        let count = read_uleb_at(bytes, &mut p)?;
        let mut entries = Vec::new();
        for _ in 0..count {
            let index = read_uleb_at(bytes, &mut p)?;
            let hints = read_uleb_at(bytes, &mut p)?;
            let mut entry = Vec::new();
            write_uleb(&mut entry, hints);
            for _ in 0..hints {
                let offset = read_uleb_at(bytes, &mut p)?;
                if offset != 0 {
                    return Err("only function-level binaryen hints are supported".into());
                }
                let length = read_uleb_at(bytes, &mut p)? as usize;
                entry.push(0);
                write_uleb(&mut entry, length as u32);
                entry.extend_from_slice(&bytes[p..p + length]);
                p += length;
            }
            if self.is_removed_import(index) {
                continue;
            }
            let mut rewritten = Vec::new();
            write_uleb(&mut rewritten, map(index)?);
            rewritten.extend_from_slice(&entry);
            entries.push(rewritten);
        }
        let mut out = Vec::new();
        write_uleb(&mut out, entries.len() as u32);
        for entry in entries {
            out.extend_from_slice(&entry);
        }
        Ok(out)
    }

    /// Function names (subsection 1), local names (2) and label names (3)
    /// are keyed by function index: re-index them, drop the removed
    /// imports' entries, and name the appended functions.
    fn rewrite_name_section(
        &self,
        range: std::ops::Range<usize>,
        map: &dyn Fn(u32) -> Result<u32>,
    ) -> Result<Vec<u8>> {
        let bytes = &self.module.bytes;
        let mut out = Vec::new();
        let mut p = range.start;
        let mut appended_names: Vec<(u32, &str)> = self
            .appended
            .iter()
            .enumerate()
            .filter(|(_, function)| !function.name.is_empty())
            .map(|(k, function)| {
                (
                    self.kept_function_imports()
                        + self.appended_imports.len() as u32
                        + self.module.functions.len() as u32
                        + k as u32,
                    function.name.as_str(),
                )
            })
            .collect();
        let mut saw_function_names = false;
        while p < range.end {
            let id = bytes[p];
            p += 1;
            let size = read_uleb_at(bytes, &mut p)? as usize;
            let end = p + size;
            match id {
                1 | 2 | 3 => {
                    if id == 1 {
                        saw_function_names = true;
                    }
                    let count = read_uleb_at(bytes, &mut p)?;
                    let mut entries = Vec::new();
                    for _ in 0..count {
                        let index = read_uleb_at(bytes, &mut p)?;
                        let payload_start = p;
                        if id == 1 {
                            read_name_at(bytes, &mut p)?;
                        } else {
                            let inner = read_uleb_at(bytes, &mut p)?;
                            for _ in 0..inner {
                                read_uleb_at(bytes, &mut p)?;
                                read_name_at(bytes, &mut p)?;
                            }
                        }
                        if self.is_removed_import(index) {
                            continue; // the import is gone; so is its name
                        }
                        let new_index = map(index)?;
                        let mut entry = Vec::new();
                        write_uleb(&mut entry, new_index);
                        entry.extend_from_slice(&bytes[payload_start..p]);
                        entries.push(entry);
                    }
                    if id == 1 {
                        for (index, name) in &appended_names {
                            let mut entry = Vec::new();
                            write_uleb(&mut entry, *index);
                            write_name(&mut entry, name);
                            entries.push(entry);
                        }
                        appended_names.clear();
                    }
                    let mut body = Vec::new();
                    write_uleb(&mut body, entries.len() as u32);
                    for entry in entries {
                        body.extend_from_slice(&entry);
                    }
                    out.push(id);
                    write_uleb(&mut out, body.len() as u32);
                    out.extend_from_slice(&body);
                }
                _ => {
                    out.push(id);
                    write_uleb(&mut out, size as u32);
                    out.extend_from_slice(&bytes[p..end]);
                }
            }
            p = end;
        }
        if !appended_names.is_empty() && !saw_function_names {
            let mut body = Vec::new();
            write_uleb(&mut body, appended_names.len() as u32);
            for (index, name) in &appended_names {
                write_uleb(&mut body, *index);
                write_name(&mut body, name);
            }
            out.push(1);
            write_uleb(&mut out, body.len() as u32);
            out.extend_from_slice(&body);
        }
        Ok(out)
    }
}

// --- reading helpers -------------------------------------------------------

fn read_uleb(bytes: &[u8], pos: usize) -> Result<(u32, usize)> {
    let mut value: u32 = 0;
    let mut shift = 0;
    let mut pos = pos;
    loop {
        let byte = *bytes.get(pos).ok_or("truncated LEB128")?;
        pos += 1;
        if shift > 28 || (shift == 28 && byte > 0x0f) {
            return Err("oversized LEB128".into());
        }
        value |= u32::from(byte & 0x7f) << shift;
        if byte < 0x80 {
            return Ok((value, pos));
        }
        shift += 7;
    }
}

fn read_uleb_at(bytes: &[u8], pos: &mut usize) -> Result<u32> {
    let (value, next) = read_uleb(bytes, *pos)?;
    *pos = next;
    Ok(value)
}

fn read_sleb(bytes: &[u8], pos: usize) -> Result<(i64, usize)> {
    let mut value: i64 = 0;
    let mut shift = 0;
    let mut pos = pos;
    loop {
        let byte = *bytes.get(pos).ok_or("truncated LEB128")?;
        pos += 1;
        if shift > 63 {
            return Err("oversized LEB128".into());
        }
        value |= i64::from(byte & 0x7f) << shift;
        shift += 7;
        if byte < 0x80 {
            if byte & 0x40 != 0 && shift < 64 {
                value |= -(1 << shift);
            }
            return Ok((value, pos));
        }
    }
}

fn read_name_at(bytes: &[u8], pos: &mut usize) -> Result<String> {
    let length = read_uleb_at(bytes, pos)? as usize;
    let end = pos.checked_add(length).filter(|end| *end <= bytes.len()).ok_or("name exceeds the module")?;
    let name = String::from_utf8_lossy(&bytes[*pos..end]).into_owned();
    *pos = end;
    Ok(name)
}

fn skip_limits(bytes: &[u8], pos: usize) -> Result<usize> {
    let (_, next) = read_limits(bytes, pos)?;
    Ok(next)
}

/// A memory or table limits descriptor: `flags, minimum[, maximum]`
/// (`flags & 1` names a maximum, `& 2` shared, `& 4` a 64-bit index type).
fn read_limits(bytes: &[u8], mut pos: usize) -> Result<(MemoryType, usize)> {
    let flags = *bytes.get(pos).ok_or("truncated limits")?;
    pos += 1;
    let (minimum, next) = read_uleb(bytes, pos)?;
    pos = next;
    let maximum = if flags & 1 != 0 {
        let (maximum, next) = read_uleb(bytes, pos)?;
        pos = next;
        Some(u64::from(maximum))
    } else {
        None
    };
    Ok((
        MemoryType {
            minimum: u64::from(minimum),
            maximum,
            memory64: flags & 4 != 0,
            shared: flags & 2 != 0,
        },
        pos,
    ))
}

fn skip_valtype(bytes: &[u8], pos: usize) -> Result<usize> {
    match bytes.get(pos) {
        Some(0x63) | Some(0x64) => skip_heaptype(bytes, pos + 1),
        Some(_) => Ok(pos + 1),
        None => Err("truncated valtype".into()),
    }
}

fn skip_heaptype(bytes: &[u8], pos: usize) -> Result<usize> {
    match bytes.get(pos) {
        Some(byte) if *byte >= 0x80 => {
            let (_, next) = read_sleb(bytes, pos)?;
            Ok(next)
        }
        Some(_) => Ok(pos + 1),
        None => Err("truncated heap type".into()),
    }
}

fn skip_import_desc(bytes: &[u8], mut pos: usize) -> Result<usize> {
    match bytes.get(pos) {
        Some(0x00) => read_uleb(bytes, pos + 1).map(|(_, next)| next),
        Some(0x01) => {
            pos += 2;
            skip_limits(bytes, pos)
        }
        Some(0x02) => skip_limits(bytes, pos + 1),
        Some(0x03) => {
            pos = skip_valtype(bytes, pos + 1)?;
            Ok(pos + 1)
        }
        Some(0x04) => read_uleb(bytes, pos + 2).map(|(_, next)| next),
        Some(other) => Err(format!("unknown import kind {other:#x}")),
        None => Err("truncated import".into()),
    }
}

fn parse_valtype(bytes: &[u8], pos: usize) -> Result<(ValType, usize)> {
    match bytes.get(pos) {
        Some(0x63) | Some(0x64) => {
            let nullable = bytes[pos] == 0x63;
            match read_heaptype(bytes, pos + 1)? {
                (HeapType::Index(index), next) => Ok((ValType::Ref { nullable, index }, next)),
                (HeapType::Abstract(code), next) => {
                    Ok((ValType::AbstractRef { nullable, code }, next))
                }
            }
        }
        // The abstract heap type shorthands (funcref, externref, anyref,
        // structref, ...), all nullable.
        Some(byte) if (0x68..=0x70).contains(byte) || *byte == 0x6a => Ok((
            ValType::AbstractRef {
                nullable: true,
                code: *byte,
            },
            pos + 1,
        )),
        Some(byte) if (0x65..=0x7f).contains(byte) => Ok((ValType::Num(*byte), pos + 1)),
        Some(other) => Err(format!("unknown valtype {other:#x}")),
        None => Err("truncated valtype".into()),
    }
}

enum HeapType {
    Index(u32),
    Abstract(u8),
}

fn read_heaptype(bytes: &[u8], pos: usize) -> Result<(HeapType, usize)> {
    match bytes.get(pos) {
        // A type index as s33: one byte below 0x40, or a multi-byte LEB.
        Some(byte) if *byte >= 0x80 => {
            let (value, next) = read_sleb(bytes, pos)?;
            Ok((HeapType::Index(value as u32), next))
        }
        Some(byte) if *byte < 0x40 => Ok((HeapType::Index(*byte as u32), pos + 1)),
        Some(byte) => Ok((HeapType::Abstract(*byte), pos + 1)),
        None => Err("truncated heap type".into()),
    }
}

fn parse_field(bytes: &[u8], pos: usize) -> Result<(Field, usize)> {
    let (ty, next) = parse_valtype(bytes, pos)?;
    let mutable = *bytes.get(next).ok_or("truncated field")? != 0;
    Ok((Field { ty, mutable }, next + 1))
}

fn parse_subtype(bytes: &[u8], mut pos: usize, types: &mut Vec<TypeEntry>) -> Result<usize> {
    if matches!(bytes.get(pos), Some(0x50) | Some(0x4f)) {
        pos += 1;
        let (supertypes, next) = read_uleb(bytes, pos)?;
        pos = next;
        for _ in 0..supertypes {
            let (_, after) = read_uleb(bytes, pos)?;
            pos = after;
        }
    }
    match bytes.get(pos) {
        Some(0x60) => {
            let mut p = pos + 1;
            let count = read_uleb_at(bytes, &mut p)?;
            let mut params = Vec::new();
            for _ in 0..count {
                let (ty, next) = parse_valtype(bytes, p)?;
                params.push(ty);
                p = next;
            }
            let count = read_uleb_at(bytes, &mut p)?;
            let mut results = Vec::new();
            for _ in 0..count {
                let (ty, next) = parse_valtype(bytes, p)?;
                results.push(ty);
                p = next;
            }
            types.push(TypeEntry::Func { params, results });
            Ok(p)
        }
        Some(0x5f) => {
            let mut p = pos + 1;
            let count = read_uleb_at(bytes, &mut p)?;
            let mut fields = Vec::new();
            for _ in 0..count {
                let (field, next) = parse_field(bytes, p)?;
                fields.push(field);
                p = next;
            }
            types.push(TypeEntry::Struct { fields });
            Ok(p)
        }
        Some(0x5e) => {
            let (field, next) = parse_field(bytes, pos + 1)?;
            types.push(TypeEntry::Array { field });
            Ok(next)
        }
        Some(other) => Err(format!("unknown composite type {other:#x}")),
        None => Err("truncated type section".into()),
    }
}

// --- writing helpers -------------------------------------------------------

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

fn write_section(out: &mut Vec<u8>, id: u8, payload: &[u8]) {
    out.push(id);
    write_uleb(out, payload.len() as u32);
    out.extend_from_slice(payload);
}

// --- expression rewriting --------------------------------------------------

/// With TINA_COMPONENTIZE_TRACE set, re-decodes the expression from its
/// start to show where the decoder desynced.
fn trace_expression(bytes: &[u8], expr_start: usize, error: String) -> String {
    if std::env::var_os("TINA_COMPONENTIZE_TRACE").is_some() {
        let mut p = expr_start;
        let mut depth = 0u32;
        eprintln!("expression at {expr_start}: {error}");
        loop {
            let Some(&opcode) = bytes.get(p) else {
                eprintln!("  {p}: EOF");
                break;
            };
            eprintln!("  {p}: {opcode:#04x} depth {depth}");
            match instruction_length(bytes, p) {
                Ok(length) => {
                    p += length;
                    match opcode {
                        0x02 | 0x03 | 0x04 | 0x06 | 0x1f => depth += 1,
                        0x0b if depth == 0 => break,
                        0x0b => depth -= 1,
                        _ => {}
                    }
                }
                Err(error) => {
                    eprintln!("  {p}: FAIL {error}");
                    break;
                }
            }
        }
    }
    error
}

/// Copies the expression starting at [pos] (locals excluded; ends at the
/// matching final `end`) into [out], remapping `call`/`ref.func` operands.
fn rewrite_expr(
    bytes: &[u8],
    pos: usize,
    out: &mut Vec<u8>,
    map: &dyn Fn(u32) -> Result<u32>,
) -> Result<usize> {
    let mut p = pos;
    let mut depth = 0u32;
    loop {
        let start = p;
        let opcode = *bytes.get(p).ok_or("truncated expression")?;
        let length = instruction_length(bytes, p)?;
        p += length;
        match opcode {
            0x10 | 0xd2 => {
                // call / ref.func: the operand is the instruction's tail.
                let (index, after) = read_uleb(bytes, start + 1)?;
                if after != p {
                    return Err("call operand does not end the instruction".into());
                }
                out.push(opcode);
                write_uleb(out, map(index)?);
            }
            _ => out.extend_from_slice(&bytes[start..p]),
        }
        match opcode {
            0x02 | 0x03 | 0x04 | 0x06 | 0x1f => depth += 1,
            0x0b => {
                if depth == 0 {
                    return Ok(p);
                }
                depth -= 1;
            }
            _ => {}
        }
    }
}

/// The element section, with function indices remapped. Segment grammar
/// (wasmparser's): flags bits 0/1/2; passive or declared segments carry
/// no table or offset; a non-passive segment names its table when bit 1
/// is set; bit 0 or 1 set adds the element kind/reftype byte; bit 2
/// selects expressions over function indices.
fn rewrite_elem_section(
    bytes: &[u8],
    pos: usize,
    out: &mut Vec<u8>,
    map: &dyn Fn(u32) -> Result<u32>,
) -> Result<()> {
    let mut p = pos;
    let count = read_uleb_at(bytes, &mut p)?;
    write_uleb(out, count);
    for _ in 0..count {
        let flags = read_uleb_at(bytes, &mut p)?;
        write_uleb(out, flags);
        if flags & 0x01 == 0 {
            if flags & 0x02 != 0 {
                let table = read_uleb_at(bytes, &mut p)?;
                write_uleb(out, table);
            }
            let expr_start = p;
            p = rewrite_expr(bytes, p, out, map)
                .map_err(|error| trace_expression(bytes, expr_start, error))?;
        }
        if flags & 0x0b != 0 {
            out.push(bytes[p]); // elemkind (0x00) or reftype
            p += 1;
        }
        let entries = read_uleb_at(bytes, &mut p)?;
        write_uleb(out, entries);
        if flags & 0x04 != 0 {
            for _ in 0..entries {
                let expr_start = p;
                p = rewrite_expr(bytes, p, out, map)
                    .map_err(|error| trace_expression(bytes, expr_start, error))?;
            }
        } else {
            for _ in 0..entries {
                let index = read_uleb_at(bytes, &mut p)?;
                write_uleb(out, map(index)?);
            }
        }
    }
    Ok(())
}

fn instruction_length(bytes: &[u8], pos: usize) -> Result<usize> {
    let opcode = *bytes.get(pos).ok_or("truncated instruction")?;
    let one = |result: Result<usize>| result.map(|n| 1 + n);
    match opcode {
        0x00 | 0x01 | 0x05 | 0x0a | 0x0b | 0x0f | 0x1a | 0x1b | 0xd1 | 0xd3 | 0xd4 => Ok(1),
        0x02 | 0x03 | 0x04 | 0x06 => one(blocktype_length(bytes, pos + 1)),
        // catch/rethrow/throw/br/br_if/call/return_call/call_ref/... : one u32
        0x07 | 0x08 | 0x09 | 0x0c | 0x0d | 0x10 | 0x12 | 0x14 | 0x15 | 0x18 | 0x20 | 0x21
        | 0x22 | 0x23 | 0x24 | 0x25 | 0x26 | 0xd5 | 0xd6 => one(uleb_length(bytes, pos + 1)),
        0x0e => {
            // br_table: vec(labelidx) labelidx
            let (count, mut p) = read_uleb(bytes, pos + 1)?;
            for _ in 0..=count {
                p = uleb_skip(bytes, p)?;
            }
            Ok(p - pos)
        }
        0x11 | 0x13 => {
            let p = uleb_skip(bytes, pos + 1)?;
            let p = uleb_skip(bytes, p)?;
            Ok(p - pos)
        }
        0x19 => Ok(1),
        0x1c => {
            let (count, mut p) = read_uleb(bytes, pos + 1)?;
            for _ in 0..count {
                p = skip_valtype(bytes, p)?;
            }
            Ok(p - pos)
        }
        0x1f => {
            // try_table: blocktype vec(catch)
            let mut p = pos + 1 + blocktype_length(bytes, pos + 1)?;
            let (count, next) = read_uleb(bytes, p)?;
            p = next;
            for _ in 0..count {
                let kind = *bytes.get(p).ok_or("truncated catch")?;
                p += 1;
                // catch / catch_ref: tag + label; catch_all /
                // catch_all_ref: label (the final exception-handling
                // grammar of Wasm 3.0).
                match kind {
                    0x00 | 0x01 => p = uleb_skip(bytes, uleb_skip(bytes, p)?)?,
                    0x02 | 0x03 => p = uleb_skip(bytes, p)?,
                    other => return Err(format!("unknown catch kind {other:#x}")),
                }
            }
            Ok(p - pos)
        }
        0x28..=0x3e => {
            // loads/stores: align (memidx when bit 6), offset
            let (align, p) = read_uleb(bytes, pos + 1)?;
            let p = if align & 0x40 != 0 { uleb_skip(bytes, p)? } else { p };
            let p = uleb_skip(bytes, p)?;
            Ok(p - pos)
        }
        0x3f | 0x40 => one(uleb_length(bytes, pos + 1)),
        0x41 => one(sleb_length(bytes, pos + 1)),
        0x42 => one(sleb_length(bytes, pos + 1)),
        0x43 => Ok(5),
        0x44 => Ok(9),
        0x45..=0xc4 => Ok(1),
        0xd0 => one(skip_heaptype(bytes, pos + 1).map(|n| n - (pos + 1))),
        0xd2 => one(uleb_length(bytes, pos + 1)),
        0xfc => {
            let (sub, p) = read_uleb(bytes, pos + 1)?;
            match sub {
                0x00..=0x07 => Ok(p - pos),
                0x08 | 0x0a | 0x0c | 0x0e => {
                    let p = uleb_skip(bytes, uleb_skip(bytes, p)?)?;
                    Ok(p - pos)
                }
                0x09 | 0x0b | 0x0d | 0x0f | 0x10 | 0x11 => {
                    let p = uleb_skip(bytes, p)?;
                    Ok(p - pos)
                }
                other => Err(format!("unknown 0xfc instruction {other:#x}")),
            }
        }
        0xfd => {
            let (sub, mut p) = read_uleb(bytes, pos + 1)?;
            if sub <= 0x0d {
                let (align, next) = read_uleb(bytes, p)?;
                p = next;
                if align & 0x40 != 0 {
                    p = uleb_skip(bytes, p)?;
                }
                p = uleb_skip(bytes, p)?;
                Ok(p - pos)
            } else if sub == 0x0e || sub == 0x0f {
                p += 16;
                Ok(p - pos)
            } else if (0x10..=0x16).contains(&sub) || sub >= 0x25 {
                Ok(p - pos)
            } else if (0x17..=0x24).contains(&sub) {
                p += 1;
                Ok(p - pos)
            } else {
                // v128.load/store lane forms: align offset lane
                let (align, next) = read_uleb(bytes, p)?;
                p = next;
                if align & 0x40 != 0 {
                    p = uleb_skip(bytes, p)?;
                }
                p = uleb_skip(bytes, p)?;
                p += 1;
                Ok(p - pos)
            }
        }
        0xfe => {
            let (sub, mut p) = read_uleb(bytes, pos + 1)?;
            if sub == 0x4f {
                p += 1;
                return Ok(p - pos);
            }
            let (align, next) = read_uleb(bytes, p)?;
            p = next;
            if align & 0x40 != 0 {
                p = uleb_skip(bytes, p)?;
            }
            p = uleb_skip(bytes, p)?;
            Ok(p - pos)
        }
        0xfb => {
            let (sub, mut p) = read_uleb(bytes, pos + 1)?;
            match sub {
                // struct.new/new_default, array.new/new_default/get*/set,
                // array.fill: one type index.
                0x00 | 0x01 | 0x06 | 0x07 | 0x0b | 0x0c | 0x0d | 0x0e | 0x10 => {
                    p = uleb_skip(bytes, p)?;
                }
                // struct.get*/set, array.new_fixed/new_data/new_elem, array.copy,
                // array.init_*: two type indices (or type + index).
                0x02..=0x05 | 0x08..=0x0a | 0x11..=0x13 => {
                    p = uleb_skip(bytes, uleb_skip(bytes, p)?)?;
                }
                // array.len, any.convert_extern, extern.convert_any, ref.i31,
                // i31.get_s/u: no immediates.
                0x0f | 0x1a | 0x1b | 0x1c | 0x1d | 0x1e => {}
                0x14..=0x17 => p = skip_heaptype(bytes, p)?,
                0x18 | 0x19 => {
                    p += 1; // cast flags
                    p = uleb_skip(bytes, p)?;
                    p = skip_heaptype(bytes, p)?;
                    p = skip_heaptype(bytes, p)?;
                }
                other => return Err(format!("unknown 0xfb (GC) instruction {other:#x}")),
            }
            Ok(p - pos)
        }
        other => Err(format!(
            "unknown instruction {other:#x} at offset {pos} ({}{:02x?})",
            "",
            bytes.get(pos.saturating_sub(4)..(pos + 6).min(bytes.len())).unwrap_or(&[])
        )),
    }
}

fn blocktype_length(bytes: &[u8], pos: usize) -> Result<usize> {
    match bytes.get(pos) {
        Some(0x40) => Ok(1),
        // A valtype: the numerics/vectors (0x7b-0x7f), the abstract
        // reference shorthands (0x69-0x70) and `(ref null? ht)` (0x63/0x64).
        Some(byte) if (0x63..=0x7f).contains(byte) => skip_valtype(bytes, pos).map(|n| n - pos),
        Some(byte) if *byte < 0x40 => Ok(1),
        Some(_) => sleb_length(bytes, pos),
        None => Err("truncated block type".into()),
    }
}

fn uleb_length(bytes: &[u8], pos: usize) -> Result<usize> {
    let (_, next) = read_uleb(bytes, pos)?;
    Ok(next - pos)
}

fn sleb_length(bytes: &[u8], pos: usize) -> Result<usize> {
    let (_, next) = read_sleb(bytes, pos)?;
    Ok(next - pos)
}

fn uleb_skip(bytes: &[u8], pos: usize) -> Result<usize> {
    read_uleb(bytes, pos).map(|(_, next)| next)
}

/// Instruction bodies for the appended functions (locals + instructions,
/// ending in `end`).
pub mod bodies {
    /// A function doing nothing (`_stubPtr`).
    pub fn empty() -> Vec<u8> {
        vec![0x00, 0x0b]
    }

    /// `i64.const 0` (`_stubReturningI64`).
    pub fn const_i64_zero() -> Vec<u8> {
        vec![0x00, 0x42, 0x00, 0x0b]
    }

    /// `i32.const 0` (`_stubTimelineReport`).
    pub fn const_i32_zero() -> Vec<u8> {
        vec![0x00, 0x41, 0x00, 0x0b]
    }

    /// The stack-trace capture stub: a null pointer and a zero length into
    /// the two-word return area the retptr call passed (`local 1`).
    pub fn stack_trace_capture_stub() -> Vec<u8> {
        vec![
            0x00, // no locals
            0x20, 0x01, 0x41, 0x00, 0x36, 0x02, 0x00, // local.get 1; i32.const 0; i32.store
            0x20, 0x01, 0x41, 0x00, 0x36, 0x02, 0x04, // local.get 1; i32.const 0; i32.store offset=4
            0x0b,
        ]
    }

    /// `ref.cast (ref $wrapper)` + `struct.get $wrapper <field>` on
    /// local 0 (`unboxExternRef` reads field 2, `getClassId` field 0).
    pub fn externref_struct_get(wrapper: u32, field: u32) -> Vec<u8> {
        let mut body = vec![0x00, 0x20, 0x00, 0xfb, 0x16];
        super::write_uleb(&mut body, wrapper);
        body.push(0xfb);
        body.push(0x02);
        super::write_uleb(&mut body, wrapper);
        super::write_uleb(&mut body, field);
        body.push(0x0b);
        body
    }

    /// `struct.new $wrapper` from local 0 (class id), `i32.const 0`
    /// (hash code) and local 1 (externref) (`boxExternRef`).
    pub fn externref_struct_new(wrapper: u32) -> Vec<u8> {
        let mut body = vec![0x00, 0x20, 0x00, 0x41, 0x00, 0x20, 0x01, 0xfb, 0x00];
        super::write_uleb(&mut body, wrapper);
        body.push(0x0b);
        body
    }

    /// `_componentStart`: the original start (if any), then
    /// `$invokeMain` with an empty argv array of the SDK's element type.
    pub fn component_start(old_start: Option<u32>, args_array_type: u32, invoke_main: u32) -> Vec<u8> {
        let mut body = vec![0x00];
        if let Some(start) = old_start {
            body.push(0x10);
            super::write_uleb(&mut body, start);
        }
        body.extend_from_slice(&[0xfb, 0x08]);
        super::write_uleb(&mut body, args_array_type);
        super::write_uleb(&mut body, 0);
        body.push(0x10);
        super::write_uleb(&mut body, invoke_main);
        body.push(0x0b);
        body
    }
}
