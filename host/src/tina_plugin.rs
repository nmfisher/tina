//! Host adapter between Tina's asynchronous AgentPlugin import and the
//! per-plugin-Store boundary. The only service exposed in this probe is a
//! read of the immutable call frame captured by Tina's PluginSession.
//!
//! Concurrency contract: `open` and `close` never block on plugin code. A
//! `close` that arrives while a guest call is active revokes the lease
//! immediately and defers the Store retirement to the end of that call; an
//! `open` that arrives while the boundary is busy returns `Busy` instead of
//! waiting. Guest calls themselves run under the boundary's epoch deadline.
//!
//! Teardown is registry-driven, never GC-driven: there are no finalizers for
//! wasm handles, so every leased instance unload flows through the plugin
//! registry below. Each instance carries a lifecycle (`Loaded -> Ready ->
//! Draining -> Disposed`), a generation counter (one per plugin id,
//! incremented on every reload) and an in-flight call refcount. Violations
//! after `Disposed` — a dispatch on a dead lease, a close of a dead lease, or
//! a dispose with calls still in flight — are loud: logged to the host debug
//! surface and recorded in `diagnostics()`, never silent, always naming the
//! plugin id and the generation. (Two drops stay outside the registry by
//! construction: an artifact whose admission `describe` failed never
//! registers, and a trapping call retires inside the boundary itself; the
//! registry then completes the bookkeeping.)
use std::{
    collections::HashMap,
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
};

use wasmtime::{Engine, Result};

use crate::plugin_loader::{
    PluginBoundary, PluginCallFrame, PluginFailure, PluginId, PluginLimits, PluginPolicy,
    PluginServiceBroker, ServiceCallError, ServiceCaller, plugin_engine_config,
};

pub const SESSION_READ_CONTEXT: &str = "session.read-context";
static NEXT_RUNTIME_ID: AtomicU64 = AtomicU64::new(1);

/// How many recent loud diagnostics are kept for the debug/status surface.
const DIAGNOSTICS_RING: usize = 128;

#[derive(Default)]
pub struct TinaSessionBroker {
    allow_read_context: bool,
}

impl TinaSessionBroker {
    pub fn new(allow_read_context: bool) -> Self {
        Self { allow_read_context }
    }
}

impl PluginServiceBroker for TinaSessionBroker {
    fn call(
        &self,
        _caller: ServiceCaller,
        request: &str,
        frame: Option<&PluginCallFrame>,
    ) -> std::result::Result<String, ServiceCallError> {
        if !self.allow_read_context || request != SESSION_READ_CONTEXT {
            return Err(ServiceCallError::Denied);
        }
        let Some(frame) = frame else {
            return Err(ServiceCallError::Unavailable);
        };
        serde_json::to_string(&serde_json::json!({
            "session_id": &frame.session_id,
            "model": &frame.model,
        }))
        .map_err(|_| ServiceCallError::Unavailable)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TinaPluginError {
    Denied,
    Unavailable,
    /// The boundary was busy running another guest call. The operation never
    /// blocked on plugin code and may be retried once the call finishes.
    Busy,
    Failed,
}

/// Lifecycle of one plugin instance. The registry drives the transitions;
/// no GC finalizer is involved (none exists for wasm handles).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InstanceState {
    /// Loaded into the boundary's runtime, not yet registered/validated.
    Loaded,
    /// Registered and dispatchable: the lease resolves to this instance.
    Ready,
    /// Teardown started: new dispatch is refused, in-flight calls may
    /// finish, then `release-plugin` runs and the Store drops.
    Draining,
    /// Fully disposed: the instance handle is gone and any further use is a
    /// post-Disposed violation (loud, never silent).
    Disposed,
}

/// One registry entry: the host-side truth about a plugin instance. The
/// instance handle never leaves the registry; `on_prompt` copies it out only
/// after the state and generation checks pass.
#[derive(Debug, Clone)]
struct InstanceEntry {
    plugin_id: String,
    handle: PluginId,
    generation: u64,
    state: InstanceState,
    in_flight: u32,
}

/// Host-side plugin registry: the ONLY place instances are dropped from.
/// Bookkeeping only — it never touches the boundary, so its lock is cheap
/// and is never held while guest code runs.
#[derive(Default)]
struct PluginRegistry {
    /// Live leases: lease string -> instance entry.
    entries: HashMap<String, InstanceEntry>,
    /// Generation counters per plugin id; every reload of the same plugin
    /// id (an `open` after a `close`) increments one number.
    generations: HashMap<String, u64>,
    /// Highest generation per plugin id that has been disposed. Dispatch on
    /// any generation at or below the floor is a stale-generation
    /// violation, rejected loudly before the boundary is touched.
    disposed_floor: HashMap<String, u64>,
    /// Disposed leases, kept (bounded) so a late dispatch or close can be
    /// reported with the plugin id and generation instead of a bare denial.
    tombstones: HashMap<String, (String, u64)>,
    next: u64,
}

impl PluginRegistry {
    /// Registers a freshly loaded instance (`Loaded`, one new generation
    /// for its plugin id) and returns that generation.
    fn register(&mut self, lease: &str, plugin_id: &str, handle: PluginId) -> u64 {
        let generation = self
            .generations
            .get(plugin_id)
            .copied()
            .unwrap_or(0)
            .saturating_add(1);
        self.generations.insert(plugin_id.to_owned(), generation);
        self.entries.insert(
            lease.to_owned(),
            InstanceEntry {
                plugin_id: plugin_id.to_owned(),
                handle,
                generation,
                state: InstanceState::Loaded,
                in_flight: 0,
            },
        );
        generation
    }

    fn mark_ready(&mut self, lease: &str) {
        if let Some(entry) = self.entries.get_mut(lease) {
            entry.state = InstanceState::Ready;
        }
    }

    /// Claims a dispatch: the lease must be live and `Ready`. Bumps the
    /// in-flight refcount on success and hands out the instance handle.
    fn dispatch_begin(&mut self, lease: &str) -> std::result::Result<PluginId, Violation> {
        let Some(entry) = self.entries.get(lease) else {
            if let Some(&(ref plugin_id, generation)) = self.tombstones.get(lease) {
                return Err(Violation::late_dispatch(plugin_id, generation));
            }
            return Err(Violation::unknown_lease(lease));
        };
        if entry.state != InstanceState::Ready {
            return Err(Violation::dispatch_state(
                &entry.plugin_id,
                entry.generation,
                entry.state,
            ));
        }
        // Stale-generation guard: a live entry always sits above the floor
        // (generations strictly increase), so this only fires if the
        // bookkeeping itself is corrupted — loud, never silent.
        let floor = self
            .disposed_floor
            .get(&entry.plugin_id)
            .copied()
            .unwrap_or(0);
        if entry.generation <= floor {
            return Err(Violation::stale_generation(&entry.plugin_id, entry.generation));
        }
        let handle = entry.handle;
        let entry = self.entries.get_mut(lease).expect("entry exists");
        entry.in_flight = entry
            .in_flight
            .checked_add(1)
            .expect("in-flight refcount exhausted");
        Ok(handle)
    }

