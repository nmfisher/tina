use std::{
    fs,
    io::Write,
    // `AsyncWrite`'s methods take `Pin<&mut Self>`.
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    task::{Context, Poll},
};

use serde::Serialize;
use serde_json::value::RawValue;
use wasmtime::{
    Result,
    Store,
    StoreContextMut,
    WasmBacktrace,
    component::{Component, Linker, Val},
    // Only the `with_context` extension is needed; `Context` would collide
    // with `std::task::Context` below.
    error::Context as _,
};
use wasmtime_wasi::{ResourceTable, WasiCtx, WasiCtxBuilder, WasiCtxView, WasiView, p3};


use crate::policy;
use crate::tina_plugin;

// ---- boot-phase wall-clock tracing ------------------------------------
//
// The packaged host pays real seconds at boot (Cranelift compiling the
// embedded components, guest boot inside `invoke-test(0)`), and the fix
// work needs those seconds attributed to phases. With
// `TINA_WASM_BOOT_TRACE=1` every phase boundary below eprintln's one line
// to stderr: `tina-wasm-host: boot phase <name> +<delta> ms (total
// <since-start> ms)`. The first mark anchors t0, so "total" is time from
// the first mark (main entry), not process exec - the exec+loader cost
// belongs to the externally measured wall clock, not the phases.
// Disabled by default: one env lookup per mark, nothing else.

static BOOT_T0: std::sync::OnceLock<std::time::Instant> = std::sync::OnceLock::new();
static BOOT_LAST: std::sync::Mutex<Option<std::time::Instant>> = std::sync::Mutex::new(None);

pub fn boot_trace_enabled() -> bool {
    std::env::var_os("TINA_WASM_BOOT_TRACE").is_some_and(|value| value != "0")
}

pub fn boot_mark(phase: &str) {
    let now = std::time::Instant::now();
    let t0 = *BOOT_T0.get_or_init(|| now);
    if !boot_trace_enabled() {
        return;
    }
    let mut last = BOOT_LAST.lock().unwrap();
    let previous = last.unwrap_or(t0);
    eprintln!(
        "tina-wasm-host: boot phase {phase:<28} +{:6} ms (total {:6} ms)",
        (now - previous).as_millis(),
        (now - t0).as_millis()
    );
    *last = Some(now);
}

/// The precompiled-twin gate. `TINA_WASM_AOT=0` disables deserialize and
/// forces the compile path - the diagnosis hatch that separates a
/// deserialize/mmap problem from a codegen problem without rebuilding
/// (see the macOS arm64 wedge investigation on f37a247).
pub fn aot_bytes(precompiled: &'static [u8]) -> Option<&'static [u8]> {
    if std::env::var_os("TINA_WASM_AOT").is_some_and(|v| v == "0") {
        eprintln!(
            "tina-wasm-host: TINA_WASM_AOT=0 - skipping the precompiled \
             artifact; compiling from the embedded component"
        );
        return None;
    }
    (!precompiled.is_empty()).then_some(precompiled)
}

/// A read-only config snapshot, with the selected credential held separately.
#[derive(Debug)]
struct ConfigMount {
    directory: tempfile::TempDir,
    token: Option<(String, String)>,
}

#[cfg(test)]
fn discover_config_mount(home: &std::path::Path) -> Result<ConfigMount, String> {
    stage_config(&home.join(".tina").join("config"))
}

fn stage_config(source: &std::path::Path) -> Result<ConfigMount, String> {
    let friendly = || {
        format!(
            "no tina config found at {} - run tina once to create one, or pass --config-file=<path>",
            source.display()
        )
    };
    if !fs::metadata(source).map_err(|_| friendly())?.is_file() {
        return Err(friendly());
    }
    let raw = fs::read_to_string(source)
        .map_err(|e| format!("could not read {}: {e}", source.display()))?;
    let token = inline_provider_token(&raw);
    let mut parsed: toml::Table = toml::from_str(&raw)
        .map_err(|_| format!("invalid TOML in {}", source.display()))?;
    let mut changed = parsed.remove("mcp").is_some();
    if let Some(providers) = parsed.get_mut("providers").and_then(toml::Value::as_table_mut) {
        for provider in providers.iter_mut().filter_map(|(_, value)| value.as_table_mut()) {
            changed |= provider.remove("api_key").is_some();
            changed |= provider.remove("auth_token").is_some();
        }
    }
    if let Some(tools) = parsed.get_mut("plugin_config")
        .and_then(toml::Value::as_table_mut)
        .and_then(|plugins| plugins.get_mut("tina/tools"))
        .and_then(toml::Value::as_table_mut)
    {
        changed |= tools.remove("command_environment").is_some();
    }
    let contents = if changed { toml::to_string(&parsed).map_err(|e| e.to_string())? } else { raw };
    let directory = private_mount("tina-config-").tempdir()
        .map_err(|e| format!("could not create private config snapshot: {e}"))?;
    let mount = directory.path();
    fs::write(mount.join("config"), contents)
        .map_err(|e| format!("could not write config snapshot: {e}"))?;

    // The provider catalog uses this public metadata from its normal home path.
    if let Some(parent) = source.parent() {
        let cache = parent.join("cache").join("models.dev.providers.json");
        if fs::metadata(&cache).is_ok_and(|meta| meta.is_file()) {
            let cache_dir = mount.join(".tina").join("cache");
            fs::create_dir_all(&cache_dir).map_err(|e| e.to_string())?;
            fs::copy(cache, cache_dir.join("models.dev.providers.json"))
                .map_err(|e| e.to_string())?;
        }
    }
    Ok(ConfigMount { directory, token })
}

/// Whether a session needs the user's tina config (`~/.tina/config`, or
/// `--config-file`).
///
/// The two entry points differ on purpose:
///
/// * the packaged host boots an engine session like native tina, so a
///   missing config is a launch error ([`ConfigRequirement::Required`]:
///   "run tina once to create one, or pass --config-file");
/// * the case runner executes ONE case component, which may never read
///   the config (the Dart-calls-C fixture does not). For it the config is
///   [`ConfigRequirement::Optional`]: when the machine has one it is
///   mounted read-only exactly as for the engine (an engine case that
///   reads the config still finds it); when the default location has
///   none, the session runs without a config mount — so a case run needs
///   nothing but the component, on a clean CI machine as on a dev box.
///
/// In both modes an explicit `--config-file` that does not exist is an
/// error (the user named it), and so is a config that exists but cannot
/// be read or parsed: silently ignoring a broken config would hide the
/// problem on exactly the machines that have one.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConfigRequirement {
    Required,
    Optional,
}

/// Resolves the session's config mount: the explicit [config_file] when
/// given, else default discovery under [home] (`.tina/config`). `Ok(None)`
/// only under [`ConfigRequirement::Optional`], when there is no home or
/// no config at the default location.
fn resolve_config(
    config_file: Option<&std::path::Path>,
    home: Option<&std::ffi::OsStr>,
    requirement: ConfigRequirement,
) -> Result<Option<ConfigMount>, String> {
    let Some(explicit) = config_file else {
        let Some(home) = home else {
            return match requirement {
                ConfigRequirement::Required => Err("no HOME set; pass --config-file=<path>".into()),
                ConfigRequirement::Optional => Ok(None),
            };
        };
        let discovered = std::path::PathBuf::from(home).join(".tina").join("config");
        if requirement == ConfigRequirement::Optional && !discovered.is_file() {
            return Ok(None);
        }
        return stage_config(&discovered).map(Some);
    };
    stage_config(explicit).map(Some)
}

/// The WASI session log writes through one inode. A private hard link grants
/// that inode without exposing any other file in the original directory.
fn stage_session_store(source: &std::path::Path) -> Result<tempfile::TempDir> {
    let source = if source.is_absolute() {
        source.to_path_buf()
    } else {
        std::env::current_dir()?.join(source)
    };
    let parent = source.parent().ok_or_else(|| wasmtime::Error::msg("missing store parent"))?;
    fs::create_dir_all(parent)?;
    let mut options = fs::OpenOptions::new();
    options.create(true).append(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600).custom_flags(libc::O_NOFOLLOW);
    }
    let file = options.open(&source)
        .with_context(|| format!("opening session store {}", source.display()))?;
    wasmtime::ensure!(file.metadata()?.is_file(), "session store must be a regular file");
    let mount = private_mount(".tina-wasm-store-").tempdir_in(parent)?;
    let link = mount.path().join("sessions.jsonl");
    fs::hard_link(&source, &link)
        .with_context(|| format!("isolating session store {}", source.display()))?;
    wasmtime::ensure!(fs::symlink_metadata(link)?.is_file(), "session store must be a regular file");
    Ok(mount)
}

fn private_mount(prefix: &'static str) -> tempfile::Builder<'static, 'static> {
    let mut builder = tempfile::Builder::new();
    builder.prefix(prefix);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        builder.permissions(fs::Permissions::from_mode(0o700));
    }
    builder
}

/// Lifts the inline provider credential from a tina config's text: the
/// `[providers.<name>].api_key` of the provider the config's `[default]`
/// selects (via an explicit `provider`, or derived from the model's
/// `publisher/name` prefix). Returns None when the config parses but
/// carries no usable key.
///
/// Used by default discovery so a config with an INLINE api_key (the
/// native-tina pattern) works in the sandbox: native tina reads this key
/// from the same file, but the guest's provider auth resolves
/// environment variables only. The token lives in host memory and the
/// guest env: never written to the snapshot dir, never logged.
fn inline_provider_token(config_text: &str) -> Option<(String, String)> {
    let value: toml::Value = toml::from_str(config_text).ok()?;
    let default = value.get("default")?;
    let provider = default
        .get("provider")
        .and_then(|v| v.as_str())
        .map(str::to_string)
        .or_else(|| {
            default
                .get("model")
                .and_then(|v| v.as_str())
                .and_then(|model| model.split('/').next())
                .map(str::to_string)
        })?;
    let key = value
        .get("providers")?
        .get(&provider)?
        .get("api_key")?
        .as_str()?;
    let trimmed = key.trim();
    (!trimmed.is_empty()).then(|| (provider, trimmed.to_string()))
}

/// The session flags both entry points accept: the capability document,
/// legacy preopens/env, and the plugin surface. There is no engine
/// selection: the packaged host runs the engine compiled into it, and
/// the case runner takes its component as the one positional argument.
#[derive(Default)]
pub struct GuestFlags {
    pub preopens: Vec<(String, std::path::PathBuf)>,
    pub env: Vec<(String, String)>,
    pub config_file: Option<std::path::PathBuf>,
    pub store_file: Option<std::path::PathBuf>,
    pub no_stdin: bool,
    pub plugin_component: Option<std::path::PathBuf>,
    pub plugin_read_context: bool,
    pub plugin_watch: bool,
    pub plugin_call_timeout_ms: Option<u64>,
    pub capabilities: Option<String>,
    /// The compiled-component cache directory (`--component-cache=dir`):
    /// serialized compiled images of the runtime-loaded components (the
    /// Tina plugin and the layout plugin), keyed by the artifact bytes'
    /// hash. None (flag absent) compiles on every load, as before.
    pub component_cache: Option<std::path::PathBuf>,

    /// The layout-strategy plugin artifact (`--layout-plugin=path`): the
    /// TUI's layout bridge routes solves to it; absent -> the guest's
    /// compiled-in solver (docs/layout-plugin.md in the tina repo).
    pub layout_plugin: Option<std::path::PathBuf>,
    pub layout_plugin_watch: bool,
    pub layout_plugin_deadline_ms: Option<u64>,

    /// The dynamic multi-plugin registry + trusted compile service
    /// (`tina:plugin-admin/registry`): toolchain roots the HOST owns.
    /// Absent flags leave compile() answering `unavailable` while
    /// load/unload/reload/list still work for pre-built artifacts.
    pub plugin_compile_dart_sdk: Option<std::path::PathBuf>,
    pub plugin_compile_wasm_home: Option<std::path::PathBuf>,
    pub plugin_compile_work: Option<std::path::PathBuf>,

    /// The consented rare path (`--plugin-compile-allow-custom-wit`):
    /// non-standard WIT worlds may run witgen. Off by default; the engine
    /// additionally asks humanOnly before calling compile-custom.
    pub plugin_compile_allow_custom_wit: bool,

