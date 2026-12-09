//! The compiler add-on's discovery and the consented install, against a
//! mock HTTP server on loopback: what crosses the "network" is served from
//! memory, so `cargo test` needs no release and no SDK. The central
//! properties: nothing unverified is ever installed (a digest or size
//! mismatch deletes the download and leaves no library behind), a stale
//! library is never Ready, and the install dir falls back when the bundle's
//! lib is read-only.
use std::io::{Read, Write};
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use sha2::{Digest, Sha256};
use tina_wasm_host::compiler_addon::{Addon, AddonExpectation, Disposition, LIBRARY_FILE_NAME, LIBRARY_FILE_NAMES};
use tina_wasm_host::plugin_registry_admin::MultiPluginRegistry;

static UNIQUE: AtomicU64 = AtomicU64::new(0);

fn scratch(label: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "tina-compiler-addon-{label}-{}-{}",
        std::process::id(),
        UNIQUE.fetch_add(1, Ordering::Relaxed)
    ));
    std::fs::create_dir_all(&dir).expect("scratch dir");
    dir
}

fn sha256(bytes: &[u8]) -> String {
    Sha256::digest(bytes).iter().map(|b| format!("{b:02x}")).collect()
}

/// gzip -n -9 of [bytes] (the publish path's exact compression).
fn gzip(bytes: &[u8]) -> Vec<u8> {
    use std::process::{Command, Stdio};
    let mut child = Command::new("gzip")
        .args(["-n", "-9", "-c"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .expect("gzip");
    child.stdin.take().expect("stdin").write_all(bytes).expect("write");
    let mut out = Vec::new();
    child.stdout.take().expect("stdout").read_to_end(&mut out).expect("read");
    assert!(child.wait().expect("wait").success());
    out
}

/// A loopback HTTP server serving [routes] (path → bytes) forever; one
/// request per connection, `Connection: close`.
fn mock_server(routes: Arc<Mutex<Vec<(String, Vec<u8>)>>>) -> (String, std::thread::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
    let base = format!("http://{}", listener.local_addr().expect("addr"));
    let handle = std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { break };
            let mut buffer = [0u8; 4096];
            let read = stream.read(&mut buffer).unwrap_or(0);
            let request = String::from_utf8_lossy(&buffer[..read]).into_owned();
            let path = request.split_whitespace().nth(1).unwrap_or("/").to_owned();
            let (status, body) = {
                let routes = routes.lock().expect("routes");
                match routes.iter().find(|(route, _)| *route == path) {
                    Some((_, bytes)) => ("200 OK", bytes.clone()),
                    None => ("404 Not Found", b"missing".to_vec()),
                }
            };
            let _ = write!(
                stream,
                "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            let _ = stream.write_all(&body);
        }
    });
    (base, handle)
}

struct Fixture {
    addon: Addon,
    library: Vec<u8>,
    archive: Vec<u8>,
    _server: std::thread::JoinHandle<()>,
}

/// A fake add-on ("library" bytes + its .gz), served at `/addon.so.gz`,
/// with the expectation a host build would bake in.
fn fixture(label: &str, serve: Option<Vec<u8>>) -> Fixture {
    let root = scratch(label);
    let library: Vec<u8> = format!("fake libtina_dart_compiler for {label}").into_bytes();
    let archive = gzip(&library);
    let routes = Arc::new(Mutex::new(vec![(
        "/addon.so.gz".to_owned(),
        serve.unwrap_or_else(|| archive.clone()),
    )]));
    let (base, server) = mock_server(routes);
    let expectation = AddonExpectation {
        tag: "3.14.0".into(),
        url: format!("{base}/addon.so.gz"),
        sha256: sha256(&archive),
        library_sha256: sha256(&library),
        size: archive.len() as u64,
        minisign_pub: None,
    };
    // <root>/bin/tina-wasm-host → the bundle lib is <root>/lib.
    let exe_dir = root.join("bin");
    std::fs::create_dir_all(&exe_dir).expect("bin");
    let addon = Addon::new(expectation, &exe_dir, root.join("home/.tina/lib"));
    Fixture {
        addon,
        library,
        archive,
        _server: server,
    }
}