    /// Ends a dispatch: decrements the refcount and reports whether this was
    /// the last in-flight call of a Draining instance (the caller then
    /// completes the drain: `release-plugin` + Store drop + `Disposed`).
    fn dispatch_end(&mut self, lease: &str) -> bool {
        let Some(entry) = self.entries.get_mut(lease) else {
            return false;
        };
        entry.in_flight = entry.in_flight.saturating_sub(1);
        entry.state == InstanceState::Draining && entry.in_flight == 0
    }

    /// Begins teardown: `Draining`. `CompleteNow` when no call is in flight
    /// (the caller disposes immediately); otherwise the last in-flight call
    /// completes the drain when it ends.
    fn begin_drain(&mut self, lease: &str) -> std::result::Result<DrainDecision, Violation> {
        let Some(entry) = self.entries.get_mut(lease) else {
            if let Some(&(ref plugin_id, generation)) = self.tombstones.get(lease) {
                return Err(Violation::late_close(plugin_id, generation));
            }
            return Err(Violation::unknown_lease(lease));
        };
        match entry.state {
            InstanceState::Ready | InstanceState::Loaded => {
                entry.state = InstanceState::Draining;
                Ok(if entry.in_flight == 0 {
                    DrainDecision::CompleteNow
                } else {
                    DrainDecision::WaitInFlight
                })
            }
            state => Err(Violation::dispatch_state(&entry.plugin_id, entry.generation, state)),
        }
    }

    /// Completes a graceful drain: marks `Disposed`, tombstones the lease
    /// with its plugin id and generation, raises the disposed floor, drops
    /// the entry, and returns the instance handle for the Store drop. A
    /// non-zero in-flight count at this point is a post-Disposed violation,
    /// recorded loudly before the entry goes.
    fn complete_dispose(&mut self, lease: &str, loud: &mut Vec<String>) -> Option<PluginId> {
        let entry = self.entries.remove(lease)?;
        if entry.in_flight > 0 {
            loud.push(format!(
                "VIOLATION dispose with {} in-flight call(s): plugin {} generation {}",
                entry.in_flight, entry.plugin_id, entry.generation
            ));
        }
        self.tombstones
            .insert(lease.to_owned(), (entry.plugin_id.clone(), entry.generation));
        if self.tombstones.len() > DIAGNOSTICS_RING {
            // Bounded memory: drop the oldest inserted tombstone.
            if let Some(oldest) = self.tombstones.keys().next().cloned() {
                self.tombstones.remove(&oldest);
            }
        }
        let floor = self
            .disposed_floor
            .get(&entry.plugin_id)
            .copied()
            .unwrap_or(0)
            .max(entry.generation);
        self.disposed_floor.insert(entry.plugin_id, floor);
        Some(entry.handle)
    }

    /// Forced disposal (a trapped or epoch-killed call already dropped the
    /// Store inside the boundary): the registry bookkeeping completes the
    /// same way, with the same loud checks. Returns nothing to retire.
    fn force_dispose(&mut self, lease: &str, loud: &mut Vec<String>) -> Option<(String, u64)> {
        let Some(entry) = self.entries.remove(lease) else {
            return None;
        };
        if entry.in_flight > 0 {
            loud.push(format!(
                "VIOLATION forced dispose with {} in-flight call(s): plugin {} generation {}",
                entry.in_flight, entry.plugin_id, entry.generation
            ));
        }
        self.tombstones
            .insert(lease.to_owned(), (entry.plugin_id.clone(), entry.generation));
        if self.tombstones.len() > DIAGNOSTICS_RING {
            if let Some(oldest) = self.tombstones.keys().next().cloned() {
                self.tombstones.remove(&oldest);
            }
        }
        let floor = self
            .disposed_floor
            .get(&entry.plugin_id)
            .copied()
            .unwrap_or(0)
            .max(entry.generation);
        self.disposed_floor
            .insert(entry.plugin_id.clone(), floor);
        Some((entry.plugin_id, entry.generation))
    }

    fn state_of(&self, lease: &str) -> Option<InstanceState> {
        self.entries.get(lease).map(|entry| entry.state)
    }

    /// The live instance handle for [lease] (read-only; no state checks —
    /// callers gate on `state_of` themselves).
    #[cfg(test)]
    fn handle_of(&self, lease: &str) -> Option<PluginId> {
        self.entries.get(lease).map(|entry| entry.handle)
    }

    fn info_of(&self, lease: &str) -> Option<(String, u64)> {
        self.entries
            .get(lease)
            .map(|entry| (entry.plugin_id.clone(), entry.generation))
    }

    fn disposed_generation_of(&self, lease: &str) -> Option<u64> {
        self.tombstones.get(lease).map(|(_, generation)| *generation)
    }
}

/// What `begin_drain` decided the caller should do.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum DrainDecision {
    /// No call in flight: dispose right now.
    CompleteNow,
    /// Calls in flight: the last one to end completes the drain.
    WaitInFlight,
}

/// A registry refusal. Loud ones (post-Disposed violations) always name the
/// plugin id and the generation; an unknown lease is a plain denial, the
/// same as before the registry existed.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Violation {
    message: Option<String>,
}

impl Violation {
    fn late_dispatch(plugin_id: &str, generation: u64) -> Self {
        Self {
            message: Some(format!(
                "VIOLATION late dispatch on disposed instance: \
                 plugin {plugin_id} generation {generation}"
            )),
        }
    }

    fn late_close(plugin_id: &str, generation: u64) -> Self {
        Self {
            message: Some(format!(
                "VIOLATION close of disposed instance: \
                 plugin {plugin_id} generation {generation}"
            )),
        }
    }

    fn stale_generation(plugin_id: &str, generation: u64) -> Self {
        Self {
            message: Some(format!(
                "VIOLATION stale generation on dispatch: plugin {plugin_id} \
                 generation {generation} is at or below the disposed floor"
            )),
        }
    }

    fn dispatch_state(plugin_id: &str, generation: u64, state: InstanceState) -> Self {
        Self {
            message: Some(format!(
                "VIOLATION dispatch in state {state:?}: \
                 plugin {plugin_id} generation {generation}"
            )),
        }
    }

    fn unknown_lease(lease: &str) -> Self {
        let _ = lease;
        Self { message: None }
    }
}

/// A single host-approved component artifact. Each `open` creates a fresh
/// plugin instance/Store in the shared boundary runtime and returns a
/// host-issued lease string. Guest IDs, descriptor text and request fields
/// never select artifacts or grants.
///
/// All state is interior-mutable and safe to share across threads: guest
/// calls hold only the boundary lock, never the registry lock.
///
/// With `artifact` set (opt-in via the runner's `--plugin-watch` flag), every
/// `open` re-reads the component file, so a rebuild of the artifact is picked
/// up by the next hook attach without restarting or rebuilding the engine.
/// Without it, the startup bytes stay frozen for the session (production
/// prebuilt behavior).
pub struct TinaPluginRuntime {
    boundary: Mutex<PluginBoundary>,
    registry: Mutex<PluginRegistry>,
    /// Leases whose drain could not complete because the boundary was busy:
    /// flushed at the next boundary acquisition (never blocks on plugin
    /// code, same contract as the pre-registry deferred retirements).
    pending_drains: Mutex<Vec<String>>,
    artifact: Option<std::path::PathBuf>,
    bytes: Mutex<Vec<u8>>,
    policy: PluginPolicy,
    runtime_id: u64,
    /// Recent loud lines (post-Disposed violations and teardown failures),
    /// newest last. The host debug surface keeps the same lines on stderr.
    diagnostics: Mutex<Vec<String>>,
}

