#ifndef FIXTURE_H
#define FIXTURE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(_WIN32)
#  define FIXTURE_API __declspec(dllexport)
#elif defined(__GNUC__)
#  define FIXTURE_API __attribute__((visibility("default")))
#else
#  define FIXTURE_API
#endif

/// The struct `fix_fill` writes. Three fields of mixed types so the Dart
/// side has to read an int32, a float64 and a bool at the offsets the C
/// ABI gives them (count at 0, ratio at 8, ok at 16 on both wasm32 and
/// x86-64; `sizeof(fix_record) == 24`).
typedef struct fix_record {
    int32_t count;
    double ratio;
    bool ok;
} fix_record;

/// Allocate [size] bytes in this module's linear memory.
///
/// On wasm32 the allocation comes from the runtime helpers' allocator
/// (`dart_realloc`, the same allocator the Dart module's `libc.memory`
/// lives in), so a pointer returned here is valid in the memory Dart
/// reads and writes. On native targets it is libc `malloc`.
FIXTURE_API void *fix_malloc(size_t size);

/// Free a block returned by [fix_malloc]. [size] is the size passed to
/// [fix_malloc]; the wasm allocator needs it, libc `free` ignores it.
FIXTURE_API void fix_free(void *ptr, size_t size);

/// Count [utf8] (a NUL-terminated UTF-8 string): writes the byte count
/// (excluding the terminator) to `*out_len` and returns the number of
/// code points. Returns -1 on a null argument.
///
/// The out-parameter is `int32_t`, not `size_t`: dart2wasm 3.14's
/// dart:ffi has no accessors for ABI-specific integer pointers
/// (`Pointer<Size>` goes through `_load/storeAbiSpecificInt`, which are
/// VM natives), so the fixture proves the out-parameter shape with a
/// fixed-width type the same declarations can use on both backends.
FIXTURE_API int32_t fix_count(const char *utf8, int32_t *out_len);

/// Fill the caller-allocated [out] record from [count]. Returns 0 on
/// success, -1 on a null argument.
FIXTURE_API int32_t fix_fill(fix_record *out, int32_t count);

#ifdef __cplusplus
}
#endif

#endif /* FIXTURE_H */
