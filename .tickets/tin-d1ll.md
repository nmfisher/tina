---
id: tin-d1ll
status: open
deps: []
links: [pr2-dart2wasm-ffi]
created: 2026-12-16T00:00:00Z
type: bug
priority: 1
assignee: tina
tags: [dart-embedder, ci, release, release-blocker]
---
# The ffi1 bundle is fine; the fixture job looked for the platform dill at a path it never had

Release-blocking: `dart-embedder-3.14.0-ffi1` was never published (run
49821120951: build SUCCESS on both targets, fixture FAILED, publish
SKIPPED), so v0.10.33's `build wasm runner (linux-x64)` 404'd on the ffi1
tarball (run 49828954973).

Branch `asb/ffi1-dill-fix` from `origin/main` `ea6b18ee`. Nothing pushed.

## Context

The fixture job failed with

    platform dill not found: /home/runner/work/tina/tina/bundle-artifact/
    libtina_dart_compiler-deps-3.14.0-ffi1-linux-x64/dart2wasm_standalone_platform.dill
    (set PLATFORM_DILL)

## Diagnosis (from the artifacts of run 49821120951, not from the scripts)

Both deps artifacts were downloaded through the artifact API (sidecars
verify: `sha256sum -c` OK on all four files). `tar -tzf`, the `.snapshot`
and `.dill` entries of each:

    libtina_dart_compiler-deps-3.14.0-ffi1-linux-x64.tar.gz
      26695848  .../libtina_dart_compiler-deps-3.14.0-ffi1-linux-x64/dart2wasm/dart2wasm_product.snapshot
       7791512  .../libtina_dart_compiler-deps-3.14.0-ffi1-linux-x64/dart2wasm/dart2wasm_standalone_platform.dill
    libtina_dart_compiler-deps-3.14.0-ffi1-macos-arm64.tar.gz
      29047568  .../libtina_dart_compiler-deps-3.14.0-ffi1-macos-arm64/dart2wasm/dart2wasm_product.snapshot
       7791512  .../libtina_dart_compiler-deps-3.14.0-ffi1-macos-arm64/dart2wasm/dart2wasm_standalone_platform.dill

Both tarballs contain BOTH files, both under `<bundle>/dart2wasm/`. So of
the brief's three candidates: not a dropped file, not another name — it is
the first, except that the tarball is not the one that is wrong:

- `dart2wasm/` is the bundle's documented layout since #110 (`97619fa0`):
  `assemble_bundle.sh` writes it and its header lists it;
  `tina_dart_compiler/src/lib.rs` `include_bytes!`s both files from
  `<bundle>/dart2wasm/`; `smoke_dart_embedder.sh` and
  `dart_embedder/README.md` use it; the PR 2 ticket's local env spelled it
  `PLATFORM_DILL=<bundle>/dart2wasm/dart2wasm_standalone_platform.dill`.
- The fixture job's env came in with #118 (`7500fac6`) and spelled both
  paths out itself: `DART2WASM_SNAPSHOT: .../dart2wasm/dart2wasm_product.snapshot`
  (right) and `PLATFORM_DILL: .../dart2wasm_standalone_platform.dill`
  (the bundle's root — a typo of mine). The job had never run before this
  push: on the PR its `env:` block was invalid (review round 3, B1), so
  main's run was its first, and the first place the typo could show.

Wrong place: the workflow's `PLATFORM_DILL`. Packaging is correct and
unchanged.

## Fix (one definition, checked where the bundle is built)

- `.github/workflows/dart-embedder.yml`
  - workflow `env`: `BUNDLE_DART2WASM_SNAPSHOT: dart2wasm/dart2wasm_product.snapshot`
    and `BUNDLE_PLATFORM_DILL: dart2wasm/dart2wasm_standalone_platform.dill`
    — the layout, defined once.
  - build job, after the recipe and before the upload: `check_bundle_layout.sh`
    on the tarball, per target, against those two paths. A bundle without
    either file at either path fails in the build job, before the ~15-minute
    runners of the fixture job are spent.
  - fixture job: the job-level `DART2WASM_SNAPSHOT` / `PLATFORM_DILL` are
    gone; a step after the unpack makes the two paths absolute from the same
    two definitions and the bundle's name (`$GITHUB_ENV`). A job-level env
    cannot read the `env` context (B1), which is why they used to be spelled
    out a second time. The tag expression is no longer repeated either.
- `host/toolchain/dart_embedder/check_bundle_layout.sh` (new): lists the
  tarball, requires everything under the one top-level directory, and
  `MANIFEST.txt`, `SHA256SUMS`, both archives, the snapshot and the dill at
  the given (default: the recipe's) paths. On failure it lists what is
  missing and where the `.snapshot` / `.dill` entries actually are. Exit 0 /
  1 / 2 (layout wrong / no tarball).
- `host/toolchain/build_dart_embedder.sh`: runs the same check with its
  defaults right after the tarball is written, before the sidecar — so a
  local build fails the same way.

`actionlint` 1.7.12: clean.

## Verification

`check_bundle_layout.sh`:

| tarball | paths | result |
| --- | --- | --- |
| CI linux-x64 | the workflow's two definitions (read from the YAML) | pass |
| CI macos-arm64 | same | pass |
| CI linux-x64 | recipe defaults | pass |
| CI linux-x64 | the paths run 49821120951 used (dill at the root) | **fail, exit 1**: `lacks .../dart2wasm_standalone_platform.dill`; lists the two real entries under `dart2wasm/` |
| linux-x64 with the dill removed | defaults | **fail, exit 1** |
| no tarball | — | exit 2 |

The recipe locally (`--skip-sync --skip-build --skip-smoke`, against the
built 3.14.0 checkout): patches verified file for file, bundle assembled
(399 Dart + 715 third_party objects), tarball 20M, 25 entries — and the
check passed in the recipe itself. The two dart2wasm digests in its
MANIFEST equal CI's (`ba32c817…` snapshot, `a429c3bc…` dill): the local run
reproduces CI's bundle content. (The tarball digest differs: the archives
embed build paths; the recipe's determinism is per machine.)

The whole fixture job, mirrored locally on the REAL linux-x64 artifact,
with `DART2WASM_SNAPSHOT` / `PLATFORM_DILL` derived from the YAML's two
definitions exactly as the fixed job derives them:

    packaging failure cases        12/12 PASS
    half-written import pragma     PASS (2 refused by name, the pair compiles)
    reverse-ordered sibling case   PASS
    native reference test          3/3
    the pass condition             PASS — native AOT 8/8 against the reference,
                                     wasm 8/8 against the native reference, the
                                     WasmI32 constructor case recorded
    componentizer tests            34 passed
    packaging crate tests          6 passed

(The first mirror pass reported the sibling and pass steps as exit 1 with
`case runner not found` — the mirror builds into a cached target directory
while the scripts look under `<checkout>/host/target/debug`; with the
runner where the scripts look, both pass. Not the bundle.)

## Not verified locally

- The macos-arm64 bundle beyond its listing and the check (no macOS here);
  the path fix is target-independent and the build job runs the check per
  matrix target.
- The real jobs on GitHub: the `$GITHUB_ENV` step and the build-job check
  step ran only under `actionlint` here.

## Result / what unblocks the release

The PR's CI runs the workflow (the recipe, `dart_embedder/**` and the
workflow are in `paths`): build + the new check on both targets, then the
fixture. After the merge, the push to main publishes
`dart-embedder-3.14.0-ffi1`; then release run 49828954973 can be re-run.
