//! The compiler add-on (`libtina_dart_compiler.{so,dylib}`): where it is
//! found, how it is verified, and how it is installed on consent. The add-on
//! is the whole Dart toolchain for the standard compile path — dart2wasm on
//! the Dart AOT runtime, ~14 MB gzipped — and the default host ships without
//! it: nothing of it links into `tina-wasm-host`, and nothing of it runs
//! before the user said so.
//!
//! ## What is baked, and where it comes from
//!
//! A host build records what add-on it expects, from env at compile time
//! (`host/build.rs` passes these through; `build_dart_embedder.sh
//! --with-compiler` writes them to `<name>.bake.env` next to the library):
//!
//! | env                               | meaning                                        |
//! |-----------------------------------|------------------------------------------------|
//! | `TINA_DART_COMPILER_TAG`          | the Dart SDK tag the add-on was built from      |
//! | `TINA_DART_COMPILER_URL`          | where `install` downloads the `.gz` from        |
//! | `TINA_DART_COMPILER_SHA256`       | sha256 of the downloaded `.gz`                  |
//! | `TINA_DART_COMPILER_LIB_SHA256`   | sha256 of the decompressed library (discovery)  |
//! | `TINA_DART_COMPILER_SIZE`         | its size in bytes (the consent prompt's "~X MB")|
//! | `TINA_DART_COMPILER_MINISIGN_PUB` | optional: a minisign public key file            |
//!
//! The digest is of the `.gz` — the file that crosses the network — and is
//! checked BEFORE anything is decompressed or loaded: a mismatch deletes the
//! download and fails closed. A build without the first four baked
//! (`option_env!` is `None`) can still run an explicitly named library
//! (`--plugin-compile-lib`, unverified, with a warning) — the dev loop — but
//! never a DISCOVERED one: there would be nothing to verify it against.
//!
//! ## Discovery and the install dir
//!
//! `<exe_dir>/../lib/libtina_dart_compiler.{so,dylib}` — the bundle layout
//! (`bundle/bin/tina` + `bundle/lib/`) — then `~/.tina/lib/`. The first
//! location is also where `install` writes; when it is not writable (a
//! read-only install), `~/.tina/lib/` is. A discovered library whose sha256
//! does not match the baked digest is never loaded: it is "stale" (an older
//! add-on after a tina update), and the registry replaces it without asking
//! — the user consented to having the add-on when they installed it.
//!
//! ## /update lockstep
//!
//! Nothing here re-fetches on its own. After tina updates, the baked digest
//! changes, the installed library is "stale", and the next plugin build
//! re-downloads it (no prompt) before compiling; an absent add-on still
//! prompts. The CLI's `/update` command itself is not wired to pre-fetch
//! the add-on — that is a PR 4 item.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use sha2::{Digest, Sha256};

/// What a host build expects the add-on to be.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AddonExpectation {
    pub tag: String,
    pub url: String,
    /// sha256 (hex) of the downloaded `.gz`.
    pub sha256: String,
    /// sha256 (hex) of the decompressed library — what discovery checks
    /// on disk before anything is dlopen'd.
    pub library_sha256: String,
    /// The `.gz`'s size in bytes.
    pub size: u64,
    /// A minisign public key file: when set, the `.gz` must also carry a
    /// `.minisig` sidecar that `minisign -V` accepts against this key.
    pub minisign_pub: Option<PathBuf>,
}

impl AddonExpectation {
    /// What THIS host build baked in (see the module doc); None for a build
    /// without the four values.
    pub fn baked() -> Option<Self> {
        let tag = option_env!("TINA_DART_COMPILER_TAG")?;
        let url = option_env!("TINA_DART_COMPILER_URL")?;
        let sha256 = option_env!("TINA_DART_COMPILER_SHA256")?;
        let library_sha256 = option_env!("TINA_DART_COMPILER_LIB_SHA256")?;
        let size = option_env!("TINA_DART_COMPILER_SIZE")?;
        Some(Self {
            tag: tag.to_owned(),
            url: url.to_owned(),
            sha256: sha256.to_owned(),
            library_sha256: library_sha256.to_owned(),
            size: size.parse().unwrap_or(0),
            minisign_pub: option_env!("TINA_DART_COMPILER_MINISIGN_PUB").map(PathBuf::from),
        })
    }
}

/// The library file names discovery looks for, in order: this platform's
/// first, then the other (a bundle copied across platforms is refused by the
/// digest anyway, never loaded).
#[cfg(target_os = "macos")]
pub const LIBRARY_FILE_NAMES: [&str; 2] = ["libtina_dart_compiler.dylib", "libtina_dart_compiler.so"];
#[cfg(not(target_os = "macos"))]
pub const LIBRARY_FILE_NAMES: [&str; 2] = ["libtina_dart_compiler.so", "libtina_dart_compiler.dylib"];

