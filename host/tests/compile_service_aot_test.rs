//! The two componentize routes: with an AOT wasm_tools bundle configured
//! (`--plugin-compile-componentize-bin`), the componentize step invokes
//! the bundle binary directly; without one, the component is assembled
//! in-process and no componentize subprocess runs at all. The fake
//! wasm_tools emits a minimal wasm module on the subprocess route, so the
//! Rust stamp still applies there.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use tina_wasm_host::compile_service::{CompileService, CompileServiceConfig};

static UNIQUE: AtomicU64 = AtomicU64::new(0);

fn scratch(label: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "tina-compile-aot-{label}-{}-{}",
        std::process::id(),
        UNIQUE.fetch_add(1, Ordering::Relaxed)
    ));
    std::fs::create_dir_all(&dir).expect("scratch dir");
    dir
}

fn set_executable(path: &Path) {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755))
        .expect("chmod fake tool");
}

fn fake_aot_bundle(root: &Path) -> PathBuf {
    let log = root.join("invocations.log");
    let log = log.display().to_string();
    let bin = root.join("aot-bundle/bin");
    std::fs::create_dir_all(&bin).expect("bundle bin");
    let script = format!(
        "#!/bin/bash\n\
         echo \"aot-bundle $*\" >> {log}\n\
         out=\"\"\n\
         prev=\"\"\n\
         for arg in \"$@\"; do\n\
         \x20 case \"$prev\" in\n\
         \x20   --output) out=\"$arg\" ;;\n\
         \x20 esac\n\
         \x20 prev=\"$arg\"\n\
         done\n\
         printf %s 'AGFzbQ0AAQAADgR0ZXN0ZmFrZS1jb3Jl' | base64 -d > \"${{out:-/dev/null}}\"\n"
    );
    let entry = bin.join("wasm_tools");
    std::fs::write(&entry, script).expect("fake aot bundle");
    set_executable(&entry);
    entry
}

fn fake_sdk(root: &Path) -> PathBuf {
    let log = root.join("invocations.log");
    let log = log.display().to_string();
    let sdk = root.join("sdk");
    std::fs::create_dir_all(sdk.join("bin/snapshots")).expect("sdk dirs");
    std::fs::create_dir_all(sdk.join("lib")).expect("sdk lib");
    let dart = format!(
        "#!/bin/bash\n\
         echo \"dart $*\" >> {log}\n\
         if [ \"$1\" = \"pub\" ]; then exit 0; fi\n\
         prev=\"\"\n\
         entry=\"\"\n\
         rest_start=0\n\
         i=0\n\
         for arg in \"$@\"; do\n\
         \x20 i=$((i+1))\n\
         \x20 if [ \"$prev\" = \"run\" ]; then entry=\"$arg\"; rest_start=$((i+1)); fi\n\
         \x20 prev=\"$arg\"\n\
         done\n\
         if [ -n \"$entry\" ]; then\n\
         \x20 shift $((rest_start-1))\n\
         \x20 if [[ \"$entry\" == *componentize* ]]; then exit 5; fi\n\
         \x20 exec \"$entry\" \"$@\"\n\
         fi\n\
         exit 3\n"
    );
    std::fs::write(sdk.join("bin/dart"), dart).expect("fake dart");
    let dartaot = format!(
        "#!/bin/bash\n\
         echo \"dartaotruntime $*\" >> {log}\n\
         out=\"\"\n\
         prev=\"\"\n\
         for arg in \"$@\"; do\n\
         \x20 case \"$prev\" in\n\
         \x20   *greet.dart|*main.dart) out=\"$arg\" ;;\n\
         \x20 esac\n\
         \x20 prev=\"$arg\"\n\
         done\n\
         printf %s 'AGFzbQ0AAQAADgR0ZXN0ZmFrZS1jb3Jl' | base64 -d > \"${{out:-/dev/null}}\"\n"
    );
    std::fs::write(sdk.join("bin/dartaotruntime"), dartaot).expect("fake dartaot");
    std::fs::write(
        sdk.join("bin/snapshots/dart2wasm_product.snapshot"),
        "fake-snapshot",
    )
    .expect("snapshot");
    std::fs::write(sdk.join("lib/libraries.json"), "{}").expect("libraries");
    set_executable(&sdk.join("bin/dart"));
    set_executable(&sdk.join("bin/dartaotruntime"));
    sdk
}

