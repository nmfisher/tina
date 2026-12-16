# Dart AOT embedder bundle (`libtina_dart_compiler-deps-<tag>-<target>`)

`../build_dart_embedder.sh` builds, from the Dart SDK source at a pinned
tag, the static archives PR 3 links into `libtina_dart_compiler`: the Dart
VM as a precompiled runtime plus `dart:io`/`bin` natives, with the embedder
headers, and packages them with the `dart2wasm_product.snapshot` and
`dart2wasm_standalone_platform.dill` the compile service runs on that VM. `.github/
workflows/dart-embedder.yml` runs it natively per target and publishes the
bundles as release assets; normal tina CI never compiles the Dart VM.

## Where the bundles live (durability)

Release assets under `dart-embedder-<tag>`, never a workflow artifact
(those expire; the workflow's 7-day upload is only the hand-off between its
build and publish jobs). `<tag>` names the recipe: the Dart SDK tag, plus a
suffix when the recipe differs for the same SDK. This recipe applies the
dart2wasm FFI/WasmI32 patch to the 3.14.0 SDK, so its tag is `3.14.0-ffi1`
(`--tag` to the script; the default is the SDK tag, and the script refuses
a tag that names another SDK):

```
https://github.com/nmfisher/tina/releases/download/dart-embedder-3.14.0-ffi1/
  libtina_dart_compiler-deps-3.14.0-ffi1-linux-x64.tar.gz      + .sha256
  libtina_dart_compiler-deps-3.14.0-ffi1-macos-arm64.tar.gz    + .sha256
```

The unpatched `dart-embedder-3.14.0` release stays as it was: a publish of
`-ffi1` cannot replace its assets, so an older tina release rebuilt from
its own tag (its `release.yml` pins `3.14.0`) still gets the bundle it
shipped with. Bump the suffix whenever the patch or the recipe changes;
`release.yml`'s `DART_EMBEDDER_TAG` is bumped deliberately to match.

