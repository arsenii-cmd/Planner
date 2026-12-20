import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:opencv_dart/opencv_dart.dart' as cv;

import 'geometry.dart';

enum ScanFilter { enhanced, color, blackAndWhite, grayscale, original }

typedef ScanPhoto = ({List<math.Point<double>> corners, int width, int height});
typedef ScanEdit = ({
  String source,
  String output,
  List<math.Point<double>> corners,
  int turns,
  ScanFilter filter,
});

class UnreadableScanPhoto implements Exception {
  const UnreadableScanPhoto();
}

typedef PreviewFrame = ({
  TransferableTypedData luma,
  int width,
  int height,
  int rowStride,
  int pixelStride,
  int turns,
});
typedef DocumentDetection = ({
  List<math.Point<double>> corners,
  double confidence,
});

const liveDocumentThreshold = 0.43;

typedef PreviewDetection = ({
  List<math.Point<double>> corners,
  double confidence,
  Uint8List luminance,
  double aspect,
  int turns,
});

/// Reads only the Y plane, taking row padding and pixel stride into account.
PreviewDetection? detectPreviewFrame(PreviewFrame frame) {
  final bytes = frame.luma.materialize().asUint8List();
  final scale = math.min(1.0, 480 / math.max(frame.width, frame.height));
  final width = math.max(1, (frame.width * scale).round());
  final height = math.max(1, (frame.height * scale).round());
  final image = cv.Mat.zeros(height, width, cv.MatType.CV_8UC1);
  try {
    final pixels = image.data;
    for (var y = 0; y < height; y++) {
      final row = (y * frame.height ~/ height) * frame.rowStride;
      for (var x = 0; x < width; x++) {
        pixels[y * width + x] =
            bytes[row + (x * frame.width ~/ width) * frame.pixelStride];
      }
    }
    final result = _findDocument(image, live: true);
    if (result == null || result.confidence < liveDocumentThreshold) {
      return null;
    }
    final oriented = _rotate(image, frame.turns);
    try {
      return (
        corners: result.corners,
        confidence: result.confidence,
        luminance: _thumbnailLuma(oriented),
        aspect: oriented.cols / oriented.rows,
        turns: frame.turns,
      );
    } finally {
      if (!identical(oriented, image)) oriented.dispose();
    }
  } finally {
    image.dispose();
  }
}

/// Input and output paths belong to the app cache. Run with compute().
ScanPhoto prepareScanPhoto(
  (String input, String source, String output, PreviewDetection? preview) paths,
) {
  final photo = cv.imread(paths.$1); // OpenCV applies EXIF orientation.
  try {
    if (photo.isEmpty) throw const UnreadableScanPhoto();
    final source = _resizeToFit(photo, 3000);
    try {
      final corners =
          _matchingCorners(source, paths.$4) ?? detectDocument(source).corners;
      _writeJpeg(source, paths.$2, 96);
      _render(source, (
        source: paths.$2,
        output: paths.$3,
        corners: corners,
        turns: 0,
        filter: ScanFilter.enhanced,
      ));
      return (corners: corners, width: source.cols, height: source.rows);
    } finally {
      if (!identical(source, photo)) source.dispose();
    }
  } finally {
    photo.dispose();
  }
}

List<math.Point<double>>? _matchingCorners(
  cv.Mat photo,
  PreviewDetection? preview,
) {
  if (preview == null ||
      (photo.cols / photo.rows / preview.aspect - 1).abs() > 0.02) {
    return null;
  }
  final small = cv.resize(photo, (32, 32), interpolation: cv.INTER_AREA);
  final gray = cv.cvtColor(small, cv.COLOR_BGR2GRAY);
  try {
    final still = gray.data;
    final frame = preview.luminance;
    // Align brightness before comparing. If the scene has moved or the camera
    // changed field of view, use the full still-image detector.
    var brightnessDelta = 0.0;
    for (var i = 0; i < frame.length; i++) {
      brightnessDelta += still[i] - frame[i];
    }
    brightnessDelta /= frame.length;
    var error = 0.0;
    var changed = 0;
    for (var i = 0; i < frame.length; i++) {
      final difference = (still[i] - frame[i] - brightnessDelta).abs();
      error += difference;
      if (difference > 24) changed++;
    }
    if (error / frame.length > 9 || changed > frame.length * 0.08) return null;
    return orderCorners([
      for (final p in preview.corners) rotateCorner(p, preview.turns),
    ]);
  } finally {
    gray.dispose();
    small.dispose();
  }
}