fn fake_wasm_tools(root: &Path, wasm_home: &Path) {
    let log = root.join("invocations.log");
    let log = log.display().to_string();
    let tools = wasm_home.join("pkg/wasm_tools/bin");
    std::fs::create_dir_all(&tools).expect("tools bin");
    let script = format!(
        "#!/bin/bash\n\
         echo \"wasm_tools $*\" >> {log}\n\
         case \"$1\" in\n\
         \x20 witgen)\n\
         \x20   out=\"\"\n\
         \x20   prev=\"\"\n\
         \x20   for arg in \"$@\"; do\n\
         \x20     if [ \"$prev\" = \"--output\" ]; then out=\"$arg\"; fi\n\
         \x20     prev=\"$arg\"\n\
         \x20   done\n\
         \x20   mkdir -p \"$out\"\n\
         \x20   printf '{{\"world\":{{}}}}' > \"$out/plugin_abi.json\"\n\
         \x20   printf '// bindings' > \"$out/plugin_bindings.dart\"\n\
         \x20   ;;\n\
         \x20 componentize)\n\
         \x20   exit 5\n\
         \x20   ;;\n\
         esac\n"
    );
    let entry = tools.join("wasm_tools.dart");
    std::fs::write(&entry, script).expect("fake wasm_tools");
    set_executable(&entry);
    std::fs::create_dir_all(
        wasm_home.join("pkg/wasm_tools/lib/src/wit_gen/precompiled"),
    )
    .expect("precompiled");
    std::fs::write(
        wasm_home
            .join("pkg/wasm_tools/lib/src/wit_gen/precompiled")
            .join("libwit_bindgen_dart.linux_x64.so"),
        "fake",
    )
    .expect("bindgen");
    std::fs::create_dir_all(wasm_home.join("pkg/wasm_tools/assets"))
        .expect("assets");
    std::fs::write(
        wasm_home.join("pkg/wasm_tools/assets/runtime_helpers.wasm"),
        "fake-helpers",
    )
    .expect("helpers");
}

fn plugin_source(root: &Path) -> PathBuf {
    let source = root.join("plugin");
    std::fs::create_dir_all(source.join("bin")).expect("bin");
    std::fs::create_dir_all(source.join("wit")).expect("wit");
    std::fs::write(source.join("pubspec.yaml"), "name: p").expect("pubspec");
    std::fs::write(source.join("bin/greet.dart"), "void main() {}").expect("entry");
    std::fs::write(source.join("wit/plugin.wit"), "package x;").expect("wit");
    source
}

fn build(
    root: &Path,
    componentize_bin: Option<PathBuf>,
    output: &Path,
) -> Result<(), tina_wasm_host::compile_service::CompileFailure> {
    let wasm_home = root.join("wasm.dart");
    fake_wasm_tools(root, &wasm_home);
    // Fake bindings pinning the fake wit: the standard path runs.
    let bindings = root.join("toolchain/bindings/plugin-component");
    std::fs::create_dir_all(bindings.join("generated")).expect("bindings dir");
    let wit = std::fs::read(plugin_source(root).join("wit/plugin.wit"))
        .expect("fake wit");
    use sha2::{Digest, Sha256};
    let pin = Sha256::digest(&wit)
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect::<String>();
    std::fs::write(bindings.join("world.sha256"), format!("{pin}\n"))
        .expect("pin");
    std::fs::write(
        bindings.join("generated/plugin_abi.json"),
        "{}",
    )
    .expect("abi json");
    std::fs::write(
        bindings.join("generated/plugin_bindings.dart"),
        "// bindings",
    )
    .expect("bindings dart");
    let service = CompileService::new(CompileServiceConfig {
        dart_sdk: fake_sdk(root),
        wasm_home,
        work_root: root.join("work"),
        step_timeout: std::time::Duration::from_secs(10),
        bindings_dir: Some(bindings),
        allow_custom_wit: true,
        allowed_source_roots: Vec::new(),
        componentize_bin,
        compiler_library: None,
        isolation_exe: None,
        in_child: false,
    });
    let source = plugin_source(root);
    std::fs::create_dir_all(output.parent().expect("out parent")).expect("out dir");
    service.compile(&source, output).map(|_| ())
}

fn read_invocations(root: &Path) -> String {
    std::fs::read_to_string(root.join("invocations.log")).unwrap_or_default()
}

#[test]
fn the_aot_bundle_is_invoked_directly_and_the_jit_fallback_is_not() {
    let root = scratch("aot-direct");
    let bin = fake_aot_bundle(&root);
    let output = root.join("out/c.wasm");
    build(&root, Some(bin), &output).unwrap_or_else(|error| {
        if let Ok(bytes) = std::fs::read(&output) {
            panic!("AOT path failed: {error:?}; output bytes ({}) = {bytes:02x?}", bytes.len());
        }
        panic!("AOT path failed: {error:?} (no output)");
    });
    let log = read_invocations(&root);
    eprintln!("INVOCATIONS: {log}");
    assert!(
        log.contains("aot-bundle componentize"),
        "the bundle binary must be invoked directly: {log}"
    );
    assert!(
        !log.contains("wasm_tools componentize"),
        "no JIT componentize subprocess: {log}"
    );
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn without_the_bundle_componentize_runs_in_process_and_no_subprocess_does() {
    let root = scratch("in-process");
    let output = root.join("out/c.wasm");
    // The fake dartaotruntime emits a token module, not dart2wasm output,
    // so the in-process componentizer refuses it at the componentize step
    // — with no wasm_tools, dart run or AOT invocation in the log.
    let error = build(&root, None, &output).expect_err("the fake module is not componentizable");
    assert_eq!(error.step, "componentize");
    let log = read_invocations(&root);
    assert!(log.contains("dartaotruntime"), "dart2wasm ran: {log}");
    assert!(!log.contains("componentize"), "no componentize subprocess: {log}");
    assert!(!log.contains("aot-bundle"), "{log}");
    assert!(!log.contains("dart run"), "{log}");
    std::fs::remove_dir_all(&root).ok();
}