impl TinaPluginRuntime {
    /// Build with explicit execution/resource budgets. The engine must come
    /// from `plugin_loader::plugin_engine_config()` so epoch deadlines work.
    /// This is the pre-merger admission shape: the engine-service interface
    /// is importable, and calling it follows the read-context grant.
    pub fn with_limits(
        engine: Engine,
        bytes: Vec<u8>,
        allow_read_context: bool,
        limits: PluginLimits,
    ) -> Result<Self> {
        Self::with_policy(
            engine,
            bytes,
            PluginPolicy {
                allow_engine_service_import: true,
                allow_engine_service_call: allow_read_context,
            },
            allow_read_context,
            limits,
        )
    }

    /// Build with an explicit host `PluginPolicy` - the capability
    /// document's plugin grants (`docs/capability_merger.md`): interface
    /// admission and call authority are separate entries there.
    pub fn with_policy(
        engine: Engine,
        bytes: Vec<u8>,
        policy: PluginPolicy,
        allow_read_context: bool,
        limits: PluginLimits,
    ) -> Result<Self> {
        let runtime_id = NEXT_RUNTIME_ID
            .try_update(Ordering::Relaxed, Ordering::Relaxed, |n| n.checked_add(1))
            .map_err(|_| wasmtime::Error::msg("Tina plugin runtime identity exhausted"))?;
        Ok(Self {
            boundary: Mutex::new(PluginBoundary::with_limits(
                engine,
                Arc::new(TinaSessionBroker::new(allow_read_context)),
                limits,
            )?),
            registry: Mutex::new(PluginRegistry::default()),
            pending_drains: Mutex::new(Vec::new()),
            artifact: None,
            bytes: Mutex::new(bytes),
            policy,
            runtime_id,
            diagnostics: Mutex::new(Vec::new()),
        })
    }

    /// Arms the compiled-component cache (the runner wires the
    /// `--component-cache` flag here after construction): the artifact
    /// compiles on every open otherwise.
    pub fn set_component_cache(&self, cache: crate::component_cache::ComponentCache) {
        match self.boundary.lock() {
            Ok(mut boundary) => boundary.set_component_cache(cache),
            Err(poisoned) => poisoned.into_inner().set_component_cache(cache),
        }
    }

    /// Like `with_limits`, but the component file is re-read on every `open`
    /// (compile-on-load dev loop; see the type doc).
    pub fn watching_artifact(
        engine: Engine,
        artifact: std::path::PathBuf,
        allow_read_context: bool,
        limits: PluginLimits,
    ) -> Result<Self> {
        let bytes = std::fs::read(&artifact)
            .map_err(|error| wasmtime::Error::msg(format!("reading plugin artifact: {error}")))?;
        let runtime = Self::with_limits(engine, bytes, allow_read_context, limits)?;
        // Safe: the only difference from `with_limits` is the artifact path.
        let runtime_id = runtime.runtime_id;
        Ok(Self {
            artifact: Some(artifact),
            runtime_id,
            ..runtime
        })
    }

    /// Like `with_policy`, but the component file is re-read on every
    /// `open` (the document-mode dev loop).
    pub fn watching_with_policy(
        engine: Engine,
        artifact: std::path::PathBuf,
        policy: PluginPolicy,
        allow_read_context: bool,
        limits: PluginLimits,
    ) -> Result<Self> {
        let bytes = std::fs::read(&artifact)
            .map_err(|error| wasmtime::Error::msg(format!("reading plugin artifact: {error}")))?;
        let runtime = Self::with_policy(engine, bytes, policy, allow_read_context, limits)?;
        // Safe: the only difference from `with_policy` is the artifact path.
        let runtime_id = runtime.runtime_id;
        Ok(Self {
            artifact: Some(artifact),
            runtime_id,
            ..runtime
        })
    }

    /// Records one loud line: printed to the host debug surface (stderr) and
    /// kept (bounded) for `diagnostics()`. Post-Disposed violations always
    /// flow through here, so they are never silent.
    fn loud(&self, message: String) {
        eprintln!("tina-wasm-host: plugin registry: {message}");
        match self.diagnostics.lock() {
            Ok(mut diagnostics) => {
                diagnostics.push(message);
                let overflow = diagnostics.len().saturating_sub(DIAGNOSTICS_RING);
                if overflow > 0 {
                    diagnostics.drain(..overflow);
                }
            }
            Err(poisoned) => {
                let diagnostics = &mut *poisoned.into_inner();
                diagnostics.push(message);
            }
        }
    }

    /// Recent loud registry lines, newest last: the debug/status surface for
    /// embedders and tests. Empty in a clean session.
    pub fn diagnostics(&self) -> Vec<String> {
        match self.diagnostics.lock() {
            Ok(diagnostics) => diagnostics.clone(),
            Err(poisoned) => poisoned.into_inner().clone(),
        }
    }

    /// Live teardown counters for the host debug/status surface: instances
    /// alive, memories mapped, callbacks registered (plus release-plugin
    /// call and legacy-unload totals).
    pub fn stats(&self) -> crate::plugin_loader::PluginStats {
        match self.boundary.lock() {
            Ok(boundary) => boundary.stats(),
            Err(poisoned) => poisoned.into_inner().stats(),
        }
    }

    /// Debug/status surface: the plugin id and generation a live lease
    /// resolves to (`None` once the lease is disposed).
    /// Whether the engine-service store gate is OPEN for [lease]'s
    /// instance — the `PluginPolicy.allow_engine_service_call` the runtime
    /// was built with. Debug/verification surface for the grants wiring
    /// (the registry's `engine-service-call` grant must thread into this
    /// gate); the gate itself is enforced in the engine-service binding.
    #[cfg(test)]
    pub(crate) fn allows_engine_service_call(&self, lease: &str) -> Option<bool> {
        let handle = {
            let registry = match self.registry.lock() {
                Ok(registry) => registry,
                Err(poisoned) => poisoned.into_inner(),
            };
            registry.handle_of(lease)?
        };
        let boundary = match self.boundary.lock() {
            Ok(boundary) => boundary,
            Err(poisoned) => poisoned.into_inner(),
        };
        boundary.allow_call_of(handle).ok()
    }

    pub fn instance_info(&self, lease: &str) -> Option<(String, u64)> {
        match self.registry.lock() {
            Ok(registry) => registry.info_of(lease),
            Err(poisoned) => poisoned.into_inner().info_of(lease),
        }
    }

