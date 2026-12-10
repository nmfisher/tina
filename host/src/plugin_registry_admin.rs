//! The dynamic multi-plugin registry behind `tina:plugin-admin/registry`.
//!
//! Each loaded plugin gets its own [TinaPluginRuntime](crate::tina_plugin)
//! in `watching_artifact` mode (the artifact file is re-read on every
//! open), so `reload` is: close the live lease, re-open — a fresh
//! component instance whose generation advanced by exactly one (#104's
//! dispose lifecycle per entry: the guest's `release-plugin` export runs
//! on every close, counters per runtime).
//!
//! Grants are the canonical capability strings of the plugin-registry
//! design (docs/plugin-registry-design.md §2). The contract is
//! enforce-or-fail-closed: every string this host accepts is either
//! ENFORCED at a capability boundary or DECLARED-and-shape-checked;
//! everything else — including the §2 surfaces whose mediation is not
//! wired in this host build — is REFUSED (`denied`) rather than
//! accepted-but-ignored. Local-trust consent is hash-keyed and persisted
//! (§9), so the engine-side build flow can keep asking once per artifact
//! hash across sessions.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use crate::compiler_addon::{Addon, Disposition};
use crate::compile_service::{CompileService, CompileServiceConfig};
use crate::plugin_loader::{
    PluginCallFrame, PluginLimits, PluginPolicy, PluginTool, PluginFailure,
};
use crate::tina_plugin::{TinaPluginError, TinaPluginRuntime};

/// The grant the running host enforces for session context reads (design
/// §2); mapped onto the runtime's allow_read_context.
pub const ACCEPTED_GRANT: &str = "session.read-context";

/// Enforced: the authority to CALL the engine service. Threads into the
/// runtime's PluginPolicy.allow_engine_service_call (the store gate the
/// broker sits behind). This used to ride session.read-context silently;
/// it is its own grant now.
pub const ENGINE_SERVICE_CALL_GRANT: &str = "engine-service-call";

/// Declared: the standard plugin world MANDATES the engine-service
/// import, admission pins its exact shape, and the import alone carries
/// no callable authority — a plugin cannot exist without it and calling
/// it is `engine-service-call`. The string is accepted as the manifest's
/// declaration of that mandatory import.
pub const ENGINE_SERVICE_IMPORT_GRANT: &str = "engine-service-import";

/// The §2 vocabulary this host build REFUSES (fail closed): shaped
/// grants whose capability boundary does not exist here yet. A grant the
/// host cannot enforce must not mount as if it had — `network` would
/// promise mediated HTTP, `filesystem`/`session-store` would promise
/// preopens/history reads, and none of that plumbing exists plugin-side
/// in this build. They come back as accepted grants when their
/// enforcement lands.
pub const NETWORK_GRANT: &str = "network";
pub const FILESYSTEM_GRANT_PREFIX: &str = "filesystem:";
pub const SESSION_STORE_GRANT_PREFIX: &str = "session-store:";

/// The enforce-or-fail-closed admission decision for one grant string.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum GrantAdmission {
    /// Enforced by the running host at a capability boundary.
    Enforced,
    /// Declared and enforced by admission itself (shape-pinned, inert).
    Declared,
    /// Unknown, malformed, or not enforceable in this host build:
    /// refused (`denied`).
    Refused,
}

/// The single predicate `grants_are_known` and `load` both run, so the
/// consent flow can never offer a string the host would refuse (and the
/// host can never accept one the flow would not have shown).
fn grant_admission(grant: &str) -> GrantAdmission {
    match grant {
        ACCEPTED_GRANT | ENGINE_SERVICE_CALL_GRANT => GrantAdmission::Enforced,
        ENGINE_SERVICE_IMPORT_GRANT => GrantAdmission::Declared,
        NETWORK_GRANT => GrantAdmission::Refused,
        _ if grant.starts_with(FILESYSTEM_GRANT_PREFIX)
            && grant.len() > FILESYSTEM_GRANT_PREFIX.len() =>
        {
            GrantAdmission::Refused
        }
        _ if grant.starts_with(SESSION_STORE_GRANT_PREFIX)
            && matches!(
                &grant[SESSION_STORE_GRANT_PREFIX.len()..],
                "access=redacted-read" | "access=read"
            ) =>
        {
            GrantAdmission::Refused
        }
        _ => GrantAdmission::Refused,
    }
}

/// Registry capacity: each entry owns an engine + boundary; a bound keeps
/// a runaway loader from exhausting the machine.
const MAX_ENTRIES: usize = 8;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct BundledHooks {
    pub prompt: bool,
    pub input: bool,
}

struct BundledPlugin {
    runtime: TinaPluginRuntime,
    lease: String,
}