/// What the install name must end in on this platform (the published
/// asset's: `.dylib.gz` on macOS, `.so.gz` elsewhere).
#[cfg(target_os = "macos")]
const LIBRARY_FILE_EXTENSION: &str = "dylib";
#[cfg(not(target_os = "macos"))]
const LIBRARY_FILE_EXTENSION: &str = "so";

#[test]
fn the_install_name_is_the_platform_s() {
    assert!(LIBRARY_FILE_NAME.ends_with(LIBRARY_FILE_EXTENSION), "{LIBRARY_FILE_NAME}");
    // Discovery looks for this platform's name first, whatever the other
    // entry is.
    assert_eq!(LIBRARY_FILE_NAMES[0], LIBRARY_FILE_NAME);
}

#[test]
fn discovery_is_verified_and_orderly() {
    let f = fixture("discover", None);
    assert_eq!(f.addon.discover(), Disposition::Absent, "nothing yet");
    // A library in the bundle lib with the right digest.
    std::fs::create_dir_all(&f.addon.bundle_lib).expect("bundle lib");
    let library = f.addon.bundle_lib.join(LIBRARY_FILE_NAME);
    std::fs::write(&library, &f.library).expect("library");
    assert_eq!(f.addon.discover(), Disposition::Ready(library.clone()));
    // Tampered: never Ready, reported stale (replaced, not loaded).
    let mut tampered = f.library.clone();
    tampered.truncate(5);
    std::fs::write(&library, &tampered).expect("tampered");
    assert_eq!(f.addon.discover(), Disposition::Stale(library.clone()));
    // The bundle lib wins over ~/.tina/lib when both are present.
    std::fs::write(&library, &f.library).expect("restored");
    std::fs::create_dir_all(&f.addon.home_lib).expect("home lib");
    std::fs::write(f.addon.home_lib.join(LIBRARY_FILE_NAME), b"other").expect("home library");
    assert_eq!(f.addon.discover(), Disposition::Ready(library));
}

/// Review blocker 3: a stale library in a directory `install` cannot write
/// (a read-only bundle lib) must not shadow the verified one it wrote to
/// `~/.tina/lib` — the first version answered the FIRST file it met, so
/// the stale one was answered forever and the installed one never used.
#[test]
fn a_verified_library_anywhere_wins_over_a_stale_one_elsewhere() {
    let f = fixture("anywhere", None);
    std::fs::create_dir_all(&f.addon.bundle_lib).expect("bundle lib");
    std::fs::create_dir_all(&f.addon.home_lib).expect("home lib");
    let in_bundle = f.addon.bundle_lib.join(LIBRARY_FILE_NAME);
    let in_home = f.addon.home_lib.join(LIBRARY_FILE_NAME);
    // Stale only: reported, never Ready.
    std::fs::write(&in_bundle, b"an older add-on").expect("stale");
    assert_eq!(f.addon.discover(), Disposition::Stale(in_bundle.clone()));
    // Stale in the bundle lib, verified in the home lib: the verified one.
    std::fs::write(&in_home, &f.library).expect("verified");
    assert_eq!(f.addon.discover(), Disposition::Ready(in_home.clone()));
    // The other way round: still the verified one.
    std::fs::write(&in_bundle, &f.library).expect("verified");
    std::fs::write(&in_home, b"an older add-on").expect("stale");
    assert_eq!(f.addon.discover(), Disposition::Ready(in_bundle.clone()));
    // Both stale: the first one met, in search order.
    std::fs::write(&in_bundle, b"an older add-on too").expect("stale");
    assert_eq!(f.addon.discover(), Disposition::Stale(in_bundle));
}

