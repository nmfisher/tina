//! The witgen ABI (the pinned `*_plugin_component.json`) as a Rust model:
//! the component's imports and exports exactly as the generated bindings
//! wired them, plus the resolved WIT world they came from. This is a port
//! of wasm_tools' `abi/reader.dart` + `abi/interface.dart` + `abi/abi.dart`
//! (`ProgramAbi`), the model the Dart componentizer links against.

use std::collections::BTreeMap;

use serde::Deserialize;

/// The canonical-ABI options witgen recorded for one lowered or lifted
/// function (`lower_options` / `options` in the json).
#[derive(Deserialize, Debug, Clone, Default, PartialEq, Eq)]
#[serde(default)]
pub struct CanonicalOptions {
    #[serde(rename = "uses_memory")]
    pub uses_memory: bool,
    #[serde(rename = "uses_strings")]
    pub uses_strings: bool,
    #[serde(rename = "uses_realloc")]
    pub uses_realloc: bool,
    #[serde(rename = "is_async")]
    pub is_async: bool,
    #[serde(rename = "uses_callback")]
    pub uses_callback: bool,
    #[serde(rename = "post_return")]
    pub post_return: Option<String>,
}

/// The raw json document.
#[derive(Deserialize, Debug)]
pub struct AbiJson {
    pub world: AbiWorld,
    pub imports: Vec<AbiImport>,
    pub exports: Vec<AbiExport>,
}

#[derive(Deserialize, Debug)]
pub struct AbiWorld {
    #[serde(default)]
    pub worlds: Vec<WorldDef>,
    #[serde(default)]
    pub interfaces: Vec<InterfaceDef>,
    #[serde(default)]
    pub types: Vec<TypeDef>,
    #[serde(default)]
    pub packages: Vec<PackageDef>,
}

#[derive(Deserialize, Debug)]
pub struct WorldDef {
    pub name: String,
    #[serde(default)]
    pub imports: BTreeMap<String, InterfaceRef>,
    #[serde(default)]
    pub exports: BTreeMap<String, InterfaceRef>,
    pub package: usize,
}

#[derive(Deserialize, Debug)]
pub struct InterfaceRef {
    pub interface: IdRef,
}

#[derive(Deserialize, Debug)]
pub struct IdRef {
    pub id: usize,
}

#[derive(Deserialize, Debug)]
pub struct InterfaceDef {
    pub name: String,
    #[serde(default)]
    pub package: Option<usize>,
    #[serde(default)]
    pub types: BTreeMap<String, usize>,
    #[serde(default)]
    pub functions: BTreeMap<String, FunctionDef>,
}

#[derive(Deserialize, Debug)]
pub struct FunctionDef {
    #[serde(default)]
    pub params: Vec<ParamDef>,
    pub result: Option<serde_json::Value>,
    pub kind: serde_json::Value,
}

#[derive(Deserialize, Debug)]
pub struct ParamDef {
    pub name: String,
    #[serde(rename = "type")]
    pub ty: serde_json::Value,
}

#[derive(Deserialize, Debug)]
pub struct TypeDef {
    #[serde(default)]
    pub name: Option<String>,
    pub kind: serde_json::Value,
    #[serde(default)]
    pub owner: Option<OwnerDef>,
}

#[derive(Deserialize, Debug)]
pub struct OwnerDef {
    pub interface: usize,
}

#[derive(Deserialize, Debug)]
pub struct PackageDef {
    pub name: String,
    #[serde(default)]
    pub interfaces: BTreeMap<String, usize>,
    #[serde(default)]
    pub worlds: BTreeMap<String, usize>,
}

#[derive(Deserialize, Debug)]
pub struct AbiImport {
    pub import_name: String,
    pub definition: serde_json::Value,
    #[serde(default)]
    pub lower_options: CanonicalOptions,
}

#[derive(Deserialize, Debug)]
pub struct AbiExport {
    pub implements: usize,
    #[serde(default)]
    pub functions: BTreeMap<String, ExportFunctionDef>,
}

