// The Dart AOT embedder bundle linked into a SHARED object — PR 3's cdylib is
// exactly this link, so the smoke proves the archive's objects accept
// -shared / -dynamiclib and that a dlopen'd copy of the VM runs a snapshot.
//
// Build (what smoke_dart_embedder.sh does; C by cc -fPIC, linked by c++
// because the archives are C++):
//   linux:   c++ -shared -fPIC -o libsmoke.so dart_aot_embedder_dylib.o <bundle>/lib/*.a <flags>
//   macOS:   c++ -dynamiclib -o libsmoke.dylib dart_aot_embedder_dylib.o <bundle>/lib/*.a <flags>
// then dylib_host.c dlopens it and calls tina_smoke_greet.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "include/dart_engine.h"

#if defined(__GNUC__)
#define TINA_SMOKE_EXPORT __attribute__((visibility("default")))
#else
#define TINA_SMOKE_EXPORT
#endif

// Runs greet(name) from the AOT snapshot at snapshot_path on a freshly
// initialized engine. Prints the greeting. Returns 0 when the greeting
// contains name, 1 otherwise, 2 when the VM reports an error.
TINA_SMOKE_EXPORT int tina_smoke_greet(const char* snapshot_path, const char* name) {
  char* error = NULL;
  if (!DartEngine_Init(&error)) {
    fprintf(stderr, "smoke-dylib: DartEngine_Init: %s\n", error ? error : "?");
    return 2;
  }
  DartEngine_SnapshotData snapshot =
      DartEngine_AotSnapshotFromFile(snapshot_path, &error);
  if (error != NULL) {
    fprintf(stderr, "smoke-dylib: loading %s: %s\n", snapshot_path, error);
    return 2;
  }
  Dart_Isolate isolate = DartEngine_CreateIsolate(snapshot, &error);
  if (error != NULL || isolate == NULL) {
    fprintf(stderr, "smoke-dylib: creating the isolate: %s\n", error ? error : "?");
    return 2;
  }
  DartEngine_AcquireIsolate(isolate);
  Dart_EnterScope();
  Dart_Handle root = Dart_RootLibrary();
  Dart_Handle argument = Dart_NewStringFromCString(name);
  Dart_Handle greeting =
      Dart_Invoke(root, Dart_NewStringFromCString("greet"), 1, &argument);
  if (Dart_IsError(greeting)) {
    fprintf(stderr, "smoke-dylib: greet(): %s\n", Dart_GetError(greeting));
    Dart_ExitScope();
    DartEngine_ReleaseIsolate();
    DartEngine_Shutdown();
    return 2;
  }
  const char* text = NULL;
  Dart_Handle as_string = Dart_StringToCString(greeting, &text);
  if (Dart_IsError(as_string)) {
    fprintf(stderr, "smoke-dylib: greet() result: %s\n", Dart_GetError(as_string));
    Dart_ExitScope();
    DartEngine_ReleaseIsolate();
    DartEngine_Shutdown();
    return 2;
  }
  int ok = strstr(text, name) != NULL;
  printf("%s\n", text);
  Dart_ExitScope();
  DartEngine_ReleaseIsolate();
  DartEngine_Shutdown();
  return ok ? 0 : 1;
}
