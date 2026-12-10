//! Process isolation for the compiler add-on: the host re-execs itself as
//! `tina-wasm-host --internal-compile ...`, the child dlopens
//! `libtina_dart_compiler` and runs the trusted compile pipeline with the
//! dart2wasm step in-process (`CompileService::compile_inner` with
//! `in_child` set), then writes a result file; the parent spawns it under
//! the step timeout and reads that file. A hang, crash or runaway allocation
//! in the Dart VM takes the child down, never the host — the host's own
//! address space never holds a line of dart2wasm.
//!
//! The protocol is deliberately file-based, not stdout-based: dart2wasm's
//! diagnostics go to the child's stdout/stderr and must not be mistaken for
//! the result. The parent captures them and keeps them for the failure
//! detail (and forwards them to its own stderr on success, so compiler
//! warnings stay visible).
//!
//! ```text
//! tina-wasm-host --internal-compile --source <plugin dir> --output <component> \
//!     --result <json> [--custom] [--compiler-lib <lib>] [--work-root <dir>] \
//!     [--dart-sdk <sdk> --wasm-home <checkout>] [--componentize-bin <bin>] [--bindings-dir <dir>] [--allow-custom-wit]
//! ```
//! `--custom` is the consented custom-world path (the registry gates it before
//! the parent ever spawns); the dev-only options are forwarded so the A/B
//! reference paths keep working through the child. The child exits 0 when it
//! wrote a result file (whatever it says), 2 on a usage error.

use std::ffi::{CStr, CString, c_char, c_int};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Instant;

use libloading::{Library, Symbol};

use crate::compile_service::{
    CompileFailure, CompileOutcome, CompileService, CompileServiceConfig, DEFAULT_STEP_TIMEOUT,
};

/// The C ABI of the add-on (`host/crates/tina_dart_compiler`), as the host
/// sees it: exactly these two symbols, nothing else is looked up.
type CompileFn = unsafe extern "C" fn(
    work_dir: *const c_char,
    entry_rel_path: *const c_char,
    output_wasm_path: *const c_char,
    err_out: *mut *mut c_char,
) -> c_int;
type FreeErrorFn = unsafe extern "C" fn(err: *mut c_char);

pub const TINA_COMPILER_OK: c_int = 0;
pub const TINA_COMPILER_COMPILE_FAILED: c_int = 1;
pub const TINA_COMPILER_EINVAL: c_int = 2;
pub const TINA_COMPILER_SETUP_FAILED: c_int = 3;

const CHILD_FLAG: &str = "--internal-compile";

/// The parent side: spawn the isolated child and read its result. The
/// child runs the whole pipeline (staging, package config, dart2wasm through
/// the add-on, componentize, stamp) on [source] into [output]; this side
/// only waits — under the service's step timeout — and reports.
pub fn compile_isolated(
    service: &CompileService,
    source: &Path,
    output: &Path,
    force_witgen: bool,
) -> Result<CompileOutcome, CompileFailure> {
    let config = service.config();
    let started = Instant::now();
    let failure = |detail: String| CompileFailure {
        custom_world_required: false,
        compiler_missing: false,
        step: "dart2wasm",
        detail,
    };
    if let Some(parent) = output.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| failure(format!("creating {}: {e}", parent.display())))?;
    }
    let result_path = output.with_extension("compile-result.json");
    let _ = std::fs::remove_file(&result_path);
    let exe = config
        .isolation_exe
        .clone()
        .unwrap_or_else(|| std::env::current_exe().expect("current exe"));
    let mut command = child_command(&exe, source, output, &result_path, force_witgen, config);
    // The child inherits nothing of the host's environment that would
    // change the compile: the pipeline's inputs are paths. (PATH stays for
    // the dev componentize subprocess.)
    let outcome = crate::compile_service::run_with_timeout(&mut command, config.step_timeout)
        .map_err(failure)?;
    // dart2wasm's diagnostics and the pipeline's own notes: forwarded.
    if !outcome.stderr.is_empty() {
        eprint!("{}", String::from_utf8_lossy(&outcome.stderr));
    }
    let read_result = || -> Result<Option<serde_json::Value>, String> {
        match std::fs::read(&result_path) {
            Ok(bytes) => Ok(Some(
                serde_json::from_slice(&bytes).map_err(|e| format!("parsing {}: {e}", result_path.display()))?,
            )),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(format!("reading {}: {e}", result_path.display())),
        }
    };
    let result = read_result().map_err(failure)?;
    let _ = std::fs::remove_file(&result_path);
    match result {
        Some(value) => {
            if value.get("ok").and_then(|ok| ok.as_bool()) == Some(true) {
                let artifact = value
                    .get("artifact")
                    .and_then(|a| a.as_str())
                    .ok_or_else(|| failure("the child's result names no artifact".into()))?;
                let sha256 = value
                    .get("sha256")
                    .and_then(|a| a.as_str())
                    .ok_or_else(|| failure("the child's result names no sha256".into()))?;
                let steps: Vec<String> = value
                    .get("steps")
                    .and_then(|s| s.as_array())
                    .map(|steps| steps.iter().filter_map(|s| s.as_str().map(str::to_owned)).collect())
                    .unwrap_or_default();
                Ok(CompileOutcome {
                    artifact: PathBuf::from(artifact),
                    sha256: sha256.to_owned(),
                    duration: started.elapsed(),
                    steps,
                })
            } else {
                Err(CompileFailure {
                    custom_world_required: value
                        .get("custom_world_required")
                        .and_then(|b| b.as_bool())
                        .unwrap_or(false),
                    compiler_missing: value
                        .get("compiler_missing")
                        .and_then(|b| b.as_bool())
                        .unwrap_or(false),
                    // The child's own step name travels in the detail: the
                    // registry and the engine only distinguish the flags.
                    step: "dart2wasm",
                    detail: match (value.get("step").and_then(|s| s.as_str()), value.get("detail").and_then(|d| d.as_str())) {
                        (Some(step), Some(detail)) => format!("{step}: {detail}"),
                        (_, Some(detail)) => detail.to_owned(),
                        _ => "the child reported a failure without a detail".to_owned(),
                    },
                })
            }
        }
        None => {
            if outcome.status.success() {
                return Err(failure(format!(
                    "the compile child exited 0 without writing {}",
                    result_path.display()
                )));
            }
            Err(failure(format!(
                "the compile child died (exit {:?}) without a result — a crash in the \\
                 compiler add-on; stdout: {}\nstderr: {}",
                outcome.status.code(),
                String::from_utf8_lossy(&outcome.stdout),
                String::from_utf8_lossy(&outcome.stderr)
            )))
        }
    }
}