    /// The tools the mounted plugin declares (host-mediated list-tools).
    /// Blocking; call under spawn_blocking.
    pub fn boundary_list_tools(
        &self,
        lease: &str,
    ) -> Result<Vec<crate::plugin_loader::PluginTool>, wasmtime::Error> {
        let mut boundary = self.boundary.lock().map_err(|_| wasmtime::Error::msg("boundary poisoned"))?;
        self.flush_pending_drains(&mut boundary);
        let handle = self
            .registry
            .lock()
            .map_err(|_| wasmtime::Error::msg("registry poisoned"))?
            .dispatch_begin(lease)
            .map_err(|violation| {
                wasmtime::Error::msg(format!(
                    "plugin list-tools: {}",
                    violation.message.unwrap_or_default()
                ))
            })?;
        let result = boundary.list_tools(handle);
        let drain_now = self
            .registry
            .lock()
            .map(|mut registry| registry.dispatch_end(lease))
            .map_err(|_| wasmtime::Error::msg("registry poisoned"))?;
        // Mirror boundary_execute_tool's settlement: a trapping listing
        // retires the Store (force_dispose) — no Ready-state lease may
        // keep pointing at a retired Store — and deferred drains flush
        // here where the boundary is exclusively held.
        if result.is_err() {
            let mut loud_buffer = Vec::new();
            self.registry
                .lock()
                .map(|mut registry| registry.force_dispose(lease, &mut loud_buffer))
                .map_err(|_| wasmtime::Error::msg("registry poisoned"))?;
            for message in loud_buffer {
                self.loud(message);
            }
        } else if drain_now {
            self.complete_drain(&mut boundary, lease);
        }
        self.flush_pending_drains(&mut boundary);
        result
    }

    /// Executes a plugin-provided tool by its plain name (the host
    /// namespaces on the loop surface). Blocking; call under
    /// spawn_blocking.
    pub fn boundary_execute_tool(
        &self,
        lease: &str,
        name: &str,
        args_json: &str,
    ) -> Result<std::result::Result<String, crate::plugin_loader::PluginFailure>, wasmtime::Error> {
        let mut boundary = self.boundary.lock().map_err(|_| wasmtime::Error::msg("boundary poisoned"))?;
        self.flush_pending_drains(&mut boundary);
        let handle = self
            .registry
            .lock()
            .map_err(|_| wasmtime::Error::msg("registry poisoned"))?
            .dispatch_begin(lease)
            .map_err(|violation| {
                wasmtime::Error::msg(format!(
                    "plugin execute: {}",
                    violation.message.unwrap_or_default()
                ))
            })?;
        let result = boundary.execute_tool(handle, name, args_json);
        let drain_now = self
            .registry
            .lock()
            .map(|mut registry| registry.dispatch_end(lease))
            .map_err(|_| wasmtime::Error::msg("registry poisoned"))?;
        if result.is_err() {
            let mut loud_buffer = Vec::new();
            self.registry
                .lock()
                .map(|mut registry| registry.force_dispose(lease, &mut loud_buffer))
                .map_err(|_| wasmtime::Error::msg("registry poisoned"))?;
            for message in loud_buffer {
                self.loud(message);
            }
        } else if drain_now {
            self.complete_drain(&mut boundary, lease);
        }
        self.flush_pending_drains(&mut boundary);
        result
    }

    /// Debug/status surface: the generation a disposed lease carried, or
    /// `None` for live/unknown leases.
    pub fn disposed_generation_of(&self, lease: &str) -> Option<u64> {
        match self.registry.lock() {
            Ok(registry) => registry.disposed_generation_of(lease),
            Err(poisoned) => poisoned.into_inner().disposed_generation_of(lease),
        }
    }

    /// Flushes deferred drains: leases whose Draining could not complete
    /// because the boundary was busy. Called with the boundary lock already
    /// held, so the release call and the Store drop never race a guest call.
    fn flush_pending_drains(&self, boundary: &mut PluginBoundary) {
        let deferred: Vec<String> = match self.pending_drains.lock() {
            Ok(mut pending) => std::mem::take(&mut *pending),
            Err(poisoned) => std::mem::take(&mut *poisoned.into_inner()),
        };
        for lease in deferred {
            self.complete_drain(boundary, &lease);
        }
    }

    /// Completes a drain while the boundary is exclusively held: the
    /// registry entry goes `Disposed` and the Store drops here — the
    /// registry is the only place that drops registered instances, via the
    /// boundary's `retire`, which also invokes `release-plugin` exactly
    /// once.
    fn complete_drain(&self, boundary: &mut PluginBoundary, lease: &str) {
        let mut loud_buffer = Vec::new();
        let handle = {
            let mut registry = match self.registry.lock() {
                Ok(registry) => registry,
                Err(poisoned) => poisoned.into_inner(),
            };
            // Not Draining (unknown, or already force-disposed by a trapped
            // call): nothing to drop here.
            if registry.state_of(lease) != Some(InstanceState::Draining) {
                return;
            }
            registry.complete_dispose(lease, &mut loud_buffer)
        };
        for message in loud_buffer {
            self.loud(message);
        }
        if let Some(handle) = handle {
            if let Err(error) = boundary.retire(handle) {
                // Best effort, same contract as the pre-registry path: the
                // lease is already revoked, so a cleanup failure cannot
                // resurrect plugin authority; the drop still recycles the
                // slot. Loud, not silent.
                self.loud(format!("drain retire failed for lease {lease}: {error:#}"));
            }
        }
    }

    pub fn open(&self) -> std::result::Result<String, TinaPluginError> {
        // Non-blocking: while a guest call runs, attaching a new hook must
        // fail fast instead of waiting on plugin code.
        let Ok(mut boundary) = self.boundary.try_lock() else {
            return Err(TinaPluginError::Busy);
        };
        self.flush_pending_drains(&mut boundary);
        // Compile-on-load dev loop: pick up a rebuilt artifact before loading.
        if let Some(artifact) = &self.artifact {
            let fresh = std::fs::read(artifact).map_err(|_| TinaPluginError::Failed)?;
            let mut bytes = self.bytes.lock().map_err(|_| TinaPluginError::Failed)?;
            *bytes = fresh;
        }
        let bytes = self.bytes.lock().map_err(|_| TinaPluginError::Failed)?;
        let handle = boundary.load(&bytes, self.policy).map_err(|error| {
            eprintln!("tina-wasm-host: plugin open: admission failed: {error:?}");
            TinaPluginError::Failed
        })?;
        let descriptor = match boundary.describe(handle) {
            Ok(descriptor) => descriptor,
            Err(error) => {
                eprintln!(
                    "tina-wasm-host: plugin open: describe failed: {error:?}"
                );
                let _ = boundary.retire(handle);
                return Err(TinaPluginError::Failed);
            }
        };
        let (lease, generation) = {
            let mut registry = self
                .registry
                .lock()
                .map_err(|_| TinaPluginError::Failed)?;
            let next = registry.next.checked_add(1).ok_or(TinaPluginError::Failed)?;
            registry.next = next;
            let lease = format!("tina-plugin-lease-{}-{}", self.runtime_id, next);
            // Loaded -> registered; the entry reaches Ready before the
            // lease escapes to the caller, so dispatch never sees a
            // half-open instance.
            let generation = registry.register(&lease, &descriptor.id, handle);
            registry.mark_ready(&lease);
            (lease, generation)
        };
        if crate::runner::boot_trace_enabled() {
            let stats = boundary.stats();
            eprintln!(
                "tina-wasm-host: plugin registry: opened {} generation {} \
                 (instances {} / memories {} / callbacks {})",
                descriptor.id, generation, stats.instances_alive,
                stats.memories_mapped, stats.callbacks_registered
            );
        }
        Ok(lease)
    }