    /// The durable local-consent book (`--plugin-consent-file=path`);
    /// defaults to ~/.tina/plugins/local-consent.json.
    pub plugin_consent_file: Option<std::path::PathBuf>,

    /// The dev/reference componentize path: an AOT wasm_tools bundle
    /// (`--plugin-compile-componentize-bin=path`). Absent — the default —
    /// the compile service assembles the component in-process.
    pub plugin_compile_componentize_bin: Option<std::path::PathBuf>,

    /// The compiler add-on by explicit path (`--plugin-compile-lib=path`):
    /// the dev way to point the standard path at a locally built
    /// `libtina_dart_compiler` (host/toolchain/build_dart_embedder.sh
    /// --with-compiler) without installing it; verified against the baked
    /// digest like a discovered one, unless that digest is not baked
    /// (`--plugin-compile-lib` then sets the expectation itself). Absent —
    /// the default — discovery finds it beside the binary or under
    /// ~/.tina/lib (compiler_addon.rs).
    pub plugin_compile_lib: Option<std::path::PathBuf>,
}

/// Parses the shared session flags. `--engine=` and positional paths are
/// gone: the packaged host is embedded-only.
pub fn parse_flags(args: impl Iterator<Item = String>) -> Result<GuestFlags> {
    let mut flags = GuestFlags::default();
    for arg in args {
        if let Some(spec) = arg.strip_prefix("--preopen=") {
            let (guest, host) = spec.split_once('=').ok_or_else(|| {
                wasmtime::Error::msg(format!("--preopen expects guest_dir=host_dir, got {spec}"))
            })?;
            // Not preopened here: the policy decides the perms (legacy
            // folds are rw, documents derive rw/ro from the grants,
            // default discovery opens the config read-only).
            flags.preopens.push((guest.to_string(), host.into()));
        } else if let Some(path) = arg.strip_prefix("--config-file=") {
            wasmtime::ensure!(flags.config_file.is_none() && !path.is_empty(), "expected one --config-file path");
            flags.config_file = Some(path.into());
        } else if let Some(path) = arg.strip_prefix("--store-file=") {
            wasmtime::ensure!(flags.store_file.is_none() && !path.is_empty(), "expected one --store-file path");
            flags.store_file = Some(path.into());
        } else if arg == "--no-stdin" {
            flags.no_stdin = true;
        } else if let Some(dir) = arg.strip_prefix("--component-cache=") {
            wasmtime::ensure!(
                flags.component_cache.is_none(),
                "--component-cache given more than once"
            );
            wasmtime::ensure!(
                !dir.is_empty(),
                "--component-cache expects a directory path"
            );
            flags.component_cache = Some(dir.into());
        } else if let Some(spec) = arg.strip_prefix("--capabilities=") {
            wasmtime::ensure!(
                flags.capabilities.is_none(),
                "--capabilities given more than once"
            );
            flags.capabilities = Some(spec.to_string());
        } else if let Some(path) = arg.strip_prefix("--plugin-component=") {
            wasmtime::ensure!(
                flags.plugin_component.is_none(),
                "only one Tina plugin artifact is supported"
            );
            flags.plugin_component = Some(path.into());
        } else if arg == "--plugin-grant=session.read-context" {
            flags.plugin_read_context = true;
        } else if arg == "--plugin-watch" {
            flags.plugin_watch = true;
        } else if let Some(path) = arg.strip_prefix("--plugin-compile-dart-sdk=") {
            wasmtime::ensure!(
                flags.plugin_compile_dart_sdk.is_none(),
                "--plugin-compile-dart-sdk given more than once"
            );
            flags.plugin_compile_dart_sdk = Some(path.into());
        } else if let Some(path) = arg.strip_prefix("--plugin-compile-wasm-home=") {
            wasmtime::ensure!(
                flags.plugin_compile_wasm_home.is_none(),
                "--plugin-compile-wasm-home given more than once"
            );
            flags.plugin_compile_wasm_home = Some(path.into());
        } else if arg == "--plugin-compile-allow-custom-wit" {
            flags.plugin_compile_allow_custom_wit = true;
        } else if let Some(path) = arg.strip_prefix("--plugin-compile-lib=") {
            wasmtime::ensure!(
                flags.plugin_compile_lib.is_none(),
                "--plugin-compile-lib given more than once"
            );
            flags.plugin_compile_lib = Some(path.into());
        } else if let Some(path) = arg.strip_prefix("--plugin-compile-componentize-bin=") {
            wasmtime::ensure!(
                flags.plugin_compile_componentize_bin.is_none(),
                "--plugin-compile-componentize-bin given more than once"
            );
            flags.plugin_compile_componentize_bin = Some(path.into());
        } else if let Some(path) = arg.strip_prefix("--plugin-consent-file=") {
            wasmtime::ensure!(
                flags.plugin_consent_file.is_none(),
                "--plugin-consent-file given more than once"
            );
            flags.plugin_consent_file = Some(path.into());
        } else if let Some(path) = arg.strip_prefix("--plugin-compile-work=") {
            wasmtime::ensure!(
                flags.plugin_compile_work.is_none(),
                "--plugin-compile-work given more than once"
            );
            flags.plugin_compile_work = Some(path.into());
        } else if let Some(path) = arg.strip_prefix("--layout-plugin=") {
            wasmtime::ensure!(
                flags.layout_plugin.is_none(),
                "only one layout plugin artifact is supported"
            );
            flags.layout_plugin = Some(path.into());
        } else if arg == "--layout-plugin-watch" {
            flags.layout_plugin_watch = true;
        } else if let Some(spec) = arg.strip_prefix("--layout-plugin-deadline-ms=") {
            let value: u64 = spec.parse().map_err(|_| {
                wasmtime::Error::msg(format!(
                    "--layout-plugin-deadline-ms expects u64, got {spec}"
                ))
            })?;
            wasmtime::ensure!(
                value > 0,
                "--layout-plugin-deadline-ms must be positive"
            );
            flags.layout_plugin_deadline_ms = Some(value);
        } else if let Some(spec) = arg.strip_prefix("--plugin-call-timeout-ms=") {
            let value: u64 = spec.parse().map_err(|_| {
                wasmtime::Error::msg(format!(
                    "--plugin-call-timeout-ms expects u64, got {spec}"
                ))
            })?;
            wasmtime::ensure!(value > 0, "--plugin-call-timeout-ms must be positive");
            flags.plugin_call_timeout_ms = Some(value);
        } else if let Some(spec) = arg.strip_prefix("--env=") {
            let Some((name, value)) = spec.split_once('=') else {
                wasmtime::bail!("--env expects NAME=VALUE, got {spec}");
            };
            flags.env.push((name.to_string(), value.to_string()));
        } else if arg.starts_with("--engine=") {
            wasmtime::bail!("--engine was removed: the engine is compiled into this binary");
        } else if arg.starts_with('-') && arg.len() > 1 {
            wasmtime::bail!("Unknown argument {arg}");
        } else {
            wasmtime::bail!(
                "unexpected argument {arg}: the engine is compiled into this binary (case components belong to tina-case-runner)"
            );
        }
    }
    wasmtime::ensure!(
        (flags.config_file.is_none() && flags.store_file.is_none()) ||
        (flags.preopens.is_empty() && flags.capabilities.is_none()),
        "--config-file and --store-file use dedicated mounts; omit --preopen and --capabilities"
    );
    Ok(flags)
}

/// Everything the two composition legs share, built and ready for a linker:
/// the engine, the store (WASI context, capability policy, preopens, plugin
/// runtime), and the compiled component. `epoch` opts the engine into epoch
/// interruption (the TUI leg's parked-guest kill); `raw_stdin` puts the
/// terminal in raw mode BEFORE the stdin pump starts (the pump must see raw
/// bytes - the TUI leg); `config_requirement` is whether default discovery
/// needs the user's tina config ([`ConfigRequirement`]).
pub(crate) struct Prepared {
    pub engine: wasmtime::Engine,
    pub store: Store<HostState>,
    pub component: Component,
    pub stdout: TrackedStdout,
    /// The stdin pump's sender: the TUI watchdog injects Ctrl-C through it
    /// (the host owns the byte stream). None with `--no-stdin`.
    pub stdin_tx: Option<tokio::sync::mpsc::Sender<bytes::Bytes>>,
    pub plugin_runtime: Option<std::sync::Arc<tina_plugin::TinaPluginRuntime>>,
    pub layout_runtime: Option<std::sync::Arc<crate::tina_layout::LayoutPluginRuntime>>,
    /// The dynamic multi-plugin registry behind tina:plugin-admin/registry.
    pub plugin_admin: std::sync::Arc<crate::plugin_registry_admin::MultiPluginRegistry>,
}

