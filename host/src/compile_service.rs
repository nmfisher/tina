//! The trusted compile service: a Dart plugin source directory in, a
//! tina.embedder-abi-stamped component out, driven entirely by subprocesses
//! the HOST controls.
//!
//! Security shape (the hole this closes): the dev path (`tool/
//! build_plugin.sh`, `wasm_tools compile`) executes the plugin package's
//! build/link hooks through hooks_runner — an agent-authored plugin could
//! run arbitrary unsandboxed Dart on the build machine. This service never
//! runs hooks. The pipeline treats plugin input strictly as data:
//!
//! 1. the guest package is copied into a fixed scratch directory (dart2wasm
//!    embeds the entry point's absolute path; a fixed path keeps rebuilds
//!    byte-reproducible);
//! 2. package resolution, in-process: `.dart_tool/package_config.json` is
//!    WRITTEN by the host for the standard shape (the plugin + the
//!    configured checkout's wasm_components + the vendored meta; see
//!    `package_config.rs`) — no `dart pub get` on the standard path. A
//!    plugin whose pubspec declares dependencies beyond those (or that the
//!    host's reader cannot model) falls back to `dart pub get --offline`
//!    (the resolver executes no plugin code) with path overrides pinning
//!    wasm_components/wasm_tools to the configured wasm.dart checkout;
//! 3. a fresh native-assets manifest maps the precompiled bindgen library
//!    for `witgen` (#106's workaround — the checkout's own manifest can
//!    point into a cleaned dartdev temp dir);
//! 4. `wasm_tools witgen` runs the precompiled bindgen over the plugin's
//!    WIT (data in, bindings out);
//! 5. dart2wasm is invoked DIRECTLY (`dartaotruntime` +
//!    `dart2wasm_product.snapshot`, the flag set `wasm_tools compile`
//!    uses except that the SDK libraries come from the SDK's precompiled
//!    platform dill — `--platform lib/_internal/dart2wasm_standalone_platform.dill
//!    --standalone` — when the SDK ships one, falling back to
//!    `--libraries-spec lib/libraries.json`; the intermediate module is
//!    named `app.dart2.wasm` so the `sourceMappingURL` custom section
//!    matches the hook path);
//! 6. the component is ASSEMBLED in-process (`componentize.rs`: the Dart
//!    componentizer of wasm.dart's `wasm_tools`, ported over the pinned
//!    ABI json and `runtime_helpers.wasm`) and the Rust writer appends the
//!    embedder-ABI stamp; `--plugin-compile-componentize-bin` keeps the
//!    AOT `wasm_tools componentize` subprocess as the dev/reference path.
//!
//! Two ways to run step 5, by precedence:
//!
//! - DEV (`--plugin-compile-dart-sdk` + `--plugin-compile-wasm-home`): the
//!   SDK's `dartaotruntime` + snapshot subprocess, the wasm.dart checkout's
//!   `wasm_components` and `runtime_helpers.wasm`. The custom-world path
//!   (witgen, `dart pub get`) needs these.
//! - THE ADD-ON (no dev flags): dart2wasm is `libtina_dart_compiler` —
//!   `host/crates/tina_dart_compiler`, dart2wasm on the Dart AOT runtime
//!   behind a two-function C ABI — downloaded on consent and verified by
//!   `compiler_addon.rs`, then run in an ISOLATED CHILD: the host re-execs
//!   itself with `--internal-compile` (see `compiler_isolation.rs`), the
//!   child dlopens the library, runs this same pipeline with the dart2wasm
//!   step in-process, componentizes, stamps, and writes a result file; the
//!   parent only spawns, waits under [DEFAULT_STEP_TIMEOUT] and reads the
//!   result. A hang or crash in the VM kills the child, never the host. The
//!   `wasm_components` the plugin imports and the `runtime_helpers.wasm`
//!   the componentizer needs are EMBEDDED in this binary (vendored under
//!   `toolchain/dart-packages/` and `toolchain/assets/`), so the standard
//!   path needs no checkout and no SDK.
//!
//! macOS is implemented but untested here (no Mac in the container): the
//! bindgen library resolution covers darwin arm64/x64 with `.dylib`.

use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};

use sha2::{Digest, Sha256};

/// The custom-section name the loader validates (the deliberate
/// tina-specific exception; must not change).
pub const EMBEDDER_ABI_SECTION: &[u8] = b"tina.embedder-abi";

/// The stamp payload version the loader accepts.
pub const EMBEDDER_ABI_VERSION: u32 = 1;

/// The default plugin world when the source omits wit/world.
pub const STANDARD_WORLD: &str = "plugin-component";
const INPUT_INSPECTOR_WORLD: &str = "input-inspector-component";
// The previous standard source has the same lifecycle interface and no inspector world.
const LEGACY_STANDARD_WIT_HASH: &str = "f647edb21333ce9c5ccc9373ef88bd07a6dbce4c1ec86702187d0cc7a2676231";
const STANDARD_WIT_HASH: &str = include_str!("../toolchain/bindings/plugin-component/world.sha256");

fn selected_world(work: &Path) -> Result<&'static str, CompileFailure> {
    match std::fs::read_to_string(work.join("wit/world")) {
        Ok(name) => match name.trim() {
            STANDARD_WORLD => Ok(STANDARD_WORLD),
            INPUT_INSPECTOR_WORLD => Ok(INPUT_INSPECTOR_WORLD),
            other => Err(format!("unsupported plugin world {other:?}")),
        },
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(STANDARD_WORLD),
        Err(error) => Err(format!("reading wit/world: {error}")),
    }
    .map_err(|detail| CompileFailure {
        step: "stage-bindings",
        detail,
        custom_world_required: false,
        compiler_missing: false,
    })
}

/// The SDK's precompiled `wasm_standalone` platform summary, relative to
/// the SDK root. dart2wasm 3.14 accepts `--platform <dill> --standalone`
/// in place of `--libraries-spec lib/libraries.json` + the SDK's `lib/`
/// sources: the same SDK libraries, compiled once by the SDK build
/// instead of on every plugin compile (~1.3 s of a ~2.3 s dart2wasm on
/// the greet fixture), and one file instead of libraries.json plus the
/// 196 `lib/` sources. `--standalone` stays: without it the dill loader
/// crashes. The summary must come from the SAME SDK as the snapshot
/// (a kernel version mismatch is rejected by the frontend), so it is
/// read from the configured SDK, not embedded.
pub const PLATFORM_DILL: &str = "lib/_internal/dart2wasm_standalone_platform.dill";

/// How the compile service hands the SDK libraries to dart2wasm.
#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub enum SdkLibraries {
    /// `--platform <sdk>/lib/_internal/dart2wasm_standalone_platform.dill`
    PlatformDill,
    /// `--libraries-spec <sdk>/lib/libraries.json` (+ the `lib/` sources).
    LibrariesSpec,
}

impl CompileServiceConfig {
    /// The SDK libraries form dart2wasm will use: the platform dill when
    /// the configured SDK ships one, the libraries spec otherwise.
    pub fn sdk_libraries(&self) -> SdkLibraries {
        if self.dart_sdk.join(PLATFORM_DILL).is_file() {
            SdkLibraries::PlatformDill
        } else {
            SdkLibraries::LibrariesSpec
        }
    }
}

