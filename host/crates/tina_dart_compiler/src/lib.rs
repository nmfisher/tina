//! The exported half of the Dart compiler add-on: exactly two C functions,
//! the contract tina-wasm-host dlopens in its `--internal-compile` child.
//!
//! `dart2wasm_product.snapshot` and `dart2wasm_standalone_platform.dill` (the --standalone platform summary, PR 1's PLATFORM_DILL) are EMBEDDED
//! from PR 2's bundle at build time (so the add-on is one file: nothing else
//! to download, verify or find), and the Dart VM is linked in statically
//! through the PR 2 archives by build.rs. See `dart_aot_embedder.h` for the
//! flag set and the exit() interception; `../README.md` for the build.
//!
//! Status codes (also in the header):
//!   0  TINA_COMPILER_OK             the module was written
//!   1  TINA_COMPILER_COMPILE_FAILED  dart2wasm ran and failed (exit code,
//!                                   a Dart-level exit(), or no output)
//!   2  TINA_COMPILER_EINVAL          null / escaping / missing arguments
//!   3  TINA_COMPILER_SETUP_FAILED    the Dart VM could not start
//! On any nonzero code `*err_out` holds a malloc'd diagnostic that the caller
//! releases with `tina_compiler_free_error`.

use std::ffi::{CStr, CString, c_char, c_int};

/// Where PR 2's bundle was at build time (`build.rs` records it; the files
/// below are embedded, the path itself is never read at run time).
pub const EMBEDDER_BUNDLE: &str = env!("TINA_DART_EMBEDDER_BUNDLE");

static SNAPSHOT: &[u8] = include_bytes!(concat!(
    env!("TINA_DART_EMBEDDER_BUNDLE"),
    "/dart2wasm/dart2wasm_product.snapshot"
));
static PLATFORM_DILL: &[u8] = include_bytes!(concat!(
    env!("TINA_DART_EMBEDDER_BUNDLE"),
    "/dart2wasm/dart2wasm_standalone_platform.dill"
));

pub const TINA_COMPILER_OK: c_int = 0;
pub const TINA_COMPILER_COMPILE_FAILED: c_int = 1;
pub const TINA_COMPILER_EINVAL: c_int = 2;
pub const TINA_COMPILER_SETUP_FAILED: c_int = 3;

unsafe extern "C" {
    fn tina_dart_configure(
        snapshot: *const u8,
        snapshot_size: usize,
        platform_dill: *const u8,
        platform_dill_size: usize,
    );
    fn tina_dart_compile(
        work_dir: *const c_char,
        entry_rel_path: *const c_char,
        output_wasm_path: *const c_char,
        err_out: *mut *mut c_char,
    ) -> c_int;
    fn tina_dart_free_error(err: *mut c_char);
    fn tina_dart_run_dart2wasm(
        arg_values: *const *const c_char,
        arg_count: c_int,
        output_wasm_path: *const c_char,
        err_out: *mut *mut c_char,
    ) -> c_int;
}

/// Compiles `<work_dir>/<entry_rel_path>` with dart2wasm into the core
/// module `<output_wasm_path>`. The work dir carries the package resolution
/// the host wrote (`.dart_tool/package_config.json`); the host owns the
/// staging, componentizing and stamping around this call. Never lets a
/// Dart-level `exit()` end the process: a failing compile is a nonzero
/// return with `*err_out` set.
#[unsafe(no_mangle)]
pub extern "C" fn tina_compile_dart_to_core_wasm(
    work_dir: *const c_char,
    entry_rel_path: *const c_char,
    output_wasm_path: *const c_char,
    err_out: *mut *mut c_char,
) -> c_int {
    configure_once();
    // SAFETY: the shim validates every pointer (null, UTF-8 C strings are
    // not required — it treats them as paths) before using it.
    unsafe { tina_dart_compile(work_dir, entry_rel_path, output_wasm_path, err_out) }
}

/// Hands the embedded snapshot + platform dill to the shim, once.
fn configure_once() {
    static CONFIGURE: std::sync::Once = std::sync::Once::new();
    CONFIGURE.call_once(|| {
        // SAFETY: the pointers are to statics that live as long as the
        // process; the shim only reads them.
        unsafe {
            tina_dart_configure(
                SNAPSHOT.as_ptr(),
                SNAPSHOT.len(),
                PLATFORM_DILL.as_ptr(),
                PLATFORM_DILL.len(),
            );
        }
    });
}

/// Releases a diagnostic from `tina_compile_dart_to_core_wasm`. Null is a
/// no-op.
#[unsafe(no_mangle)]
pub extern "C" fn tina_compiler_free_error(err: *mut c_char) {
    if !err.is_null() {
        // SAFETY: the only producer of these pointers is the shim's strdup.
        unsafe { tina_dart_free_error(err) };
    }
}

/// Test-only reach into the shim: dart2wasm's main with raw arguments, on
/// the same engine and exit() interception as the ABI. The cdylib's export
/// list keeps this out of the shipped library (the host sees exactly the two
/// functions above); the tests link the rlib and use it to pin the
/// interception with a dart2wasm path that really exits (`--help`).
#[doc(hidden)]
pub fn run_dart2wasm_for_tests(args: &[&str]) -> (c_int, Option<String>) {
    configure_once();
    let owned: Vec<CString> = args.iter().map(|a| CString::new(*a).expect("cstring")).collect();
    let pointers: Vec<*const c_char> = owned.iter().map(|a| a.as_ptr()).collect();
    let mut err: *mut c_char = std::ptr::null_mut();
    // SAFETY: the pointers are valid C strings for the call's duration.
    let code = unsafe {
        tina_dart_run_dart2wasm(pointers.as_ptr(), pointers.len() as c_int, std::ptr::null(), &mut err)
    };
    let error = if err.is_null() {
        None
    } else {
        // SAFETY: strdup'd by the shim.
        Some(unsafe { CStr::from_ptr(err).to_string_lossy().into_owned() })
    };
    if !err.is_null() {
        // SAFETY: same library.
        unsafe { tina_dart_free_error(err) };
    }
    (code, error)
}
