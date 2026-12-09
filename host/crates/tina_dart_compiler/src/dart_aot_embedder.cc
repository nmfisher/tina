// dart2wasm on the Dart AOT runtime, behind a two-function C ABI. See
// dart_aot_embedder.h for the contract and the flag set. Everything that can
// go wrong returns a code plus a malloc'd diagnostic; nothing here lets the
// Dart program end the process.
//
// The VM is started the way dartaotruntime's main_impl.cc starts it, on the
// public API plus two bin symbols the PR 2 archive carries:
// dart::embedder::InitOnce (public header) and DartUtils::SetupCoreLibraries
// (internal — declared below to its dartutils.h signature; print does not work
// without it). The DartEngine_* helpers of //runtime/engine are deliberately
// not in the archive: they compile without PRODUCT in a release build and must
// not be mixed with the PRODUCT VM.
#include "dart_aot_embedder.h"

#include <dlfcn.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

#include "include/bin/dart_io_api.h"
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

namespace {

// ---------------------------------------------------------------------------
// The embedded inputs (set once by the Rust half; the pointers are statics
// there and stay valid for the process).
const uint8_t* g_snapshot = nullptr;
size_t g_snapshot_size = 0;
const uint8_t* g_platform_dill = nullptr;
size_t g_platform_dill_size = 0;

// ---------------------------------------------------------------------------
// The engine: initialized once per process (the Dart VM cannot be
// re-initialized after Dart_Cleanup, so the add-on keeps it for the life of
// the process; the isolated child runs one compile and exits).
std::once_flag g_engine_once;
bool g_engine_ready = false;
std::string g_engine_error;
// The dlopen'd dart2wasm snapshot: an ELF/Mach-O shared object exporting the
// two buffers (never unloaded).
void* g_snapshot_library = nullptr;
const uint8_t* g_snapshot_data = nullptr;
const uint8_t* g_snapshot_text = nullptr;

std::string errno_text(const char* what) { return std::string(what) + ": " + std::strerror(errno); }

bool write_file(const std::string& path, const uint8_t* data, size_t size, std::string* error) {
  FILE* file = std::fopen(path.c_str(), "wb");
  if (file == nullptr) {
    *error = errno_text(("opening " + path).c_str());
    return false;
  }
  const size_t written = std::fwrite(data, 1, size, file);
  const int closed = std::fclose(file);
  if (written != size || closed != 0) {
    *error = "writing " + path + " failed";
    return false;
  }
  return true;
}

// Writes `data` to `path` unless the file already holds exactly it (the dill
// is 8 MB and a work dir is reused across builds).
bool write_file_if_different(const std::string& path,
                             const uint8_t* data,
                             size_t size,
                             std::string* error) {
  FILE* file = std::fopen(path.c_str(), "rb");
  if (file != nullptr) {
    bool same = true;
    uint8_t buffer[65536];
    size_t offset = 0;
    while (same) {
      const size_t got = std::fread(buffer, 1, sizeof(buffer), file);
      if (got == 0) break;
      if (offset + got > size || std::memcmp(buffer, data + offset, got) != 0) same = false;
      offset += got;
    }
    same = same && offset == size && std::fgetc(file) == EOF;
    std::fclose(file);
    if (same) return true;
  }
  return write_file(path, data, size, error);
}

bool ensure_directory(const std::string& path, std::string* error) {
  if (::mkdir(path.c_str(), 0755) == 0 || errno == EEXIST) return true;
  *error = errno_text(("creating " + path).c_str());
  return false;
}

bool file_is_nonempty(const std::string& path) {
  struct stat status;
  return ::stat(path.c_str(), &status) == 0 && S_ISREG(status.st_mode) && status.st_size > 0;
}

void ensure_engine() {
  std::call_once(g_engine_once, [] {
    if (g_snapshot == nullptr || g_snapshot_size == 0 || g_platform_dill == nullptr) {
      g_engine_error = "tina_dart_configure was not called with the snapshot and platform dill";
      return;
    }
    char* error = nullptr;
    if (!dart::embedder::InitOnce(&error)) {
      g_engine_error = std::string("dart::embedder::InitOnce: ") + (error ? error : "?");
      std::free(error);
      return;
    }
    // Dart_Initialize refuses to run before the flags are set (the SDK's
    // engine passes the same one on a precompiled runtime).
    const char* vm_flags[] = {"--precompilation"};
    error = Dart_SetVMFlags(1, vm_flags);
    if (error != nullptr) {
      g_engine_error = std::string("Dart_SetVMFlags: ") + error;
      std::free(error);
      return;
    }
    Dart_InitializeParams params;
    std::memset(&params, 0, sizeof(params));
    params.version = DART_INITIALIZE_PARAMS_CURRENT_VERSION;
    error = Dart_Initialize(&params);
    if (error != nullptr) {
      g_engine_error = std::string("Dart_Initialize: ") + error;
      std::free(error);
      return;
    }
    // The snapshot is embedded; the loaders take a FILE (dlopen), so the
    // bytes are materialized once into a private temp dir and unlinked right
    // after the mapping — the dlopen'd ELF stays valid unlinked.
    const char* tmp = std::getenv("TMPDIR");
    std::string dir_template = std::string(tmp && *tmp ? tmp : "/tmp") + "/tina-dart-compiler-XXXXXX";
    if (::mkdtemp(dir_template.data()) == nullptr) {
      g_engine_error = errno_text("mkdtemp for the dart2wasm snapshot");
      return;
    }
    const std::string path = dir_template + "/dart2wasm_product.snapshot";
    if (!write_file(path, g_snapshot, g_snapshot_size, &g_engine_error)) {
      ::rmdir(dir_template.c_str());
      return;
    }
    g_snapshot_library = ::dlopen(path.c_str(), RTLD_NOW | RTLD_LOCAL);
    ::unlink(path.c_str());
    ::rmdir(dir_template.c_str());
    if (g_snapshot_library == nullptr) {
      g_engine_error = std::string("dlopen of the dart2wasm snapshot: ") + ::dlerror();
      return;
    }
    // dlsym takes the ...CSymbol names (dart_api.h): on Darwin it adds the
    // leading underscore itself, and the snapshot's symbol table carries
    // `_kDartSnapshotData` (the ...AsmSymbol spelling, what `nm` prints).
    // On ELF the two spellings are the same string.
    g_snapshot_data =
        reinterpret_cast<const uint8_t*>(::dlsym(g_snapshot_library, kSnapshotDataCSymbol));
    g_snapshot_text =
        reinterpret_cast<const uint8_t*>(::dlsym(g_snapshot_library, kSnapshotTextCSymbol));
    if (g_snapshot_data == nullptr || g_snapshot_text == nullptr) {
      g_engine_error = std::string("the dart2wasm snapshot exports no ") + kSnapshotDataAsmSymbol +
                       "/" + kSnapshotTextAsmSymbol + " (dlsym " + kSnapshotDataCSymbol + "/" +
                       kSnapshotTextCSymbol + ")";
      return;
    }
    g_engine_ready = true;
  });
}

// ---------------------------------------------------------------------------
// exit() interception. dart2wasm ends failures two ways: `exitCode = <n>`
// (dart:io's Process_SetExitCode native, non-terminating — the process exit
// code once main returns) and `exit(<n>)` (Process_Exit: the standalone
// runtime calls ::exit() right there, which would take the caller down with
// it). The SDK's own switch for the latter is _EmbedderConfig._mayExit=false
// (dart:io then throws UnsupportedError, losing the code); this goes one
// level lower — the dart:io native resolver, a public embedder API — so the
// code is captured: both natives are replaced with recorders and exit()
// throws a marked exception instead of exiting. The names are asserted to
// exist in THIS runtime before the override is installed, so an SDK that
// renames them fails the setup loudly instead of silently letting exit()
// kill the process.
// Per thread: a compile runs entirely on the thread that called it (the
// isolate is created, pumped and shut down there), and the natives recording
// these run on that isolate's thread — so concurrent compiles on other
// threads never see each other's exit.
thread_local int64_t g_exit_code = 0;
thread_local bool g_exit_called = false;
const char kExitMarker[] = "tina_dart_compiler: Dart called exit(";

// The exit code dart:io hands Process_Exit / Process_SetExitCode, or -1
// when the argument is not an integer (which dart:io never does).
int64_t native_exit_code(Dart_NativeArguments args) {
  int64_t code = 0;
  if (Dart_IsError(Dart_GetNativeIntegerArgument(args, 0, &code))) return -1;
  return code;
}

void record_exit_code(Dart_NativeArguments args) { g_exit_code = native_exit_code(args); }

void record_get_exit_code(Dart_NativeArguments args) { Dart_SetIntegerReturnValue(args, g_exit_code); }

void intercept_exit(Dart_NativeArguments args) {
  const int64_t code = native_exit_code(args);
  g_exit_code = code;
  g_exit_called = true;
  char message[sizeof(kExitMarker) + 24];
  std::snprintf(message, sizeof(message), "%s%lld)", kExitMarker, static_cast<long long>(code));
  // Throws out of the Dart frame that called exit(): the exception surfaces
  // wherever that frame's zone sends unhandled errors, never as a process
  // exit. Does not return.
  Dart_ThrowException(Dart_NewStringFromCString(message));
}

bool native_name_is(Dart_Handle name, const char* expected) {
  const char* text = nullptr;
  if (Dart_IsError(name)) return false;
  Dart_Handle result = Dart_StringToCString(name, &text);
  return !Dart_IsError(result) && text != nullptr && std::strcmp(text, expected) == 0;
}

Dart_NativeFunction intercepting_lookup(Dart_Handle name, int argument_count, bool* auto_setup_scope) {
  if (native_name_is(name, "Process_Exit")) return &intercept_exit;
  if (native_name_is(name, "Process_SetExitCode")) return &record_exit_code;
  if (native_name_is(name, "Process_GetExitCode")) return &record_get_exit_code;
  return dart::bin::LookupIONative(name, argument_count, auto_setup_scope);
}

const uint8_t* intercepting_symbol(Dart_NativeFunction nf) {
  if (nf == &intercept_exit) return reinterpret_cast<const uint8_t*>("Process_Exit");
  if (nf == &record_exit_code) return reinterpret_cast<const uint8_t*>("Process_SetExitCode");
  if (nf == &record_get_exit_code) return reinterpret_cast<const uint8_t*>("Process_GetExitCode");
  return dart::bin::LookupIONativeSymbol(nf);
}

// Installs the override on dart:io for the current isolate (after
// SetupCoreLibraries registered the runtime's own io resolver; the public
// Dart_SetNativeResolver replaces it, delegating everything but the three
// natives back).
bool intercept_io_exit(std::string* error) {
  Dart_Handle io_library = Dart_LookupLibrary(Dart_NewStringFromCString("dart:io"));
  if (Dart_IsError(io_library) || Dart_IsNull(io_library)) {
    *error = "dart:io not found in the snapshot";
    return false;
  }
  // The names (with their arities — the lookup matches both) must resolve
  // in this runtime before being intercepted.
  const struct {
    const char* name;
    int arity;
  } intercepted[] = {
      {"Process_Exit", 1},
      {"Process_SetExitCode", 1},
      {"Process_GetExitCode", 0},
  };
  for (const auto& native : intercepted) {
    bool auto_setup_scope = true;
    if (dart::bin::LookupIONative(Dart_NewStringFromCString(native.name), native.arity, &auto_setup_scope) == nullptr) {
      *error = std::string("this Dart runtime has no dart:io native named ") + native.name +
               " — the exit() interception would be void; refusing to run";
      return false;
    }
  }
  Dart_Handle result = Dart_SetNativeResolver(io_library, &intercepting_lookup, &intercepting_symbol);
  if (Dart_IsError(result)) {
    *error = std::string("installing the dart:io native resolver: ") + Dart_GetError(result);
    return false;
  }
  return true;
}

// ---------------------------------------------------------------------------
// Argument marshalling (the samples' shape: a List<String> of dart:core's
// String type).
bool error_text(Dart_Handle handle, std::string* error) {
  if (!Dart_IsError(handle)) return false;
  *error = Dart_GetError(handle);
  return true;
}

bool string_list(const std::vector<std::string>& values, Dart_Handle* out, std::string* error) {
  Dart_Handle core = Dart_LookupLibrary(Dart_NewStringFromCString("dart:core"));
  if (error_text(core, error)) return false;
  Dart_Handle string_type = Dart_GetNonNullableType(core, Dart_NewStringFromCString("String"), 0, nullptr);
  if (error_text(string_type, error)) return false;
  Dart_Handle list = Dart_NewListOfTypeFilled(string_type, Dart_NewStringFromCString(""), static_cast<intptr_t>(values.size()));
  if (error_text(list, error)) return false;
  for (size_t i = 0; i < values.size(); i++) {
    Dart_Handle element = Dart_NewStringFromCString(values[i].c_str());
    if (error_text(element, error)) return false;
    if (error_text(Dart_ListSetAt(list, static_cast<intptr_t>(i), element), error)) return false;
  }
  *out = list;
  return true;
}

std::string parent_directory(const std::string& path) {
  const size_t slash = path.find_last_of('/');
  return slash == std::string::npos ? std::string(".") : (slash == 0 ? std::string("/") : path.substr(0, slash));
}

// A path for a file:// URI, percent-encoded the way the host encodes its
// package_config file URIs (package_config.rs, percent_encode_uri_path):
// every byte outside the unreserved set (A-Z a-z 0-9 - . _ ~) and '/' is
// %XX. A space or '#' in a work dir would otherwise make a URI the
// frontend parses differently from the path it was built from.
std::string file_uri_path(const std::string& path) {
  static const char* kHex = "0123456789ABCDEF";
  std::string out;
  out.reserve(path.size());
  for (unsigned char c : path) {
    const bool unreserved = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
                            c == '-' || c == '.' || c == '_' || c == '~' || c == '/';
    if (unreserved) {
      out.push_back(static_cast<char>(c));
    } else {
      out.push_back('%');
      out.push_back(kHex[c >> 4]);
      out.push_back(kHex[c & 15]);
    }
  }
  return out;
}

// A path under work_dir that stays there: no absolute path, no `..`
// segment (the host confines plugin sources already; this is the library's
// own check before it hands the path to Dart).
bool entry_under(const std::string& work_dir, const char* entry, std::string* out, std::string* error) {
  if (entry == nullptr || *entry == '\0' || *entry == '/') {
    *error = "entry_rel_path must be a relative path";
    return false;
  }
  std::string relative(entry);
  size_t start = 0;
  while (start <= relative.size()) {
    const size_t end = relative.find('/', start);
    const std::string segment = relative.substr(start, end == std::string::npos ? std::string::npos : end - start);
    if (segment == "..") {
      *error = "entry_rel_path escapes work_dir";
      return false;
    }
    if (end == std::string::npos) break;
    start = end + 1;
  }
  std::string base(work_dir);
  while (base.size() > 1 && base.back() == '/') base.pop_back();
  *out = base + "/" + relative;
  return true;
}


// Runs dart2wasm's main with exactly [arg_values] on a fresh isolate (the
// engine must be up). [output_wasm_path], when non-null, is the module the
// caller expects: a run that reports success without writing it is a
// failure. Never lets a Dart exit() end the process. The caller renders the
// diagnostic; this is also what the test entry below reaches.
void run_dart2wasm(const char* const* arg_values,
                   int32_t arg_count,
                   const char* output_wasm_path,
                   int32_t* status_out,
                   std::string* diagnostic_out) {
  // A fresh isolate group on the snapshot, core libraries set up (the
  // dart:_builtin / dart:cli / dart:io native resolvers).
  Dart_IsolateFlags flags;
  Dart_IsolateFlagsInitialize(&flags);
  char* dart_error = nullptr;
  Dart_Isolate isolate = Dart_CreateIsolateGroup("file:///tina-dart-compiler/dart2wasm", "dart2wasm",
                                                 g_snapshot_data, g_snapshot_text, &flags, nullptr,
                                                 nullptr, &dart_error);
  if (isolate == nullptr) {
    *status_out = TINA_DART_SETUP_FAILED;
    *diagnostic_out =
        std::string("starting the dart2wasm isolate: ") + (dart_error ? dart_error : "?");
    std::free(dart_error);
    return;
  }
  g_exit_code = 0;
  g_exit_called = false;

  // The new isolate is current. Everything below runs inside it.
  Dart_EnterScope();
  int32_t status = TINA_DART_COMPILE_FAILED;
  std::string error;
  std::string diagnostic;
  do {
    dart::bin::DartIoSettings settings{};
    Dart_Handle setup = dart::bin::DartUtils::SetupCoreLibraries(false, false, false, settings);
    if (error_text(setup, &error)) {
      status = TINA_DART_SETUP_FAILED;
      diagnostic = "SetupCoreLibraries: " + error;
      break;
    }
    if (!intercept_io_exit(&error)) {
      status = TINA_DART_SETUP_FAILED;
      diagnostic = error;
      break;
    }
    Dart_Handle root = Dart_RootLibrary();
    if (error_text(root, &error) || Dart_IsNull(root)) {
      status = TINA_DART_SETUP_FAILED;
      diagnostic = "the dart2wasm snapshot has no root library";
      break;
    }
    Dart_Handle main_closure = Dart_GetField(root, Dart_NewStringFromCString("main"));
    if (error_text(main_closure, &error) || !Dart_IsClosure(main_closure)) {
      status = TINA_DART_SETUP_FAILED;
      diagnostic = "dart2wasm's root library has no main()";
      break;
    }
    std::vector<std::string> args;
    for (int32_t i = 0; i < arg_count; i++) args.push_back(arg_values[i]);
    Dart_Handle arguments;
    if (!string_list(args, &arguments, &error)) {
      status = TINA_DART_SETUP_FAILED;
      diagnostic = error;
      break;
    }
    Dart_Handle isolate_library = Dart_LookupLibrary(Dart_NewStringFromCString("dart:isolate"));
    if (error_text(isolate_library, &error)) {
      status = TINA_DART_SETUP_FAILED;
      diagnostic = error;
      break;
    }
    // The runtime's own start (main_impl.cc): the entry point is scheduled
    // as the isolate's first message, so the real work happens in the pump
    // below; an async main (dart2wasm's is one) runs on the message loop.
    Dart_Handle start_args[2];
    start_args[0] = main_closure;
    start_args[1] = arguments;
    Dart_Handle started = Dart_Invoke(isolate_library, Dart_NewStringFromCString("_startMainIsolate"), 2, start_args);
    if (error_text(started, &error)) {
      status = TINA_DART_SETUP_FAILED;
      diagnostic = error;
      break;
    }
    Dart_ExitScope();
    // dart2wasm's compile is async (file IO on the event loop); the bound is
    // a safety net far above any real message count — the host's child
    // timeout is the primary hang guard.
    const long kMaxMessages = 10000000;
    long messages = 0;
    bool hung = false;
    for (;;) {
      Dart_EnterScope();
      const bool live = Dart_HasLivePorts();
      if (!live || messages >= kMaxMessages) {
        hung = live;
        Dart_ExitScope();
        break;
      }
      // A message that ends in an unhandled error (our exit() marker, or a
      // Dart crash) is reported by the VM on stderr; the loop ends with the
      // isolate's ports.
      Dart_Handle result = Dart_HandleMessage();
      (void)Dart_IsError(result);
      Dart_ExitScope();
      messages++;
      if (g_exit_called) break;
    }
    Dart_EnterScope();
    if (g_exit_called) {
      diagnostic = std::string("dart2wasm called exit(") + std::to_string(g_exit_code) + ")";
    } else if (hung) {
      diagnostic = "dart2wasm's isolate still has live ports after " + std::to_string(messages) +
                   " messages (a hang)";
    } else if (g_exit_code != 0) {
      diagnostic = "dart2wasm exited with code " + std::to_string(g_exit_code);
    } else if (output_wasm_path != nullptr && !file_is_nonempty(output_wasm_path)) {
      diagnostic = std::string("dart2wasm reported success but wrote no module to ") + output_wasm_path;
    } else {
      status = TINA_DART_OK;
    }
  } while (false);
  Dart_ExitScope();
  // Shut this isolate down (the VM stays initialized for the next compile).
  Dart_ShutdownIsolate();
  *status_out = status;
  *diagnostic_out = diagnostic;
}

}  // namespace

