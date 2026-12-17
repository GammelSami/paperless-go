import 'dart:collection';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

/// Paperless-ngx thumbnail styling, also used for the inbox's full-screen zoom.
/// Flatten transparency before filtering so PDF text and paper stay readable.
class DocumentPaper extends StatelessWidget {
  const DocumentPaper({super.key, required this.child});

  final Widget child;

  /// Paperless-ngx `src-ui/src/theme.scss`: `invert(95%) hue-rotate(180deg)`.
  /// Combined CSS matrices: `H(180) * (0.95 - 0.9 * RGB)`. The hue rotation
  /// keeps colored document elements near their original hue.
  static const ColorFilter darkColorFilter = ColorFilter.matrix([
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
  ]);

  /// Resulting paper background color when white (#FFFFFF) passes through
  /// [darkColorFilter] (`255 * 0.05 ≈ 13 = 0x0D`).
  static const Color darkPaperColor = Color(0xFF0D0D0D);

  @override
  Widget build(BuildContext context) {
    final paper = ColoredBox(color: Colors.white, child: child);
    if (Theme.of(context).brightness != Brightness.dark) return paper;
    return ColorFiltered(
      colorFilter: darkColorFilter,
      child: paper,
    );
  }
}

/// Bounded LRU cache of pre-baked dark-mode GPU textures.
///
/// Applying a 4x5 [ColorFilter.matrix] per-frame in Impeller forces an
/// offscreen render pass on every drag frame (60-120 Hz). Baking the matrix
/// ONCE into a [ui.Image] via [ui.Picture.toImageSync] turns every subsequent
/// frame into a plain texture blit with zero color-filter or saveLayer cost.
///
/// Always returns an independent `clone()` handle to callers so LRU eviction or
/// [clear] never disposes a [ui.Image] still owned by a mounted widget.
class _DarkBakedImageCache {
  static const int _maxEntries = 10;
  static final LinkedHashMap<ImageProvider, ui.Image> _cache =
      LinkedHashMap<ImageProvider, ui.Image>();

  static ui.Image acquireClone(ImageProvider key, ui.Image source) {
    final existing = _cache.remove(key);
    if (existing != null) {
      _cache[key] = existing;
      return existing.clone();
    }

    final w = source.width;
    final h = source.height;
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.drawImage(
      source,
      Offset.zero,
      Paint()..colorFilter = DocumentPaper.darkColorFilter,
    );
    final picture = recorder.endRecording();
    final baked = picture.toImageSync(w, h);
    picture.dispose();

    _cache[key] = baked;
    while (_cache.length > _maxEntries) {
      final oldestKey = _cache.keys.first;
      final evicted = _cache.remove(oldestKey);
      // Safe immediately because every mounted widget owns its own clone().
      evicted?.dispose();
    }
    return baked.clone();
  }

  /// Drops all cached dark-mode GPU textures (e.g. on logout).
  /// Mounted widgets retain their own cloned handles until disposed.
  static void clear() {
    for (final img in _cache.values) {
      img.dispose();
    }
    _cache.clear();
  }
}

/// Clears pre-baked dark-mode GPU textures (call on logout / cache clear).
void clearDarkBakedDocumentImages() => _DarkBakedImageCache.clear();

/// Zero-saveLayer, zero-per-frame-shader fast path of [DocumentPaper] for
/// opaque page images (such as JPEG PDF renders already rasterized on `#FFFFFF`).
///
/// In dark mode, bakes [DocumentPaper.darkColorFilter] ONCE into a cached GPU
/// texture so 60/120fps card drags blit a plain texture with zero offscreen FBO.
class OpaqueDocumentPaperImage extends StatefulWidget {
  const OpaqueDocumentPaperImage({
    super.key,
    required this.image,
    this.fit = BoxFit.fitWidth,
    this.alignment = Alignment.topCenter,
    this.borderRadius,
  });

  final ImageProvider image;
  final BoxFit fit;
  final AlignmentGeometry alignment;
  final BorderRadius? borderRadius;

  @override
  State<OpaqueDocumentPaperImage> createState() =>
      _OpaqueDocumentPaperImageState();
}

class _OpaqueDocumentPaperImageState extends State<OpaqueDocumentPaperImage> {
  ImageStream? _stream;
  ImageStreamListener? _activeListener;

  /// Raw decoded image and the exact [ImageProvider] it came from so we never
  /// bake stale pixels under a newly switched page's cache key (C2).
  ImageInfo? _imageInfo;
  ImageProvider? _resolvedProvider;

