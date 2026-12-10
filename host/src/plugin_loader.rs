//! Narrow v0.1.0 component loader used by the plugin boundary proof.
//!
//! Every plugin owns a Store. Only host-created proxy resources live in that
//! Store; service calls carry scalar data through a trusted host broker. Every
//! guest call runs under an epoch deadline (wall-clock CPU budget) and a
//! Store limiter (linear-memory, table, and instance-count budget), and a
//! trapped or killed call retires its Store before the error escapes. There
//! is still no nested same-Store reentry and no fuel accounting, so it is
//! not yet a full production untrusted-code sandbox.
use std::{
    collections::{BTreeMap, HashMap},
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    thread::JoinHandle,
    time::Duration,
};

use wasmtime::component::types::{ComponentFunc, Type};
use wasmtime::{
    Config, Engine, Store, StoreLimits, StoreLimitsBuilder,
    component::{
        Component, Func, Linker, Resource, ResourceAny, ResourceType, Val, types::ComponentItem,
    },
};
use wasmtime::{Result, error::Context as _};
use wasmtime_wasi::{ResourceTable, WasiCtx, WasiCtxBuilder, WasiCtxView, WasiView, p3};

const ABI_SECTION: &[u8] = b"tina.embedder-abi";
pub const EMBEDDER_ABI_VERSION: u32 = 1;
pub const PLUGIN_WORLD_VERSION: &str = "tina:plugin-probe/plugin@0.1.0";
const ABI_VERSION: u32 = EMBEDDER_ABI_VERSION;
const SERVICE_TYPES: &str = "tina:plugin-probe/service-types@0.1.0";
const ENGINE_SERVICE: &str = "tina:plugin-probe/engine-service@0.1.0";
const PLUGIN_INTERFACE: &str = PLUGIN_WORLD_VERSION;

static NEXT_LOADER_ID: AtomicU64 = AtomicU64::new(1);

/// Opaque loader identity, not an authorization token. The boundary compares
/// all three fields before looking up any Store-owned Wasmtime handle.
#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
pub struct PluginId {
    loader: u64,
    slot: u64,
    generation: u64,
}

#[derive(Clone, Copy, Debug)]
pub struct ServiceCaller {
    plugin: PluginId,
    call: u64,
}

impl ServiceCaller {
    pub fn plugin(&self) -> PluginId {
        self.plugin
    }
    pub fn call_number(&self) -> u64 {
        self.call
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub enum ServiceCallError {
    Denied,
    Unavailable,
}

/// Immutable, host-captured call data. It is copied into the plugin Store for
/// one invocation and is never accepted from the plugin request itself.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct PluginCallFrame {
    pub session_id: String,
    pub model: String,
}

/// Trusted host service implementation. Caller identity, frame and call scope
/// are supplied by the loader, never taken from guest request fields.
pub trait PluginServiceBroker: Send + Sync + 'static {
    fn call(
        &self,
        caller: ServiceCaller,
        request: &str,
        frame: Option<&PluginCallFrame>,
    ) -> std::result::Result<String, ServiceCallError>;
}

/// Minimal broker for probes and benchmarks: echoes the request back with
/// the loader-issued call number. It grants nothing: the boundary's policy
/// still gates whether the guest may import and call the service at all.
pub struct EchoBroker;

impl PluginServiceBroker for EchoBroker {
    fn call(
        &self,
        caller: ServiceCaller,
        request: &str,
        _frame: Option<&PluginCallFrame>,
    ) -> std::result::Result<String, ServiceCallError> {
        Ok(format!("{request};call={}", caller.call_number()))
    }
}

/// Host policy. Interface admission and call authority are separate grants.
#[derive(Clone, Copy, Debug, Default)]
pub struct PluginPolicy {
    pub allow_engine_service_import: bool,
    pub allow_engine_service_call: bool,
}

