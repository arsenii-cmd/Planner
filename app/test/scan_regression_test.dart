import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:opencv_dart/opencv_dart.dart' as cv;
import 'package:planner/scan/edge_detect.dart';
import 'package:planner/scan/geometry.dart';

void main() {
  const directory = 'test/fixtures/scan';
  final fixtures = jsonDecode(
    File('$directory/corners.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  for (final entry in fixtures.entries) {
    test('${entry.key}: photo and live luma trace the page (IoU ≥ 0.85)', () {
      final photo = cv.imread('$directory/${entry.key}');
      addTearDown(photo.dispose);
      expect(photo.isEmpty, isFalse);
      final gray = cv.cvtColor(photo, cv.COLOR_BGR2GRAY);
      addTearDown(gray.dispose);
      final expected = orderCorners([
        for (final [x as num, y as num] in entry.value as List)
          math.Point(x / (photo.cols - 1), y / (photo.rows - 1)),
      ]);
      final still = detectDocument(photo);
      expect(still.confidence, greaterThan(0));
      expect(
        quadIoU(still.corners, expected),
        greaterThanOrEqualTo(0.85),
        reason: 'Captured photo',
      );
      final live = detectPreviewFrame((
        luma: TransferableTypedData.fromList([Uint8List.fromList(gray.data)]),
        width: gray.cols,
        height: gray.rows,
        rowStride: gray.cols,
        pixelStride: 1,
        turns: 0,
      ));
      expect(live, isNotNull, reason: 'Preview must detect a real page');
      expect(live!.confidence, greaterThanOrEqualTo(liveDocumentThreshold));
      expect(
        quadIoU(live.corners, expected),
        greaterThanOrEqualTo(0.85),
        reason: 'Preview luma',
      );
    });
  }

  test(
    'S24 portrait maps 90° sensor points through the preview crop and cover',
    () {
      final turns = sensorToDisplayTurns(90, 0);
      expect(turns, 1);
      final cover = previewCover(1080, 1920, 360, 700);
      expect(cover.left, closeTo(-16.875, 0.001));
      expect(cover.top, closeTo(0, 0.001));
      math.Point<double> screenPoint(math.Point<double> framePoint) {
        final p = mapFrameToPreview(
          framePoint,
          frameAspect: 4 / 3,
          previewAspect: 16 / 9,
          sensorAspect: 4 / 3,
          turns: turns,
          mirrored: false,
        );
        return math.Point(
          cover.left + p.x * cover.width,
          cover.top + p.y * cover.height,
        );
      }

      final topRight = screenPoint(const math.Point(0.25, 0.25));
      expect(topRight.x, closeTo(311.25, 0.001));
      expect(topRight.y, closeTo(175, 0.001));
      final bottomLeft = screenPoint(const math.Point(0.75, 0.75));
      expect(bottomLeft.x, closeTo(48.75, 0.001));
      expect(bottomLeft.y, closeTo(525, 0.001));
      expect(screenPoint(const math.Point(0.5, 0.125)).x, greaterThan(360));
    },
  );

  test('outline confirmation, smoothing, snapping and interruption', () {
    List<math.Point<double>> quad(double left) => [
      math.Point(left, 0.2),
      math.Point(left + 0.4, 0.2),
      math.Point(left + 0.4, 0.8),
      math.Point(left, 0.8),
    ];
    final tracker = QuadStabilizer();
    expect(quadIoU(quad(0.1), quad(0.3)), closeTo(1 / 3, 0.0001));
    expect(tracker.update(quad(0.1), Duration.zero), isNull);
    expect(
      tracker.update(quad(0.11), const Duration(milliseconds: 200)),
      quad(0.11),
    );
    final smoothed = tracker.update(
      quad(0.12),
      const Duration(milliseconds: 400),
    );
    expect(smoothed!.first.x, closeTo(0.1145, 0.0001));
    expect(
      tracker.update(quad(0.35), const Duration(milliseconds: 600)),
      isNull,
    );
    expect(tracker.update(null, const Duration(milliseconds: 800)), isNull);
    expect(
      tracker.update(quad(0.35), const Duration(milliseconds: 1000)),
      isNull,
    );
    expect(
      tracker.update(quad(0.36), const Duration(milliseconds: 1200)),
      quad(0.36),
    );
    tracker.hide();
    expect(
      tracker.update(quad(0.37), const Duration(milliseconds: 1700)),
      isNull,
    );
    expect(
      tracker.update(quad(0.38), const Duration(milliseconds: 1900)),
      quad(0.38),
    );
  });
}