Uint8List _thumbnailLuma(cv.Mat gray) {
  final small = cv.resize(gray, (32, 32), interpolation: cv.INTER_AREA);
  try {
    return Uint8List.fromList(small.data);
  } finally {
    small.dispose();
  }
}

void renderScanPhoto(ScanEdit edit) {
  final photo = cv.imread(edit.source);
  try {
    if (photo.isEmpty) throw const UnreadableScanPhoto();
    _render(photo, edit);
  } finally {
    photo.dispose();
  }
}

cv.Mat _resizeToFit(cv.Mat photo, int limit) {
  final scale = limit / math.max(photo.cols, photo.rows);
  if (scale >= 1) return photo;
  return cv.resize(photo, (
    math.max(1, (photo.cols * scale).round()),
    math.max(1, (photo.rows * scale).round()),
  ), interpolation: cv.INTER_AREA);
}

/// Corners are normalized, clockwise from TL. A still with no supported quad
/// starts at the editable inset frame and has zero detection confidence.
DocumentDetection detectDocument(cv.Mat photo) {
  final result = _findDocument(photo);
  return result != null && result.confidence >= 0.38
      ? result
      : (corners: insetCorners, confidence: 0);
}

DocumentDetection? _findDocument(cv.Mat photo, {bool live = false}) {
  final small = _resizeToFit(photo, 720);
  final mats = <cv.Mat>[if (!identical(small, photo)) small];
  cv.Mat keep(cv.Mat mat) {
    mats.add(mat);
    return mat;
  }

  try {
    final short = math.min(small.cols, small.rows);
    if (short < 32) return null;
    final gray = live ? small : keep(cv.cvtColor(small, cv.COLOR_BGR2GRAY));
    final luma = keep(cv.gaussianBlur(gray, (3, 3), 0));
    final scorer = _DocumentScorer(luma);
    final size = math.max(5, (short * 0.032).round() | 1);
    final kernel = keep(cv.getStructuringElement(cv.MORPH_RECT, (size, size)));
    final fine = keep(cv.getStructuringElement(cv.MORPH_RECT, (5, 5)));

    // Remove thin bright protrusions before bridging dark gaps. Reversing
    // these steps can fuse a cable or a textured background to the sheet.
    void regions(_DocumentScorer target, cv.Mat mask) {
      final opened = keep(cv.morphologyEx(mask, cv.MORPH_OPEN, kernel));
      final closed = keep(cv.morphologyEx(opened, cv.MORPH_CLOSE, kernel));
      target.considerContours(closed);
    }

    void segment(_DocumentScorer target, cv.Mat image) {
      final (otsu, binary) = cv.threshold(image, 0, 255, cv.THRESH_OTSU);
      regions(target, keep(binary));

      // Closing can join a nearby textured background to a page corner.
      // Use a wider opening on the Otsu mask without closing the gaps again.
      if ((target.best?.confidence ?? 0) < 0.9) {
        target.considerContours(
          keep(cv.morphologyEx(binary, cv.MORPH_OPEN, kernel, iterations: 2)),
        );
      }

      // On a two-tone background Otsu may separate the background colours.
      // Estimate paper white from the bright tail, suppressing narrow ink lines.
      final white = _paperLevel(image);
      if (white > otsu + 5 || target.best == null) {
        final bright = keep(
          cv.threshold(image, white.toDouble(), 255, cv.THRESH_BINARY).$2,
        );
        regions(target, keep(cv.morphologyEx(bright, cv.MORPH_CLOSE, fine)));
      }

      // A cast shadow can leave only part of the sheet above Otsu.
      if ((target.best?.confidence ?? 0) < 0.9) {
        regions(
          target,
          keep(cv.threshold(image, otsu * 0.78, 255, cv.THRESH_BINARY).$2),
        );
      }
    }

    final blur = keep(cv.gaussianBlur(luma, (5, 5), 0));
    segment(scorer, blur);
    if (!live && (scorer.best?.confidence ?? 0) < 0.9) {
      // The minimum BGR channel discounts saturated backgrounds even when
      // their luminance is close to the paper's.
      final blue = keep(cv.extractChannel(small, 0));
      final green = keep(cv.extractChannel(small, 1));
      final red = keep(cv.extractChannel(small, 2));
      final neutral = keep(cv.min(keep(cv.min(blue, green)), red));
      final smooth = keep(cv.gaussianBlur(neutral, (5, 5), 0));
      final color = _DocumentScorer(smooth);
      segment(color, smooth);
      if ((color.best?.confidence ?? 0) > (scorer.best?.confidence ?? 0)) {
        scorer.best = color.best;
      }
    }
    if ((scorer.best?.confidence ?? 0) < 0.85) {
      // Local edges survive lighting changes across the sheet.
      final edges = keep(cv.canny(blur, 9, 26, l2gradient: true));
      scorer.considerContours(
        keep(cv.morphologyEx(edges, cv.MORPH_CLOSE, fine)),
        edges: true,
      );
    }
    final best = scorer.best;
    if (best == null) return null;
    var corners = best.corners;
    if (!identical(small, photo)) {
      corners = [
        for (final p in corners)
          math.Point(
            (p.x + 0.5) * photo.cols / small.cols - 0.5,
            (p.y + 0.5) * photo.rows / small.rows - 0.5,
          ),
      ];
      final full = keep(cv.cvtColor(photo, cv.COLOR_BGR2GRAY));
      final sharp = _DocumentScorer(keep(cv.gaussianBlur(full, (3, 3), 0)));
      final radius = (4 * photo.cols / small.cols).ceil();
      corners = sharp.fit(corners, radius: radius)?.corners ?? corners;
    }
    return (
      corners: [
        for (final p in corners)
          math.Point(p.x / (photo.cols - 1), p.y / (photo.rows - 1)),
      ],
      confidence: best.confidence,
    );
  } finally {
    for (final mat in mats.reversed) {
      mat.dispose();
    }
  }
}

