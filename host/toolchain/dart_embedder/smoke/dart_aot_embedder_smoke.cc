// Links the Dart AOT embedder bundle the way a C++ embedder does — public
// headers plus the two bin symbols every embedder of the standalone runtime
// needs (see embedder.h) — and runs a Dart AOT snapshot through the VM.
//
//   dart_aot_embedder_smoke --greet <name> <app.aot>   run greet(name), print the
//                                                     returned string, fail unless
//                                                     it contains <name>
//   dart_aot_embedder_smoke <app.aot> [args...]        run main(args) on the
//                                                     message loop
//
// Build (what smoke_dart_embedder.sh does; the SDK clang++ against the SDK
// sysroot on Linux, the system c++ on macOS; the archives are C++):
//   c++ -I<bundle> -o smoke dart_aot_embedder_smoke.cc \
//       <bundle>/lib/libdart_aot_embedder.a <bundle>/lib/libdart_aot_embedder_third_party.a \
//       [<bundle>/lib/libc++.a <bundle>/lib/libunwind.a on Linux] <consumer_link_flags from MANIFEST.txt>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "embedder.h"

static void fail(const char* what, const char* error) {
  std::fprintf(stderr, "smoke: %s: %s\n", what, error ? error : "?");
  std::exit(1);
}

int main(int argc, char** argv) {
  int greet_mode = 0;
  const char* name = nullptr;
  int argi = 1;
  if (argc > 3 && std::strcmp(argv[1], "--greet") == 0) {
    greet_mode = 1;
    name = argv[2];
    argi = 3;
  }
  if (argc <= argi) {
    std::fprintf(stderr, "usage: %s [--greet <name>] <app.aot> [args...]\n", argv[0]);
    return 2;
  }
  const char* snapshot_path = argv[argi++];

  char* error = nullptr;
  if (!engine_start(&error)) fail("starting the Dart VM", error);
  AotSnapshot snapshot;
  if (!snapshot_load(snapshot_path, &snapshot, &error)) fail("loading the AOT snapshot", error);
  Dart_Isolate isolate = isolate_start(snapshot, &error);
  if (isolate == nullptr) fail("starting the isolate", error);

  int status = 0;
  if (greet_mode) {
    std::string greeting;
    if (!greet(isolate, name, &greeting, &error)) fail("greet()", error);
    std::printf("%s\n", greeting.c_str());
    if (greeting.find(name) == std::string::npos) {
      std::fprintf(stderr, "smoke: greeting '%s' does not contain '%s'\n", greeting.c_str(), name);
      status = 1;
    }
  } else {
    std::vector<std::string> args;
    for (int i = argi; i < argc; i++) args.push_back(argv[i]);
    if (!run_main(isolate, args, &error)) fail("main()", error);
  }
  isolate_shutdown(isolate);
  return status;
}
