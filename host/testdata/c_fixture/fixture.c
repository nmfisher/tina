// The C fixture for the Dart-calls-C-through-wasm proof. Two shapes,
// copied from the dart_notcurses bindings the survey documents:
//
//   fix_count(const char *utf8, int32_t *out_len)
//       a UTF-8 string into C (the `Plane.putStr` shape), with an
//       out-parameter the C side writes and Dart reads back;
//
//   fix_fill(fix_record *out, int32_t count)
//       a caller-allocated struct with mixed-type fields that C fills
//       (the `Notcurses.get` / `Key` shape).
//
// The same source builds as a native shared library (libc malloc/free)
// and as a wasm32 core module (the runtime helpers' allocator, so the
// memory is shared with the Dart module).

#include "fixture.h"

#ifdef __wasm__
// Provided by runtime_helpers.wasm (the `libc` module the component
// instantiates). Declared here rather than pulling in a libc: wasm32
// freestanding has no malloc, and the Dart module's allocator is the
// one linear memory both modules share.
extern void *dart_realloc(void *old_ptr, size_t old_len, size_t align,
                          size_t new_len);
extern void dart_free(void *ptr, size_t num_bytes, size_t align);
#else
#include <stdlib.h>
#endif

void *fix_malloc(size_t size) {
#ifdef __wasm__
    // `dart_realloc` returns its `align` argument for a zero-size
    // allocation; keep that contract (fix_free ignores size 0).
    return dart_realloc(0, 0, 8, size);
#else
    return malloc(size == 0 ? 1 : size);
#endif
}

void fix_free(void *ptr, size_t size) {
#ifdef __wasm__
    if (size != 0) {
        dart_free(ptr, size, 8);
    }
#else
    (void)size;
    free(ptr);
#endif
}

static size_t fix_strlen(const char *s) {
    size_t n = 0;
    while (s[n] != 0) {
        n++;
    }
    return n;
}

int32_t fix_count(const char *utf8, int32_t *out_len) {
    if (utf8 == 0 || out_len == 0) {
        return -1;
    }
    const size_t bytes = fix_strlen(utf8);
    size_t code_points = 0;
    for (size_t i = 0; i < bytes; i++) {
        // A UTF-8 continuation byte has its top two bits set; every other
        // byte starts a code point.
        if (((unsigned char)utf8[i] & 0xc0) != 0x80) {
            code_points++;
        }
    }
    *out_len = (int32_t)bytes;
    return (int32_t)code_points;
}

int32_t fix_fill(fix_record *out, int32_t count) {
    if (out == 0) {
        return -1;
    }
    out->count = count;
    out->ratio = (double)count / 2.0;
    out->ok = count > 0;
    return 0;
}
