// Synthetic scanner scenes with exact ground truth: a sheet of paper (plain, text, grid,
// ruled) warped into a known quadrilateral and composited onto a background, plus the
// usual troubles of real photos (low contrast, patterns, shadows, glare, fingers, cables,
// blur, low light, strong perspective). Deterministic per (kind, seed).
//
// Written by the reviewer as an acceptance suite for the page detector; the detector must
// not be tuned by editing this file.
import 'dart:math' as math;

import 'package:opencv_dart/opencv_dart.dart' as cv;

const sceneWidth = 720;
const sceneHeight = 960;

class SyntheticScene {
  SyntheticScene(this.name, this.image, this.corners, {required this.minIoU, this.hasPage = true});

  final String name;
  final cv.Mat image; // BGR, sceneWidth x sceneHeight
  /// Ground-truth corners, normalised like detectDocument (x / (w - 1), y / (h - 1)), TL TR BR BL.
  final List<math.Point<double>> corners;
  final double minIoU;
  final bool hasPage;
}

/// Kinds and the IoU each must reach. Hard scenes get a slightly lower bar.
const sceneKinds = <String, double>{
  'dark_wood': 0.92,
  'grid_on_dark_desk': 0.92,
  'ruled_on_gray': 0.92,
  'cloth_pattern': 0.90,
  'colored_bg': 0.92,
  'white_table': 0.85,
  'beige_bg': 0.85,
  'shadow': 0.87,
  'glare': 0.87,
  'finger': 0.85,
  'cables': 0.90,
  'strong_perspective': 0.90,
  'rotated': 0.90,
  'small_sheet': 0.88,
  'large_sheet': 0.90,
  'low_light': 0.85,
  'blur': 0.88,
  'dense_table': 0.90, // printed table + dense handwriting (real school worksheet)
  'phone_shadow': 0.87, // dense page with the phone's soft shadow lying across it
  'speckle_floor': 0.88, // dense page half over a speckled carpet
  'no_page': 0, // negative: no document in the frame
};