/// Appends the loader's embedder-ABI stamp to a Wasm component: one custom
/// section named `tina.embedder-abi` carrying the version as a
/// little-endian u32. This is the Rust form of wasm_tools' Dart stamper
/// (`stampAbiBytes` in pkg/wasm_tools/lib/src/stamp/stamp_bytes.dart) —
/// the byte layout is identical, so both produce the same file for the
/// same input (pinned by the byte-equality test against the committed
/// slice fixture).
pub fn stamp_embedder_abi(component: &[u8]) -> Result<Vec<u8>, String> {
    let name = EMBEDDER_ABI_SECTION;
    if existing_stamp_count(component, name)? != 0 {
        return Err("input already has an embedder-ABI stamp".into());
    }
    let version_bytes = [
        (EMBEDDER_ABI_VERSION & 0xff) as u8,
        ((EMBEDDER_ABI_VERSION >> 8) & 0xff) as u8,
        ((EMBEDDER_ABI_VERSION >> 16) & 0xff) as u8,
        ((EMBEDDER_ABI_VERSION >> 24) & 0xff) as u8,
    ];
    let mut payload = Vec::with_capacity(1 + name.len() + version_bytes.len());
    payload.extend(uleb(name.len() as u32));
    payload.extend_from_slice(name);
    payload.extend_from_slice(&version_bytes);
    let mut section = Vec::with_capacity(1 + payload.len() + 5);
    section.push(0); // custom section id
    section.extend(uleb(payload.len() as u32));
    section.extend_from_slice(&payload);

    let mut stamped = Vec::with_capacity(component.len() + section.len());
    stamped.extend_from_slice(component);
    stamped.extend_from_slice(&section);
    if existing_stamp_count(&stamped, name)? != 1 {
        return Err("stamp verification failed".into());
    }
    Ok(stamped)
}

const WASM_HEADER: &[u8] = b"\0asm\r\0\x01\0";

fn uleb(value: u32) -> Vec<u8> {
    let mut out = Vec::with_capacity(5);
    let mut remaining = value;
    while remaining >= 0x80 {
        out.push(((remaining & 0x7f) | 0x80) as u8);
        remaining >>= 7;
    }
    out.push(remaining as u8);
    out
}

fn read_uleb(data: &[u8], pos: &mut usize) -> Result<u32, String> {
    let mut value: u32 = 0;
    let mut shift = 0u32;
    loop {
        if *pos >= data.len() {
            return Err("truncated section length".into());
        }
        let byte = data[*pos];
        *pos += 1;
        if shift > 28 || (shift == 28 && byte > 0x0f) {
            return Err("oversized section length".into());
        }
        value |= u32::from(byte & 0x7f) << shift;
        if byte < 0x80 {
            return Ok(value);
        }
        shift += 7;
    }
}

fn existing_stamp_count(data: &[u8], name: &[u8]) -> Result<usize, String> {
    if !data.starts_with(WASM_HEADER) {
        return Err("not a version-1 Wasm component".into());
    }
    let mut count = 0usize;
    let mut pos = WASM_HEADER.len();
    while pos < data.len() {
        let section_id = data[pos];
        pos += 1;
        let length = read_uleb(data, &mut pos)? as usize;
        let body = pos;
        let end = body
            .checked_add(length)
            .filter(|end| *end <= data.len())
            .ok_or_else(|| "section exceeds file".to_string())?;
        if section_id == 0 {
            let mut cursor = body;
            let name_length = read_uleb(data, &mut cursor)? as usize;
            let name_end = cursor + name_length;
            if name_end > end {
                return Err("custom section name exceeds section".into());
            }
            if region_equals(data, cursor, name_end, name) {
                count += 1;
            }
        }
        pos = end;
    }
    Ok(count)
}

fn region_equals(data: &[u8], start: usize, end: usize, other: &[u8]) -> bool {
    end >= start && end - start == other.len() && data[start..end] == *other
}

/// How long one subprocess may run before the service kills it.
pub const DEFAULT_STEP_TIMEOUT: Duration = Duration::from_secs(300);

/// Fixed paths the service needs. Everything is host configuration, never
/// plugin input.
#[derive(Clone, Debug)]
pub struct CompileServiceConfig {
    /// The pinned Dart SDK (3.14.0) with `bin/dart`, `bin/dartaotruntime`
    /// and `bin/snapshots/dart2wasm_product.snapshot`.
    pub dart_sdk: PathBuf,
    /// The wasm.dart checkout providing `pkg/wasm_tools` (the CLI entry and
    /// the precompiled bindgen library) and `pkg/wasm_components`.
    pub wasm_home: PathBuf,
    /// Scratch root. One build at a time per root: the scratch directory is
    /// wiped at the start of each build and its fixed path leaks into the
    /// artifact (byte-reproducibility).
    pub work_root: PathBuf,
    /// Subprocess budget. Defaults to [DEFAULT_STEP_TIMEOUT]; tests shrink
    /// it to prove the kill path.
    pub step_timeout: Duration,

    /// The pre-generated bindings for the standard plugin world
    /// (`plugin-component`). When set and the plugin's WIT matches the
    /// pinned snapshot, witgen leaves the runtime path entirely: the
    /// checked-in bindings + ABI json are staged instead.
    pub bindings_dir: Option<PathBuf>,

    /// The consented rare path: non-standard WIT worlds run witgen.
    /// Gated at launch (the runner flag) plus a humanOnly ask in the
    /// engine's build flow; without this flag a custom world fails.
    pub allow_custom_wit: bool,

    /// The directories a plugin SOURCE may live in (the workspace
    /// preopens). Empty disables the check (tests).
    pub allowed_source_roots: Vec<PathBuf>,

    /// The dev/reference componentize path: an AOT-compiled wasm_tools
    /// bundle (`dart build cli` in the wasm.dart wasm_tools package,
    /// `host/toolchain/build_componentize_aot.sh`) whose `bin/wasm_tools
    /// componentize` assembles the component in a subprocess. None — the
    /// default — componentizes IN-PROCESS (`componentize.rs`), so the
    /// standard path has no wasm_tools subprocess at all.
    pub componentize_bin: Option<PathBuf>,

    /// The compiler add-on: `libtina_dart_compiler.{so,dylib}`, already
    /// located and VERIFIED (sha256 against the digest baked into this
    /// binary — `compiler_addon.rs` owns that; this field is only ever set
    /// to a library that passed). With no dev toolchain, step 5 runs it in
    /// an isolated child ([Self::compile_inner]).
    pub compiler_library: Option<PathBuf>,

    /// The executable the parent re-execs for `--internal-compile`;
    /// `std::env::current_exe()` when None. Tests point it at stubs.
    pub isolation_exe: Option<PathBuf>,

    /// Set in the child itself (`compiler_isolation.rs`): the pipeline runs
    /// here, in this process, with the dart2wasm step through the library.
    pub in_child: bool,
}

impl Default for CompileServiceConfig {
    fn default() -> Self {
        Self {
            dart_sdk: PathBuf::new(),
            wasm_home: PathBuf::new(),
            work_root: PathBuf::new(),
            step_timeout: DEFAULT_STEP_TIMEOUT,
            bindings_dir: None,
            allow_custom_wit: false,
            allowed_source_roots: Vec::new(),
            componentize_bin: None,
            compiler_library: None,
            isolation_exe: None,
            in_child: false,
        }
    }
}

impl CompileServiceConfig {
    pub fn wasm_tools_entry(&self) -> PathBuf {
        self.wasm_home
            .join("pkg/wasm_tools/bin/wasm_tools.dart")
    }

    pub fn runtime_helpers(&self) -> PathBuf {
        self.wasm_home
            .join("pkg/wasm_tools/assets/runtime_helpers.wasm")
    }
}

/// One successful build.
#[derive(Debug)]
pub struct CompileOutcome {
    /// The stamped component the service wrote.
    pub artifact: PathBuf,
    /// sha256 of the artifact bytes (hex, lowercase).
    pub sha256: String,
    /// Wall-clock time of the whole pipeline.
    pub duration: Duration,
    /// Human-readable per-step timings, in order.
    pub steps: Vec<String>,
}

