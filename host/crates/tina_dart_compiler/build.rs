//! Links the Dart AOT runtime + dart2wasm into the cdylib from PR 2's bundle
//! (`libtina_dart_compiler-deps-<tag>-<target>`, built by
//! `host/toolchain/build_dart_embedder.sh`), the way the bundle's MANIFEST
//! and PR 2's rulings prescribe:
//!
//! - the C++ shim is compiled by the SAME compiler as the archives (the
//!   manifest's `toolchain_cxx`) against the SDK's sysroot (the Debian one on
//!   Linux, the macOS SDK on macOS) and target flags, so the C++ ABI
//!   (libc++) matches, and archived FIRST on the link line so the Dart
//!   archives resolve its references;
//! - the Dart archives, then the toolchain's libc++ statically (`libc++.a`
//!   from the bundle on both targets, `libunwind.a` too on Linux): the
//!   archives are compiled against the SDK clang's libc++ (std::__2), and
//!   on macOS Apple's `-lc++` is std::__1 and leaves every such symbol
//!   undefined — so the driver adds no stdlib of its own (`-nostdlib++`).
//!   No libc++.so.1 / libc++.dylib dependency from the bundle, no exported
//!   C++ symbols (rustc's cdylib export list already limits exports to the
//!   two `#[no_mangle]` functions; `--exclude-libs` is the belt on Linux);
//! - on Linux, the link runs against the SDK's Debian sysroot with the
//!   SDK clang++ as the linker driver (`CARGO_TARGET_<triple>_LINKER`, set by
//!   the build script): the GLIBC floor is the reference runtime's (2.18),
//!   not the build machine's.
//!
//! No dependencies: the shim compile and the archive are std::process.
use std::env;
use std::fs;
use std::path::PathBuf;
use std::process::Command;

fn manifest_field(manifest: &str, key: &str) -> Option<String> {
    manifest
        .lines()
        .find_map(|line| line.strip_prefix(&format!("{key}=")).map(str::to_owned))
}

fn run(command: &mut Command) {
    let program = command.get_program().to_string_lossy().into_owned();
    let status = command
        .status()
        .unwrap_or_else(|error| panic!("running {program}: {error}"));
    assert!(status.success(), "{program} failed: {status}");
}