A push to main that touches the recipe republishes (same-name assets are
replaced within the tag's release); a `workflow_dispatch` publishes by
default (`release_tag` names the release); pull requests only build and
smoke. The release is `make_latest=false` so tina's `/update`
never sees it. A consumer pins the URL, downloads the tarball and verifies
it against the sidecar (`sha256sum -c`), then the inner `SHA256SUMS`.
Tarballs are byte-reproducible for a given tag (sorted entries, uid/gid 0,
the SDK commit's mtime, no gzip timestamp — `dart_embedder/deterministic_tar.py`
over python3's tarfile, the same bytes on Linux and macOS; bsdtar has no GNU
tar's `--sort`/`--mtime`/`--uid`/`--gid`), so a pinned sha256 is
meaningful per target and toolchain (the archives come from that target's
own clang).

## Layout (the contract PR 3 consumes)

```
libtina_dart_compiler-deps-3.14.0-linux-x64/
  lib/libdart_aot_embedder.a               Dart-owned objects: the VM, platform,
                                           dart:io + bin natives, the ELF/Mach-O
                                           loaders behind Dart_LoadELF, and the
                                           embedder entry points (InitOnce,
                                           DartUtils::SetupCoreLibraries)
  lib/libdart_aot_embedder_third_party.a   the third_party objects dartaotruntime
                                           links: boringssl, icu, zlib, perfetto,
                                           double-conversion
  lib/libc++.a                             the SDK toolchain's own libc++ (the ABI
                                           the archives were compiled against,
                                           `std::__2`; libc++abi merged in), verbatim
                                           — on both targets, see "Linking it"
  lib/libunwind.a                          Linux only: the unwinder libc++abi calls,
                                           which the reference runtime links statically
  include/**                               runtime/include as the SDK ships it
                                           (dart_api.h, dart_native_api.h,
                                           dart_tools_api.h, dart_embedder_api.h,
                                           dart_api_dl.*, bin/dart_io_api.h, ...)
  dart2wasm/dart2wasm_product.snapshot     built from the patched pkg/dart2wasm
                                           sources (see "The two SDK patches"),
                                           by this checkout's gen_snapshot
  dart2wasm/dart2wasm_standalone_platform.dill
                                           the --standalone platform summary dart2wasm
                                           takes as --platform (compile_service's
                                           PLATFORM_DILL), from the official SDK
                                           at the same tag
  MANIFEST.txt                             provenance + the link recipe (below)
  SHA256SUMS                               every file in the bundle
libtina_dart_compiler-deps-3.14.0-linux-x64.tar.gz
libtina_dart_compiler-deps-3.14.0-linux-x64.tar.gz.sha256
```

Headers include each other as `include/dart_api.h` (the SDK's `runtime/`
is the include root), so a consumer passes `-I<bundle>`, not
`-I<bundle>/include`. `dart2wasm_standalone_platform.dill` is what dart2wasm
3.14 takes as `--platform <dill> --standalone` (PR 1's `compile_service.rs`,
`PLATFORM_DILL`). It is NOT the SDK's `dart2wasm_platform.dill` — that one is
the web/JS platform; under `--standalone` it has no `dart:io`, so a plugin
using `print()` does not compile (the first bundle shipped it; the smoke's
step 3 now compiles `hello.dart` with the bundled pair to catch exactly
that).

## Linking it (what the MANIFEST spells out)

Order: `libdart_aot_embedder.a`, `libdart_aot_embedder_third_party.a`,
then `libc++.a` by path (and on Linux `libunwind.a`), with `-nostdlib++`
so the driver adds no stdlib of its own, then `consumer_link_flags`
(`-ldl -lpthread -lm` on linux-x64; `-ldl -lpthread -lobjc` and the
frameworks on macOS). Two bindings decisions shape the Linux side:

- **Static, hidden libc++.** The objects are libc++ (`std::__2`): the SDK's
  Fuchsia clang defaults to it and links it statically from its own lib dir,
  which a system g++ cannot provide. The bundle therefore ships the
  toolchain's `libc++.a` — in this toolchain libc++abi is merged into it
  (`__cxa_throw` is defined there; there is no separate `libc++abi.a` for
  the x86_64-linux-gnu triple, and the build asserts that) — and
  `libunwind.a`, the unwinder libc++abi's exception paths call and the
  reference runtime links statically in place of `libgcc_s`.
  `libtina_dart_compiler.so` must depend on no `libc++.so.1` or
  `libstdc++.so.6`, and must not export the C++ runtime: link with
  `-Wl,--exclude-libs=libc++.a -Wl,--exclude-libs=libunwind.a`, or a version
  script with `local: *` — which a Rust cdylib already is (rustc's export
  list also keeps the `Dart_*` API inside: the VM must not leak into a
  process that also runs the host Dart VM). The smoke asserts both.
- **The SDK sysroot's GLIBC floor, not the runner's.** The archives are
  compiled against the SDK's Debian sysroot and reference only `GLIBC_2.18`
  symbols (the reference `dartaotruntime_product` needs nothing newer). A
  cdylib linked with a *system* linker inherits that system's floor instead
  — Ubuntu 24.04 makes it 2.38 — which would not run on the Debian image
  `tool/docker/linux.Dockerfile` ships from. So the Linux link stays on the
  SDK toolchain: `consumer_link_recipe` in the MANIFEST is the exact link
  the smoke runs, `<sdk clang++> --sysroot=<sdk>/buildtools/sysroot/linux
  -nostdlib++ -static-libgcc …` (`-nostdlib++` keeps the driver from adding
  its own libc++ next to the bundle's; `-static-libgcc` gives the builtins
  statically, as the reference does). The sysroot is a cipd package,
  `sysroot_cipd=` in the MANIFEST (`fuchsia/third_party/sysroot/linux@<rev>`),
  so PR 3 fetches exactly it without an SDK checkout. The alternative is
  linking inside the `dart:3.12` Debian image the release build uses —
  never on the Ubuntu runner's glibc.

macOS is the same decision with one file. The archives are compiled by the
same Fuchsia clang against its own libc++ (`std::__2`, with `[abi:…]`
tags); Apple's `/usr/lib/libc++.dylib` is `std::__1` and exports none of
it — linking the smoke with Apple's `c++` and `-lc++` left every
`std::__2` symbol undefined (PR #112's first macOS run to reach the smoke
link, 2026-12-08). The reference `dartaotruntime_product` takes the
toolchain's `buildtools/mac-arm64/clang/lib/libc++.a` by path under
`-nostdlib++`, so the bundle ships that file and the recipe repeats it
(`-isysroot <macOS SDK>`, `-nostdlib++`, then `lib/libc++.a`); the unwinder
is libSystem's there, so no `libunwind.a`. For the same reason the smoke
and the crate compile their own C++ with the SDK clang, not Apple's
(`toolchain_cxx`, `toolchain_sysroot`, `toolchain_target_flags` in the
MANIFEST): the shim's `std::string`s must be the archives' libc++ too.
Spell `-isysroot` as two arguments, never `-isysroot=<path>`: the SDK
clang's option is Separate-only and keeps the `=` in the value, which
hides the SDK's C headers (libc++ then fails on `mbstate_t`) — the third
macOS CI run, fixed.

In Cargo terms: `rustc-link-search=native=<bundle>/lib`,
`rustc-link-lib=static=dart_aot_embedder`,
`rustc-link-lib=static=dart_aot_embedder_third_party`, the two C++ runtime
archives by path, `-C linker=<sdk clang++>` (or `cc` with
`-C link-arg=--sysroot=…`), then the flags. The MANIFEST also carries
`runtime_link_command`, the exact link the reference binary used, and the
build-machine paths `toolchain_cc` / `toolchain_cxx` / `toolchain_sysroot`
(meaningful where the bundle was built; the recipe's shape is what travels).

## What is in the archives, exactly

Both archives are the object files on the link line of
`//runtime/bin:dartaotruntime_product` — the gn target `sdk/BUILD.gn` ships as
`bin/dartaotruntime` — minus its six CLI units (`main`, `main_impl`,
`main_options`, `loader`, `gzip`, `snapshot_empty`: a cdylib has no `main`
and PR 3 loads snapshots itself). Nothing else: nothing is compiled outside
gn, and nothing comes from `//runtime/engine` — its `DartEngine_*` helpers
compile without PRODUCT in a release build and must not be mixed with the
PRODUCT VM (`Isolate`/`Thread` layouts differ). `assemble_bundle.sh` derives
the list with `ninja -t inputs` and asserts the expected units and symbols
are there, so an SDK that moves one fails the build instead of shipping a
different archive. Debug line info (`-g3`) is stripped; symbol tables stay.

An embedder starts the VM the way `dartaotruntime`'s `main_impl.cc` does, on
the public API plus two bin symbols the archive carries:
`dart::embedder::InitOnce` (public, `include/dart_embedder_api.h`),
`Dart_Initialize`, `Dart_CreateIsolateGroup` on the dlopen'd snapshot's
`_kDartSnapshotData`/`_kDartSnapshotText`, then
`dart::bin::DartUtils::SetupCoreLibraries` (internal; declare it to its
`dartutils.h` signature — `print` does not work without it), then
`dart:isolate`'s `_startMainIsolate` and the message loop. The smoke's
`smoke/embedder.h` is that sequence in ~120 lines; PR 3's add-on uses the
same one.

Objects are compiled `-fPIC -fvisibility=hidden -O2` with `PRODUCT`
defined (below); only the `DART_EXPORT` `Dart_*` API symbols have default
visibility.

## The `_product` target in release mode — the snapshot compatibility rule

The VM rejects a snapshot whose version hash (an md5 over the snapshot
format sources, pinned by the tag) or feature string (mode, sanitizer flags,
arch, OS) differs from its own. Every AOT snapshot the released SDK ships,
including `dart2wasm_product.snapshot`, was written by a PRODUCT
`gen_snapshot`, so the runtime must be PRODUCT: the first `--mode=release`
build of the plain `dartaotruntime` target here reported

    the snapshot requires 'product no-asan … x64 linux no-compressed-pointers'
    but the VM has 'release no-asan … x64 linux no-compressed-pointers'

`sdk/BUILD.gn` ships `runtime/bin:dartaotruntime_product` as
`bin/dartaotruntime`, and `dart_product_config` makes that target PRODUCT in
a `--mode=release` build too — so the recipe is exactly the SDK's own:
`tools/gn.py --mode=release`, target `dartaotruntime_product`.

NOT `--mode=product`. That also makes the runtime PRODUCT, and it passes
`--help`, but it SEGFAULTS on dart2wasm's real compile (`si_addr=0x8`): the
mode defines `DART_DISABLE_TIMELINE` for the runtime, a configuration the
SDK builds only for its offsets/regexp generator executables, never a
runtime (release mode keeps the timeline + profiler the official binary
has). Found when PR 3's first add-on crashed: the smoke now runs
`hello.dart --standalone` through the archive, not just `--help`. The
script refuses to continue unless the built runtime's banner equals the
official SDK's.

## The two SDK patches

### `-fPIC`

`dartaotruntime_product` is an executable, so the SDK compiles every unit
`-fPIE`. That is fine for the executable and wrong for the archive: PIE
code reaches `thread_local`s with local-exec relocations, and the first
shared-object smoke here failed on exactly that —

    relocation R_X86_64_TPOFF32 against hidden symbol `dart::Roots::current_`
    can not be used when making a shared object

PR 3's cdylib is a shared object. The SDK's `_shared` toolchain compiles
`-fPIC` but generates only the targets its own `shared_library()` template
reaches (not the runtime's), and forcing `is_shared_library=true` globally
makes `gn gen` fail on a dependency cycle. So the build applies
`patches/dart-sdk-<tag>-fpic.patch` — the two `-fPIE` lines in
`build/config/compiler/BUILD.gn` become `-fPIC` — and refuses to build on a
tree with any other tracked change. Executables built from PIC objects
(the reference runtime, the smoke) are unaffected; `assemble_bundle.sh`
asserts `-fPIC` and `-DPRODUCT` are on the objects. If a future SDK moves
those lines, `git apply --check` fails first and the build stops with the
patch name in the message.

### `dart2wasm` — FFI imports and the `WasmI32` constructor

`patches/dart-sdk-<tag>-dart2wasm-ffi.patch` is what lets the same
`@Native` FFI declarations that run natively compile under dart2wasm
(PR 2's proof, `host/testdata/c_fixture`):

- **Import module/name.** dart2wasm's FFI transform turns
  `@Native<...>() external` into a core import whose module is the native
  asset id and whose name is the symbol. It used to spell that as one
  `wasm:import` string (`"<asset id>.<symbol>"`) and split at the FIRST
  dot — wrong for the ffigen default `@DefaultAsset('package:x/x.dart')`,
  whose asset id itself contains dots: the module came out as
  `package:c_fixture/src/c_fixture_native` and the name as `dart.fix_free`.
  The transform now writes the pair `wasm:import-module` /
  `wasm:import-name`, and `getWasmImportPragma` reads it (the one-string
  form is unchanged for `dart:` and user pragmas, whose item names may
  contain dots — `component.canon.context.get_i32_0`).
- **The `WasmI32` constructor.** `WasmI32` has an unboxed `i32`
  representation, so `preciseThisLocal` in a constructor body is the
  unboxed value, not the struct. The two "read a parameter back from its
  field" loads in `_setupConstructorBodyParametersAndContexts` used it as
  the `struct.get` receiver, producing an invalid core module for any
  non-constant `WasmI32(value)` call (`local.get $preciseThis` where the
  struct reference was needed). They now read `this` — the struct, and
  `preciseThisFor` returns the struct for a constructor (a constructor's
  `this` is the allocated struct, not the unboxed representation its
  instance members use). On top of that, the constructor *allocator* now
  recognizes an unboxed numeric class and returns the value itself — the
  single field the initializer yields, converted the way
  `WasmI32.fromInt`/`WasmF32.fromDouble` do, with no `struct_new` and no
  body call — so a non-constant construction is a usable `WasmI32`
  instead of a struct that traps on the first instance member.

Both are applied by `build_dart_embedder.sh` with the same
apply-or-already-applied check as `-fPIC`; a tree with any other tracked
change, or a patch that neither applies nor reverses cleanly, fails the
build naming the patch. The dart2wasm snapshot in the bundle is built by
the same checkout's `gen_snapshot` (`ninja dart2wasm_product.snapshot`), so
it carries the patch; the platform dill is unchanged by it and comes from
the official SDK.

Two more changes from PR #118's review round 3 live in the same patch. A
half-written import pair (`wasm:import-module` without
`wasm:import-name`, or the reverse) is refused by name at compile time —
an `ArgumentError` naming the pragma present, the one missing and the
procedure — instead of reading as a nameless import and crashing the
compiler later on a null (`pragma_pair_test.sh` in the fixture pins it).
And the constructor allocator's two shape checks are `StateError`s, not
`assert`s: the shipped compiler is `dart2wasm_product.snapshot`, with
asserts stripped, so a future unboxed class of another shape would have
compiled to wrong code silently.

### Upstreaming

The patch is apply-or-fail per SDK tag — every Dart bump rebases it (the
script refuses a tree with any other tracked change) — so these fixes
belong upstream. Send them to dart-lang/sdk: one CL per fix (the import
pair in `ffi_native_transformer.dart` / `util.dart`; the `WasmI32`
constructor and allocator in `code_generator.dart` / `translator.dart` /
`functions.dart`), or one CL with the patch's five files. No upstream
issue covers them as of this writing; the nearest are
dart-lang/sdk#53570 (import pragma parsing, closed) and
dart-lang/sdk#64255 (shared-memory imports, closed). **Open one** against
dart-lang/sdk (`dart2wasm`) and link it here once it exists.

## Building

```
host/toolchain/build_dart_embedder.sh                 # native target, defaults
host/toolchain/build_dart_embedder.sh --target linux-x64 --sdk-root ~/dart-sdk-root \
    --dart-sdk ~/stable-sdk/dart-sdk --depot-tools ~/depot_tools
```

First run: clones depot_tools (`gclient`) and the SDK at the tag, `gclient
sync` (~7 GB: the Fuchsia clang, Debian sysroots, gn, ninja, third_party),
applies the patches, `gn gen`, `ninja` (~1100 units plus the dart2wasm
snapshot; 7-9 min with `-j5` on 4 cores here), then the bundle and the
smoke test. Later runs reuse `--sdk-root` (default
`~/.cache/tina/dart-embedder/dart-<tag>`) and only pay the ninja increment.
`--dart-sdk` is an official SDK at the same version: the bundle's platform
dill comes from it, the snapshot runs on its `dartaotruntime` (the build
checks the two runtimes' banners match), and the smoke compiles against it.
`--skip-sync`, `--skip-build`, `--skip-smoke` exist for iteration; CI uses
none of them. After `gn gen` the script asserts `args.gn` is the
release-mode recipe (`is_release = true`, `is_product = false`,
`dart_runtime_mode = "develop"`): `gn.py` also honours `DART_GN_ARGS` /
`--gn-args`, and a `--mode=product` runtime is the one configuration that
passes `--help` and segfaults on the real compile.

`--with-compiler` then builds the add-on crate from the bundle and runs its
tests — the real dart2wasm through the C ABI, in-process — one test at a
time (`--test-threads=1`): the VM runs inside the test binary, so a crash
takes the runner down with no result line, and libtest prints a test's name
before running it only when it is not multithreaded.

`gclient sync` pulls everything in the SDK's `DEPS` (~7 GB, ~8 min here):
current depot_tools ignores `custom_deps: None` for cipd packages, so the
script does not pretend to trim them.

## Smoke (`smoke_dart_embedder.sh`, run at the end of every build)

1. `dart compile aot-snapshot` of `smoke/hello.dart` under the official SDK.
2. Compile the smoke C++ (the SDK clang++ on both targets, `CC`/`CXX` to
   override) and link with the recipe above; run `greet()` (string returned
   through the API) and `main()` (through `dart:io`'s `print`, i.e. the bin
   natives).
   The embedder sequence is `smoke/embedder.h` (above).
3. Run the bundle's own `dart2wasm_product.snapshot --help` through the
   step-2 executable: usage on stdout, exit 64, exactly like `dartaotruntime`.
4. A REAL compile through the archive: the step-2 executable in main mode
   runs the bundle's `dart2wasm_product.snapshot` on `smoke/hello.dart`
   `--standalone`, with the bundle's `dart2wasm_standalone_platform.dill` as
   `--platform`, to a core module (72 KB). This is the frontend workload a
   `--mode=product` runtime segfaults on while passing `--help`, and the dill
   check (the SDK's web/JS `dart2wasm_platform.dill` fails here — no
   `dart:io`).
5. Link `smoke/dart_aot_embedder_dylib.cc` with `-shared` (Linux) /
   `-dynamiclib` (macOS) and `dlopen` it from `smoke/dylib_host.c`: a VM
   inside a shared object, the PR 3 cdylib link. The library exports only
   `tina_smoke_greet` (a version script / exported-symbols list, as a Rust
   cdylib's does); the smoke asserts no `Dart_*`, `std::__1`/`std::__2` or
   `__cxa_*` symbol leaks, that `DT_NEEDED` names no C++ runtime, and on Linux
   that the GLIBC floor equals the reference runtime's.

`hello.aot` is compiled per run, never shipped: the snapshot must come from
the SDK at the bundle's tag.

## Validation record

linux-x64 (4 cores, 15 GB RAM, this container): `gclient sync` 8 min cold
(7.2 GB), 12 s warm; `gn gen` 1 s; `ninja -j5` 7 min 43 s for the 1127-step
release build of `dartaotruntime_product` (the `--mode=product` build of the
same target took 7 min 7 s — and its runtime segfaulted on the real compile,
see above); bundle 399 Dart + 715 third_party objects, 34 MB unpacked, 20 MB
tar.gz. The locally built `dartaotruntime_product` compiles `hello.dart`
`--standalone` with the official snapshot exactly as the official runtime
does (71 KB module). Smoke: all five steps green — `--help` through the
archive (usage, exit 64), the real compile through the archive (72 KB core
module; the same smoke with the web dill swapped in fails), and the dlopen'd
shared object, whose `NEEDED` is exactly the reference runtime's
(`libdl.so.2 libpthread.so.0 libm.so.6 libc.so.6 ld-linux-x86-64.so.2`,
floor `GLIBC_2.18`). Two independent builds produced byte-identical tarballs
(sha256 `8093c7c4…` for this host's run) — the inner `SHA256SUMS` is the
content identity to pin if a different toolchain host ever differs.

With the dart2wasm patch (PR 2), the same recipe builds 1571 ninja steps in
954 s (`dartaotruntime_product` + `dart2wasm_product.snapshot`) on 4 cores;
the snapshot is 26.7 MB, and a `pkg/dart2wasm` change alone rebuilds it in
~1 min (6 steps: the two platform dills, GEN_KERNEL, GEN_SNAPSHOT, COPY).
The smoke then compiles `hello.dart` `--standalone` through the archive with
the patched snapshot (71 KB core module) — the same smoke the official
snapshot passes, so the patch changes no non-FFI compile.

macos-arm64: not built here (no Mac). The first CI run (PR #112, before the
release-mode fix was in that tree) got through the SDK build (1086 steps,
71 s on 5 cores) and the banner check, and `assemble_bundle.sh` then refused
the bundle on a grep portability bug — `-fPIC`, `-DPRODUCT` and `-DNDEBUG`
were on the objects and the check read `-fvisibility=hidden -O2` (see the
macOS notes). Fixed. The second run (after an 11-minute queue for a runner;
the job before it was cancelled by GitHub after 15 minutes without ever
being acquired by a hosted macOS runner — "capacity constraints") assembled
the bundle with the awk fix (401 Dart + 714 third_party objects) and failed
at the smoke's link: Apple's `-lc++` is `std::__1`, the archives are
`std::__2` (see "Linking it"). The recipe now ships the toolchain's
`libc++.a` and links it the reference way. The third run compiled and
linked but found no SDK headers (`-isysroot=` is not this clang's
spelling; now two arguments); the fourth compiled, linked, and ran the
archive, and failed loading `hello.aot` through `dlsym` with the asm
symbol name (see the macOS notes). The smoke, the crate build and its
tests have still not run green on macOS.

## macOS notes (macos-arm64: written from the linux-x64 path, not built here)

- Native only: an Apple-silicon runner (`macos-latest`), `--arch=arm64`, out
  root `xcodebuild/ProductARM64` (the SDK's `BUILD_ROOT` for macOS).
- Toolchain: `buildtools/mac-arm64/clang` (the DEPS also pulls `mac-x64`
  clang on every Mac; unused, ~2 GB). The macOS SDK path comes from the
  compile line's `-isysroot` (gn's `mac_sdk.gni`, relative to the out dir;
  `toolchain_sysroot` in the MANIFEST, absolute) and the deployment /
  target flags from the same line (`toolchain_target_flags`); the smoke,
  the recipe and the crate compile with the SDK clang against them, and
  link the toolchain's `libc++.a` (shipped, see "Linking it") — never
  Apple's `c++`/`-lc++`, which is the other libc++ ABI.
- Link flags the manifest carries: `-ldl -lpthread -lobjc -framework
  Security -framework CoreFoundation -framework Foundation -framework
  CoreServices` (from `common_embedder_dart_io`), plus whatever
  `-Wl,-U,…` undefined-symbol allowances the reference link uses.
- Object file names are Mach-O; the `nm` symbol checks accept the leading
  underscore and run the two C++ signatures through `c++filt` (Xcode CLT
  ships it); `ar rcs` is Apple's `ar`; the export list is
  `-exported_symbols_list`.
- Snapshots are dlopen'd and their buffers found with `dlsym`, so the
  smoke (and the add-on) look up `kSnapshotDataCSymbol`/`kSnapshotTextCSymbol`
  — on Darwin dlsym prepends the underscore itself, while the symbol table
  (what `nm` prints) carries `_kDartSnapshotData`/`_kDartSnapshotText`, the
  `...AsmSymbol` spelling that is right for ELF. Looking up the asm name
  through dlsym was the fourth macOS run's failure ("hello.aot exports no
  _kDartSnapshotData/_kDartSnapshotText").
- No `grep 'a$\|b$'`: macOS's regex(3) is TRE, which anchors `$` only at
  the end of the whole pattern or before `\)` — inside a `\|` alternation
  every other `$` is a literal, and those branches never match (BSD awk,
  `-E`, or separate patterns are fine). The object-flag extraction that the
  `-fPIC` / `-DPRODUCT` checks read is POSIX awk for that reason.
- No codesigning: an archive is not signed. The ad-hoc signing the SDK's gn
  config applies to executables (`codesigning_identity = "-"`) touches only
  the reference `dartaotruntime_product` binary and the smoke executables;
  signing/notarizing the dylib is PR 4's job.