SyntheticScene buildScene(String kind, int seed) {
  final rnd = math.Random(seed * 7919 + kind.hashCode % 1000);
  final minIoU = sceneKinds[kind]!;
  final w = sceneWidth, h = sceneHeight;

  // ---- background ----
  cv.Mat bg;
  switch (kind) {
    case 'white_table':
      bg = _solid(w, h, _jitter(rnd, 218, 6));
      _vignette(bg, rnd, 0.10);
    case 'beige_bg':
      bg = _solid(w, h, [175 + rnd.nextInt(15), 200 + rnd.nextInt(12), 215 + rnd.nextInt(10)]);
      _vignette(bg, rnd, 0.12);
    case 'cloth_pattern' || 'no_page' when kind == 'cloth_pattern' || seed.isEven:
      bg = _checker(w, h, rnd);
    case 'colored_bg':
      final palette = [
        [140, 70, 20],
        [40, 120, 40],
        [60, 40, 150],
        [120, 100, 30],
      ];
      bg = _solid(w, h, palette[rnd.nextInt(palette.length)]);
      _vignette(bg, rnd, 0.2);
    case 'ruled_on_gray':
      bg = _solid(w, h, _jitter(rnd, 120, 15));
      _vignette(bg, rnd, 0.2);
    default:
      bg = _wood(w, h, rnd);
  }
  if (kind == 'speckle_floor') {
    bg.dispose();
    bg = _solid(w, h, _jitter(rnd, 45, 8));
    final floor1 = cv.Mat.zeros(h, w, cv.MatType.CV_8UC1);
    cv.randu(floor1, cv.Scalar.all(60), cv.Scalar.all(200));
    final floor = cv.cvtColor(floor1, cv.COLOR_GRAY2BGR); // gray carpet speckle, like the real one
    floor1.dispose();
    final coarse = cv.resize(cv.resize(floor, (w ~/ 3, h ~/ 3), interpolation: cv.INTER_NEAREST), (w, h),
        interpolation: cv.INTER_NEAREST);
    final split = (h * (0.55 + rnd.nextDouble() * 0.15)).round();
    final roi = cv.Mat.zeros(h, w, cv.MatType.CV_8UC1);
    cv.fillPoly(roi, cv.VecVecPoint.fromList([[cv.Point(0, split), cv.Point(w, split - 80 + rnd.nextInt(160)), cv.Point(w, h), cv.Point(0, h)]]), cv.Scalar.all(255));
    coarse.copyTo(bg, mask: roi);
    for (final m in [floor, coarse, roi]) {
      m.dispose();
    }
  }
  if (kind == 'dense_table' || kind == 'phone_shadow') {
    bg.dispose();
    bg = _solid(w, h, _jitter(rnd, 40, 8));
    _stripes(bg, rnd, 25, 6);
  }
  if (kind == 'grid_on_dark_desk' || kind == 'cables') {
    final desk = _solid(w, h, _jitter(rnd, 38, 6));
    bg.dispose();
    bg = desk;
    _stripes(bg, rnd, 40, 8);
  }

  if (kind == 'no_page') {
    _cables(bg, rnd, 2);
    _noise(bg, rnd, 6);
    return SyntheticScene('$kind#$seed', bg, const [], minIoU: 0, hasPage: false);
  }

  // ---- target quad ----
  final area = switch (kind) {
    'small_sheet' => 0.18 + rnd.nextDouble() * 0.06,
    'large_sheet' => 0.66 + rnd.nextDouble() * 0.08,
    'rotated' => 0.24 + rnd.nextDouble() * 0.10, // a rotated A4 needs room inside a 3:4 frame
    _ => 0.32 + rnd.nextDouble() * 0.22,
  };
  final angle = switch (kind) {
    'rotated' => (25 + rnd.nextDouble() * 15) * (rnd.nextBool() ? 1 : -1),
    'large_sheet' => (rnd.nextDouble() - 0.5) * 4,
    _ => (rnd.nextDouble() - 0.5) * 16,
  };
  final perspective = kind == 'strong_perspective' ? 0.55 + rnd.nextDouble() * 0.1 : 0.85 + rnd.nextDouble() * 0.15;
  final quad = _placeQuad(w, h, rnd, area, angle, perspective);

  // ---- sheet ----
  final sheet = _sheet(kind, rnd);
  final warped = _warpInto(sheet, quad, w, h);
  sheet.dispose();
  warped.image.copyTo(bg, mask: warped.mask);
  warped.image.dispose();
  warped.mask.dispose();
  // slight anti-aliasing of the pasted edge
  final soft = cv.gaussianBlur(bg, (3, 3), 0.8);
  bg.dispose();
  bg = soft;

  // ---- troubles ----
  switch (kind) {
    case 'white_table':
      _softShadowBand(bg, quad, rnd, 0.10);
    case 'shadow':
      _shadow(bg, w, h, rnd, 0.45);
    case 'phone_shadow':
      _blobShadow(bg, quad, rnd);
    case 'glare':
      _glare(bg, quad, rnd);
    case 'finger':
      _finger(bg, quad, rnd);
    case 'cables' || 'grid_on_dark_desk':
      _cables(bg, rnd, kind == 'cables' ? 3 : 1, avoid: quad);
    case 'low_light':
      final dark = cv.convertScaleAbs(bg, alpha: 0.33, beta: 4);
      bg.dispose();
      bg = dark;
    case 'blur':
      final blurred = cv.gaussianBlur(bg, (11, 11), 3.2);
      bg.dispose();
      bg = blurred;
  }
  _noise(bg, rnd, kind == 'low_light' ? 9 : 4);

  final corners = [
    for (final p in quad) math.Point(p.x / (w - 1), p.y / (h - 1)),
  ];
  return SyntheticScene('$kind#$seed', bg, corners, minIoU: minIoU);
}

// ---------------------------------------------------------------- helpers

List<int> _jitter(math.Random rnd, int v, int spread) {
  final d = rnd.nextInt(spread * 2 + 1) - spread;
  return [v + d, v + d, v + d];
}

cv.Mat _solid(int w, int h, List<int> bgr) =>
    cv.Mat.fromScalar(h, w, cv.MatType.CV_8UC3, cv.Scalar(bgr[0].toDouble(), bgr[1].toDouble(), bgr[2].toDouble()));

