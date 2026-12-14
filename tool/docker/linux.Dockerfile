# Builds the tina CLI bundle for the container's platform (linux/arm64 or
# linux/amd64). Driven by ../build_bundle.sh, which sets --platform and extracts
# the resulting build/cli/<os>_<arch>/bundle/. Mirrors the approach used by
# packages/dart_notcurses/tool/docker: the build runs in the image's own
# filesystem (no bind-mount) for reproducibility.
#
# Pinned to the exact stable SDK the release workflow sets up on macOS
# (and DART_EMBEDDER_TAG in .github/workflows/release.yml): every Dart
# artifact in a release must come from one compiler. dart:3.12 compiled the
# v0.10.29 settings-panel segfault; 3.14.0 does not. Bump the three together.
FROM dart:3.14.0

# tina's native build hook (packages/dart_notcurses/hook/build.dart) needs
# clang — native_toolchain_c's CBuilder requires it (gcc alone won't do) — plus
# the dev headers libnotcurses_merged.so links against (-ltinfo -lunistring
# -ldeflate). build-essential provides ar/ld for the link step.
RUN apt-get update && apt-get install -y --no-install-recommends \
        clang build-essential libtinfo-dev libunistring-dev libdeflate-dev pkg-config \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /work

# The whole workspace (apps/, packages/, tool/, data/, pubspec). .dockerignore at
# the repo root keeps build/, .git, .dart_tool out of the context.
COPY . /work

WORKDIR /work/apps/tina_cli

RUN dart pub get \
    # Embed the pubspec version (lib/version.g.dart) before building — see
    # tool/generate_version.dart; /update compares against it.
    && dart tool/generate_version.dart \
    && dart build cli -t bin/tina.dart \
    && mkdir -p /work/build \
    && cp -R build/cli /work/build/cli \
    && find /work/build/cli -type d -name bundle -exec touch {}/.tina-bundle \;
# Bundle now at /work/build/cli/<os>_<arch>/bundle/
