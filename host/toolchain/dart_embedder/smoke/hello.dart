// Smoke program for the Dart AOT embedder archive (host/toolchain/dart_embedder).
//
// `main` goes through dart:io's `print`, whose native (Builtin_PrintString)
// lives in the archive's dart:_builtin resolver table — so running it proves
// the bin natives are linked and registered. `greet` returns a string the C
// side prints itself, so the smoke keeps one assertion that does not depend on
// where the VM routes `print`. AOT tree-shaking would drop a standalone
// `greet` (it inlines into `main`), so it is pinned as an entry point.
@pragma('vm:entry-point', 'call')
String greet(String name) => 'hello from Dart AOT, $name!';

void main(List<String> args) {
  print(greet(args.isEmpty ? 'main' : args[0]));
}
