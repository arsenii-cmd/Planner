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
  final smaller = _resizeToFit(photo, 1000);
  final mats = <cv.Mat>[if (!identical(smaller, photo)) smaller];
  cv.Mat keep(cv.Mat mat) {
    mats.add(mat);
    return mat;
  }

  try {
    final width = smaller.cols;
    final height = smaller.rows;
    if (math.min(width, height) < 32) return null;
    final gray = live ? smaller : keep(cv.cvtColor(smaller, cv.COLOR_BGR2GRAY));
    final luma = keep(cv.gaussianBlur(gray, (3, 3), 0));
    final scorer = _DocumentScorer(luma);
    final openedKernel = keep(cv.getStructuringElement(cv.MORPH_RECT, (3, 3)));
    final closedKernel = keep(cv.getStructuringElement(cv.MORPH_RECT, (7, 7)));
    final regionBlur = keep(cv.gaussianBlur(gray, (7, 7), 0));
    final (otsu, binary) = cv.threshold(
      regionBlur,
      0,
      255,
      cv.THRESH_BINARY | cv.THRESH_OTSU,
    );
    keep(binary);
    for (final offset in [0, -16, 18]) {
      final mask = offset == 0
          ? binary
          : keep(
              cv
                  .threshold(
                    regionBlur,
                    (otsu + offset).clamp(0, 255),
                    255,
                    cv.THRESH_BINARY,
                  )
                  .$2,
            );
      final opened = keep(cv.morphologyEx(mask, cv.MORPH_OPEN, openedKernel));
      final closed = keep(
        cv.morphologyEx(opened, cv.MORPH_CLOSE, closedKernel),
      );
      scorer.considerContours(closed, region: true);
    }

    final smooth = live
        ? regionBlur
        : keep(cv.bilateralFilter(gray, 7, 45, 45));
    final median = _median(smooth);
    final maps = [
      keep(cv.canny(smooth, median * 0.42, median * 0.95, l2gradient: true)),
      keep(cv.canny(smooth, 9, 26, l2gradient: true)),
      keep(
        cv.adaptiveThreshold(
          smooth,
          255,
          cv.ADAPTIVE_THRESH_GAUSSIAN_C,
          cv.THRESH_BINARY_INV,
          31,
          4,
        ),
      ),
    ];
    if (!live) {
      final hsv = keep(cv.cvtColor(smaller, cv.COLOR_BGR2HSV));
      final saturation = keep(cv.extractChannel(hsv, 1));
      final softSaturation = keep(cv.gaussianBlur(saturation, (5, 5), 0));
      maps.add(keep(cv.canny(softSaturation, 10, 30, l2gradient: true)));
    }
    for (final map in maps) {
      final closed = keep(cv.morphologyEx(map, cv.MORPH_CLOSE, closedKernel));
      final edges = keep(cv.dilate(closed, openedKernel));
      scorer.considerContours(edges, region: false);
    }
    final best = scorer.best;
    if (best == null) return null;
    final corners = [
      for (final p in best.corners)
        math.Point(
          (p.x / (width - 1)).clamp(0.0, 1.0),
          (p.y / (height - 1)).clamp(0.0, 1.0),
        ),
    ];
    return isConvexQuad(corners)
        ? (corners: corners, confidence: best.confidence)
        : null;
  } finally {
    for (final mat in mats.reversed) {
      mat.dispose();
    }
  }
}

class _DocumentScorer {
  _DocumentScorer(cv.Mat gray)
    : width = gray.cols,
      height = gray.rows,
      luma = gray.data,
      radius = (math.min(gray.cols, gray.rows) * 0.012).clamp(3.0, 9.0);

  final int width;
  final int height;
  final Uint8List luma;
  final double radius;
  DocumentDetection? best;

  void considerContours(cv.Mat mask, {required bool region}) {
    final (contours, hierarchy) = cv.findContours(
      mask,
      region ? cv.RETR_EXTERNAL : cv.RETR_LIST,
      cv.CHAIN_APPROX_SIMPLE,
    );
    try {
      for (final contour in contours) {
        final area = cv.contourArea(contour);
        if (area < width * height * 0.12 || area > width * height * 0.97) {
          continue;
        }
        if (region) {
          final hullMat = cv.convexHull(contour);
          final hull = cv.VecPoint.fromMat(hullMat);
          try {
            _considerPolygon(hull, area, fitHull: true);
          } finally {
            hull.dispose();
            hullMat.dispose();
          }
        } else {
          _considerPolygon(contour, area, fitHull: false);
        }
      }
    } finally {
      hierarchy.dispose();
      contours.dispose();
    }
  }

