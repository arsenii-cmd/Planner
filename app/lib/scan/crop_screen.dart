import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'edge_detect.dart';
import 'geometry.dart';

class CropScreen extends StatefulWidget {
  const CropScreen({
    super.key,
    required this.source,
    required this.photo,
    required this.corners,
  });

  final String source;
  final ScanPhoto photo;
  final List<math.Point<double>> corners;

  @override
  State<CropScreen> createState() => _CropScreenState();
}

class _CropScreenState extends State<CropScreen> {
  late final _corners = [...widget.corners];
  late final _image = ResizeImage(FileImage(File(widget.source)), width: 1400);
  final _editor = GlobalKey();
  Offset? _finger;

  Offset _local(Offset global) =>
      (_editor.currentContext!.findRenderObject()! as RenderBox).globalToLocal(
        global,
      );

  void _move(int index, DragUpdateDetails event, Size size) {
    final current = _corners[index];
    final next = math.Point(
      (current.x + event.delta.dx / size.width).clamp(0.0, 1.0),
      (current.y + event.delta.dy / size.height).clamp(0.0, 1.0),
    );
    final corners = [..._corners]..[index] = next;
    setState(() {
      _finger = _local(event.globalPosition);
      if (isConvexQuad(corners)) _corners[index] = next;
    });
  }

  void _stopDrag() => setState(() => _finger = null);

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Границы страницы'),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, _corners),
          child: const Text('Готово'),
        ),
      ],
    ),
    body: SafeArea(
      child: Column(
        children: [
          const Padding(
            padding: EdgeInsets.all(12),
            child: Text('Перетащи углы к краям листа'),
          ),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final viewport = constraints.biggest;
                final ratio = widget.photo.width / widget.photo.height;
                final width = math.min(
                  viewport.width - 48,
                  (viewport.height - 48) * ratio,
                );
                if (width <= 0) return const SizedBox.shrink();
                final size = Size(width, width / ratio);
                final photo = Alignment.center.inscribe(
                  size,
                  Offset.zero & viewport,
                );
                final color = Theme.of(context).colorScheme.primary;
                final finger = _finger;
                return Stack(
                  key: _editor,
                  fit: StackFit.expand,
                  children: [
                    Positioned.fromRect(
                      rect: photo,
                      child: Image(image: _image, fit: BoxFit.fill),
                    ),
                    Positioned.fromRect(
                      rect: photo,
                      child: CustomPaint(
                        painter: _CropOutline([..._corners], color),
                      ),
                    ),
                    for (var i = 0; i < _corners.length; i++)
                      Positioned(
                        left: photo.left + _corners[i].x * size.width - 24,
                        top: photo.top + _corners[i].y * size.height - 24,
                        width: 48,
                        height: 48,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onPanStart: (event) => setState(
                            () => _finger = _local(event.globalPosition),
                          ),
                          onPanUpdate: (event) => _move(i, event, size),
                          onPanEnd: (_) => _stopDrag(),
                          onPanCancel: _stopDrag,
                          child: Center(
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: color,
                                border: Border.all(
                                  color: Colors.white,
                                  width: 2,
                                ),
                              ),
                              child: const SizedBox.square(dimension: 20),
                            ),
                          ),
                        ),
                      ),
                    if (finger != null) _loupe(viewport, photo, finger),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    ),
  );

  Widget _loupe(Size viewport, Rect photo, Offset finger) {
    const zoom = 2.5;
    final diameter = math.min(116.0, viewport.shortestSide * 0.36);
    final x = finger.dx < viewport.width / 2
        ? viewport.width - diameter - 12
        : 12.0;
    final point = Offset(
      finger.dx.clamp(photo.left, photo.right),
      finger.dy.clamp(photo.top, photo.bottom),
    );
    final focal = point - photo.topLeft;
    return Positioned(
      top: 8,
      left: x,
      width: diameter,
      height: diameter,
      child: IgnorePointer(
        child: ClipOval(
          child: ColoredBox(
            color: Colors.black87,
            child: Stack(
              fit: StackFit.expand,
              children: [
                Positioned(
                  left: diameter / 2 - focal.dx * zoom,
                  top: diameter / 2 - focal.dy * zoom,
                  width: photo.width * zoom,
                  height: photo.height * zoom,
                  child: Image(image: _image, fit: BoxFit.fill),
                ),
                const CustomPaint(painter: _LoupeCrosshair()),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _LoupeCrosshair extends CustomPainter {
  const _LoupeCrosshair();

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final cross = Path()
      ..moveTo(center.dx - 10, center.dy)
      ..lineTo(center.dx + 10, center.dy)
      ..moveTo(center.dx, center.dy - 10)
      ..lineTo(center.dx, center.dy + 10);
    canvas.drawPath(
      cross,
      Paint()
        ..color = Colors.black
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3,
    );
    canvas.drawPath(
      cross,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.4,
    );
    canvas.drawCircle(
      center,
      size.shortestSide / 2 - 1,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
  }

  @override
  bool shouldRepaint(_LoupeCrosshair oldDelegate) => false;
}

class _CropOutline extends CustomPainter {
  const _CropOutline(this.corners, this.color);
  final List<math.Point<double>> corners;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..addPolygon([
        for (final p in corners) Offset(p.x * size.width, p.y * size.height),
      ], true);
    canvas.drawPath(
      Path.combine(
        PathOperation.difference,
        Path()..addRect(Offset.zero & size),
        path,
      ),
      Paint()..color = Colors.black54,
    );
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
  }

  @override
  bool shouldRepaint(_CropOutline oldDelegate) =>
      oldDelegate.corners != corners || oldDelegate.color != color;
}