impl BundledPlugin {
    fn open(id: &str, filename: &str) -> wasmtime::Result<Self> {
        let artifact = std::env::current_exe()?.with_file_name(filename);
        let bytes = std::fs::read(&artifact).map_err(|error| {
            wasmtime::Error::msg(format!("reading {}: {error}", artifact.display()))
        })?;
        let runtime = TinaPluginRuntime::with_limits(
            crate::tina_plugin::plugin_engine()?,
            bytes,
            false,
            PluginLimits::default(),
        )?;
        let lease = runtime.open().map_err(|error| {
            wasmtime::Error::msg(format!("opening {}: {error:?}", artifact.display()))
        })?;
        let plugin = Self { runtime, lease };
        let info = plugin.runtime.instance_info(&plugin.lease);
        wasmtime::ensure!(
            info.as_ref().map(|(id, _)| id.as_str()) == Some(id),
            "{} must declare {id}",
            artifact.display()
        );
        Ok(plugin)
    }
}

impl Drop for BundledPlugin {
    fn drop(&mut self) {
        let _ = self.runtime.close(&self.lease);
    }
}

struct BundledSlot {
    filename: String,
    hooks: BundledHooks,
    instance: Mutex<Option<BundledPlugin>>,
}

impl BundledSlot {
    fn call<T>(&self, id: &str, hook: impl FnOnce(&BundledPlugin) -> Result<T, RegistryError>) -> Result<T, RegistryError> {
        let mut slot = self.instance.lock().map_err(|_| RegistryError::Failed)?;
        let plugin = match slot.as_ref() {
            Some(plugin) => plugin,
            None => slot.insert(BundledPlugin::open(id, &self.filename).map_err(|error| {
                eprintln!("tina-wasm-host: {id}: {error}");
                RegistryError::Failed
            })?),
        };
        let result = hook(plugin);
        if result.is_err() {
            slot.take();
        }
        result
    }
}

#[derive(Clone)]
struct Entry {
    runtime: Arc<TinaPluginRuntime>,
    lease: String,
    plugin_id: String,
    artifact: PathBuf,
    sha256: String,
    origin: String,
    grants: Vec<String>,
}

/// Why a registry operation failed; maps onto the WIT error variants.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RegistryError {
    Denied,
    Unavailable,
    Failed,
    /// No Dart toolchain at all: the compiler add-on is not installed and
    /// no dev flags are set. The engine flow offers the consented download
    /// (`compiler-install-info` + `install-compiler`).
    CompilerInstallRequired,
}

impl From<TinaPluginError> for RegistryError {
    fn from(error: TinaPluginError) -> Self {
        match error {
            TinaPluginError::Denied => RegistryError::Denied,
            TinaPluginError::Unavailable => RegistryError::Unavailable,
            TinaPluginError::Busy | TinaPluginError::Failed => RegistryError::Failed,
        }
    }
}

impl std::fmt::Display for RegistryError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            RegistryError::Denied => write!(f, "denied"),
            RegistryError::Unavailable => write!(f, "unavailable"),
            RegistryError::Failed => write!(f, "failed"),
            RegistryError::CompilerInstallRequired => {
                write!(f, "compiler-install-required")
            }
        }
    }
}

/// One entry of [MultiPluginRegistry::list].
#[derive(Clone, Debug)]
pub struct PluginEntry {
    pub id: String,
    pub plugin_id: String,
    pub generation: u64,
    pub open: bool,
    pub origin: String,
    pub artifact_hash: String,
}

/// One trusted compile through [CompileService].
pub struct RegistryCompileOutcome {
    pub artifact: PathBuf,
    pub sha256: String,
}

/// The local-trust consent book: hash-keyed and durable under the CLI's
/// plugin cache (~/.tina/plugins/local-consent.json by default, the
/// --plugin-consent-file flag overrides) — never a temp dir, so a
/// remembered decision survives reboots. The file format is the same
/// JSON shape `LocalPluginConsent` writes (`{consented: [hash...]}`),
/// so the front end and the host agree on one book.
/// end and the host agree on one book.
pub struct ConsentStore {
    file: PathBuf,
    inner: Mutex<Vec<String>>,
}

impl ConsentStore {
    pub fn open(file: PathBuf) -> Self {
        let stored = std::fs::read(&file)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok())
            .and_then(|value| {
                value.get("consented").and_then(|list| list.as_array()).map(|list| {
                    list.iter()
                        .filter_map(|item| item.as_str().map(str::to_owned))
                        .collect::<Vec<_>>()
                })
            })
            .unwrap_or_default();
        Self {
            file,
            inner: Mutex::new(stored),
        }
    }

    pub fn consented(&self, hash: &str) -> bool {
        self.inner.lock().map(|book| book.iter().any(|h| h == hash)).unwrap_or(false)
    }

    pub fn remember(&self, hash: &str) {
        let Ok(mut book) = self.inner.lock() else {
            return;
        };
        if book.iter().any(|h| h == hash) {
            return;
        }
        book.push(hash.to_owned());
        book.sort();
        if let Some(parent) = self.file.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let document = serde_json::json!({ "consented": book.clone() });
        let _ = std::fs::write(&self.file, document.to_string());
    }
}

