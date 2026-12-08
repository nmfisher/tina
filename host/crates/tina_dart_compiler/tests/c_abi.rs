//! The C ABI contract of the add-on, exercised in-process: the Dart VM runs
//! inside the test binary, so a Dart-level `exit()` that reached the process
//! would take the test runner down — these tests only pass if the
//! interception holds. No SDK, no flags: dart2wasm and its platform dill are
//! embedded in the library under test.
//!
//! `tests/../src/lib.rs` is linked as an rlib here, so the exports are
//! called through their real signatures (the host uses libloading on the
//! cdylib; same symbols).

use std::ffi::{CStr, CString, c_char};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

// The real exports, linked from the crate (an rlib for the tests): the host
// reaches the same symbols through libloading on the cdylib.
use tina_dart_compiler::{
    TINA_COMPILER_COMPILE_FAILED, TINA_COMPILER_EINVAL, TINA_COMPILER_OK,
    tina_compiler_free_error, tina_compile_dart_to_core_wasm,
};

static UNIQUE: AtomicU64 = AtomicU64::new(0);

fn scratch(label: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "tina-dart-compiler-{label}-{}-{}",
        std::process::id(),
        UNIQUE.fetch_add(1, Ordering::Relaxed)
    ));
    std::fs::create_dir_all(&dir).expect("scratch dir");
    dir
}

/// A work dir the way the host's compile service leaves it: the staged
/// entry point and a package_config.json (the host writes it in-process;
/// an empty package list is a valid one for a file without imports).
fn work_dir(label: &str, entry: &str, source: &str) -> PathBuf {
    let work = scratch(label);
    std::fs::create_dir_all(work.join("bin")).expect("bin");
    std::fs::create_dir_all(work.join(".dart_tool")).expect(".dart_tool");
    std::fs::write(work.join("bin").join(entry), source).expect("entry");
    std::fs::write(
        work.join(".dart_tool/package_config.json"),
        r#"{"configVersion": 2, "packages": []}"#,
    )
    .expect("package_config");
    work
}

/// Calls the ABI with owned C strings; returns (code, error, error pointer).
struct Outcome {
    code: i32,
    error: Option<String>,
    raw: *mut c_char,
}

fn compile(work: &Path, entry: &str, output: &Path) -> Outcome {
    let work_dir = CString::new(work.to_string_lossy().into_owned()).expect("work_dir cstring");
    let entry = CString::new(entry).expect("entry cstring");
    let output = CString::new(output.to_string_lossy().into_owned()).expect("output cstring");
    let mut err: *mut c_char = std::ptr::null_mut();
    let code = tina_compile_dart_to_core_wasm(
        work_dir.as_ptr(),
        entry.as_ptr(),
        output.as_ptr(),
        &mut err,
    );
    let error = if err.is_null() {
        None
    } else {
        // SAFETY: the pointer is a strdup'd C string from the shim.
        Some(unsafe { CStr::from_ptr(err).to_string_lossy().into_owned() })
    };
    Outcome { code, error, raw: err }
}

impl Drop for Outcome {
    fn drop(&mut self) {
        tina_compiler_free_error(self.raw);
    }
}

fn is_wasm(path: &Path) -> bool {
    let bytes = std::fs::read(path).unwrap_or_default();
    bytes.starts_with(b"\0asm")
}

const HELLO: &str = "void main(List<String> args) { print('hello from dart2wasm'); }\n";
const BROKEN: &str = "void main() { int x = 'not an int'; }\n";

#[test]
fn a_trivial_program_compiles_to_a_core_module() {
    let work = work_dir("ok", "hello.dart", HELLO);
    let output = work.join("build/hello.core.wasm");
    let outcome = compile(&work, "bin/hello.dart", &output);
    assert_eq!(outcome.code, TINA_COMPILER_OK, "error: {:?}", outcome.error);
    assert!(outcome.error.is_none(), "no error text on success");
    assert!(is_wasm(&output), "the module must carry the wasm header");
    // dart2wasm wrote the side file the host's componentizer does not need
    // but PR 1's pipeline produced too.
    assert!(
        work.join("build/recorded_uses.json").is_file(),
        "recorded_uses.json beside the module"
    );
    // The embedded platform dill was materialized where dart2wasm read it.
    assert!(work.join("build/dart2wasm_standalone_platform.dill").is_file());
}

#[test]
fn a_work_dir_with_spaces_in_its_path_compiles() {
    // The base URI the shim hands dart2wasm is percent-encoded (review
    // nit): a space in the work dir must not turn into a URI the frontend
    // parses differently from the path it was built from.
    let work = work_dir("space dir", "hello.dart", HELLO);
    assert!(work.to_string_lossy().contains(' '), "{:?}: the label must put a space in the path", work);
    let output = work.join("build/hello.core.wasm");
    let outcome = compile(&work, "bin/hello.dart", &output);
    assert_eq!(outcome.code, TINA_COMPILER_OK, "error: {:?}", outcome.error);
    assert!(is_wasm(&output));
    assert!(work.join("build/recorded_uses.json").is_file());
}

