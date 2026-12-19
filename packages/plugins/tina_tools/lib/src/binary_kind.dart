import 'dart:convert';

/// What a file's first bytes say it is. Pure: a lookup over the head
/// of the content, no filesystem, no decoding beyond the magic numbers.
///
/// The read tool reports text. Everything else is refused, and the
/// refusal used to say only "appears to be binary" — which left the
/// model guessing whether the file was broken, truncated or simply not
/// what it expected (a screenshot it had been told to open, say). A
/// named kind is honest and ends the guessing: an image is an image,
/// tina cannot view it, and no retry will change that.
enum BinaryFamily { image, archive, document, executable, database, other }

/// One identified kind. [width] and [height] are present for the image
/// formats that carry them in a fixed header (PNG, GIF, BMP, WebP VP8X);
/// JPEG and ICO say unknown rather than guess.
final class BinaryKind {
  const BinaryKind(this.family, this.name,
      {this.width, this.height, this.detail});

  final BinaryFamily family;

  /// The name the model reads: "PNG image", "ZIP archive", ...
  final String name;
  final int? width;
  final int? height;

  /// A cheap qualifier: what a container format usually holds.
  final String? detail;

  bool get isImage => family == BinaryFamily.image;
}

bool _starts(List<int> b, List<int> magic, [int at = 0]) {
  if (b.length < at + magic.length) return false;
  for (var i = 0; i < magic.length; i++) {
    if (b[at + i] != magic[i]) return false;
  }
  return true;
}

int _le(List<int> b, int at, int n) {
  var v = 0;
  for (var i = 0; i < n; i++) {
    v |= b[at + i] << (8 * i);
  }
  return v;
}

int _be(List<int> b, int at, int n) {
  var v = 0;
  for (var i = 0; i < n; i++) {
    v = (v << 8) | b[at + i];
  }
  return v;
}