/// Why a build failed; carries the subprocess output for the tool result.
#[derive(Debug)]
pub struct CompileFailure {
    /// Set when the failure is specifically "non-standard WIT world on
    /// the standard path" — the registry maps it to `denied` so the
    /// engine flow can offer the consented compile-custom fallback.
    pub custom_world_required: bool,
    /// Set when the failure is specifically "no Dart toolchain at all":
    /// neither the dev flags nor the compiler add-on. The registry maps it
    /// to `compiler-install-required` so the engine flow can offer the
    /// consented download (`compiler_addon.rs`).
    pub compiler_missing: bool,
    pub step: &'static str,
    pub detail: String,
}

impl std::fmt::Display for CompileFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "compile step {} failed: {}", self.step, self.detail)
    }
}

/// The trusted pipeline. `compile` copies the guest source, so the source
/// directory is never mutated and its own `hook/` directory is never
/// invoked by any step.
/// The pinned standard-world bindings, EMBEDDED in the host binary: the
/// CARGO_MANIFEST_DIR path must not leak into shipped binaries, and user
/// machines have no repo checkout. Materialized into the work root at
/// compile time when no config bindings_dir overrides them.
const PACKAGE_BINDINGS: (&str, &[u8]) = (
    "generated/tina_plugin_probe.dart",
    include_bytes!("../toolchain/bindings/plugin-component/generated/tina_plugin_probe.dart"),
);

const EMBEDDED_BINDINGS: &[(&str, &[u8])] = &[
    PACKAGE_BINDINGS,
    (
        "generated/tina_plugin_probe_plugin_component.dart",
        include_bytes!("../toolchain/bindings/plugin-component/generated/tina_plugin_probe_plugin_component.dart"),
    ),
    (
        "generated/tina_plugin_probe_plugin_component.json",
        include_bytes!("../toolchain/bindings/plugin-component/generated/tina_plugin_probe_plugin_component.json"),
    ),
    (
        "world.sha256",
        include_bytes!("../toolchain/bindings/plugin-component/world.sha256"),
    ),
];

const INPUT_INSPECTOR_BINDINGS: &[(&str, &[u8])] = &[
    PACKAGE_BINDINGS,
    ("generated/tina_plugin_probe_input_inspector_component.dart",
     include_bytes!("../toolchain/bindings/input-inspector-component/generated/tina_plugin_probe_input_inspector_component.dart")),
    ("generated/tina_plugin_probe_input_inspector_component.json",
     include_bytes!("../toolchain/bindings/input-inspector-component/generated/tina_plugin_probe_input_inspector_component.json")),
    ("world.sha256", STANDARD_WIT_HASH.as_bytes()),
];

/// Materializes the embedded bindings under [root] (idempotent) and
/// returns the bindings directory they land in.
fn materialize_embedded_bindings(root: &Path, world: &str) -> Result<PathBuf, String> {
    let dir = root.join("embedded-bindings").join(world);
    let files = if world == INPUT_INSPECTOR_WORLD {
        INPUT_INSPECTOR_BINDINGS
    } else {
        EMBEDDED_BINDINGS
    };
    for (relative, bytes) in files {
        let target = dir.join(relative);
        if matches!(std::fs::read(&target), Ok(existing) if existing == *bytes) {
            continue;
        }
        if let Some(parent) = target.parent() {
            std::fs::create_dir_all(parent)
                .map_err(|e| format!("creating {}: {e}", parent.display()))?;
        }
        std::fs::write(&target, bytes)
            .map_err(|e| format!("writing {}: {e}", target.display()))?;
    }
    Ok(dir)
}

/// The packages the generated config resolves that are not wasm.dart
/// packages, embedded the same way as [EMBEDDED_BINDINGS]: `meta` 1.19.0,
/// vendored verbatim from pub.dev under `host/toolchain/dart-packages/`
/// (provenance and per-file pins in that directory's README). The
/// pre-generated bindings annotate exports with `@RecordUse()` from
/// `package:meta` and `wasm_components` imports it too, so a standard
/// compile cannot resolve without it — and the standard path has no pub.
const EMBEDDED_PACKAGES: &[(&str, &[u8])] = &[
    (
        "meta/lib/meta.dart",
        include_bytes!("../toolchain/dart-packages/meta/lib/meta.dart"),
    ),
    (
        "meta/lib/meta_meta.dart",
        include_bytes!("../toolchain/dart-packages/meta/lib/meta_meta.dart"),
    ),
    (
        "meta/lib/dart2js.dart",
        include_bytes!("../toolchain/dart-packages/meta/lib/dart2js.dart"),
    ),
    (
        "meta/LICENSE",
        include_bytes!("../toolchain/dart-packages/meta/LICENSE"),
    ),
    (
        "meta/pubspec.yaml",
        include_bytes!("../toolchain/dart-packages/meta/pubspec.yaml"),
    ),
];

/// The vendored `meta` package's default language version (its pubspec
/// constrains the SDK to `^3.5.0`).
const META_LANGUAGE_VERSION: &str = "3.5";

/// Materializes [EMBEDDED_PACKAGES] under `<root>/embedded-packages/`
/// (idempotent) and returns that directory.
fn materialize_embedded_packages(root: &Path) -> Result<PathBuf, String> {
    let dir = root.join("embedded-packages");
    for (relative, bytes) in EMBEDDED_PACKAGES {
        let target = dir.join(relative);
        if matches!(std::fs::read(&target), Ok(existing) if existing == *bytes) {
            continue;
        }
        if let Some(parent) = target.parent() {
            std::fs::create_dir_all(parent)
                .map_err(|e| format!("creating {}: {e}", parent.display()))?;
        }
        std::fs::write(&target, bytes)
            .map_err(|e| format!("writing {}: {e}", target.display()))?;
    }
    Ok(dir)
}

// The vendored `wasm_components` package (the component runtime every
// standard plugin's generated bindings import), for the compiler add-on
// path where there is no wasm.dart checkout: `toolchain/dart-packages/
// wasm_components/`, verbatim (provenance in that directory's README),
// emitted as a table by build.rs (`EMBEDDED_WASM_COMPONENTS`) and
// materialized under the work root like `meta`.
include!(concat!(env!("OUT_DIR"), "/embedded_wasm_components.rs"));

/// `runtime_helpers.wasm`, the componentizer's runtime module (`libc` for
/// the component), from the same wasm.dart checkout as the vendored package
/// — `toolchain/assets/runtime_helpers.wasm`. The dev path reads the
/// checkout's copy; the add-on path embeds this one.
const EMBEDDED_RUNTIME_HELPERS: &[u8] = include_bytes!("../toolchain/assets/runtime_helpers.wasm");

/// Whether [root] looks like the wasm.dart checkout (the package directory
/// is there); an empty path means "no checkout configured".
fn wasm_home_configured(root: &Path) -> bool {
    !root.as_os_str().is_empty()
}

pub struct CompileService {
    config: CompileServiceConfig,
}

impl CompileService {
    pub fn new(config: CompileServiceConfig) -> Self {
        Self { config }
    }

    pub fn config(&self) -> &CompileServiceConfig {
        &self.config
    }

    /// Whether step 5 runs the compiler add-on (no dev toolchain).
    fn uses_addon(&self) -> bool {
        self.config.dart_sdk.as_os_str().is_empty()
    }