int _paperLevel(cv.Mat gray) {
  final histogram = List<int>.filled(256, 0);
  final pixels = gray.data;
  for (var i = 0; i < pixels.length; i += 4) {
    histogram[pixels[i]]++;
  }
  var remaining = pixels.length ~/ 40;
  for (var i = 255; i > 0; i--) {
    remaining -= histogram[i];
    if (remaining <= 0) return math.max(0, i - 12);
  }
  return 0;
}

typedef _Point = math.Point<double>;
typedef _Hit = ({double t, double offset, double weight});
typedef _Side = ({_Point start, _Point end, double support});

class _DocumentScorer {
  _DocumentScorer(cv.Mat gray)
    : width = gray.cols,
      height = gray.rows,
      luma = gray.data;

  final int width;
  final int height;
  final Uint8List luma;
  DocumentDetection? best;

  void considerContours(cv.Mat mask, {bool edges = false}) {
    final (contours, hierarchy) = cv.findContours(
      mask,
      edges ? cv.RETR_LIST : cv.RETR_EXTERNAL,
      cv.CHAIN_APPROX_SIMPLE,
    );
    try {
      for (final contour in contours) {
        final area = cv.contourArea(contour);
        if (area < width * height * 0.11 || area > width * height * 0.97) {
          continue;
        }
        final hullMat = cv.convexHull(contour);
        final hull = cv.VecPoint.fromMat(hullMat);
        try {
          if (hull.length < 4) continue;
          // Contract the hull to four sides even if a corner is missing.
          _consider(cv.approxPolyN(hull, 4, ensure_convex: false), area);
          // Inscribed alternative for protrusions such as hands and glare.
          final perimeter = cv.arcLength(hull, true);
          _consider(cv.approxPolyDP(hull, perimeter * 0.035, true), area);
        } finally {
          hull.dispose();
          hullMat.dispose();
        }
      }
    } finally {
      hierarchy.dispose();
      contours.dispose();
    }
  }