pub struct MultiPluginRegistry {
    // Catalog-managed, so the admin's iteration over user mounts cannot
    // dispatch it a second time. Instantiate only when the catalog selects it.
    bundled: Mutex<BTreeMap<String, Arc<BundledSlot>>>,
    entries: Mutex<BTreeMap<String, Entry>>,
    consent: ConsentStore,
    compile: Mutex<Option<CompileService>>,
    /// The service's configuration, kept so the service can be rebuilt when
    /// the compiler add-on resolves (discovered or installed): the library
    /// path is the only field that changes.
    compile_config: Option<CompileServiceConfig>,
    /// The compiler add-on (what the host expects, where it lives): set by
    /// the runner from the baked expectation; tests set it explicitly.
    addon: Mutex<Option<Addon>>,
    /// The directories a mounted ARTIFACT may live in: the host build
    /// output dir and the plugin cache. Empty disables the check (tests).
    allowed_artifact_roots: Vec<PathBuf>,
}

/// What the engine's consent flow needs to know before asking the human
/// (the WIT `compiler-installation` record).
#[derive(Clone, Debug)]
pub struct CompilerInstallInfo {
    /// A library is on disk (verified or stale).
    pub installed: bool,
    /// On disk but not matching the baked digest: replaced without asking.
    pub stale: bool,
    pub tag: String,
    pub size_bytes: u64,
    pub url: String,
}

impl MultiPluginRegistry {
    /// The compile service mounts when the launch configuration names the
    /// toolchain; without it `compile` answers `unavailable` and every
    /// other function still works for pre-built artifacts.
    pub fn new(
        consent_file: PathBuf,
        compile: Option<CompileServiceConfig>,
    ) -> Self {
        // The build output dir of the configured service is an allowed
        // artifact root; the CLI plugin cache is the other one.
        let mut allowed_artifact_roots = Vec::new();
        if let Some(config) = &compile {
            allowed_artifact_roots.push(config.work_root.join("out"));
        }
        let home = std::env::var("HOME").unwrap_or_else(|_| ".".into());
        allowed_artifact_roots
            .push(PathBuf::from(home).join(".tina/plugins"));
        Self {
            bundled: Mutex::new(BTreeMap::new()),
            entries: Mutex::new(BTreeMap::new()),
            consent: ConsentStore::open(consent_file),
            compile: Mutex::new(compile.clone().map(CompileService::new)),
            compile_config: compile,
            addon: Mutex::new(None),
            allowed_artifact_roots,
        }
    }

    /// Called only by the engine catalog. Mountable plugins have no registry import.
    pub fn declare_bundled(
        &self,
        id: &str,
        filename: &str,
        hooks: BundledHooks,
    ) -> Result<(), RegistryError> {
        if id.is_empty()
            || id.contains("__")
            || !filename.ends_with(".component.wasm")
            || Path::new(filename).file_name().and_then(|name| name.to_str()) != Some(filename)
            || filename.contains('\\')
        {
            return Err(RegistryError::Denied);
        }
        // Share load's lock order. A user mount and a catalog declaration
        // racing for the same id cannot both acquire it.
        let entries = self.entries.lock().map_err(|_| RegistryError::Failed)?;
        if entries.contains_key(id) {
            return Err(RegistryError::Denied);
        }
        let mut catalog = self.bundled.lock().map_err(|_| RegistryError::Failed)?;
        if let Some(slot) = catalog.get(id) {
            if slot.filename != filename || slot.hooks != hooks {
                return Err(RegistryError::Denied);
            }
            return Ok(());
        }
        catalog.insert(id.to_owned(), Arc::new(BundledSlot {
            filename: filename.to_owned(),
            hooks,
            instance: Mutex::new(None),
        }));
        Ok(())
    }

    fn bundled_slot(&self, id: &str) -> Result<Option<Arc<BundledSlot>>, RegistryError> {
        Ok(self.bundled.lock().map_err(|_| RegistryError::Failed)?.get(id).cloned())
    }

    /// The compiler add-on: what this host expects and where it lives.
    pub fn with_addon(mut self, addon: Addon) -> Self {
        self.addon = Mutex::new(Some(addon));
        self
    }

    /// Whether the compile service runs the add-on path (no dev toolchain).
    fn uses_addon(config: &CompileServiceConfig) -> bool {
        config.dart_sdk.as_os_str().is_empty()
    }

    /// The service with [library] as its compiler add-on.
    fn set_compiler_library(&self, library: PathBuf) {
        let Some(mut config) = self.compile_config.clone() else {
            return;
        };
        config.compiler_library = Some(library);
        *self.compile.lock().expect("compile mutex") = Some(CompileService::new(config));
    }