#[test]
fn install_downloads_verifies_and_decompresses() {
    let f = fixture("install", None);
    let dir = f.addon.install_dir();
    assert_eq!(dir, f.addon.bundle_lib, "writable bundle lib is the install dir");
    let installed = f
        .addon
        .install_with(&dir, |url, to, max| tina_wasm_host::compiler_addon::fetch_blocking(url, to, max))
        .expect("install");
    assert_eq!(installed, dir.join(LIBRARY_FILE_NAME));
    // The name is the platform's — what the release publishes for it — not
    // the first entry of the search list by position (a .so on macOS too).
    assert_eq!(installed.extension().and_then(|e| e.to_str()), Some(LIBRARY_FILE_EXTENSION));
    assert_eq!(std::fs::read(&installed).expect("installed"), f.library, "decompressed bytes");
    assert_eq!(f.addon.discover(), Disposition::Ready(installed.clone()));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert!(std::fs::metadata(&installed).expect("metadata").permissions().mode() & 0o111 != 0, "executable");
    }
    // The staging dir is gone.
    assert!(!dir.join(".tina-dartcompiler-install").exists());
}

#[test]
fn a_digest_mismatch_installs_nothing() {
    // The server serves different bytes than the baked digest describes:
    // the download is verified BEFORE decompression and deleted. The size
    // check is disabled here (size 0) so the DIGEST is what refuses it.
    let mut f = fixture("mismatch", Some(gzip(b"an add-on that is not the one baked in")));
    f.addon.expectation.size = 0;
    let dir = f.addon.install_dir();
    let error = f
        .addon
        .install_with(&dir, |url, to, max| tina_wasm_host::compiler_addon::fetch_blocking(url, to, max))
        .expect_err("must refuse");
    assert!(error.contains("sha256"), "{error}");
    assert!(error.contains("refusing"), "{error}");
    assert!(!dir.join(LIBRARY_FILE_NAME).exists(), "no library installed");
    assert!(!dir.join(".tina-dartcompiler-install").exists(), "the download was deleted");
    assert_eq!(f.addon.discover(), Disposition::Absent);
}

#[test]
fn a_same_length_digest_mismatch_installs_nothing() {
    // Same SIZE, different bytes: only the digest can tell. The library's
    // own digest pins the decompressed result as well.
    let library = b"0123456789abcdef".to_vec();
    let mut f = fixture("same-size", Some(gzip(&library)));
    f.addon.expectation.size = 0;
    let dir = f.addon.install_dir();
    let error = f
        .addon
        .install_with(&dir, |url, to, max| tina_wasm_host::compiler_addon::fetch_blocking(url, to, max))
        .expect_err("must refuse");
    assert!(error.contains("sha256") && error.contains("refusing"), "{error}");
    assert!(!dir.join(LIBRARY_FILE_NAME).exists());
}

#[test]
fn a_size_mismatch_installs_nothing() {
    let f = fixture("size", None);
    let mut expectation = f.addon.expectation.clone();
    expectation.size += 1;
    let addon = Addon::new(expectation, &f.addon.bundle_lib.join("..").join("bin"), f.addon.home_lib.clone());
    let error = addon
        .install_with(&addon.install_dir(), |url, to, max| tina_wasm_host::compiler_addon::fetch_blocking(url, to, max))
        .expect_err("must refuse");
    assert!(error.contains("bytes, expected"), "{error}");
    assert_eq!(addon.discover(), Disposition::Absent);
}

#[test]
fn a_missing_download_installs_nothing() {
    let f = fixture("missing", None);
    let mut expectation = f.addon.expectation.clone();
    expectation.url = format!("{}/nope.so.gz", f.addon.expectation.url.trim_end_matches("/addon.so.gz"));
    let addon = Addon::new(expectation, &f.addon.bundle_lib.join("..").join("bin"), f.addon.home_lib.clone());
    let error = addon
        .install_with(&addon.install_dir(), |url, to, max| tina_wasm_host::compiler_addon::fetch_blocking(url, to, max))
        .expect_err("must refuse");
    assert!(error.contains("404"), "{error}");
    assert_eq!(addon.discover(), Disposition::Absent);
}

