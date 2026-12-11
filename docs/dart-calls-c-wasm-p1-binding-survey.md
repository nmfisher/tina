# Dart calls C through Wasm — PR 1 binding survey

Status: step 1 of the notcurses-through-wasm plan. This document records,
from the code, the exact Dart constructs the existing `dart_notcurses`
bindings use for (a) passing a UTF-8 string into C and (b) reading fields
out of a C struct. Those two constructs are the scope of PR 2's dart2wasm
patch and the shape of the C fixture in step 2.

Source: `packages/dart_notcurses` at the pinned submodule commit
`3096ccd0d6ced8d9656b84f3c776016fd4224ce4`. Line numbers below are from
that commit.

## How the bindings load

The generated bindings are ffigen output under
`@DefaultAsset('package:dart_notcurses/dart_notcurses.dart')`, using
`@Native<...>() external` declarations
(`lib/src/ffi/notcurses_g.dart`, `lib/src/ffi/notcurses_inline_g.dart`).
There is no `DynamicLibrary.open` and no path logic; the package's
`hook/build.dart` builds and declares the merged notcurses shared library
as the code asset, so `dart run`, `dart test` and `dart build` all resolve
it the same way. The wrapper layer imports the generated files and calls
the externals directly (`nc.ncplane_putstr`, `ncInline.notcurses_get`, ...).

That is the binding style the fixture copies: a generated-looking
`external` declaration plus a thin Dart wrapper, never a hand-written
`DynamicLibrary` lookup.

## Construct 1 — a UTF-8 string into C

Representative call: `Plane.putStr` / `putStrYX` (`lib/src/plane.dart`,
`putStr` at line 409, `putStrYX` at line 396).

```dart
int putStr(String value) {
  final gclusters = value.toNativeUtf8().cast<ffi.Char>();
  final rc = ncInline.ncplane_putstr(_ptr, gclusters);
  allocator.free(gclusters);
  return rc;
}
```

The C side is a plain `const char *` parameter:

```c
// lib/src/ffi/notcurses_inline_g.dart:1061
@ffi.Native<ffi.Int Function(ffi.Pointer<main.ncplane>, ffi.Pointer<ffi.Char>)>()
external int ncplane_putstr(ffi.Pointer<main.ncplane> n, ffi.Pointer<ffi.Char> gclustarr);
```

What each construct does:

- **Encoding and allocation.** `value.toNativeUtf8()` is `package:ffi`'s
  `StringUtf8Pointer` extension. It UTF-8 encodes the Dart string,
  appends a NUL terminator, and allocates the bytes with the extension's
  default allocator, which is `malloc` (libc). For `héllo` the bytes are
  `68 c3 a9 6c 6c 6f 00`: the `é` is two bytes, so the C side sees a byte
  count of 6 for a 5-character Dart string.
- **Pointer passing.** The result is cast to `ffi.Pointer<ffi.Char>` and
  passed by value to the external. Dart keeps ownership: the pointer is
  only borrowed for the duration of the synchronous call.
- **Cleanup.** `allocator.free(gclusters)` runs on the same call path.
  `allocator` is `calloc` (`lib/src/ffi/memory.dart`), so the free is
  libc `free` — the same deallocator `malloc` used, which is why the
  `malloc`/`calloc` mix is safe. There is no finalizer and no arena: the
  lifetime is one statement.
- **No Dart-side copy of the bytes.** The C library reads the buffer
  synchronously; nothing retains the pointer after the call.

The same pattern appears in `Notcurses._fdopenFile`
(`lib/src/notcurses.dart:260`, `malloc.free` explicitly) and in
`Notcurses.lexMargins` (`lib/src/notcurses.dart:462`). `Notcurses.canUtf8` and
the other boolean queries are the degenerate case: no argument beyond the
opaque `Pointer<notcurses>`.

## Construct 2 — fields out of a C struct

Representative call: `Notcurses.get` fills a caller-allocated `ncinput`
(`lib/src/notcurses.dart:496-511`), and `Key` reads its fields
(`lib/src/key.dart:321-377`).

The ffigen struct (`lib/src/ffi/notcurses_g.dart:2800`):