  void _consider(cv.VecPoint polygon, double area) {
    try {
      if (polygon.length != 4) return;
      final corners = orderCorners([
        for (final p in polygon) math.Point(p.x.toDouble(), p.y.toDouble()),
      ]);
      if (documentScore(corners, width, height) == null) return;
      final fill = area / polygonArea(corners);
      if (fill < 0.60 || fill > 1.25) return;
      final candidate = fit(
        corners,
        radius: math.max(4, (math.min(width, height) * 0.03).round()),
      );
      if (candidate != null && candidate.confidence > (best?.confidence ?? 0)) {
        best = candidate;
      }
    } finally {
      polygon.dispose();
    }
  }

  DocumentDetection? fit(List<_Point> quad, {required int radius}) {
    final lines = <_Side>[];
    var weakest = 1.0, total = 0.0;
    for (var i = 0; i < 4; i++) {
      final side = _fitSide(quad[i], quad[(i + 1) % 4], radius);
      if (side == null) return null;
      lines.add(side);
      weakest = math.min(weakest, side.support);
      total += side.support;
    }
    final corners = <_Point>[];
    for (var i = 0; i < 4; i++) {
      final a = lines[(i + 3) % 4], b = lines[i];
      final u = a.end - a.start, v = b.end - b.start;
      final d = b.start - a.start;
      final det = u.x * v.y - u.y * v.x;
      if (det.abs() < 0.2 * u.magnitude * v.magnitude) return null;
      final p = a.start + u * ((d.x * v.y - d.y * v.x) / det);
      if (p.x < 0 || p.y < 0 || p.x > width - 1 || p.y > height - 1) {
        return null;
      }
      corners.add(p);
    }
    final geometry = documentScore(corners, width, height);
    if (geometry == null) return null;
    return (
      corners: orderCorners(corners),
      confidence:
          0.4 * weakest +
          0.45 * total / 4 +
          0.15 * (geometry / 1.5).clamp(0, 1),
    );
  }

  // Search across the side along the dominant normal axis. This keeps
  // sampling on pixel centres, including for nearly diagonal documents.
  _Side? _fitSide(_Point a, _Point b, int radius) {
    final edge = b - a;
    final vertical = edge.y.abs() > edge.x.abs();
    final sign = (vertical ? -edge.y : edge.x).sign.toInt();
    final stride = vertical ? 1 : width;
    final limit = vertical ? width : height;
    final band = math.max(4, radius ~/ 2);
    const count = 40;
    final hits = <_Hit>[];
    for (var i = 0; i < count; i++) {
      final fraction = (i + 0.5) / count;
      final row = (vertical ? a.y + fraction * edge.y : a.x + fraction * edge.x)
          .round();
      if (row < 0 || row >= (vertical ? height : width)) continue;
      final t = vertical ? (row - a.y) / edge.y : (row - a.x) / edge.x;
      final center = vertical ? a.x + t * edge.x : a.y + t * edge.y;
      final start = math.max(band, center.round() - radius);
      final end = math.min(limit - 1 - band, center.round() + radius);
      final base = vertical ? row * width : row;
      var peak = 4;
      var position = -1;
      for (var j = start; j <= end; j++) {
        final k = base + j * stride;
        final delta = sign * (luma[k + stride] - luma[k - stride]);
        if (delta > peak) {
          peak = delta;
          position = j;
        }
      }
      if (position < 0) continue;
      final k = base + position * stride;
      // A thin line has a strong gradient but little sustained contrast.
      final contrast =
          sign * (luma[k + stride * band] - luma[k - stride * band]);
      if (contrast < 6) continue;
      // Subpixel peak of the parabola through three adjacent gradients.
      final left = sign * (luma[k] - luma[k - 2 * stride]);
      final right = sign * (luma[k + 2 * stride] - luma[k]);
      final curvature = 2 * peak - left - right;
      final shift = curvature > 0
          ? ((right - left) / (2 * curvature)).clamp(-0.5, 0.5)
          : 0.0;
      hits.add((
        t: t,
        offset: position + shift - center,
        weight: 0.65 + 0.35 * (contrast / 48).clamp(0, 1),
      ));
    }
    final line = _fitOffsets(hits, minimum: (count * 0.4).ceil());
    if (line == null) return null;
    final (:slope, :intercept, :support) = line;

    // Check polarity over the entire fitted side, including rejected hits.
    // On a checked cloth, the same grid line alternates light and dark.
    var contrast = 0;
    for (var i = 0; i < count; i++) {
      final t = (i + 0.5) / count;
      final offset = intercept + t * slope;
      final x = (a.x + t * edge.x + (vertical ? offset : 0)).round();
      final y = (a.y + t * edge.y + (vertical ? 0 : offset)).round();
      if (x < band || x >= width - band || y < band || y >= height - band) {
        continue;
      }
      final k = y * width + x;
      contrast +=
          sign *
          (luma[k + band * stride] - luma[k - band * stride]).clamp(-40, 40);
    }
    if (contrast < 5 * count) return null;
    final axis = vertical
        ? const math.Point(1.0, 0.0)
        : const math.Point(0.0, 1.0);
    return (
      start: a + axis * intercept,
      end: b + axis * (intercept + slope),
      support: support / count,
    );
  }