    /// The `wasm_components` package root: the configured checkout's, or
    /// the vendored copy materialized under the work root.
    fn wasm_components_root(&self) -> Result<PathBuf, CompileFailure> {
        if wasm_home_configured(&self.config.wasm_home) {
            return Ok(self.config.wasm_home.join("pkg/wasm_components"));
        }
        let dir = self.config.work_root.join("embedded-packages/wasm_components");
        for (relative, bytes) in EMBEDDED_WASM_COMPONENTS {
            let target = dir.join(relative);
            if matches!(std::fs::read(&target), Ok(existing) if existing == *bytes) {
                continue;
            }
            if let Some(parent) = target.parent() {
                std::fs::create_dir_all(parent)
                    .map_err(|e| CompileFailure { custom_world_required: false, compiler_missing: false, step: "package-config", detail: format!("creating {}: {e}", parent.display()) })?;
            }
            std::fs::write(&target, bytes)
                .map_err(|e| CompileFailure { custom_world_required: false, compiler_missing: false, step: "package-config", detail: format!("writing {}: {e}", target.display()) })?;
        }
        Ok(dir)
    }

    /// Test-only reach: the `wasm_components` root for this configuration,
    /// materialized (the add-on path's vendored copy).
    #[doc(hidden)]
    pub fn wasm_components_root_for_test(&self) -> Result<PathBuf, CompileFailure> {
        self.wasm_components_root()
    }

    /// The componentizer's `runtime_helpers.wasm` bytes: the checkout's, or
    /// the embedded one.
    fn runtime_helpers_bytes(&self) -> Result<Vec<u8>, CompileFailure> {
        if wasm_home_configured(&self.config.wasm_home) {
            return std::fs::read(self.config.runtime_helpers()).map_err(|e| CompileFailure {
                custom_world_required: false,
                compiler_missing: false,
                step: "componentize",
                detail: format!("reading the runtime helpers ({}): {e}", self.config.runtime_helpers().display()),
            });
        }
        Ok(EMBEDDED_RUNTIME_HELPERS.to_vec())
    }

    /// Compiles [source_dir] (a plugin package: `pubspec.yaml`,
    /// `bin/<entry>`, `wit/plugin.wit`) into [output]. The entry point is
    /// relative to the source dir (`bin/greet.dart` by convention).
    /// Standard worlds (pinned bindings) never run witgen; other worlds
    /// need [Self::compile_custom].
    pub fn compile(
        &self,
        source_dir: &Path,
        output: &Path,
    ) -> Result<CompileOutcome, CompileFailure> {
        self.compile_inner(source_dir, output, false)
    }

    /// The consented rare path: runs witgen even when the world is
    /// non-standard. Gated on the launch flag; the registry refuses
    /// before reaching here when the flag is off.
    pub fn compile_custom(
        &self,
        source_dir: &Path,
        output: &Path,
    ) -> Result<CompileOutcome, CompileFailure> {
        if !self.config.allow_custom_wit {
            return Err(CompileFailure { compiler_missing: false,
                custom_world_required: false,
                step: "witgen",
                detail: "custom-world compilation is disabled at launch \
                    (--plugin-compile-allow-custom-wit)"
                    .into(),
            });
        }
        self.compile_inner(source_dir, output, true)
    }

    pub fn compile_inner(
        &self,
        source_dir: &Path,
        output: &Path,
        force_witgen: bool,
    ) -> Result<CompileOutcome, CompileFailure> {
        let started = Instant::now();
        // Timings are recorded from the subprocess closure and from the
        // in-process steps alike.
        let steps = std::cell::RefCell::new(Vec::new());
        // Confinement: the source dir must sit inside one of the
        // configured roots (the workspace preopens) — an absolute
        // /etc or ~/.ssh path is refused before anything is read.
        if !self.config.allowed_source_roots.is_empty()
            && !self
                .config
                .allowed_source_roots
                .iter()
                .any(|root| is_within(source_dir, root))
        {
            return Err(CompileFailure { compiler_missing: false,
                step: "stage",
                detail: format!(
                    "plugin source {:?} is outside the allowed build roots",
                    source_dir.display()
                ),
                custom_world_required: false,
            });
        }
        // The add-on path runs in an isolated child (see the module doc):
        // the parent's job ends at spawning it under the step timeout and
        // reading its result. Confinement was checked above, in the parent,
        // so an escaping source never reaches the child; the child runs
        // this same function with `in_child` set.
        if self.uses_addon() && self.config.compiler_library.is_none() {
            return Err(CompileFailure {
                custom_world_required: false,
                compiler_missing: true,
                step: "dart2wasm",
                detail: "no Dart toolchain: neither the dev flags (--plugin-compile-dart-sdk                          + --plugin-compile-wasm-home) nor the compiler add-on (tina compiler                          install, or the consented download the host offers)"
                    .into(),
            });
        }
        if self.uses_addon() && !self.config.in_child {
            return crate::compiler_isolation::compile_isolated(self, source_dir, output, force_witgen);
        }
        let work = self
            .config
            .work_root
            .join("package");
        let timeout = self.config.step_timeout;
        let run = |name: &'static str,
                   mut command: Command|
         -> Result<String, CompileFailure> {
            let step_started = Instant::now();
            let output = run_with_timeout(&mut command, timeout).map_err(|error| {
                CompileFailure { compiler_missing: false,
                    custom_world_required: false,
                    step: name,
                    detail: error,
                }
            })?;
            if !output.status.success() {
                return Err(CompileFailure { compiler_missing: false,
                    custom_world_required: false,
                    step: name,
                    detail: format!(
                        "exit {:?}\nstdout: {}\nstderr: {}",
                        output.status.code(),
                        String::from_utf8_lossy(&output.stdout),
                        String::from_utf8_lossy(&output.stderr)
                    ),
                });
            }
            let line = format!(
                "{name}: {} ms",
                step_started.elapsed().as_millis()
            );
            steps.borrow_mut().push(line.clone());
            Ok(line)
        };

        // 1. Fixed scratch: copy the guest package. The guest's hook/ dir
        //    comes along as inert files; no step ever executes it.
        if work.exists() {
            std::fs::remove_dir_all(&work)
                .map_err(|e| CompileFailure { compiler_missing: false, custom_world_required: false, step: "stage", detail: e.to_string() })?;
        }
        copy_dir(source_dir, &work, true)
            .map_err(|e| CompileFailure { compiler_missing: false, custom_world_required: false, step: "stage", detail: e.to_string() })?;
        std::fs::create_dir_all(work.join("lib/src/generated"))
            .map_err(|e| CompileFailure { compiler_missing: false, custom_world_required: false, step: "stage", detail: e.to_string() })?;

        let pubspec_text = std::fs::read_to_string(work.join("pubspec.yaml")).map_err(|e| {
            CompileFailure { compiler_missing: false,
                custom_world_required: false,
                step: "package-config",
                detail: format!("reading pubspec.yaml: {e}"),
            }
        })?;
        let pubspec = crate::package_config::parse_pubspec(&pubspec_text);
        let world = selected_world(&work)?;
        // A dual-target package supplies portable hooks, and its native library
        // owns session integration. Only compiler glue is generated in scratch.
        let portable = work.join("lib/component.dart").is_file() && !work.join("wit/plugin.wit").is_file();
        if portable {
            let name = pubspec.name.as_deref().filter(|name| !name.is_empty() &&
                name.bytes().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'_'))
                .ok_or_else(|| CompileFailure { compiler_missing: false, custom_world_required: false,
                    step: "stage", detail: "expected a Dart package name in pubspec.yaml".into() })?;
            stage_component_entry(&work, world, name).map_err(|e| CompileFailure {
                compiler_missing: false, custom_world_required: false, step: "stage", detail: e.to_string(),
            })?;
        }

