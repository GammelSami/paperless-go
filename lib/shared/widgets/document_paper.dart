import 'package:flutter/material.dart';

/// Paperless-ngx thumbnail styling, also used for the inbox's full-screen zoom.
/// Flatten transparency before filtering so PDF text and paper stay readable.
class DocumentPaper extends StatelessWidget {
  const DocumentPaper({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final paper = ColoredBox(color: Colors.white, child: child);
    if (Theme.of(context).brightness != Brightness.dark) return paper;
    return ColorFiltered(
      // Paperless-ngx src-ui/src/theme.scss: invert(95%) hue-rotate(180deg).
      // Combined CSS matrices: H(180) * (0.95 - 0.9 * RGB). The hue rotation
      // keeps colored document elements near their original hue.
      colorFilter: const ColorFilter.matrix([
        0.5166,
        -1.287,
        -0.1296,
        0,
        242.25,
        -0.3834,
        -0.387,
        -0.1296,
        0,
        242.25,
        -0.3834,
        -1.287,
        0.7704,
        0,
        242.25,
        0,
        0,
        0,
        1,
        0,
      ]),
      child: paper,
    );
  }
}