#[test]
fn a_second_compile_in_the_same_process_works() {
    // The VM is initialized once per process; each compile is its own
    // isolate group on top of it.
    for i in 0..2 {
        let work = work_dir(&format!("twice-{i}"), "hello.dart", HELLO);
        let output = work.join("build/hello.core.wasm");
        let outcome = compile(&work, "bin/hello.dart", &output);
        assert_eq!(outcome.code, TINA_COMPILER_OK, "compile {i}: {:?}", outcome.error);
        assert!(is_wasm(&output));
    }
}

#[test]
fn a_failing_compile_returns_an_error_and_the_process_survives() {
    let work = work_dir("broken", "broken.dart", BROKEN);
    let output = work.join("build/broken.core.wasm");
    let outcome = compile(&work, "bin/broken.dart", &output);
    assert_eq!(outcome.code, TINA_COMPILER_COMPILE_FAILED);
    let error = outcome.error.clone().expect("an error string");
    // dart2wasm reports compile errors through `exitCode = 254`; the exact
    // value is its business, a nonzero code through the recorder is ours.
    assert!(
        error.contains("exited with code ") && !error.contains("code 0)"),
        "dart2wasm's exit code in the error, got {error:?}"
    );
    assert!(!output.exists(), "no module for a failed compile");
    // And the library is still usable afterwards.
    let work = work_dir("after-broken", "hello.dart", HELLO);
    let output = work.join("build/hello.core.wasm");
    let outcome = compile(&work, "bin/hello.dart", &output);
    assert_eq!(outcome.code, TINA_COMPILER_OK, "{:?}", outcome.error);
}

#[test]
fn a_dart_level_exit_is_intercepted_not_fatal() {
    // dart2wasm only ever ends a compile through `exitCode`; the exit()s it
    // can reach are its argument handling (package:args exits 64 on --help
    // and on unknown flags) and frontend aborts. The ABI's argument list is
    // fixed, so the tests reach the shim's raw-argument entry to pin the
    // interception with --help. If exit() reached the process, the test
    // runner would die with status 64 and this file would report far worse
    // than a failure.
    let (code, error) = tina_dart_compiler::run_dart2wasm_for_tests(&["--help"]);
    assert_eq!(code, TINA_COMPILER_COMPILE_FAILED);
    assert_eq!(
        error.as_deref(),
        Some("dart2wasm called exit(64)"),
        "the exit code is captured, not executed"
    );
    // The library keeps working: the isolate was shut down, not the VM.
    let work = work_dir("after-exit", "hello.dart", HELLO);
    let output = work.join("build/hello.core.wasm");
    let outcome = compile(&work, "bin/hello.dart", &output);
    assert_eq!(outcome.code, TINA_COMPILER_OK, "{:?}", outcome.error);
    assert!(is_wasm(&output));
}

#[test]
fn an_unknown_dart2wasm_flag_is_an_error_not_a_death() {
    let (code, error) = tina_dart_compiler::run_dart2wasm_for_tests(&["--no-such-flag"]);
    assert_eq!(code, TINA_COMPILER_COMPILE_FAILED, "{error:?}");
    assert!(error.is_some());
}

#[test]
fn a_usage_error_through_dart2wasm_is_an_error_not_a_death() {
    // An entry point that does not exist: dart2wasm's own argument handling
    // (package:args / the frontend) reports it and ends with a nonzero
    // exitCode — the exact shape of a host-side staging mistake.
    let work = work_dir("noentry", "hello.dart", HELLO);
    let output = work.join("build/none.core.wasm");
    let outcome = compile(&work, "bin/missing.dart", &output);
    assert_eq!(outcome.code, TINA_COMPILER_COMPILE_FAILED, "{:?}", outcome.error);
    assert!(outcome.error.is_some());
}

#[test]
fn bad_arguments_are_refused_before_the_vm_runs() {
    let work = work_dir("badargs", "hello.dart", HELLO);
    let output = work.join("build/x.core.wasm");
    let escaping = compile(&work, "../../etc/passwd", &output);
    assert_eq!(escaping.code, TINA_COMPILER_EINVAL);
    assert!(escaping.error.as_deref().unwrap().contains("escapes"));
    let absolute = compile(&work, "/etc/passwd", &output);
    assert_eq!(absolute.code, TINA_COMPILER_EINVAL);
    let no_packages = scratch("nopackages");
    std::fs::create_dir_all(no_packages.join("bin")).expect("bin");
    std::fs::copy(work.join("bin/hello.dart"), no_packages.join("bin/hello.dart")).expect("copy");
    let outcome = compile(&no_packages, "bin/hello.dart", &output);
    assert_eq!(outcome.code, TINA_COMPILER_EINVAL);
    assert!(outcome.error.as_deref().unwrap().contains("package_config.json"));
    // Null pointers are documented as EINVAL.
    let mut err: *mut c_char = std::ptr::null_mut();
    let code = tina_compile_dart_to_core_wasm(
        std::ptr::null(),
        std::ptr::null(),
        std::ptr::null(),
        &mut err,
    );
    assert_eq!(code, TINA_COMPILER_EINVAL);
    assert!(!err.is_null(), "a diagnostic even for null arguments");
    tina_compiler_free_error(err);
}
