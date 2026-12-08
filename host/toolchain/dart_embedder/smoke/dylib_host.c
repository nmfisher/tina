// dlopen host for dart_aot_embedder_dylib: the shared object carries its own
// Dart VM, so this process has no Dart code at all — it only loads and calls.
//
//   dylib_host <libsmoke.so|libsmoke.dylib> <app.aot> <name>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>

typedef int (*greet_fn)(const char* snapshot_path, const char* name);

int main(int argc, char** argv) {
  if (argc != 4) {
    fprintf(stderr, "usage: %s <libsmoke> <app.aot> <name>\n", argv[0]);
    return 2;
  }
  void* library = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
  if (library == NULL) {
    fprintf(stderr, "dylib_host: dlopen %s: %s\n", argv[1], dlerror());
    return 2;
  }
  greet_fn greet = (greet_fn)dlsym(library, "tina_smoke_greet");
  if (greet == NULL) {
    fprintf(stderr, "dylib_host: tina_smoke_greet missing: %s\n", dlerror());
    return 2;
  }
  return greet(argv[2], argv[3]);
}
