import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'annotation_model.dart';

class AnnotationPainter extends CustomPainter {
  final List<Stroke> strokes;
  final Stroke? activeStroke;

  AnnotationPainter({
    required this.strokes,
    this.activeStroke,
    super.repaint,
  });

  @override
  void paint(Canvas canvas, Size size) {
    for (final stroke in strokes) {
      drawStroke(canvas, stroke);
    }
    if (activeStroke != null) {
      drawStroke(canvas, activeStroke!);
    }
  }

  static void drawStroke(Canvas canvas, Stroke stroke) {
    switch (stroke.tool) {
      case AnnotationTool.pen:
        _drawFreehand(canvas, stroke);
      case AnnotationTool.highlight:
        _drawRect(canvas, stroke, opacity: 0.3);
      case AnnotationTool.redact:
        _drawRect(canvas, stroke, opacity: 1.0);
      case AnnotationTool.eraser:
        break;
    }
  }

  static void _drawFreehand(Canvas canvas, Stroke stroke) {
    if (stroke.points.length < 2) return;
    final paint = Paint()
      ..color = stroke.color
      ..strokeWidth = stroke.strokeWidth
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..style = PaintingStyle.stroke;

    final path = ui.Path();
    path.moveTo(stroke.points.first.dx, stroke.points.first.dy);
    for (int i = 1; i < stroke.points.length; i++) {
      path.lineTo(stroke.points[i].dx, stroke.points[i].dy);
    }
    canvas.drawPath(path, paint);
  }

  static void _drawRect(
    Canvas canvas,
    Stroke stroke, {
    required double opacity,
  }) {
    final rect = stroke.rect;
    if (rect == null) return;
    final paint = Paint()
      ..color = stroke.color.withValues(alpha: opacity)
      ..style = PaintingStyle.fill;
    canvas.drawRect(rect, paint);
  }

  @override
  bool shouldRepaint(covariant AnnotationPainter oldDelegate) =>
      strokes != oldDelegate.strokes || activeStroke != oldDelegate.activeStroke;
}

/// Lightweight mutable stroke controller for 120fps freehand drawing without
/// rebuilding the widget tree or re-rasterizing committed strokes / PDF page.
class ActiveStrokeNotifier extends ChangeNotifier {
  AnnotationTool? _tool;
  Color _color = Colors.black;
  double _strokeWidth = 3.0;
  final List<Offset> _points = [];

  bool get isActive => _tool != null;

  void start({
    required AnnotationTool tool,
    required Offset startPoint,
    required Color color,
    required double strokeWidth,
  }) {
    _tool = tool;
    _color = color;
    _strokeWidth = strokeWidth;
    _points
      ..clear()
      ..add(startPoint);
    notifyListeners();
  }

  void addPoint(Offset point) {
    if (_tool == null) return;
    _points.add(point);
    notifyListeners();
  }

  Stroke? finish() {
    final tool = _tool;
    if (tool == null) return null;
    final stroke = Stroke(
      tool: tool,
      points: List<Offset>.unmodifiable(_points),
      color: _color,
      strokeWidth: _strokeWidth,
    );
    _tool = null;
    _points.clear();
    notifyListeners();
    return stroke;
  }

  Stroke? get currentStroke {
    final tool = _tool;
    if (tool == null) return null;
    return Stroke(
      tool: tool,
      points: _points,
      color: _color,
      strokeWidth: _strokeWidth,
    );
  }
}

/// Paints only the currently drawn active stroke driven directly by
/// [ActiveStrokeNotifier], bypassing widget rebuilds on every pointer move.
class ActiveStrokePainter extends CustomPainter {
  ActiveStrokePainter(this.notifier) : super(repaint: notifier);

  final ActiveStrokeNotifier notifier;

  @override
  void paint(Canvas canvas, Size size) {
    final stroke = notifier.currentStroke;
    if (stroke != null) {
      AnnotationPainter.drawStroke(canvas, stroke);
    }
  }

  @override
  bool shouldRepaint(covariant ActiveStrokePainter oldDelegate) =>
      oldDelegate.notifier != notifier;
}