#[derive(Deserialize, Debug)]
pub struct ExportFunctionDef {
    pub exported_name: String,
    #[serde(default)]
    pub options: CanonicalOptions,
    #[serde(default)]
    pub parameters: Vec<ParamDef>,
    #[serde(default)]
    pub result: Option<serde_json::Value>,
}

/// An index into [Abi::types].
pub type TypeId = usize;

/// A WIT type in the component's world. Named types carry their owner
/// interface; anonymous ones (function signatures, result/list element
/// types) carry none.
#[derive(Debug, Clone)]
pub struct Type {
    pub kind: TypeKind,
    pub owner: Option<usize>,
    pub name: Option<String>,
}

#[derive(Debug, Clone)]
pub enum TypeKind {
    Primitive(Primitive),
    /// A resource defined by its owner interface.
    Resource,
    /// An alias of a type owned by another interface entry: `use`d types
    /// and re-exports (`{"type": id}` in the json). `target` is the aliased
    /// type, `interface` the interface that owns it.
    Imported { interface: usize, target: TypeId },
    Enum(Vec<String>),
    Flags(Vec<String>),
    Tuple(Vec<TypeId>),
    Record(Vec<(String, TypeId)>),
    Variant(Vec<(String, Option<TypeId>)>),
    List(TypeId),
    Option(TypeId),
    Result { ok: Option<TypeId>, err: Option<TypeId> },
    Stream(Option<TypeId>),
    Future(Option<TypeId>),
    Handle { owned: bool, resource: TypeId },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Primitive {
    Bool,
    U8,
    U16,
    U32,
    U64,
    S8,
    S16,
    S32,
    S64,
    F32,
    F64,
    Char,
    String,
    ErrorContext,
}

impl Primitive {
    /// The component-model primitive valtype byte.
    pub fn code(self) -> u8 {
        match self {
            Primitive::Bool => 0x7f,
            Primitive::S8 => 0x7e,
            Primitive::U8 => 0x7d,
            Primitive::S16 => 0x7c,
            Primitive::U16 => 0x7b,
            Primitive::S32 => 0x7a,
            Primitive::U32 => 0x79,
            Primitive::S64 => 0x78,
            Primitive::U64 => 0x77,
            Primitive::F32 => 0x76,
            Primitive::F64 => 0x75,
            Primitive::Char => 0x74,
            Primitive::String => 0x73,
            Primitive::ErrorContext => 0x64,
        }
    }

