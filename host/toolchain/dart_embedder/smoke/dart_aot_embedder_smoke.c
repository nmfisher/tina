// Links the Dart AOT embedder bundle the way a C embedder does — public
// headers only — and runs a Dart AOT snapshot through the DartEngine_* C API
// the SDK's own samples/embedder uses.
//
//   dart_aot_embedder_smoke <app.aot> [args...]        run main(args), then pump
//                                                     the message loop while the
//                                                     isolate has live ports
//   dart_aot_embedder_smoke --greet <name> <app.aot>   run greet(name), print the
//                                                     returned string, fail unless
//                                                     it contains <name>
//
// Build (what smoke_dart_embedder.sh does; C by cc, linked by c++ because the
// archives are C++):
//   cc -c -I<bundle> dart_aot_embedder_smoke.c
//   c++ -o smoke dart_aot_embedder_smoke.o \
//       <bundle>/lib/libdart_aot_embedder.a <bundle>/lib/libdart_aot_embedder_third_party.a \
//       [<bundle>/lib/libc++.a on Linux] <consumer_link_flags from the bundle's MANIFEST.txt>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "include/dart_engine.h"  // pulls in include/dart_api.h

static void fail(const char* what, const char* error) {
  fprintf(stderr, "smoke: %s: %s\n", what, error ? error : "?");
  exit(1);
}

static void check(Dart_Handle handle, const char* what) {
  if (Dart_IsError(handle)) fail(what, Dart_GetError(handle));
}

static Dart_Handle string_list(int n, char** values) {
  Dart_Handle core = Dart_LookupLibrary(Dart_NewStringFromCString("dart:core"));
  check(core, "dart:core");
  Dart_Handle string_type = Dart_GetNonNullableType(
      core, Dart_NewStringFromCString("String"), 0, NULL);
  check(string_type, "String type");
  Dart_Handle list =
      Dart_NewListOfTypeFilled(string_type, Dart_NewStringFromCString(""), (intptr_t)n);
  check(list, "List<String>");
  for (int i = 0; i < n; i++) {
    Dart_Handle element = Dart_NewStringFromCString(values[i]);
    check(Dart_ListSetAt(list, (intptr_t)i, element), "List<String> element");
  }
  return list;
}

int main(int argc, char** argv) {
  int greet_mode = 0;
  const char* name = NULL;
  int argi = 1;
  if (argc > 3 && strcmp(argv[1], "--greet") == 0) {
    greet_mode = 1;
    name = argv[2];
    argi = 3;
  }
  if (argc <= argi) {
    fprintf(stderr, "usage: %s [--greet <name>] <app.aot> [args...]\n", argv[0]);
    return 2;
  }
  const char* snapshot_path = argv[argi++];

  char* error = NULL;
  if (!DartEngine_Init(&error)) fail("DartEngine_Init", error);
  DartEngine_SnapshotData snapshot =
      DartEngine_AotSnapshotFromFile(snapshot_path, &error);
  if (error != NULL) fail("loading the AOT snapshot", error);
  Dart_Isolate isolate = DartEngine_CreateIsolate(snapshot, &error);
  if (error != NULL || isolate == NULL) fail("creating the isolate", error);

  DartEngine_AcquireIsolate(isolate);
  Dart_EnterScope();
  Dart_Handle root = Dart_RootLibrary();
  check(root, "root library");
  if (Dart_IsNull(root)) fail("root library", "the snapshot has none");

  if (greet_mode) {
    Dart_Handle argument = Dart_NewStringFromCString(name);
    Dart_Handle greeting =
        Dart_Invoke(root, Dart_NewStringFromCString("greet"), 1, &argument);
    check(greeting, "greet()");
    const char* text = NULL;
    check(Dart_StringToCString(greeting, &text), "greet() result as a string");
    printf("%s\n", text);
    int ok = strstr(text, name) != NULL;
    Dart_ExitScope();
    DartEngine_ReleaseIsolate();
    DartEngine_Shutdown();
    if (!ok) {
      fprintf(stderr, "smoke: greeting '%s' does not contain '%s'\n", text, name);
      return 1;
    }
    return 0;
  }

  // Run main the way dartaotruntime's main_impl.cc does: fetch the entry
  // point as a closure and hand it to dart:isolate's _startMainIsolate (which
  // installs the zone/exception handling), then pump the message loop while
  // the isolate has live ports, the way Dart_RunLoop does. Dart_Invoke on the
  // library works only for functions kept as entry points (@pragma
  // 'vm:entry-point'), which a program's main need not be — dart2wasm's is not.
  Dart_Handle main_closure = Dart_GetField(root, Dart_NewStringFromCString("main"));
  check(main_closure, "main");
  if (!Dart_IsClosure(main_closure)) fail("main", "the root library's main is not a function");
  Dart_Handle isolate_library = Dart_LookupLibrary(Dart_NewStringFromCString("dart:isolate"));
  check(isolate_library, "dart:isolate");
  Dart_Handle start_args[2];
  start_args[0] = main_closure;
  start_args[1] = string_list(argc - argi, argv + argi);
  Dart_Handle result = Dart_Invoke(isolate_library, Dart_NewStringFromCString("_startMainIsolate"),
                                   2, start_args);
  check(result, "_startMainIsolate");
  for (int i = 0; i < 1000000 && Dart_HasLivePorts(); i++) {
    Dart_ExitScope();
    DartEngine_ReleaseIsolate();
    DartEngine_HandleMessage(isolate);
    DartEngine_AcquireIsolate(isolate);
    Dart_EnterScope();
  }
  Dart_ExitScope();
  DartEngine_ReleaseIsolate();
  DartEngine_Shutdown();
  return 0;
}