/// The child's command line (also what `main.rs` dispatches on).
pub fn child_command(
    exe: &Path,
    source: &Path,
    output: &Path,
    result: &Path,
    force_witgen: bool,
    config: &CompileServiceConfig,
) -> Command {
    let mut command = Command::new(exe);
    command.arg(CHILD_FLAG).arg("--source").arg(source).arg("--output").arg(output).arg("--result").arg(result);
    if force_witgen {
        command.arg("--custom");
    }
    if let Some(library) = &config.compiler_library {
        command.arg("--compiler-lib").arg(library);
    }
    command.arg("--work-root").arg(&config.work_root);
    if let Some(bin) = &config.componentize_bin {
        command.arg("--componentize-bin").arg(bin);
    }
    if let Some(dir) = &config.bindings_dir {
        command.arg("--bindings-dir").arg(dir);
    }
    if config.allow_custom_wit {
        command.arg("--allow-custom-wit");
    }
    command
}

/// The child side of `main.rs`: parses the protocol, runs the pipeline with
/// the dart2wasm step through the add-on, writes the result. Returns the
/// exit code: 0 when a result file was written, 2 on a usage error (the
/// message on stderr), 1 when the result could not be written.
pub fn internal_compile_main(args: &[String]) -> i32 {
    match run_internal_compile(args) {
        Ok(code) => code,
        Err(usage) => {
            eprintln!("tina-wasm-host --internal-compile: {usage}");
            2
        }
    }
}