        // Entry discovery in the STAGED package: bin/main.dart by
        // convention, else the single .dart file in bin/. No
        // plugin-name-specific strings anywhere in the pipeline.
        let entry = {
            let bin = work.join("bin");
            let main = bin.join("main.dart");
            if main.is_file() {
                "bin/main.dart".to_owned()
            } else {
                let mut candidates: Vec<String> = std::fs::read_dir(&bin)
                    .map_err(|e| CompileFailure { compiler_missing: false,
                        custom_world_required: false,
                        step: "discover-entry",
                        detail: format!("reading bin/: {e}"),
                    })?
                    .filter_map(|entry| entry.ok())
                    .map(|entry| entry.path())
                    .filter(|path| {
                        path.is_file()
                            && path.extension().is_some_and(|ext| ext == "dart")
                    })
                    .map(|path| {
                        format!(
                            "bin/{}",
                            path.file_name().expect("file has a name").to_string_lossy()
                        )
                    })
                    .collect();
                candidates.sort();
                match candidates.as_slice() {
                    [only] => only.clone(),
                    [] => {
                        return Err(CompileFailure { compiler_missing: false,
                            custom_world_required: false,
                            step: "discover-entry",
                            detail: "no plugin entry point: expected bin/main.dart                                      (or exactly one .dart file in bin/)"
                                .into(),
                        })
                    }
                    many => {
                        return Err(CompileFailure { compiler_missing: false,
                            custom_world_required: false,
                            step: "discover-entry",
                            detail: format!(
                                "ambiguous entry point {}; name one bin/main.dart",
                                many.join(", ")
                            ),
                        })
                    }
                }
            }
        };

        // 2. Package resolution. The standard shape — the plugin plus the
        //    packages the generated bindings import — is resolved by the
        //    host itself: no pub, no `bin/dart`. `dart pub get --offline`
        //    (the resolver executes no plugin code) stays as the fallback
        //    for pubspecs beyond that shape, and for the custom-world path,
        //    whose witgen run needs wasm_tools in the resolution.
        let resolution = crate::package_config::plan(&pubspec);
        let pub_get_reason = match (&resolution, force_witgen) {
            (_, true) => Some(
                "the custom-world path runs witgen through wasm_tools, which must \
                 resolve"
                    .to_owned(),
            ),
            // The portable export library can use this package and the standard
            // runtime. Native dependencies in the same manifest aren't Wasm imports.
            (_, false) if portable && !pubspec.exotic => None,
            (crate::package_config::Resolution::PubGet { reason }, false) => {
                Some(reason.clone())
            }
            (crate::package_config::Resolution::Generated { .. }, false) => None,
        };
        match pub_get_reason {
            None => {
                let step_started = Instant::now();
                let packages = materialize_embedded_packages(&self.config.work_root)
                    .map_err(|e| CompileFailure { compiler_missing: false,
                        custom_world_required: false,
                        step: "package-config",
                        detail: e,
                    })?;
                // The runtime package's language version is its own
                // pubspec's SDK constraint, exactly as pub would record it.
                let wasm_components_root = self.wasm_components_root()?;
                let wasm_components_pubspec = std::fs::read_to_string(
                    wasm_components_root.join("pubspec.yaml"),
                )
                .unwrap_or_default();
                let wasm_components_version =
                    crate::package_config::parse_pubspec(&wasm_components_pubspec).language_version;
                let packages = [
                    crate::package_config::PackageRoot {
                        name: crate::package_config::WASM_COMPONENTS,
                        root: &wasm_components_root,
                        language_version: wasm_components_version,
                    },
                    crate::package_config::PackageRoot {
                        name: crate::package_config::META,
                        root: &packages.join("meta"),
                        language_version: Some(META_LANGUAGE_VERSION.into()),
                    },
                ];
                let json = crate::package_config::render(&pubspec, &packages, env!("CARGO_PKG_VERSION"))
                    .map_err(|e| CompileFailure { compiler_missing: false,
                        custom_world_required: false,
                        step: "package-config",
                        detail: e,
                    })?;
                std::fs::create_dir_all(work.join(".dart_tool"))
                    .map_err(|e| CompileFailure { compiler_missing: false,
                        custom_world_required: false,
                        step: "package-config",
                        detail: e.to_string(),
                    })?;
                std::fs::write(work.join(".dart_tool/package_config.json"), json)
                    .map_err(|e| CompileFailure { compiler_missing: false,
                        custom_world_required: false,
                        step: "package-config",
                        detail: e.to_string(),
                    })?;
                steps.borrow_mut().push(format!(
                    "package-config: {} ms (generated; no pub)",
                    step_started.elapsed().as_millis()
                ));
                eprintln!(
                    "tina-wasm-host: plugin compile: package_config.json generated \
                     in-process ({} + wasm_components + meta)",
                    pubspec.name.as_deref().unwrap_or("<unnamed>")
                );
            }
            Some(reason) if self.uses_addon() => {
                return Err(CompileFailure {
                    custom_world_required: false,
                    compiler_missing: false,
                    step: "pub-get",
                    detail: format!(
                        "this plugin needs `dart pub get` ({reason}), which only the dev \
                         toolchain runs: launch the host with --plugin-compile-dart-sdk and \
                         --plugin-compile-wasm-home"
                    ),
                });
            }
            Some(reason) => {
                eprintln!(
                    "tina-wasm-host: plugin compile: falling back to `dart pub get` ({reason})"
                );
                std::fs::write(
                    work.join("pubspec_overrides.yaml"),
                    format!(
                        "# Written by the host compile service: pin the tool packages to \
                         the configured wasm.dart checkout.\ndependency_overrides:\n  \
                         wasm_components:\n    path: {}\n  wasm_tools:\n    path: {}\n",
                        self.config.wasm_home.join("pkg/wasm_components").display(),
                        self.config.wasm_home.join("pkg/wasm_tools").display(),
                    ),
                )
                .map_err(|e| CompileFailure { compiler_missing: false,
                    custom_world_required: false,
                    step: "pub-get",
                    detail: e.to_string(),
                })?;
                run(
                    "pub-get",
                    self.dart_command(vec!["pub".into(), "get".into(), "--offline".into()], &work),
                )?;
            }
        }