#[test]
fn minisign_when_configured_fails_closed_without_the_tool() {
    let f = fixture("minisign", None);
    let mut expectation = f.addon.expectation.clone();
    expectation.minisign_pub = Some(PathBuf::from("/nonexistent/release.pub"));
    let addon = Addon::new(expectation, &f.addon.bundle_lib.join("..").join("bin"), f.addon.home_lib.clone());
    let error = addon
        .install_with(&addon.install_dir(), |url, to, max| tina_wasm_host::compiler_addon::fetch_blocking(url, to, max))
        .expect_err("must refuse");
    // Either the sidecar is missing (404 → fetch error) or minisign is not
    // installed: both are a refusal, and both leave no library.
    assert!(error.contains("minisig") || error.contains("minisign"), "{error}");
    assert_eq!(addon.discover(), Disposition::Absent);
}

#[test]
fn a_read_only_bundle_lib_falls_back_to_the_home_lib() {
    let f = fixture("fallback", None);
    let root = f.addon.bundle_lib.parent().expect("root").to_path_buf();
    let exe_dir = root.join("ro/bin");
    std::fs::create_dir_all(&exe_dir).expect("ro bin");
    let ro_lib = root.join("ro/lib");
    std::fs::create_dir_all(&ro_lib).expect("ro lib");
    // A stale library the read-only bundle lib cannot have replaced (tina
    // updated, the bundle is a read-only install): it must not shadow the
    // verified one the install below writes to ~/.tina/lib.
    std::fs::write(ro_lib.join(LIBRARY_FILE_NAME), b"an older add-on").expect("stale bundle library");
    let addon = Addon::new(f.addon.expectation.clone(), &exe_dir, root.join("home/.tina/lib"));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&ro_lib, std::fs::Permissions::from_mode(0o555)).expect("read-only");
    }
    // Root (uid 0) can write anywhere: the probe would not see the
    // read-only dir; in that case the fallback is still the home lib by
    // request, which is what the registry does for an explicit install.
    let dir = addon.install_dir();
    if dir == ro_lib {
        eprintln!("skipping the fallback assertion: running as root, the bundle lib is writable");
        return;
    }
    assert_eq!(dir, addon.home_lib);
    let installed = addon
        .install_with(&dir, |url, to, max| tina_wasm_host::compiler_addon::fetch_blocking(url, to, max))
        .expect("install into the home lib");
    assert!(installed.starts_with(&addon.home_lib));
    assert_eq!(addon.discover(), Disposition::Ready(installed), "the verified home library, not the stale bundle one");
}

#[test]
fn the_registry_reports_the_addon_and_installs_it_on_request() {
    let f = fixture("registry", None);
    let root = f.addon.bundle_lib.parent().expect("root").to_path_buf();
    let registry = MultiPluginRegistry::new(
        root.join("consent.json"),
        Some(tina_wasm_host::compile_service::CompileServiceConfig {
            work_root: root.join("work"),
            ..tina_wasm_host::compile_service::CompileServiceConfig::default()
        }),
    )
    .with_addon(f.addon.clone())
    .with_allowed_artifact_roots(vec![root.clone()]);
    let info = registry.compiler_install_info();
    assert!(!info.installed && !info.stale);
    assert_eq!(info.tag, "3.14.0");
    assert_eq!(info.size_bytes, f.archive.len() as u64);
    // Without the add-on, a compile is the "install required" answer.
    let failure = match registry.compile(Path::new("/nonexistent/plugin")) {
        Ok(_) => panic!("no toolchain: the compile must not succeed"),
        Err(failure) => failure,
    };
    assert!(matches!(failure, tina_wasm_host::plugin_registry_admin::RegistryError::CompilerInstallRequired));
    // The consented install, then the info reflects it.
    let info = registry.install_compiler().expect("install");
    assert!(info.installed && !info.stale);
    let library = f.addon.install_dir().join(LIBRARY_FILE_NAME);
    assert_eq!(f.addon.discover(), Disposition::Ready(library.clone()));
    // A stale library (tina updated) is reported as such and replaced by
    // install_compiler without changing the fact that it is installed.
    std::fs::write(&library, b"stale bytes").expect("stale");
    let info = registry.compiler_install_info();
    assert!(info.installed && info.stale);
    let info = registry.install_compiler().expect("replace");
    assert!(info.installed && !info.stale);
    assert_eq!(std::fs::read(&library).expect("replaced"), f.library);
}