  /// This widget's own ref-counted clone of the dark-baked texture, immune to
  /// LRU eviction or logout cache clears while mounted (H6).
  ui.Image? _ownedBakedImage;
  ImageProvider? _ownedBakedKey;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _resolve();
    _syncOwnedBakedImage(Theme.of(context).brightness == Brightness.dark);
  }

  @override
  void didUpdateWidget(OpaqueDocumentPaperImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.image != widget.image) {
      _resolve();
    }
  }

  void _resolve() {
    final requestedProvider = widget.image;
    final nextStream = requestedProvider.resolve(
      createLocalImageConfiguration(context),
    );
    if (nextStream.key == _stream?.key &&
        _resolvedProvider == requestedProvider) {
      return;
    }
    if (_activeListener != null) {
      _stream?.removeListener(_activeListener!);
    }
    final listener = ImageStreamListener(
      (info, _) {
        // Ignore stale callbacks from superseded image streams.
        if (!mounted || widget.image != requestedProvider) {
          info.dispose();
          return;
        }
        final oldInfo = _imageInfo;
        _imageInfo = info;
        _resolvedProvider = requestedProvider;
        _syncOwnedBakedImage(Theme.of(context).brightness == Brightness.dark);
        setState(() {});
        oldInfo?.dispose();
      },
      onError: (Object _, StackTrace? __) {},
    );
    _activeListener = listener;
    _stream = nextStream..addListener(listener);
  }

  void _syncOwnedBakedImage(bool isDark) {
    if (!isDark) {
      _releaseOwnedBakedImage();
      return;
    }
    final source = _imageInfo?.image;
    final provider = _resolvedProvider;
    // Only bake when the decoded pixels match the current provider.
    if (source == null || provider == null || provider != widget.image) {
      return;
    }
    if (_ownedBakedKey == provider && _ownedBakedImage != null) {
      return;
    }
    final nextBaked = _DarkBakedImageCache.acquireClone(provider, source);
    final oldBaked = _ownedBakedImage;
    _ownedBakedImage = nextBaked;
    _ownedBakedKey = provider;
    if (oldBaked != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => oldBaked.dispose());
    }
  }

  void _releaseOwnedBakedImage() {
    final old = _ownedBakedImage;
    _ownedBakedImage = null;
    _ownedBakedKey = null;
    if (old != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
    }
  }

  @override
  void dispose() {
    if (_activeListener != null) {
      _stream?.removeListener(_activeListener!);
    }
    _imageInfo?.dispose();
    final owned = _ownedBakedImage;
    _ownedBakedImage = null;
    _ownedBakedKey = null;
    if (owned != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => owned.dispose());
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark ? DocumentPaper.darkPaperColor : Colors.white;
    final source = _imageInfo?.image;
    if (source == null) {
      return DecoratedBox(
        decoration: BoxDecoration(color: bg, borderRadius: widget.borderRadius),
      );
    }

    // While a newly switched page is still decoding, keep showing the previous
    // already-baked texture (gapless) without baking stale pixels under the new
    // provider key.
    ui.Image? displayImage;
    if (isDark) {
      if (_resolvedProvider == widget.image) {
        _syncOwnedBakedImage(true);
      }
      displayImage = _ownedBakedImage;
    } else {
      displayImage = source;
    }

    if (displayImage == null) {
      return DecoratedBox(
        decoration: BoxDecoration(color: bg, borderRadius: widget.borderRadius),
      );
    }

    return CustomPaint(
      painter: _BakedImagePainter(
        image: displayImage,
        backgroundColor: bg,
        fit: widget.fit,
        alignment: widget.alignment.resolve(Directionality.of(context)),
        borderRadius: widget.borderRadius,
      ),
      child: const SizedBox.expand(),
    );
  }
}

class _BakedImagePainter extends CustomPainter {
  const _BakedImagePainter({
    required this.image,
    required this.backgroundColor,
    required this.fit,
    required this.alignment,
    this.borderRadius,
  });

  final ui.Image image;
  final Color backgroundColor;
  final BoxFit fit;
  final Alignment alignment;
  final BorderRadius? borderRadius;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final hasRadius = borderRadius != null && borderRadius != BorderRadius.zero;
    if (hasRadius) {
      canvas.save();
      canvas.clipRRect(borderRadius!.toRRect(rect), doAntiAlias: true);
    }
    canvas.drawRect(rect, Paint()..color = backgroundColor);

    final srcSize = Size(image.width.toDouble(), image.height.toDouble());
    final fitted = applyBoxFit(fit, srcSize, size);
    final srcRect = alignment.inscribe(fitted.source, Offset.zero & srcSize);
    final dstRect = alignment.inscribe(fitted.destination, rect);
    canvas.drawImageRect(
      image,
      srcRect,
      dstRect,
      Paint()..filterQuality = FilterQuality.low,
    );

    if (hasRadius) {
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(covariant _BakedImagePainter oldDelegate) =>
      oldDelegate.image != image ||
      oldDelegate.backgroundColor != backgroundColor ||
      oldDelegate.fit != fit ||
      oldDelegate.alignment != alignment ||
      oldDelegate.borderRadius != borderRadius;
}
