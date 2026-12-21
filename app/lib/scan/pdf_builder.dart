// Builds a PDF from scanned JPEG pages. JPEG bytes are embedded as-is (no re-encode).
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

/// One page: JPEG file bytes plus a clockwise rotation in quarter turns (0..3).
class PdfPageSpec {
  const PdfPageSpec(this.jpeg, [this.quarterTurns = 0]);
  final Uint8List jpeg;
  final int quarterTurns;
}

/// Longest page side in points (A4 long side).
const _kLongSide = 841.89;

Future<Uint8List> buildScanPdf(List<PdfPageSpec> pages) => compute(_build, pages);

Future<Uint8List> _build(List<PdfPageSpec> pages) async {
  final doc = pw.Document(compress: false);
  for (final spec in pages) {
    final image = pw.MemoryImage(spec.jpeg);
    final turns = spec.quarterTurns % 4;
    final w = (image.width ?? 1).toDouble(), h = (image.height ?? 1).toDouble();
    // Visual size after rotation.
    final vw = turns.isOdd ? h : w, vh = turns.isOdd ? w : h;
    final k = _kLongSide / math.max(vw, vh);
    final format = PdfPageFormat(vw * k, vh * k);
    doc.addPage(pw.Page(
      pageFormat: format,
      margin: pw.EdgeInsets.zero,
      build: (_) => turns == 0
          ? pw.Image(image, fit: pw.BoxFit.fill)
          : pw.Center(
              child: pw.Transform.rotateBox(
                angle: -turns * math.pi / 2, // pdf y axis points up: negative = clockwise
                child: pw.SizedBox(
                  width: turns.isOdd ? format.height : format.width,
                  height: turns.isOdd ? format.width : format.height,
                  child: pw.Image(image, fit: pw.BoxFit.fill),
                ),
              ),
            ),
    ));
  }
  return Uint8List.fromList(await doc.save());
}
