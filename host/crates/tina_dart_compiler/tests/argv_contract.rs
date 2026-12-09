//! The dart2wasm argument list the add-on's shim builds
//! (src/dart_aot_embedder.cc, `tina_dart_compile`) must stay the compile
//! path's (host/src/compile_service.rs, PR 1's `run("dart2wasm", …)`): flag
//! for flag, in order, the same values. The two are written in two languages
//! by design — the shim embeds the platform dill, the host writes the package
//! config — and a drift on either side is a silent contract change that
//! dart2wasm reports only as its usage and exit 64. This reads both sources
//! and compares each against the list, so a drift fails here, by name.
//!
//! For the record: PR #112's first CI run was read as that failure (usage +
//! exit(64) in the c_abi log). It was the `--help` test's expected output
//! (dart2wasm.dart:276 is `if (results['help']) usage()`); a real rejection
//! prints `Argument Error: FormatException: Could not find an option named
//! "…"` first, and the crash that ended that run was the --mode=product
//! runtime's SIGSEGV on the first real compile. This file exists so the
//! contract question is answered by a test, not by a log read.

use std::env;
use std::fs;
use std::path::Path;

/// The contract as dart2wasm sees it, paths elided.
const EXPECTED: [&str; 12] = [
    "--platform <platform dill>",
    "--packages <work>/.dart_tool/package_config.json",
    "--standalone",
    "--enable-experimental-wasm-interop",
    "--no-minify",
    "--no-strip-wasm",
    "-O0",
    "-Ddart.wasm.baseUri=file://<entry dir>/",
    "-Ddart.wasm.isWindows=<bool>",
    "<entry>",
    "<output>",
    "--recorded-uses <work>/build/recorded_uses.json",
];

/// How each side spells the same value (the expressions, verbatim).
fn normalize(value: &str) -> String {
    match value.trim() {
        // compile_service.rs
        "self.config.dart_sdk.join(PLATFORM_DILL)" => "<platform dill>".into(),
        "work.join(\".dart_tool/package_config.json\")" => {
            "<work>/.dart_tool/package_config.json".into()
        }
        "format!(\"-Ddart.wasm.baseUri={bin_dir_uri}\")" => {
            "-Ddart.wasm.baseUri=file://<entry dir>/".into()
        }
        "format!(\"-Ddart.wasm.isWindows={}\", cfg!(windows))" => {
            "-Ddart.wasm.isWindows=<bool>".into()
        }
        "work.join(&entry)" => "<entry>".into(),
        "&core_module" => "<output>".into(),
        "build_dir.join(\"recorded_uses.json\")" => "<work>/build/recorded_uses.json".into(),
        // dart_aot_embedder.cc
        "dill_path" => "<platform dill>".into(),
        "packages" => "<work>/.dart_tool/package_config.json".into(),
        "\"-Ddart.wasm.baseUri=\" + entry_dir_uri" => {
            "-Ddart.wasm.baseUri=file://<entry dir>/".into()
        }
        "entry" => "<entry>".into(),
        "output_wasm_path" => "<output>".into(),
        "recorded_uses" => "<work>/build/recorded_uses.json".into(),
        // the literal flags
        other => other.trim_matches('"').to_owned(),
    }
}

const VALUED_FLAGS: [&str; 3] = ["--platform", "--packages", "--recorded-uses"];

/// PR 1's invocation: every `.arg(..)` between `Command::new(..dartaotruntime)`
/// and `.current_dir(&work)`, on the platform-dill branch.
fn compile_service_args(source: &str) -> Vec<String> {
    let lines: Vec<&str> = source.lines().collect();
    let start = lines
        .iter()
        .position(|line| {
            line.contains("Command::new(self.config.dart_sdk.join(\"bin/dartaotruntime\"))")
        })
        .expect("compile_service.rs: the dart2wasm Command::new");
    let mut out: Vec<String> = Vec::new();
    let mut in_libraries_spec_branch = false;
    for line in &lines[start + 1..] {
        let s = line.trim().trim_end_matches(';');
        if s.starts_with(".current_dir(") {
            break;
        }
        if in_libraries_spec_branch {
            if s == "}" {
                in_libraries_spec_branch = false;
            }
            continue;
        }
        match s {
            "command.arg(self.config.dart_sdk.join("
            | "\"bin/snapshots/dart2wasm_product.snapshot\","
            | "))"
            | "command"
            | "match sdk_libraries {"
            | "SdkLibraries::PlatformDill => {"
            | "}" => continue,
            "SdkLibraries::LibrariesSpec => {" => {
                in_libraries_spec_branch = true;
                continue;
            }
            _ => {}
        }
        let arg = if let Some(rest) = s.strip_prefix("command.arg(\"--platform\").arg(") {
            out.push("--platform".into());
            rest
        } else {
            s.strip_prefix(".arg(")
                .unwrap_or_else(|| panic!("compile_service.rs: unparsed line {s:?}"))
        };
        let arg = normalize(arg.strip_suffix(')').unwrap_or(arg));
        // The chain spells a valued flag as two `.arg()`s: one argument.
        if let Some(previous) = out.last_mut() {
            if VALUED_FLAGS.contains(&previous.as_str()) {
                *previous = format!("{previous} {arg}");
                continue;
            }
        }
        out.push(arg);
    }
    out
}

/// The shim's `std::vector<std::string> args` in `tina_dart_compile`.
fn shim_args(source: &str) -> Vec<String> {
    let start = source
        .find("const std::vector<std::string> args = {")
        .expect("dart_aot_embedder.cc: the args vector");
    let body = &source[start..];
    let body = &body[body.find('{').expect("dart_aot_embedder.cc: the vector's opening brace") + 1..];
    let end = body.find("\n  };").expect("dart_aot_embedder.cc: the vector's closing brace");
    let body = &body[..end];
    // The Windows branch is one argument either way.
    let if_start = body.find("#if defined(_WIN32)").expect("dart_aot_embedder.cc: the isWindows #if");
    let endif = body[if_start..].find("#endif").expect("dart_aot_embedder.cc: #endif") + if_start + "#endif".len();
    let body = format!(
        "{}-Ddart.wasm.isWindows=<bool>,{}",
        &body[..if_start],
        &body[endif..]
    );
    let mut tokens = body
        .split(',')
        .map(str::trim)
        .filter(|token| !token.is_empty())
        .peekable();
    let mut out: Vec<String> = Vec::new();
    while let Some(token) = tokens.next() {
        // A quoted flag followed by its value (a bare name) is one argument.
        if token.starts_with('"') {
            if let Some(next) = tokens.peek() {
                if !next.starts_with('"') && !next.starts_with('-') {
                    out.push(format!("{} {}", normalize(token), normalize(next)));
                    tokens.next();
                    continue;
                }
            }
        }
        out.push(normalize(token));
    }
    out
}

#[test]
fn the_addon_passes_pr1_s_dart2wasm_arguments_flag_for_flag() {
    let host = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let compile_service =
        fs::read_to_string(host.join("src/compile_service.rs")).expect("host/src/compile_service.rs");
    let shim = fs::read_to_string(Path::new(env!("CARGO_MANIFEST_DIR")).join("src/dart_aot_embedder.cc"))
        .expect("src/dart_aot_embedder.cc");

    let pr1 = compile_service_args(&compile_service);
    let addon = shim_args(&shim);
    assert_eq!(
        pr1, EXPECTED,
        "host/src/compile_service.rs no longer passes PR 1's dart2wasm flag set"
    );
    assert_eq!(
        addon, EXPECTED,
        "the shim's dart2wasm arguments drifted from the compile path's"
    );
}