    fn parse(name: &str) -> Option<Primitive> {
        Some(match name {
            "bool" => Primitive::Bool,
            "u8" => Primitive::U8,
            "u16" => Primitive::U16,
            "u32" => Primitive::U32,
            "u64" => Primitive::U64,
            "s8" => Primitive::S8,
            "s16" => Primitive::S16,
            "s32" => Primitive::S32,
            "s64" => Primitive::S64,
            "f32" => Primitive::F32,
            "f64" => Primitive::F64,
            "char" => Primitive::Char,
            "string" => Primitive::String,
            "error-context" => Primitive::ErrorContext,
            _ => return None,
        })
    }
}

/// One function of an interface, as the ABI sees it.
#[derive(Debug, Clone)]
pub struct AbiFunction {
    pub is_async: bool,
    pub parameters: Vec<(String, TypeId)>,
    pub result: Option<TypeId>,
}

/// An interface of the world, keyed by its full extern name
/// (`ns:pkg/name@version`), with the types and functions it exports in
/// declaration order.
#[derive(Debug, Clone)]
pub struct AbiInterface {
    pub full_name: String,
    pub exported_types: Vec<(String, TypeId)>,
    pub exported_functions: Vec<(String, AbiFunction)>,
}

/// How a `component.*` import of the core module resolves at link time.
#[derive(Debug, Clone)]
pub enum ImportResolution {
    /// `canon lower` of a function imported from an interface instance.
    InstanceFunction { interface: String, function: String },
    /// `canon resource.drop` of a resource type.
    ResourceDrop { resource: TypeId },
    /// A canon primitive over a type (`canon stream.new` etc.).
    PrimitiveType { primitive: PrimitiveKind, ty: TypeId },
    /// A canon primitive over an optional payload type.
    PrimitiveOptType { primitive: PrimitiveKind, ty: Option<TypeId> },
    /// A canon primitive with no payload (`canon waitable-set.new`,
    /// `canon subtask.drop`, ...).
    CanonPrimitive { primitive: PrimitiveKind },
    /// `canon context.get i32 <slot>`.
    ContextGet { slot: u32 },
    /// `canon context.set i32 <slot>`.
    ContextSet { slot: u32 },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PrimitiveKind {
    ResourceNew,
    StreamNew,
    StreamRead,
    StreamWrite,
    StreamDropReadable,
    StreamDropWritable,
    FutureNew,
    FutureRead,
    FutureWrite,
    FutureDropReadable,
    FutureDropWritable,
    /// `canon task.return` (the async callback return).
    TaskReturn,
    /// `canon subtask.cancel` (sync form, the Dart transform's shape).
    SubtaskCancel,
    /// `canon subtask.drop`.
    SubtaskDrop,
    /// `canon waitable-set.new`.
    WaitableSetNew,
    /// `canon waitable-set.drop`.
    WaitableSetDrop,
    /// `canon waitable.join`.
    WaitableJoin,
}

/// One import of the program module (`component.<import_name>`).
#[derive(Debug, Clone)]
pub struct ImportedFunction {
    pub import_name: String,
    pub lower_options: CanonicalOptions,
    pub resolution: ImportResolution,
    /// Whether the module still declares the import (dart2wasm's DCE may
    /// have removed it); only declared imports are wired.
    pub exists_in_program: bool,
}

/// One exported interface: the instance the component exports.
#[derive(Debug, Clone)]
pub struct ExportedInterface {
    pub interface: String,
    pub functions: Vec<ExportedFunction>,
}

#[derive(Debug, Clone)]
pub struct ExportedFunction {
    /// The WIT function name.
    pub name: String,
    /// The core export implementing it.
    pub exported_name: String,
    pub options: CanonicalOptions,
    pub function: AbiFunction,
}

/// The program ABI: everything the linker needs.
#[derive(Debug, Clone)]
pub struct Abi {
    pub types: Vec<Type>,
    pub interfaces: BTreeMap<String, AbiInterface>,
    /// The full extern name of every interface index of the world.
    pub interface_names: Vec<String>,
    pub imports: Vec<ImportedFunction>,
    pub exports: Vec<ExportedInterface>,
}

impl Abi {
    /// Reads the json for the world named [world].
    pub fn from_json(json: &AbiJson, world: &str) -> Result<Abi, String> {
        let world_index = json
            .world
            .worlds
            .iter()
            .position(|candidate| candidate.name == world)
            .ok_or_else(|| {
                format!(
                    "world {world:?} not in the ABI (has: {})",
                    json.world
                        .worlds
                        .iter()
                        .map(|w| w.name.as_str())
                        .collect::<Vec<_>>()
                        .join(", ")
                )
            })?;
        let mut reader = Reader {
            json,
            types: Vec::new(),
            // Every world type is materialized once; references share the
            // arena node (the Dart reader shares its type objects too, and
            // the linker dedups by identity).
            by_index: vec![None; json.world.types.len()],
            interfaces: BTreeMap::new(),
        };
        // Every interface is materialized with its full extern name,
        // `ns:pkg/name@version`, the form the component model uses.
        let full_name = |interface: usize| -> Result<String, String> {
            let def = &json.world.interfaces[interface];
            let package = def
                .package
                .and_then(|package| json.world.packages.get(package))
                .ok_or_else(|| format!("interface {interface} has no package"))?;
            let (name, version) = match package.name.split_once('@') {
                Some((name, version)) => (name, Some(version)),
                // A versionless WIT package (`wasmdart:tests` in
                // host/world.wit) keeps its versionless interface names;
                // the Dart reader does the same (`Package.parse`).
                None => (package.name.as_str(), None),
            };
            Ok(match version {
                Some(version) => format!("{name}/{}@{version}", def.name),
                None => format!("{name}/{}", def.name),
            })
        };
        let interface_names: Vec<String> = (0..json.world.interfaces.len())
            .map(|index| full_name(index))
            .collect::<Result<_, _>>()?;
        // Interfaces: declared types (resources, structural types and
        // `use` aliases) in order, then the functions.
        for (index, def) in json.world.interfaces.iter().enumerate() {
            let mut exported_types = Vec::new();
            for (name, raw) in &def.types {
                let id = reader.deserialize_type_index(*raw, Some(name), Some(index))?;
                exported_types.push((name.clone(), id));
            }
            let mut exported_functions = Vec::new();
            for (name, function) in &def.functions {
                let mut parameters = Vec::new();
                for param in &function.params {
                    let id = reader.deserialize_type(&param.ty, None, None)?;
                    parameters.push((param.name.clone(), id));
                }
                let result = match &function.result {
                    Some(raw) => Some(reader.deserialize_type(raw, None, None)?),
                    None => None,
                };
                let is_async = match &function.kind {
                    serde_json::Value::String(kind) => kind.starts_with("async-"),
                    serde_json::Value::Object(map) => map
                        .keys()
                        .next()
                        .is_some_and(|kind| kind.starts_with("async-")),
                    other => return Err(format!("function {name:?}: bad kind {other:?}")),
                };
                exported_functions.push((
                    name.clone(),
                    AbiFunction {
                        is_async,
                        parameters,
                        result,
                    },
                ));
            }
            reader.interfaces.insert(
                interface_names[index].clone(),
                AbiInterface {
                    full_name: interface_names[index].clone(),
                    exported_types,
                    exported_functions,
                },
            );
        }
        // The ABI's imports/exports must belong to [world]; a mismatch means
        // the json is not the one generated for it.
        let world_def = &json.world.worlds[world_index];
        let world_interfaces: Vec<usize> = world_def
            .imports
            .values()
            .chain(world_def.exports.values())
            .map(|reference| reference.interface.id)
            .collect();
        let mut imports = Vec::new();
        for import in &json.imports {
            let (kind, definition) = single_entry(&import.definition)?;
            let resolution = match kind {
                "Instance" => {
                    let interface = field(definition, "interface")?.as_u64().ok_or("bad interface")? as usize;
                    let function = field(definition, "function_name")?.as_str().ok_or("bad function_name")?.to_owned();
                    if !world_interfaces.contains(&interface) {
                        return Err(format!(
                            "import {:?} targets interface {interface}, which is not in world {world:?}",
                            import.import_name
                        ));
                    }
                    ImportResolution::InstanceFunction {
                        interface: full_name(interface)?,
                        function,
                    }
                }
                "ResourceDrop" => {
                    let resource_type = field(definition, "resource_type")?.as_u64().ok_or("bad resource_type")? as usize;
                    let resource = reader.deserialize_type_index(resource_type, None, None)?;
                    ImportResolution::ResourceDrop { resource }
                }
                "TaskReturn" => {
                    // The async callback return of `invoke-test`: a canon
                    // `task.return` with zero or one result type.
                    let results = definition
                        .get("result_list")
                        .and_then(|value| value.as_array())
                        .ok_or_else(|| format!("bad TaskReturn result_list in {definition:?}"))?;
                    let ty = match results.len() {
                        0 => None,
                        1 => Some(reader.deserialize_type(&results[0], None, None)?),
                        _ => return Err("TaskReturn with more than one result type".into()),
                    };
                    ImportResolution::PrimitiveOptType {
                        primitive: PrimitiveKind::TaskReturn,
                        ty,
                    }
                }
                other => return Err(format!("unsupported import definition {other:?}")),
            };
            imports.push(ImportedFunction {
                import_name: import.import_name.clone(),
                lower_options: import.lower_options.clone(),
                resolution,
                exists_in_program: false,
            });
        }
        let mut exports = Vec::new();
        for export in &json.exports {
            let interface = full_name(export.implements)?;
            if !world_def
                .exports
                .values()
                .any(|reference| reference.interface.id == export.implements)
            {
                return Err(format!(
                    "exported interface {interface:?} is not exported by world {world:?}"
                ));
            }
            let mut functions = Vec::new();
            for (name, function) in &export.functions {
                let mut parameters = Vec::new();
                for param in &function.parameters {
                    let id = reader.deserialize_type(&param.ty, None, None)?;
                    parameters.push((param.name.clone(), id));
                }
                let result = match &function.result {
                    Some(raw) => Some(reader.deserialize_type(raw, None, None)?),
                    None => None,
                };
                functions.push(ExportedFunction {
                    name: name.clone(),
                    exported_name: function.exported_name.clone(),
                    options: function.options.clone(),
                    function: AbiFunction {
                        is_async: function.options.is_async,
                        parameters,
                        result,
                    },
                });
            }
            exports.push(ExportedInterface { interface, functions });
        }
        Ok(Abi {
            types: reader.types,
            interfaces: reader.interfaces,
            interface_names,
            imports,
            exports,
        })
    }
}

fn field<'a>(value: &'a serde_json::Value, key: &str) -> Result<&'a serde_json::Value, String> {
    value
        .get(key)
        .ok_or_else(|| format!("missing field {key:?} in {value:?}"))
}