```dart
final class ncinput extends ffi.Struct {
  @ffi.Uint32() external int id;
  @ffi.Int()     external int y;
  @ffi.Int()     external int x;
  @ffi.Array.multi([5]) external ffi.Array<ffi.Char> utf8;
  @ffi.Bool()    external bool alt;
  @ffi.Bool()    external bool shift;
  @ffi.Bool()    external bool ctrl;
  @ffi.UnsignedInt() external int evtype;
  @ffi.UnsignedInt() external int modifiers;
  @ffi.Int()     external int ypx;
  @ffi.Int()     external int xpx;
  @ffi.Array.multi([4]) external ffi.Array<ffi.Uint32> eff_text;
}
```

Allocation and the call:

```dart
class Key implements ffi.Finalizable {
  ffi.Pointer<ncinput> _ptr;
  static final ffi.NativeFinalizer _finalizer =
      ffi.NativeFinalizer(allocator.nativeFree);

  Key() : this.wrap(allocator<ncinput>());   // calloc: zeroed
  ...
}
...
final k = Key();
final rc = nc.notcurses_get(_ptr, ts, k.ptr);   // C fills the struct
```

Field reads:

```dart
int get id => ptr.ref.id;
int get x => ptr.ref.x;
int get y => ptr.ref.y;
int get evType => ptr.ref.evtype;
List<int> get utf8List =>
    List<int>.generate(5, (i) => ptr.ref.utf8[i] & 0xff);
```

What each construct does:

- **Allocation.** `allocator<ncinput>()` is `calloc<ncinput>()`: one
  zero-initialized `sizeof(ncinput)` block in the C heap, typed as
  `Pointer<ncinput>`. The struct is caller-allocated; C only writes into
  it. The zeroing matters for the boolean fields and for the `utf8` array,
  which C may only partially fill.
- **Pointer passing.** The pointer is passed by value as the third
  argument of `notcurses_get(Pointer<notcurses>, Pointer<timespec>,
  Pointer<ncinput>)`. C keeps no reference after the call.
- **Struct field access.** Every read is `ptr.ref.<field>` on the ffigen
  class. The annotation per field is the ABI contract: `@Uint32` for
  `id`, `@Int` for the coordinates, `@Bool` for the modifier flags,
  `@Array.multi([5])` for the inline `char utf8[5]`. A signed `char` is
  masked (`& 0xff`) because the field is signed in C.
- **Cleanup.** Two mechanisms, both on the Dart side: a
  `NativeFinalizer(allocator.nativeFree)` attached in the constructor as
  the GC backstop, and an explicit `destroy()` that detaches the finalizer
  and calls `allocator.free(_ptr)`. `destroy()` is idempotent (the pointer
  becomes `nullptr`), and `Notcurses.get` calls it on the error path before
  dropping the `Key`.

A second, simpler shape in the same family is `Plane.dimyx`
(`lib/src/plane.dart:270`): two `calloc<Int32>` out-parameters, C writes
them, Dart reads `y.value` / `x.value`, then frees them. And
`Notcurses.version` (`lib/src/notcurses.dart:598`) uses `Arena` for four
`Int32` out-parameters with `using(...)` cleanup.

## What this means for PR 2

The two constructs reduce to five requirements on the wasm side. PR 2's
dart2wasm patch has to make exactly these work when the C library is a
separate wasm module:

1. An `external` function annotated `@pragma('wasm:import', ...)` must
   lower to a core import with a stable `module.name`, so the packaging
   tool can wire it to the C module's export of the same name.
2. The Dart module and the C module must share one linear memory, because
   a pointer returned by C is only meaningful in the memory Dart reads.
   In this repo that memory is the runtime helpers' `libc.memory`.
3. Dart must be able to read and write raw bytes in that shared memory at
   a pointer offset (the `Pointer<T>` / `ptr.ref.<field>` operations above
   become `memory.loadInt32(offset)` / `memory.storeInt64(offset, value)`).
4. Dart must be able to allocate in the shared memory through the C
   module's allocator (`fix_malloc` / `fix_free` in the fixture), matching
   the native `toNativeUtf8()` + `free` and `calloc<ncinput>()` + `free`
   lifetimes.
5. Calls are synchronous with scalar arguments and pointer returns; no
   host-side per-function wrapper exists for them.

The fixture in step 2 mirrors construct 1 (`fix_count` takes a UTF-8
`const char *` and writes a byte count back) and construct 2 (`fix_fill`
writes 2–3 mixed-type fields into a caller-allocated struct). The native
Dart FFI test is the reference: same field offsets, same expected values.
