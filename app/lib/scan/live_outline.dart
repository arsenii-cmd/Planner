import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'edge_detect.dart';
import 'geometry.dart';

typedef _Outline = ({int turns, List<math.Point<double>>? corners});

class LiveOutline extends ValueNotifier<_Outline> {
  LiveOutline() : super((turns: 0, corners: null));

  static const _channel = MethodChannel('dev.arco.planner/scanner');
  static const _interval = Duration(milliseconds: 200);
  static const _expiry = Duration(milliseconds: 500);
  final _clock = Stopwatch()..start();
  CameraController? _camera;
  Timer? _hide;
  PreviewDetection? _latest;
  Duration? _latestAt;
  Duration? _startedAt;
  var _detecting = false;
  var _paused = false;
  var _sensorAspect = 4 / 3;
  List<math.Point<double>>? _smoothed;
  double? _frameAspect;

  bool get _front =>
      _camera?.description.lensDirection == CameraLensDirection.front;

  Future<void> start(CameraController camera) async {
    _camera = camera;
    _paused = false;
    _startedAt = null;
    _sensorAspect =
        await _channel.invokeMethod<double>('sensorAspect', {
          'cameraId': camera.description.name,
        }) ??
        4 / 3;
    final turns = await _readTurns(camera);
    if (!identical(_camera, camera)) return;
    value = (turns: turns, corners: null);
    await camera.startImageStream((image) => _onFrame(camera, image));
  }

  Future<int> _readTurns(CameraController camera) async {
    final rotation = await _channel.invokeMethod<int>('displayRotation') ?? 0;
    return sensorToDisplayTurns(
      camera.description.sensorOrientation,
      rotation,
      front: _front,
    );
  }

  void detach(CameraController camera) {
    if (!identical(_camera, camera)) return;
    _camera = null;
    _clear(value.turns);
  }

  void pause(bool paused) => _paused = paused;

  PreviewDetection? get captureHint {
    final at = _latestAt;
    if (at == null || _clock.elapsed - at > _expiry) return null;
    return _latest;
  }

  Future<void> _onFrame(CameraController camera, CameraImage frame) async {
    final at = _clock.elapsed;
    final previous = _startedAt;
    if (!identical(_camera, camera) ||
        _paused ||
        _detecting ||
        frame.planes.isEmpty ||
        (previous != null && at - previous < _interval)) {
      return;
    }
    _detecting = true;
    _startedAt = at;
    try {
      final turns = await _readTurns(camera);
      if (!identical(_camera, camera) || _paused) return;
      if (turns != value.turns) _clear(turns);
      final plane = frame.planes.first;
      final detection = await compute(detectPreviewFrame, (
        luma: TransferableTypedData.fromList([plane.bytes]),
        width: frame.width,
        height: frame.height,
        rowStride: plane.bytesPerRow,
        pixelStride: plane.bytesPerPixel ?? 1,
        turns: turns,
      ), debugLabel: 'scan preview');
      if (!identical(_camera, camera) || _paused || detection == null) return;
      final age = _clock.elapsed - at;
      if (age >= _expiry) return;
      final previewAspect = camera.value.aspectRatio;
      final frameAspect = frame.width / frame.height;
      final previous = _smoothed;
      final corners = previous == null || frameAspect != _frameAspect
          ? detection.corners
          : smoothCorners(previous, detection.corners);
      _smoothed = corners;
      _frameAspect = frameAspect;
      _latestAt = at;
      _latest = (
        corners: corners,
        luminance: detection.luminance,
        aspect: detection.aspect,
        turns: turns,
      );
      _hide?.cancel();
      _hide = Timer(_expiry - age, () => _clear(turns));
      value = (
        turns: turns,
        corners: [
          for (final p in corners)
            _toPreview(p, frameAspect, previewAspect, turns),
        ],
      );
    } catch (e) {
      if (identical(_camera, camera)) {
        _clear(value.turns);
        debugPrint('scan preview: ${e.runtimeType}');
      }
    } finally {
      _detecting = false;
    }
  }

  math.Point<double> _toPreview(
    math.Point<double> point,
    double from,
    double to,
    int turns,
  ) {
    final p = rotateCorner(
      mapSensorCrop(point, from, to, _sensorAspect),
      turns,
    );
    return _front ? math.Point(1 - p.x, p.y) : p;
  }

  void _clear(int turns) {
    _hide?.cancel();
    _latest = null;
    _latestAt = null;
    _smoothed = null;
    _frameAspect = null;
    value = (turns: turns, corners: null);
  }

  @override
  void dispose() {
    _camera = null;
    _hide?.cancel();
    super.dispose();
  }
}

class ScanViewfinder extends StatelessWidget {
  const ScanViewfinder({
    super.key,
    required this.camera,
    required this.outline,
  });
  final CameraController camera;
  final LiveOutline outline;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<_Outline>(
    valueListenable: outline,
    child: CameraPreview(camera),
    builder: (context, view, preview) {
      final raw = camera.value.previewSize!;
      final size = view.turns.isOdd ? Size(raw.height, raw.width) : raw;
      // The texture and outline are fitted and clipped together. The overlay
      // therefore gets exactly the same cover scale and center offset.
      return FittedBox(
        fit: BoxFit.cover,
        clipBehavior: Clip.hardEdge,
        child: SizedBox.fromSize(
          size: size,
          child: Stack(
            fit: StackFit.expand,
            children: [
              preview!,
              if (view.corners case final corners?)
                CustomPaint(
                  painter: _OutlinePainter(
                    corners,
                    Theme.of(context).colorScheme.primary,
                  ),
                ),
            ],
          ),
        ),
      );
    },
  );
}

class _OutlinePainter extends CustomPainter {
  const _OutlinePainter(this.corners, this.color);
  final List<math.Point<double>> corners;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final dots = [
      for (final p in corners) Offset(p.x * size.width, p.y * size.height),
    ];
    final line = size.shortestSide * 0.006;
    final path = Path()..addPolygon(dots, true);
    canvas.drawPath(path, Paint()..color = color.withValues(alpha: 0.23));
    canvas.drawPath(
      path,
      Paint()
        ..color = color.withValues(alpha: 0.90)
        ..style = PaintingStyle.stroke
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = line,
    );
    final dot = Paint()..color = color;
    for (final center in dots) {
      canvas.drawCircle(center, line * 1.5, dot);
    }
  }

  @override
  bool shouldRepaint(_OutlinePainter oldDelegate) =>
      oldDelegate.corners != corners || oldDelegate.color != color;
}
