// Starting the Dart VM from the bundle, the way dartaotruntime's main_impl.cc
// does — on the public API plus two bin symbols the archive carries:
// dart::embedder::InitOnce (public, include/dart_embedder_api.h) and
// DartUtils::SetupCoreLibraries (internal; declared here to its dartutils.h
// signature — print does not work without it). The DartEngine_* helpers of
// //runtime/engine are NOT in the bundle on purpose: they compile without
// PRODUCT in a release build and must not be mixed with the PRODUCT VM.
//
// Shared by the smoke's executable and its shared-object form.
#pragma once

#include <dlfcn.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include "include/bin/dart_io_api.h"
#include "include/dart_api.h"
#include "include/dart_embedder_api.h"

namespace dart {
namespace bin {
class DartUtils {
 public:
  static Dart_Handle SetupCoreLibraries(bool is_service_isolate,
                                        bool trace_loading,
                                        bool flag_profile_microtasks,
                                        const DartIoSettings& settings);
};
}  // namespace bin
}  // namespace dart

struct AotSnapshot {
  void* library = nullptr;  // the dlopen'd ELF (never unloaded)
  const uint8_t* data = nullptr;
  const uint8_t* text = nullptr;
};

inline char* smoke_error(const std::string& message) {
  return ::strdup(message.c_str());
}

inline bool smoke_handle_error(Dart_Handle handle, const char* what, char** error) {
  if (!Dart_IsError(handle)) return false;
  *error = smoke_error(std::string(what) + ": " + Dart_GetError(handle));
  return true;
}

// Once per process: dart:io bootstrap + Dart_Initialize.
inline bool engine_start(char** error) {
  if (!dart::embedder::InitOnce(error)) return false;
  // Dart_Initialize refuses to run before the flags are set (the engine passes
  // the same one).
  const char* vm_flags[] = {"--precompilation"};
  *error = Dart_SetVMFlags(1, vm_flags);
  if (*error != nullptr) return false;
  Dart_InitializeParams params;
  std::memset(&params, 0, sizeof(params));
  params.version = DART_INITIALIZE_PARAMS_CURRENT_VERSION;
  char* init_error = Dart_Initialize(&params);
  if (init_error != nullptr) {
    *error = init_error;
    return false;
  }
  return true;
}

// An AOT snapshot is an ELF/Mach-O shared object exporting the two snapshot
// buffers; dlopen + dlsym, as the SDK's engine does. The names go through
// dlsym, so they are the ...CSymbol ones (dart_api.h): on Darwin dlsym adds
// the leading underscore itself, and the object's symbol table carries
// `_kDartSnapshotData` (what `nm` prints; the ...AsmSymbol spelling). On
// ELF the two spellings are the same string.
inline bool snapshot_load(const char* path, AotSnapshot* out, char** error) {
  out->library = ::dlopen(path, RTLD_NOW | RTLD_LOCAL);
  if (out->library == nullptr) {
    *error = smoke_error(std::string("dlopen ") + path + ": " + ::dlerror());
    return false;
  }
  out->data = reinterpret_cast<const uint8_t*>(::dlsym(out->library, kSnapshotDataCSymbol));
  out->text = reinterpret_cast<const uint8_t*>(::dlsym(out->library, kSnapshotTextCSymbol));
  if (out->data == nullptr || out->text == nullptr) {
    *error = smoke_error(std::string(path) + " exports no " + kSnapshotDataAsmSymbol + "/" +
                         kSnapshotTextAsmSymbol + " (dlsym " + kSnapshotDataCSymbol + "/" +
                         kSnapshotTextCSymbol + ")");
    return false;
  }
  return true;
}

// A fresh isolate group on the snapshot, core libraries set up (the native
// resolvers for dart:_builtin, dart:cli and dart:io). Returned NOT entered.
inline Dart_Isolate isolate_start(const AotSnapshot& snapshot, char** error) {
  Dart_IsolateFlags flags;
  Dart_IsolateFlagsInitialize(&flags);
  Dart_Isolate isolate = Dart_CreateIsolateGroup("file:///tina-smoke/app.aot", "main", snapshot.data,
                                                 snapshot.text, &flags, nullptr, nullptr, error);
  if (isolate == nullptr) return nullptr;
  Dart_EnterScope();
  dart::bin::DartIoSettings settings{};
  Dart_Handle result = dart::bin::DartUtils::SetupCoreLibraries(false, false, false, settings);
  if (smoke_handle_error(result, "SetupCoreLibraries", error)) {
    Dart_ExitScope();
    Dart_ShutdownIsolate();
    return nullptr;
  }
  Dart_ExitScope();
  Dart_ExitIsolate();
  return isolate;
}