pub(crate) fn prepare(
    component_bytes: &[u8],
    precompiled: Option<&[u8]>,
    flags: &GuestFlags,
    epoch: bool,
    raw_stdin: bool,
    config_requirement: ConfigRequirement,
) -> Result<Prepared> {
    let flags = flags;


    let mut config = crate::compile_profile::component_config(epoch);
    // The TUI guest compiles to ~4.8 MB of dart2wasm output; Cranelift takes
    // minutes on a contended 4-core box and every bare `tina-wasm-host` boot
    // paid it again. Two layers avoid that: the build-time precompiled
    // artifact (deserialize below) for every boot of an intact binary, and
    // wasmtime's compilation cache for the compile-from-source fallback
    // (first boot pays, later boots load). `Cache::from_file(None)` needs a
    // config file most machines do not have, and failing silently meant NO
    // cache at all - fall back to the default config (platform cache dir).
    // Diagnostic note, milestone 3: the boot "wedge" reports on this box
    // were exactly this compilation under CPU starvation - the spinning
    // thread is cranelift.
    let cache = wasmtime::Cache::from_file(None)
        .or_else(|_| wasmtime::Cache::new(wasmtime::CacheConfig::new()));
    if let Ok(cache) = cache {
        config.cache(Some(cache));
    }
    boot_mark("host:cache-setup");

    let engine = wasmtime::Engine::new(&config)?;
    boot_mark("host:engine-new");
    // Guest prints go through our own stdout sink (see `TrackedStdout`) so the
    // run loop can tell when a case's write has fully landed.
    let stdout = TrackedStdout::default();

    // Optional tina engine environment, passed on the command line after the
    // component path: `--preopen=guest_dir=host_dir` exposes a host directory
    // through a WASI preopen, `--env=NAME=VALUE` sets a WASI environment
    // variable. The case suite passes neither, so its runs are unchanged.
    // The preopen map is also what `tina:process` resolves spawn working
    // directories against (see `docs/tina_process.md`).
    //
    // `--capabilities=<path>` replaces the flag surface with the engine's
    // compiled capability document (see `docs/capability_merger.md`): the
    // host validates it fail-closed and derives the preopen set from its
    // directory grants (write grants rw, read grants ro). Without it the
    // legacy flags fold into a policy that behaves exactly like the
    // pre-merger host.
    if raw_stdin {
        // Raw mode BEFORE the stdin pump starts: the pump must see raw bytes.
        crate::tui::RawMode::enable()?;
    }
    let mut stdin_tx: Option<tokio::sync::mpsc::Sender<bytes::Bytes>> = None;
    let mut wasi = WasiCtxBuilder::new();
    wasi.stdout(stdout.clone());
    if raw_stdin {
        wasi.inherit_stderr();
    }
    // The tina engine's `--pipes` protocol reads its driving requests
    // from stdin (the case suite's components never do). Stdin is wired
    // unless `--no-stdin` is given, so a case run piped nothing stays
    // unchanged: EOF arrives immediately for components that read.
    if !flags.no_stdin {
        // `tokio::io::stdin` blocks the single-threaded runtime's event
        // loop (its reads are runtime-thread-bound), which stalls every
        // guest - even ones that never read stdin. Instead, a plain
        // thread pumps process stdin into a channel, and the guest reads
        // the channel: interactive pipes stay live, EOF arrives as EOF.
        let (tx, rx) = tokio::sync::mpsc::channel::<bytes::Bytes>(16);
        stdin_tx = Some(tx.clone());
        std::thread::spawn(move || {
            use std::io::Read as _;
            let mut stdin = std::io::stdin().lock();
            let mut buffer = [0u8; 8192];
            loop {
                match stdin.read(&mut buffer) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => {
                        let chunk = bytes::Bytes::copy_from_slice(&buffer[..n]);
                        if tx.blocking_send(chunk).is_err() {
                            break;
                        }
                    }
                }
            }
        });
        wasi.stdin(wasmtime_wasi::cli::AsyncStdinStream::new(ChannelReader {
            receiver: rx,
        }));
    }
    // Forwarded guest environment (the launcher's --env= flags).
    for (name, value) in &flags.env {
        wasi.env(name, value);
    }

    // Forward only the provider protocol's named inputs. Unrelated host
    // credentials and the entire parent environment stay outside WASI.
    const PROVIDER_SECRETS: [&str; 3] =
        ["TINA_LLM_TOKEN", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY"];
    let mut has_provider_secret = flags.env.iter().any(|(name, value)|
        PROVIDER_SECRETS.contains(&name.as_str()) && !value.is_empty());
    for name in ["TINA_LLM_ENDPOINT"].into_iter().chain(PROVIDER_SECRETS) {
        if flags.env.iter().any(|(explicit, _)| explicit == name) {
            continue;
        }
        if let Ok(value) = std::env::var(name) {
            if !value.is_empty() {
                has_provider_secret |= PROVIDER_SECRETS.contains(&name);
                wasi.env(name, &value);
            }
        }
    }
    // Keep the private mounts alive until the component and its I/O settle.
    let mut private_mounts = Vec::new();
    // The capability policy this run enforces: the engine's compiled
    // document when given, otherwise yesterday's flags folded into the
    // pre-merger behavior. The WASI preopen set is derived from it: write
    // grants open rw, read grants open read-only.
    let plugin_grants: Vec<(String, Vec<String>)> = if flags.plugin_read_context {
        vec![("tina/wasm-prompt".to_string(), vec!["session.read-context".to_string()])]
    } else {
        Vec::new()
    };
    let policy = match &flags.capabilities {
        Some(path) => {
            let text = fs::read_to_string(path)
                .with_context(|| format!("Reading capability document {path}"))?;
            policy::CapabilityPolicy::from_document_json(&text)
                .map_err(wasmtime::Error::msg)?
        }
        // Legacy flags: yesterday's launch surface, byte-compatible.
        None if !flags.preopens.is_empty() => {
            policy::CapabilityPolicy::from_legacy(flags.preopens.clone(), plugin_grants)
        }
        // Default discovery: boot a working session like native tina -
        // the current directory read-write, the user's config read-only.
        None => {
            let workspace = std::env::current_dir().map_err(|e| {
                wasmtime::Error::msg(format!("could not read the current directory: {e}"))
            })?;
            let workspace = std::fs::canonicalize(&workspace)
                .map_err(|e| wasmtime::Error::msg(format!("could not resolve the workspace: {e}")))?;
            // The user's config: `--config-file`, or `~/.tina/config`.
            // The packaged host needs one; the case runner's is optional
            // (see `ConfigRequirement`): present, it mounts exactly as for
            // the engine; absent, the session runs without a config mount.
            let home = std::env::var_os("HOME");
            let mount = resolve_config(
                flags.config_file.as_deref(),
                home.as_deref(),
                config_requirement,
            )
            .map_err(wasmtime::Error::msg)?;
            let mut protected = Vec::new();
            let mut policy = match mount {
                Some(ConfigMount { directory, token }) => {
                    if let Some(path) = &flags.config_file {
                        protected.push(path.canonicalize()?);
                    }
                    protected.push(directory.path().canonicalize()?);
                    let policy = policy::CapabilityPolicy::from_default_discovery(&workspace, directory.path());
                    private_mounts.push(directory);
                    if !has_provider_secret {
                        if let Some((provider, token)) = token {
                            wasi.env("TINA_LLM_TOKEN_PROVIDER", &provider);
                            wasi.env("TINA_LLM_TOKEN", &token);
                        }
                    }
                    policy
                }
                None => policy::CapabilityPolicy::from_workspace(&workspace),
            };
            if let Some(path) = &flags.store_file {
                if let Some(config) = &flags.config_file {
                    wasmtime::ensure!(config.canonicalize()? != path.canonicalize().unwrap_or_default(),
                        "config and session store must be different files");
                }
                let absolute = if path.is_absolute() { path.clone() } else { workspace.join(path) };
                let workspace_store = absolute.strip_prefix(&workspace).ok().filter(|relative| {
                    !relative.as_os_str().is_empty() && relative.components().all(|component|
                        matches!(component, std::path::Component::Normal(_)))
                });
                if let Some(relative) = workspace_store.and_then(std::path::Path::to_str) {
                    // The existing workspace preopen can serve this file, including
                    // on filesystems that cannot create hard links.
                    let mut component_path = workspace.clone();
                    for component in std::path::Path::new(relative).components() {
                        component_path.push(component.as_os_str());
                        match fs::symlink_metadata(&component_path) {
                            Ok(metadata) => wasmtime::ensure!(!metadata.file_type().is_symlink(),
                                "workspace session store cannot use a symbolic link"),
                            Err(error) if error.kind() == std::io::ErrorKind::NotFound => break,
                            Err(error) => return Err(error.into()),
                        }
                    }
                    wasi.env("TINA_ENGINE_STORE", relative);
                } else {
                    let directory = stage_session_store(path)?;
                    protected.push(path.canonicalize()?);
                    protected.push(directory.path().canonicalize()?);
                    policy.mount_session_store(directory.path());
                    private_mounts.push(directory);
                    wasi.env("TINA_ENGINE_STORE", "/tina-store/sessions.jsonl");
                }
            }
            let workspace_private: Vec<&str> = protected.iter()
                .filter_map(|path| path.strip_prefix(&workspace).ok()?.to_str())
                .collect();
            if !workspace_private.is_empty() {
                wasi.env("TINA_ENGINE_PROTECTED_PATHS", serde_json::to_string(&workspace_private)?);
            }
            policy
        }
    };
    for preopen in policy.preopens() {
        let (dir_perms, file_perms) = match preopen.access {
            policy::DirAccess::Write => {
                (wasmtime_wasi::DirPerms::all(), wasmtime_wasi::FilePerms::all())
            }
            policy::DirAccess::Read => {
                (wasmtime_wasi::DirPerms::READ, wasmtime_wasi::FilePerms::READ)
            }
        };
        wasi
            .preopened_dir(&preopen.host, &preopen.guest, dir_perms, file_perms)
            .map_err(|e| {
                wasmtime::Error::msg(format!(
                    "preopening {} as {}: {e}",
                    preopen.host.display(),
                    preopen.guest
                ))
            })?;
    }
    // Plugin admission comes from the capability entries in document mode
    // (the flag is the legacy form and was folded above); the pre-merger
    // semantics hold otherwise: import granted, call follows read-context.
    let (import_allowed, call_allowed, read_allowed) =
        policy.plugin_admission("tina/wasm-prompt", flags.plugin_read_context);
    boot_mark("host:policy+preopens");

    wasmtime::ensure!(
        flags.plugin_component.is_some() || !read_allowed,
        "a plugin grant requires --plugin-component"
    );
    let plugin_runtime = if let Some(path) = flags.plugin_component.clone() {
        let bytes = fs::read(&path)
            .with_context(|| format!("Reading plugin artifact {}", path.display()))?;
        crate::plugin_loader::verify_embedder_abi(&bytes)
            .context("plugin embedder ABI preflight")?;
        wasi.env("TINA_WASM_PLUGIN_ID", "tina/wasm-prompt");
        // Plugin exports are synchronous in this ABI, and the boundary needs
        // epoch interruption for per-call deadlines. A separate engine avoids
        // calling sync Store APIs on the async-enabled Tina engine.
        let plugin_engine = tina_plugin::plugin_engine()?;
        let mut limits = crate::plugin_loader::PluginLimits::default();
        if let Some(timeout_ms) = flags.plugin_call_timeout_ms {
            limits.call_deadline = std::time::Duration::from_millis(timeout_ms);
        }
        // Prebuilt production default: bytes frozen at startup. `--plugin-watch`
        // opts into the compile-on-load dev loop (re-read per hook attach).
        // In document mode the capability entries decide interface admission
        // and call authority; the legacy constructors keep the old shape.
        let plugin_policy = crate::plugin_loader::PluginPolicy {
            allow_engine_service_import: import_allowed,
            allow_engine_service_call: call_allowed,
        };
        let runtime = if flags.plugin_watch {
            tina_plugin::TinaPluginRuntime::watching_with_policy(
                plugin_engine,
                path.clone(),
                plugin_policy,
                read_allowed,
                limits,
            )?
        } else {
            tina_plugin::TinaPluginRuntime::with_policy(
                plugin_engine,
                bytes,
                plugin_policy,
                read_allowed,
                limits,
            )?
        };
        // The compiled-component cache (`--component-cache`): the
        // plugin artifact compiles on every open without it.
        if let Some(dir) = &flags.component_cache {
            runtime.set_component_cache(crate::component_cache::ComponentCache::new(dir));
        }
        Some(Arc::new(runtime))
    } else {
        None
    };

    // The dynamic multi-plugin registry (`tina:plugin-admin/registry`):
    // the layer above the boot-time single plugin. The compile service
    // mounts only when the toolchain roots are configured; load/unload/
    // reload/list and consent always work.
    let plugin_admin = {
        let work_root = flags
            .plugin_compile_work
            .clone()
            .unwrap_or_else(|| std::env::temp_dir().join("tina-plugin-builds"));
        // Durable consent: ~/.tina/plugins/local-consent.json (the same
        // file the CLI's local builds write), never a temp dir — a
        // remembered decision must survive reboots.
        let consent_file = flags.plugin_consent_file.clone().unwrap_or_else(|| {
            let home = std::env::var("HOME").unwrap_or_else(|_| ".".into());
            std::path::PathBuf::from(home)
                .join(".tina/plugins/local-consent.json")
        });
        // The compile service always mounts now: the standard path runs the
        // compiler add-on in an isolated child when no dev toolchain is
        // configured (and answers `compiler-install-required` when it is not
        // installed). The dev flags are all-or-nothing: one without the
        // other is a launch mistake, not a fallback.
        wasmtime::ensure!(
            flags.plugin_compile_dart_sdk.is_some() == flags.plugin_compile_wasm_home.is_some(),
            "--plugin-compile-dart-sdk and --plugin-compile-wasm-home go together (the dev \
             toolchain); without both, the standard compile path runs the compiler add-on"
        );
        let dev_toolchain = flags.plugin_compile_dart_sdk.is_some();
        let compile = Some(crate::compile_service::CompileServiceConfig {
            dart_sdk: flags.plugin_compile_dart_sdk.clone().unwrap_or_default(),
            wasm_home: flags.plugin_compile_wasm_home.clone().unwrap_or_default(),
            work_root: work_root.join("build"),
            step_timeout: crate::compile_service::DEFAULT_STEP_TIMEOUT,
            // The pinned standard-world bindings are EMBEDDED in
            // this binary (compile_service's EMBEDDED_BINDINGS):
            // bindings_dir stays None so the service materializes
            // them into the work root. A CARGO_MANIFEST_DIR path
            // here would bake the build checkout into shipped
            // binaries — and user machines have no checkout.
            bindings_dir: None,
            allow_custom_wit: flags.plugin_compile_allow_custom_wit,
            // The dev/reference componentize subprocess
            // (--plugin-compile-componentize-bin); None componentizes
            // in-process.
            componentize_bin: flags.plugin_compile_componentize_bin.clone(),
            // Plugin sources must live inside a preopen: the
            // capability policy's read roots are the honest set.
            allowed_source_roots: policy
                .preopens()
                .iter()
                .map(|preopen| std::path::PathBuf::from(&preopen.host))
                .collect(),
            // The add-on: --plugin-compile-lib names one explicitly (a
            // locally built library); otherwise discovery (Section 3).
            compiler_library: flags
                .plugin_compile_lib
                .clone()
                .filter(|_| !dev_toolchain),
            isolation_exe: None,
            in_child: false,
        });
        // The compiler add-on: what this build bakes in, and where it lives
        // (beside the binary, then ~/.tina/lib). An explicit
        // --plugin-compile-lib is checked against the baked digest when
        // there is one, and used unverified (with a warning) when there is
        // not — the dev loop on a build that baked nothing.
        let mut admin = crate::plugin_registry_admin::MultiPluginRegistry::new(consent_file, compile);
        match crate::compiler_addon::AddonExpectation::baked() {
            None => {
                if let Some(library) = &flags.plugin_compile_lib {
                    eprintln!(
                        "tina-wasm-host: --plugin-compile-lib {} is NOT verified: this build \
                         baked no add-on digest",
                        library.display()
                    );
                }
            }
            Some(expectation) => {
                let exe_dir = std::env::current_exe()
                    .ok()
                    .and_then(|exe| exe.parent().map(std::path::Path::to_path_buf))
                    .unwrap_or_else(|| std::path::PathBuf::from("."));
                let home_lib = {
                    let home = std::env::var("HOME").unwrap_or_else(|_| ".".into());
                    std::path::PathBuf::from(home).join(".tina/lib")
                };
                if let Some(library) = &flags.plugin_compile_lib {
                    let digest = crate::compiler_addon::sha256_file(library)
                        .unwrap_or_else(|error| format!("<unreadable: {error}>"));
                    wasmtime::ensure!(
                        digest == expectation.library_sha256,
                        "--plugin-compile-lib {} has sha256 {digest}, but this host bakes {} \
                         (tag {}); refusing it",
                        library.display(),
                        expectation.library_sha256,
                        expectation.tag
                    );
                }
                admin = admin.with_addon(crate::compiler_addon::Addon::new(
                    expectation,
                    &exe_dir,
                    home_lib,
                ));
            }
        }
        std::sync::Arc::new(admin)
    };
    boot_mark("host:plugin-admin");

    // The layout-strategy plugin (`--layout-plugin=path`): zero
    // capabilities by admission; deadlines default to the tight layout
    // budget (see tina_layout). `--layout-plugin-watch` re-reads the
    // artifact per call - the live strategy-swap dev loop.
    let layout_runtime = flags.layout_plugin.as_ref().map(|path| {
        let deadline = flags
            .layout_plugin_deadline_ms
            .map(std::time::Duration::from_millis)
            .unwrap_or(crate::tina_layout::DEFAULT_LAYOUT_CALL_DEADLINE);
        let runtime = crate::tina_layout::LayoutPluginRuntime::from_artifact(
            path,
            flags.layout_plugin_watch,
            crate::tina_layout::layout_limits(deadline),
        )
        .with_context(|| format!("Mounting layout plugin {}", path.display()))?;
        // The compiled-component cache (`--component-cache`): the
        // layout artifact compiles on every fresh load without it.
        if let Some(dir) = &flags.component_cache {
            runtime.set_component_cache(crate::component_cache::ComponentCache::new(dir));
        }
        Ok::<_, wasmtime::Error>(std::sync::Arc::new(runtime))
    }).transpose()?;
    boot_mark("host:layout-plugin");

    let preopens: Vec<(String, std::path::PathBuf)> = policy
        .preopens()
        .into_iter()
        .map(|p| (p.guest, p.host))
        .collect();
    let store = Store::new(
        &engine,
        HostState {
            wasi: wasi.build(),
            table: ResourceTable::new(),
            http: reqwest::Client::new(),
            preopens,
            process: crate::tina_process::ProcessHost::default(),
            policy,
            http_approvals: crate::tina_http::HttpApprovals::default(),
            crash: crate::tina_term::CrashState::default(),
            _private_mounts: private_mounts,
        },
    );
    boot_mark("host:plugin-runtime+store");

        // Prefer the build-time precompiled artifact: deserialize is a
        // mmap + relocation, not a Cranelift run. SAFETY: the bytes are
        // frozen into this very binary by build.rs (same build as this
        // code), produced by the same wasmtime version the lock pins and
        // the same compile profile (src/compile_profile.rs is included by
        // build.rs too); wasmtime additionally validates the embedded
        // serialization version + compile-settings hash before any code
        // is used (`serialization::check_compatible`), so a mismatched
        // artifact errors here instead of executing.
        // The boot-timing line (commit-29 vocabulary, surfaced by the
        // launcher as the session's startup notice): the embedded
        // component either deserializes from its build-time precompiled
        // twin or compiles from the embedded bytes.
        let embedded_boot = std::time::Instant::now();
        let mut boot_deserialized = false;
        let component = match precompiled {
            Some(artifact) if !artifact.is_empty() => {
                boot_mark("host:deserialize-start");
                match unsafe { Component::deserialize(&engine, artifact) } {
                    Ok(component) => {
                        boot_mark("host:component-deserialize");
                        boot_deserialized = true;
                        component
                    }
                    Err(error) => {
                        eprintln!(
                            "tina-wasm-host: precompiled artifact rejected \
                             ({error}); compiling from the embedded component"
                        );
                        boot_mark("host:fallback-compile-start");
                        let component = Component::new(&engine, component_bytes)?;
                        boot_mark("host:component-compile");
                        component
                    }
                }
            }
            _ => {
                boot_mark("host:compile-start");
                let component = Component::new(&engine, component_bytes)?;
                boot_mark("host:component-compile");
                component
            }
        };
        crate::component_cache::report_embedded_boot(
            boot_deserialized,
            embedded_boot.elapsed(),
        );
    Ok(Prepared {
        engine,
        store,
        component,
        stdout,
        stdin_tx,
        plugin_runtime,
        layout_runtime,
        plugin_admin,
    })
}