/// The name `install` writes on THIS platform — the one the release
/// publishes for it (`.dylib.gz` on macOS, `.so.gz` elsewhere). Never the
/// first entry of [LIBRARY_FILE_NAMES] by position: that is the `.so` on
/// macOS too, and an install under that name would never be discovered
/// by a loader looking for the dylib.
#[cfg(target_os = "macos")]
pub const LIBRARY_FILE_NAME: &str = "libtina_dart_compiler.dylib";
#[cfg(not(target_os = "macos"))]
pub const LIBRARY_FILE_NAME: &str = "libtina_dart_compiler.so";

/// What discovery found.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Disposition {
    /// A library matching the baked digest, ready to load.
    Ready(PathBuf),
    /// A library is there but does not match: never loaded; replaced on
    /// the next build (the registry does that without asking).
    Stale(PathBuf),
    /// No library anywhere.
    Absent,
}

/// Everything the add-on needs to know about its host: the expectation and
/// the two directories (bundle lib first, then `~/.tina/lib`).
#[derive(Clone, Debug)]
pub struct Addon {
    pub expectation: AddonExpectation,
    /// `<exe_dir>/../lib`: the bundle's, also the first install target.
    pub bundle_lib: PathBuf,
    /// `~/.tina/lib`: the fallback and the dev install location.
    pub home_lib: PathBuf,
}

impl Addon {
    pub fn new(expectation: AddonExpectation, exe_dir: &Path, home_lib: PathBuf) -> Self {
        let bundle_lib = exe_dir.parent().map(|p| p.join("lib")).unwrap_or_else(|| exe_dir.join("lib"));
        Self {
            expectation,
            bundle_lib,
            home_lib,
        }
    }