fn main() {
    println!("cargo:rerun-if-changed=src/dart_aot_embedder.cc");
    println!("cargo:rerun-if-changed=src/dart_aot_embedder.h");
    println!("cargo:rerun-if-env-changed=TINA_DART_EMBEDDER_BUNDLE");
    println!("cargo:rerun-if-env-changed=TINA_DART_COMPILER_CXX");

    let bundle = env::var("TINA_DART_EMBEDDER_BUNDLE").unwrap_or_else(|_| {
        panic!(
            "TINA_DART_EMBEDDER_BUNDLE must name a libtina_dart_compiler-deps-<tag>-<target> \
             bundle (host/toolchain/build_dart_embedder.sh); it carries the Dart AOT runtime \
             archives, the headers and the dart2wasm snapshot this add-on embeds"
        )
    });
    println!("cargo:rustc-env=TINA_DART_EMBEDDER_BUNDLE={bundle}");
    let manifest_path = format!("{bundle}/MANIFEST.txt");
    println!("cargo:rerun-if-changed={manifest_path}");
    let manifest = fs::read_to_string(&manifest_path)
        .unwrap_or_else(|error| panic!("reading {manifest_path}: {error}"));
    let target = manifest_field(&manifest, "target").expect("MANIFEST target=");
    let flags = manifest_field(&manifest, "consumer_link_flags").expect("MANIFEST consumer_link_flags=");
    let linux = target == "linux-x64";
    let macos = target == "macos-arm64";
    assert!(linux || macos, "unknown bundle target {target}");
    let toolchain_cxx = manifest_field(&manifest, "toolchain_cxx");
    let sysroot = manifest_field(&manifest, "toolchain_sysroot");
    // The target / deployment flags the archives carry (macOS: --target and
    // -mmacosx-version-min; empty on Linux, where the sysroot config covers it).
    let target_flags = manifest_field(&manifest, "toolchain_target_flags").unwrap_or_default();

    // The shim's compiler: the archives' own on both targets (libc++ headers
    // and ABI match — on macOS Apple's c++ is a different libc++ ABI).
    let cxx = env::var("TINA_DART_COMPILER_CXX")
        .ok()
        .or(toolchain_cxx.clone())
        .unwrap_or_else(|| "c++".to_owned());
    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR"));
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));

    // 1. The shim object, compiled like the archives.
    let shim_object = out_dir.join("dart_aot_embedder.o");
    let mut compile = Command::new(&cxx);
    compile
        .args(["-std=c++17", "-O2", "-fPIC", "-fvisibility=hidden", "-fno-exceptions", "-fno-rtti"])
        .args(target_flags.split_whitespace())
        .arg("-I")
        .arg(format!("{bundle}"))
        .arg("-I")
        .arg(manifest_dir.join("src"))
        .arg("-c")
        .arg(manifest_dir.join("src/dart_aot_embedder.cc"))
        .arg("-o")
        .arg(&shim_object);
    if let Some(sysroot) = &sysroot {
        if !sysroot.is_empty() {
            compile.arg(format!("--sysroot={sysroot}"));
        }
    }
    run(&mut compile);

    // 2. Archived alone so it can be named before the Dart archives: a bare
    //    object would land after them on rustc's link line, too late for the
    //    Dart symbols it references.
    let shim_dir = out_dir.join("shim");
    fs::create_dir_all(&shim_dir).expect("shim dir");
    let shim_archive = shim_dir.join("libtina_dart_shim.a");
    run(Command::new("ar").arg("rcs").arg(&shim_archive).arg(&shim_object));
    println!("cargo:rustc-link-search=native={}", shim_dir.display());
    println!("cargo:rustc-link-lib=static=tina_dart_shim");

    // 3. The Dart archives + the C++ runtime, in the manifest's order.
    println!("cargo:rustc-link-search=native={bundle}/lib");
    println!("cargo:rustc-link-lib=static=dart_aot_embedder");
    println!("cargo:rustc-link-lib=static=dart_aot_embedder_third_party");
    if linux {
        println!("cargo:rustc-link-lib=static=c++");
        println!("cargo:rustc-link-lib=static=unwind");
    } else {
        // The toolchain's libc++.a from the bundle, as the reference link
        // takes it: -nostdlib++, then the archive by path. Apple's libc++ is
        // std::__1 and cannot resolve the archives' std::__2 symbols (the
        // first macOS CI run failed on exactly that, at the smoke's link).
        println!("cargo:rustc-link-lib=static=c++");
        println!("cargo:rustc-link-arg=-nostdlib++");
    }
    // consumer_link_flags: `-l…` libraries and `-framework X` pairs, in order
    // (adjacent tokens stay adjacent).
    for flag in flags.split_whitespace() {
        println!("cargo:rustc-link-arg={flag}");
    }

    // 4. Linux: the reference runtime's link (PR 2 ruling 4) — the SDK's
    //    Debian sysroot, the SDK clang++ as the driver (checked: a gcc
    //    driver would not know -nostdlib++ and would raise the GLIBC floor),
    //    the C++ runtime static and hidden. rustc links with -nodefaultlibs,
    //    so the driver adds no runtime of its own: everything comes from
    //    the archives named above. rustc does ask for -lgcc_s (its std's
    //    unwinding glue) and the SDK sysroot has no libgcc — the toolchain's
    //    LLVM libunwind, the unwinder the Dart runtime itself links
    //    statically, answers to that name from the shim dir (first on the
    //    search path); with panic=abort nothing in the add-on unwinds
    //    through it anyway.
    if linux {
        let sysroot = sysroot.unwrap_or_default();
        assert!(
            !sysroot.is_empty(),
            "the bundle's MANIFEST names no toolchain_sysroot; the Linux link needs the SDK sysroot"
        );
        let linker_env = "CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER";
        let linker = env::var(linker_env).ok();
        let expected = toolchain_cxx.clone().unwrap_or_default();
        assert!(
            linker.as_deref() == Some(expected.as_str()),
            "set {linker_env} to the bundle's toolchain_cxx ({expected}); got {linker:?} — \
             the SDK clang++ must drive the link (sysroot, -nostdlib++, -static-libgcc)"
        );
        // fs::copy keeps the source mode (read-only), so drop any earlier
        // copy before overwriting.
        let libgcc_alias = shim_dir.join("libgcc_s.a");
        match fs::remove_file(&libgcc_alias) {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => panic!("removing {}: {error}", libgcc_alias.display()),
        }
        fs::copy(format!("{bundle}/lib/libunwind.a"), &libgcc_alias)
            .expect("aliasing libunwind.a as libgcc_s.a");
        println!("cargo:rustc-link-arg=--sysroot={sysroot}");
        println!("cargo:rustc-link-arg=-nostdlib++");
        println!("cargo:rustc-link-arg=-Wl,--exclude-libs=libc++.a");
        println!("cargo:rustc-link-arg=-Wl,--exclude-libs=libunwind.a");
        println!("cargo:rustc-link-arg=-Wl,--exclude-libs=libgcc_s.a");
    }
}
