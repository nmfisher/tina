//! The public CLI (`tina-componentize`): the packaging boundary's failure
//! behavior, exercised the way the build pipeline and CI use it — a
//! subprocess with file paths. An invalid link must exit nonzero, name
//! the offender, and leave neither an output component nor a success
//! report behind, so a failed rebuild never leaves an artifact a later
//! run could pick up. Every case here is a rebuild over a previous run's
//! artifacts at the SAME paths: the files exist before the CLI runs and
//! must be gone after it fails.

use std::path::PathBuf;
use std::process::Command;

/// The fixture app's witgen document and the runtime helpers, both
/// committed: the inputs the negative cases package against.
const FIXTURE_ABI_JSON: &[u8] = include_bytes!(
    "../../../testdata/c_fixture/dart/lib/src/components/wasmdart_tests_fixture_app.json"
);
const RUNTIME_HELPERS: &[u8] = include_bytes!("../../../toolchain/assets/runtime_helpers.wasm");

fn wat_module(source: &str) -> Vec<u8> {
    wat::parse_str(source).expect("the test module compiles")
}

struct Scratch {
    dir: PathBuf,
}

impl Scratch {
    fn new(label: &str) -> Scratch {
        let dir = std::env::temp_dir().join(format!("tina-componentize-cli-{label}"));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("the scratch directory");
        Scratch { dir }
    }

    fn write(&self, name: &str, bytes: &[u8]) -> PathBuf {
        let path = self.dir.join(name);
        std::fs::write(&path, bytes).expect("write the scratch file");
        path
    }

    /// Runs the CLI with [modules] (`name=path` pairs) and requires the
    /// failure with [expected] in stderr, and no output component or
    /// report on disk. A previous run's artifacts sit at both output
    /// paths before the CLI runs: each case is a failed rebuild to the
    /// same paths, and both files must be gone afterwards.
    fn assert_link_failure(&self, label: &str, modules: &[(&str, Vec<u8>)], expected: &str) {
        self.assert_link_failure_with_program(
            label,
            r#"(module
                 (import "fixture" "fix_count" (func (param i32 i32) (result i32))))"#,
            modules,
            expected,
        );
    }

    /// The same with an explicit [program] (WAT): for the cases that
    /// need the program's own imports to have a shape.
    fn assert_link_failure_with_program(
        &self,
        label: &str,
        program: &str,
        modules: &[(&str, Vec<u8>)],
        expected: &str,
    ) {
        let program = self.write("core.wasm", &wat_module(program));
        let abi = self.write("abi.json", FIXTURE_ABI_JSON);
        let runtime = self.write("runtime_helpers.wasm", RUNTIME_HELPERS);
        let output = self.dir.join("app.component.wasm");
        let report = self.dir.join("app.report.json");
        // What a successful previous run left at the same paths: every
        // failure case is a rebuild over them, and both must be gone.
        assert_eq!(
            self.write("app.component.wasm", b"the previous run's component"),
            output
        );
        assert_eq!(self.write("app.report.json", b"{}"), report);

        let mut command = Command::new(env!("CARGO_BIN_EXE_tina-componentize"));
        command
            .arg("--core")
            .arg(&program)
            .arg("--abi")
            .arg(&abi)
            .arg("--runtime-helpers")
            .arg(&runtime)
            .arg("--world")
            .arg("fixture-app")
            .arg("--output")
            .arg(&output)
            .arg("--report")
            .arg(&report);
        for (name, bytes) in modules {
            let path = self.write(&format!("{name}.wasm"), bytes);
            command.arg("--module").arg(format!("{name}={}", path.display()));
        }
        let result = command.output().expect("the CLI runs");
        assert!(
            !result.status.success(),
            "{label}: the CLI accepted an invalid link:\n{}",
            String::from_utf8_lossy(&result.stderr)
        );
        let stderr = String::from_utf8_lossy(&result.stderr);
        assert!(
            stderr.contains(expected),
            "{label}: the error must name the problem; expected {expected:?} in:\n  {stderr}"
        );
        assert!(
            !output.exists(),
            "{label}: the failed rebuild left the previous run's output component at the \
             same path behind"
        );
        assert!(
            !report.exists(),
            "{label}: the failed rebuild left the previous run's success report at the \
             same path behind"
        );
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn valid_fixture_module() -> Vec<u8> {
    wat_module(
        r#"(module
             (import "env" "memory" (memory 1))
             (func (export "fix_count") (param i32 i32) (result i32) i32.const 0))"#,
    )
}

#[test]
fn the_cli_fails_a_missing_export_and_leaves_no_artifact() {
    let scratch = Scratch::new("missing-export");
    scratch.assert_link_failure(
        "missing-export",
        &[(
            "fixture",
            wat_module(r#"(module (func (export "fix_fill") (param i32 i32) (result i32)))"#),
        )],
        "no function export named fix_count in extra module fixture",
    );
}

#[test]
fn the_cli_fails_a_duplicate_module_name() {
    let scratch = Scratch::new("duplicate-name");
    scratch.assert_link_failure(
        "duplicate-name",
        &[
            ("fixture", valid_fixture_module()),
            ("fixture", valid_fixture_module()),
        ],
        "duplicate extra module name fixture",
    );
}

#[test]
fn the_cli_fails_a_reserved_module_name() {
    let scratch = Scratch::new("reserved-name");
    scratch.assert_link_failure(
        "reserved-name",
        &[("libc", valid_fixture_module())],
        "extra module name libc is reserved",
    );
}

#[test]
fn the_cli_fails_an_unsafe_shared_memory_layout() {
    let scratch = Scratch::new("unsafe-layout");
    scratch.assert_link_failure(
        "unsafe-layout",
        &[(
            "fixture",
            wat_module(
                r#"(module
                     (import "env" "memory" (memory 1))
                     (func (export "fix_count") (param i32 i32) (result i32)
                       i32.const 0)
                     (data (i32.const 1024) "\02\00\00\00"))"#,
            ),
        )],
        "writes static data into the shared memory",
    );
}

#[test]
fn the_cli_fails_a_module_with_its_own_memory_behind_the_program_s_pointers() {
    // dart:ffi's `ffi.memory` makes the runtime helpers' memory the one
    // the program's pointers address; a C module with a private memory
    // would read and write a different address space (the review's
    // out-of-bounds trap in `fix_count`, now a packaging failure).
    let scratch = Scratch::new("private-memory");
    scratch.assert_link_failure_with_program(
        "private-memory",
        r#"(module
             (import "ffi" "memory" (memory 0))
             (import "libc" "memory" (memory 17))
             (import "fixture" "fix_count" (func (param i32 i32) (result i32))))"#,
        &[(
            "fixture",
            wat_module(
                r#"(module
                     (memory 1)
                     (func (export "fix_count") (param i32 i32) (result i32)
                       i32.const 0))"#,
            ),
        )],
        "extra module fixture defines its own linear memory (memory 0), but the program's \
         pointers address the shared runtime memory (it imports ffi.memory",
    );
}

#[test]
fn the_cli_fails_an_unresolved_symbol_from_a_valid_provider() {
    let scratch = Scratch::new("unresolved-symbol");
    scratch.assert_link_failure(
        "unresolved-symbol",
        &[(
            "fixture",
            wat_module(
                r#"(module
                     (import "env" "memory" (memory 1))
                     (import "env" "strlen" (func (param i32) (result i32)))
                     (func (export "fix_count") (param i32 i32) (result i32)
                       i32.const 0))"#,
            ),
        )],
        "no function export named strlen in the runtime helpers",
    );
}