/// The kind the first bytes of [bytes] announce, or null when they
/// announce nothing this knows (text, or a binary with no recognized
/// signature — the caller's own NUL check decides the latter).
BinaryKind? binaryKind(List<int> bytes) {
  final b = bytes;
  // Images.
  if (_starts(b, const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) {
    return BinaryKind(BinaryFamily.image, 'PNG image',
        width: b.length >= 24 ? _be(b, 16, 4) : null,
        height: b.length >= 24 ? _be(b, 20, 4) : null);
  }
  if (_starts(b, const [0xFF, 0xD8, 0xFF])) {
    return const BinaryKind(BinaryFamily.image, 'JPEG image');
  }
  if (_starts(b, const [0x47, 0x49, 0x46, 0x38])) {
    return BinaryKind(BinaryFamily.image, 'GIF image',
        width: b.length >= 10 ? _le(b, 6, 2) : null,
        height: b.length >= 10 ? _le(b, 8, 2) : null);
  }
  if (_starts(b, const [0x52, 0x49, 0x46, 0x46]) &&
      _starts(b, const [0x57, 0x45, 0x42, 0x50], 8)) {
    return BinaryKind(BinaryFamily.image, 'WebP image',
        width: _starts(b, const [0x56, 0x50, 0x38, 0x58], 12) && b.length >= 30
            ? 1 + (b[24] | (b[25] << 8) | (b[26] << 16))
            : null,
        height: _starts(b, const [0x56, 0x50, 0x38, 0x58], 12) && b.length >= 30
            ? 1 + (b[27] | (b[28] << 8) | (b[29] << 16))
            : null);
  }
  if (_starts(b, const [0x42, 0x4D]) && b.length >= 26) {
    return BinaryKind(BinaryFamily.image, 'BMP image',
        width: _le(b, 18, 4) & 0xFFFFFFFF,
        height: _le(b, 22, 4) & 0x7FFFFFFF);
  }
  if (_starts(b, const [0x00, 0x00, 0x01, 0x00]) ||
      _starts(b, const [0x00, 0x00, 0x02, 0x00])) {
    return BinaryKind(BinaryFamily.image, 'ICO image',
        detail: b.length >= 6 ? '${_le(b, 4, 2)} image(s)' : null);
  }
  // Documents and archives.
  if (_starts(b, const [0x25, 0x50, 0x44, 0x46])) {
    return const BinaryKind(BinaryFamily.document, 'PDF document');
  }
  if (_starts(b, const [0x50, 0x4B, 0x03, 0x04]) ||
      _starts(b, const [0x50, 0x4B, 0x05, 0x06]) ||
      _starts(b, const [0x50, 0x4B, 0x07, 0x08])) {
    return const BinaryKind(BinaryFamily.archive, 'ZIP archive',
        detail: 'also the container of .docx, .xlsx, .pptx and .jar files');
  }
  if (_starts(b, const [0x1F, 0x8B])) {
    return const BinaryKind(BinaryFamily.archive, 'gzip archive');
  }
  if (_starts(b, const [0x28, 0xB5, 0x2F, 0xFD])) {
    return const BinaryKind(BinaryFamily.archive, 'Zstandard archive');
  }
  if (_starts(b, const [0x7F, 0x45, 0x4C, 0x46])) {
    return const BinaryKind(BinaryFamily.executable, 'ELF executable or object');
  }
  if (_starts(b, const [0x4D, 0x5A]) && b.length >= 2) {
    return const BinaryKind(BinaryFamily.executable,
        'Windows executable (PE) or object');
  }
  if (_starts(b, const [0x00, 0x61, 0x73, 0x6D])) {
    return const BinaryKind(BinaryFamily.executable, 'WebAssembly module');
  }
  if (b.length >= 16 &&
      ascii.decode(b.sublist(0, 16), allowInvalid: true) == 'SQLite format 3\u0000') {
    return const BinaryKind(BinaryFamily.database, 'SQLite database');
  }
  if (b.length >= 262 && _starts(b, const [0x75, 0x73, 0x74, 0x61, 0x72], 257)) {
    return const BinaryKind(BinaryFamily.archive, 'tar archive');
  }
  return null;
}

/// An SVG image: text, not binary — `<?xml` or `<svg` within the first
/// kilobyte, with an `<svg` root ahead. The read tool returns the markup
/// (the model can read it) with the image named for what it is.
bool looksLikeSvg(List<int> bytes) {
  final head = utf8.decode(bytes.length > 1024 ? bytes.sublist(0, 1024) : bytes,
      allowMalformed: true);
  final trimmed = head.trimLeft();
  if (!(trimmed.startsWith('<') || trimmed.startsWith('<?xml') ||
      trimmed.startsWith('<!DOCTYPE') || trimmed.startsWith('<!--'))) {
    return false;
  }
  return RegExp(r'<svg[\s>]').hasMatch(head);
}

/// The `<svg>` root's width/height or viewBox, when written as plain
/// attributes — cheap and often enough to say how big the picture is.
({String? width, String? height, String? viewBox}) svgSize(String text) {
  final open = RegExp(r'<svg\b[^>]*>', dotAll: true).firstMatch(text);
  if (open == null) return (width: null, height: null, viewBox: null);
  String? attr(String name) =>
      RegExp('$name="([^"]*)"').firstMatch(open.group(0)!)?.group(1) ??
      RegExp("$name='([^']*)'").firstMatch(open.group(0)!)?.group(1);
  return (width: attr('width'), height: attr('height'), viewBox: attr('viewBox'));
}

/// Human-readable byte count: `54.2 KB`, `4 KB`, `1.4 MB`, `312 B` — one
/// decimal, dropped when the count is exact.
String humanBytes(int n) {
  String rounded(num v) => v == v.round() ? '${v.toInt()}' : v.toStringAsFixed(1);
  if (n < 1024) return '$n B';
  if (n < 1024 * 1024) return '${rounded(n / 1024)} KB';
  return '${rounded(n / (1024 * 1024))} MB';
}

/// What the model reads for an image: what it is, how big, and the one
/// fact that ends the guessing — tina cannot view it, and nothing it
/// can do to the file changes that.
String imageRefusal(String path, BinaryKind kind, int bytes) {
  final dims = kind.width != null && kind.height != null
      ? '${kind.width}x${kind.height}'
      : 'dimensions unknown';
  return 'Image file (${kind.name}, $dims, ${humanBytes(bytes)}): $path. '
      'tina cannot view images: the read tool returns text only and this '
      'session has no picture input. Retrying, renaming or converting the '
      'file will not change that — describe it from its name or context, '
      'or ask the user.';
}

/// What the model reads for any other binary: the kind when the first
/// bytes name it, the size, and where to look next.
String binaryRefusal(String path, BinaryKind? kind, int bytes) {
  final what = kind == null
      ? 'no recognized signature'
      : [kind.name, if (kind.detail != null) kind.detail!].join(' — ');
  return 'Binary file ($what, ${humanBytes(bytes)}): $path. The read tool '
      'returns text only. Inspect it with exec or bash (for example '
      '`file`, `unzip -l`, `strings`), or ask the user.';
}