/// The host import surface both legs share: the case runner's result
/// collector (harmless when the component does not import it), dart2wasm's
/// trace + timeline backends, WASI p3, the tina:http / tina:process /
/// tina:policy mediators, and the plugin session. The TUI leg adds
/// `tina:term` on top (see `tina_term.rs`).
pub fn build_linker(
    engine: &wasmtime::Engine,
    plugin_runtime: &Option<std::sync::Arc<tina_plugin::TinaPluginRuntime>>,
    layout_runtime: &Option<std::sync::Arc<crate::tina_layout::LayoutPluginRuntime>>,
    plugin_admin: &std::sync::Arc<crate::plugin_registry_admin::MultiPluginRegistry>,
) -> Result<Linker<HostState>> {
    let mut linker = Linker::new(engine);
    crate::component_runtime::add_to_linker(&mut linker)?;
    {
        let mut root = linker.root();
        let mut collector = root.instance("wasmdart:tests/result-collector")?;
        collector.func_wrap("record-string", |_store, params: (String,)| {
            post_event(&TestEvent::RecordedString { value: params.0 });
            Ok(())
        })?;
        collector.func_wrap(
            "record-optional-string",
            |_store, params: (Option<String>,)| {
                post_event(&TestEvent::RecordedString {
                    value: params.0.unwrap_or_else(|| "<none>".to_owned()),
                });
                Ok(())
            },
        )?;
        collector.func_wrap("record-string-list", |_store, params: (Vec<String>,)| {
            post_event(&TestEvent::RecordedString {
                value: params.0.join("|"),
            });
            Ok(())
        })?;
        collector.func_wrap("record-double", |_store, params: (f64,)| {
            post_event(&TestEvent::RecordedDouble {
                value: RawValue::from_string(dart_double_json(params.0))
                    .expect("a rendered double is always valid JSON"),
            });
            Ok(())
        })?;
        collector.func_wrap("record-int", |_store, params: (i64,)| {
            post_event(&TestEvent::RecordedInt { value: params.0 });
            Ok(())
        })?;
        collector.func_wrap("record-bool", |_store, params: (bool,)| {
            post_event(&TestEvent::RecordedBool { value: params.0 });
            Ok(())
        })?;
    }
    // The `dart:trace` dependency: render the wasm frames on the host's own
    // stack into the string the capture import returns. `func_wrap`'s
    // `StoreContextMut` is exactly the "store is on the call stack" state
    // `WasmBacktrace::force_capture` reads frames from, and wasmtime lowers
    // the returned `String` into guest linear memory itself using the
    // canonical memory + realloc options the compiler registered - the host
    // never touches guest memory directly.
    {
        let mut root = linker.root();
        let mut trace = root.instance("wasm:dart/trace@1.0.0")?;
        trace.func_wrap(
            "capture-utf16",
            |store: StoreContextMut<'_, HostState>, _capacity: (u32,)| {
                let backtrace = WasmBacktrace::force_capture(&store);
                // The top frames are the capture machinery itself (`capture-utf16`
                // lowering, `tryCaptureStackTrace`, `stackTraceGetCurrent`); the
                // frames the trace is about sit below them, so drop the top three
                // like the Dart VM hides its own capture frame.
                let frames: Vec<String> = backtrace
                    .frames()
                    .iter()
                    .skip(3)
                    .map(render_frame)
                    .collect();
                let mut text = String::from("Uncaught\n");
                for frame in frames {
                    text.push_str("    at ");
                    text.push_str(&frame);
                    text.push('\n');
                }
                Ok((text,))
            },
        )?;
    }
    // The `dart:timeline` dependency: every guest timeline event arrives as
    // one canonical call, and the host writes it as one NDJSON line onto
    // stderr - the only stream that never mixes with the stdout events the
    // run output is read from. The guest allocated the two strings in its
    // own linear memory and frees them after the call returns, so
    // `func_wrap`'s automatic `String` lowering copies them out before the
    // host returns.
    {
        let mut root = linker.root();
        let mut timeline = root.instance("wasm:dart/timeline@1.0.0")?;
        timeline.func_wrap(
            "record-task-event",
            |_store, params: (u8, i32, i32, String, String)| {
                let (event_type, task_id, flow_id, name, arguments_as_json) = params;
                let line = serde_json::json!({
                    "opt": "timeline",
                    "ty": "timelineEvent",
                    "type": event_type,
                    "task": task_id,
                    "flow": flow_id,
                    "name": name,
                    "args": arguments_as_json,
                });
                eprintln!("{line}");
                Ok((true,))
            },
        )?;
    }
    // The compiled components import `wasi:cli/stdout` (print) and
    // `wasi:random/insecure` (Random); without these the instantiation
    // fails with a missing import.
    p3::add_to_linker::<HostState>(&mut linker)?;
    // The tina engine's HTTP port, served host-side with reqwest. Only
    // components that import `tina:http/client@1.0.0` reach it.
    crate::tina_http::add_to_linker(&mut linker)?;
    // The tina engine's process port: the host runs real processes for
    // the engine behind its host-held capability rules. Only components
    // that import `tina:process/process@1.1.0` reach it.
    crate::tina_process::add_to_linker(&mut linker)?;
    // The capability escalation channel: the engine widens the live
    // policy after an approved grant. Only components that import
    // `tina:policy/policy@1.0.0` reach it.
    crate::tina_policy::add_to_linker(&mut linker)?;
    {
        use wasmtime::component::Val;
        let mut root = linker.root();
        let mut session = root.instance("tina:plugin-host/session@0.1.0")?;
        let runtime = plugin_runtime.clone();
        session.func_new("open", move |_store, _ty, params, results| {
            wasmtime::ensure!(
                params.is_empty() && results.len() == 1,
                "unexpected plugin open signature"
            );
            results[0] = match &runtime {
                Some(runtime) => match runtime.open() {
                    Ok(lease) => Val::Result(Ok(Some(Box::new(Val::String(lease))))),
                    Err(error) => plugin_error_val(error),
                },
                None => plugin_error_val(tina_plugin::TinaPluginError::Unavailable),
            };
            Ok(())
        })?;

        let runtime = plugin_runtime.clone();
        session.func_new_concurrent("on-prompt", move |_accessor, _ty, params, results| {
            let parsed = (|| -> Result<(String, String, String)> {
                wasmtime::ensure!(
                    params.len() == 3 && results.len() == 1,
                    "unexpected on-prompt signature"
                );
                let Val::String(lease) = &params[0] else {
                    wasmtime::bail!("lease is not a string")
                };
                let Val::String(session_id) = &params[1] else {
                    wasmtime::bail!("session id is not a string")
                };
                let Val::String(model) = &params[2] else {
                    wasmtime::bail!("model is not a string")
                };
                Ok((lease.clone(), session_id.clone(), model.clone()))
            })();
            let runtime = runtime.clone();
            Box::pin(async move {
                let (lease, session_id, model) = parsed?;
                let output = match runtime {
                    Some(runtime) => match tokio::task::spawn_blocking(move || {
                        runtime.on_prompt(
                            &lease,
                            crate::plugin_loader::PluginCallFrame { session_id, model },
                        )
                    })
                    .await
                    {
                        Ok(Ok(section)) => Val::Result(Ok(Some(Box::new(Val::String(section))))),
                        Ok(Err(error)) => plugin_error_val(error),
                        Err(_) => plugin_error_val(tina_plugin::TinaPluginError::Unavailable),
                    },
                    None => plugin_error_val(tina_plugin::TinaPluginError::Unavailable),
                };
                results[0] = output;
                Ok(())
            })
        })?;

        let runtime = plugin_runtime.clone();
        session.func_new("close", move |_store, _ty, params, results| {
            wasmtime::ensure!(
                params.len() == 1 && results.len() == 1,
                "unexpected plugin close signature"
            );
            let Val::String(lease) = &params[0] else {
                wasmtime::bail!("lease is not a string")
            };
            results[0] = match &runtime {
                // close() never blocks on guest code: an active call only
                // defers the Store retirement to the end of that call.
                Some(runtime) => match runtime.close(lease) {
                    Ok(()) => Val::Result(Ok(None)),
                    Err(error) => plugin_error_val(error),
                },
                None => plugin_error_val(tina_plugin::TinaPluginError::Unavailable),
            };
            Ok(())
        })?;
    }

    // The dynamic registry (`tina:plugin-admin/registry@0.1.0`): compile /
    // load / unload / reload / list over the multi-plugin registry, plus
    // the hash-keyed local-consent book. Only components importing the
    // interface reach these bindings.
    {
        use wasmtime::component::Val;
        let mut root = linker.root();
        let mut registry_linker = root.instance("tina:plugin-admin/registry@0.1.0")?;
        let admin = plugin_admin.clone();
        registry_linker.func_new_concurrent(
            "compile",
            move |_accessor, _ty, params, results| {
                let parsed = (|| -> Result<String> {
                    wasmtime::ensure!(
                        params.len() == 1 && results.len() == 1,
                        "unexpected registry.compile signature"
                    );
                    let Val::String(source_dir) = &params[0] else {
                        wasmtime::bail!("source-dir is not a string");
                    };
                    Ok(source_dir.clone())
                })();
                let admin = admin.clone();
                Box::pin(async move {
                    let outcome = tokio::task::spawn_blocking(move || {
                        let source_dir = parsed.map_err(|error| {
                            eprintln!("tina-wasm-host: registry.compile: {error}");
                            crate::plugin_registry_admin::RegistryError::Failed
                        })?;
                        admin.compile(std::path::Path::new(&source_dir))
                    })
                    .await
                    .map_err(plugin_admin_join_failure)
                    .and_then(|joined| joined);
                    results[0] = match outcome {
                        Ok(outcome) => Val::Result(Ok(Some(Box::new(Val::Record(vec![
                            (
                                "artifact".into(),
                                Val::String(outcome.artifact.to_string_lossy().into_owned()),
                            ),
                            ("sha256".into(), Val::String(outcome.sha256)),
                        ]))))),
                        Err(error) => registry_error_val(error),
                    };
                    Ok(())
                })
            },
        )?;
        {
            let admin = plugin_admin.clone();
            registry_linker.func_new_concurrent(
                "compile-custom",
                move |_accessor, _ty, params, results| {
                    let parsed = (|| -> Result<String> {
                        wasmtime::ensure!(
                            params.len() == 1 && results.len() == 1,
                            "unexpected registry.compile-custom signature"
                        );
                        let Val::String(source_dir) = &params[0] else {
                            wasmtime::bail!("source-dir is not a string");
                        };
                        Ok(source_dir.clone())
                    })();
                    let admin = admin.clone();
                    Box::pin(async move {
                        let outcome = tokio::task::spawn_blocking(move || {
                            let source_dir = parsed.map_err(|error| {
                                eprintln!(
                                    "tina-wasm-host: registry.compile-custom: {error}"
                                );
                                crate::plugin_registry_admin::RegistryError::Failed
                            })?;
                            admin.compile_custom(std::path::Path::new(&source_dir))
                        })
                        .await
                        .map_err(plugin_admin_join_failure)
                        .and_then(|joined| joined);
                        results[0] = match outcome {
                            Ok(outcome) => Val::Result(Ok(Some(Box::new(Val::Record(vec![
                                (
                                    "artifact".into(),
                                    Val::String(
                                        outcome.artifact.to_string_lossy().into_owned(),
                                    ),
                                ),
                                ("sha256".into(), Val::String(outcome.sha256)),
                            ]))))),
                            Err(error) => registry_error_val(error),
                        };
                        Ok(())
                    })
                },
            )?;
        }
        {
            let admin = plugin_admin.clone();
            registry_linker.func_new_concurrent(
                "prompt",
                move |_accessor, _ty, params, results| {
                    let parsed = (|| -> Result<(String, String, String)> {
                        wasmtime::ensure!(
                            params.len() == 3 && results.len() == 1,
                            "unexpected registry.prompt signature"
                        );
                        let mut strings = Vec::new();
                        for param in params {
                            match param {
                                Val::String(value) => strings.push(value.clone()),
                                _ => wasmtime::bail!("registry.prompt: string expected"),
                            }
                        }
                        Ok((strings[0].clone(), strings[1].clone(), strings[2].clone()))
                    })();
                    let admin = admin.clone();
                    Box::pin(async move {
                        let outcome = tokio::task::spawn_blocking(move || {
                            let (id, session_id, model) = parsed.map_err(|error| {
                                eprintln!(
                                    "tina-wasm-host: registry.prompt: {error}"
                                );
                                crate::plugin_registry_admin::RegistryError::Failed
                            })?;
                            admin.prompt(
                                &id,
                                crate::plugin_loader::PluginCallFrame {
                                    session_id,
                                    model,
                                },
                            )
                        })
                        .await
                        .map_err(plugin_admin_join_failure)
                        .and_then(|joined| joined);
                        results[0] = match outcome {
                            Ok(section) => {
                                Val::Result(Ok(Some(Box::new(Val::String(section)))))
                            }
                            Err(error) => registry_error_val(error),
                        };
                        Ok(())
                    })
                },
            )?;
        }
        for name in ["load", "reload", "unload"] {
            let admin = plugin_admin.clone();
            let hook_name = name.to_owned();
            registry_linker.func_new_concurrent(
                &name,
                move |_accessor, _ty, params, results| {
                    let name = hook_name.clone();
                    enum Request {
                        Load { id: String, artifact: String, grants: Vec<String> },
                        Reload { id: String },
                        Unload { id: String },
                    }
                    let request = (|| -> Result<Request> {
                        wasmtime::ensure!(
                            !results.is_empty(),
                            "unexpected registry.{name} signature"
                        );
                        let string_at = |index: usize| match params.get(index) {
                            Some(Val::String(value)) => Ok(value.clone()),
                            _ => wasmtime::bail!("registry.{name}: argument {index} is not a string"),
                        };
                        match name.as_str() {
                            "load" if params.len() != 3 => {
                                wasmtime::bail!("unexpected registry.load signature")
                            }
                            "load" => {}
                            _ if params.len() != 1 => {
                                wasmtime::bail!("unexpected registry.{name} signature")
                            }
                            _ => {}
                        }
                        let id = string_at(0)?;
                        Ok(match name.as_str() {
                            "load" => Request::Load {
                                id,
                                artifact: string_at(1)?,
                                grants: match params.get(2) {
                                    Some(Val::List(items)) => {
                                        let mut grants = Vec::with_capacity(items.len());
                                        for item in items {
                                            match item {
                                                Val::String(grant) => {
                                                    grants.push(grant.clone())
                                                }
                                                _ => wasmtime::bail!(
                                                    "registry.load: grant is not a string"
                                                ),
                                            }
                                        }
                                        grants
                                    }
                                    _ => wasmtime::bail!("registry.load: grants is not a list"),
                                },
                            },
                            "reload" => Request::Reload { id },
                            _ => Request::Unload { id },
                        })
                    })();
                    let admin = admin.clone();
                    let name = name.clone();
                    Box::pin(async move {
                        let outcome = tokio::task::spawn_blocking(move || match (name.as_str(), request) {
                            (
                                "load",
                                Ok(Request::Load { id, artifact, grants }),
                            ) => admin
                                .load(&id, std::path::Path::new(&artifact), &grants, "local")
                                .map(|_| ()),
                            ("reload", Ok(Request::Reload { id })) => {
                                admin.reload(&id).map(|_| ())
                            }
                            ("unload", Ok(Request::Unload { id })) => admin.unload(&id),
                            _ => Err(crate::plugin_registry_admin::RegistryError::Failed),
                        })
                        .await
                        .map_err(plugin_admin_join_failure)
                        .and_then(|joined| joined);
                        results[0] = match outcome {
                            Ok(()) => Val::Result(Ok(None)),
                            Err(error) => registry_error_val(error),
                        };
                        Ok(())
                    })
                },
            )?;
        }
        let admin = plugin_admin.clone();
        // list-plugins is ASYNC in the WIT (every heavy registry op is),
        // so it rides func_new_concurrent like its siblings: a sync
        // binding here failed every REBUILT engine component at
        // instantiation with a "type mismatch with async".
        registry_linker.func_new_concurrent(
            "list-plugins",
            move |_accessor, _ty, params, results| {
                let admin = admin.clone();
                Box::pin(async move {
                    wasmtime::ensure!(
                        params.is_empty() && results.len() == 1,
                        "unexpected registry.list signature"
                    );
                    let rows = tokio::task::spawn_blocking(move || admin.list())
                        .await
                        .map_err(plugin_admin_join_failure)
                        .and_then(|joined| joined);
                    results[0] = match rows {
                        Ok(rows) => {
                            let items = rows
                                .into_iter()
                                .map(|entry| {
                                    Val::Record(vec![
                                        ("id".into(), Val::String(entry.id)),
                                        ("plugin-id".into(), Val::String(entry.plugin_id)),
                                        ("generation".into(), Val::U64(entry.generation)),
                                        ("open".into(), Val::Bool(entry.open)),
                                        ("origin".into(), Val::String(entry.origin)),
                                        ("artifact-hash".into(), Val::String(entry.artifact_hash)),
                                    ])
                                })
                                .collect::<Vec<_>>();
                            Val::Result(Ok(Some(Box::new(Val::List(items)))))
                        }
                        Err(error) => registry_error_val(error),
                    };
                    Ok(())
                })
            },
        )?;
        let admin = plugin_admin.clone();
        registry_linker.func_new("consented", move |_store, _ty, params, results| {
            wasmtime::ensure!(
                params.len() == 1 && results.len() == 1,
                "unexpected registry.consented signature"
            );
            let hash = match &params[0] {
                Val::String(hash) => hash.clone(),
                _ => wasmtime::bail!("artifact-hash is not a string"),
            };
            results[0] = Val::Bool(admin.consented(&hash));
            Ok(())
        })?;
        // The compiler add-on's consent flow (compiler_addon.rs): the engine
        // reads `compiler-install-info` after a compile answered "no
        // toolchain", asks the human (humanOnly) unless the add-on is merely
        // stale, and calls `install-compiler`; the next compile finds it.
        {
            let admin = plugin_admin.clone();
            registry_linker.func_new_concurrent(
                "compiler-install-info",
                move |_accessor, _ty, params, results| {
                    let admin = admin.clone();
                    Box::pin(async move {
                        wasmtime::ensure!(
                            params.is_empty() && results.len() == 1,
                            "unexpected registry.compiler-install-info signature"
                        );
                        // A file digest; a panic here is reported, not hidden.
                        let info = tokio::task::spawn_blocking(move || admin.compiler_install_info())
                            .await
                            .unwrap_or_else(|error| {
                                eprintln!("tina-wasm-host: registry.compiler-install-info task panicked: {error}");
                                crate::plugin_registry_admin::CompilerInstallInfo {
                                    installed: false,
                                    stale: false,
                                    tag: String::new(),
                                    size_bytes: 0,
                                    url: String::new(),
                                }
                            });
                        results[0] = compiler_install_info_val(&info);
                        Ok(())
                    })
                },
            )?;
        }
        {
            let admin = plugin_admin.clone();
            registry_linker.func_new_concurrent(
                "install-compiler",
                move |_accessor, _ty, params, results| {
                    let admin = admin.clone();
                    Box::pin(async move {
                        wasmtime::ensure!(
                            params.is_empty() && results.len() == 1,
                            "unexpected registry.install-compiler signature"
                        );
                        let outcome = tokio::task::spawn_blocking(move || admin.install_compiler())
                            .await
                            .map_err(plugin_admin_join_failure)
                            .and_then(|joined| joined);
                        results[0] = match outcome {
                            Ok(info) => Val::Result(Ok(Some(Box::new(compiler_install_info_val(&info))))),
                            Err(error) => registry_error_val(error),
                        };
                        Ok(())
                    })
                },
            )?;
        }
        let admin = plugin_admin.clone();
        registry_linker.func_new("remember-consent", move |_store, _ty, params, results| {
            wasmtime::ensure!(
                params.len() == 1 && results.is_empty(),
                "unexpected registry.remember-consent signature"
            );
            let hash = match &params[0] {
                Val::String(hash) => hash.clone(),
                _ => wasmtime::bail!("artifact-hash is not a string"),
            };
            admin.remember_consent(&hash);
            Ok(())
        })?;
        // The tool-provision surface: every mounted plugin's declared
        // tools, namespaced `<registry-id>__<tool-name>` per entry, and
        // execution routed back into the owning entry. Both run guest
        // code, so both ride spawn_blocking like the other heavy ops.
        let admin = plugin_admin.clone();
        registry_linker.func_new_concurrent(
            "list-tools",
            move |_accessor, _ty, params, results| {
                let admin = admin.clone();
                Box::pin(async move {
                    wasmtime::ensure!(
                        params.is_empty() && results.len() == 1,
                        "unexpected registry.list-tools signature"
                    );
                    let outcome = tokio::task::spawn_blocking(move || admin.list_tools())
                        .await
                        .map_err(plugin_admin_join_failure)
                        .and_then(|joined| joined);
                    results[0] = match outcome {
                        Ok(tools) => {
                            let items = tools
                                .into_iter()
                                .map(|(namespaced, tool)| {
                                    Val::Record(vec![
                                        ("name".into(), Val::String(namespaced)),
                                        (
                                            "description".into(),
                                            Val::String(tool.description),
                                        ),
                                        (
                                            "input-schema".into(),
                                            Val::String(tool.input_schema),
                                        ),
                                    ])
                                })
                                .collect::<Vec<_>>();
                            Val::Result(Ok(Some(Box::new(Val::List(items)))))
                        }
                        Err(error) => registry_error_val(error),
                    };
                    Ok(())
                })
            },
        )?;
        let admin = plugin_admin.clone();
        registry_linker.func_new_concurrent(
            "execute-tool",
            move |_accessor, _ty, params, results| {
                let parsed = (|| -> Result<(String, String)> {
                    wasmtime::ensure!(
                        params.len() == 2 && results.len() == 1,
                        "unexpected registry.execute-tool signature"
                    );
                    let Val::String(namespaced) = &params[0] else {
                        wasmtime::bail!("namespaced-name is not a string")
                    };
                    let Val::String(args_json) = &params[1] else {
                        wasmtime::bail!("args-json is not a string")
                    };
                    Ok((namespaced.clone(), args_json.clone()))
                })();
                let admin = admin.clone();
                Box::pin(async move {
                    let (namespaced, args_json) = parsed?;
                    let outcome = tokio::task::spawn_blocking(move || {
                        admin.execute_tool(&namespaced, &args_json)
                    })
                    .await
                    .map_err(plugin_admin_join_failure)
                    .and_then(|joined| joined);
                    results[0] = match outcome {
                        // Success: the tool output rides the content side.
                        Ok(Ok(output)) => {
                            Val::Result(Ok(Some(Box::new(Val::String(output)))))
                        }
                        // Tool-level failure (the plugin's own rejected/
                        // failed variant): the WIT error side is the
                        // engine's isError-content path. The registry's
                        // error variant carries no payload string, so the
                        // message itself stays in the host log and the
                        // engine surfaces the failure label — evolve the
                        // variant's shape (payload) to thread messages.
                        Ok(Err(failure)) => {
                            eprintln!(
                                "tina-wasm-host: plugin tool failed: {failure:?}"
                            );
                            registry_error_val(
                                crate::plugin_registry_admin::RegistryError::Failed,
                            )
                        }
                        Err(error) => registry_error_val(error),
                    };
                    Ok(())
                })
            },
        )?;
    }

    // The layout bridge (`tina:layout/bridge@1.0.0`): the TUI's solve
    // calls land here and the host routes them to the mounted strategy
    // plugin's own Store (components never call components). Absent,
    // erroring or timed-out plugins surface as the fallback variants;
    // the guest then uses its compiled-in solver.
    {
        let mut root = linker.root();
        let mut bridge = root.instance(crate::tina_layout::LAYOUT_BRIDGE_INTERFACE)?;
        let layout_bridge =
            crate::tina_layout::LayoutBridge::new(layout_runtime.clone());
        // Operator diagnostics: the first successful describe logs the
        // mounted strategy once (the guest's own notice rides its stderr,
        // which the runner does not forward to the host log).
        let announced = std::sync::atomic::AtomicBool::new(false);
        bridge.func_new("describe", move |_store, _ty, params, results| {
            wasmtime::ensure!(
                params.is_empty() && results.len() == 1,
                "unexpected layout describe signature"
            );
            results[0] = match layout_bridge.describe() {
                Some(descriptor) => {
                    if !announced.load(std::sync::atomic::Ordering::Relaxed) {
                        announced.store(true, std::sync::atomic::Ordering::Relaxed);
                        eprintln!(
                            "tina-wasm-host: layout strategy {} {} mounted",
                            descriptor.id, descriptor.version
                        );
                    }
                    Val::Option(Some(Box::new(Val::Record(vec![
                        ("id".into(), Val::String(descriptor.id)),
                        ("version".into(), Val::String(descriptor.version)),
                        ("description".into(), Val::String(descriptor.description)),
                    ]))))
                }
                None => Val::Option(None),
            };
            Ok(())
        })?;
        let layout_bridge =
            crate::tina_layout::LayoutBridge::new(layout_runtime.clone());
        let fell_back = std::sync::atomic::AtomicBool::new(false);
        bridge.func_new("solve", move |_store, _ty, params, results| {
            wasmtime::ensure!(
                params.len() == 4 && results.len() == 1,
                "unexpected layout solve signature"
            );
            let request = crate::tina_layout::parse_request(
                &params[0], &params[1], &params[2], &params[3],
            )
            .map_err(|fallback| {
                wasmtime::Error::msg(format!(
                    "layout bridge could not parse the solve request: {fallback:?}"
                ))
            })?;
            results[0] = match layout_bridge.solve(&request) {
                Ok(solution) => {
                    Val::Result(Ok(Some(Box::new(
                        crate::tina_layout::LayoutBridge::solution_val(&solution),
                    ))))
                }
                Err(fallback) => {
                    if !fell_back.load(std::sync::atomic::Ordering::Relaxed) {
                        fell_back.store(true, std::sync::atomic::Ordering::Relaxed);
                        eprintln!(
                            "tina-wasm-host: layout solve falling back to the \
                             built-in solver: {fallback:?}"
                        );
                    }
                    Val::Result(Err(Some(Box::new(
                        crate::tina_layout::LayoutBridge::fallback_val(&fallback),
                    ))))
                }
            };
            Ok(())
        })?;
    }

    Ok(linker)
}


