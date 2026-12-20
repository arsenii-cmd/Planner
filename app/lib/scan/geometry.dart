import 'dart:math' as math;

const insetCorners = [
  math.Point(0.05, 0.05),
  math.Point(0.95, 0.05),
  math.Point(0.95, 0.95),
  math.Point(0.05, 0.95),
];

/// Orders four corners clockwise from the top left in image coordinates.
List<math.Point<double>> orderCorners(List<math.Point<double>> corners) {
  final center = corners.reduce((a, b) => a + b) * 0.25;
  double angle(math.Point<double> p) =>
      math.atan2(p.y - center.y, p.x - center.x);
  final ordered = [...corners]..sort((a, b) => angle(a).compareTo(angle(b)));
  var first = 0;
  for (var i = 1; i < 4; i++) {
    final a = ordered[i];
    final b = ordered[first];
    final diagonal = (a.x + a.y).compareTo(b.x + b.y);
    if (diagonal < 0 || (diagonal == 0 && a.y < b.y)) first = i;
  }
  return [...ordered.skip(first), ...ordered.take(first)];
}

bool isConvexQuad(List<math.Point<double>> corners) {
  for (var i = 0; i < 4; i++) {
    final a = corners[(i + 1) % 4] - corners[i];
    final b = corners[(i + 2) % 4] - corners[(i + 1) % 4];
    if (a.x * b.y - a.y * b.x <= 0) return false;
  }
  return true;
}

(double width, double height) quadSize(List<math.Point<double>> q) => (
  math.max(q[0].distanceTo(q[1]), q[2].distanceTo(q[3])),
  math.max(q[0].distanceTo(q[3]), q[1].distanceTo(q[2])),
);

/// Scores a clockwise quad in pixels. A frame edge on two sides usually means
/// a contour from the background rather than from the sheet.
double? documentScore(
  List<math.Point<double>> q,
  int imageWidth,
  int imageHeight,
) {
  if (!isConvexQuad(q)) return null;
  var twiceArea = 0.0;
  var angleError = 0.0;
  var frameEdges = 0;
  for (var i = 0; i < 4; i++) {
    final origin = q[i];
    final next = q[(i + 1) % 4];
    final a = next - origin;
    final b = q[(i + 3) % 4] - origin;
    twiceArea += origin.x * next.y - origin.y * next.x;
    angleError += ((a.x * b.x + a.y * b.y) / (a.magnitude * b.magnitude)).abs();
    if ((origin.x < 4 && next.x < 4) ||
        (origin.y < 4 && next.y < 4) ||
        (origin.x > imageWidth - 5 && next.x > imageWidth - 5) ||
        (origin.y > imageHeight - 5 && next.y > imageHeight - 5)) {
      frameEdges++;
    }
  }
  final coverage = twiceArea / (2 * imageWidth * imageHeight);
  if (coverage <= 0.15 || coverage >= 0.98 || frameEdges >= 2) return null;
  final (width, height) = quadSize(q);
  final aspect = math.max(width, height) / math.min(width, height);
  if (aspect > 4 || angleError > 2.4) return null;
  return 2 * math.sqrt(coverage) -
      0.45 * angleError / 4 -
      0.12 * (math.log(aspect / 1.414)).abs();
}

/// Maps between two centered crops of the same camera sensor, before rotation.
math.Point<double> mapSensorCrop(
  math.Point<double> point,
  double from,
  double to,
  double sensor,
) {
  final xScale = math.min(1.0, from / sensor) / math.min(1.0, to / sensor);
  final yScale = math.min(1.0, sensor / from) / math.min(1.0, sensor / to);
  return math.Point(
    0.5 + (point.x - 0.5) * xScale,
    0.5 + (point.y - 0.5) * yScale,
  );
}

int sensorToDisplayTurns(
  int sensorDegrees,
  int displayRotation, {
  bool front = false,
}) => (sensorDegrees ~/ 90 + (front ? displayRotation : -displayRotation)) % 4;

math.Point<double> rotateCorner(math.Point<double> p, int turns) =>
    switch (turns) {
      1 => math.Point(1 - p.y, p.x),
      2 => math.Point(1 - p.x, 1 - p.y),
      3 => math.Point(p.y, 1 - p.x),
      _ => p,
    };