/// Review blocker 4: after a `failed` compile the engine reads "no
/// toolchain" off `compiler-install-info` (`installed == false`). A host
/// with a dev SDK, or with a library named by `--plugin-compile-lib`, has a
/// toolchain without the add-on and must say so: a Dart syntax error on
/// such a host used to read as "download the add-on".
#[test]
fn a_dev_toolchain_host_reports_the_toolchain_it_has() {
    let f = fixture("devtoolchain", None);
    let root = f.addon.bundle_lib.parent().expect("root").to_path_buf();
    let config = |dart_sdk: &str, library: Option<&str>| {
        tina_wasm_host::compile_service::CompileServiceConfig {
            work_root: root.join("work"),
            dart_sdk: PathBuf::from(dart_sdk),
            compiler_library: library.map(PathBuf::from),
            ..Default::default()
        }
    };
    // A dev SDK: the standard path is PR 1's; the add-on's state is not
    // the toolchain's. What is baked is still reported.
    let registry = MultiPluginRegistry::new(root.join("c1.json"), Some(config("/opt/dart-sdk", None)))
        .with_addon(f.addon.clone());
    let info = registry.compiler_install_info();
    assert!(info.installed && !info.stale);
    assert_eq!(info.url, f.addon.expectation.url);
    assert_eq!(info.tag, "3.14.0");
    // A named library (--plugin-compile-lib): likewise.
    let registry = MultiPluginRegistry::new(
        root.join("c2.json"),
        Some(config("", Some("/dev/libtina_dart_compiler.so"))),
    )
    .with_addon(f.addon.clone());
    assert!(registry.compiler_install_info().installed);
    // The add-on path with nothing on disk: not installed, and the URL to
    // fetch — the one case the download ask is for.
    let registry =
        MultiPluginRegistry::new(root.join("c3.json"), Some(config("", None))).with_addon(f.addon.clone());
    let info = registry.compiler_install_info();
    assert!(!info.installed && !info.stale);
    assert_eq!(info.url, f.addon.expectation.url);
    // An unbaked build on the add-on path: nothing installed and nothing
    // to fetch — the engine must not offer a download.
    let registry = MultiPluginRegistry::new(root.join("c4.json"), Some(config("", None)));
    let info = registry.compiler_install_info();
    assert!(!info.installed && info.url.is_empty());
}

/// Review nit: the staging dir used to be a fixed name, so two installs into
/// the same dir (a build's and `tina compiler install`) shared one partial
/// download. It is now per install; two concurrent installs both succeed and
/// leave a complete, verified library and no staging dir behind.
#[test]
fn two_concurrent_installs_into_one_dir_both_succeed() {
    let f = fixture("concurrent", None);
    let dir = f.addon.install_dir();
    let mut threads = Vec::new();
    for _ in 0..2 {
        let addon = f.addon.clone();
        threads.push(std::thread::spawn(move || {
            addon.install_with(&addon.install_dir(), |url, to, max| {
                tina_wasm_host::compiler_addon::fetch_blocking(url, to, max)
            })
        }));
    }
    for thread in threads {
        thread.join().expect("thread").expect("both installs succeed");
    }
    let library = dir.join(LIBRARY_FILE_NAME);
    assert_eq!(std::fs::read(&library).expect("library"), f.library);
    assert_eq!(f.addon.discover(), Disposition::Ready(library));
    let leftovers: Vec<_> = std::fs::read_dir(&dir)
        .expect("dir")
        .map(|e| e.expect("entry").file_name().to_string_lossy().into_owned())
        .filter(|name| name.starts_with(".tina-dartcompiler-install"))
        .collect();
    assert!(leftovers.is_empty(), "staging dirs left: {leftovers:?}");
}