void _vignette(cv.Mat img, math.Random rnd, double strength) {
  final mask = cv.Mat.zeros(img.rows, img.cols, cv.MatType.CV_8UC1);
  cv.circle(
    mask,
    cv.Point((img.cols * (0.3 + rnd.nextDouble() * 0.4)).round(), (img.rows * (0.3 + rnd.nextDouble() * 0.4)).round()),
    (img.rows * 0.45).round(),
    cv.Scalar.all(255),
    thickness: -1,
  );
  final blurred = cv.gaussianBlur(mask, (0, 0), img.rows * 0.25);
  _multiplyByMask(img, blurred, 1 - strength, 1.0);
  mask.dispose();
  blurred.dispose();
}

/// img *= lo + (hi - lo) * mask / 255, per pixel.
void _multiplyByMask(cv.Mat img, cv.Mat mask1, double lo, double hi) {
  final f = cv.convertScaleAbs(mask1, alpha: (hi - lo) * 255 / 255, beta: lo * 255);
  final f3 = cv.cvtColor(f, cv.COLOR_GRAY2BGR);
  final out = cv.multiply(img, f3, scale: 1 / 255);
  out.copyTo(img);
  f.dispose();
  f3.dispose();
  out.dispose();
}

cv.Mat _wood(int w, int h, math.Random rnd) {
  final base = [40 + rnd.nextInt(25), 60 + rnd.nextInt(25), 90 + rnd.nextInt(30)];
  final img = _solid(w, h, base);
  _stripes(img, rnd, 55, 18);
  final out = cv.gaussianBlur(img, (7, 7), 2);
  img.dispose();
  return out;
}

void _stripes(cv.Mat img, math.Random rnd, int count, int amp) {
  for (var i = 0; i < count; i++) {
    final y = rnd.nextInt(img.rows);
    final dy = rnd.nextInt(40) - 20;
    final v = rnd.nextInt(amp * 2) - amp;
    final line = cv.Mat.zeros(img.rows, img.cols, cv.MatType.CV_8UC3);
    cv.line(line, cv.Point(0, y), cv.Point(img.cols, y + dy), cv.Scalar.all(v.abs().toDouble()),
        thickness: 1 + rnd.nextInt(6));
    final r = v < 0 ? cv.subtract(img, line) : cv.add(img, line);
    r.copyTo(img);
    r.dispose();
    line.dispose();
  }
}

cv.Mat _checker(int w, int h, math.Random rnd) {
  final a = [rnd.nextInt(255), rnd.nextInt(255), rnd.nextInt(255)];
  final b = [rnd.nextInt(255), rnd.nextInt(255), rnd.nextInt(255)];
  final img = _solid(w, h, a);
  final size = 22 + rnd.nextInt(30);
  for (var y = 0; y < h; y += size) {
    for (var x = (y ~/ size).isEven ? 0 : size; x < w; x += size * 2) {
      cv.rectangle(img, cv.Rect(x, y, size, size),
          cv.Scalar(b[0].toDouble(), b[1].toDouble(), b[2].toDouble()), thickness: -1);
    }
  }
  // diagonal stripes on top for extra edges
  for (var k = -h; k < w; k += size * 3) {
    cv.line(img, cv.Point(k, 0), cv.Point(k + h, h), cv.Scalar.all(rnd.nextInt(255).toDouble()), thickness: 3);
  }
  return img;
}