/// The headless pipes leg: the case-runner protocol over the embedded
/// engine component (`docs/capability_merger.md`). [config] is whether
/// the session needs the user's tina config: the packaged host passes
/// [`ConfigRequirement::Required`], the case runner
/// [`ConfigRequirement::Optional`].
pub async fn run_guest(
    component_bytes: Vec<u8>,
    precompiled: Option<&[u8]>,
    flags: GuestFlags,
    config: ConfigRequirement,
) -> Result<()> {
    let Prepared {
        engine,
        mut store,
        component,
        stdout,
        stdin_tx: _,
        plugin_runtime,
        layout_runtime,
        plugin_admin,
    } = prepare(&component_bytes, precompiled, &flags, false, false, config)?;
    let Some(run_instance_index) = component.get_export_index(None, "wasmdart:tests/tested-module")
    else {
        wasmtime::bail!("Missing tests export");
    };
    let Some(count_test_idx) = component.get_export_index(Some(&run_instance_index), "count-tests")
    else {
        wasmtime::bail!("Missing count-tests");
    };
    let Some(invoke_test_idx) =
        component.get_export_index(Some(&run_instance_index), "invoke-test")
    else {
        wasmtime::bail!("Missing invoke-test");
    };


    let linker = build_linker(&engine, &plugin_runtime, &layout_runtime, &plugin_admin)?;
    boot_mark("host:linker-build");
    let instance = linker.instantiate_async(&mut store, &component).await?;
    boot_mark("host:instantiate");
    let count = instance.get_func(&mut store, count_test_idx).unwrap();
    let invoke = instance.get_func(&mut store, invoke_test_idx).unwrap();

    // An async-lifted export reports its result (task return) while the task
    // it ran in is still alive: a case that prints hands the task back with a
    // WAIT code and its `wasi:cli/stdout` stream write still in flight, and
    // per the world's contract the *caller* keeps polling until the task has
    // no waitables left. Driving that event loop is our job, so the whole run
    // lives inside one `run_concurrent` scope, and each test waits for the
    // stdout writes it left behind before its `end` marker is posted -
    // otherwise the prints of a case would land after the markers of the
    // cases that follow it, and the last case's prints would be lost when the
    // store is dropped.
    store
        .run_concurrent(async |accessor| -> Result<()> {
            let num_tests = {
                let mut results = [Val::Result(Ok(None))];
                count.call_concurrent(accessor, &[], &mut results).await?;
                let Val::U32(count) = results[0] else {
                    panic!();
                };
                count
            };
            boot_mark("guest:count-tests");

            for i in 0..num_tests {
                post_event(&TestEvent::TestStart { test: i });
                if i == 0 {
                    boot_mark("guest:invoke-start");
                }
                invoke
                    .call_concurrent(accessor, &[Val::U32(i)], &mut [])
                    .await?;
                // Wait out the stdout write the case left in flight. Every
                // round of the loop yields back to wasmtime's concurrent
                // runtime, which makes one more bit of progress on the pipe
                // carrying that write; the bytes reach our stdout before the
                // pipe is torn down, so the case's prints are out before the
                // `end` marker.
                while stdout.outstanding() > 0 {
                    tokio::task::yield_now().await;
                }
                post_event(&TestEvent::TestEnd { test: i });
            }

            Ok(())
        })
        .await?
}

