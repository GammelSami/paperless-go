import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:paperless_go/features/annotate/annotation_export.dart';

void main() {
  group('buildAnnotatedPdf', () {
    test('returns non-empty bytes for empty page list', () async {
      final result = await buildAnnotatedPdf(
        compositeImages: [],
        jpegQuality: 85,
      );
      expect(result, isNotEmpty);
    });

    test('embeds pre-encoded JPEG and PNG pages into a valid PDF', () async {
      final sample = img.Image(width: 120, height: 180);
      img.fill(sample, color: img.ColorRgb8(255, 255, 255));
      final jpgBytes = Uint8List.fromList(img.encodeJpg(sample, quality: 85));
      final pngBytes = Uint8List.fromList(img.encodePng(sample));

      final result = await buildAnnotatedPdf(
        compositeImages: [jpgBytes, pngBytes],
        jpegQuality: 80,
      );

      expect(result, isNotEmpty);
      expect(String.fromCharCodes(result.take(5)), '%PDF-');
    });
  });
}
