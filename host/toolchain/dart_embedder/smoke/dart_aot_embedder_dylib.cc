// The Dart AOT embedder bundle linked into a SHARED object — PR 3's cdylib is
// exactly this link, so the smoke proves the archive's objects accept
// -shared / -dynamiclib and that a dlopen'd copy of the VM runs a snapshot.
//
// Build (what smoke_dart_embedder.sh does; see dart_aot_embedder_smoke.cc):
//   linux:   c++ -shared -fPIC -o libsmoke.so dart_aot_embedder_dylib.o <bundle>/lib/*.a <flags>
//   macOS:   c++ -dynamiclib -o libsmoke.dylib dart_aot_embedder_dylib.o <bundle>/lib/*.a <flags>
// then dylib_host.c dlopens it and calls tina_smoke_greet.
#include <cstdio>
#include <string>

#include "embedder.h"

#if defined(__GNUC__)
#define TINA_SMOKE_EXPORT __attribute__((visibility("default")))
#else
#define TINA_SMOKE_EXPORT
#endif

namespace {
// One engine per process, started on the first call; each call is its own
// isolate (the smoke host calls once).
bool engine_started = false;
}

// Runs greet(name) from the AOT snapshot at snapshot_path on a freshly
// initialized engine. Prints the greeting. Returns 0 when the greeting
// contains name, 1 otherwise, 2 when the VM reports an error.
extern "C" TINA_SMOKE_EXPORT int tina_smoke_greet(const char* snapshot_path, const char* name) {
  char* error = nullptr;
  if (!engine_started) {
    if (!engine_start(&error)) {
      std::fprintf(stderr, "smoke-dylib: starting the Dart VM: %s\n", error ? error : "?");
      return 2;
    }
    engine_started = true;
  }
  AotSnapshot snapshot;
  if (!snapshot_load(snapshot_path, &snapshot, &error)) {
    std::fprintf(stderr, "smoke-dylib: %s\n", error);
    return 2;
  }
  Dart_Isolate isolate = isolate_start(snapshot, &error);
  if (isolate == nullptr) {
    std::fprintf(stderr, "smoke-dylib: starting the isolate: %s\n", error ? error : "?");
    return 2;
  }
  std::string greeting;
  const bool ok = greet(isolate, name, &greeting, &error);
  if (!ok) {
    std::fprintf(stderr, "smoke-dylib: %s\n", error);
    isolate_shutdown(isolate);
    return 2;
  }
  std::printf("%s\n", greeting.c_str());
  isolate_shutdown(isolate);
  return greeting.find(name) == std::string::npos ? 1 : 0;
}