/// The WIT `compiler-installation` record: installed, stale, tag,
/// size-bytes, url (field names as in the WIT).
fn compiler_install_info_val(
    info: &crate::plugin_registry_admin::CompilerInstallInfo,
) -> Val {
    Val::Record(vec![
        ("installed".into(), Val::Bool(info.installed)),
        ("stale".into(), Val::Bool(info.stale)),
        ("tag".into(), Val::String(info.tag.clone())),
        ("size-bytes".into(), Val::U64(info.size_bytes)),
        ("url".into(), Val::String(info.url.clone())),
    ])
}

fn registry_error_val(error: crate::plugin_registry_admin::RegistryError) -> Val {
    let (tag, payload) = match error {
        crate::plugin_registry_admin::RegistryError::Denied => ("denied", None),
        crate::plugin_registry_admin::RegistryError::Unavailable => ("unavailable", None),
        crate::plugin_registry_admin::RegistryError::Failed => ("failed", None),
        // Deliberately NOT a new variant case: adding one to `error` would
        // change the import type every shipped engine component was built
        // against. The engine reads "no toolchain" off `compiler-install-info`
        // (installed == false) after a `failed` compile; the reason is on
        // the host's stderr.
        crate::plugin_registry_admin::RegistryError::CompilerInstallRequired => ("failed", None),
    };
    Val::Result(Err(Some(Box::new(Val::Variant(tag.to_owned(), payload)))))
}