    pub fn on_prompt(
        &self,
        lease: &str,
        frame: PluginCallFrame,
    ) -> std::result::Result<String, TinaPluginError> {
        let handle = {
            let mut registry = self.registry.lock().map_err(|_| TinaPluginError::Failed)?;
            match registry.dispatch_begin(lease) {
                Ok(handle) => handle,
                Err(violation) => {
                    let message = violation.message;
                    drop(registry);
                    if let Some(message) = message {
                        self.loud(message);
                    }
                    return Err(TinaPluginError::Denied);
                }
            }
        };
        let mut boundary = self.boundary.lock().map_err(|_| TinaPluginError::Failed)?;
        self.flush_pending_drains(&mut boundary);
        let result = boundary.run_with_frame(handle, "prompt", Some(frame));
        // Dispatch ends while the boundary is still exclusively ours: a
        // close() that arrived mid-call is completed right here, and the
        // deferred drains from other leases flush under the same lock.
        let drain_now = {
            let mut registry = match self.registry.lock() {
                Ok(registry) => registry,
                Err(poisoned) => poisoned.into_inner(),
            };
            registry.dispatch_end(lease)
        };
        if result.is_err() {
            // A Wasmtime trap (including an epoch-deadline kill) retired the
            // Store inside PluginBoundary already. The registry completes the
            // bookkeeping the same way, so the lease is tombstoned and any
            // later use is a loud post-Disposed violation.
            let mut loud_buffer = Vec::new();
            {
                let mut registry = match self.registry.lock() {
                    Ok(registry) => registry,
                    Err(poisoned) => poisoned.into_inner(),
                };
                registry.force_dispose(lease, &mut loud_buffer);
            }
            for message in loud_buffer {
                self.loud(message);
            }
        } else if drain_now {
            self.complete_drain(&mut boundary, lease);
        }
        self.flush_pending_drains(&mut boundary);
        match result {
            // The trap's own rendering (epoch kill, guest exception, boundary
            // error) is the only place the CAUSE exists — the session WIT's
            // error variant is unit-only, so the payload-less `failed` the
            // engine sees cannot carry it. Loud-log it here so the loss is
            // the WIT shape's, not the log's.
            Err(error) => {
                self.loud(format!("plugin prompt call failed: {error}"));
                Err(TinaPluginError::Failed)
            }
            Ok(inner) => {
                // A close() during the call already drained/disposed the
                // lease: discard the result rather than return output for a
                // closed hook.
                let still_ready = {
                    let registry = match self.registry.lock() {
                        Ok(registry) => registry,
                        Err(poisoned) => poisoned.into_inner(),
                    };
                    registry.state_of(lease) == Some(InstanceState::Ready)
                };
                if !still_ready {
                    self.loud(format!(
                        "plugin prompt result discarded: lease {lease} closed \
                         mid-call"
                    ));
                    return Err(TinaPluginError::Failed);
                }
                match inner {
                    Ok(section) => Ok(section),
                    Err(PluginFailure::ServiceDenied) => Err(TinaPluginError::Denied),
                    Err(PluginFailure::ServiceUnavailable) => Err(TinaPluginError::Unavailable),
                    // The plugin's own rejected/failed text: preserved in the
                    // loud log; the unit `failed` variant is what the WIT
                    // shape can carry to the engine.
                    Err(PluginFailure::Rejected(message)) => {
                        self.loud(format!("plugin prompt rejected: {message}"));
                        Err(TinaPluginError::Failed)
                    }
                    Err(PluginFailure::Failed(message)) => {
                        self.loud(format!("plugin prompt failed: {message}"));
                        Err(TinaPluginError::Failed)
                    }
                }
            }
        }
    }

    pub fn close(&self, lease: &str) -> std::result::Result<(), TinaPluginError> {
        let decision = {
            let mut registry = self
                .registry
                .lock()
                .map_err(|_| TinaPluginError::Failed)?;
            match registry.begin_drain(lease) {
                Ok(decision) => decision,
                Err(violation) => {
                    let message = violation.message;
                    drop(registry);
                    if let Some(message) = message {
                        self.loud(message);
                    }
                    return Err(TinaPluginError::Denied);
                }
            }
        };
        match decision {
            DrainDecision::CompleteNow => match self.boundary.try_lock() {
                Ok(mut boundary) => {
                    self.flush_pending_drains(&mut boundary);
                    self.complete_drain(&mut boundary, lease);
                    if crate::runner::boot_trace_enabled() {
                        let stats = boundary.stats();
                        eprintln!(
                            "tina-wasm-host: plugin registry: drained {lease} \
                             (instances {} / memories {} / callbacks {} / \
                             release calls {})",
                            stats.instances_alive, stats.memories_mapped,
                            stats.callbacks_registered, stats.release_calls
                        );
                    }
                    Ok(())
                }
                Err(_) => {
                    // A guest call on another instance is active: never wait
                    // on plugin code. The drain completes at the next
                    // boundary acquisition (open, dispatch or close).
                    match self.pending_drains.lock() {
                        Ok(mut pending) => pending.push(lease.to_owned()),
                        Err(poisoned) => poisoned.into_inner().push(lease.to_owned()),
                    }
                    Ok(())
                }
            },
            DrainDecision::WaitInFlight => {
                // The in-flight call finishes under its own epoch deadline —
                // at most the drain deadline away — and its dispatch_end
                // completes the drain (release-plugin, Store drop, Disposed).
                Ok(())
            }
        }
    }
}

