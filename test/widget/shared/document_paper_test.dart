import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperless_go/core/theme.dart';
import 'package:paperless_go/shared/widgets/document_paper.dart';

void main() {
  testWidgets('transparent and opaque paper keep readable ink across themes', (
    tester,
  ) async {
    final boundaryKey = GlobalKey();
    for (final dark in [false, true, false]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: dark ? AppTheme.dark() : AppTheme.light(),
          home: Center(
            child: RepaintBoundary(
              key: boundaryKey,
              child: const SizedBox(
                width: 40,
                height: 10,
                child: DocumentPaper(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(child: ColoredBox(color: Colors.transparent)),
                      Expanded(child: ColoredBox(color: Colors.black)),
                      Expanded(child: ColoredBox(color: Colors.white)),
                      Expanded(child: ColoredBox(color: Colors.blue)),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final boundary =
          boundaryKey.currentContext!.findRenderObject()!
              as RenderRepaintBoundary;
      final pixels = (await tester.runAsync(() async {
        final image = await boundary.toImage();
        final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
        image.dispose();
        return data!;
      }))!;
      Color pixel(int x) {
        final offset = (5 * 40 + x) * 4;
        return Color.fromARGB(
          pixels.getUint8(offset + 3),
          pixels.getUint8(offset),
          pixels.getUint8(offset + 1),
          pixels.getUint8(offset + 2),
        );
      }

      final paper = dark ? const Color(0xFF0D0D0D) : Colors.white;
      final ink = dark ? const Color(0xFFF2F2F2) : Colors.black;
      expect(pixel(5), paper, reason: 'Transparent paper must be flattened.');
      expect(
        pixel(15),
        ink,
        reason: 'Black document text needs contrasting ink.',
      );
      expect(
        pixel(25),
        paper,
        reason: 'Opaque and transparent pages must match.',
      );
      if (dark) {
        final blue = pixel(35);
        expect(blue.b, greaterThan(blue.g));
        expect(
          blue.g,
          greaterThan(blue.r),
          reason: 'Paperless hue correction must keep blue blue, not yellow.',
        );
      } else {
        expect(pixel(35).toARGB32(), Colors.blue.toARGB32());
      }
    }
  });
}