        // 3-4. Bindings. Standard world (the pinned snapshot): stage the
        // pre-generated bindings — witgen and its native bindgen asset
        // leave the runtime path entirely. Anything else is a custom
        // world: refused here, served by `compile-custom` (consent-gated).
        let source_wit = work.join("wit/plugin.wit");
        let pinned_wit = std::fs::read(&source_wit).map_err(|e| CompileFailure { compiler_missing: false,
            custom_world_required: false,
            step: "stage",
            detail: format!("reading wit/plugin.wit: {e}"),
        })?;
        let bindings = if force_witgen {
            None
        } else {
            let bindings_dir = match &self.config.bindings_dir {
                Some(dir) => dir.clone(),
                None => materialize_embedded_bindings(&self.config.work_root, world)
                    .map_err(|detail| CompileFailure {
                        compiler_missing: false,
                        custom_world_required: false,
                        step: "stage-bindings",
                        detail,
                    })?,
            };
            let hash = hex(&Sha256::digest(&pinned_wit));
            let pin = std::fs::read_to_string(bindings_dir.join("world.sha256")).unwrap_or_default();
            let compatible = world == STANDARD_WORLD && hash == LEGACY_STANDARD_WIT_HASH
                && pin.trim() == STANDARD_WIT_HASH.trim();
            (pin.trim() == hash || compatible).then_some(bindings_dir)
        };
        let abi_json = match bindings {
            Some(dir) => {
                let generated = dir.join("generated");
                for file in std::fs::read_dir(&generated)
                    .map_err(|e| CompileFailure { compiler_missing: false,
                        custom_world_required: false,
                        step: "stage-bindings",
                        detail: e.to_string(),
                    })?
                {
                    let path = file
                        .map_err(|e| CompileFailure { compiler_missing: false,
                            custom_world_required: false,
                            step: "stage-bindings",
                            detail: e.to_string(),
                        })?
                        .path();
                    if path.extension().is_some_and(|ext| ext == "dart") {
                        let target = work.join("lib/src/generated").join(
                            path.file_name().expect("binding has a file name"),
                        );
                        let copy = if portable {
                            // Bindgen emits modern Dart independently of the native
                            // library's minimum SDK in its pubspec.
                            std::fs::read_to_string(&path).and_then(|code|
                                std::fs::write(&target, format!("// @dart = 3.14\n{code}")))
                        } else {
                            std::fs::copy(&path, &target).map(|_| ())
                        };
                        copy.map_err(|e| {
                            CompileFailure { compiler_missing: false,
                                custom_world_required: false,
                                step: "stage-bindings",
                                detail: e.to_string(),
                            }
                        })?;
                    }
                }
                eprintln!(
                    "tina-wasm-host: plugin compile: standard world, \
                     pre-generated bindings"
                );
                let filename = format!("tina_plugin_probe_{}.json", world.replace('-', "_"));
                dir.join("generated").join(filename)
            }
            None if !force_witgen => {
                // A custom world on the STANDARD path: never a permission
                // problem, never witgen. The distinct marker maps to
                // `denied` so the engine flow can offer the consented
                // compile-custom fallback.
                return Err(CompileFailure { compiler_missing: false,
                    step: "witgen",
                    detail: "the source targets a non-standard WIT world; the \
                             consented compile-custom path handles it"
                        .into(),
                    custom_world_required: true,
                });
            }
            None => {
                if self.uses_addon() {
                    return Err(CompileFailure {
                        custom_world_required: false,
                        compiler_missing: false,
                        step: "witgen",
                        detail: "custom-world compilation runs witgen, which only the dev                                  toolchain has: launch the host with --plugin-compile-dart-sdk, \
                                 --plugin-compile-wasm-home and --plugin-compile-allow-custom-wit"
                            .into(),
                    });
                }
                if !self.config.allow_custom_wit {
                    return Err(CompileFailure { compiler_missing: false,
                        custom_world_required: false,
                        step: "witgen",
                        detail: "the plugin's WIT world does not match the \
                                 pinned standard world; custom worlds need the \
                                 compile-custom path (launch the host with \
                                 --plugin-compile-allow-custom-wit)"
                            .into(),
                    });
                }
                eprintln!(
                    "tina-wasm-host: plugin compile: CUSTOM world, running \
                     witgen (consented rare path)"
                );
                // Fresh native-assets manifest for the precompiled bindgen.
                let bindgen = bindgen_asset(&self.config.wasm_home)
                    .ok_or_else(|| CompileFailure { compiler_missing: false,
                        custom_world_required: false,
                        step: "native-assets",
                        detail: format!(
                            "no precompiled bindgen library under {}",
                            self.config.wasm_home.join(
                                "pkg/wasm_tools/lib/src/wit_gen/precompiled"
                            ).display()
                        ),
                    })?;
                std::fs::create_dir_all(work.join(".dart_tool"))
                    .map_err(|e| CompileFailure { compiler_missing: false,
                        custom_world_required: false,
                        step: "native-assets",
                        detail: e.to_string(),
                    })?;
                std::fs::write(
                    work.join(".dart_tool/native_assets.yaml"),
                    native_assets_manifest(&bindgen),
                )
                .map_err(|e| CompileFailure { compiler_missing: false,
                    custom_world_required: false,
                    step: "native-assets",
                    detail: e.to_string(),
                })?;

                // Bindgen: WIT (data) -> bindings + linker ABI JSON.
                run("witgen", self.dart_command(vec![
                    format!(
                        "--packages={}",
                        work.join(".dart_tool/package_config.json").display()
                    ),
                    "run".into(),
                    self.config.wasm_tools_entry().to_string_lossy().into_owned(),
                    "witgen".into(),
                    "--input".into(),
                    source_wit.to_string_lossy().into_owned(),
                    "--output".into(),
                    work.join("generated").to_string_lossy().into_owned(),
                    "--world".into(),
                    world.into(),
                ], &work))?;
                for file in std::fs::read_dir(work.join("generated"))
                    .map_err(|e| CompileFailure { compiler_missing: false,
                        custom_world_required: false,
                        step: "witgen",
                        detail: e.to_string(),
                    })?
                {
                    let path = file
                        .map_err(|e| CompileFailure { compiler_missing: false,
                            custom_world_required: false,
                            step: "witgen",
                            detail: e.to_string(),
                        })?
                        .path();
                    if path.extension().is_some_and(|ext| ext == "dart") {
                        let target = work.join("lib/src/generated").join(
                            path.file_name()
                                .expect("witgen output has a file name"),
                        );
                        std::fs::copy(&path, &target).map_err(|e| {
                            CompileFailure { compiler_missing: false,
                                custom_world_required: false,
                                step: "witgen",
                                detail: e.to_string(),
                            }
                        })?;
                    }
                }
                single_abi_json(&work.join("generated")).ok_or_else(|| {
                    CompileFailure { compiler_missing: false,
                        custom_world_required: false,
                        step: "componentize",
                        detail: "witgen produced no ABI json".into(),
                    }
                })?
            }
        };

        // 5. dart2wasm, directly. The intermediate module is named
        //    app.dart2.wasm: dart2wasm embeds `sourceMappingURL` from the
        //    output file name, and matching the hook path's name keeps the
        //    artifacts byte-identical. The baseUri define is the file URI of
        //    the entry point's directory (the embedder reads it as Uri.base).
        let build_dir = self.config.work_root.join("build");
        std::fs::create_dir_all(&build_dir)
            .map_err(|e| CompileFailure { compiler_missing: false, custom_world_required: false, step: "dart2wasm", detail: e.to_string() })?;
        let core_module = build_dir.join("app.dart2.wasm");
        // The entry point's directory as a file URI (compiler.dart passes
        // `Uri.directory(dirname(input))`, which carries the trailing
        // slash).
        let entry_path = work.join(&entry);
        let bin_dir = entry_path
            .parent()
            .map(|dir| dir.to_string_lossy().into_owned())
            .unwrap_or_default();
        // Percent-encoded like the package_config's own file URIs: a space
        // or `#` in a work dir must not change what the frontend parses.
        let bin_dir_uri = format!(
            "file://{}/",
            crate::package_config::percent_encode_uri_path(&bin_dir)
        );
        // The add-on: dart2wasm through the library, in this (child)
        // process — the flag set is the library's (it embeds the standalone
        // platform dill), so only the paths cross.
        if self.uses_addon() {
            let started = Instant::now();
            let library = self.config.compiler_library.clone().expect("checked above");
            crate::compiler_isolation::dart2wasm_via_addon(&library, &work, &entry, &core_module)
                .map(|line| {
                    steps.borrow_mut().push(format!(
                        "dart2wasm: {} ms (add-on, in-process; {line})",
                        started.elapsed().as_millis()
                    ));
                })?;
            let step_started_componentize = Instant::now();
            return self.finish_componentize(
                started, steps, step_started_componentize, &work, world, &abi_json, &core_module, output);
        }
        // The SDK libraries: the precompiled platform summary when the
        // SDK ships one, else compiled from the libraries spec.
        let sdk_libraries = self.config.sdk_libraries();
        if sdk_libraries == SdkLibraries::LibrariesSpec {
            eprintln!(
                "tina-wasm-host: plugin compile: no {PLATFORM_DILL} under the SDK; \
                 compiling the SDK libraries from lib/libraries.json"
            );
        }
        run("dart2wasm", {
            let mut command = Command::new(self.config.dart_sdk.join("bin/dartaotruntime"));
            command.arg(self.config.dart_sdk.join(
                "bin/snapshots/dart2wasm_product.snapshot",
            ));
            match sdk_libraries {
                SdkLibraries::PlatformDill => {
                    command.arg("--platform").arg(self.config.dart_sdk.join(PLATFORM_DILL));
                }
                SdkLibraries::LibrariesSpec => {
                    command
                        .arg("--libraries-spec")
                        .arg(self.config.dart_sdk.join("lib/libraries.json"));
                }
            }
            command
                .arg("--packages")
                .arg(work.join(".dart_tool/package_config.json"))
                .arg("--standalone")
                .arg("--enable-experimental-wasm-interop")
                .arg("--no-minify")
                .arg("--no-strip-wasm")
                .arg("-O0")
                .arg(format!("-Ddart.wasm.baseUri={bin_dir_uri}"))
                .arg(format!("-Ddart.wasm.isWindows={}", cfg!(windows)))
                .arg(work.join(&entry))
                .arg(&core_module)
                .arg("--recorded-uses")
                .arg(build_dir.join("recorded_uses.json"))
                .current_dir(&work);
            command
        })?;