List<math.Point<double>> _placeQuad(int w, int h, math.Random rnd, double area, double angleDeg, double perspective) {
  for (var attempt = 0; attempt < 200; attempt++) {
    final sheetH = math.sqrt(area * w * h * 1.414);
    final sheetW = sheetH / 1.414;
    final cx = w * (0.35 + rnd.nextDouble() * 0.3);
    final cy = h * (0.35 + rnd.nextDouble() * 0.3);
    final topScale = perspective; // top edge narrower: looking at the sheet from its bottom
    final local = [
      math.Point(-sheetW / 2 * topScale, -sheetH / 2 * (0.9 + 0.1 * perspective)),
      math.Point(sheetW / 2 * topScale, -sheetH / 2 * (0.9 + 0.1 * perspective)),
      math.Point(sheetW / 2, sheetH / 2),
      math.Point(-sheetW / 2, sheetH / 2),
    ];
    final a = angleDeg * math.pi / 180;
    final quad = [
      for (final p in local)
        math.Point(cx + p.x * math.cos(a) - p.y * math.sin(a), cy + p.x * math.sin(a) + p.y * math.cos(a)),
    ];
    final margin = 0.03;
    if (quad.every((p) => p.x > w * margin && p.x < w * (1 - margin) && p.y > h * margin && p.y < h * (1 - margin))) {
      return quad;
    }
  }
  throw StateError('cannot place quad');
}

cv.Mat _sheet(String kind, math.Random rnd) {
  const sw = 600, sh = 848;
  final paper = 236 + rnd.nextInt(16);
  final tint = rnd.nextInt(6);
  final img = _solid(sw, sh, [paper - tint, paper, paper]);
  final style = switch (kind) {
    'grid_on_dark_desk' => 'grid',
    'ruled_on_gray' => 'ruled',
    'dense_table' || 'phone_shadow' || 'speckle_floor' => 'table',
    _ => ['plain', 'text', 'grid', 'ruled'][rnd.nextInt(4)],
  };
  if (style == 'grid') {
    for (var x = 20; x < sw; x += 28) {
      cv.line(img, cv.Point(x, 0), cv.Point(x, sh), cv.Scalar.all(175), thickness: 1);
    }
    for (var y = 20; y < sh; y += 28) {
      cv.line(img, cv.Point(0, y), cv.Point(sw, y), cv.Scalar.all(175), thickness: 1);
    }
  } else if (style == 'ruled') {
    for (var y = 70; y < sh; y += 30) {
      cv.line(img, cv.Point(0, y), cv.Point(sw, y), cv.Scalar(200, 170, 150), thickness: 1);
    }
    cv.line(img, cv.Point(70, 0), cv.Point(70, sh), cv.Scalar(120, 120, 220), thickness: 2);
  }
  if (style == 'table') {
    // bold printed table: header row and 4 columns, dark lines
    final left = 40, right = sw - 40, top = 60, bottom = sh - 40;
    cv.rectangle(img, cv.Rect(left, top, right - left, bottom - top), cv.Scalar.all(40), thickness: 3);
    for (final f in [0.18, 0.45, 0.72]) {
      final x = (left + (right - left) * f).round();
      cv.line(img, cv.Point(x, top), cv.Point(x, bottom), cv.Scalar.all(40), thickness: 2);
    }
    for (final f in [0.12, 0.38, 0.65]) {
      final y = (top + (bottom - top) * f).round();
      cv.line(img, cv.Point(left, y), cv.Point(right, y), cv.Scalar.all(40), thickness: 2);
    }
    // dense handwriting filling the cells
    for (var y = top + 12; y < bottom - 8; y += 13) {
      var x = left + 8;
      while (x < right - 20) {
        final len = 6 + rnd.nextInt(28);
        cv.line(img, cv.Point(x, y), cv.Point(math.min(x + len, right - 8), y + rnd.nextInt(7) - 3),
            cv.Scalar(90.0 + rnd.nextInt(50), 60.0 + rnd.nextInt(40), 50.0 + rnd.nextInt(40)), thickness: 2);
        x += len + 3 + rnd.nextInt(8);
      }
    }
    // printed title above the table
    for (var x = 60; x < sw - 80; x += 14) {
      cv.line(img, cv.Point(x, 30), cv.Point(x + 9, 30), cv.Scalar.all(30), thickness: 3);
    }
  }
  if (style != 'plain' && style != 'table') {
    // "handwriting": rows of short dark strokes
    for (var y = 90; y < sh - 60; y += 30) {
      var x = 90;
      while (x < sw - 60 && rnd.nextDouble() > 0.05) {
        final len = 12 + rnd.nextInt(50);
        cv.line(img, cv.Point(x, y - 6), cv.Point(math.min(x + len, sw - 50), y - 6 + rnd.nextInt(4) - 2),
            cv.Scalar(70.0 + rnd.nextInt(40), 40.0 + rnd.nextInt(30), 30.0 + rnd.nextInt(30)),
            thickness: 2);
        x += len + 8 + rnd.nextInt(14);
      }
    }
  }
  return img;
}