#[derive(Clone, Debug)]
pub struct PluginTool {
    pub name: String,
    pub description: String,
    pub input_schema: String,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct PluginDescriptor {
    pub id: String,
    pub description: String,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub enum PluginFailure {
    Rejected(String),
    Failed(String),
    ServiceDenied,
    ServiceUnavailable,
}

/// Wall-clock default for one guest call. The issue sets no numeric budget;
/// this default only bounds runaway plugins and every value is overridable.
pub const DEFAULT_CALL_DEADLINE: Duration = Duration::from_secs(10);
/// Wall-clock default for instantiating a plugin Store (Dart runtime start).
/// Instantiation is host-initiated on an admitted artifact, so its budget is
/// generous and separate from the per-call budget.
pub const DEFAULT_INSTANTIATION_DEADLINE: Duration = Duration::from_secs(60);
/// Resolution of the engine-epoch ticker. Call deadlines round up to whole
/// ticks, so this is also the granularity of the kill latency.
pub const DEFAULT_EPOCH_TICK: Duration = Duration::from_millis(10);
/// Linear-memory budget per plugin Store. Dart heap objects live in the GC
/// heap (bounded by the epoch deadline, not by this cap); this limit covers
/// linear memories, which hold guest shadow stacks and typed-data buffers.
pub const DEFAULT_MEMORY_LIMIT_BYTES: usize = 256 * 1024 * 1024;
/// Table-entry budget per plugin Store.
pub const DEFAULT_TABLE_ELEMENTS: usize = 1_000_000;
/// Wall-clock default for the dispose drain: how long a graceful unload may
/// spend waiting for in-flight calls (and for the guest's `release-plugin`
/// callback) before the teardown is forced. Registry-driven, never GC.
pub const DEFAULT_DRAIN_DEADLINE: Duration = Duration::from_secs(5);

/// Execution/resource budgets applied to every plugin Store.
#[derive(Clone, Copy, Debug)]
pub struct PluginLimits {
    /// Wall-clock budget per `describe`/`run` guest call. Exceeding it traps
    /// the call and retires the Store.
    pub call_deadline: Duration,
    /// Wall-clock budget for instantiating a plugin Store (see
    /// `DEFAULT_INSTANTIATION_DEADLINE`).
    pub instantiation_deadline: Duration,
    /// Engine-epoch tick interval; deadline granularity and ticker load.
    pub epoch_tick: Duration,
    /// Linear-memory byte cap per Store (see `DEFAULT_MEMORY_LIMIT_BYTES`).
    pub memory_bytes: usize,
    /// Table-entry cap per Store.
    pub table_elements: usize,
    /// Wall-clock budget for the Draining phase of an unload: the host calls
    /// `release-plugin` at most this long before forcing the Store drop.
    pub drain_deadline: Duration,
}

impl Default for PluginLimits {
    fn default() -> Self {
        Self {
            call_deadline: DEFAULT_CALL_DEADLINE,
            instantiation_deadline: DEFAULT_INSTANTIATION_DEADLINE,
            epoch_tick: DEFAULT_EPOCH_TICK,
            memory_bytes: DEFAULT_MEMORY_LIMIT_BYTES,
            table_elements: DEFAULT_TABLE_ELEMENTS,
            drain_deadline: DEFAULT_DRAIN_DEADLINE,
        }
    }
}

impl PluginLimits {
    fn ticks_for(&self, deadline: Duration) -> u64 {
        let tick = self.epoch_tick.as_nanos().max(1);
        let ticks = u64::try_from(deadline.as_nanos().div_ceil(tick)).unwrap_or(u64::MAX);
        ticks.max(1)
    }

    fn call_ticks(&self) -> u64 {
        self.ticks_for(self.call_deadline)
    }

    fn instantiation_ticks(&self) -> u64 {
        self.ticks_for(self.instantiation_deadline)
    }

    fn drain_ticks(&self) -> u64 {
        self.ticks_for(self.drain_deadline)
    }
}

/// Wasmtime engine configuration for plugin boundary runtimes: the GC/
/// function-references/exceptions feature set the Dart toolchain needs, with
/// epoch interruption enabled so per-call deadlines can interrupt guests.
pub fn plugin_engine_config() -> Config {
    let mut config = Config::default();
    config.wasm_gc(true);
    config.wasm_function_references(true);
    config.wasm_exceptions(true);
    config.epoch_interruption(true);
    config
}

/// Drives `Engine::increment_epoch` on a background thread so per-call epoch
/// deadlines actually fire. Stopped and joined when dropped.
struct EpochTicker {
    stop: Arc<AtomicBool>,
    worker: Option<JoinHandle<()>>,
}

impl EpochTicker {
    fn spawn(engine: &Engine, tick: Duration) -> Result<Self> {
        let stop = Arc::new(AtomicBool::new(false));
        let engine = engine.clone();
        let flag = stop.clone();
        let worker = std::thread::Builder::new()
            .name("plugin-epoch-ticker".into())
            .spawn(move || {
                while !flag.load(Ordering::Relaxed) {
                    std::thread::sleep(tick);
                    engine.increment_epoch();
                }
            })
            .map_err(|error| wasmtime::Error::msg(format!("epoch ticker spawn failed: {error}")))?;
        Ok(Self {
            stop,
            worker: Some(worker),
        })
    }
}

impl Drop for EpochTicker {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

#[derive(Clone, Copy)]
struct Proxy {
    owner: PluginId,
}

/// `StoreLimits` delegate that counts the linear memories Wasmtime maps into
/// one Store (creation reaches the limiter as `memory_growing(0, ..)`), so
/// `PluginBoundary::stats` can report live "memories mapped" without GC or
/// Store introspection. Deletion is implicit: the Store drops with its
/// instance and the boundary subtracts the remembered count on retire.
struct CountingStoreLimits {
    inner: StoreLimits,
    memories_mapped: u64,
}

impl wasmtime::ResourceLimiter for CountingStoreLimits {
    fn memory_growing(
        &mut self,
        current: usize,
        desired: usize,
        maximum: Option<usize>,
    ) -> Result<bool> {
        let allowed = self.inner.memory_growing(current, desired, maximum)?;
        if allowed && current == 0 {
            self.memories_mapped += 1;
        }
        Ok(allowed)
    }

    fn memory_grow_failed(&mut self, error: wasmtime::Error) -> Result<()> {
        self.inner.memory_grow_failed(error)
    }

    fn table_growing(
        &mut self,
        current: usize,
        desired: usize,
        maximum: Option<usize>,
    ) -> Result<bool> {
        self.inner.table_growing(current, desired, maximum)
    }

    fn table_grow_failed(&mut self, error: wasmtime::Error) -> Result<()> {
        self.inner.table_grow_failed(error)
    }

    fn instances(&self) -> usize {
        self.inner.instances()
    }

    fn tables(&self) -> usize {
        self.inner.tables()
    }

    fn memories(&self) -> usize {
        self.inner.memories()
    }
}

/// Registry-driven teardown counters for the host debug/status surface.
/// These are live values: `load` raises them, `retire` lowers them, and no
/// GC finalizer is involved (there are none for wasm handles).
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct PluginStats {
    /// Plugin instances currently held by the boundary.
    pub instances_alive: usize,
    /// Linear memories mapped across those instances' Stores.
    pub memories_mapped: u64,
    /// Host callbacks registered into per-instance linkers (trace capture,
    /// service resource constructor, engine-service call: 3 per instance).
    pub callbacks_registered: u64,
    /// Times the guest `release-plugin` export has been invoked (exactly
    /// once per unload of an artifact that exports it).
    pub release_calls: u64,
    /// Unloads of legacy artifacts without a `release-plugin` export.
    pub legacy_unloads: u64,
}

/// Host functions registered per `load` into the fresh Linker.
const CALLBACKS_PER_INSTANCE: u64 = 3;

struct PluginStore {
    wasi: WasiCtx,
    table: ResourceTable,
    handle: PluginId,
    allow_call: bool,
    active_call: Option<u64>,
    active_frame: Option<PluginCallFrame>,
    next_call: u64,
    limits: CountingStoreLimits,
}

impl WasiView for PluginStore {
    fn ctx(&mut self) -> WasiCtxView<'_> {
        WasiCtxView {
            ctx: &mut self.wasi,
            table: &mut self.table,
        }
    }
}

struct ActivePlugin {
    handle: PluginId,
    store: Store<PluginStore>,
    run: Func,
    describe: Func,
    /// The optional `release-plugin` export. Present on artifacts built
    /// against the additive WIT change; absent on legacy artifacts, which
    /// then unload with a warning instead.
    release: Option<Func>,
    instance: wasmtime::component::Instance,
    /// The optional tool-provision exports (v0.2.0 evolution). Absent on
    /// artifacts that provide no tools.
    list_tools: Option<Func>,
    execute_tool: Option<Func>,
    proxy: ResourceAny,
    proxy_rep: u32,
}

/// Owns independent Wasmtime Stores. Public handles carry loader identity,
/// slot and checked generation; Wasmtime functions/resources never escape.
pub struct PluginBoundary {
    engine: Engine,
    /// The compiled-component cache (`--component-cache`), when the
    /// launcher passed one: artifacts compile per `load` otherwise.
    cache: Option<std::sync::Mutex<Option<crate::component_cache::ComponentCache>>>,
    broker: std::sync::Arc<dyn PluginServiceBroker>,
    loader_id: u64,
    next_slot: u64,
    next_generation: u64,
    free_slots: Vec<u64>,
    plugins: HashMap<u64, ActivePlugin>,
    limits: PluginLimits,
    /// Live host-callback registrations (see CALLBACKS_PER_INSTANCE).
    callbacks_registered: u64,
    /// Total `release-plugin` invocations across all retired instances.
    release_calls: u64,
    /// Unloads of artifacts without a `release-plugin` export (warnings).
    legacy_unloads: u64,
    #[allow(dead_code)] // dropped last so the ticker outlives all Stores
    ticker: EpochTicker,
}

impl PluginBoundary {
    pub fn new(engine: Engine, broker: std::sync::Arc<dyn PluginServiceBroker>) -> Result<Self> {
        Self::with_limits(engine, broker, PluginLimits::default())
    }

    pub fn with_limits(
        engine: Engine,
        broker: std::sync::Arc<dyn PluginServiceBroker>,
        limits: PluginLimits,
    ) -> Result<Self> {
        // The engine must have been built with `plugin_engine_config()` (or
        // otherwise enable epoch interruption); wasmtime 47 has no getter, so
        // the epoch-kill tests guard this contract instead of a runtime check.
        let ticker = EpochTicker::spawn(&engine, limits.epoch_tick)?;
        let loader_id = NEXT_LOADER_ID
            .try_update(Ordering::Relaxed, Ordering::Relaxed, |n| n.checked_add(1))
            .map_err(|_| wasmtime::Error::msg("plugin loader identity exhausted"))?;
        Ok(Self {
            engine,
            cache: None,
            broker,
            loader_id,
            next_slot: 1,
            next_generation: 1,
            free_slots: Vec::new(),
            plugins: HashMap::new(),
            limits,
            callbacks_registered: 0,
            release_calls: 0,
            legacy_unloads: 0,
            ticker,
        })
    }

    /// Arms the compiled-component cache (the runner wires the
    /// `--component-cache` flag here after construction).
    pub fn set_component_cache(&mut self, cache: crate::component_cache::ComponentCache) {
        self.cache = Some(std::sync::Mutex::new(Some(cache)));
    }

    fn cached(&self) -> Option<crate::component_cache::ComponentCache> {
        self.cache
            .as_ref()
            .and_then(|slot| slot.lock().ok())
            .and_then(|guard| guard.clone())
    }

    pub fn load(&mut self, bytes: &[u8], policy: PluginPolicy) -> Result<PluginId> {
        self.load_component(bytes, policy, false)
    }

    /// The application selects additional exported interfaces by name. The
    /// import boundary and per-store limits are the same as for user mounts.
    pub(crate) fn open_installed(&mut self, bytes: &[u8]) -> Result<PluginId> {
        self.load_component(bytes, PluginPolicy {
            allow_engine_service_import: true,
            allow_engine_service_call: false,
        }, true)
    }

    fn load_component(&mut self, bytes: &[u8], policy: PluginPolicy, installed: bool) -> Result<PluginId> {
        verify_embedder_abi(bytes)?;
        let component = match self.cached() {
            Some(cache) => cache
                .load(&self.engine, bytes, "plugin ")
                .context("compiling plugin component")?,
            None => {
                Component::new(&self.engine, bytes).context("compiling plugin component")?
            }
        };
        validate_probe_component(&self.engine, &component, policy, installed)?;
        let reuse_slot = self.free_slots.last().copied();
        let slot = reuse_slot.unwrap_or(self.next_slot);
        let next_slot = if reuse_slot.is_none() {
            Some(
                self.next_slot
                    .checked_add(1)
                    .ok_or_else(|| wasmtime::Error::msg("plugin slot id exhausted"))?,
            )
        } else {
            None
        };
        let generation = self.next_generation;
        let next_generation = generation
            .checked_add(1)
            .ok_or_else(|| wasmtime::Error::msg("plugin generation exhausted"))?;
        wasmtime::ensure!(
            !self.plugins.contains_key(&slot),
            "plugin slot unexpectedly occupied"
        );
        let handle = PluginId {
            loader: self.loader_id,
            slot,
            generation,
        };

        let mut linker = Linker::<PluginStore>::new(&self.engine);
        p3::add_to_linker::<PluginStore>(&mut linker)?;
        {
            let mut root = linker.root();
            let mut trace = root.instance("wasm:dart/trace@1.0.0")?;
            trace.func_wrap("capture-utf16", |_store, (_capacity,): (u32,)| {
                Ok((String::new(),))
            })?;
        }
        {
            let mut root = linker.root();
            let mut service_types = root.instance(SERVICE_TYPES)?;
            service_types.resource("service", ResourceType::host::<Proxy>(), |_store, _rep| {
                Ok(())
            })?;
        }
        {
            let broker = self.broker.clone();
            let mut root = linker.root();
            let mut service = root.instance(ENGINE_SERVICE)?;
            service.func_new("call", move |mut store, _ty, params, results| {
                wasmtime::ensure!(
                    params.len() == 2 && results.len() == 1,
                    "unexpected engine-service.call arity"
                );
                let Val::Resource(resource) = params[0].clone() else {
                    wasmtime::bail!("service argument is not a resource");
                };
                let Val::String(request) = &params[1] else {
                    wasmtime::bail!("request argument is not a string");
                };
                wasmtime::ensure!(
                    !resource.owned() && resource.ty() == ResourceType::host::<Proxy>(),
                    "wrong service proxy type/ownership"
                );
                let data = store.data();
                let call = data.active_call.ok_or_else(|| {
                    wasmtime::Error::msg("service call outside active plugin call")
                })?;
                let expected_owner = data.handle;
                let allowed = data.allow_call;
                let frame = data.active_frame.clone();
                // Converting a dynamic borrow to Resource<Proxy> clears its
                // Wasmtime borrow-table state exactly once.
                let typed: Resource<Proxy> = resource.try_into_resource(&mut store)?;
                wasmtime::ensure!(
                    !typed.owned(),
                    "service proxy borrow unexpectedly became owned"
                );
                let actual_owner = store.data().table.get(&typed)?.owner;
                wasmtime::ensure!(
                    actual_owner == expected_owner,
                    "service proxy belongs to another plugin"
                );
                let caller = ServiceCaller {
                    plugin: expected_owner,
                    call,
                };
                let response = if !allowed {
                    Err(ServiceCallError::Denied)
                } else {
                    broker.call(caller, request, frame.as_ref())
                };
                results[0] = match response {
                    Ok(value) => Val::Result(Ok(Some(Box::new(Val::String(value))))),
                    Err(ServiceCallError::Denied) => {
                        Val::Result(Err(Some(Box::new(Val::Variant("denied".into(), None)))))
                    }
                    Err(ServiceCallError::Unavailable) => Val::Result(Err(Some(Box::new(
                        Val::Variant("unavailable".into(), None),
                    )))),
                };
                Ok(())
            })?;
        }
        let pre = linker
            .instantiate_pre(&component)
            .context("pre-instantiation import type-check")?;
        let mut store = Store::new(
            &self.engine,
            PluginStore {
                wasi: WasiCtxBuilder::new().build(),
                table: ResourceTable::new(),
                handle,
                allow_call: policy.allow_engine_service_call,
                active_call: None,
                active_frame: None,
                next_call: 1,
                limits: CountingStoreLimits {
                    memories_mapped: 0,
                    inner: StoreLimitsBuilder::new()
                        .memory_size(self.limits.memory_bytes)
                        .table_elements(self.limits.table_elements)
                        .instances(8)
                        .memories(8)
                        .tables(16)
                        .trap_on_grow_failure(true)
                        .build(),
                },
            },
        );
        // The limiter must be installed before instantiation so compile-time
        // and instantiation-time growth is bounded too, not just guest calls.
        store.limiter(|data| &mut data.limits);
        // Epoch deadline starts at zero on a fresh Store, so without arming
        // it here the first ticker tick would trap instantiation itself.
        // Instantiation is guest execution; it runs under the same budget.
        store.set_epoch_deadline(self.limits.instantiation_ticks());
        let proxy = store.data_mut().table.push(Proxy { owner: handle })?;
        let proxy_rep = proxy.rep();
        let proxy = ResourceAny::try_from_resource(proxy, &mut store)?;
        let instance = pre
            .instantiate(&mut store)
            .context("instantiating plugin component")?;
        let export = component
            .get_export_index(None, PLUGIN_INTERFACE)
            .ok_or_else(|| wasmtime::Error::msg("missing plugin interface export"))?;
        let describe_index = instance
            .get_export_index(&mut store, Some(&export), "describe")
            .ok_or_else(|| wasmtime::Error::msg("missing describe export"))?;
        let run_index = instance
            .get_export_index(&mut store, Some(&export), "run")
            .ok_or_else(|| wasmtime::Error::msg("missing run export"))?;
        let release_index = instance.get_export_index(&mut store, Some(&export), "release-plugin");
        let list_tools_index =
            instance.get_export_index(&mut store, Some(&export), "list-tools");
        let execute_tool_index =
            instance.get_export_index(&mut store, Some(&export), "execute-tool");
        let describe = instance
            .get_func(&mut store, &describe_index)
            .ok_or_else(|| wasmtime::Error::msg("describe is not callable"))?;
        let run = instance
            .get_func(&mut store, &run_index)
            .ok_or_else(|| wasmtime::Error::msg("run is not callable"))?;
        let release = match release_index {
            Some(index) => instance.get_func(&mut store, &index),
            None => None,
        };
        let list_tools = match list_tools_index {
            Some(index) => instance.get_func(&mut store, &index),
            None => None,
        };
        let execute_tool = match execute_tool_index {
            Some(index) => instance.get_func(&mut store, &index),
            None => None,
        };
        if let Some(next_slot) = next_slot {
            self.next_slot = next_slot;
        }
        if reuse_slot.is_some() {
            self.free_slots.pop();
        }
        self.next_generation = next_generation;
        self.callbacks_registered = self
            .callbacks_registered
            .checked_add(CALLBACKS_PER_INSTANCE)
            .ok_or_else(|| wasmtime::Error::msg("callback counter exhausted"))?;
        self.plugins.insert(
            slot,
            ActivePlugin {
                handle,
                store,
                run,
                describe,
                instance,
                release,
                list_tools,
                execute_tool,
                proxy,
                proxy_rep,
            },
        );
        Ok(handle)
    }

    /// Invoke a synchronous export of an installed component without granting
    /// it host services. None supplies the existing per-instance service borrow.
    pub(crate) fn invoke_export(
        &mut self, handle: PluginId, interface: &str, name: &str, args: Vec<Option<String>>,
    ) -> Result<Val> {
        let ticks = self.limits.call_ticks();
        let plugin = self.active_mut(handle)?;
        let instance = plugin.instance;
        let store = &mut plugin.store;
        let interface = instance.get_export_index(&mut *store, None, interface)
            .ok_or_else(|| wasmtime::Error::msg(format!("missing interface {interface}")))?;
        let export = instance.get_export_index(&mut *store, Some(&interface), name)
            .and_then(|index| instance.get_func(&mut *store, &index))
            .ok_or_else(|| wasmtime::Error::msg(format!("missing function {name}")))?;
        let params: Vec<_> = args.into_iter().map(|arg| match arg {
            Some(text) => Val::String(text),
            None => Val::Resource(plugin.proxy.clone()),
        }).collect();
        store.set_epoch_deadline(ticks);
        let mut results = [Val::Bool(false)];
        export.call(store, &params, &mut results)?;
        let [result] = results;
        Ok(result)
    }

    /// The tools the plugin declares (its optional list-tools export).
    /// A legacy artifact (no export) declares none. Bounded by the
    /// call deadline like every guest call.
    pub fn list_tools(&mut self, handle: PluginId) -> Result<Vec<PluginTool>> {
        let ticks = self.limits.call_ticks();
        let call = {
            let plugin = self.active_mut(handle)?;
            let Some(list_tools) = plugin.list_tools.as_ref() else {
                return Ok(Vec::new());
            };
            plugin.store.set_epoch_deadline(ticks);
            let mut results = [Val::List(Vec::new())];
            list_tools
                .call(&mut plugin.store, &[], &mut results)
                .map(|()| results.into_iter().next())
        };
        let value = match call {
            Ok(Some(value)) => value,
            Ok(None) => wasmtime::bail!("plugin list-tools omitted its result"),
            Err(error) => {
                let _ = self.retire(handle);
                return Err(error.context("plugin list-tools trapped; Store retired"));
            }
        };
        let Val::List(items) = value else {
            wasmtime::bail!("plugin list-tools returned a non-list")
        };
        let tools = items
            .into_iter()
            .map(|item| {
                let Val::Record(fields) = item else {
                    wasmtime::bail!("tool entry is not a record")
                };
                let mut fields: BTreeMap<_, _> = fields.into_iter().collect();
                Ok(PluginTool {
                    name: take_string(&mut fields, "name")?,
                    description: take_string(&mut fields, "description")?,
                    input_schema: take_string(&mut fields, "input-schema")?,
                })
            })
            .collect::<Result<Vec<_>>>()?;
        Ok(tools)
    }

    /// Executes the plugin's tool [name] with JSON-encoded [args_json].
    /// Tool-level errors surface as Err(PluginFailure) content, never as
    /// store traps; a trap retires the Store like run().
    pub fn execute_tool(
        &mut self,
        handle: PluginId,
        name: &str,
        args_json: &str,
    ) -> Result<std::result::Result<String, PluginFailure>> {
        let ticks = self.limits.call_ticks();
        let plugin = self.active_mut(handle)?;
        wasmtime::ensure!(
            plugin.store.data().active_call.is_none(),
            "plugin call is already active"
        );
        let Some(execute_tool) = plugin.execute_tool.as_ref() else {
            wasmtime::bail!("the artifact declares no execute-tool export");
        };
        let call_number = plugin.store.data().next_call;
        plugin.store.data_mut().next_call = call_number
            .checked_add(1)
            .ok_or_else(|| wasmtime::Error::msg("plugin call id exhausted"))?;
        plugin.store.data_mut().active_call = Some(call_number);
        let params = [Val::String(name.to_owned()), Val::String(args_json.to_owned())];
        let mut results = [Val::Result(Ok(None))];
        plugin.store.set_epoch_deadline(ticks);
        let call_result = execute_tool.call(&mut plugin.store, &params, &mut results);
        plugin.store.data_mut().active_call = None;
        if let Err(error) = call_result {
            let _ = self.retire(handle);
            return Err(error).context("plugin execute-tool trapped; Store retired");
        }
        parse_run_result(
            results
                .into_iter()
                .next()
                .ok_or_else(|| wasmtime::Error::msg("execute-tool omitted its result"))?,
        )
    }

    pub fn describe(&mut self, handle: PluginId) -> Result<PluginDescriptor> {
        let ticks = self.limits.call_ticks();
        let call = {
            let plugin = self.active_mut(handle)?;
            // Wall-clock budget: the epoch ticker advances the engine epoch
            // while the guest runs; exceeding the deadline traps the call.
            plugin.store.set_epoch_deadline(ticks);
            let mut results = [Val::Record(Vec::new())];
            plugin
                .describe
                .call(&mut plugin.store, &[], &mut results)
                .map(|()| results.into_iter().next())
        };
        let value = match call {
            Ok(Some(value)) => value,
            Ok(None) => wasmtime::bail!("describe omitted its result"),
            Err(error) => {
                let _ = self.retire(handle);
                return Err(error).context("plugin describe trapped; Store retired");
            }
        };
        parse_descriptor(value)
    }

    pub fn run(
        &mut self,
        handle: PluginId,
        input: &str,
    ) -> Result<std::result::Result<String, PluginFailure>> {
        self.run_with_frame(handle, input, None)
    }

    /// Invoke with immutable host-owned call data that is visible only to
    /// broker operations during this call. It does not enter the request text.
    pub fn run_with_frame(
        &mut self,
        handle: PluginId,
        input: &str,
        frame: Option<PluginCallFrame>,
    ) -> Result<std::result::Result<String, PluginFailure>> {
        let ticks = self.limits.call_ticks();
        let plugin = self.active_mut(handle)?;
        wasmtime::ensure!(
            plugin.store.data().active_call.is_none(),
            "plugin call is already active"
        );
        let call = plugin.store.data().next_call;
        plugin.store.data_mut().next_call = call
            .checked_add(1)
            .ok_or_else(|| wasmtime::Error::msg("plugin call id exhausted"))?;
        plugin.store.data_mut().active_call = Some(call);
        plugin.store.data_mut().active_frame = frame;
        let params = [
            Val::Resource(plugin.proxy.clone()),
            Val::String(input.to_owned()),
        ];
        let mut results = [Val::Result(Ok(None))];
        // Wall-clock budget: see `describe`. A killed call surfaces here as a
        // trap and the Store is retired by the shared trap path below.
        plugin.store.set_epoch_deadline(ticks);
        let call_result = plugin.run.call(&mut plugin.store, &params, &mut results);
        plugin.store.data_mut().active_call = None;
        plugin.store.data_mut().active_frame = None;
        if let Err(error) = call_result {
            let _ = self.retire(handle);
            return Err(error).context("plugin run trapped; Store retired");
        }
        parse_run_result(
            results
                .into_iter()
                .next()
                .ok_or_else(|| wasmtime::Error::msg("run omitted its result"))?,
        )
    }

    /// Drops an instance: the single place a Store is released. When the
    /// artifact exports `release-plugin` and the Store is still enterable,
    /// the guest callback is invoked exactly once (this is the only drop
    /// path, and the instance is removed from the map first, so a repeat
    /// retire fails before reaching guest code) under the drain deadline.
    /// Artifacts without the export unload with a warning, and a Store an
    /// epoch kill already made un-enterable forces the drop with a warning:
    /// a killed guest forfeits its graceful release. Neither warning blocks
    /// the drop.
    pub fn retire(&mut self, handle: PluginId) -> Result<()> {
        let plugin = self.remove_active(handle)?;
        let ActivePlugin {
            mut store,
            release,
            proxy,
            proxy_rep,
            ..
        } = plugin;
        match &release {
            Some(release) => {
                // The drain budget bounds the guest's own teardown work.
                store.set_epoch_deadline(self.limits.drain_ticks());
                match release.call(&mut store, &[], &mut []) {
                    Ok(()) => {
                        self.release_calls = self.release_calls.saturating_add(1);
                    }
                    Err(error) => {
                        eprintln!(
                            "tina-wasm-host: plugin release-plugin trapped; forcing \
                             the drop (slot {} generation {}): {error}",
                            handle.slot, handle.generation
                        );
                    }
                }
            }
            None => {
                self.legacy_unloads = self.legacy_unloads.saturating_add(1);
                eprintln!(
                    "tina-wasm-host: plugin unload without release-plugin export \
                     (legacy artifact; slot {} generation {})",
                    handle.slot, handle.generation
                );
            }
        }
        let cleanup = match proxy.resource_drop(&mut store) {
            Ok(()) => store
                .data_mut()
                .table
                .delete(Resource::<Proxy>::new_own(proxy_rep))
                .map(|_| ())
                .map_err(Into::into),
            Err(error) => Err(error),
        };
        drop(store);
        self.free_slots.push(handle.slot);
        self.callbacks_registered = self
            .callbacks_registered
            .saturating_sub(CALLBACKS_PER_INSTANCE);
        cleanup
    }

    /// Live registry-driven teardown counters for the host debug/status
    /// surface (no GC finalizers exist for wasm handles).
    pub fn stats(&self) -> PluginStats {
        let memories_mapped = self
            .plugins
            .values()
            .map(|plugin| plugin.store.data().limits.memories_mapped)
            .sum();
        PluginStats {
            instances_alive: self.plugins.len(),
            memories_mapped,
            callbacks_registered: self.callbacks_registered,
            release_calls: self.release_calls,
            legacy_unloads: self.legacy_unloads,
        }
    }

    /// Retune the per-call wall-clock deadline (e.g. a short deadline for
    /// kill-latency measurement). Applies to calls made after this point.
    pub fn set_call_deadline(&mut self, deadline: Duration) {
        self.limits.call_deadline = deadline;
    }

    /// Whether the engine-service store gate is OPEN for [handle] (the
    /// `PluginPolicy.allow_engine_service_call` the runtime was built
    /// with). Debug/verification surface: the gate itself lives in the
    /// engine-service binding, this only reports it.
    #[cfg(test)]
    pub(crate) fn allow_call_of(&self, handle: PluginId) -> Result<bool> {
        let plugin = self.plugins.get(&handle.slot).ok_or_else(|| {
            wasmtime::Error::msg("plugin handle is not active")
        })?;
        Ok(plugin.store.data().allow_call)
    }

    fn active_mut(&mut self, handle: PluginId) -> Result<&mut ActivePlugin> {
        wasmtime::ensure!(
            handle.loader == self.loader_id,
            "plugin handle belongs to another loader"
        );
        let plugin = self
            .plugins
            .get_mut(&handle.slot)
            .ok_or_else(|| wasmtime::Error::msg("plugin is retired or absent"))?;
        wasmtime::ensure!(
            plugin.handle.generation == handle.generation,
            "stale plugin generation"
        );
        Ok(plugin)
    }

    fn remove_active(&mut self, handle: PluginId) -> Result<ActivePlugin> {
        wasmtime::ensure!(
            handle.loader == self.loader_id,
            "plugin handle belongs to another loader"
        );
        let plugin = self
            .plugins
            .get(&handle.slot)
            .ok_or_else(|| wasmtime::Error::msg("plugin is retired or absent"))?;
        wasmtime::ensure!(
            plugin.handle.generation == handle.generation,
            "stale plugin generation"
        );
        Ok(self.plugins.remove(&handle.slot).unwrap())
    }
}

fn parse_descriptor(value: Val) -> Result<PluginDescriptor> {
    let Val::Record(fields) = value else {
        wasmtime::bail!("describe returned a non-record")
    };
    let mut fields: BTreeMap<_, _> = fields.into_iter().collect();
    let id = take_string(&mut fields, "id")?;
    let description = take_string(&mut fields, "description")?;
    wasmtime::ensure!(fields.is_empty(), "describe returned unknown fields");
    Ok(PluginDescriptor { id, description })
}

fn take_string(fields: &mut BTreeMap<String, Val>, key: &str) -> Result<String> {
    match fields.remove(key) {
        Some(Val::String(value)) => Ok(value),
        _ => wasmtime::bail!("missing or non-string {key}"),
    }
}

fn parse_run_result(value: Val) -> Result<std::result::Result<String, PluginFailure>> {
    let Val::Result(result) = value else {
        wasmtime::bail!("run returned a non-result")
    };
    match result {
        Ok(Some(value)) => match *value {
            Val::String(value) => Ok(Ok(value)),
            _ => wasmtime::bail!("run success was not a string"),
        },
        Ok(None) => wasmtime::bail!("run result omitted success payload"),
        Err(Some(value)) => parse_plugin_failure(*value).map(Err),
        Err(None) => wasmtime::bail!("run result omitted error payload"),
    }
}

fn parse_plugin_failure(value: Val) -> Result<PluginFailure> {
    let Val::Variant(name, payload) = value else {
        wasmtime::bail!("plugin error was not a variant")
    };
    match (name.as_str(), payload) {
        ("rejected", Some(value)) => match *value {
            Val::String(s) => Ok(PluginFailure::Rejected(s)),
            _ => wasmtime::bail!("rejected payload was not a string"),
        },
        ("failed", Some(value)) => match *value {
            Val::String(s) => Ok(PluginFailure::Failed(s)),
            _ => wasmtime::bail!("failed payload was not a string"),
        },
        ("service", Some(value)) => match *value {
            Val::Variant(tag, None) if tag == "denied" => Ok(PluginFailure::ServiceDenied),
            Val::Variant(tag, None) if tag == "unavailable" => {
                Ok(PluginFailure::ServiceUnavailable)
            }
            _ => wasmtime::bail!("unknown service failure variant"),
        },
        _ => wasmtime::bail!("unknown plugin failure variant"),
    }
}

/// Validate the outer embedder stamp before passing bytes to Wasmtime.
pub fn verify_embedder_abi(bytes: &[u8]) -> Result<()> {
    const HEADER: &[u8] = b"\0asm\r\0\x01\0";
    wasmtime::ensure!(
        bytes.starts_with(HEADER),
        "invalid component header/version"
    );
    let mut offset = HEADER.len();
    let mut found: Option<&[u8]> = None;
    while offset < bytes.len() {
        let id = bytes[offset];
        offset += 1;
        let length = read_uleb(bytes, &mut offset)? as usize;
        let end = offset
            .checked_add(length)
            .filter(|end| *end <= bytes.len())
            .ok_or_else(|| wasmtime::Error::msg("section length exceeds file"))?;
        if id == 0 {
            let mut body = offset;
            let name_length = read_uleb(bytes, &mut body)? as usize;
            let name_end = body
                .checked_add(name_length)
                .filter(|name_end| *name_end <= end)
                .ok_or_else(|| wasmtime::Error::msg("custom section name exceeds section"))?;
            if &bytes[body..name_end] == ABI_SECTION {
                wasmtime::ensure!(found.is_none(), "duplicate tina.embedder-abi section");
                found = Some(&bytes[name_end..end]);
            }
        }
        offset = end;
    }
    let payload = found.ok_or_else(|| wasmtime::Error::msg("missing tina.embedder-abi section"))?;
    wasmtime::ensure!(
        payload.len() == 4,
        "tina.embedder-abi payload must be exactly four bytes"
    );
    let version = u32::from_le_bytes(payload.try_into().unwrap());
    wasmtime::ensure!(
        version == ABI_VERSION,
        "unsupported embedder ABI version {version}"
    );
    Ok(())
}

fn read_uleb(bytes: &[u8], offset: &mut usize) -> Result<u32> {
    let mut value = 0u32;
    let mut shift = 0;
    loop {
        let byte = *bytes
            .get(*offset)
            .ok_or_else(|| wasmtime::Error::msg("truncated section length"))?;
        *offset += 1;
        wasmtime::ensure!(
            shift <= 28 && !(shift == 28 && byte > 0x0f),
            "oversized section length"
        );
        value |= u32::from(byte & 0x7f) << shift;
        if byte & 0x80 == 0 {
            return Ok(value);
        }
        shift += 7;
    }
}

fn validate_probe_component(
    engine: &Engine,
    component: &Component,
    policy: PluginPolicy,
    installed: bool,
) -> Result<()> {
    use ComponentItem as Item;
    let ty = component.component_type();
    let imports: Vec<_> = ty.imports(engine).collect();
    let mut imported = BTreeMap::new();
    for (name, item) in imports {
        validate_import_name(name, policy)?;
        wasmtime::ensure!(!imported.contains_key(name), "duplicate import {name}");
        imported.insert(name.to_owned(), item);
    }
    wasmtime::ensure!(
        imported.contains_key(SERVICE_TYPES),
        "missing service-types import"
    );
    wasmtime::ensure!(
        imported.contains_key(ENGINE_SERVICE),
        "missing engine-service import"
    );
    wasmtime::ensure!(
        policy.allow_engine_service_import,
        "engine-service interface import denied by host policy"
    );

    let service_members = interface_members(engine, imported.get(SERVICE_TYPES).unwrap())?;
    exact_names(&service_members, &["service"], SERVICE_TYPES)?;
    let service_type = match service_members.get("service").unwrap() {
        Item::Resource(r) => *r,
        _ => wasmtime::bail!("service-types.service must be a resource"),
    };
    let engine_members = interface_members(engine, imported.get(ENGINE_SERVICE).unwrap())?;
    exact_names(
        &engine_members,
        &["call", "service", "service-error"],
        ENGINE_SERVICE,
    )?;
    let aliased_service = match engine_members.get("service").unwrap() {
        Item::Resource(r) => *r,
        _ => wasmtime::bail!("engine-service.service must be a resource"),
    };
    wasmtime::ensure!(
        aliased_service == service_type,
        "engine-service resource identity differs from service-types"
    );
    let service_error = require_service_error(engine_members.get("service-error").unwrap())?;
    let call = require_func(engine_members.get("call").unwrap(), "engine-service.call")?;
    validate_call_signature(&call, service_type, service_error.clone())?;

    if let Some(item) = imported.get("wasm:dart/trace@1.0.0") {
        let members = interface_members(engine, item)?;
        exact_names(&members, &["capture-utf16"], "wasm:dart/trace")?;
        require_func(members.get("capture-utf16").unwrap(), "trace.capture-utf16")?;
    }
    if let Some(item) = imported.get("wasi:random/insecure@0.3.0") {
        let members = interface_members(engine, item)?;
        allowed_names(
            &members,
            &["get-insecure-random-bytes", "get-insecure-random-u64"],
            "wasi:random/insecure",
        )?;
        for (name, member) in &members {
            require_func(member, name)?;
        }
    }
    if let Some(item) = imported.get("wasi:cli/types@0.3.0") {
        let members = interface_members(engine, item)?;
        allowed_names(&members, &["error-code"], "wasi:cli/types")?;
        if let Some(member) = members.get("error-code") {
            wasmtime::ensure!(
                matches!(member, Item::Type(Type::Enum(_))),
                "wasi:cli/types.error-code must be an enum"
            );
        }
    }
    if let Some(item) = imported.get("wasi:cli/stdout@0.3.0") {
        let members = interface_members(engine, item)?;
        allowed_names(&members, &["write-via-stream"], "wasi:cli/stdout")?;
        if let Some(member) = members.get("write-via-stream") {
            require_func(member, "wasi:cli/stdout.write-via-stream")?;
        }
    }

    let exports: Vec<_> = ty.exports(engine).collect();
    if !installed {
        validate_export_names(&exports.iter().map(|(name, _)| *name).collect::<Vec<_>>())?;
    }
    let (_, plugin) = exports.iter().find(|(name, _)| *name == PLUGIN_INTERFACE)
        .ok_or_else(|| wasmtime::Error::msg("missing plugin interface"))?;
    let mut plugin_members = interface_members(engine, plugin)?;
    if let Some(member) = plugin_members.remove("on-input") {
        validate_input_hook(&member)?;
        plugin_members.remove("input-action");
        plugin_members.remove("confirmation");
    }
    let release_member = plugin_members.remove("release-plugin");
    let list_tools_member = plugin_members.remove("list-tools");
    let execute_tool_member = plugin_members.remove("execute-tool");
    // The tool record type rides the interface when the tool pair is
    // present (list-tools' element type); strip it with the pair.
    let _tool_type_member = plugin_members.remove("tool");
    exact_names(
        &plugin_members,
        &["describe", "descriptor", "plugin-error", "run"],
        PLUGIN_INTERFACE,
    )?;
    if let Some(member) = &release_member {
        validate_release_signature(&require_func(member, "plugin.release-plugin")?)?;
    }
    // The tool pair is all-or-nothing: declaring tools without an
    // executor would strand invocations.
    match (&list_tools_member, &execute_tool_member) {
        (Some(list), Some(execute)) => {
            validate_list_tools_signature(
                &require_func(list, "plugin.list-tools")?,
            )?;
            validate_execute_tool_signature(
                &require_func(execute, "plugin.execute-tool")?,
                &match plugin_members.get("plugin-error") {
                    Some(ComponentItem::Type(t)) => t.clone(),
                    _ => wasmtime::bail!("plugin-error must be a type"),
                },
            )?;
        }
        (None, None) => {}
        _ => wasmtime::bail!(
            "plugin tool provision is all-or-nothing: list-tools and \
             execute-tool must be exported together"
        ),
    }
    validate_descriptor_type(plugin_members.get("descriptor").unwrap())?;
    validate_plugin_error(plugin_members.get("plugin-error").unwrap(), service_error)?;
    validate_run_signature(
        &require_func(plugin_members.get("run").unwrap(), "plugin.run")?,
        service_type,
        plugin_members.get("plugin-error").unwrap(),
    )?;
    validate_describe_signature(
        &require_func(plugin_members.get("describe").unwrap(), "plugin.describe")?,
        plugin_members.get("descriptor").unwrap(),
    )?;
    Ok(())
}

fn validate_import_name(name: &str, policy: PluginPolicy) -> Result<()> {
    match name {
        SERVICE_TYPES => Ok(()), // type identity only; grants no callable authority
        ENGINE_SERVICE if policy.allow_engine_service_import => Ok(()),
        ENGINE_SERVICE => wasmtime::bail!("engine-service interface import denied by host policy"),
        "wasm:dart/trace@1.0.0"
        | "wasi:random/insecure@0.3.0"
        | "wasi:cli/types@0.3.0"
        | "wasi:cli/stdout@0.3.0" => Ok(()),
        _ => wasmtime::bail!("unsupported component import {name}"),
    }
}

fn interface_members(
    engine: &Engine,
    item: &wasmtime::component::types::ComponentExtern<'_>,
) -> Result<BTreeMap<String, ComponentItem>> {
    let instance = match &item.ty {
        ComponentItem::ComponentInstance(instance) => instance,
        _ => wasmtime::bail!("component import/export must be an interface instance"),
    };
    Ok(instance
        .exports(engine)
        .map(|(name, item)| (name.to_owned(), item.ty))
        .collect())
}

fn exact_names(
    members: &BTreeMap<String, ComponentItem>,
    names: &[&str],
    where_: &str,
) -> Result<()> {
    let actual: Vec<_> = members.keys().map(String::as_str).collect();
    wasmtime::ensure!(
        actual.len() == names.len() && names.iter().all(|name| members.contains_key(*name)),
        "unsupported members in {where_}: {actual:?}"
    );
    Ok(())
}

fn allowed_names(
    members: &BTreeMap<String, ComponentItem>,
    names: &[&str],
    where_: &str,
) -> Result<()> {
    wasmtime::ensure!(
        members.keys().all(|name| names.contains(&name.as_str())),
        "unsupported member in {where_}"
    );
    Ok(())
}

fn validate_export_names(names: &[&str]) -> Result<()> {
    wasmtime::ensure!(
        names == [PLUGIN_INTERFACE],
        "unsupported plugin export set or world version"
    );
    Ok(())
}

fn require_func(item: &ComponentItem, name: &str) -> Result<ComponentFunc> {
    match item {
        ComponentItem::ComponentFunc(func) => Ok(func.clone()),
        _ => wasmtime::bail!("{name} must be a function"),
    }
}

fn validate_input_hook(member: &ComponentItem) -> Result<()> {
    let hook = require_func(member, "on-input")?;
    let results: Vec<_> = hook.results().collect();
    let [Type::Variant(action)] = results.as_slice() else {
        wasmtime::bail!("on-input must return input-action")
    };
    let cases: Vec<_> = action.cases().collect();
    wasmtime::ensure!(
        !hook.async_() && hook.params().eq([("text", Type::String)])
            && cases.len() == 4 && cases[0].name == "proceed" && cases[0].ty.is_none()
            && cases[1].name == "rewrite" && cases[1].ty == Some(Type::String)
            && cases[2].name == "cancel" && cases[2].ty == Some(Type::String)
            && cases[3].name == "confirm" && matches!(&cases[3].ty, Some(Type::Record(r))
                if r.fields().map(|f| (f.name, f.ty)).eq(
                    ["operation", "target", "reason", "if-denied"].map(|n| (n, Type::String)))),
        "unsupported plugin.on-input signature"
    );
    Ok(())
}

fn validate_call_signature(
    func: &ComponentFunc,
    service: ResourceType,
    service_error: Type,
) -> Result<()> {
    wasmtime::ensure!(
        func.params().count() == 2 && func.results().count() == 1,
        "wrong engine-service.call arity"
    );
    let params: Vec<_> = func.params().collect();
    wasmtime::ensure!(
        params[0].0 == "service" && params[0].1 == Type::Borrow(service),
        "wrong engine-service.call resource identity"
    );
    wasmtime::ensure!(
        params[1].0 == "request" && params[1].1 == Type::String,
        "wrong engine-service.call request type"
    );
    let results: Vec<_> = func.results().collect();
    wasmtime::ensure!(
        is_result(&results[0], Some(&Type::String), Some(&service_error)),
        "wrong engine-service.call result type"
    );
    wasmtime::ensure!(!func.async_(), "async engine-service.call is unsupported");
    Ok(())
}

fn require_service_error(item: &ComponentItem) -> Result<Type> {
    let ComponentItem::Type(Type::Variant(variant)) = item else {
        wasmtime::bail!("service-error must be a variant")
    };
    let cases: Vec<_> = variant.cases().collect();
    wasmtime::ensure!(
        cases.len() == 2
            && cases[0].name == "denied"
            && cases[0].ty.is_none()
            && cases[1].name == "unavailable"
            && cases[1].ty.is_none(),
        "unsupported service-error variant"
    );
    Ok(Type::Variant(variant.clone()))
}

fn validate_descriptor_type(item: &ComponentItem) -> Result<()> {
    let ComponentItem::Type(Type::Record(record)) = item else {
        wasmtime::bail!("descriptor must be a record")
    };
    let fields: Vec<_> = record.fields().collect();
    wasmtime::ensure!(
        fields.len() == 2
            && fields[0].name == "id"
            && fields[0].ty == Type::String
            && fields[1].name == "description"
            && fields[1].ty == Type::String,
        "unsupported descriptor record"
    );
    Ok(())
}

fn validate_plugin_error(item: &ComponentItem, expected_service_error: Type) -> Result<()> {
    let ComponentItem::Type(Type::Variant(variant)) = item else {
        wasmtime::bail!("plugin-error must be a variant")
    };
    let cases: Vec<_> = variant.cases().collect();
    wasmtime::ensure!(
        cases.len() == 3
            && cases[0].name == "rejected"
            && cases[0].ty == Some(Type::String)
            && cases[1].name == "failed"
            && cases[1].ty == Some(Type::String)
            && cases[2].name == "service",
        "unsupported plugin-error variant"
    );
    let Some(Type::Variant(service_error)) = &cases[2].ty else {
        wasmtime::bail!("plugin-error.service must be a service-error variant")
    };
    wasmtime::ensure!(
        Type::Variant(service_error.clone()) == expected_service_error,
        "plugin-error.service identity differs from imported service-error"
    );
    let service_cases: Vec<_> = service_error.cases().collect();
    wasmtime::ensure!(
        service_cases.len() == 2
            && service_cases[0].name == "denied"
            && service_cases[0].ty.is_none()
            && service_cases[1].name == "unavailable"
            && service_cases[1].ty.is_none(),
        "unsupported plugin-error.service cases"
    );
    Ok(())
}

fn validate_run_signature(
    func: &ComponentFunc,
    service: ResourceType,
    error_item: &ComponentItem,
) -> Result<()> {
    wasmtime::ensure!(
        func.params().count() == 2 && func.results().count() == 1,
        "wrong plugin.run arity"
    );
    let params: Vec<_> = func.params().collect();
    wasmtime::ensure!(
        params[0].0 == "service" && params[0].1 == Type::Borrow(service),
        "wrong plugin.run service identity"
    );
    wasmtime::ensure!(
        params[1].0 == "input" && params[1].1 == Type::String,
        "wrong plugin.run input type"
    );
    let ComponentItem::Type(error_type) = error_item else {
        wasmtime::bail!("plugin-error must be a type")
    };
    let results: Vec<_> = func.results().collect();
    wasmtime::ensure!(
        matches!(&results[0], Type::Result(result) if result.ok() == Some(Type::String) && result.err() == Some(error_type.clone())),
        "wrong plugin.run result type"
    );
    wasmtime::ensure!(
        !func.async_(),
        "async plugin.run is unsupported by probe loader"
    );
    Ok(())
}

fn validate_describe_signature(func: &ComponentFunc, descriptor: &ComponentItem) -> Result<()> {
    wasmtime::ensure!(
        func.params().count() == 0 && func.results().count() == 1,
        "wrong plugin.describe arity"
    );
    let ComponentItem::Type(expected) = descriptor else {
        wasmtime::bail!("descriptor must be a type")
    };
    let results: Vec<_> = func.results().collect();
    wasmtime::ensure!(results[0] == *expected, "wrong plugin.describe result type");
    wasmtime::ensure!(
        !func.async_(),
        "async plugin.describe is unsupported by probe loader"
    );
    Ok(())
}

/// `release-plugin: func();` — the additive lifecycle member. Optional
/// (legacy artifacts predate it and unload with a warning); when present it
/// takes nothing and returns nothing, and the host invokes it exactly once
/// while draining.
/// The record a tool declaration carries: (name, description, input-schema),
/// all strings — matched structurally so a schema drift fails admission,
/// not the first invocation.
fn validate_list_tools_signature(func: &ComponentFunc) -> Result<()> {
    wasmtime::ensure!(
        func.params().count() == 0 && func.results().count() == 1,
        "wrong plugin.list-tools arity"
    );
    wasmtime::ensure!(!func.async_(), "async plugin.list-tools is unsupported");
    let result = func.results().next().expect("one result checked above");
    let Type::List(list) = result else {
        wasmtime::bail!("plugin.list-tools must return a list");
    };
    let Type::Record(record) = list.ty() else {
        wasmtime::bail!("plugin.list-tools must return a list of records");
    };
    let fields: Vec<(String, Type)> = record
        .fields()
        .map(|field| (field.name.to_owned(), field.ty.clone()))
        .collect();
    let expected = ["name", "description", "input-schema"];
    wasmtime::ensure!(
        fields.len() == expected.len(),
        "plugin tool record must have (name, description, input-schema)"
    );
    for ((field_name, field_type), expected_name) in
        fields.iter().zip(expected.iter())
    {
        wasmtime::ensure!(
            field_name == expected_name,
            "plugin tool record field {field_name} != {expected_name}"
        );
        wasmtime::ensure!(
            matches!(field_type, Type::String),
            "plugin tool record field {field_name} must be a string"
        );
    }
    Ok(())
}

fn validate_execute_tool_signature(
    func: &ComponentFunc,
    plugin_error: &Type,
) -> Result<()> {
    wasmtime::ensure!(
        func.params().count() == 2 && func.results().count() == 1,
        "wrong plugin.execute-tool arity"
    );
    wasmtime::ensure!(
        !func.async_(),
        "async plugin.execute-tool is unsupported by probe loader"
    );
    for (name, ty) in func.params() {
        let is_string = matches!(ty, Type::String);
        wasmtime::ensure!(
            is_string,
            "plugin.execute-tool param {name} must be a string"
        );
    }
    let names: Vec<String> =
        func.params().map(|(name, _)| name.to_owned()).collect();
    wasmtime::ensure!(
        names == ["name", "args-json"],
        "plugin.execute-tool params must be (name, args-json)"
    );
    let result = func.results().next().expect("one result checked above");
    wasmtime::ensure!(
        is_result(&result, Some(&Type::String), Some(plugin_error)),
        "plugin.execute-tool must return result<string, plugin-error>"
    );
    Ok(())
}
fn validate_release_signature(func: &ComponentFunc) -> Result<()> {
    wasmtime::ensure!(
        func.params().count() == 0 && func.results().count() == 0,
        "wrong plugin.release-plugin arity"
    );
    wasmtime::ensure!(
        !func.async_(),
        "async plugin.release-plugin is unsupported by probe loader"
    );
    Ok(())
}

fn is_result(value: &Type, ok: Option<&Type>, err: Option<&Type>) -> bool {
    matches!(value, Type::Result(result) if result.ok().as_ref() == ok && result.err().as_ref() == err)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    };

    fn custom_section(payload: &[u8]) -> Vec<u8> {
        let mut body = vec![ABI_SECTION.len() as u8];
        body.extend_from_slice(ABI_SECTION);
        body.extend_from_slice(payload);
        let mut section = vec![0, body.len() as u8];
        section.extend(body);
        section
    }

    #[test]
    fn embedder_stamp_is_exact_and_fail_closed() {
        let header = b"\0asm\r\0\x01\0";
        let mut valid = header.to_vec();
        valid.extend(custom_section(&EMBEDDER_ABI_VERSION.to_le_bytes()));
        assert!(verify_embedder_abi(&valid).is_ok());
        assert!(verify_embedder_abi(header).is_err());
        let mut duplicate = valid.clone();
        duplicate.extend(custom_section(&EMBEDDER_ABI_VERSION.to_le_bytes()));
        assert!(verify_embedder_abi(&duplicate).is_err());
        let mut malformed = header.to_vec();
        malformed.extend(custom_section(&[1, 0, 0]));
        assert!(verify_embedder_abi(&malformed).is_err());
        let mut mismatch = header.to_vec();
        mismatch.extend(custom_section(&2u32.to_le_bytes()));
        assert!(verify_embedder_abi(&mismatch).is_err());
        assert!(
            verify_embedder_abi(&[header.as_slice(), &[0, 0xff, 0xff, 0xff, 0xff, 0x10]].concat())
                .is_err()
        );
        assert!(verify_embedder_abi(&[header.as_slice(), &[0, 0x80]].concat()).is_err());
    }

    #[test]
    fn import_policy_is_exact_and_separate_from_operation_grant() {
        let allow = PluginPolicy {
            allow_engine_service_import: true,
            allow_engine_service_call: false,
        };
        assert!(validate_import_name(SERVICE_TYPES, allow).is_ok());
        assert!(validate_import_name(ENGINE_SERVICE, allow).is_ok());
        assert!(validate_import_name(ENGINE_SERVICE, PluginPolicy::default()).is_err());
        assert!(validate_import_name("tina:plugin-probe/engine-service@0.2.0", allow).is_err());
        assert!(validate_import_name("wasi:filesystem/types@0.3.0", allow).is_err());
        assert!(validate_export_names(&["tina:plugin-probe/plugin@0.2.0"]).is_err());
        assert!(validate_export_names(&[]).is_err());
    }

    #[test]
    fn abi_refusal_precedes_component_parsing() -> Result<()> {
        let mut malformed = b"\0asm\r\0\x01\0".to_vec();
        malformed.extend(custom_section(&2u32.to_le_bytes()));
        let mut boundary = PluginBoundary::new(engine()?, Arc::new(CounterBroker::default()))?;
        let error = boundary.load(&malformed, allow_call()).unwrap_err();
        assert!(
            error
                .to_string()
                .contains("unsupported embedder ABI version 2"),
            "{error}"
        );
        assert!(boundary.plugins.is_empty());
        Ok(())
    }

    #[derive(Default)]
    struct CounterBroker {
        value: Mutex<i32>,
        calls: AtomicUsize,
        callers: Mutex<Vec<PluginId>>,
    }

    impl PluginServiceBroker for CounterBroker {
        fn call(
            &self,
            caller: ServiceCaller,
            request: &str,
            _frame: Option<&PluginCallFrame>,
        ) -> std::result::Result<String, ServiceCallError> {
            assert!(caller.call_number() > 0);
            self.calls.fetch_add(1, Ordering::SeqCst);
            self.callers.lock().unwrap().push(caller.plugin());
            let (operation, run) = request.split_once(";run=").unwrap_or((request, ""));
            let Some(delta) = operation
                .strip_prefix("add:")
                .and_then(|s| s.parse::<i32>().ok())
            else {
                return Err(ServiceCallError::Denied);
            };
            let mut value = self.value.lock().unwrap();
            *value += delta;
            Ok(format!("counter={};plugin-run={run}", *value))
        }
    }

    fn engine() -> Result<Engine> {
        // Same configuration production uses, so boundary tests exercise the
        // epoch-deadline path on every guest call.
        Engine::new(&plugin_engine_config())
    }

    fn allow_call() -> PluginPolicy {
        PluginPolicy {
            allow_engine_service_import: true,
            allow_engine_service_call: true,
        }
    }

    fn expect_actual_component_schema_rejection(bytes: &[u8], expected: &str) -> Result<()> {
        verify_embedder_abi(bytes)?;
        let engine = engine()?;
        let component =
            Component::new(&engine, bytes).context("negative fixture must be a valid component")?;
        let error = validate_probe_component(&engine, &component, allow_call(), false).unwrap_err();
        assert!(
            error.to_string().contains(expected),
            "expected {expected:?}, got {error}"
        );
        Ok(())
    }

    #[test]
    fn actual_dart_component_admission_rejects_versions_members_and_schemas() -> Result<()> {
        expect_actual_component_schema_rejection(
            include_bytes!(
                "../testdata/plugin_probe/admission-fixtures/wrong-engine-service-version.component.wasm"
            ),
            "unsupported component import tina:plugin-probe/engine-service@0.2.0",
        )?;
        expect_actual_component_schema_rejection(
            include_bytes!(
                "../testdata/plugin_probe/admission-fixtures/wrong-engine-service-member.component.wasm"
            ),
            "unsupported members in tina:plugin-probe/engine-service",
        )?;
        expect_actual_component_schema_rejection(
            include_bytes!(
                "../testdata/plugin_probe/admission-fixtures/wrong-plugin-export-version.component.wasm"
            ),
            "unsupported plugin export set or world version",
        )?;
        expect_actual_component_schema_rejection(
            include_bytes!(
                "../testdata/plugin_probe/admission-fixtures/wrong-run-param.component.wasm"
            ),
            "wrong plugin.run input type",
        )?;
        expect_actual_component_schema_rejection(
            include_bytes!(
                "../testdata/plugin_probe/admission-fixtures/wrong-descriptor-field.component.wasm"
            ),
            "unsupported descriptor record",
        )?;
        expect_actual_component_schema_rejection(
            include_bytes!(
                "../testdata/plugin_probe/admission-fixtures/wrong-run-resource-ownership.component.wasm"
            ),
            "wrong plugin.run service identity",
        )?;
        Ok(())
    }

    #[test]
    fn import_admission_precedes_guest_initialization() -> Result<()> {
        let bytes =
            include_bytes!("../testdata/plugin_probe/admission-fixtures/init-trap.component.wasm");
        let broker = Arc::new(CounterBroker::default());
        let mut boundary = PluginBoundary::new(engine()?, broker.clone())?;
        let denied = boundary.load(bytes, PluginPolicy::default()).unwrap_err();
        assert!(
            denied
                .to_string()
                .contains("engine-service interface import denied by host policy"),
            "{denied}"
        );
        assert!(boundary.plugins.is_empty());
        assert_eq!(boundary.next_slot, 1);
        assert_eq!(boundary.next_generation, 1);
        assert_eq!(broker.calls.load(Ordering::SeqCst), 0);
        let allowed = boundary.load(bytes, allow_call()).unwrap_err();
        let detail = format!("{allowed:#}");
        assert!(
            detail.contains("instantiating plugin component"),
            "allowed fixture should reach trapping core start: {detail}"
        );
        assert!(
            detail.to_lowercase().contains("unreachable"),
            "allowed fixture must fail specifically in its unreachable start: {detail}"
        );
        assert!(
            !detail.contains("unsupported component import"),
            "admission should pass before start trap: {detail}"
        );
        assert!(boundary.plugins.is_empty());
        assert_eq!(boundary.next_slot, 1);
        assert_eq!(boundary.next_generation, 1);
        assert_eq!(broker.calls.load(Ordering::SeqCst), 0);
        Ok(())
    }

    #[test]
    fn real_dart_component_admission_capability_slots_and_reload() -> Result<()> {
        let bytes = include_bytes!("../testdata/plugin_probe/plugin.component.wasm");
        let broker = Arc::new(CounterBroker {
            value: Mutex::new(100),
            calls: AtomicUsize::new(0),
            callers: Mutex::new(Vec::new()),
        });
        let mut boundary = PluginBoundary::new(engine()?, broker.clone())?;

        // Interface admission is checked before Store creation/instantiation.
        assert!(boundary.load(bytes, PluginPolicy::default()).is_err());
        assert_eq!(broker.calls.load(Ordering::SeqCst), 0);
        assert!(boundary.plugins.is_empty());

        let first = boundary.load(bytes, allow_call())?;
        let second = boundary.load(bytes, allow_call())?;
        let denied_call = boundary.load(
            bytes,
            PluginPolicy {
                allow_engine_service_import: true,
                allow_engine_service_call: false,
            },
        )?;
        assert_ne!(first.slot, second.slot);
        assert_ne!(second.slot, denied_call.slot);
        let desc = boundary.describe(first)?;
        assert_eq!(desc.id, "example/stateful-echo");
        assert_eq!(
            boundary.run(first, "add:5")?,
            Ok("counter=105;plugin-run=1".into())
        );
        assert_eq!(
            boundary.run(first, "add:0")?,
            Ok("counter=105;plugin-run=2".into())
        );
        assert_eq!(
            boundary.run(second, "add:0")?,
            Ok("counter=105;plugin-run=1".into())
        );
        let callers = broker.callers.lock().unwrap().clone();
        assert_eq!(
            callers,
            vec![first, first, second],
            "broker must see host-issued per-plugin identity"
        );

        let calls_before_denied = broker.calls.load(Ordering::SeqCst);
        assert_eq!(
            boundary.run(denied_call, "add:20")?,
            Err(PluginFailure::ServiceDenied)
        );
        assert_eq!(
            broker.calls.load(Ordering::SeqCst),
            calls_before_denied,
            "operation grant refusal must not reach broker"
        );

        // A separate request is denied by the trusted broker and does not
        // mutate its state even when the generic call interface is granted.
        assert_eq!(
            boundary.run(first, "secret:99")?,
            Err(PluginFailure::ServiceDenied)
        );
        assert_eq!(*broker.value.lock().unwrap(), 105);

        // Loader identity and globally unique generations reject cross-loader
        // and cross-slot forged combinations before invoking Wasmtime.
        let mut other = PluginBoundary::new(engine()?, broker.clone())?;
        let other_id = other.load(bytes, allow_call())?;
        assert!(other.describe(first).is_err());
        let mixed = PluginId {
            loader: first.loader,
            slot: second.slot,
            generation: first.generation,
        };
        let calls_before_stale = broker.calls.load(Ordering::SeqCst);
        assert!(boundary.run(mixed, "add:999").is_err());
        assert_eq!(broker.calls.load(Ordering::SeqCst), calls_before_stale);

        boundary.retire(first)?;
        assert!(boundary.describe(first).is_err());
        assert_eq!(boundary.describe(second)?.id, "example/stateful-echo");
        assert_eq!(
            boundary.run(second, "add:0")?,
            Ok("counter=105;plugin-run=2".into())
        );
        assert_eq!(
            boundary.run(denied_call, "add:1")?,
            Err(PluginFailure::ServiceDenied)
        );
        boundary.retire(denied_call)?;
        boundary.retire(second)?;
        let reloaded = boundary.load(bytes, allow_call())?;
        assert_eq!(reloaded.slot, second.slot, "retired slots should be reused");
        assert!(reloaded.generation > denied_call.generation);
        assert!(boundary.run(first, "add:1000").is_err());
        assert!(boundary.run(second, "add:1000").is_err());
        assert_eq!(
            boundary.run(reloaded, "add:1")?,
            Ok("counter=106;plugin-run=1".into())
        );
        boundary.retire(reloaded)?;
        other.retire(other_id)?;
        assert_eq!(*broker.value.lock().unwrap(), 106);
        Ok(())
    }

    #[test]
    fn generation_exhaustion_fails_before_slot_reservation() -> Result<()> {
        let bytes = include_bytes!("../testdata/plugin_probe/plugin.component.wasm");
        let broker = Arc::new(CounterBroker::default());
        let mut boundary = PluginBoundary::new(engine()?, broker)?;
        boundary.next_generation = u64::MAX;
        assert!(boundary.load(bytes, allow_call()).is_err());
        assert_eq!(boundary.next_slot, 1);
        assert!(boundary.plugins.is_empty());
        Ok(())
    }

    #[test]
    fn retirement_cleanup_failure_still_revokes_and_recycles_slot() -> Result<()> {
        let bytes = include_bytes!("../testdata/plugin_probe/plugin.component.wasm");
        let broker = Arc::new(CounterBroker {
            value: Mutex::new(10),
            calls: AtomicUsize::new(0),
            callers: Mutex::new(Vec::new()),
        });
        let mut boundary = PluginBoundary::new(engine()?, broker.clone())?;
        let broken = boundary.load(bytes, allow_call())?;
        let survivor = boundary.load(bytes, allow_call())?;
        let proxy_rep = boundary.plugins.get(&broken.slot).unwrap().proxy_rep;
        // Inject a table-cleanup failure after Wasmtime's dynamic resource is
        // revoked; this models a partially corrupted Store during retirement.
        let _removed = boundary
            .plugins
            .get_mut(&broken.slot)
            .unwrap()
            .store
            .data_mut()
            .table
            .delete(Resource::<Proxy>::new_own(proxy_rep))?;
        assert!(boundary.retire(broken).is_err());
        assert!(boundary.run(broken, "add:100").is_err());
        assert_eq!(
            boundary.run(survivor, "add:0")?,
            Ok("counter=10;plugin-run=1".into())
        );
        let replacement = boundary.load(bytes, allow_call())?;
        assert_eq!(replacement.slot, broken.slot);
        assert!(replacement.generation > broken.generation);
        assert!(boundary.run(broken, "add:1000").is_err());
        assert_eq!(
            boundary.run(replacement, "add:1")?,
            Ok("counter=11;plugin-run=1".into())
        );
        boundary.retire(survivor)?;
        boundary.retire(replacement)?;
        assert_eq!(broker.calls.load(Ordering::SeqCst), 2);
        Ok(())
    }

    /// Native-side counterpart: `pkg/wasm_components/test/entity_decode_parity_test.dart`
    /// asserts the same vectors against the shared pure-Dart implementation.
    const ENTITY_DECODE_PARITY_VECTORS: &[(&str, &str)] = &[
        ("a&amp;b", "a&b"),
        ("&lt;div&gt;", "<div>"),
        ("&quot;hi&quot;", "\"hi\""),
        ("&apos;it&apos;s", "'it's"),
        ("caf\u{e9}&nbsp;x", "caf\u{e9}\u{a0}x"),
        ("&#65;&#x42;&#x43;", "ABC"),
        ("&unknown; stays", "&unknown; stays"),
        ("bare &amp tail", "bare &amp tail"),
        ("double &amp;amp;", "double &amp;"),
        ("", ""),
        ("plain text", "plain text"),
        ("&#x110000; bad", "&#x110000; bad"),
        ("a&b", "a&b"),
    ];

    #[test]
    fn entity_decode_component_matches_native_parity_vectors() -> Result<()> {
        let mut boundary = PluginBoundary::new(engine()?, Arc::new(EchoBroker))?;
        // The generated glue imports engine-service but the plugin never
        // calls it: the operation grant stays off (call authority is
        // separate from import admission).
        let handle = boundary.load(
            &include_bytes!("../testdata/plugin_probe/entity_decode.component.wasm").to_vec(),
            PluginPolicy {
                allow_engine_service_import: true,
                allow_engine_service_call: false,
            },
        )?;
        let descriptor = boundary.describe(handle)?;
        assert_eq!(descriptor.id, "example/entity-decode");
        for (input, expected) in ENTITY_DECODE_PARITY_VECTORS {
            let result = boundary.run(handle, input)?;
            match result {
                Ok(section) => assert_eq!(section, *expected, "input: {input:?}"),
                other => panic!("entity decode failed for {input:?}: {other:?}"),
            }
        }
        Ok(())
    }
}
