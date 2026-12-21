import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:planner/scan/pdf_builder.dart';

// 16x8 red JPEG.
final _wide = base64Decode(
    '/9j/4AAQSkZJRgABAQAAAQABAAD/2wCEAAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAf/AABEIAAgAEAMBEQACEQEDEQH/xAGiAAABBQEBAQEBAQAAAAAAAAAAAQIDBAUGBwgJCgsQAAIBAwMCBAMFBQQEAAABfQECAwAEEQUSITFBBhNRYQcicRQygZGhCCNCscEVUtHwJDNicoIJChYXGBkaJSYnKCkqNDU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6g4SFhoeIiYqSk5SVlpeYmZqio6Slpqeoqaqys7S1tre4ubrCw8TFxsfIycrS09TV1tfY2drh4uPk5ebn6Onq8fLz9PX29/j5+gEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoLEQACAQIEBAMEBwUEBAABAncAAQIDEQQFITEGEkFRB2FxEyIygQgUQpGhscEJIzNS8BVictEKFiQ04SXxFxgZGiYnKCkqNTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqCg4SFhoeIiYqSk5SVlpeYmZqio6Slpqeoqaqys7S1tre4ubrCw8TFxsfIycrS09TV1tfY2dri4+Tl5ufo6ery8/T19vf4+fr/2gAMAwEAAhEDEQA/APyHr+Fz/qoCgD//2Q==');

String _s(Uint8List b) => latin1.decode(b);

List<List<double>> _boxes(String pdf) => RegExp(r'/MediaBox\s*\[\s*0\s+0\s+([\d.]+)\s+([\d.]+)\s*\]')
    .allMatches(pdf)
    .map((m) => [double.parse(m[1]!), double.parse(m[2]!)])
    .toList();

void main() {
  test('page count, order and JPEG kept as-is', () async {
    final pdf = await buildScanPdf([PdfPageSpec(_wide), PdfPageSpec(_wide), PdfPageSpec(_wide)]);
    final s = _s(pdf);
    expect(s.startsWith('%PDF-'), isTrue);
    expect(RegExp(r'/Type\s*/Page\b').allMatches(s).length, 3);
    expect(_boxes(s).length, 3);
    expect(s.contains(latin1.decode(_wide.sublist(0, 64))), isTrue); // raw DCT stream embedded
  });

  test('page size follows image aspect and rotation swaps it', () async {
    final s = _s(await buildScanPdf([PdfPageSpec(_wide), PdfPageSpec(_wide, 1), PdfPageSpec(_wide, 2), PdfPageSpec(_wide, 3)]));
    final b = _boxes(s);
    expect(b.length, 4);
    expect(b[0][0] > b[0][1], isTrue); // landscape
    expect(b[1][0] < b[1][1], isTrue); // quarter turn -> portrait
    expect(b[2][0] > b[2][1], isTrue);
    expect(b[3][0] < b[3][1], isTrue);
  });

  test('order is preserved: differently sized pages keep their sequence', () async {
    final s = _s(await buildScanPdf([PdfPageSpec(_wide, 1), PdfPageSpec(_wide)]));
    final b = _boxes(s);
    expect(b[0][0] < b[0][1], isTrue);
    expect(b[1][0] > b[1][1], isTrue);
  });
}