/// A registry task panicked (or its join channel closed): the panic's own
/// rendering is the only place the cause exists, so it lands in the loud
/// log before the payload-less `failed` variant answers the engine.
fn plugin_admin_join_failure(error: tokio::task::JoinError) -> crate::plugin_registry_admin::RegistryError {
    eprintln!("tina-wasm-host: plugin registry task panicked: {error}");
    crate::plugin_registry_admin::RegistryError::Failed
}

fn plugin_error_val(error: tina_plugin::TinaPluginError) -> Val {
    let (tag, payload) = match error {
        tina_plugin::TinaPluginError::Denied => ("denied", None),
        tina_plugin::TinaPluginError::Unavailable | tina_plugin::TinaPluginError::Busy => {
            ("unavailable", None)
        }
        tina_plugin::TinaPluginError::Failed => ("failed", None),
    };
    Val::Result(Err(Some(Box::new(Val::Variant(tag.to_owned(), payload)))))
}

/// The state the WASI host functions use: the WASI configuration (stdout)
/// and the resource table its streams live in, plus the shared reqwest
/// client behind the `tina:http` import, the preopen map `tina:process`
/// resolves spawn working directories against, its live children, and the
/// capability policy the mediators enforce (`docs/capability_merger.md`).
pub struct HostState {
    // Keep the backing files available until the guest and its WASI store exit.
    _private_mounts: Vec<tempfile::TempDir>,
    pub wasi: WasiCtx,
    pub table: ResourceTable,
    pub http: reqwest::Client,
    pub preopens: Vec<(String, std::path::PathBuf)>,
    pub process: crate::tina_process::ProcessHost,
    pub policy: policy::CapabilityPolicy,
    /// Parked domain approvals for `tina:http`'s `respond`.
    pub http_approvals: crate::tina_http::HttpApprovals,
    /// The `tina:term/crash` channel state: a guest Dart exception lands
    /// here before the WASI exit backstop, and the TUI runner's parked
    /// wait selects on it (spike finding 4).
    pub crash: crate::tina_term::CrashState,
}

impl HostState {
    pub fn http_client(&self) -> reqwest::Client {
        self.http.clone()
    }

    /// A minimal state for unit/integration tests: no WASI, an idle HTTP
    /// client, no preopens, and a legacy policy so the guest-carried
    /// profile stays the command authority.
    pub fn for_tests() -> Self {
        HostState {
            _private_mounts: Vec::new(),
            wasi: WasiCtxBuilder::new().build(),
            table: ResourceTable::new(),
            http: reqwest::Client::new(),
            preopens: Vec::new(),
            process: crate::tina_process::ProcessHost::default(),
            policy: policy::CapabilityPolicy::from_legacy(Vec::new(), Vec::new()),
            http_approvals: crate::tina_http::HttpApprovals::default(),
            crash: crate::tina_term::CrashState::default(),
        }
    }
}

impl WasiView for HostState {
    fn ctx(&mut self) -> WasiCtxView<'_> {
        WasiCtxView {
            ctx: &mut self.wasi,
            table: &mut self.table,
        }
    }
}

/// Guest-facing `wasi:cli/stdout` that counts writes still in flight.
///
/// `invoke-test` returns at task return, and a case that printed hands back a
/// task whose `write-via-stream` pipe is still running: the host side has not
/// pumped the bytes through yet. Nothing in wasmtime's API tells the caller
/// when such a write finishes (`poll_no_interesting_tasks` only fires once the
/// guest task itself exits, which this runtime's tasks never do - they always
/// wait), so the sink keeps the count itself: one increment per stream the
/// host hands out, one per stream the host is done with. The run loop waits
/// that count out between a test's return and its `end` marker.
#[derive(Default, Clone)]
pub(crate) struct TrackedStdout {
    counts: Arc<StdoutWriteCounts>,
}

#[derive(Default)]
struct StdoutWriteCounts {
    started: AtomicUsize,
    finished: AtomicUsize,
}

impl TrackedStdout {
    /// Writes handed to the host that have not been fully written yet.
    ///
    /// The runtime is single-threaded (see `main`), so plain atomicity is all
    /// the synchronization these counters need.
    pub(crate) fn outstanding(&self) -> usize {
        let counts = &self.counts;
        counts.started.load(Ordering::Relaxed) - counts.finished.load(Ordering::Relaxed)
    }
}

impl wasmtime_wasi::cli::IsTerminal for TrackedStdout {
    fn is_terminal(&self) -> bool {
        std::io::stdout().is_terminal()
    }
}

impl wasmtime_wasi::cli::StdoutStream for TrackedStdout {
    fn async_stream(&self) -> Box<dyn tokio::io::AsyncWrite + Send + Sync> {
        self.counts.started.fetch_add(1, Ordering::Relaxed);
        Box::new(TrackedStdoutStream {
            counts: Arc::clone(&self.counts),
        })
    }
}

/// One guest stdout stream: straight through to the process's stdout, exactly
/// like wasmtime-wasi's `StdioOutputStream`, counting itself done when the
/// host drops it - which happens once the pipe has written every byte.
pub(crate) struct TrackedStdoutStream {
    counts: Arc<StdoutWriteCounts>,
}

impl Drop for TrackedStdoutStream {
    fn drop(&mut self) {
        self.counts.finished.fetch_add(1, Ordering::Relaxed);
    }
}

/// Set once the guest's first `{"type":"ready",...}` line has passed
/// through the stdout sink, so boot tracing can timestamp first-ready
/// without parsing the stream (the marker is matched per write chunk,
/// which is how the guest emits it - one print, one write).
static BOOT_READY_SEEN: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
const BOOT_READY_MARKER: &[u8] = br#""type":"ready""#;

impl tokio::io::AsyncWrite for TrackedStdoutStream {
    fn poll_write(
        self: Pin<&mut Self>,
        _cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        if buf.windows(BOOT_READY_MARKER.len()).any(|w| w == BOOT_READY_MARKER)
            && !BOOT_READY_SEEN.swap(true, Ordering::Relaxed)
        {
            boot_mark("guest:ready");
        }
        Poll::Ready(std::io::stdout().write(buf))
    }

    fn poll_flush(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Poll::Ready(std::io::stdout().flush())
    }

    fn poll_shutdown(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Poll::Ready(Ok(()))
    }
}

/// [tokio::io::AsyncRead] over an mpsc channel a feeder thread owns:
/// each ready chunk is one read; channel close is EOF.
pub(crate) struct ChannelReader {
    pub(crate) receiver: tokio::sync::mpsc::Receiver<bytes::Bytes>,
}

impl tokio::io::AsyncRead for ChannelReader {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut tokio::io::ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        match self.receiver.poll_recv(cx) {
            Poll::Ready(Some(chunk)) => {
                let n = chunk.len().min(buf.remaining());
                buf.put_slice(&chunk[..n]);
                Poll::Ready(Ok(()))
            }
            Poll::Ready(None) => Poll::Ready(Ok(())),
            Poll::Pending => Poll::Pending,
        }
    }
}

fn post_event(event: &TestEvent) {
    let formatted = serde_json::to_string(event).unwrap();
    println!("{formatted}")
}

/// Renders one wasm frame the way Node does (`M.<name>`), so a trace
/// captured by this host has the same shape as one captured in the browser
/// or by the case runner's JavaScript host. `func_name` comes from the
/// module's name section, which dart2wasm emits for every function at `-O0`
/// (this suite's optimization level), so a frame is never just an index.
pub(crate) fn render_frame(frame: &wasmtime::FrameInfo) -> String {
    let name = frame.func_name().unwrap_or("<unnamed>");
    format!("M.{}", name)
}

#[derive(Serialize)]
#[serde(tag = "type")]
enum TestEvent {
    #[serde(rename = "start")]
    TestStart { test: u32 },
    #[serde(rename = "end")]
    TestEnd { test: u32 },
    #[serde(rename = "string")]
    RecordedString { value: String },
    #[serde(rename = "double")]
    RecordedDouble { value: Box<RawValue> },
    #[serde(rename = "int")]
    RecordedInt { value: i64 },
    #[serde(rename = "bool")]
    RecordedBool { value: bool },
}

/// Renders a double the way the Dart VM does, so the host's output matches
/// what the native runner writes and what the golden files hold.
///
/// The guest hands over the bits of a Dart `double`. The goldens come from
/// `run_native.dart`, which does `json.encode(value)`, and on the VM that is
/// the same text as `double.toString()`: the ECMAScript `Number::toString`
/// layout (plain notation for -6 < n <= 21) plus a trailing `.0` on integral
/// values. serde_json instead formats with its own shortest-notation rule and
/// prints `1e-6` where the VM prints `0.000001`, so the text is produced here
/// rather than by serde_json.
///
/// NaN and ±Infinity have no JSON form - the VM's `json.encode` throws
/// `JsonUnsupportedObjectError` for them - and no case records one; `null` is
/// emitted so the line stays valid JSON.
fn dart_double_json(value: f64) -> String {
    if !value.is_finite() {
        return "null".to_string();
    }
    if value == 0.0 {
        return if value.is_sign_negative() {
            "-0.0".to_string()
        } else {
            "0.0".to_string()
        };
    }
    let negative = value.is_sign_negative();
    // Rust's LowerExp formatting is the shortest decimal string that
    // round-trips, in `d[.ddd]e<exp>` form: the same digits the VM picks.
    let sci = format!("{:e}", value.abs());
    let (mantissa, exponent) = sci.split_once('e').unwrap();
    let exponent: i32 = exponent.parse().unwrap();
    let digits: String = mantissa.chars().filter(|&c| c != '.').collect();
    // With value = 0.<digits> * 10^n: k is the digit count and n the decimal
    // point's position inside `digits`.
    let k = digits.len() as i32;
    let n = exponent + 1;

    let plain = if k <= n && n <= 21 {
        // Integral value: the digits, then n - k zeros, then Dart's `.0`.
        let mut s = digits.clone();
        s.extend(core::iter::repeat('0').take((n - k) as usize));
        s.push_str(".0");
        s
    } else if n > 0 && n <= 21 {
        // The point falls inside the digits: `123.456`. (n > 21 with k <= n
        // was already taken by the integral branch above, so a plain-notation
        // n can only sit inside the digits - values like `1e+23`, whose
        // shortest digits are `1` but whose point sits 24 places in, are
        // written exponentially instead.)
        let n = n as usize;
        format!("{}.{}", &digits[..n], &digits[n..])
    } else if n > -6 && n <= 0 {
        // `0.` followed by -n zeros and the digits: `0.000001`.
        let mut s = String::from("0.");
        s.extend(core::iter::repeat('0').take((-n) as usize));
        s.push_str(&digits);
        s
    } else {
        // Exponential notation: `1.5e-7`, `1e+23`.
        let exponent = n - 1;
        let sign = if exponent < 0 { '-' } else { '+' };
        if k == 1 {
            format!("{digits}e{sign}{}", exponent.abs())
        } else {
            format!("{}.{}e{sign}{}", &digits[..1], &digits[1..], exponent.abs())
        }
    };
    if negative { format!("-{plain}") } else { plain }
}

#[cfg(test)]
mod tests {
    use super::dart_double_json;

    /// Renderings taken from the Dart VM (`dart` 3.14.0-edge, `json.encode`
    /// and `toString()` agreeing for every finite value). Each entry is the
    /// VM's own output, so parsing it back must yield the original bits.
    const VM_RENDERINGS: &[&str] = &[
        "0.0",
        "-0.0",
        "1.0",
        "-1.0",
        "1.5",
        "-1.5",
        "0.5",
        "2.25",
        "123.0",
        "12.5",
        "3.141592653589793",
        "1000.0",
        "0.001",
        "0.0015",
        "-250.0",
        "5.0",
        "0.000001",
        "1e+23",
        "-1000.0",
        "123.456",
        "-0.5",
        "20000000000.0",
        "100000000000000000000.0",
        "1e+21",
        "1e+22",
        "1e-7",
        "1.5e-7",
        "10000000000000000.0",
        "1.5e+300",
        "5e-324",
        "1.7976931348623157e+308",
        "2.2250738585072014e-308",
        "0.1",
        "0.2",
        "0.3",
        "0.3333333333333333",
        "1234567890123456.0",
        "1000000000000000.0",
        "100000000000000000.0",
        "0.00001",
        "0.0001",
        "9.95e-320",
        "1e-323",
        "2.5e-323",
        "100000.0",
        "1.0000000000000002",
        "5e-7",
        "1e-20",
        "6.02e+23",
        "-1e-7",
        "-1e+21",
        "100.0",
    ];