  static ({double slope, double intercept, double support})? _fitOffsets(
    List<_Hit> hits, {
    required int minimum,
  }) {
    if (hits.length < minimum) return null;

    // Deterministic two-point consensus, then least squares on inliers.
    // Fit normal offset as a function of distance along the original side.
    var bestCount = 0;
    var slope = 0.0, intercept = 0.0;
    for (var i = 0; i < hits.length; i += 3) {
      final p = hits[i];
      for (var j = hits.length - 1; j > i; j -= 3) {
        final q = hits[j];
        if (q.t - p.t < 0.3) break;
        final m = (q.offset - p.offset) / (q.t - p.t);
        final c = p.offset - m * p.t;
        var inliers = 0;
        for (final h in hits) {
          if ((h.offset - m * h.t - c).abs() <= 2) inliers++;
        }
        if (inliers > bestCount) {
          bestCount = inliers;
          slope = m;
          intercept = c;
        }
      }
    }
    if (bestCount < minimum) return null;
    var x = 0.0, y = 0.0, xx = 0.0, xy = 0.0, support = 0.0;
    for (final h in hits) {
      if ((h.offset - slope * h.t - intercept).abs() > 2) continue;
      x += h.t;
      y += h.offset;
      xx += h.t * h.t;
      xy += h.t * h.offset;
      support += h.weight;
    }
    slope = (bestCount * xy - x * y) / (bestCount * xx - x * x);
    intercept = (y - slope * x) / bestCount;
    return (slope: slope, intercept: intercept, support: support);
  }
}