    /// Before an add-on-path compile: make sure the service has a library.
    /// A verified one on disk is used as is; a stale one (installed, but
    /// not this host's digest — tina updated) is replaced without asking,
    /// since the user consented to having the add-on when they installed
    /// it; an absent one is the `CompilerInstallRequired` the engine turns
    /// into the consent prompt. No add-on configured: the same answer.
    fn ensure_compiler(&self) -> Result<(), RegistryError> {
        let config = self.compile_config.as_ref();
        let Some(config) = config else {
            return Err(RegistryError::Unavailable);
        };
        if !Self::uses_addon(config) || config.compiler_library.is_some() {
            return Ok(());
        }
        // The template may predate a resolved library: ask the live service.
        {
            let compile = self.compile.lock().expect("compile mutex");
            if compile
                .as_ref()
                .is_some_and(|service| service.config().compiler_library.is_some())
            {
                return Ok(());
            }
        }
        let addon = self.addon.lock().expect("addon mutex").clone();
        let Some(addon) = addon else {
            return Err(RegistryError::CompilerInstallRequired);
        };
        match addon.discover() {
            Disposition::Ready(library) => {
                eprintln!(
                    "tina-wasm-host: compiler add-on {} (verified, tag {})",
                    library.display(),
                    addon.expectation.tag
                );
                self.set_compiler_library(library);
                Ok(())
            }
            Disposition::Stale(stale) => {
                eprintln!(
                    "tina-wasm-host: compiler add-on {} is stale (not this host's {}); replacing it",
                    stale.display(),
                    addon.expectation.tag
                );
                self.install_locked(&addon).map(|_| ())
            }
            Disposition::Absent => Err(RegistryError::CompilerInstallRequired),
        }
    }

    fn install_locked(&self, addon: &Addon) -> Result<CompilerInstallInfo, RegistryError> {
        let dir = addon.install_dir();
        eprintln!(
            "tina-wasm-host: installing the Dart compiler add-on {} ({} bytes gzipped) into {}",
            addon.expectation.tag,
            addon.expectation.size,
            dir.display()
        );
        let library = addon
            .install_with(&dir, |url, to, max| crate::compiler_addon::fetch_blocking(url, to, max))
            .map_err(|error| {
                eprintln!("tina-wasm-host: compiler add-on install failed: {error}");
                RegistryError::Failed
            })?;
        eprintln!("tina-wasm-host: compiler add-on installed at {}", library.display());
        self.set_compiler_library(library);
        Ok(self.compiler_install_info())
    }

    /// Whether the standard compile path has a toolchain that is not the
    /// add-on: a dev SDK (`dart_sdk`, the dev flags) or a library the
    /// runner named for it (`--plugin-compile-lib`). The template config
    /// is what tells: a library the registry itself resolved from the
    /// add-on on disk lives in the service's config, not the template's,
    /// and that add-on's state is still what `installed`/`stale` report.
    fn standard_path_has_non_addon_toolchain(&self) -> bool {
        let Some(config) = self.compile_config.as_ref() else {
            return false;
        };
        !Self::uses_addon(config) || config.compiler_library.is_some()
    }

    /// The WIT `compiler-install-info` function: what is on disk and
    /// what `install-compiler` would download. Cheap (a file digest),
    /// never installs.
    ///
    /// `installed` means "the standard compile path has its toolchain".
    /// A host with a dev SDK or a named library has one without the add-on,
    /// and reports `installed: true` whatever the add-on's state: the
    /// engine reads "no toolchain" off `installed == false` after a
    /// failed compile, and a genuine failure on such a host (a Dart
    /// syntax error) must not read as that — the download it would offer
    /// could not help. Only the add-on path reports the add-on's state.
    pub fn compiler_install_info(&self) -> CompilerInstallInfo {
        let addon = self.addon.lock().expect("addon mutex").clone();
        if self.standard_path_has_non_addon_toolchain() {
            let expectation = addon.as_ref().map(|addon| &addon.expectation);
            return CompilerInstallInfo {
                installed: true,
                stale: false,
                tag: expectation.map(|e| e.tag.clone()).unwrap_or_default(),
                size_bytes: expectation.map(|e| e.size).unwrap_or(0),
                url: expectation.map(|e| e.url.clone()).unwrap_or_default(),
            };
        }
        let Some(addon) = addon else {
            return CompilerInstallInfo {
                installed: false,
                stale: false,
                tag: String::new(),
                size_bytes: 0,
                url: String::new(),
            };
        };
        let (installed, stale) = match addon.discover() {
            Disposition::Ready(_) => (true, false),
            Disposition::Stale(_) => (true, true),
            Disposition::Absent => (false, false),
        };
        CompilerInstallInfo {
            installed,
            stale,
            tag: addon.expectation.tag.clone(),
            size_bytes: addon.expectation.size,
            url: addon.expectation.url.clone(),
        }
    }

    /// The WIT `install-compiler`: download, verify and decompress the
    /// add-on (the caller asked the human first unless `stale`), then make
    /// it the compile service's library.
    pub fn install_compiler(&self) -> Result<CompilerInstallInfo, RegistryError> {
        let addon = self.addon.lock().expect("addon mutex").clone();
        let Some(addon) = addon else {
            return Err(RegistryError::Unavailable);
        };
        self.install_locked(&addon)
    }

    /// Overrides the allowed artifact roots (test seam; production uses
    /// the build out dir + the plugin cache).
    pub fn with_allowed_artifact_roots(mut self, roots: Vec<PathBuf>) -> Self {
        self.allowed_artifact_roots = roots;
        self
    }

    pub fn consented(&self, hash: &str) -> bool {
        self.consent.consented(hash)
    }