List<math.Point<double>> smoothCorners(
  List<math.Point<double>> previous,
  List<math.Point<double>> next,
) {
  // The top-left candidate can change on a diagonally held sheet. Match cyclically.
  var offset = 0;
  var distance = double.infinity;
  for (var shift = 0; shift < 4; shift++) {
    var error = 0.0;
    for (var i = 0; i < 4; i++) {
      error += previous[i].squaredDistanceTo(next[(i + shift) % 4]);
    }
    if (error < distance) {
      distance = error;
      offset = shift;
    }
  }
  if (distance > 0.04) return next;
  return [
    for (var i = 0; i < 4; i++)
      previous[i] * 0.55 + next[(i + offset) % 4] * 0.45,
  ];
}

double _cross(math.Point<double> a, math.Point<double> b) =>
    a.x * b.y - a.y * b.x;

double polygonArea(List<math.Point<double>> polygon) {
  var sum = 0.0;
  for (var i = 0; i < polygon.length; i++) {
    sum += _cross(polygon[i], polygon[(i + 1) % polygon.length]);
  }
  return sum.abs() / 2;
}

/// Clips a clockwise convex polygon by the four half planes of the other quad.
double quadIoU(
  List<math.Point<double>> first,
  List<math.Point<double>> second,
) {
  var overlap = first;
  for (var i = 0; i < second.length && overlap.isNotEmpty; i++) {
    final start = second[i];
    final edge = second[(i + 1) % second.length] - start;
    final clipped = <math.Point<double>>[];
    var previous = overlap.last;
    var before = _cross(edge, previous - start);
    for (final point in overlap) {
      final after = _cross(edge, point - start);
      if ((before < 0) != (after < 0)) {
        clipped.add(
          previous + (point - previous) * (before / (before - after)),
        );
      }
      if (after >= 0) clipped.add(point);
      previous = point;
      before = after;
    }
    overlap = clipped;
  }
  final intersection = polygonArea(overlap);
  final union = polygonArea(first) + polygonArea(second) - intersection;
  return union > 0 ? (intersection / union).clamp(0, 1) : 0;
}

math.Point<double> mapFrameToPreview(
  math.Point<double> point, {
  required double frameAspect,
  required double previewAspect,
  required double sensorAspect,
  required int turns,
  required bool mirrored,
}) {
  final p = rotateCorner(
    mapSensorCrop(point, frameAspect, previewAspect, sensorAspect),
    turns,
  );
  return mirrored ? math.Point(1 - p.x, p.y) : p;
}

/// Centered BoxFit.cover layout. The same rectangle hosts texture and outline.
({double left, double top, double width, double height}) previewCover(
  double previewWidth,
  double previewHeight,
  double viewWidth,
  double viewHeight,
) {
  final scale = math.max(viewWidth / previewWidth, viewHeight / previewHeight);
  final width = previewWidth * scale;
  final height = previewHeight * scale;
  return (
    left: (viewWidth - width) / 2,
    top: (viewHeight - height) / 2,
    width: width,
    height: height,
  );
}

/// A single detection can neither display a new outline nor move the old one.
class QuadStabilizer {
  static const expiry = Duration(milliseconds: 500);
  List<math.Point<double>>? _previous;
  Duration? _previousAt;
  List<math.Point<double>>? _visible;

  List<math.Point<double>>? update(
    List<math.Point<double>>? corners,
    Duration at,
  ) {
    final previous = _previous;
    final previousAt = _previousAt;
    _previous = corners;
    _previousAt = at;
    if (corners == null ||
        previous == null ||
        previousAt == null ||
        at - previousAt >= expiry ||
        quadIoU(previous, corners) <= 0.8) {
      return null;
    }
    final visible = _visible;
    return _visible = visible != null && quadIoU(visible, corners) > 0.8
        ? smoothCorners(visible, corners)
        : corners;
  }

  void hide() => _visible = null;

  void reset() {
    hide();
    _previous = null;
    _previousAt = null;
  }
}