    #[test]
    fn renders_like_the_dart_vm() {
        for expected in VM_RENDERINGS {
            let value: f64 = expected.parse().expect("VM rendering is a valid literal");
            assert_eq!(
                dart_double_json(value),
                *expected,
                "value {expected} (bits {value:?})"
            );
        }
    }

    #[test]
    fn matches_every_double_in_double_parse_golden() {
        // The 26 doubles `double_parse.golden.txt` holds, in order.
        let golden = std::fs::read_to_string(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/testdata/cases/double_parse.golden.txt"
        ))
        .unwrap();
        let recorded: Vec<&str> = golden
            .lines()
            .filter_map(|line| {
                line.strip_prefix(r#"{"type":"double","value":"#)
                    .map(|rest| rest.strip_suffix('}').expect("line ends with }"))
            })
            .collect();
        assert_eq!(recorded.len(), 26, "the golden's doubles");
        for value in recorded {
            let parsed: f64 = value.parse().unwrap();
            assert_eq!(dart_double_json(parsed), value, "golden value {value}");
        }
    }

    #[test]
    fn non_finite_values_have_no_json_form() {
        // The VM's `json.encode` throws for these; there is no Dart text to
        // reproduce, so the host emits JSON's null.
        assert_eq!(dart_double_json(f64::NAN), "null");
        assert_eq!(dart_double_json(f64::INFINITY), "null");
        assert_eq!(dart_double_json(f64::NEG_INFINITY), "null");
    }
}

#[cfg(test)]
mod discovery_tests {
    use super::{ConfigRequirement, discover_config_mount, resolve_config, stage_session_store};
    use super::inline_provider_token;

    // The config contract (review round 2, A3): the engine session needs a
    // config, the case runner's is optional — present, mounted as for the
    // engine; absent, no mount; named-but-missing or broken, an error for
    // both.

    #[test]
    fn the_engine_session_requires_a_config() {
        let home = fixture("required-absent");
        std::fs::create_dir_all(&home).unwrap();
        let error = resolve_config(None, Some(home.as_os_str()), ConfigRequirement::Required)
            .expect_err("no config, no engine session");
        assert!(error.contains("no tina config found"), "the error names the fix: {error}");
        assert!(error.contains("--config-file"), "{error}");
        std::fs::remove_dir_all(&home).ok();
    }

    #[test]
    fn the_engine_session_without_a_home_is_refused_with_the_flag() {
        let error = resolve_config(None, None, ConfigRequirement::Required).expect_err("no HOME");
        assert!(error.contains("no HOME set"), "{error}");
    }

    #[test]
    fn the_case_runner_runs_without_a_config() {
        let home = fixture("optional-absent");
        std::fs::create_dir_all(&home).unwrap();
        assert!(
            resolve_config(None, Some(home.as_os_str()), ConfigRequirement::Optional)
                .expect("no config is fine for a case")
                .is_none()
        );
        // And without a HOME at all.
        assert!(
            resolve_config(None, None, ConfigRequirement::Optional)
                .expect("no HOME is fine for a case")
                .is_none()
        );
        std::fs::remove_dir_all(&home).ok();
    }

    #[test]
    fn the_case_runner_mounts_a_config_that_is_there() {
        let home = fixture("optional-present");
        std::fs::create_dir_all(home.join(".tina")).unwrap();
        std::fs::write(home.join(".tina").join("config"), "version = 1\n").unwrap();
        let mount = resolve_config(None, Some(home.as_os_str()), ConfigRequirement::Optional)
            .expect("resolves")
            .expect("a present config is mounted");
        let mounted = std::fs::read_to_string(mount.directory.path().join("config")).expect("mounted config");
        assert_eq!(mounted, "version = 1\n");
        std::fs::remove_dir_all(&home).ok();
    }

    #[test]
    fn a_named_config_file_must_exist_for_a_case_too() {
        let home = fixture("optional-named");
        std::fs::create_dir_all(&home).unwrap();
        let named = home.join("named.conf");
        let error = resolve_config(Some(&named), Some(home.as_os_str()), ConfigRequirement::Optional)
            .expect_err("the user named it");
        assert!(error.contains("no tina config found"), "{error}");
        std::fs::write(&named, "version = 1\n").unwrap();
        assert!(
            resolve_config(Some(&named), Some(home.as_os_str()), ConfigRequirement::Optional)
                .expect("resolves")
                .is_some()
        );
        std::fs::remove_dir_all(&home).ok();
    }

    #[test]
    fn a_broken_config_is_an_error_for_a_case_too() {
        let home = fixture("optional-broken");
        std::fs::create_dir_all(home.join(".tina")).unwrap();
        std::fs::write(home.join(".tina").join("config"), "not toml at all ]]").unwrap();
        let error = resolve_config(None, Some(home.as_os_str()), ConfigRequirement::Optional)
            .expect_err("a present config is read, not skipped");
        assert!(error.contains("invalid TOML"), "{error}");
        std::fs::remove_dir_all(&home).ok();
    }

    #[test]
    fn inline_key_under_default_provider_table() {
        let config = r#"version = 1

[default]
provider = "zai-coding-plan"
model = "zai-coding-plan/glm-4.6"

[providers.zai-coding-plan]
api_key = "sk-inline-real"
"#;
        assert_eq!(
            inline_provider_token(config),
            Some(("zai-coding-plan".into(), "sk-inline-real".into()))
        );
    }

    #[test]
    fn inline_key_derived_from_model_prefix() {
        let config = r#"version = 1

[default]
model = "anthropic/claude-sonnet-4-6"

[providers.anthropic]
api_key = "sk-from-prefix"
"#;
        assert_eq!(
            inline_provider_token(config),
            Some(("anthropic".into(), "sk-from-prefix".into()))
        );
    }

    #[test]
    fn no_inline_key_is_none() {
        let config = r#"version = 1

[default]
model = "anthropic/claude-sonnet-4-6"
"#;
        assert_eq!(inline_provider_token(config), None);
    }

    #[test]
    fn empty_inline_key_is_none() {
        let config = r#"[default]
provider = "x"

[providers.x]
api_key = ""
"#;
        assert_eq!(inline_provider_token(config), None);
    }

    #[test]
    fn unparsable_config_is_none() {
        assert_eq!(inline_provider_token("not toml at all ]]"), None);
    }

    #[test]
    fn unknown_provider_table_is_none() {
        let config = r#"[default]
provider = "zai"

[providers.other]
api_key = "sk-someone-elses"
"#;
        assert_eq!(inline_provider_token(config), None);
    }

    fn fixture(label: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "tina-discover-{}-{}",
            label,
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).expect("fixture dir");
        dir
    }

    #[test]
    fn the_mount_is_a_stage5_shaped_snapshot_of_a_real_config() {
        let home = fixture("real");
        std::fs::create_dir_all(home.join(".tina")).unwrap();
        std::fs::write(home.join(".tina").join("config"), "version = 1\n").unwrap();

        let mount = discover_config_mount(&home).expect("a real config resolves");
        let mounted = std::fs::read_to_string(mount.directory.path().join("config")).expect("mounted config");
        assert_eq!(mounted, "version = 1\n");
        assert!(
            std::fs::metadata(mount.directory.path()).unwrap().is_dir(),
            "the mount is a directory containing a real config file"
        );
        std::fs::remove_dir_all(&home).ok();
    }

    #[test]
    fn a_symlinked_config_snapshots_the_resolved_file() {
        // The dotfile-manager layout: ~/.tina/config -> elsewhere/tina.conf.
        // The snapshot takes the RESOLVED contents, so the guest's
        // config/config lookup works without following symlinks inside
        // the mount (the macOS-class init trap).
        let home = fixture("symlink");
        let elsewhere = fixture("elsewhere");
        std::fs::create_dir_all(home.join(".tina")).unwrap();
        std::fs::write(elsewhere.join("tina.conf"), "version = 2\n").unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink(
            elsewhere.join("tina.conf"),
            home.join(".tina").join("config"),
        )
        .unwrap();

        let mount = discover_config_mount(&home).expect("a symlinked config resolves");
        let mounted = std::fs::read_to_string(mount.directory.path().join("config")).expect("mounted config");
        assert_eq!(mounted, "version = 2\n", "the resolved contents are mounted");
        std::fs::remove_dir_all(&home).ok();
        std::fs::remove_dir_all(&elsewhere).ok();
    }

    #[test]
    fn the_models_dev_cache_is_carried_verbatim_when_present() {
        let home = fixture("cache");
        std::fs::create_dir_all(home.join(".tina").join("cache")).unwrap();
        std::fs::write(home.join(".tina").join("config"), "version = 1\n").unwrap();
        let cache_body = r#"\"zai-coding-plan\": {\"npm\": \"@ai-sdk/openai-compatible\"}"#;
        std::fs::write(
            home.join(".tina").join("cache").join("models.dev.providers.json"),
            format!("{{{cache_body}}}"),
        )
        .unwrap();

        let mount = discover_config_mount(&home).expect("resolves");
        let carried = std::fs::read_to_string(
            mount.directory.path().join(".tina").join("cache").join("models.dev.providers.json"),
        )
        .expect("the cache is carried into the snapshot");
        assert_eq!(carried, format!("{{{cache_body}}}"), "verbatim bytes");
        std::fs::remove_dir_all(&home).ok();
    }

    #[test]
    fn an_absent_cache_is_absent_from_the_snapshot() {
        let home = fixture("nocache");
        std::fs::create_dir_all(home.join(".tina")).unwrap();
        std::fs::write(home.join(".tina").join("config"), "version = 1\n").unwrap();

        let mount = discover_config_mount(&home).expect("resolves");
        assert!(
            !mount.directory.path().join(".tina").exists(),
            "no cache means no .tina subtree in the snapshot"
        );
        std::fs::remove_dir_all(&home).ok();
    }

    #[test]
    fn sensitive_config_values_are_removed_from_the_read_only_snapshot() {
        let home = tempfile::tempdir().unwrap();
        let source = home.path().join(".tina").join("config");
        std::fs::create_dir_all(source.parent().unwrap()).unwrap();
        std::fs::write(&source, r#"
[default]
provider = "test"
model = "test/model"
[providers.test]
api_key = "selected-credential"
[providers.other]
auth_token = "unrelated-credential"
[mcp.servers.test]
secret = "connector-credential"
"#).unwrap();
        let mount = discover_config_mount(home.path()).unwrap();
        let snapshot = std::fs::read_to_string(mount.directory.path().join("config")).unwrap();
        assert!(!snapshot.contains("credential"));
        assert_eq!(mount.token, Some(("test".into(), "selected-credential".into())));
    }

    #[test]
    fn session_mount_contains_only_the_selected_inode() {
        let home = tempfile::tempdir().unwrap();
        let source = home.path().join("state.jsonl");
        std::fs::write(home.path().join("unrelated"), "other data").unwrap();
        let mount = stage_session_store(&source).unwrap();
        assert_eq!(std::fs::read_dir(mount.path()).unwrap().count(), 1);
        std::fs::write(mount.path().join("sessions.jsonl"), "saved").unwrap();
        drop(mount);
        assert_eq!(std::fs::read_to_string(&source).unwrap(), "saved");
    }

    #[test]
    fn missing_config_carries_the_friendly_message() {
        let home = fixture("missing");
        let error = discover_config_mount(&home).expect_err("no config is an error");
        assert!(
            error.contains(&format!(
                "no tina config found at {}",
                home.join(".tina").join("config").display()
            )),
            "error: {error}"
        );
        assert!(error.contains("run tina once to create one"));
        assert!(error.contains("--config-file=<path>"));
        std::fs::remove_dir_all(&home).ok();
    }

    #[test]
    fn a_directory_where_the_config_belongs_is_not_a_config() {
        let home = fixture("dirconfig");
        std::fs::create_dir_all(home.join(".tina").join("config")).unwrap();
        let error = discover_config_mount(&home).expect_err("a directory is not a config");
        assert!(error.contains("no tina config found at"), "error: {error}");
        std::fs::remove_dir_all(&home).ok();
    }
}