({cv.Mat image, cv.Mat mask}) _warpInto(cv.Mat sheet, List<math.Point<double>> quad, int w, int h) {
  final src = cv.VecPoint.fromList([
    cv.Point(0, 0),
    cv.Point(sheet.cols - 1, 0),
    cv.Point(sheet.cols - 1, sheet.rows - 1),
    cv.Point(0, sheet.rows - 1),
  ]);
  final dst = cv.VecPoint.fromList([for (final p in quad) cv.Point(p.x.round(), p.y.round())]);
  final m = cv.getPerspectiveTransform(src, dst);
  final image = cv.warpPerspective(sheet, m, (w, h));
  final ones = cv.Mat.fromScalar(sheet.rows, sheet.cols, cv.MatType.CV_8UC1, cv.Scalar.all(255));
  final mask = cv.warpPerspective(ones, m, (w, h), flags: cv.INTER_NEAREST);
  ones.dispose();
  m.dispose();
  src.dispose();
  dst.dispose();
  return (image: image, mask: mask);
}

void _softShadowBand(cv.Mat img, List<math.Point<double>> quad, math.Random rnd, double strength) {
  // a faint cast shadow next to one side of the sheet (makes white-on-white edges uneven)
  final i = rnd.nextInt(4);
  final a = quad[i], b = quad[(i + 1) % 4];
  final mask = cv.Mat.zeros(img.rows, img.cols, cv.MatType.CV_8UC1);
  cv.line(mask, cv.Point(a.x.round(), a.y.round()), cv.Point(b.x.round(), b.y.round()), cv.Scalar.all(255),
      thickness: 18);
  final blurred = cv.gaussianBlur(mask, (0, 0), 9);
  final inv = cv.convertScaleAbs(blurred, alpha: -strength, beta: 255);
  final inv3 = cv.cvtColor(inv, cv.COLOR_GRAY2BGR);
  final out = cv.multiply(img, inv3, scale: 1 / 255);
  out.copyTo(img);
  for (final m in [mask, blurred, inv, inv3, out]) {
    m.dispose();
  }
}

void _shadow(cv.Mat img, int w, int h, math.Random rnd, double strength) {
  final mask = cv.Mat.zeros(h, w, cv.MatType.CV_8UC1);
  final x0 = (w * (0.3 + rnd.nextDouble() * 0.4)).round();
  final poly = cv.VecVecPoint.fromList([
    [cv.Point(x0, 0), cv.Point(w, 0), cv.Point(w, h), cv.Point(x0 - (rnd.nextInt(200) - 100), h)],
  ]);
  cv.fillPoly(mask, poly, cv.Scalar.all(255));
  final blurred = cv.gaussianBlur(mask, (0, 0), 25);
  final inv = cv.convertScaleAbs(blurred, alpha: -strength, beta: 255);
  final inv3 = cv.cvtColor(inv, cv.COLOR_GRAY2BGR);
  final out = cv.multiply(img, inv3, scale: 1 / 255);
  out.copyTo(img);
  for (final m in [mask, blurred, inv, inv3, out]) {
    m.dispose();
  }
  poly.dispose();
}

void _glare(cv.Mat img, List<math.Point<double>> quad, math.Random rnd) {
  final i = rnd.nextInt(4);
  final a = quad[i], b = quad[(i + 1) % 4];
  final t = 0.3 + rnd.nextDouble() * 0.4;
  final c = cv.Point((a.x + (b.x - a.x) * t).round(), (a.y + (b.y - a.y) * t).round());
  final layer = cv.Mat.zeros(img.rows, img.cols, cv.MatType.CV_8UC3);
  cv.ellipse(layer, c, cv.Point(70 + rnd.nextInt(40), 40 + rnd.nextInt(25)), rnd.nextDouble() * 180, 0, 360,
      cv.Scalar.all(150), thickness: -1);
  final blurred = cv.gaussianBlur(layer, (0, 0), 18);
  final out = cv.add(img, blurred);
  out.copyTo(img);
  for (final m in [layer, blurred, out]) {
    m.dispose();
  }
}

