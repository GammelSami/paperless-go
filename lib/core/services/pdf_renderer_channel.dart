import 'package:flutter/services.dart';

/// A natively rendered PDF page image along with its pixel dimensions.
class RenderedPdfPage {
  const RenderedPdfPage({
    required this.bytes,
    required this.width,
    required this.height,
  });

  final Uint8List bytes;
  final int width;
  final int height;
}

/// Platform channel wrapper for native PDF page rendering.
class PdfRendererChannel {
  static const _channel =
      MethodChannel('com.ventoux.paperlessgo/pdf_renderer');

  /// Renders all pages of a PDF file as encoded image byte arrays.
  /// [scale] controls resolution: 1.0 = 72 DPI, 2.0 = 144 DPI.
  /// [format] can be `'png'` or `'jpeg'` (native libjpeg-turbo, ~6x faster).
  static Future<List<Uint8List>> renderPages(
    String filePath, {
    double scale = 1.5,
    String format = 'png',
    int quality = 85,
  }) async {
    final result = await _channel.invokeMethod<List>('renderPages', {
      'filePath': filePath,
      'scale': scale,
      'format': format,
      'quality': quality,
    });
    return result?.map(_toBytes).toList() ?? [];
  }

  /// Renders all pages natively off the UI thread, returning bytes + dimensions.
  static Future<List<RenderedPdfPage>> renderPagesWithInfo(
    String filePath, {
    double scale = 1.5,
    String format = 'jpeg',
    int quality = 85,
  }) async {
    final result = await _channel.invokeMethod<List>('renderPagesWithInfo', {
      'filePath': filePath,
      'scale': scale,
      'format': format,
      'quality': quality,
    });
    if (result == null) return [];
    return [
      for (final raw in result)
        _parsePageMap(raw as Map<Object?, Object?>),
    ];
  }

  /// Renders a single 0-indexed page natively off the UI thread.
  static Future<RenderedPdfPage> renderPage(
    String filePath,
    int pageIndex, {
    double scale = 2.0,
    String format = 'jpeg',
    int quality = 88,
  }) async {
    final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
      'renderPage',
      {
        'filePath': filePath,
        'pageIndex': pageIndex,
        'scale': scale,
        'format': format,
        'quality': quality,
      },
    );
    if (raw == null) {
      throw PlatformException(
        code: 'RENDER_ERROR',
        message: 'Empty result rendering page $pageIndex',
      );
    }
    return _parsePageMap(raw);
  }

  /// Returns the number of pages in a PDF file (runs off the Android UI thread).
  static Future<int> getPageCount(String filePath) async {
    final count = await _channel.invokeMethod<int>('getPageCount', {
      'filePath': filePath,
    });
    return count ?? 0;
  }

  static RenderedPdfPage _parsePageMap(Map<Object?, Object?> map) {
    return RenderedPdfPage(
      bytes: _toBytes(map['bytes']),
      width: (map['width'] as num).toInt(),
      height: (map['height'] as num).toInt(),
    );
  }

  static Uint8List _toBytes(Object? raw) {
    if (raw is Uint8List) return raw;
    return Uint8List.fromList((raw as List).cast<int>());
  }
}
