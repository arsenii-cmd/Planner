// Acceptance suite for the page detector on synthetic scenes (see support/synthetic_scenes.dart).
// Seeds: SCAN_SYNTH_SEEDS="1,2,3" (default). The reviewer also runs held-out seeds.
// SCAN_SYNTH_DUMP=/some/dir writes every scene with expected (green) and detected (red/blue) quads.
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:opencv_dart/opencv_dart.dart' as cv;
import 'package:planner/scan/edge_detect.dart';
import 'package:planner/scan/geometry.dart';

import 'support/synthetic_scenes.dart';

void main() {
  final seeds = (Platform.environment['SCAN_SYNTH_SEEDS'] ?? '1,2,3')
      .split(',')
      .where((s) => s.trim().isNotEmpty)
      .map((s) => int.parse(s.trim()))
      .toList();
  final dump = Platform.environment['SCAN_SYNTH_DUMP'];
  if (dump != null) Directory(dump).createSync(recursive: true);

  for (final kind in sceneKinds.keys) {
    for (final seed in seeds) {
      test('synthetic $kind#$seed', () {
        final scene = buildScene(kind, seed);
        addTearDown(scene.image.dispose);
        final gray = cv.cvtColor(scene.image, cv.COLOR_BGR2GRAY);
        addTearDown(gray.dispose);

        final still = detectDocument(scene.image);
        final live = detectPreviewFrame((
          luma: TransferableTypedData.fromList([Uint8List.fromList(gray.data)]),
          width: gray.cols,
          height: gray.rows,
          rowStride: gray.cols,
          pixelStride: 1,
          turns: 0,
        ));

        if (dump != null) _dump(dump, scene, still.corners, live?.corners);

        if (!scene.hasPage) {
          expect(live == null || live.confidence < liveDocumentThreshold, isTrue,
              reason: 'no page in frame: live view must not show an outline');
          return;
        }
        final stillIoU = quadIoU(still.corners, scene.corners);
        expect(stillIoU, greaterThanOrEqualTo(scene.minIoU),
            reason: 'captured photo IoU ${stillIoU.toStringAsFixed(3)} (confidence ${still.confidence.toStringAsFixed(2)})');
        expect(live, isNotNull, reason: 'live preview found nothing');
        final liveIoU = quadIoU(live!.corners, scene.corners);
        expect(liveIoU, greaterThanOrEqualTo(scene.minIoU - 0.03),
            reason: 'live preview IoU ${liveIoU.toStringAsFixed(3)} (confidence ${live.confidence.toStringAsFixed(2)})');
      });
    }
  }
}

void _dump(String dir, SyntheticScene scene, List<math.Point<double>> still, List<math.Point<double>>? live) {
  final img = scene.image.clone();
  void draw(List<math.Point<double>> q, cv.Scalar color, int t) {
    if (q.length != 4) return;
    final pts = [for (final p in q) cv.Point((p.x * (img.cols - 1)).round(), (p.y * (img.rows - 1)).round())];
    final poly = cv.VecVecPoint.fromList([pts]);
    cv.polylines(img, poly, true, color, thickness: t);
    poly.dispose();
  }

  draw(scene.corners, cv.Scalar(0, 255, 0), 5);
  draw(still, cv.Scalar(0, 0, 255), 2);
  if (live != null) draw(live, cv.Scalar(255, 80, 0), 2);
  cv.imwrite('$dir/${scene.name.replaceAll('#', '_')}.jpg', img);
  img.dispose();
}
