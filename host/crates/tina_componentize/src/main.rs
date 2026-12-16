//! `tina-componentize`: the packaging step that turns a dart2wasm core
//! module into a WebAssembly component, with the C modules linked in.
//!
//! This is the same componentizer the host's compile service runs
//! in-process (`host/src/componentize`), exposed as a standalone binary
//! so the build pipeline (and CI) can run it without building the whole
//! wasmtime host. The extension over the plugin path is `--module`: an
//! extra core module the program imports by name, instantiated against
//! the runtime helpers and passed to the program instantiation. The
//! symbol-to-module mapping is the import module name in the Dart
//! source (`@pragma('wasm:import', 'fixture.fix_count')`), resolved
//! here; there is no hand-written glue and no per-function host wrapper.
//!
//! ```text
//! tina-componentize \
//!   --core app.dart2.wasm \
//!   --abi wasmdart_tests_fixture_app.json \
//!   --runtime-helpers runtime_helpers.wasm \
//!   --world fixture-app \
//!   --module fixture=fixture.wasm \
//!   --output app.component.wasm
//! ```
//!
//! The outputs are rebuilt atomically: the files a previous run left at
//! `--output` and `--report` are removed before the link is attempted,
//! and the new ones are written whole (a temporary file renamed into
//! place). A failed run exits nonzero, names the cause and leaves no
//! component and no success report at those paths — so a failed rebuild
//! to the SAME paths never leaves the previous run's artifacts behind.

#[allow(dead_code)]
#[path = "../../../src/componentize/mod.rs"]
mod componentize;

use std::{fs, process::ExitCode};

use componentize::{componentize, ExtraModule, Inputs};

fn main() -> ExitCode {
    match run() {
        Ok(report) => {
            if !report.is_empty() {
                println!("{report}");
            }
            ExitCode::SUCCESS
        }
        Err(message) => {
            eprintln!("tina-componentize: {message}");
            ExitCode::FAILURE
        }
    }
}