        let step_started_componentize = Instant::now();
        self.finish_componentize(
            started,
            steps,
            step_started_componentize,
            &work,
            world,
            &abi_json,
            &core_module,
            output,
        )
    }

    /// Steps 6-7 of the pipeline, after the core module exists: the component
    /// is assembled (in-process, or through the dev `componentize_bin`) and
    /// the embedder-ABI stamp appended. Shared by the dev and the add-on
    /// paths; [steps] receives the timings.
    #[allow(clippy::too_many_arguments)]
    fn finish_componentize(
        &self,
        started: Instant,
        steps: std::cell::RefCell<Vec<String>>,
        step_started_componentize: Instant,
        work: &Path,
        world: &str,
        abi_json: &Path,
        core_module: &Path,
        output: &Path,
    ) -> Result<CompileOutcome, CompileFailure> {
        let timeout = self.config.step_timeout;
        // 6. Componentize + the Rust stamp. Standard path: in-process
        //    (`componentize.rs`, the Dart componentizer ported over the
        //    pinned ABI and the runtime helpers). The consented dev flag
        //    `--plugin-compile-componentize-bin` keeps the AOT wasm_tools
        //    subprocess for A/B and regression. Nothing in either path
        //    runs hooks.
        match &self.config.componentize_bin {
            Some(bin) => {
                let componentize_args = vec![
                    "--module".into(),
                    core_module.to_string_lossy().into_owned(),
                    "--abi".into(),
                    abi_json.to_string_lossy().into_owned(),
                    "--runtime-helpers".into(),
                    self.config.runtime_helpers().to_string_lossy().into_owned(),
                    // The component assembles UNSTAMPED; the Rust writer below
                    // appends the section (the Dart stamper stays the
                    // dev/reference form).
                    "--no-stamp-abi".into(),
                    "--output".into(),
                    output.to_string_lossy().into_owned(),
                ];
                // AOT bundle: one process, no JIT startup.
                let mut command = Command::new(bin);
                command.arg("componentize").args(&componentize_args).current_dir(work);
                if let Some(path) = std::env::var_os("PATH") {
                    command.env("PATH", path);
                }
                let output_result =
                    run_with_timeout(&mut command, timeout).map_err(|e| {
                        CompileFailure {
                            step: "componentize",
                            detail: e,
                            custom_world_required: false,
                            compiler_missing: false,
                        }
                    })?;
                if !output_result.status.success() {
                    return Err(CompileFailure {
                        step: "componentize",
                        detail: format!(
                            "exit {:?}\nstdout: {}\nstderr: {}",
                            output_result.status.code(),
                            String::from_utf8_lossy(&output_result.stdout),
                            String::from_utf8_lossy(&output_result.stderr)
                        ),
                        custom_world_required: false,
                        compiler_missing: false,
                    });
                }
                steps.borrow_mut().push(format!(
                    "componentize: {} ms (subprocess)",
                    step_started_componentize.elapsed().as_millis()
                ));
            }
            None => {
                let read = |what: &'static str, path: &Path| -> Result<Vec<u8>, CompileFailure> {
                    std::fs::read(path).map_err(|e| CompileFailure {
                        custom_world_required: false,
                        compiler_missing: false,
                        step: "componentize",
                        detail: format!("reading {what} ({}): {e}", path.display()),
                    })
                };
                let core_bytes = read("the dart2wasm module", core_module)?;
                let abi_bytes = read("the ABI json", abi_json)?;
                let helpers = self.runtime_helpers_bytes()?;
                let (component, report) = crate::componentize::componentize(
                    &crate::componentize::Inputs {
                        core_module: &core_bytes,
                        abi_json: &abi_bytes,
                        runtime_helpers: &helpers,
                        world,
                    },
                )
                .map_err(|detail| CompileFailure {
                    custom_world_required: false,
                    compiler_missing: false,
                    step: "componentize",
                    detail,
                })?;
                std::fs::write(output, &component).map_err(|e| CompileFailure {
                    custom_world_required: false,
                    compiler_missing: false,
                    step: "componentize",
                    detail: format!("writing the component {}: {e}", output.display()),
                })?;
                steps.borrow_mut().push(format!(
                    "componentize: {} ms (in-process; {} imports, {} rewired, {} stubbed)",
                    step_started_componentize.elapsed().as_millis(),
                    report.imports.len(),
                    report.rewired.len(),
                    report.stubbed.len(),
                ));
                eprintln!(
                    "tina-wasm-host: plugin compile: componentized in-process ({} bytes; imports: {})",
                    component.len(),
                    report.imports.join(", ")
                );
            }
        }

        let bytes = std::fs::read(output).map_err(|e| CompileFailure {
            custom_world_required: false,
            compiler_missing: false,
            step: "verify",
            detail: format!("reading the built component: {e}"),
        })?;
        if bytes.is_empty() {
            return Err(CompileFailure { custom_world_required: false, compiler_missing: false, step: "verify", detail: "the built component is empty".into() });
        }
        // The embedder-ABI stamp, in Rust (byte-identical to the Dart
        // stamper; pinned by test).
        let stamp_started = Instant::now();
        let stamped = stamp_embedder_abi(&bytes).map_err(|error| {
            CompileFailure { custom_world_required: false, compiler_missing: false, step: "stamp-abi", detail: error }
        })?;
        std::fs::write(output, &stamped).map_err(|e| CompileFailure {
            custom_world_required: false,
            compiler_missing: false,
            step: "stamp-abi",
            detail: format!("writing the stamped component: {e}"),
        })?;
        steps.borrow_mut().push(format!(
            "stamp-abi: {} ms",
            stamp_started.elapsed().as_millis()
        ));
        let sha256 = hex(&Sha256::digest(&stamped));
        Ok(CompileOutcome {
            artifact: output.to_path_buf(),
            sha256,
            duration: started.elapsed(),
            steps: steps.into_inner(),
        })
    }

    fn dart_command(&self, args: Vec<String>, current_dir: &Path) -> Command {
        let mut command = Command::new(self.config.dart_sdk.join("bin/dart"));
        command.args(args).current_dir(current_dir);
        // The pinned SDK leads PATH so any tooling that shells out to
        // `dart` finds the same one.
        if let Some(path) = std::env::var_os("PATH") {
            let mut paths = std::env::split_paths(&path).collect::<Vec<_>>();
            paths.insert(0, self.config.dart_sdk.join("bin"));
            command.env("PATH", std::env::join_paths(paths).expect("PATH join"));
        }
        command
    }
}