extern "C" {

void tina_dart_configure(const uint8_t* snapshot,
                         size_t snapshot_size,
                         const uint8_t* platform_dill,
                         size_t platform_dill_size) {
  g_snapshot = snapshot;
  g_snapshot_size = snapshot_size;
  g_platform_dill = platform_dill;
  g_platform_dill_size = platform_dill_size;
}

void tina_dart_free_error(char* err) { std::free(err); }

int32_t tina_dart_compile(const char* work_dir,
                          const char* entry_rel_path,
                          const char* output_wasm_path,
                          char** err_out) {
  if (err_out != nullptr) *err_out = nullptr;
  const auto fail = [err_out](int32_t code, const std::string& message) {
    if (err_out != nullptr) *err_out = ::strdup(message.c_str());
    std::fprintf(stderr, "tina-dart-compiler: %s\n", message.c_str());
    return code;
  };
  if (work_dir == nullptr || entry_rel_path == nullptr || output_wasm_path == nullptr || err_out == nullptr) {
    return fail(TINA_DART_EINVAL, "null argument");
  }
  std::string error;
  std::string entry;
  if (!entry_under(work_dir, entry_rel_path, &entry, &error)) return fail(TINA_DART_EINVAL, error);
  struct stat work_status;
  if (::stat(work_dir, &work_status) != 0 || !S_ISDIR(work_status.st_mode)) {
    return fail(TINA_DART_EINVAL, std::string("work_dir is not a directory: ") + work_dir);
  }
  const std::string build_dir = std::string(work_dir) + "/build";
  if (!ensure_directory(build_dir, &error)) return fail(TINA_DART_EINVAL, error);
  const std::string packages = std::string(work_dir) + "/.dart_tool/package_config.json";
  if (!file_is_nonempty(packages)) {
    return fail(TINA_DART_EINVAL, "no package_config.json under " + std::string(work_dir) + "/.dart_tool");
  }
  ensure_engine();
  if (!g_engine_ready) return fail(TINA_DART_SETUP_FAILED, g_engine_error);

  // The platform dill is a FILE argument of dart2wasm: materialize the
  // embedded one under the work dir's build/ (only when it differs).
  const std::string dill_path = build_dir + "/dart2wasm_standalone_platform.dill";
  if (!write_file_if_different(dill_path, g_platform_dill, g_platform_dill_size, &error)) {
    return fail(TINA_DART_SETUP_FAILED, error);
  }
  const std::string entry_dir_uri = "file://" + file_uri_path(parent_directory(entry)) + "/";
  const std::string recorded_uses = build_dir + "/recorded_uses.json";
  const std::vector<std::string> args = {
      "--platform", dill_path,
      "--packages", packages,
      "--standalone",
      "--enable-experimental-wasm-interop",
      "--no-minify",
      "--no-strip-wasm",
      "-O0",
      "-Ddart.wasm.baseUri=" + entry_dir_uri,
#if defined(_WIN32)
      "-Ddart.wasm.isWindows=true",
#else
      "-Ddart.wasm.isWindows=false",
#endif
      entry,
      output_wasm_path,
      "--recorded-uses", recorded_uses,
  };
  std::vector<const char*> arg_values;
  for (const auto& arg : args) arg_values.push_back(arg.c_str());
  return tina_dart_run_dart2wasm(arg_values.data(), (int32_t)arg_values.size(), output_wasm_path, err_out);
}

// Internal: dart2wasm's main with raw arguments, on the same engine and
// interception. Not part of the host-facing ABI (the cdylib exports only the
// two functions the Rust half marks); the crate's tests reach it through
// the rlib to pin the exit() interception with a dart2wasm flag path that
// exits (--help: package:args exits 64).
int32_t tina_dart_run_dart2wasm(const char* const* arg_values,
                                int32_t arg_count,
                                const char* output_wasm_path,
                                char** err_out) {
  if (err_out != nullptr) *err_out = nullptr;
  if (arg_values == nullptr || arg_count <= 0) {
    if (err_out != nullptr) *err_out = ::strdup("no dart2wasm arguments");
    return TINA_DART_EINVAL;
  }
  ensure_engine();
  int32_t status = TINA_DART_OK;
  std::string diagnostic;
  if (!g_engine_ready) {
    status = TINA_DART_SETUP_FAILED;
    diagnostic = g_engine_error;
  } else {
    run_dart2wasm(arg_values, arg_count, output_wasm_path, &status, &diagnostic);
  }
  if (status != TINA_DART_OK) {
    std::fprintf(stderr, "tina-dart-compiler: %s\n", diagnostic.c_str());
    if (err_out != nullptr) *err_out = ::strdup(diagnostic.c_str());
  }
  return status;
}

}  // extern "C"