    /// Whether a grants list is fully admissible to this host (the
    /// predicate the engine's consent flow calls BEFORE asking the
    /// human). True means every string is enforced or declared here; a
    /// refused string (including the §2 surfaces without enforcement
    /// plumbing) answers false, so the ask never promises a capability
    /// the host would then refuse at load.
    pub fn grants_are_known(&self, grants: &[String]) -> bool {
        grants
            .iter()
            .all(|grant| grant_admission(grant) != GrantAdmission::Refused)
    }

    pub fn remember_consent(&self, hash: &str) {
        self.consent.remember(hash);
    }

    /// The trusted compile: runs the hook-free pipeline as host-controlled
    /// subprocesses. Blocking; call under `spawn_blocking`.
    pub fn compile(&self, source_dir: &Path) -> Result<RegistryCompileOutcome, RegistryError> {
        self.compile_inner(source_dir, false).map(|outcome| RegistryCompileOutcome {
            artifact: outcome.0,
            sha256: outcome.1,
        })
    }

    /// Every tool the mounted plugins declare, namespaced `<id>__<name>`
    /// (the loop surface's collision-proof names).
    ///
    /// Fault isolation: entries are snapshotted and called one by one
    /// OUTSIDE the entries lock, and one entry's failure (a trap retires
    /// its Store inside the boundary) skips only that entry — loud in the
    /// host log — instead of failing the whole listing and blinding the
    /// loop to every other plugin's tools.
    pub fn list_tools(&self) -> Result<Vec<(String, PluginTool)>, RegistryError> {
        let snapshot: Vec<(String, Arc<TinaPluginRuntime>, String)> = {
            let entries = self.entries.lock().map_err(|_| RegistryError::Failed)?;
            entries
                .iter()
                .map(|(id, entry)| (id.clone(), entry.runtime.clone(), entry.lease.clone()))
                .collect()
        };
        let mut tools = Vec::new();
        for (id, runtime, lease) in snapshot {
            match runtime.boundary_list_tools(&lease) {
                Ok(entry_tools) => {
                    for tool in entry_tools {
                        tools.push((format!("{id}__{}", tool.name), tool));
                    }
                }
                Err(error) => {
                    eprintln!(
                        "tina-wasm-host: plugin {id} list-tools failed (its tools \
                         are hidden this turn, other plugins unaffected): {error}"
                    );
                }
            }
        }
        Ok(tools)
    }

    /// Executes the namespaced tool: routes back into the entry that owns
    /// it. Tool-level errors stay content-shaped; a guest trap surfaces as
    /// `failed`. The namespaced name splits on the FIRST `__`, which is
    /// unambiguous because `load` reserves `__` in registry ids — a tool
    /// NAME may still carry `__` freely (the remainder rides after the
    /// first separator).
    pub fn execute_tool(
        &self,
        namespaced_name: &str,
        args_json: &str,
    ) -> Result<std::result::Result<String, PluginFailure>, RegistryError> {
        let (id, plain_name) = namespaced_name
            .split_once("__")
            .ok_or(RegistryError::Failed)?;
        let runtime = {
            let entries = self.entries.lock().map_err(|_| RegistryError::Failed)?;
            entries
                .get(id)
                .map(|entry| (entry.runtime.clone(), entry.lease.clone()))
                .ok_or(RegistryError::Failed)?
        };
        let (runtime, lease) = runtime;
        runtime
            .boundary_execute_tool(&lease, plain_name, args_json)
            .map_err(|error| {
                eprintln!("tina-wasm-host: plugin execute-tool failed: {error}");
                RegistryError::Failed
            })
    }

    /// The consented rare path for NON-standard WIT worlds: runs witgen.
    /// Refused (`unavailable`) unless the host launched with
    /// `--plugin-compile-allow-custom-wit`; the engine additionally asks
    /// humanOnly before calling this.
    pub fn compile_custom(&self, source_dir: &Path) -> Result<RegistryCompileOutcome, RegistryError> {
        let compile = self.compile.lock().map_err(|_| RegistryError::Failed)?;
        let Some(compile) = compile.as_ref() else {
            return Err(RegistryError::Unavailable);
        };
        if !compile.config().allow_custom_wit {
            return Err(RegistryError::Unavailable);
        }
        let work = compile.config().work_root.join("out");
        std::fs::create_dir_all(&work).map_err(|_| RegistryError::Failed)?;
        let source_name = source_dir
            .file_name()
            .map(|name| name.to_string_lossy().into_owned())
            .unwrap_or_else(|| "plugin".into());
        let output = work.join(format!("{source_name}.component.wasm"));
        let outcome = compile
            .compile_custom(source_dir, &output)
            .map_err(|failure| {
                eprintln!("tina-wasm-host: plugin compile-custom failed: {failure}");
                RegistryError::Failed
            })?;
        eprintln!(
            "tina-wasm-host: plugin compile-custom ok in {:?} ({})",
            outcome.duration,
            outcome.steps.join("; ")
        );
        Ok(RegistryCompileOutcome {
            artifact: outcome.artifact,
            sha256: outcome.sha256,
        })
    }