void _finger(cv.Mat img, List<math.Point<double>> quad, math.Random rnd) {
  // a finger pressing on one side (covers a short piece of the edge, not a corner)
  final i = rnd.nextInt(4);
  final a = quad[i], b = quad[(i + 1) % 4];
  final t = 0.35 + rnd.nextDouble() * 0.3;
  final px = a.x + (b.x - a.x) * t, py = a.y + (b.y - a.y) * t;
  // outward normal
  final cx = quad.map((p) => p.x).reduce((x, y) => x + y) / 4, cy = quad.map((p) => p.y).reduce((x, y) => x + y) / 4;
  var nx = px - cx, ny = py - cy;
  final n = math.sqrt(nx * nx + ny * ny);
  nx /= n;
  ny /= n;
  final center = cv.Point((px + nx * 60).round(), (py + ny * 60).round());
  final angle = math.atan2(ny, nx) * 180 / math.pi;
  cv.ellipse(img, center, cv.Point(110, 28), angle, 0, 360, cv.Scalar(110, 150, 205), thickness: -1);
}

void _cables(cv.Mat img, math.Random rnd, int count, {List<math.Point<double>>? avoid}) {
  for (var k = 0; k < count; k++) {
    final pts = <cv.Point>[];
    var x = rnd.nextDouble() * img.cols, y = rnd.nextBool() ? 0.0 : img.rows.toDouble();
    var dir = y == 0 ? math.pi / 2 : -math.pi / 2;
    for (var s = 0; s < 40; s++) {
      dir += (rnd.nextDouble() - 0.5) * 0.35;
      x += math.cos(dir) * 30;
      y += math.sin(dir) * 30;
      pts.add(cv.Point(x.round(), y.round()));
    }
    final light = rnd.nextBool();
    final poly = cv.VecVecPoint.fromList([pts]);
    cv.polylines(img, poly, false, light ? cv.Scalar.all(225) : cv.Scalar.all(20), thickness: 5 + rnd.nextInt(5));
    poly.dispose();
  }
}

void _noise(cv.Mat img, math.Random rnd, double std) {
  final n = cv.Mat.zeros(img.rows, img.cols, cv.MatType.CV_8UC3);
  cv.randn(n, cv.Scalar.all(std * 2), cv.Scalar.all(std));
  final added = cv.add(img, n);
  final offset = cv.Mat.fromScalar(img.rows, img.cols, cv.MatType.CV_8UC3, cv.Scalar.all(std * 2));
  final out = cv.subtract(added, offset);
  out.copyTo(img);
  for (final m in [n, added, offset, out]) {
    m.dispose();
  }
}

void _blobShadow(cv.Mat img, List<math.Point<double>> quad, math.Random rnd) {
  // the phone's own soft shadow: a big rounded dark blob lying across the middle of the sheet
  final cx = quad.map((p) => p.x).reduce((a, b) => a + b) / 4;
  final cy = quad.map((p) => p.y).reduce((a, b) => a + b) / 4;
  final mask = cv.Mat.zeros(img.rows, img.cols, cv.MatType.CV_8UC1);
  cv.ellipse(mask, cv.Point((cx + rnd.nextInt(160) - 80).round(), (cy + rnd.nextInt(200) - 100).round()),
      cv.Point(220 + rnd.nextInt(80), 120 + rnd.nextInt(60)), rnd.nextDouble() * 180, 0, 360, cv.Scalar.all(255),
      thickness: -1);
  final blurred = cv.gaussianBlur(mask, (0, 0), 35);
  final inv = cv.convertScaleAbs(blurred, alpha: -0.4, beta: 255);
  final inv3 = cv.cvtColor(inv, cv.COLOR_GRAY2BGR);
  final out = cv.multiply(img, inv3, scale: 1 / 255);
  out.copyTo(img);
  for (final m in [mask, blurred, inv, inv3, out]) {
    m.dispose();
  }
}