fn single_entry(value: &serde_json::Value) -> Result<(&str, &serde_json::Value), String> {
    value
        .as_object()
        .and_then(|map| {
            if map.len() != 1 {
                return None;
            }
            let (key, value) = map.into_iter().next()?;
            Some((key.as_str(), value))
        })
        .ok_or_else(|| format!("expected a single-entry object, got {value:?}"))
}

struct Reader<'a> {
    json: &'a AbiJson,
    types: Vec<Type>,
    by_index: Vec<Option<TypeId>>,
    interfaces: BTreeMap<String, AbiInterface>,
}

impl Reader<'_> {
    /// Materializes json type [index] (the world's `types` list) into the
    /// arena, or returns the arena id it already has.
    fn deserialize_type_index(
        &mut self,
        index: usize,
        name: Option<&str>,
        owner: Option<usize>,
    ) -> Result<TypeId, String> {
        if let Some(existing) = self.by_index[index] {
            return Ok(existing);
        }
        let raw = self
            .json
            .world
            .types
            .get(index)
            .ok_or_else(|| format!("type {index} out of range"))?;
        let id = self.deserialize_raw(raw, name, owner)?;
        self.by_index[index] = Some(id);
        Ok(id)
    }

    /// `_deserializeType`: a string is a primitive, a number a world type
    /// index, an object an inline definition.
    fn deserialize_type(
        &mut self,
        value: &serde_json::Value,
        name: Option<&str>,
        owner: Option<usize>,
    ) -> Result<TypeId, String> {
        match value {
            serde_json::Value::String(primitive) => {
                let primitive = Primitive::parse(primitive)
                    .ok_or_else(|| format!("unknown primitive type {primitive:?}"))?;
                Ok(self.push(
                    TypeKind::Primitive(primitive),
                    name.map(str::to_owned),
                    owner,
                ))
            }
            serde_json::Value::Number(number) => {
                let index = number
                    .as_u64()
                    .ok_or_else(|| format!("bad type id {number}"))? as usize;
                self.deserialize_type_index(index, name, owner)
            }
            serde_json::Value::Object(_) => {
                let raw: TypeDef = serde_json::from_value(value.clone())
                    .map_err(|error| format!("bad type definition: {error}"))?;
                self.deserialize_raw(&raw, name, owner)
            }
            other => Err(format!("bad type reference {other:?}")),
        }
    }

    fn deserialize_nullable_type(
        &mut self,
        value: Option<&serde_json::Value>,
    ) -> Result<Option<TypeId>, String> {
        match value {
            None | Some(serde_json::Value::Null) => Ok(None),
            Some(value) => Ok(Some(self.deserialize_type(value, None, None)?)),
        }
    }

    fn push(&mut self, kind: TypeKind, name: Option<String>, owner: Option<usize>) -> TypeId {
        self.types.push(Type { kind, owner, name });
        self.types.len() - 1
    }

    fn deserialize_raw(
        &mut self,
        raw: &TypeDef,
        name: Option<&str>,
        owner: Option<usize>,
    ) -> Result<TypeId, String> {
        // World types carry their own name and owner; inline ones take the
        // caller's.
        let raw_owner = raw.owner.as_ref().map(|owner| owner.interface);
        let name = raw.name.as_deref().or(name);
        let owner = raw_owner.or(owner);
        let (kind, definition) = match &raw.kind {
            serde_json::Value::String(kind) => (kind.as_str(), None),
            object @ serde_json::Value::Object(_) => {
                let (kind, definition) = single_entry(object)?;
                (kind, Some(definition))
            }
            other => return Err(format!("bad type kind {other:?}")),
        };
        // Kinds with an inline definition (everything but `resource`).
        let def = || definition.ok_or_else(|| format!("{kind:?} needs a definition"));
        match kind {
            "record" => {
                let fields = field(def()?, "fields")?
                    .as_array()
                    .ok_or("record fields must be a list")?;
                let mut parsed = Vec::new();
                for entry in fields {
                    let field_name = field(entry, "name")?.as_str().ok_or("field name")?.to_owned();
                    let ty = self.deserialize_type(field(entry, "type")?, None, None)?;
                    parsed.push((field_name, ty));
                }
                Ok(self.push(TypeKind::Record(parsed), name.map(str::to_owned), owner))
            }
            "resource" => Ok(self.push(TypeKind::Resource, name.map(str::to_owned), owner)),
            "handle" => {
                let (handle_kind, target) = single_entry(def()?)?;
                let resource = self.deserialize_type(target, None, None)?;
                let owned = match handle_kind {
                    "own" => true,
                    "borrow" => false,
                    other => return Err(format!("bad handle definition {other:?}")),
                };
                Ok(self.push(
                    TypeKind::Handle { owned, resource },
                    name.map(str::to_owned),
                    owner,
                ))
            }
            "flags" => {
                let flags = field(def()?, "flags")?
                    .as_array()
                    .ok_or("flags must be a list")?;
                let mut parsed = Vec::new();
                for flag in flags {
                    parsed.push(field(flag, "name")?.as_str().ok_or("flag name")?.to_owned());
                }
                Ok(self.push(TypeKind::Flags(parsed), name.map(str::to_owned), owner))
            }
            "tuple" => {
                let inner = field(def()?, "types")?
                    .as_array()
                    .ok_or("tuple types must be a list")?;
                let mut parsed = Vec::new();
                for ty in inner {
                    parsed.push(self.deserialize_type(ty, None, None)?);
                }
                Ok(self.push(TypeKind::Tuple(parsed), name.map(str::to_owned), owner))
            }
            "variant" => {
                let cases = field(def()?, "cases")?
                    .as_array()
                    .ok_or("variant cases must be a list")?;
                let mut parsed = Vec::new();
                for case in cases {
                    let case_name = field(case, "name")?.as_str().ok_or("case name")?.to_owned();
                    let ty = self.deserialize_nullable_type(case.get("type"))?;
                    parsed.push((case_name, ty));
                }
                Ok(self.push(TypeKind::Variant(parsed), name.map(str::to_owned), owner))
            }
            "enum" => {
                let cases = field(def()?, "cases")?
                    .as_array()
                    .ok_or("enum cases must be a list")?;
                let mut parsed = Vec::new();
                for case in cases {
                    parsed.push(field(case, "name")?.as_str().ok_or("case name")?.to_owned());
                }
                Ok(self.push(TypeKind::Enum(parsed), name.map(str::to_owned), owner))
            }
            "option" => {
                let inner = self.deserialize_type(def()?, None, None)?;
                Ok(self.push(TypeKind::Option(inner), name.map(str::to_owned), owner))
            }
            "result" => {
                let ok = self.deserialize_nullable_type(def()?.get("ok"))?;
                let err = self.deserialize_nullable_type(def()?.get("err"))?;
                Ok(self.push(TypeKind::Result { ok, err }, name.map(str::to_owned), owner))
            }
            "list" => {
                let inner = self.deserialize_type(def()?, None, None)?;
                Ok(self.push(TypeKind::List(inner), name.map(str::to_owned), owner))
            }
            "future" => {
                let inner = self.deserialize_nullable_type(Some(def()?))?;
                Ok(self.push(TypeKind::Future(inner), name.map(str::to_owned), owner))
            }
            "stream" => {
                let inner = self.deserialize_nullable_type(Some(def()?))?;
                Ok(self.push(TypeKind::Stream(inner), name.map(str::to_owned), owner))
            }
            "type" => {
                // An alias of another world type. When the aliased type is
                // owned by the same interface, the alias is the same type
                // under its local name; otherwise it is an import from the
                // owning interface.
                let target_index = def()?
                    .as_u64()
                    .ok_or_else(|| format!("bad alias target {definition:?}"))?
                    as usize;
                let target = self.deserialize_type_index(target_index, None, None)?;
                let target_owner = self.types[target].owner;
                // A primitive aliased under a name gets the name and owner
                // recorded (the Dart reader's `withOwner`).
                let interface = match target_owner {
                    Some(interface) => interface,
                    None => {
                        let TypeKind::Primitive(primitive) = self.types[target].kind else {
                            return Err(format!(
                                "alias target {target_index} has no owner and is not a primitive"
                            ));
                        };
                        return Ok(self.push(
                            TypeKind::Primitive(primitive),
                            name.map(str::to_owned),
                            owner,
                        ));
                    }
                };
                Ok(self.push(
                    TypeKind::Imported { interface, target },
                    name.map(str::to_owned),
                    owner,
                ))
            }
            other => Err(format!("unsupported type kind {other:?}")),
        }
    }
}