    fn compile_inner(
        &self,
        source_dir: &Path,
        force_witgen: bool,
    ) -> Result<(PathBuf, String), RegistryError> {
        self.ensure_compiler()?;
        let compile = self.compile.lock().map_err(|_| RegistryError::Failed)?;
        let Some(compile) = compile.as_ref() else {
            return Err(RegistryError::Unavailable);
        };
        // The output lands next to the source under a host-owned build
        // root: deterministic, and the engine only ever receives the path
        // back.
        let work = compile.config().work_root.join("out");
        std::fs::create_dir_all(&work).map_err(|_| RegistryError::Failed)?;
        let source_name = source_dir
            .file_name()
            .map(|name| name.to_string_lossy().into_owned())
            .unwrap_or_else(|| "plugin".into());
        let output = work.join(format!("{source_name}.component.wasm"));
        let outcome = compile
            .compile_inner(source_dir, &output, force_witgen)
            .map_err(|failure| {
                eprintln!("tina-wasm-host: plugin compile failed: {failure}");
                if failure.custom_world_required {
                    RegistryError::Denied
                } else if failure.compiler_missing {
                    RegistryError::CompilerInstallRequired
                } else {
                    RegistryError::Failed
                }
            })?;
        eprintln!(
            "tina-wasm-host: plugin compile ok in {:?} ({})",
            outcome.duration,
            outcome.steps.join("; ")
        );
        Ok((outcome.artifact, outcome.sha256))
    }

    /// Mounts [artifact] under [id]. The artifact is re-read from disk on
    /// every open/reload, so a rebuilt file is picked up without a new
    /// `load`.
    ///
    /// [id] must not contain `__` (and must not be empty): it is the LEFT
    /// side of the `<id>__<tool-name>` loop namespace, split on the FIRST
    /// `__` in `execute_tool`. A caller-chosen id carrying the separator
    /// would make `a__b` + tool `c` and `a` + tool `b__c` produce the same
    /// loop name — the separator is therefore reserved for the host, and
    /// a violating id fails the mount (`Failed`: a naming matter, not a
    /// permissions one).
    pub fn load(
        &self,
        id: &str,
        artifact: &Path,
        grants: &[String],
        origin: &str,
    ) -> Result<PluginEntry, RegistryError> {
        if id.is_empty() || id.contains("__") {
            eprintln!(
                "tina-wasm-host: plugin load: id {id:?} is not a valid registry \
                 id (must be non-empty and free of \"__\": it namespaces the \
                 plugin's loop tools)"
            );
            return Err(RegistryError::Failed);
        }
        for grant in grants {
            match grant_admission(grant) {
                GrantAdmission::Enforced | GrantAdmission::Declared => {}
                GrantAdmission::Refused => {
                    eprintln!(
                        "tina-wasm-host: plugin load: grant {grant:?} refused \
                         (unknown, malformed, or not enforced by this host \
                         build — the network/filesystem/session-store \
                         mediation is not wired plugin-side yet): fail closed"
                    );
                    return Err(RegistryError::Denied);
                }
            }
        }
        let read_context = grants.iter().any(|grant| grant == ACCEPTED_GRANT);
        // Enforcement at the capability boundaries this build has:
        // - session.read-context gates the session broker (below);
        // - engine-service-call gates the engine-service store gate;
        // - engine-service-import is structural (world-mandated, inert,
        //   shape-pinned by admission) and always allowed here;
        // - network/filesystem/session-store never reach this point
        //   (refused above, not accepted-but-unenforced).
        let policy = PluginPolicy {
            allow_engine_service_import: true,
            // The engine-service store gate opens for the stand-alone
            // call grant OR for session.read-context: the context broker
            // sits BEHIND the engine-service import, so a read-context
            // plugin must be able to call it — the broker still gates
            // the requests themselves. The boot-time runtime ties these
            // the same way (TinaPluginRuntime::with_policy); the
            // registry path must not disagree.
            allow_engine_service_call: read_context
                || grants
                    .iter()
                    .any(|grant| grant == ENGINE_SERVICE_CALL_GRANT),
        };
        // The artifact-root gate: `is_within` fails CLOSED (an
        // uncanonicalizable path is never provably inside). It only
        // answers for an artifact that RESOLVES: a missing artifact must
        // surface as the read failure below (Failed), not a permissions
        // answer.
        if !self.allowed_artifact_roots.is_empty()
            && artifact.exists()
            && !self.allowed_artifact_roots.iter().any(|root| {
                crate::compile_service::is_within(artifact, root)
            })
        {
            eprintln!(
                "tina-wasm-host: plugin load: artifact {:?} is outside the \
                 build/cache roots",
                artifact
            );
            return Err(RegistryError::Denied);
        }
        let bytes = std::fs::read(artifact)
            .map_err(|error| {
                eprintln!("tina-wasm-host: plugin load: reading {artifact:?}: {error}");
                RegistryError::Failed
            })?;
        crate::plugin_loader::verify_embedder_abi(&bytes)
            .map_err(|error| {
                eprintln!("tina-wasm-host: plugin load: {error}");
                RegistryError::Failed
            })?;
        let sha256 = {
            use sha2::{Digest, Sha256};
            let digest = Sha256::digest(&bytes);
            digest.iter().map(|byte| format!("{byte:02x}")).collect::<String>()
        };
        // The entries lock is held across the capacity/duplicate checks,
        // the mount and the insert: two concurrent load() calls with the
        // same id must not both pass the duplicate check (TOCTOU).
        let mut entries = self.entries.lock().map_err(|_| RegistryError::Failed)?;
        if self.bundled_slot(id)?.is_some() {
            return Err(RegistryError::Denied);
        }
        if entries.len() >= MAX_ENTRIES {
            return Err(RegistryError::Failed);
        }
        if entries.contains_key(id) {
            eprintln!("tina-wasm-host: plugin load: id {id} is already loaded");
            return Err(RegistryError::Failed);
        }
        let runtime = Arc::new(TinaPluginRuntime::watching_with_policy(
            crate::tina_plugin::plugin_engine()
                .map_err(|_| RegistryError::Failed)?,
            artifact.to_path_buf(),
            policy,
            read_context,
            PluginLimits::default(),
        )
        .map_err(|error| {
            eprintln!("tina-wasm-host: plugin load: mounting failed: {error}");
            RegistryError::Failed
        })?);
        let lease = runtime.open().map_err(|error| {
            eprintln!("tina-wasm-host: plugin load: open failed: {error:?}");
            RegistryError::from(error)
        })?;
        let (plugin_id, generation) = runtime
            .instance_info(&lease)
            .ok_or(RegistryError::Failed)?;
        let entry = Entry {
            runtime,
            lease,
            plugin_id,
            artifact: artifact.to_path_buf(),
            sha256,
            origin: origin.to_owned(),
            grants: grants.to_vec(),
        };
        let view = PluginEntry {
            id: id.to_owned(),
            plugin_id: entry.plugin_id.clone(),
            generation,
            open: true,
            origin: entry.origin.clone(),
            artifact_hash: entry.sha256.clone(),
        };
        entries.insert(id.to_owned(), entry);
        Ok(view)
    }

