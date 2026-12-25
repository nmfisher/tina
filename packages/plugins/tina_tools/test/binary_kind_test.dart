/// What a file's first bytes say it is, and what the read tool then
/// tells the model: an image is named and refused honestly (tina cannot
/// view it), another binary is named with a hint, an SVG is returned as
/// the text it is — never again a bare "appears to be binary".
library;

import 'dart:convert';

import 'package:tina_tools/tina_tools.dart';
import 'package:test/test.dart';

List<int> png({int width = 1280, int height = 720}) => [
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, // signature
      0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52, // IHDR length + type
      width >> 24 & 0xFF, width >> 16 & 0xFF, width >> 8 & 0xFF, width & 0xFF,
      height >> 24 & 0xFF, height >> 16 & 0xFF, height >> 8 & 0xFF,
      height & 0xFF,
      8, 6, 0, 0, 0, // bit depth, color type, compression, filter, interlace
      0, 0, 0, 0, // CRC
      ...List.filled(64, 7),
    ];

void main() {
  group('magic bytes', () {
    test('images are named, with dimensions where the header carries them',
        () {
      final p = binaryKind(png())!;
      expect(p.isImage, isTrue);
      expect(p.name, 'PNG image');
      expect((p.width, p.height), (1280, 720));
      final gif = binaryKind([
        ...ascii.encode('GIF89a'),
        0x20, 0x03, 0x58, 0x02, 0x80, 0, 0, // 800x600, packed, bg, ratio
        ...List.filled(16, 0),
      ])!;
      expect(gif.name, 'GIF image');
      expect((gif.width, gif.height), (800, 600));
      final bmp = binaryKind([
        0x42, 0x4D, 0x9A, 0, 0, 0, 0, 0, 0, 0, 0x36, 0x04, 0, 0,
        0x28, 0, 0, 0, 0x39, 0x05, 0, 0, 0xC1, 0x00, 0, 0, // 1337x193
        1, 0, 24, 0, ...List.filled(20, 0),
      ])!;
      expect(bmp.name, 'BMP image');
      expect((bmp.width, bmp.height), (1337, 193));
      final webp = binaryKind([
        ...ascii.encode('RIFF'), 0x10, 0, 0, 0, ...ascii.encode('WEBP'),
        ...ascii.encode('VP8X'), 0x0A, 0, 0, 0, // chunk size
        0, 0, 0, 0, // flags + reserved
        0xFF, 0x03, 0, // width-1 = 1023
        0xFF, 0x00, 0, // height-1 = 255
        ...List.filled(8, 0),
      ])!;
      expect(webp.name, 'WebP image');
      expect((webp.width, webp.height), (1024, 256));
      expect(binaryKind([0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10])!.name, 'JPEG image');
      final jpeg = binaryKind([0xFF, 0xD8, 0xFF, 0xE0])!;
      expect(jpeg.isImage, isTrue);
      expect((jpeg.width, jpeg.height), (null, null),
          reason: 'dimensions unknown rather than guessed');
      final ico = binaryKind([0, 0, 1, 0, 3, 0, ...List.filled(30, 0)])!;
      expect(ico.name, 'ICO image');
      expect(ico.detail, '3 image(s)');
    });

    test('other kinds are named with the hint a model needs', () {
      expect(binaryKind(ascii.encode('%PDF-1.7 ...'))!.name, 'PDF document');
      final zip = binaryKind([0x50, 0x4B, 0x03, 0x04, 0x14, 0, 0, 0])!;
      expect(zip.name, 'ZIP archive');
      expect(zip.detail, contains('docx'));
      expect(binaryKind([0x1F, 0x8B, 0x08, 0])!.name, 'gzip archive');
      expect(binaryKind([0x7F, 0x45, 0x4C, 0x46, 0x02, 1, 1])!.name,
          'ELF executable or object');
      expect(binaryKind(ascii.encode('SQLite format 3\u0000'))!.name,
          'SQLite database');
      expect(binaryKind([0, 0x61, 0x73, 0x6D, 1, 0, 0, 0])!.name,
          'WebAssembly module');
      expect(binaryKind([0x4D, 0x5A, 0x90, 0])!.name,
          'Windows executable (PE) or object');
      expect(binaryKind([0, 1, 2, 0]), isNull);
      expect(binaryKind(ascii.encode('BMX riders.txt: hello')), isNull,
          reason: 'text that happens to start with "BM" is not a BMP');
    });
  });

  group('the read tool', () {
    test('an image is refused by name, with its size and the fact that '
        'ends the guessing', () async {
      final fs = MemoryFileSystem()..addBinaryFile('shot.png', png(width: 640, height: 480));
      final res = await ReadTool(fs: fs).execute({'filePath': 'shot.png'});
      expect(res.isError, isTrue);
      expect(res.content,
          startsWith('Image file (PNG image, 640x480, 97 B): shot.png. '));
      expect(res.content, contains('read tool returns text only'));
      expect(res.content, isNot(contains('no picture input')));
      expect(ReadTool(fs: fs).schema.description, isNot(contains('tina cannot')));
      expect(res.content, isNot(contains('appears to be binary')));
    });

    test('another binary is named with a hint; an unknown one says so',
        () async {
      final fs = MemoryFileSystem()
        ..addBinaryFile('a.zip', [0x50, 0x4B, 0x03, 0x04, 0, 0, 0, 0, ...List.filled(28, 0)])
        ..addBinaryFile('blob', [1, 0, 2, 0, 3]);
      final zip = await ReadTool(fs: fs).execute({'filePath': 'a.zip'});
      expect(zip.isError, isTrue);
      expect(zip.content, startsWith('Binary file (ZIP archive — also the '
          'container of .docx, .xlsx, .pptx and .jar files, 36 B): a.zip.'));
      expect(zip.content, contains('exec or bash'));
      final blob = await ReadTool(fs: fs).execute({'filePath': 'blob'});
      expect(blob.content,
          startsWith('Binary file (no recognized signature, 5 B): blob.'));
    });

    test('an SVG is text: returned as lines, named as the image it is, '
        'with its size attributes when written plainly', () async {
      final svg = '<?xml version="1.0"?>\n'
          '<svg xmlns="http://www.w3.org/2000/svg" width="120" height="80" '
          'viewBox="0 0 120 80">\n  <circle cx="60" cy="40" r="30"/>\n</svg>\n';
      final fs = MemoryFileSystem({'logo.svg': svg});
      final res = await ReadTool(fs: fs).execute({'filePath': 'logo.svg'});
      expect(res.isError, isFalse);
      expect(res.content,
          startsWith('SVG image (text markup, width="120", height="80"): '
              'the read tool returns markup.\n'));
      expect(res.content, contains('1: <?xml version="1.0"?>'));
      expect(res.content, contains('<circle'));
      // With a viewBox only, the viewBox is what is shown.
      final box = MemoryFileSystem({
        'b.svg': '<svg viewBox="0 0 9 9"><rect/></svg>'
      });
      final r = await ReadTool(fs: box).execute({'filePath': 'b.svg'});
      expect(r.content, contains('viewBox="0 0 9 9"'));
      // An offset into the file: lines only, the note is for the head.
      final tail = await ReadTool(fs: fs)
          .execute({'filePath': 'logo.svg', 'offset': 3});
      expect(tail.content, isNot(contains('SVG image')));
      expect(tail.content, startsWith('3:   <circle'));
    });

    test('long single-line SVG pages reconstruct all markup', () async {
      final svg = '<svg width="${'9' * 1400}"><text>${'🎨字' * 9000}</text></svg>';
      final reader = ReadTool(fs: MemoryFileSystem({'large.svg': svg}));
      for (final size in [1000, 24000]) {
        final result = StringBuffer();
        var column = 1;
        while (true) {
          final page = await reader.execute({'filePath': 'large.svg',
              'offset': 1, 'column': column, 'max_chars': size});
          expect(page.isError, isFalse);
          expect(page.content.length, lessThanOrEqualTo(size));
          final line = page.content.split('\n').singleWhere((s) => s.startsWith('1: '));
          expect(line.length, greaterThan(3));
          final part = line.substring(3);
          expect(utf8.decode(utf8.encode(part)), part);
          result.write(part);
          final next = RegExp(r'use offset 1, column (\d+)').firstMatch(page.content);
          if (next == null) break;
          column = int.parse(next[1]!);
          expect(column, result.length + 1);
          expect(column, lessThanOrEqualTo(svg.length));
        }
        expect(result.toString(), svg);
      }
      final tail = await ReadManyTool(reader).execute({
        'files': [{'filePath': 'large.svg', 'column': svg.length - 5}]
      });
      expect(tail.content, contains('1: </svg>'));
    });

    test('a text file that merely mentions <svg> later is not an image',
        () async {
      final fs = MemoryFileSystem({
        'notes.md': '# Notes\n\nThe <svg> element is inline HTML.\n'
      });
      final res = await ReadTool(fs: fs).execute({'filePath': 'notes.md'});
      expect(res.isError, isFalse);
      expect(res.content, isNot(contains('SVG image')));
    });
  });

  test('byte counts read as a human would', () {
    expect(humanBytes(3), '3 B');
    expect(humanBytes(4096), '4 KB');
    expect(humanBytes(55536), '54.2 KB');
    expect(humanBytes(3 * 1024 * 1024), '3 MB');
    expect(humanBytes(1536 * 1024), '1.5 MB');
  });
}
