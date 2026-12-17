import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import 'pdf_renderer_channel.dart';

/// Compression quality presets.
enum CompressionQuality {
  low(jpegQuality: 30, label: 'Low (smallest file)'),
  medium(jpegQuality: 60, label: 'Medium'),
  high(jpegQuality: 85, label: 'High (best quality)');

  final int jpegQuality;
  final String label;

  const CompressionQuality({required this.jpegQuality, required this.label});
}

/// Estimates compressed file size in bytes.
int estimateCompressedSize({
  required int originalBytes,
  required CompressionQuality quality,
}) {
  return (originalBytes * quality.jpegQuality / 100).round();
}

/// Compresses a PDF by rendering pages directly to hardware-accelerated JPEG
/// on a native background thread and assembling the PDF in a Dart isolate
/// (zero UI thread stall, zero pure-Dart PNG decode / JPEG re-encode).
/// Returns the path to the new compressed PDF.
Future<String> compressPdf({
  required String inputPath,
  required CompressionQuality quality,
}) async {
  final pages = await PdfRendererChannel.renderPagesWithInfo(
    inputPath,
    scale: 1.5,
    format: 'jpeg',
    quality: quality.jpegQuality,
  );
  final rawPages = [
    for (final p in pages) (p.bytes, p.width, p.height),
  ];
  final pdfBytes = await Isolate.run(() => _buildPdfFromJpegs(rawPages));

  final dir = await getTemporaryDirectory();
  final outputPath =
      '${dir.path}/compressed_${DateTime.now().millisecondsSinceEpoch}.pdf';
  await File(outputPath).writeAsBytes(pdfBytes);
  return outputPath;
}

/// Builds a PDF directly from pre-encoded JPEG pages (no image decode/re-encode).
Future<Uint8List> _buildPdfFromJpegs(
  List<(Uint8List, int, int)> pages,
) async {
  final doc = pw.Document();

  for (final (jpegBytes, width, height) in pages) {
    final image = pw.MemoryImage(jpegBytes);
    doc.addPage(pw.Page(
      pageFormat: PdfPageFormat(width.toDouble(), height.toDouble()),
      margin: pw.EdgeInsets.zero,
      build: (context) => pw.Center(child: pw.Image(image)),
    ));
  }

  return doc.save();
}