/// Review nit: the download is streamed to disk under a cap (the baked
/// size; a ceiling otherwise), never buffered whole. A body over the cap is
/// refused and deleted.
#[test]
fn a_download_over_the_cap_is_refused_and_deleted() {
    let root = scratch("cap");
    let routes = Arc::new(Mutex::new(vec![("/big.bin".to_owned(), vec![7u8; 4096])]));
    let (base, server) = mock_server(routes);
    let to = root.join("download.bin");
    let error = tina_wasm_host::compiler_addon::fetch_blocking(&format!("{base}/big.bin"), &to, 1024)
        .expect_err("must refuse");
    assert!(error.contains("more than 1024 bytes") && error.contains("refusing"), "{error}");
    assert!(!to.exists(), "the partial download was deleted");
    // Within the cap: the whole body, on disk.
    tina_wasm_host::compiler_addon::fetch_blocking(&format!("{base}/big.bin"), &to, 8192)
        .expect("within the cap");
    assert_eq!(std::fs::metadata(&to).expect("metadata").len(), 4096);
    drop(server);
}

/// The real binary's early dispatches, on an unbaked dev build: the
/// install subcommand says there is nothing to install (no digest baked
/// in) and exits 1; the compile child's protocol rejects bad arguments
/// with exit 2 — both before anything heavy boots.
#[test]
fn the_binary_dispatches_the_two_flags_before_boot() {
    let exe = env!("CARGO_BIN_EXE_tina-wasm-host");
    let install = std::process::Command::new(exe).arg("--install-compiler").output().expect("run");
    assert_eq!(install.status.code(), Some(1));
    let stderr = String::from_utf8_lossy(&install.stderr);
    assert!(stderr.contains("bakes no compiler add-on"), "{stderr}");
    assert!(stderr.contains("TINA_DART_COMPILER_TAG"), "{stderr}");
    let bad = std::process::Command::new(exe)
        .args(["--internal-compile", "--nope"])
        .output()
        .expect("run");
    assert_eq!(bad.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&bad.stderr).contains("unknown argument"));
}

/// `--install-compiler` on an installed, verified add-on: reports it and
/// downloads nothing (review blocker 2: it used to print "already
/// installed" and then fall through into the download, replacing the
/// verified library with whatever the network gave).
#[test]
fn an_installed_add_on_is_reported_not_downloaded_again() {
    use tina_wasm_host::compiler_addon::{CompilerInstall, install_compiler};
    let f = fixture("already", None);
    let dir = f.addon.install_dir();
    let downloads = AtomicU64::new(0);
    let fetch = |url: &str, to: &Path, max: u64| {
        downloads.fetch_add(1, Ordering::SeqCst);
        tina_wasm_host::compiler_addon::fetch_blocking(url, to, max)
    };
    // Not installed yet: one download, then in place.
    assert_eq!(install_compiler(&f.addon, fetch).expect("install"), CompilerInstall::Installed(dir.join(LIBRARY_FILE_NAME)));
    assert_eq!(downloads.load(Ordering::SeqCst), 1);
    // Installed: reported, and the fetch is never called — a second
    // download could only replace a verified file.
    assert_eq!(
        install_compiler(&f.addon, fetch).expect("already installed"),
        CompilerInstall::AlreadyInstalled(dir.join(LIBRARY_FILE_NAME))
    );
    assert_eq!(downloads.load(Ordering::SeqCst), 1, "no second download");
    assert_eq!(std::fs::read(dir.join(LIBRARY_FILE_NAME)).expect("library"), f.library);
}
