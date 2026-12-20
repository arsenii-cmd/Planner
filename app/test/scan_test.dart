import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:opencv_dart/opencv_dart.dart' as cv;
import 'package:planner/scan/edge_detect.dart';
import 'package:planner/scan/geometry.dart';
import 'package:planner/scan/scan_pdf.dart';

const _sheet = [
  math.Point(200.0, 100.0),
  math.Point(691.0, 210.0),
  math.Point(604.0, 600.0),
  math.Point(100.0, 480.0),
];

void main() {
  test('preview geometry uses display rotation and matching sensor crops', () {
    expect(
      [
        for (var display = 0; display < 4; display++)
          sensorToDisplayTurns(90, display),
      ],
      [1, 0, 3, 2],
    );
    const point = math.Point(0.25, 0.125);
    final cropped = mapSensorCrop(point, 4 / 3, 16 / 9, 4 / 3);
    expect(cropped, const math.Point(0.25, 0.0));
    expect(rotateCorner(cropped, 1), const math.Point(1.0, 0.25));
    final shifts = [
      insetCorners[2],
      insetCorners[3],
      insetCorners[0],
      insetCorners[1],
    ];
    final smoothed = smoothCorners(insetCorners, shifts);
    for (var i = 0; i < 4; i++) {
      expect(smoothed[i].distanceTo(insetCorners[i]), lessThan(0.0001));
    }
  });

  test('corners are clockwise from top left regardless of input order', () {
    expect(orderCorners([_sheet[2], _sheet[0], _sheet[3], _sheet[1]]), _sheet);
    expect(orderCorners(_sheet.reversed.toList()), _sheet);
  });

  test(
    'scoring rejects concave, small and frame quads and favors right angles',
    () {
      const rect = [
        math.Point(100.0, 100.0),
        math.Point(650.0, 100.0),
        math.Point(650.0, 500.0),
        math.Point(100.0, 500.0),
      ];
      const skew = [
        math.Point(10.0, 100.0),
        math.Point(560.0, 100.0),
        math.Point(750.0, 500.0),
        math.Point(200.0, 500.0),
      ];
      expect(
        documentScore(rect, 800, 700),
        greaterThan(documentScore(skew, 800, 700)!),
      );
      expect(
        documentScore(rect.map((p) => p * 0.3).toList(), 800, 700),
        isNull,
      );
      expect(
        documentScore(
          [rect[0], rect[1], const math.Point(300.0, 210.0), rect[3]],
          800,
          700,
        ),
        isNull,
      );
      expect(
        documentScore(
          const [
            math.Point(0.0, 0.0),
            math.Point(799.0, 0.0),
            math.Point(799.0, 699.0),
            math.Point(0.0, 699.0),
          ],
          800,
          700,
        ),
        isNull,
      );
    },
  );

  for (final (label, lowContrast) in [
    ('patterned and noisy', false),
    ('low contrast', true),
  ]) {
    test('OpenCV finds a rotated white page on a $label background', () {
      final image = _makePhoto(lowContrast: lowContrast);
      addTearDown(image.dispose);
      final actual = detectDocument(image).corners;
      for (var i = 0; i < 4; i++) {
        final pixel = math.Point(
          actual[i].x * (image.cols - 1),
          actual[i].y * (image.rows - 1),
        );
        expect(
          pixel.distanceTo(_sheet[i]),
          lessThan(18),
          reason: 'corner $i: $pixel',
        );
      }
    });
  }

  test('blank image falls back to the inset frame', () {
    final gray = cv.Scalar.all(220);
    final image = cv.Mat.fromScalar(400, 600, cv.MatType.CV_8UC3, gray);
    addTearDown(gray.dispose);
    addTearDown(image.dispose);
    expect(detectDocument(image), (corners: insetCorners, confidence: 0.0));
  });

  test(
    'live luma with padded rows supplies corners only for a matching still',
    () async {
      final directory = Directory.systemTemp.createTempSync(
        'scan-preview-test-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final photo = _makePhoto(lowContrast: false);
      addTearDown(photo.dispose);
      final gray = cv.cvtColor(photo, cv.COLOR_BGR2GRAY);
      addTearDown(gray.dispose);
      final stride = gray.cols * 2 + 16;
      final luma = Uint8List(stride * gray.rows);
      final yPlane = gray.data;
      for (var y = 0; y < gray.rows; y++) {
        for (var x = 0; x < gray.cols; x++) {
          luma[y * stride + x * 2] = yPlane[y * gray.cols + x];
        }
      }
      final hint = await compute(detectPreviewFrame, (
        luma: TransferableTypedData.fromList([luma]),
        width: gray.cols,
        height: gray.rows,
        rowStride: stride,
        pixelStride: 2,
        turns: 1,
      ));
      expect(hint, isNotNull);
      for (var i = 0; i < 4; i++) {
        final corner = hint!.corners[i];
        expect(
          math.Point(
            corner.x * gray.cols,
            corner.y * gray.rows,
          ).distanceTo(_sheet[i]),
          lessThan(25),
        );
      }
      final rotated = cv.rotate(photo, cv.ROTATE_90_CLOCKWISE);
      addTearDown(rotated.dispose);
      final still = '${directory.path}/still.png';
      final source = '${directory.path}/source.jpg';
      final output = '${directory.path}/output.jpg';
      expect(cv.imwrite(still, rotated), isTrue);
      expect(
        prepareScanPhoto((still, source, output, hint)).corners,
        orderCorners([for (final p in hint!.corners) rotateCorner(p, 1)]),
      );

      final white = cv.Scalar.all(235);
      addTearDown(white.dispose);
      final blank = cv.Mat.fromScalar(
        rotated.rows,
        rotated.cols,
        cv.MatType.CV_8UC3,
        white,
      );
      addTearDown(blank.dispose);
      expect(cv.imwrite(still, blank), isTrue);
      expect(
        prepareScanPhoto((still, source, output, hint)).corners,
        insetCorners,
      );
      final blankLuma = Uint8List(640 * 480)..fillRange(0, 640 * 480, 235);
      expect(
        detectPreviewFrame((
          luma: TransferableTypedData.fromList([blankLuma]),
          width: 640,
          height: 480,
          rowStride: 640,
          pixelStride: 1,
          turns: 0,
        )),
        isNull,
      );
    },
  );

  test(
    'enhanced rendering whitens shaded paper and preserves coloured ink',
    () {
      final directory = Directory.systemTemp.createTempSync(
        'scan-filter-test-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final image = cv.Mat.zeros(400, 600, cv.MatType.CV_8UC3);
      addTearDown(image.dispose);
      final pixels = image.data;
      for (var y = 0; y < image.rows; y++) {
        for (var x = 0; x < image.cols; x++) {
          final index = (y * image.cols + x) * 3;
          final paper = x < 300 ? 123 : 225;
          final hasInk = x >= 110 && x <= 145 && y >= 180 && y <= 190;
          pixels[index] = hasInk ? 24 : paper;
          pixels[index + 1] = hasInk ? 40 : paper;
          pixels[index + 2] = hasInk ? 90 : paper;
        }
      }
      final source = '${directory.path}/sheet.png';
      final output = '${directory.path}/result.jpg';
      expect(cv.imwrite(source, image), isTrue);
      renderScanPhoto((
        source: source,
        output: output,
        corners: insetCorners,
        turns: 0,
        filter: ScanFilter.enhanced,
      ));
      final result = cv.imread(output);
      addTearDown(result.dispose);
      final bytes = result.data;
      int byteAt(int x, int y, int channel) =>
          bytes[(y * result.cols + x) * 3 + channel];
      expect(byteAt(100, 100, 0), greaterThan(245));
      expect(byteAt(400, 100, 0), greaterThan(245));
      expect(byteAt(97, 165, 2) - byteAt(97, 165, 0), greaterThan(60));
      renderScanPhoto((
        source: source,
        output: output,
        corners: insetCorners,
        turns: 0,
        filter: ScanFilter.grayscale,
      ));
      final grayscale = cv.imread(output, flags: cv.IMREAD_UNCHANGED);
      addTearDown(grayscale.dispose);
      expect(grayscale.channels, 1);
    },
  );

  test('prepare, warp, rotate and render two pages into one PDF', () async {
    final dir = Directory.systemTemp.createTempSync('scan-test-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final image = _makePhoto(lowContrast: false);
    addTearDown(image.dispose);
    final input = '${dir.path}/input.png';
    final source = '${dir.path}/source.jpg';
    final first = '${dir.path}/first.jpg';
    final second = '${dir.path}/second.jpg';
    expect(cv.imwrite(input, image), isTrue);
    final photo = await compute(prepareScanPhoto, (input, source, first, null));
    await compute(renderScanPhoto, (
      source: source,
      output: second,
      corners: photo.corners,
      turns: 1,
      filter: ScanFilter.blackAndWhite,
    ));
    final portrait = cv.imread(second, flags: cv.IMREAD_UNCHANGED);
    final landscape = cv.imread(first, flags: cv.IMREAD_UNCHANGED);
    addTearDown(portrait.dispose);
    addTearDown(landscape.dispose);
    expect(landscape.cols, greaterThan(landscape.rows));
    expect(portrait.cols, landscape.rows);
    expect(portrait.rows, landscape.cols);
    expect(portrait.channels, 1);
    final pdf = latin1.decode(await compute(buildScanPdf, [second, first]));
    expect(pdf, startsWith('%PDF-'));
    final mediaBoxes = RegExp(
      r'/MediaBox\s*\[0\s+0\s+(\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)\]',
    ).allMatches(pdf).toList();
    expect(mediaBoxes, hasLength(2));
    expect(
      double.parse(mediaBoxes[0][1]!),
      lessThan(double.parse(mediaBoxes[0][2]!)),
    );
    expect(
      double.parse(mediaBoxes[1][1]!),
      greaterThan(double.parse(mediaBoxes[1][2]!)),
    );
  });
}

cv.Mat _makePhoto({required bool lowContrast}) {
  final background = cv.Scalar.all(lowContrast ? 223 : 112);
  final stripes = cv.Scalar.all(lowContrast ? 221 : 138);
  final white = cv.Scalar.all(lowContrast ? 238 : 248);
  final noiseMean = cv.Scalar.all(0);
  final noiseStd = cv.Scalar.all(lowContrast ? 2 : 8);
  final image = cv.Mat.fromScalar(700, 800, cv.MatType.CV_8UC3, background);
  final points = cv.VecPoint.generate(
    4,
    (i) => cv.Point(_sheet[i].x.toInt(), _sheet[i].y.toInt()),
  );
  final polygon = cv.VecVecPoint.fromVecPoint(points);
  final noise = cv.Mat.zeros(image.rows, image.cols, cv.MatType.CV_8UC3);
  try {
    for (var y = 0; y < image.rows; y += 24) {
      final start = cv.Point(0, y);
      final end = cv.Point(image.cols - 1, y + 22);
      cv.line(image, start, end, stripes, thickness: 5);
      start.dispose();
      end.dispose();
    }
    cv.fillPoly(image, polygon, white);
    cv.randn(noise, noiseMean, noiseStd);
    return cv.addWeighted(image, 1, noise, 1, 0);
  } finally {
    polygon.dispose();
    points.dispose();
    image.dispose();
    noise.dispose();
    for (final scalar in [background, stripes, white, noiseMean, noiseStd]) {
      scalar.dispose();
    }
  }
}