void _render(cv.Mat photo, ScanEdit edit) {
  final points = [
    for (final p in edit.corners)
      math.Point(p.x * (photo.cols - 1), p.y * (photo.rows - 1)),
  ];
  final (width, height) = quadSize(points);
  final scale = math.min(1.0, 2000 / math.max(width, height));
  final w = math.max(2, (width * scale).round());
  final h = math.max(2, (height * scale).round());
  final dest = [(0.0, 0.0), (w - 1.0, 0.0), (w - 1.0, h - 1.0), (0.0, h - 1.0)];
  final from = cv.VecPoint2f.generate(
    4,
    (i) => cv.Point2f(points[i].x, points[i].y),
  );
  final to = cv.VecPoint2f.generate(
    4,
    (i) => cv.Point2f(dest[i].$1, dest[i].$2),
  );
  final transform = cv.getPerspectiveTransform2f(from, to);
  final flat = cv.warpPerspective(photo, transform, (
    w,
    h,
  ), borderMode: cv.BORDER_REPLICATE);
  final mats = [flat, transform];
  try {
    var result = flat;
    switch (edit.filter) {
      case ScanFilter.enhanced:
        result = _enhance(flat);
        mats.add(result);
      case ScanFilter.color:
        // A modest sharpening pass keeps text crisp after perspective resampling.
        final blur = cv.gaussianBlur(flat, (0, 0), 1.1);
        mats.add(blur);
        result = cv.addWeighted(flat, 1.25, blur, -0.25, 0);
        mats.add(result);
      case ScanFilter.blackAndWhite:
        final gray = cv.cvtColor(flat, cv.COLOR_BGR2GRAY);
        mats.add(gray);
        final blockSize = ((math.min(w, h) / 22).round().clamp(15, 91)) | 1;
        result = cv.adaptiveThreshold(
          gray,
          255,
          cv.ADAPTIVE_THRESH_GAUSSIAN_C,
          cv.THRESH_BINARY,
          blockSize,
          12,
        );
        mats.add(result);
      case ScanFilter.grayscale:
        result = cv.cvtColor(flat, cv.COLOR_BGR2GRAY);
        mats.add(result);
      case ScanFilter.original:
        break;
    }
    if (edit.turns != 0) {
      result = _rotate(result, edit.turns);
      mats.add(result);
    }
    _writeJpeg(result, edit.output, 85);
  } finally {
    from.dispose();
    to.dispose();
    for (final mat in mats.reversed) {
      mat.dispose();
    }
  }
}

cv.Mat _rotate(cv.Mat image, int turns) => switch (turns) {
  1 => cv.rotate(image, cv.ROTATE_90_CLOCKWISE),
  2 => cv.rotate(image, cv.ROTATE_180),
  3 => cv.rotate(image, cv.ROTATE_90_COUNTERCLOCKWISE),
  _ => image,
};

cv.Mat _enhance(cv.Mat image) {
  final small = _resizeToFit(image, 320);
  final mats = <cv.Mat>[if (!identical(small, image)) small];
  cv.Mat keep(cv.Mat mat) {
    mats.add(mat);
    return mat;
  }

  try {
    final gray = keep(cv.cvtColor(small, cv.COLOR_BGR2GRAY));
    final window = (math.min(small.cols, small.rows) ~/ 9).clamp(7, 39) | 1;
    final kernel = keep(
      cv.getStructuringElement(cv.MORPH_RECT, (window, window)),
    );
    final closed = keep(cv.morphologyEx(gray, cv.MORPH_CLOSE, kernel));
    final smooth = keep(cv.gaussianBlur(closed, (0, 0), window / 4));
    final background = keep(cv.resize(smooth, (image.cols, image.rows)));
    // Use the same illumination estimate for B, G and R to preserve ink hues.
    final safe = keep(background.convertTo(cv.MatType.CV_32FC1, beta: 1));
    final illumination = keep(cv.cvtColor(safe, cv.COLOR_GRAY2BGR));
    final linear = keep(image.convertTo(cv.MatType.CV_32FC3));
    final corrected = keep(
      cv.divide(linear, illumination, scale: 262, dtype: cv.MatType.CV_8U),
    );
    final blur = keep(cv.gaussianBlur(corrected, (0, 0), 1.0));
    return cv.addWeighted(corrected, 1.2, blur, -0.2, 0);
  } finally {
    for (final mat in mats.reversed) {
      mat.dispose();
    }
  }
}

void _writeJpeg(cv.Mat image, String path, int quality) {
  final params = cv.VecI32.fromList([cv.IMWRITE_JPEG_QUALITY, quality]);
  try {
    final (ok, bytes) = cv.imencode('.jpg', image, params: params);
    if (!ok) throw const UnreadableScanPhoto();
    File(path).writeAsBytesSync(bytes);
  } finally {
    params.dispose();
  }
}
