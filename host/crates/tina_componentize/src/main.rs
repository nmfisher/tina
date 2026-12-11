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

    fs::write(&output, &component)
        .map_err(|error| format!("writing the component {}: {error}", output))?;

    let text = format!(
        "component: {output}\n\
         core module: {} bytes\n\
         component: {} bytes\n\
         imports: {}\n\
         rewired: {}\n\
         stubbed: {}\n\
         renamed: {}\n\
         wired: {}\n\
         extra modules: {}",
        report.core_module_bytes,
        report.component_bytes,
        report.imports.join(", "),
        report.rewired.join(", "),
        report.stubbed.join(", "),
        report.renamed.join(", "),
        report.wired.join(", "),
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
            "extra_modules": report.extra_modules,
        });
        fs::write(&path, serde_json::to_string_pretty(&json).map_err(|error| error.to_string())?)
            .map_err(|error| format!("writing the report {}: {error}", path))?;
    }

    Ok(text)
}

fn read_required(what: &str, path: Option<String>) -> Result<Vec<u8>, String> {
    let path = path.ok_or_else(|| format!("missing {what}"))?;
    fs::read(&path).map_err(|error| format!("reading {what} ({path}): {error}"))
}
