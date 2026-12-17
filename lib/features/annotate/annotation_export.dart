import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import 'annotation_model.dart';
import 'annotation_painter.dart';

/// Composites annotation strokes onto a page image (PNG or JPEG bytes).
/// Returns encoded bytes (passes through unchanged when [strokes] is empty).
Future<Uint8List> compositePageImage({
  required Uint8List pageImagePng,
  required List<Stroke> strokes,
  required int pageWidth,
  required int pageHeight,
}) async {
  if (strokes.isEmpty) return pageImagePng;

  final codec = await ui.instantiateImageCodec(pageImagePng);
  final frame = await codec.getNextFrame();
  final pageImage = frame.image;
  final w = pageWidth > 0 ? pageWidth : pageImage.width;
  final h = pageHeight > 0 ? pageHeight : pageImage.height;

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(
    recorder,
    Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
  );

  canvas.drawImage(pageImage, Offset.zero, Paint());

  final painter = AnnotationPainter(strokes: strokes);
  painter.paint(canvas, Size(w.toDouble(), h.toDouble()));

  final picture = recorder.endRecording();
  final composited = await picture.toImage(w, h);
  final byteData = await composited.toByteData(format: ui.ImageByteFormat.png);

  pageImage.dispose();
  composited.dispose();
  picture.dispose();
  codec.dispose();

  return byteData!.buffer.asUint8List();
}

/// Builds a PDF from composited page images off the UI isolate so export never
/// freezes the interface. Already-JPEG pages are embedded directly without
/// decoding or re-encoding.
Future<Uint8List> buildAnnotatedPdf({
  required List<Uint8List> compositeImages,
  required int jpegQuality,
}) {
  return Isolate.run(
    () => _buildAnnotatedPdfInIsolate(compositeImages, jpegQuality),
  );
}

Future<Uint8List> _buildAnnotatedPdfInIsolate(
  List<Uint8List> compositeImages,
  int jpegQuality,
) async {
  final doc = pw.Document();

  for (final bytes in compositeImages) {
    final jpegDims = _readJpegDimensions(bytes);
    if (jpegDims != null) {
      final (w, h) = jpegDims;
      final image = pw.MemoryImage(bytes);
      doc.addPage(pw.Page(
        pageFormat: PdfPageFormat(w.toDouble(), h.toDouble()),
        margin: pw.EdgeInsets.zero,
        build: (context) => pw.Center(child: pw.Image(image)),
      ));
      continue;
    }

    final decoded = img.decodeImage(bytes);
    if (decoded == null) continue;

    final jpeg = Uint8List.fromList(
      img.encodeJpg(decoded, quality: jpegQuality),
    );
    final image = pw.MemoryImage(jpeg);

    doc.addPage(pw.Page(
      pageFormat: PdfPageFormat(
        decoded.width.toDouble(),
        decoded.height.toDouble(),
      ),
      margin: pw.EdgeInsets.zero,
      build: (context) => pw.Center(child: pw.Image(image)),
    ));
  }

  return Uint8List.fromList(await doc.save());
}

/// Fast zero-decode parser for JPEG SOF markers returning `(width, height)`,
/// or null if [bytes] is not a valid JPEG image.
(int, int)? _readJpegDimensions(Uint8List bytes) {
  if (bytes.length < 4 || bytes[0] != 0xFF || bytes[1] != 0xD8) return null;
  var i = 2;
  while (i + 3 < bytes.length) {
    if (bytes[i] != 0xFF) return null;
    while (i < bytes.length && bytes[i] == 0xFF) {
      i++;
    }
    if (i >= bytes.length) return null;
    final marker = bytes[i++];
    // Standalone markers without length field (SOI, EOI, RST0..7, TEM).
    if (marker == 0xD8 ||
        marker == 0xD9 ||
        marker == 0x01 ||
        (marker >= 0xD0 && marker <= 0xD7)) {
      continue;
    }
    if (i + 1 >= bytes.length) return null;
    final segLen = (bytes[i] << 8) | bytes[i + 1];
    if (segLen < 2 || i + segLen > bytes.length) return null;
    // SOF0..SOF3, SOF5..SOF7, SOF9..SOF11, SOF13..SOF15
    final isSof =
        (marker >= 0xC0 && marker <= 0xC3) ||
        (marker >= 0xC5 && marker <= 0xC7) ||
        (marker >= 0xC9 && marker <= 0xCB) ||
        (marker >= 0xCD && marker <= 0xCF);
    if (isSof) {
      if (i + 6 >= bytes.length) return null;
      final height = (bytes[i + 3] << 8) | bytes[i + 4];
      final width = (bytes[i + 5] << 8) | bytes[i + 6];
      if (width > 0 && height > 0) return (width, height);
      return null;
    }
    i += segLen;
  }
  return null;
}