    pub fn library_names() -> impl Iterator<Item = &'static str> {
        LIBRARY_FILE_NAMES.iter().copied()
    }

    /// The library, verified against the baked digest, over the two
    /// directories: a matching one ANYWHERE wins; a mismatching one is
    /// reported as stale only when no matching one exists. The first file
    /// met is not the answer: a stale library in a read-only bundle lib
    /// (which `install` cannot replace) would then be answered forever
    /// while the verified one it wrote to `~/.tina/lib` was never used.
    pub fn discover(&self) -> Disposition {
        let mut first_stale: Option<PathBuf> = None;
        for dir in [&self.bundle_lib, &self.home_lib] {
            for name in LIBRARY_FILE_NAMES {
                let candidate = dir.join(name);
                if !candidate.is_file() {
                    continue;
                }
                match sha256_file(&candidate) {
                    Ok(digest) if digest == self.expectation.library_sha256 => {
                        return Disposition::Ready(candidate);
                    }
                    _ => {
                        first_stale.get_or_insert(candidate);
                    }
                }
            }
        }
        match first_stale {
            Some(stale) => Disposition::Stale(stale),
            None => Disposition::Absent,
        }
    }

    /// Where `install` writes: the bundle's lib dir when it can be created
    /// or written, else `~/.tina/lib`.
    pub fn install_dir(&self) -> PathBuf {
        if writable_dir(&self.bundle_lib) {
            self.bundle_lib.clone()
        } else {
            self.home_lib.clone()
        }
    }

    /// Downloads, verifies and decompresses the add-on into [dir], through
    /// [fetch] (`url` → a `.gz` on disk, however the caller reaches the
    /// network). Every check fails closed: the download is deleted on any
    /// mismatch and nothing is ever decompressed or loaded unverified.
    pub fn install_with(
        &self,
        dir: &Path,
        fetch: impl Fn(&str, &Path, u64) -> Result<(), String>,
    ) -> Result<PathBuf, String> {
        std::fs::create_dir_all(dir).map_err(|e| format!("creating {}: {e}", dir.display()))?;
        if !writable_dir(dir) {
            return Err(format!("{} is not writable", dir.display()));
        }
        // A staging dir per install (pid + a counter): two installs into
        // the same dir — a build's and `tina compiler install` — never share
        // a partial download. The final rename is atomic, so whichever
        // finishes last leaves a complete, verified library.
        static STAGING: AtomicU64 = AtomicU64::new(0);
        let staging = dir.join(format!(
            ".tina-dartcompiler-install-{}-{}",
            std::process::id(),
            STAGING.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir_all(&staging).map_err(|e| format!("creating {}: {e}", staging.display()))?;
        let result = self.install_staged(&staging, dir, &fetch);
        let _ = std::fs::remove_dir_all(&staging);
        result
    }

    fn install_staged(
        &self,
        staging: &Path,
        dir: &Path,
        fetch: &impl Fn(&str, &Path, u64) -> Result<(), String>,
    ) -> Result<PathBuf, String> {
        let name = LIBRARY_FILE_NAME;
        let archive = staging.join(format!("{name}.gz"));
        // The body is streamed under a cap: the baked size when there is
        // one (the check below is exact), a generous ceiling otherwise.
        let cap = if self.expectation.size != 0 { self.expectation.size } else { MAX_DOWNLOAD_BYTES };
        fetch(&self.expectation.url, &archive, cap)?;
        // 1. Size and digest of what crossed the network — before anything
        //    reads it as gzip.
        let bytes = std::fs::read(&archive).map_err(|e| format!("reading the download {}: {e}", archive.display()))?;
        if self.expectation.size != 0 && bytes.len() as u64 != self.expectation.size {
            let _ = std::fs::remove_file(&archive);
            return Err(format!(
                "the downloaded add-on is {} bytes, expected {}: refusing it",
                bytes.len(),
                self.expectation.size
            ));
        }
        let digest = hex(&Sha256::digest(&bytes));
        if digest != self.expectation.sha256 {
            let _ = std::fs::remove_file(&archive);
            return Err(format!(
                "the downloaded add-on's sha256 is {digest}, expected {}: refusing it",
                self.expectation.sha256
            ));
        }
        // 2. minisign, when configured: the signed sidecar must verify.
        if let Some(public_key) = &self.expectation.minisign_pub {
            let signature = staging.join(format!("{name}.gz.minisig"));
            fetch(&format!("{}.minisig", self.expectation.url), &signature, MAX_SIDECAR_BYTES)?;
            let status = std::process::Command::new("minisign")
                .arg("-V")
                .arg("-p")
                .arg(public_key)
                .arg("-m")
                .arg(&archive)
                .arg("-x")
                .arg(&signature)
                .status();
            match status {
                Ok(status) if status.success() => {}
                Ok(status) => {
                    let _ = std::fs::remove_file(&archive);
                    return Err(format!("minisign rejected the add-on ({status})"));
                }
                Err(error) => {
                    let _ = std::fs::remove_file(&archive);
                    return Err(format!(
                        "minisign is configured ({}) but `minisign` could not run: {error}",
                        public_key.display()
                    ));
                }
            }
        }
        // 3. Decompress into the library's final name, then move it into
        //    place (a concurrent reader never sees a partial library).
        let library = staging.join(name);
        let status = std::process::Command::new("gzip")
            .arg("-dc")
            .arg(&archive)
            .stdout(std::process::Stdio::from(std::fs::File::create(&library).map_err(|e| {
                format!("creating {}: {e}", library.display())
            })?))
            .status();
        let _ = std::fs::remove_file(&archive);
        match status {
            Ok(status) if status.success() => {}
            _ => return Err("gzip -dc failed on the verified add-on archive".to_owned()),
        }
        set_executable(&library)?;
        // 4. The decompressed library is the one the build recorded, too
        //    (the .gz's digest already covers it; this is the chain's own
        //    check that decompression and the digest agree).
        let digest = sha256_file(&library)?;
        if !self.expectation.library_sha256.is_empty() && digest != self.expectation.library_sha256 {
            let _ = std::fs::remove_file(&library);
            return Err(format!(
                "the decompressed add-on's sha256 is {digest}, expected {}: refusing it",
                self.expectation.library_sha256
            ));
        }
        let final_path = dir.join(name);
        std::fs::rename(&library, &final_path)
            .map_err(|e| format!("moving the add-on into {}: {e}", final_path.display()))?;
        Ok(final_path)
    }
}

/// sha256 (hex) of a file.
pub fn sha256_file(path: &Path) -> Result<String, String> {
    let bytes = std::fs::read(path).map_err(|e| format!("reading {}: {e}", path.display()))?;
    Ok(hex(&Sha256::digest(&bytes)))
}

fn hex(digest: &[u8]) -> String {
    digest.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn writable_dir(dir: &Path) -> bool {
    if dir.is_dir() {
        let probe = dir.join(".tina-write-probe");
        let writable = std::fs::write(&probe, b"").is_ok();
        let _ = std::fs::remove_file(&probe);
        return writable;
    }
    // Not there yet: writable if the nearest existing ancestor is.
    match dir.parent() {
        Some(parent) => writable_dir(parent),
        None => false,
    }
}

fn set_executable(path: &Path) -> Result<(), String> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755))
            .map_err(|e| format!("chmod {}: {e}", path.display()))?;
    }
    #[cfg(not(unix))]
    let _ = path;
    Ok(())
}

/// What `fetch_http` reads when the caller has no baked size to pin the
/// body to: far above any legitimate add-on (the .gz is ~14 MB), far below
/// what a hostile or broken endpoint could push into memory or disk.
pub const MAX_DOWNLOAD_BYTES: u64 = 256 * 1024 * 1024;
/// The minisign sidecar is a few hundred bytes.
const MAX_SIDECAR_BYTES: u64 = 1024 * 1024;