/// Convenience constructor used by the runner: a plugin engine with the
/// boundary's required epoch interruption enabled.
pub fn plugin_engine() -> Result<Engine> {
    Engine::new(&plugin_engine_config())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, Instant};

    fn engine() -> Engine {
        Engine::new(&plugin_engine_config()).unwrap()
    }

    fn component() -> Vec<u8> {
        include_bytes!("../testdata/plugin_probe/tina_prompt_plugin.component.wasm").to_vec()
    }

    fn release_component() -> Vec<u8> {
        include_bytes!("../testdata/plugin_probe/release_plugin_ok.component.wasm").to_vec()
    }

    fn release_trap_component() -> Vec<u8> {
        include_bytes!("../testdata/plugin_probe/release_plugin_trap.component.wasm").to_vec()
    }

    fn spin_component() -> Vec<u8> {
        include_bytes!("../testdata/plugin_probe/spin.component.wasm").to_vec()
    }

    fn frame(session_id: &str, model: &str) -> PluginCallFrame {
        PluginCallFrame {
            session_id: session_id.into(),
            model: model.into(),
        }
    }

    fn spin_runtime(deadline: Duration) -> TinaPluginRuntime {
        let limits = PluginLimits {
            call_deadline: deadline,
            epoch_tick: Duration::from_millis(5),
            ..PluginLimits::default()
        };
        TinaPluginRuntime::with_limits(engine(), spin_component(), true, limits).unwrap()
    }

    #[test]
    fn actual_dart_plugin_reads_call_frame_and_lease_is_revoked_on_reload() {
        let engine = engine();
        let bytes = component();
        let first_runtime = TinaPluginRuntime::with_limits(engine.clone(), bytes.clone(), true, PluginLimits::default()).unwrap();
        let first_lease = first_runtime.open().unwrap();
        let section = first_runtime
            .on_prompt(&first_lease, frame("session-42", "model-a"))
            .unwrap();
        assert!(section.contains("session-42"));
        assert!(section.contains("model-a"));
        assert!(section.contains("run=1"));
        first_runtime.close(&first_lease).unwrap();
        assert!(matches!(
            first_runtime.on_prompt(&first_lease, frame("session-42", "model-a")),
            Err(TinaPluginError::Denied)
        ));

        let second_lease = first_runtime.open().unwrap();
        assert_ne!(first_lease, second_lease);
        let section = first_runtime
            .on_prompt(&second_lease, frame("session-42", "model-b"))
            .unwrap();
        assert!(section.contains("model-b"));
        assert!(section.contains("run=1"));

        let other_runtime = TinaPluginRuntime::with_limits(engine, bytes, true, PluginLimits::default()).unwrap();
        let other_lease = other_runtime.open().unwrap();
        assert_ne!(second_lease, other_lease);
        assert!(matches!(
            other_runtime.on_prompt(&second_lease, frame("session-42", "model-b")),
            Err(TinaPluginError::Denied)
        ));
        other_runtime.close(&other_lease).unwrap();
        first_runtime.close(&second_lease).unwrap();
    }

    #[test]
    fn ungranted_context_read_returns_denied_without_engine_callback() {
        let runtime = TinaPluginRuntime::with_limits(engine(), component(), false, PluginLimits::default()).unwrap();
        let lease = runtime.open().unwrap();
        assert!(matches!(
            runtime.on_prompt(&lease, frame("denied-session", "model-a")),
            Err(TinaPluginError::Denied)
        ));
        runtime.close(&lease).unwrap();
    }

    #[test]
    fn epoch_deadline_interrupts_spin_call_and_revokes_lease() {
        let runtime = spin_runtime(Duration::from_millis(200));
        let lease = runtime.open().unwrap();
        let started = Instant::now();
        let result = runtime.on_prompt(&lease, frame("spin-session", "model-a"));
        let elapsed = started.elapsed();
        assert!(matches!(result, Err(TinaPluginError::Failed)));
        assert!(
            elapsed < Duration::from_secs(5),
            "epoch kill took {elapsed:?}; deadline did not interrupt the guest"
        );
        // The killed call must have retired the Store and revoked the lease.
        assert!(matches!(
            runtime.on_prompt(&lease, frame("spin-session", "model-a")),
            Err(TinaPluginError::Denied)
        ));
        // The boundary stays usable: a fresh open loads into a fresh Store.
        let next = runtime.open().unwrap();
        runtime.close(&next).unwrap();
    }

    #[test]
    fn close_during_active_call_does_not_block_and_discards_result() {
        let runtime = spin_runtime(Duration::from_millis(200));
        let lease = runtime.open().unwrap();
        std::thread::scope(|scope| {
            let worker = scope.spawn(|| runtime.on_prompt(&lease, frame("close-session", "model-a")));
            // Let the guest enter its spin loop before touching the lease.
            std::thread::sleep(Duration::from_millis(50));
            let started = Instant::now();
            let close_result = runtime.close(&lease);
            let close_elapsed = started.elapsed();
            assert_eq!(close_result, Ok(()));
            assert!(
                close_elapsed < Duration::from_millis(100),
                "close blocked on the active call for {close_elapsed:?}"
            );
            let outcome = worker.join().unwrap();
            assert!(
                matches!(outcome, Err(TinaPluginError::Failed)),
                "a call whose lease was closed mid-flight must not surface a result"
            );
        });
        // The deferred retirement ran with the call; the boundary is idle and
        // a fresh open succeeds.
        let next = runtime.open().unwrap();
        runtime.close(&next).unwrap();
    }

    #[test]
    fn watched_artifact_reload_picks_up_new_bytes_without_restart() {
        let dir = std::env::temp_dir().join(format!("issue85-watch-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let artifact = dir.join("plugin.component.wasm");
        std::fs::write(&artifact, component()).unwrap();
        let runtime = {
            let limits = PluginLimits {
                call_deadline: Duration::from_millis(200),
                epoch_tick: Duration::from_millis(5),
                ..PluginLimits::default()
            };
            TinaPluginRuntime::watching_artifact(engine(), artifact.clone(), true, limits).unwrap()
        };

        let first = runtime.open().unwrap();
        let section = runtime
            .on_prompt(&first, frame("watch-session", "model-a"))
            .unwrap();
        assert!(section.contains("watch-session"));

        // Simulate a rebuild: same artifact path, new (spin) component bytes.
        // The engine is never restarted; the next attach must load the new
        // component while the previous instance keeps its Store and state.
        std::fs::write(&artifact, spin_component()).unwrap();
        let second = runtime.open().unwrap();
        assert_ne!(first, second);
        assert!(matches!(
            runtime.on_prompt(&second, frame("watch-session", "model-a")),
            Err(TinaPluginError::Failed), // epoch kill: the new artifact spins
        ));
        // The predecessor instance still runs its original component.
        let section = runtime
            .on_prompt(&first, frame("watch-session", "model-b"))
            .unwrap();
        assert!(section.contains("model-b"));

        runtime.close(&first).unwrap();
        // The epoch-killed call already revoked `second`'s lease, so closing
        // it again is refused instead of retiring a second time.
        assert_eq!(runtime.close(&second), Err(TinaPluginError::Denied));
        let _ = std::fs::remove_file(&artifact);
        let _ = std::fs::remove_dir(&dir);
    }

    #[test]
    fn dummy_stateful_plugin_proves_the_full_stateful_contract() {
        // One dummy artifact, six proof points on the current interface:
        // state held across calls, the explicitly granted engine service,
        // reload survival (predecessor Store keeps its state), an
        // epoch kill mid-call on the dummy's own kill marker, a fresh
        // reopen afterwards, and a clean unload with the boundary still
        // serving. No interface extension, no richer prompt frame.
        let dir = std::env::temp_dir()
            .join(format!("issue85-stateful-proof-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let artifact = dir.join("stateful_proof.component.wasm");
        let bytes = include_bytes!("../testdata/plugin_probe/stateful_proof.component.wasm");
        std::fs::write(&artifact, bytes).unwrap();

        let engine = engine();
        let limits = || PluginLimits {
            call_deadline: Duration::from_millis(200),
            epoch_tick: Duration::from_millis(5),
            ..PluginLimits::default()
        };

        // Explicit grant: without `allow_read_context` the guest's service
        // call is denied and the run fails closed.
        let ungranted =
            TinaPluginRuntime::with_limits(engine.clone(), bytes.to_vec(), false, limits()).unwrap();
        let lease = ungranted.open().unwrap();
        assert!(matches!(
            ungranted.on_prompt(&lease, frame("proof-session", "model-a")),
            Err(TinaPluginError::Denied)
        ));
        ungranted.close(&lease).unwrap();

        // Granted runtime in watch mode.
        let runtime =
            TinaPluginRuntime::watching_artifact(engine, artifact.clone(), true, limits()).unwrap();
        let lease1 = runtime.open().unwrap();
        let section = runtime
            .on_prompt(&lease1, frame("proof-session", "model-a"))
            .unwrap();
        assert!(section.contains("proof-session") && section.contains("model-a"));
        assert!(section.contains("run=1"));
        let section = runtime
            .on_prompt(&lease1, frame("proof-session", "model-a"))
            .unwrap();
        assert!(section.contains("run=2"), "state held across calls: {section:.80}");

        // Reload survival: rewrite the artifact (simulating a rebuild);
        // the next attach gets a fresh Store while the predecessor keeps
        // its own counter.
        std::fs::write(&artifact, bytes).unwrap();
        let lease2 = runtime.open().unwrap();
        assert_ne!(lease1, lease2);
        let section = runtime
            .on_prompt(&lease2, frame("proof-session", "model-b"))
            .unwrap();
        assert!(section.contains("run=1"), "fresh store after reload: {section:.80}");
        let section = runtime
            .on_prompt(&lease1, frame("proof-session", "model-a"))
            .unwrap();
        assert!(
            section.contains("run=3"),
            "predecessor state survived the reload: {section:.80}"
        );

        // Epoch kill mid-call on the dummy's own kill marker: the new
        // store's lease is revoked, the boundary stays usable.
        let started = Instant::now();
        assert!(matches!(
            runtime.on_prompt(&lease2, frame("proof-session", "kill-me")),
            Err(TinaPluginError::Failed)
        ));
        let elapsed = started.elapsed();
        assert!(
            elapsed < Duration::from_secs(5),
            "epoch kill took {elapsed:?}; deadline did not interrupt the guest"
        );
        assert_eq!(
            runtime.close(&lease2),
            Err(TinaPluginError::Denied),
            "a killed lease is already revoked and cannot be closed again"
        );

        // Fresh reopen after the kill: the counter restarts.
        let lease3 = runtime.open().unwrap();
        let section = runtime
            .on_prompt(&lease3, frame("proof-session", "model-c"))
            .unwrap();
        assert!(section.contains("run=1"), "{section:.80}");

        // Clean unload, session continues: the predecessor closes cleanly
        // and a final open/call/close cycle still works.
        runtime.close(&lease1).unwrap();
        let lease4 = runtime.open().unwrap();
        let section = runtime
            .on_prompt(&lease4, frame("proof-session", "model-a"))
            .unwrap();
        assert!(section.contains("run=1"), "{section:.80}");
        runtime.close(&lease4).unwrap();
        runtime.close(&lease3).unwrap();

        let _ = std::fs::remove_file(&artifact);
        let _ = std::fs::remove_dir(&dir);
    }

    #[test]
    fn open_during_active_call_is_busy_without_blocking() {
        let runtime = spin_runtime(Duration::from_millis(200));
        let lease = runtime.open().unwrap();
        std::thread::scope(|scope| {
            let worker = scope.spawn(|| runtime.on_prompt(&lease, frame("busy-session", "model-a")));
            std::thread::sleep(Duration::from_millis(50));
            let started = Instant::now();
            let open_result = runtime.open();
            let open_elapsed = started.elapsed();
            assert!(matches!(open_result, Err(TinaPluginError::Busy)));
            assert!(
                open_elapsed < Duration::from_millis(100),
                "open blocked on the active call for {open_elapsed:?}"
            );
            // The in-flight call still fails on its deadline and the lease dies.
            assert!(matches!(
                worker.join().unwrap(),
                Err(TinaPluginError::Failed)
            ));
        });
        assert!(matches!(
            runtime.on_prompt(&lease, frame("busy-session", "model-a")),
            Err(TinaPluginError::Denied)
        ));
        // Once idle, open works again.
        let next = runtime.open().unwrap();
        runtime.close(&next).unwrap();
    }

    // ---- registry-driven dispose lifecycle (this task) ----

    fn release_runtime(bytes: Vec<u8>) -> TinaPluginRuntime {
        TinaPluginRuntime::with_limits(
            engine(),
            bytes,
            true,
            PluginLimits {
                call_deadline: Duration::from_millis(200),
                epoch_tick: Duration::from_millis(5),
                drain_deadline: Duration::from_millis(200),
                ..PluginLimits::default()
            },
        )
        .unwrap()
    }

    /// A release-fixture runtime with the compiled-component cache armed
    /// (exactly what the runner's `--component-cache` flag does): without it
    /// every `open` recompiles the 300 KB component and the churn test
    /// measures the compiler, not the registry.
    fn cached_release_runtime(bytes: Vec<u8>) -> TinaPluginRuntime {
        let runtime = release_runtime(bytes);
        let dir = std::env::temp_dir()
            .join(format!("issue85-release-cache-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        runtime.set_component_cache(crate::component_cache::ComponentCache::new(dir));
        runtime
    }

    #[test]
    fn reload_churn_keeps_memory_and_counters_steady() {
        let runtime = cached_release_runtime(release_component());
        let baseline = runtime.stats();
        // The counters must be live, not constants: an open instance maps
        // its memories and registers its host callbacks.
        let probe = runtime.open().unwrap();
        let with_instance = runtime.stats();
        assert!(with_instance.instances_alive == 1);
        assert!(
            with_instance.memories_mapped > baseline.memories_mapped,
            "a live instance must map at least one linear memory: {with_instance:?}"
        );
        assert!(
            with_instance.callbacks_registered > baseline.callbacks_registered,
            "a live instance must register host callbacks: {with_instance:?}"
        );
        runtime.close(&probe).unwrap();
        for cycle in 0..100 {
            let lease = runtime.open().unwrap();
            let section = runtime
                .on_prompt(&lease, frame("churn-session", "model-a"))
                .unwrap();
            assert!(section.contains("run=1"), "cycle {cycle}: {section:.80}");
            runtime.close(&lease).unwrap();
        }
        let stats = runtime.stats();
        assert_eq!(stats.instances_alive, 0, "no instance survived the churn");
        assert_eq!(
            stats.memories_mapped, baseline.memories_mapped,
            "memories leaked across 100 reload cycles"
        );
        assert_eq!(
            stats.callbacks_registered, baseline.callbacks_registered,
            "host callbacks leaked across 100 reload cycles"
        );
        assert_eq!(
            stats.release_calls,
            101,
            "release-plugin runs once per unload (probe + 100 cycles)"
        );
        assert_eq!(stats.legacy_unloads, 0, "the release fixture exports release-plugin");
        // No violation ever fired during the churn.
        assert!(
            runtime.diagnostics().is_empty(),
            "unexpected loud lines: {:?}",
            runtime.diagnostics()
        );
        // Slots recycle: 100 reloads never grow the boundary's slot space.
        {
            let boundary = runtime.boundary.lock().unwrap();
            assert_eq!(boundary.stats().instances_alive, 0);
        }
        let _ = std::fs::remove_dir_all(
            std::env::temp_dir().join(format!("issue85-release-cache-{}", std::process::id())),
        );
    }

    #[test]
    fn dangling_dispatch_on_disposed_lease_is_loud() {
        let runtime = release_runtime(release_component());
        let lease = runtime.open().unwrap();
        let info = runtime.instance_info(&lease).unwrap();
        runtime.close(&lease).unwrap();
        assert_eq!(runtime.stats().instances_alive, 0);
        // Late dispatch: refused AND loud, naming plugin id and generation.
        assert!(matches!(
            runtime.on_prompt(&lease, frame("dangling", "model-a")),
            Err(TinaPluginError::Denied)
        ));
        let diagnostics = runtime.diagnostics();
        let line = diagnostics
            .iter()
            .rev()
            .find(|line| line.contains("late dispatch"))
            .expect("a loud late-dispatch line");
        assert!(
            line.contains(&info.0) && line.contains(&info.1.to_string()),
            "loud line must name plugin {:?} and generation {}: {line}",
            info.0, info.1
        );
        // Late close on the same lease is loud too.
        assert!(matches!(runtime.close(&lease), Err(TinaPluginError::Denied)));
        assert!(
            runtime
                .diagnostics()
                .iter()
                .any(|line| line.contains("close of disposed")),
            "late close must be loud"
        );
    }

    #[test]
    fn close_mid_flight_drains_within_the_drain_deadline() {
        // The drain deadline bounds the whole teardown: the in-flight call
        // is cancelled by its (shorter) call deadline and the instance is
        // disposed well inside the budget, with release-plugin still called.
        let runtime = release_runtime(release_component());
        let lease = runtime.open().unwrap();
        std::thread::scope(|scope| {
            let worker =
                scope.spawn(|| runtime.on_prompt(&lease, frame("drain-session", "kill-me")));
            std::thread::sleep(Duration::from_millis(20));
            let started = Instant::now();
            let closed = runtime.close(&lease);
            assert_eq!(closed, Ok(()));
            let outcome = worker.join().unwrap();
            assert!(
                matches!(outcome, Err(TinaPluginError::Failed)),
                "the mid-flight call must be cancelled, not surfaced"
            );
            let drained_within = started.elapsed();
            assert!(
                drained_within < Duration::from_millis(500),
                "drain outlived its deadline: {drained_within:?}"
            );
        });
        // The lease is fully disposed: dispatch is loudly refused.
        assert!(matches!(
            runtime.on_prompt(&lease, frame("drain-session", "model-a")),
            Err(TinaPluginError::Denied)
        ));
        assert!(
            runtime
                .diagnostics()
                .iter()
                .any(|line| line.contains("late dispatch")),
            "post-Disposed dispatch must be a loud violation"
        );
        // The epoch-killed Store is no longer enterable, so the guest
        // forfeits its release-plugin callback: the host forces the drop
        // (with a boundary warning) and leaves nothing alive. Graceful
        // drains — the other tests — invoke release exactly once.
        assert_eq!(
            runtime.stats().release_calls, 0,
            "a killed instance cannot run release-plugin"
        );
        assert_eq!(runtime.stats().instances_alive, 0);
    }

    #[test]
    fn legacy_artifact_without_release_plugin_unloads_with_warning() {
        // The pre-WIT-change Dart fixtures have no release-plugin export:
        // close still works, the boundary records the legacy unload, and
        // the registry stays clean (a warning, not a violation).
        let runtime = release_runtime(component());
        let lease = runtime.open().unwrap();
        let section = runtime
            .on_prompt(&lease, frame("legacy-session", "model-a"))
            .unwrap();
        assert!(section.contains("legacy-session"));
        runtime.close(&lease).unwrap();
        let stats = runtime.stats();
        assert_eq!(stats.instances_alive, 0);
        assert_eq!(stats.release_calls, 0, "no export, no release call");
        assert_eq!(stats.legacy_unloads, 1);
        assert!(
            runtime.diagnostics().is_empty(),
            "legacy unload is a warning on stderr, not a registry violation: {:?}",
            runtime.diagnostics()
        );
    }

    #[test]
    fn trapping_release_plugin_still_drops_the_instance() {
        // release-plugin that traps: the drop is forced, the slot recycles,
        // the counters stay consistent, and a fresh cycle works.
        let runtime = release_runtime(release_trap_component());
        let first = runtime.open().unwrap();
        runtime.close(&first).unwrap();
        assert_eq!(runtime.stats().instances_alive, 0);
        assert_eq!(
            runtime.stats().release_calls, 0,
            "the trapping call does not count as a release"
        );
        let second = runtime.open().unwrap();
        let section = runtime
            .on_prompt(&second, frame("trap-release", "model-a"))
            .unwrap();
        assert!(section.contains("run=1"), "{section:.80}");
        runtime.close(&second).unwrap();
        assert_eq!(runtime.stats().instances_alive, 0);
    }

    #[test]
    fn stale_generation_after_dispose_is_rejected_loudly() {
        let runtime = release_runtime(release_component());
        let first = runtime.open().unwrap();
        let (plugin_id, first_generation) = runtime.instance_info(&first).unwrap();
        runtime.close(&first).unwrap();
        let second = runtime.open().unwrap();
        // The second open is a reload of the same plugin id: a strictly newer
        // generation. The first lease is a tombstone at (or below) the floor.
        let (second_plugin, second_generation) = runtime.instance_info(&second).unwrap();
        assert_eq!(plugin_id, second_plugin);
        assert!(second_generation > first_generation);
        assert_eq!(
            runtime.disposed_generation_of(&first),
            Some(first_generation),
            "the disposed lease tombstones its generation"
        );
        assert!(matches!(
            runtime.on_prompt(&first, frame("stale", "model-a")),
            Err(TinaPluginError::Denied)
        ));
        assert!(
            runtime
                .diagnostics()
                .iter()
                .any(|line| line.contains("late dispatch")),
            "the stale lease is reported with its disposed generation"
        );
        // The live reload still dispatches.
        let section = runtime
            .on_prompt(&second, frame("stale", "model-b"))
            .unwrap();
        assert!(section.contains("model-b"));
        runtime.close(&second).unwrap();
    }
}