/// Runs [command], killing it after [timeout]. stdout/stderr are drained
/// on threads WHILE the process runs: a pipe nobody reads fills at ~64KB
/// and then blocks the child forever (the classic deadlock — the same
/// class of bug the browser CDP transport hit).
pub(crate) fn run_with_timeout(
    command: &mut Command,
    timeout: Duration,
) -> Result<std::process::Output, String> {
    use std::io::Read;
    use std::sync::mpsc;
    let mut child = command
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .map_err(|e| format!("spawning {:?}: {e}", command.get_program()))?;
    // Drain both pipes from dedicated threads so the child never blocks
    // on a full pipe buffer, however chatty it is.
    fn drain(pipe: Option<std::process::ChildStdout>) -> mpsc::Receiver<Vec<u8>> {
        let (sender, receiver) = mpsc::channel();
        if let Some(mut pipe) = pipe {
            std::thread::spawn(move || {
                let mut buffer = Vec::new();
                let mut chunk = [0u8; 8192];
                while let Ok(read) = pipe.read(&mut chunk) {
                    if read == 0 {
                        break;
                    }
                    buffer.extend_from_slice(&chunk[..read]);
                }
                let _ = sender.send(buffer);
            });
        } else {
            let _ = sender.send(Vec::new());
        }
        receiver
    }
    let stdout_pipe = child.stdout.take();
    let stderr_pipe = child.stderr.take();
    let stdout_rx = drain(stdout_pipe);
    // The stderr pipe is a different type; wrap the read in a generic
    // helper via dyn trait object.
    let stderr_rx = {
        let (sender, receiver) = mpsc::channel::<Vec<u8>>();
        if let Some(mut pipe) = stderr_pipe {
            std::thread::spawn(move || {
                let mut buffer = Vec::new();
                let mut chunk = [0u8; 8192];
                loop {
                    match pipe.read(&mut chunk) {
                        Ok(0) | Err(_) => break,
                        Ok(read) => buffer.extend_from_slice(&chunk[..read]),
                    }
                }
                let _ = sender.send(buffer);
            });
        } else {
            let _ = sender.send(Vec::new());
        }
        receiver
    };
    let started = Instant::now();
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if started.elapsed() >= timeout => {
                let _ = child.kill();
                let _ = child.wait();
                // Give the drain threads a moment to flush the tail.
                std::thread::sleep(Duration::from_millis(100));
                return Err(format!(
                    "timed out after {timeout:?} running {:?} {:?}",
                    command.get_program(),
                    command.get_args().collect::<Vec<_>>()
                ));
            }
            Ok(None) => std::thread::sleep(Duration::from_millis(50)),
            Err(e) => return Err(e.to_string()),
        }
    };
    let stdout = stdout_rx
        .recv_timeout(Duration::from_secs(5))
        .unwrap_or_default();
    let stderr = stderr_rx
        .recv_timeout(Duration::from_secs(5))
        .unwrap_or_default();
    Ok(std::process::Output { status, stdout, stderr })
}

fn stage_component_entry(work: &Path, world: &str, name: &str) -> std::io::Result<()> {
    let bin = work.join("bin");
    std::fs::create_dir_all(&bin)?;
    let main = if world == INPUT_INSPECTOR_WORLD {
        include_str!("../toolchain/bindings/input-inspector-component/main.dart.in")
    } else {
        include_str!("../toolchain/bindings/plugin-component/main.dart.in")
    };
    std::fs::write(bin.join("main.dart"), main.replace("PACKAGE_NAME", name))?;
    std::fs::write(work.join("lib/src/generated/catalog_plugin.dart"),
        include_str!("../toolchain/bindings/catalog_plugin.dart.in"))?;
    std::fs::create_dir_all(work.join("wit"))?;
    std::fs::write(work.join("wit/plugin.wit"), include_bytes!("../testdata/plugin_probe/plugin.wit"))?;
    Ok(())
}

fn copy_dir(from: &Path, to: &Path, package_root: bool) -> std::io::Result<()> {
    std::fs::create_dir_all(to)?;
    for entry in std::fs::read_dir(from)? {
        let entry = entry?;
        if package_root && matches!(entry.file_name().to_str(), Some(".dart_tool" | "build" | ".git")) {
            continue;
        }
        // Symlinks are refused, not followed: a guest package could point
        // one at an arbitrary host path and launder its contents into the
        // build inputs.
        if entry.file_type()?.is_symlink() {
            eprintln!(
                "tina-wasm-host: compile service: refusing symlink {}",
                entry.path().display()
            );
            continue;
        }
        let target = to.join(entry.file_name());
        if entry.file_type()?.is_dir() {
            std::fs::create_dir_all(&target)?;
            copy_dir(&entry.path(), &target, false)?;
        } else {
            std::fs::copy(entry.path(), &target)?;
        }
    }
    Ok(())
}

/// Whether [path] is inside [root] (canonicalized on both sides so
/// `..` and symlinked parents cannot escape). Fails CLOSED: a path that
/// cannot be canonicalized (missing file, unreadable parent, link loop)
/// is not PROVABLY inside the root — the old raw-path fallback could let
/// a `..` component slip past the lexical starts_with check.
pub fn is_within(path: &Path, root: &Path) -> bool {
    match (
        std::fs::canonicalize(path).ok(),
        std::fs::canonicalize(root).ok(),
    ) {
        (Some(path), Some(root)) => path.starts_with(&root),
        _ => false,
    }
}

/// The single ABI json witgen wrote into [generated].
fn single_abi_json(generated: &Path) -> Option<PathBuf> {
    let mut found = None;
    for entry in std::fs::read_dir(generated).ok()? {
        let path = entry.ok()?.path();
        if path.extension().is_some_and(|ext| ext == "json") {
            if found.is_some() {
                return None; // ambiguous: refuse rather than guess
            }
            found = Some(path);
        }
    }
    found
}

/// The bindgen library FILE NAME for a platform, or None for platforms the
/// precompiled set does not cover. Pure so tests can pin the darwin mapping
/// without a Mac.
pub fn bindgen_asset_name(os: &str, arch: &str) -> Option<String> {
    let (os_key, arch_key, ext) = match (os, arch) {
        ("linux", "x86_64") => ("linux", "x64", "so"),
        ("linux", "aarch64") => ("linux", "arm64", "so"),
        ("macos", "aarch64") => ("darwin", "arm64", "dylib"),
        ("macos", "x86_64") => ("darwin", "x64", "dylib"),
        _ => return None,
    };
    Some(format!("libwit_bindgen_dart.{os_key}_{arch_key}.{ext}"))
}

/// The precompiled bindgen library for THIS host: darwin arm64/x64 with
/// `.dylib`, linux with `.so`. Implemented for both; only linux is tested
/// in this container.
pub fn bindgen_asset(wasm_home: &Path) -> Option<PathBuf> {
    let precompiled = wasm_home
        .join("pkg/wasm_tools/lib/src/wit_gen/precompiled");
    let name = bindgen_asset_name(std::env::consts::OS, std::env::consts::ARCH)?;
    let candidate = precompiled.join(name);
    candidate.exists().then_some(candidate)
}

/// The native-assets manifest `witgen` needs in JIT mode: the asset id it
/// resolves, mapped to the absolute library path.
pub fn native_assets_manifest(bindgen: &Path) -> String {
    let platform_key = format!("{}_{}", std::env::consts::OS, match std::env::consts::ARCH {
        "x86_64" => "x64",
        "aarch64" => "arm64",
        other => other,
    });
    format!(
        "# Native assets mapping for host OS in JIT mode.\n# Written by the \
         host compile service: the precompiled bindgen library.\n{{\n  \
         \"format-version\": [\n    1,\n    0,\n    0\n  ],\n  \
         \"native-assets\": {{\n    \"{platform_key}\": {{\n      \
         \"package:wasm_tools/src/wit_gen/native.dart\": [\n        \
         \"absolute\",\n        \"{}\"\n      ]\n    }}\n  }}\n}}\n",
        bindgen.display()
    )
}

fn hex(digest: &[u8]) -> String {
    let mut out = String::with_capacity(digest.len() * 2);
    for byte in digest {
        out.push_str(&format!("{byte:02x}"));
    }
    out
}