    /// Closes the live lease (the #104 dispose lifecycle: the guest's
    /// release-plugin export runs) and drops the entry.
    pub fn unload(&self, id: &str) -> Result<(), RegistryError> {
        let entry = self.remove(id)?;
        entry
            .runtime
            .close(&entry.lease)
            .map_err(RegistryError::from)
    }

    /// Fresh instance from the current artifact bytes: close, re-open, and
    /// this plugin's generation must advance by exactly one.
    pub fn reload(&self, id: &str) -> Result<PluginEntry, RegistryError> {
        let old = {
            let entries = self.entries.lock().map_err(|_| RegistryError::Failed)?;
            entries.get(id).cloned().ok_or(RegistryError::Failed)
        }?;
        let (_, old_generation) = old
            .runtime
            .instance_info(&old.lease)
            .ok_or(RegistryError::Failed)?;
        old.runtime.close(&old.lease).map_err(RegistryError::from)?;
        // If the re-open fails, roll back cleanly: the entry must not
        // linger holding a revoked lease (that would poison list()).
        let lease = match old.runtime.open() {
            Ok(lease) => lease,
            Err(error) => {
                let mut entries =
                    self.entries.lock().map_err(|_| RegistryError::Failed)?;
                entries.remove(id);
                return Err(RegistryError::from(error));
            }
        };
        let (plugin_id, generation) = old
            .runtime
            .instance_info(&lease)
            .ok_or(RegistryError::Failed)?;
        if generation != old_generation + 1 {
            eprintln!(
                "tina-wasm-host: plugin reload: generation of {id} did not \
                 advance ({old_generation} -> {generation})"
            );
            return Err(RegistryError::Failed);
        }
        // The artifact file may have been rebuilt under the same path:
        // re-hash it so the entry reports the live bytes.
        let sha256 = {
            let bytes = std::fs::read(&old.artifact)
                .map_err(|_| RegistryError::Failed)?;
            use sha2::{Digest, Sha256};
            let digest = Sha256::digest(&bytes);
            digest.iter().map(|byte| format!("{byte:02x}")).collect::<String>()
        };
        let mut entries = self.entries.lock().map_err(|_| RegistryError::Failed)?;
        let entry = entries.get_mut(id).ok_or(RegistryError::Failed)?;
        entry.lease = lease;
        entry.plugin_id = plugin_id.clone();
        entry.sha256 = sha256.clone();
        let view = PluginEntry {
            id: id.to_owned(),
            plugin_id,
            generation,
            open: true,
            origin: entry.origin.clone(),
            artifact_hash: sha256,
        };
        Ok(view)
    }