/// Fetches [url] to [to] over HTTPS with the host's reqwest client (rustls;
/// no native TLS), streaming the body to disk under [max_bytes]: it is never
/// held whole in memory, and a body over the cap is deleted, not buffered
/// ("refusing it"). Used by both install paths (the engine's consented
/// install inside the Tokio runtime, and `--install-compiler`).
pub async fn fetch_http(url: &str, to: &Path, max_bytes: u64) -> Result<(), String> {
    use std::io::Write;
    let client = reqwest::Client::builder()
        .build()
        .map_err(|e| format!("HTTP client: {e}"))?;
    let mut response = client.get(url).send().await.map_err(|e| format!("GET {url}: {e}"))?;
    if !response.status().is_success() {
        return Err(format!("GET {url}: HTTP {}", response.status()));
    }
    let mut file = std::fs::File::create(to).map_err(|e| format!("writing {}: {e}", to.display()))?;
    let mut written: u64 = 0;
    loop {
        let chunk = match response.chunk().await {
            Ok(Some(chunk)) => chunk,
            Ok(None) => break,
            Err(e) => {
                drop(file);
                let _ = std::fs::remove_file(to);
                return Err(format!("reading {url}: {e}"));
            }
        };
        written += chunk.len() as u64;
        if written > max_bytes {
            drop(file);
            let _ = std::fs::remove_file(to);
            return Err(format!("{url}: more than {max_bytes} bytes; refusing it"));
        }
        if let Err(e) = file.write_all(&chunk) {
            drop(file);
            let _ = std::fs::remove_file(to);
            return Err(format!("writing {}: {e}", to.display()));
        }
    }
    Ok(())
}

/// Runs an async fetch on a private current-thread runtime, for callers that
/// are not inside one (`--install-compiler`, the registry's install on a
/// blocking thread).
pub fn fetch_blocking(url: &str, to: &Path, max_bytes: u64) -> Result<(), String> {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| format!("runtime: {e}"))?
        .block_on(fetch_http(url, to, max_bytes))
}

/// What `--install-compiler` did.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CompilerInstall {
    /// A verified library was already on disk; nothing was downloaded.
    AlreadyInstalled(PathBuf),
    /// Downloaded, verified and put in place.
    Installed(PathBuf),
}

/// The explicit, consented install (`tina compiler install`), as a function
/// of the add-on and the fetch: an installed, verified library is reported
/// and left alone — no download (re-fetching over a verified library is
/// pointless, and would replace a good file with whatever the network
/// gives); anything else is the download, verification and install.
pub fn install_compiler(
    addon: &Addon,
    fetch: impl Fn(&str, &Path, u64) -> Result<(), String>,
) -> Result<CompilerInstall, String> {
    if let Disposition::Ready(library) = addon.discover() {
        return Ok(CompilerInstall::AlreadyInstalled(library));
    }
    let dir = addon.install_dir();
    eprintln!(
        "downloading the Dart compiler add-on {} ({} bytes gzipped) from {}",
        addon.expectation.tag, addon.expectation.size, addon.expectation.url
    );
    addon.install_with(&dir, fetch).map(CompilerInstall::Installed)
}

/// `tina-wasm-host --install-compiler`: the explicit form of the consented
/// install (`tina compiler install`), for the terminal. Exit 0 once the
/// add-on is in place and verified (already there, or installed now), 1
/// with the reason otherwise.
pub fn install_compiler_main() -> i32 {
    let Some(expectation) = AddonExpectation::baked() else {
        eprintln!(
            "tina-wasm-host --install-compiler: this build bakes no compiler add-on \
             (TINA_DART_COMPILER_TAG/URL/SHA256/SIZE at build time); nothing to install"
        );
        return 1;
    };
    let exe_dir = std::env::current_exe()
        .ok()
        .and_then(|exe| exe.parent().map(Path::to_path_buf))
        .unwrap_or_else(|| PathBuf::from("."));
    let home_lib = {
        let home = std::env::var("HOME").unwrap_or_else(|_| ".".into());
        PathBuf::from(home).join(".tina/lib")
    };
    let addon = Addon::new(expectation, &exe_dir, home_lib);
    match install_compiler(&addon, fetch_blocking) {
        Ok(CompilerInstall::AlreadyInstalled(library)) => {
            eprintln!(
                "the Dart compiler add-on {} is already installed at {}",
                addon.expectation.tag,
                library.display()
            );
            0
        }
        Ok(CompilerInstall::Installed(library)) => {
            eprintln!("installed: {}", library.display());
            0
        }
        Err(error) => {
            eprintln!("tina-wasm-host --install-compiler: {error}");
            1
        }
    }
}