fn run() -> Result<String, String> {
    let mut core = None;
    let mut abi = None;
    let mut runtime_helpers = None;
    let mut world = None;
    let mut output = None;
    let mut report_path = None;
    let mut modules: Vec<(String, String)> = Vec::new();

    let mut arguments = std::env::args().skip(1);
    while let Some(argument) = arguments.next() {
        let mut value = |what: &str| -> Result<String, String> {
            arguments
                .next()
                .ok_or_else(|| format!("{what} needs a value"))
        };
        match argument.as_str() {
            "--core" => core = Some(value("--core")?),
            "--abi" => abi = Some(value("--abi")?),
            "--runtime-helpers" => runtime_helpers = Some(value("--runtime-helpers")?),
            "--world" => world = Some(value("--world")?),
            "--output" => output = Some(value("--output")?),
            "--report" => report_path = Some(value("--report")?),
            "--module" => {
                let spec = value("--module")?;
                let (name, path) = spec
                    .split_once('=')
                    .ok_or_else(|| format!("--module expects <name>=<path>, got {spec}"))?;
                if name.is_empty() || path.is_empty() {
                    return Err(format!("--module expects <name>=<path>, got {spec}"));
                }
                modules.push((name.to_owned(), path.to_owned()));
            }
            "--help" | "-h" => {
                println!(
                    "usage: tina-componentize --core <core.wasm> --abi <abi.json> \
                     --runtime-helpers <runtime_helpers.wasm> --world <world> \
                     [--module <name>=<core.wasm>]... --output <component.wasm> \
                     [--report <report.json>]"
                );
                return Ok(String::new());
            }
            other => return Err(format!("unknown argument {other}")),
        }
    }

    let core = read_required("--core", core)?;
    let abi = read_required("--abi", abi)?;
    let runtime_helpers = read_required("--runtime-helpers", runtime_helpers)?;
    let world = world.ok_or("missing --world")?;
    let output = output.ok_or("missing --output")?;

    // Atomic rebuild. Whatever a previous run left at the output paths is
    // gone BEFORE the link is attempted, and the new files appear whole
    // or not at all (`write_whole`): a failed rebuild never leaves an
    // older component or success report that looks fresh — at these
    // paths or anywhere. (Deleting on failure instead would leave the
    // stale pair behind whenever the failure path itself dies — a panic,
    // a kill, a full disk — so the removal comes first.)
    remove_previous_output(&output)?;
    if let Some(path) = &report_path {
        remove_previous_output(path)?;
    }

    let mut module_bytes = Vec::with_capacity(modules.len());
    for (name, path) in &modules {
        let bytes = fs::read(path).map_err(|error| format!("reading module {name} ({path}): {error}"))?;
        module_bytes.push(bytes);
    }
    let extra_modules: Vec<ExtraModule<'_>> = modules
        .iter()
        .zip(module_bytes.iter())
        .map(|((name, _), bytes)| ExtraModule {
            name: name.as_str(),
            bytes: bytes.as_slice(),
        })
        .collect();

    let (component, report) = componentize(&Inputs {
        core_module: &core,
        abi_json: &abi,
        runtime_helpers: &runtime_helpers,
        world: &world,
        extra_modules: &extra_modules,
        admit_clocks: true,
    })?;

    write_whole(&output, &component).map_err(|error| format!("writing the component: {error}"))?;

    let text = format!(
        "component: {output}\n\
         core module: {} bytes\n\
         component: {} bytes\n\
         imports: {}\n\
         rewired: {}\n\
         stubbed: {}\n\
         renamed: {}\n\
         wired: {}\n\
         shared memories: {}\n\
         extra modules: {}",
        report.core_module_bytes,
        report.component_bytes,
        report.imports.join(", "),
        report.rewired.join(", "),
        report.stubbed.join(", "),
        report.renamed.join(", "),
        report.wired.join(", "),
        report.shared_memories.join(", "),
        report.extra_modules.join(", "),
    );

    if let Some(path) = report_path {
        let json = serde_json::json!({
            "core_module_bytes": report.core_module_bytes,
            "component_bytes": report.component_bytes,
            "imports": report.imports,
            "rewired": report.rewired,
            "stubbed": report.stubbed,
            "renamed": report.renamed,
            "wired": report.wired,
            "shared_memories": report.shared_memories,
            "extra_modules": report.extra_modules,
        });
        let text = serde_json::to_string_pretty(&json).map_err(|error| error.to_string())?;
        write_whole(&path, text.as_bytes())
            .map_err(|error| format!("writing the report: {error}"))?;
    }

    Ok(text)
}

/// The output contract, part 1: the file a previous run left at [path]
/// is removed before anything is built, so a failed rebuild cannot leave
/// it behind looking fresh. A path with no file is fine (a first build).
fn remove_previous_output(path: &str) -> Result<(), String> {
    match fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(format!("removing the previous output {path}: {error}")),
    }
}

/// The output contract, part 2: [bytes] land at [path] whole. They are
/// written to a sibling temporary file that is renamed over the target,
/// so nothing ever reads a half-written component, and a crash mid-write
/// leaves no truncated file at the output path (the previous output is
/// already gone, so the result is "no artifact", not "a stale or partial
/// one").
fn write_whole(path: &str, bytes: &[u8]) -> Result<(), String> {
    let target = std::path::Path::new(path);
    let name = target
        .file_name()
        .map(|name| format!(".{}", name.to_string_lossy()))
        .unwrap_or_else(|| "componentize-output".to_owned());
    let temporary = target
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .unwrap_or_else(|| std::path::Path::new("."))
        .join(format!("{name}.{}.tmp", std::process::id()));
    let written = fs::write(&temporary, bytes).and_then(|()| fs::rename(&temporary, target));
    if written.is_err() {
        let _ = fs::remove_file(&temporary);
    }
    written.map_err(|error| format!("{path}: {error}"))
}

fn read_required(what: &str, path: Option<String>) -> Result<Vec<u8>, String> {
    let path = path.ok_or_else(|| format!("missing {what}"))?;
    fs::read(&path).map_err(|error| format!("reading {what} ({path}): {error}"))
}
