import 'package:flutter/material.dart';

import '../../core/design_tokens.dart';

/// Flatten transparent document pixels before adapting paper and ink together.
/// Apply only to the document image, never to controls or metadata.
class DocumentPaper extends StatelessWidget {
  const DocumentPaper({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final paper = ColoredBox(color: Colors.white, child: child);
    if (Theme.of(context).brightness != Brightness.dark) return paper;
    final tokens = AppTokens.of(context);
    final ink = tokens.ink;
    final background = tokens.paper;
    return ColorFiltered(
      colorFilter: ColorFilter.matrix([
        background.r - ink.r,
        0,
        0,
        0,
        ink.r * 255,
        0,
        background.g - ink.g,
        0,
        0,
        ink.g * 255,
        0,
        0,
        background.b - ink.b,
        0,
        ink.b * 255,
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