    /// Every mounted plugin, ordered by registry id.
    pub fn list(&self) -> Result<Vec<PluginEntry>, RegistryError> {
        let entries = self.entries.lock().map_err(|_| RegistryError::Failed)?;
        let mut views = Vec::new();
        for (id, entry) in entries.iter() {
            // A dead lease reports closed instead of failing the whole
            // listing (the reload rollback should prevent this; defense
            // in depth). `open` is the LIVE lease state — hardcoding
            // true made every entry look mounted even after its lease
            // died.
            let live = entry.runtime.instance_info(&entry.lease);
            let open = live.is_some();
            views.push(PluginEntry {
                id: id.clone(),
                plugin_id: live
                    .as_ref()
                    .map(|(plugin_id, _)| plugin_id.clone())
                    .unwrap_or_else(|| entry.plugin_id.clone()),
                generation: live.map(|(_, generation)| generation).unwrap_or(0),
                open,
                origin: entry.origin.clone(),
                artifact_hash: entry.sha256.clone(),
            });
        }
        Ok(views)
    }

    /// Runs the plugin's prompt hook with the given input context.
    /// Blocking; call under `spawn_blocking`.
    pub fn prompt(
        &self,
        id: &str,
        frame: PluginCallFrame,
    ) -> Result<String, RegistryError> {
        if let Some(slot) = self.bundled_slot(id)? {
            if !slot.hooks.prompt {
                return Err(RegistryError::Denied);
            }
            return slot.call(id, |plugin| {
                plugin.runtime.on_prompt(&plugin.lease, frame).map_err(RegistryError::from)
            });
        }
        let runtime = {
            let entries = self.entries.lock().map_err(|_| RegistryError::Failed)?;
            entries
                .get(id)
                .map(|entry| (entry.runtime.clone(), entry.lease.clone()))
                .ok_or(RegistryError::Failed)?
        };
        let (runtime, lease) = runtime;
        runtime.on_prompt(&lease, frame).map_err(RegistryError::from)
    }

    /// Only a catalog entry authorized for input receives message text.
    pub fn on_input(&self, id: &str, text: String) -> Result<Option<String>, RegistryError> {
        let slot = self.bundled_slot(id)?.ok_or(RegistryError::Denied)?;
        if !slot.hooks.input {
            return Err(RegistryError::Denied);
        }
        slot.call(id, |plugin| {
            plugin.runtime.on_input(&plugin.lease, text).map_err(|error| {
                eprintln!("tina-wasm-host: {id}: {error}");
                RegistryError::Failed
            })
        })
    }

    /// The lease a live entry carries (host debug surface).
    pub fn lease_of(&self, id: &str) -> Option<String> {
        self.entries
            .lock()
            .ok()
            .and_then(|entries| entries.get(id).map(|entry| entry.lease.clone()))
    }

    fn remove(&self, id: &str) -> Result<Entry, RegistryError> {
        let mut entries = self.entries.lock().map_err(|_| RegistryError::Failed)?;
        entries.remove(id).ok_or(RegistryError::Failed)
    }
}

#[cfg(test)]
mod grants_enforcement {
    use super::*;

    fn scratch_root(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "tina-grants-enforcement-{label}-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("scratch dir");
        dir
    }

    /// The grant -> PluginPolicy -> store gate wiring: the gate opens for
    /// the stand-alone `engine-service-call` grant AND for
    /// `session.read-context` — the context broker sits BEHIND the
    /// engine-service import, so a read-context plugin must be able to
    /// call it (the broker still gates the requests themselves; the
    /// boot-time runtime ties the keys the same way). The meaningful
    /// negative: NO grants leaves the gate closed. The boundary behavior
    /// behind the gate (a call with the gate closed answers `denied`
    /// before the broker is ever consulted) lives in the engine-service
    /// binding; on toolchain machines the slice e2e exercises it end to
    /// end, and here the wiring `grants -> PluginPolicy -> store gate` is
    /// pinned directly.
    #[test]
    fn engine_service_call_grant_opens_the_store_gate() {
        let root = scratch_root("call-gate");
        let artifact = root.join("greet.component.wasm");
        std::fs::write(
            &artifact,
            include_bytes!("../testdata/wasm_author_slice/greet.component.wasm"),
        )
        .expect("fixture artifact");
        let registry = MultiPluginRegistry::new(root.join("consent.json"), None)
            .with_allowed_artifact_roots(vec![root.clone()]);

        registry
            .load(
                "no-call",
                &artifact,
                &["session.read-context".to_string()],
                "local",
            )
            .expect("read-context-only mounts");
        registry
            .load(
                "with-call",
                &artifact,
                &[
                    "session.read-context".to_string(),
                    "engine-service-call".to_string(),
                ],
                "local",
            )
            .expect("call grant mounts");
        registry
            .load("bare", &artifact, &[], "local")
            .expect("no grants mounts");

        let entries = registry.entries.lock().expect("entries");
        for (id, expected) in
            [("no-call", true), ("with-call", true), ("bare", false)]
        {
            let entry = entries.get(id).expect("entry mounted");
            assert_eq!(
                entry.runtime.allows_engine_service_call(&entry.lease),
                Some(expected),
                "{id}: read-context or the call grant opens the gate; \
                 no grants keeps it closed"
            );
        }
        drop(entries);

        registry.unload("no-call").ok();
        registry.unload("with-call").ok();
        registry.unload("bare").ok();
        std::fs::remove_dir_all(&root).ok();
    }
}
