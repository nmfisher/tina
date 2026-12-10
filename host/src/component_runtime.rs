//! A shell-owned component instance. The Dart caller owns the file selection,
//! interface names and lifecycle. The resource table owns the isolated Store.
use std::{
    fs,
    path::Path,
    sync::{Arc, Mutex},
};

use crate::{
    HostState,
    plugin_loader::{PluginBoundary, PluginId},
    tina_plugin::{TinaSessionBroker, plugin_engine},
};
use wasmtime::{
    Result,
    component::{Linker, Resource, ResourceType, Val},
};

struct Instance {
    boundary: PluginBoundary,
    id: PluginId,
}

impl Instance {
    fn open(filename: &str) -> Result<Self> {
        let path = Path::new(filename);
        wasmtime::ensure!(
            path.file_name() == Some(path.as_os_str())
                && !filename.contains('\\')
                && filename.ends_with(".component.wasm"),
            "expected an installed component filename"
        );
        // On macOS current_exe can name the installer's symlink on PATH.
        let path = std::env::current_exe()?.canonicalize()?.with_file_name(path);
        wasmtime::ensure!(
            fs::symlink_metadata(&path)?.is_file(),
            "expected a regular component file"
        );
        let mut boundary =
            PluginBoundary::new(plugin_engine()?, Arc::new(TinaSessionBroker::default()))?;
        let id = boundary.open_installed(&fs::read(path)?)?;
        Ok(Self { boundary, id })
    }
}

impl Drop for Instance {
    fn drop(&mut self) {
        let _ = self.boundary.retire(self.id);
    }
}

type Slot = Arc<Mutex<Instance>>;

// The app consumes the values returned by its component ABI. Preserve the
// result tag so a component failure cannot be mistaken for successful text.
fn json(value: Val) -> Result<serde_json::Value> {
    use serde_json::{Value, json};
    Ok(match value {
        Val::String(text) => Value::String(text),
        Val::Option(None) => json!({"none": true}),
        Val::Option(Some(value)) => json!({"some": json(*value)?}),
        Val::Record(fields) => Value::Object(
            fields
                .into_iter()
                .map(|(name, value)| Ok((name, json(value)?)))
                .collect::<Result<_>>()?,
        ),
        Val::Result(Ok(value)) => json!({"ok": value.map(|v| json(*v)).transpose()?}),
        Val::Result(Err(value)) => json!({"error": value.map(|v| json(*v)).transpose()?}),
        Val::Variant(tag, value) => json!({tag: value.map(|v| json(*v)).transpose()?}),
        other => wasmtime::bail!("unsupported component return value {other:?}"),
    })
}

pub fn add_to_linker(linker: &mut Linker<HostState>) -> Result<()> {
    let mut root = linker.root();
    let mut runtime = root.instance("tina:component-runtime/runtime@0.1.0")?;
    runtime.resource(
        "instance",
        ResourceType::host::<Slot>(),
        |mut store, rep| {
            store
                .data_mut()
                .table
                .delete(Resource::<Slot>::new_own(rep))?;
            Ok(())
        },
    )?;
    runtime.func_wrap_concurrent("open", |store, (filename,): (String,)| {
        Box::pin(async move {
            let result = tokio::task::spawn_blocking(move || Instance::open(&filename)).await?;
            Ok((match result {
                Ok(instance) => {
                    Ok(store.with(|mut s| s.get().table.push(Arc::new(Mutex::new(instance))))?)
                }
                Err(error) => Err(format!("{error:#}")),
            },))
        })
    })?;
    runtime.func_wrap_concurrent(
        "invoke",
        |store,
         (target, interface, function, args): (
            Resource<Slot>,
            String,
            String,
            Vec<Option<String>>,
        )| {
            Box::pin(async move {
                let instance = store.with(|mut s| s.get().table.get(&target).cloned())?;
                let result = tokio::task::spawn_blocking(move || -> Result<String> {
                    let mut slot = instance
                        .lock()
                        .map_err(|_| wasmtime::Error::msg("component lock poisoned"))?;
                    let id = slot.id;
                    Ok(json(
                        slot.boundary
                            .invoke_export(id, &interface, &function, args)?,
                    )?
                    .to_string())
                })
                .await?;
                Ok((result.map_err(|e| format!("{e:#}")),))
            })
        },
    )?;
    Ok(())
}