inline void isolate_shutdown(Dart_Isolate isolate) {
  Dart_EnterIsolate(isolate);
  Dart_ShutdownIsolate();
}

inline bool smoke_string_list(const std::vector<std::string>& values, Dart_Handle* out, char** error) {
  Dart_Handle core = Dart_LookupLibrary(Dart_NewStringFromCString("dart:core"));
  if (smoke_handle_error(core, "dart:core", error)) return false;
  Dart_Handle string_type =
      Dart_GetNonNullableType(core, Dart_NewStringFromCString("String"), 0, nullptr);
  if (smoke_handle_error(string_type, "String type", error)) return false;
  Dart_Handle list =
      Dart_NewListOfTypeFilled(string_type, Dart_NewStringFromCString(""), (intptr_t)values.size());
  if (smoke_handle_error(list, "List<String>", error)) return false;
  for (size_t i = 0; i < values.size(); i++) {
    Dart_Handle element = Dart_NewStringFromCString(values[i].c_str());
    if (smoke_handle_error(element, "argument", error)) return false;
    if (smoke_handle_error(Dart_ListSetAt(list, (intptr_t)i, element), "List set", error)) return false;
  }
  *out = list;
  return true;
}

// Runs main(args) the way main_impl.cc does: the entry closure goes to
// dart:isolate's _startMainIsolate (which schedules it as the isolate's first
// message), then the message loop runs until no port is live (Dart_RunLoop's
// shape). A message ending in an unhandled error is reported and the loop
// continues until the isolate is quiet.
inline bool run_main(Dart_Isolate isolate, const std::vector<std::string>& args, char** error) {
  Dart_EnterIsolate(isolate);
  Dart_EnterScope();
  bool ok = true;
  do {
    Dart_Handle root = Dart_RootLibrary();
    if (smoke_handle_error(root, "root library", error) || Dart_IsNull(root)) {
      *error = smoke_error("the snapshot has no root library");
      ok = false;
      break;
    }
    Dart_Handle main_closure = Dart_GetField(root, Dart_NewStringFromCString("main"));
    if (smoke_handle_error(main_closure, "main", error) || !Dart_IsClosure(main_closure)) {
      *error = smoke_error("the root library has no main()");
      ok = false;
      break;
    }
    Dart_Handle arguments;
    if (!smoke_string_list(args, &arguments, error)) {
      ok = false;
      break;
    }
    Dart_Handle isolate_library = Dart_LookupLibrary(Dart_NewStringFromCString("dart:isolate"));
    if (smoke_handle_error(isolate_library, "dart:isolate", error)) {
      ok = false;
      break;
    }
    Dart_Handle start_args[2];
    start_args[0] = main_closure;
    start_args[1] = arguments;
    Dart_Handle started = Dart_Invoke(isolate_library, Dart_NewStringFromCString("_startMainIsolate"), 2,
                                       start_args);
    if (smoke_handle_error(started, "_startMainIsolate", error)) ok = false;
  } while (false);
  Dart_ExitScope();
  Dart_ExitIsolate();
  if (!ok) return false;
  for (long messages = 0; messages < 10000000; messages++) {
    Dart_EnterIsolate(isolate);
    Dart_EnterScope();
    const bool live = Dart_HasLivePorts();
    if (live) {
      Dart_Handle result = Dart_HandleMessage();
      if (Dart_IsError(result)) {
        std::fprintf(stderr, "smoke: message ended in an error: %s\n", Dart_GetError(result));
      }
    }
    Dart_ExitScope();
    Dart_ExitIsolate();
    if (!live) return true;
  }
  *error = smoke_error("the isolate still has live ports (a hang)");
  return false;
}

// greet(name) -> String, from the root library.
inline bool greet(Dart_Isolate isolate, const char* name, std::string* out, char** error) {
  Dart_EnterIsolate(isolate);
  Dart_EnterScope();
  bool ok = true;
  do {
    Dart_Handle argument = Dart_NewStringFromCString(name);
    Dart_Handle greeting =
        Dart_Invoke(Dart_RootLibrary(), Dart_NewStringFromCString("greet"), 1, &argument);
    if (smoke_handle_error(greeting, "greet()", error)) {
      ok = false;
      break;
    }
    const char* text = nullptr;
    Dart_Handle as_string = Dart_StringToCString(greeting, &text);
    if (smoke_handle_error(as_string, "greet() result", error)) {
      ok = false;
      break;
    }
    *out = text;
  } while (false);
  Dart_ExitScope();
  Dart_ExitIsolate();
  return ok;
}