  void _considerPolygon(
    cv.VecPoint curve,
    double area, {
    required bool fitHull,
  }) {
    if (curve.length < 4) return;
    final perimeter = cv.arcLength(curve, true);
    var found = false;
    for (final epsilon in [0.009, 0.017, 0.028, 0.045]) {
      final quad = cv.approxPolyDP(curve, perimeter * epsilon, true);
      try {
        if (quad.length == 4 && cv.isContourConvex(quad)) {
          found = _considerQuad(quad, area);
          if (found) break;
        }
      } finally {
        quad.dispose();
      }
    }
    if (fitHull && !found) {
      // Contract the convex hull to four dominant sides, minimizing added area.
      final fitted = cv.approxPolyN(curve, 4, ensure_convex: false);
      try {
        if (fitted.length == 4) _considerQuad(fitted, area);
      } finally {
        fitted.dispose();
      }
    }
  }

  bool _considerQuad(cv.VecPoint polygon, double contourArea) {
    final corners = orderCorners([
      for (final p in polygon) math.Point(p.x.toDouble(), p.y.toDouble()),
    ]);
    final geometry = documentScore(corners, width, height);
    if (geometry == null) return false;
    final rectangularity = contourArea / polygonArea(corners);
    if (rectangularity < 0.62 || rectangularity > 1.25) return false;
    var weakestGradient = double.infinity;
    var weakestContrast = double.infinity;
    var contrast = 0.0;
    var alignment = 0.0;
    var border = 0.0;
    for (var i = 0; i < 4; i++) {
      final side = _side(corners[i], corners[(i + 1) % 4]);
      if (side == null) return false;
      weakestGradient = math.min(weakestGradient, side.gradient);
      weakestContrast = math.min(weakestContrast, side.contrast.abs());
      contrast += side.contrast;
      alignment += side.alignment;
      border += side.border;
    }
    final confidence =
        0.28 * (weakestGradient / 18).clamp(0, 1) +
        0.18 * (contrast / (4 * 53)).clamp(0, 1) +
        0.13 * (weakestContrast / 28).clamp(0, 1) +
        0.19 * alignment / 4 +
        0.13 * (1 - (1 - rectangularity).abs()) +
        0.09 * ((geometry - 0.45) / 0.95).clamp(0, 1) -
        0.10 * border;
    if (confidence > (best?.confidence ?? 0)) {
      best = (corners: corners, confidence: confidence);
    }
    return confidence >= 0.38;
  }

  ({double gradient, double contrast, double alignment, double border})? _side(
    math.Point<double> a,
    math.Point<double> b,
  ) {
    final edge = b - a;
    final inward = math.Point(-edge.y, edge.x) * (1 / edge.magnitude);
    const samples = 24;
    var valid = 0;
    var supported = 0;
    var gradient = 0.0;
    var centeredGradient = 0.0;
    var contrast = 0.0;
    for (var i = 0; i < samples; i++) {
      final point = a + edge * (0.08 + 0.84 * (i + 0.5) / samples);
      final near = inward * (radius * 1.35);
      final far = inward * (radius * 2.0);
      final outside = _read(point - far);
      final inside = _read(point + far);
      if (outside == null || inside == null) continue;
      valid++;
      contrast +=
          (inside + _read(point + near)! - outside - _read(point - near)!) / 2;
      var peak = 0;
      var centered = 0;
      for (var offset = -radius.round(); offset <= radius.round(); offset++) {
        final before = _read(point + inward * (offset - 1.5));
        final after = _read(point + inward * (offset + 1.5));
        if (before == null || after == null) continue;
        final delta = (after - before).abs();
        peak = math.max(peak, delta);
        if (offset.abs() <= radius * 0.45) centered = math.max(centered, delta);
      }
      gradient += peak.clamp(0, 50);
      centeredGradient += centered.clamp(0, 50);
      if (peak >= 4) supported++;
    }
    // Each side needs measurable support across its length, plus room for a
    // band on either side. An edge running along the frame cannot qualify.
    if (valid < 15 || supported < 10 || gradient / valid < 3.5) return null;
    return (
      gradient: gradient / valid,
      contrast: contrast / valid,
      alignment: centeredGradient / gradient,
      border: 1 - valid / samples,
    );
  }

  int? _read(math.Point<double> point) {
    final x = point.x.round();
    final y = point.y.round();
    if (x < 0 || y < 0 || x >= width || y >= height) return null;
    return luma[y * width + x];
  }
}

int _median(cv.Mat gray) {
  final histogram = List<int>.filled(256, 0);
  final pixels = gray.data;
  for (var i = 0; i < pixels.length; i += 4) {
    histogram[pixels[i]]++;
  }
  var remaining = (pixels.length + 3) ~/ 8;
  for (var i = 0; i < histogram.length; i++) {
    remaining -= histogram[i];
    if (remaining < 0) return i;
  }
  return 0;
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