fn run_internal_compile(args: &[String]) -> Result<i32, String> {
    let mut dart_sdk = PathBuf::new();
    let mut wasm_home = PathBuf::new();
    let mut source = None;
    let mut output = None;
    let mut result = None;
    let mut force_witgen = false;
    let mut library = None;
    let mut work_root = None;
    let mut componentize_bin = None;
    let mut bindings_dir = None;
    let mut allow_custom_wit = false;
    let mut args = args.iter();
    while let Some(arg) = args.next() {
        let mut value = |name: &str| -> Result<String, String> {
            args.next().cloned().ok_or_else(|| format!("{name} needs a value"))
        };
        match arg.as_str() {
            "--dart-sdk" => dart_sdk = value("--dart-sdk")?.into(),
            "--wasm-home" => wasm_home = value("--wasm-home")?.into(),
            "--source" => source = Some(value("--source")?),
            "--output" => output = Some(value("--output")?),
            "--result" => result = Some(value("--result")?),
            "--compiler-lib" => library = Some(value("--compiler-lib")?),
            "--work-root" => work_root = Some(value("--work-root")?),
            "--componentize-bin" => componentize_bin = Some(value("--componentize-bin")?),
            "--bindings-dir" => bindings_dir = Some(value("--bindings-dir")?),
            "--custom" => force_witgen = true,
            "--allow-custom-wit" => allow_custom_wit = true,
            other => return Err(format!("unknown argument {other:?}")),
        }
    }
    let source = source.ok_or("--source is required")?;
    let output = output.ok_or("--output is required")?;
    let result = result.ok_or("--result is required")?;
    if dart_sdk.as_os_str().is_empty() != wasm_home.as_os_str().is_empty() {
        return Err("--dart-sdk and --wasm-home must be supplied together".into());
    }
    let config = CompileServiceConfig {
        dart_sdk,
        wasm_home,
        work_root: PathBuf::from(work_root.unwrap_or_else(|| {
            std::env::temp_dir().join("tina-plugin-builds").join("build").to_string_lossy().into_owned()
        })),
        step_timeout: DEFAULT_STEP_TIMEOUT,
        bindings_dir: bindings_dir.map(PathBuf::from),
        allow_custom_wit,
        // Confinement was the parent's check (it has the preopens); the
        // child only ever receives a path the parent admitted.
        allowed_source_roots: Vec::new(),
        componentize_bin: componentize_bin.map(PathBuf::from),
        compiler_library: library.map(PathBuf::from),
        isolation_exe: None,
        in_child: true,
    };
    let service = CompileService::new(config);
    let outcome = service.compile_inner(Path::new(&source), Path::new(&output), force_witgen);
    let value = match &outcome {
        Ok(outcome) => serde_json::json!({
            "ok": true,
            "artifact": outcome.artifact.to_string_lossy(),
            "sha256": outcome.sha256,
            "duration_ms": outcome.duration.as_millis() as u64,
            "steps": outcome.steps,
        }),
        Err(failure) => serde_json::json!({
            "ok": false,
            "step": failure.step,
            "detail": failure.detail,
            "custom_world_required": failure.custom_world_required,
            "compiler_missing": failure.compiler_missing,
        }),
    };
    if let Err(error) = std::fs::write(&result, value.to_string()) {
        eprintln!("tina-wasm-host --internal-compile: writing the result {result}: {error}");
        return Ok(1);
    }
    Ok(0)
}

/// Step 5 on the add-on path: `tina_compile_dart_to_core_wasm` through
/// libloading, in this process. Returns the library's own timing line.
pub fn dart2wasm_via_addon(
    library: &Path,
    work: &Path,
    entry: &str,
    core_module: &Path,
) -> Result<String, CompileFailure> {
    let started = Instant::now();
    let failure = |detail: String| CompileFailure {
        custom_world_required: false,
        compiler_missing: false,
        step: "dart2wasm",
        detail,
    };
    // SAFETY: the library was verified against the digest baked into this
    // binary before this path was taken (compiler_addon.rs); loading it is
    // the point of the consent flow. It is loaded for the child's lifetime.
    let library = unsafe { Library::new(library) }
        .map_err(|e| failure(format!("dlopen of the compiler add-on: {e}")))?;
    // SAFETY: the symbols are looked up by name and have the signatures the
    // add-on's header fixes; they are called below with valid C strings.
    let (compile, free_error): (Symbol<CompileFn>, Symbol<FreeErrorFn>) = unsafe {
        (
            library
                .get(b"tina_compile_dart_to_core_wasm")
                .map_err(|e| failure(format!("the add-on does not export tina_compile_dart_to_core_wasm: {e}")))?,
            library
                .get(b"tina_compiler_free_error")
                .map_err(|e| failure(format!("the add-on does not export tina_compiler_free_error: {e}")))?,
        )
    };
    let work_dir = CString::new(work.to_string_lossy().into_owned()).map_err(|_| failure("work dir path".into()))?;
    let entry = CString::new(entry).map_err(|_| failure("entry path".into()))?;
    let output = CString::new(core_module.to_string_lossy().into_owned())
        .map_err(|_| failure("output path".into()))?;
    let mut error: *mut c_char = std::ptr::null_mut();
    // SAFETY: see above; err_out is a valid, writable pointer.
    let code = unsafe { compile(work_dir.as_ptr(), entry.as_ptr(), output.as_ptr(), &mut error) };
    let detail = if error.is_null() {
        None
    } else {
        // SAFETY: the add-on strdup'd it; copied before freeing.
        let text = Some(unsafe { CStr::from_ptr(error) }.to_string_lossy().into_owned());
        // SAFETY: same library.
        unsafe { free_error(error) };
        text
    };
    match code {
        TINA_COMPILER_OK => Ok(format!(
            "{} ms in the add-on",
            started.elapsed().as_millis()
        )),
        TINA_COMPILER_COMPILE_FAILED => Err(failure(detail.unwrap_or_else(|| "dart2wasm failed".into()))),
        TINA_COMPILER_EINVAL => Err(failure(format!(
            "the add-on refused the arguments: {}",
            detail.unwrap_or_default()
        ))),
        TINA_COMPILER_SETUP_FAILED => Err(failure(format!(
            "the add-on could not start the Dart VM: {}",
            detail.unwrap_or_default()
        ))),
        other => Err(failure(format!("the add-on returned an unknown status {other}"))),
    }
}