impl Abi {
    /// Appends an anonymous type to the arena (for the implicit
    /// interfaces' signatures).
    pub fn push_type(&mut self, kind: TypeKind) -> TypeId {
        self.types.push(Type { kind, owner: None, name: None });
        self.types.len() - 1
    }

    /// Appends a named type owned by an interface (an interface's own
    /// export).
    pub fn push_owned_type(&mut self, kind: TypeKind, interface: usize, name: &str) -> TypeId {
        self.types.push(Type {
            kind,
            owner: Some(interface),
            name: Some(name.to_owned()),
        });
        self.types.len() - 1
    }

    /// Appends a `use` of another interface's type.
    pub fn push_imported_type(&mut self, interface: usize, name: &str, target: TypeId) -> TypeId {
        self.types.push(Type {
            kind: TypeKind::Imported { interface, target },
            owner: Some(interface),
            name: Some(name.to_owned()),
        });
        self.types.len() - 1
    }

    /// Makes sure [full_name] has an interface index (and an entry),
    /// creating both for the implicit interfaces; returns the index.
    pub fn ensure_interface(&mut self, full_name: &str) -> usize {
        if let Some(index) = self.interface_names.iter().position(|name| name == full_name) {
            return index;
        }
        self.interface_names.push(full_name.to_owned());
        self.interfaces.insert(
            full_name.to_owned(),
            AbiInterface {
                full_name: full_name.to_owned(),
                exported_types: Vec::new(),
                exported_functions: Vec::new(),
            },
        );
        self.interface_names.len() - 1
    }
}
