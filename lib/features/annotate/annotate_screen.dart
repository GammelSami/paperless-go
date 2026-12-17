import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/services/pdf_renderer_channel.dart';
import '../../core/api/api_error_mapper.dart';
import '../../core/services/export_destination_service.dart';
import '../../shared/save_to_folder_action.dart';
import 'annotation_export.dart';
import 'annotation_model.dart';
import 'annotation_painter.dart';

class AnnotateScreen extends ConsumerStatefulWidget {
  final String pdfPath;
  final String title;

  const AnnotateScreen({
    super.key,
    required this.pdfPath,
    required this.title,
  });

  @override
  ConsumerState<AnnotateScreen> createState() => _AnnotateScreenState();
}

class _AnnotateScreenState extends ConsumerState<AnnotateScreen> {
  final Map<int, RenderedPdfPage> _pages = {};
  final Map<int, Future<RenderedPdfPage>> _inFlightPages = {};
  final Map<int, String> _pageErrors = {};
  int _pageCount = 0;
  bool _loading = true;
  String? _error;

  int _currentPage = 0;
  AnnotationTool _currentTool = AnnotationTool.pen;
  Color _penColor = Colors.red;
  double _penWidth = 3.0;

  final AnnotationState _annotationState = AnnotationState();
  final ActiveStrokeNotifier _activeStroke = ActiveStrokeNotifier();

  @override
  void initState() {
    super.initState();
    _loadInitialPage();
  }

  @override
  void dispose() {
    _activeStroke.dispose();
    super.dispose();
  }

  /// Progressive load: fetch page count + render page 0 off the UI thread so
  /// the editor opens in ~60ms, then warm remaining pages in the background.
  Future<void> _loadInitialPage() async {
    try {
      final count = await PdfRendererChannel.getPageCount(widget.pdfPath);
      if (!mounted) return;
      if (count <= 0) {
        setState(() {
          _pageCount = 0;
          _loading = false;
        });
        return;
      }
      final firstPage = await _ensurePageLoaded(0);
      if (!mounted) return;
      setState(() {
        _pageCount = count;
        _pages[0] = firstPage;
        _loading = false;
      });
      if (count > 1) {
        unawaited(_prefetchRemainingPages(count));
      }
    } on Exception catch (e) {
      if (mounted) {
        setState(() {
          _error = friendlyApiMessage(e, fallback: 'Failed to load PDF.');
          _loading = false;
        });
      }
    }
  }

  Future<RenderedPdfPage> _ensurePageLoaded(int pageIndex) {
    final existing = _pages[pageIndex];
    if (existing != null) return Future.value(existing);
    _pageErrors.remove(pageIndex);
    return _inFlightPages.putIfAbsent(pageIndex, () async {
      try {
        final rendered = await PdfRendererChannel.renderPage(
          widget.pdfPath,
          pageIndex,
          scale: 2.0,
          format: 'jpeg',
          quality: 90,
        );
        _pages[pageIndex] = rendered;
        if (mounted && pageIndex == _currentPage) {
          setState(() {});
        }
        return rendered;
      } on Exception catch (e) {
        _pageErrors[pageIndex] = friendlyApiMessage(
          e,
          fallback: 'Failed to render page.',
        );
        if (mounted && pageIndex == _currentPage) {
          setState(() {});
        }
        rethrow;
      } finally {
        _inFlightPages.remove(pageIndex);
      }
    });
  }

  Future<void> _prefetchRemainingPages(int count) async {
    for (var i = 1; i < count; i++) {
      if (!mounted) return;
      if (_pages.containsKey(i)) continue;
      try {
        await _ensurePageLoaded(i);
      } on Exception {
        // Best-effort prefetch; on-demand load shows retry UI if needed.
      }
    }
  }

  void _goToPage(int nextPage) {
    if (nextPage < 0 || nextPage >= _pageCount || nextPage == _currentPage) {
      return;
    }
    setState(() => _currentPage = nextPage);
    if (!_pages.containsKey(nextPage)) {
      unawaited(
        _ensurePageLoaded(nextPage).catchError(
          (Object _) => RenderedPdfPage(bytes: Uint8List(0), width: 0, height: 0),
        ),
      );
    }
  }

  void _onPanStart(DragStartDetails details) {
    final tool = _currentTool;
    if (tool == AnnotationTool.eraser) return;
    _activeStroke.start(
      tool: tool,
      startPoint: details.localPosition,
      color: tool == AnnotationTool.redact ? Colors.black : _penColor,
      strokeWidth: _penWidth,
    );
  }

  void _onPanUpdate(DragUpdateDetails details) {
    if (!_activeStroke.isActive) return;
    // Mutates points in-place and notifies only ActiveStrokePainter (120fps,
    // zero setState rebuilds of AnnotateScreen or the background PDF image).
    _activeStroke.addPoint(details.localPosition);
  }

  void _onPanEnd(DragEndDetails details) {
    final stroke = _activeStroke.finish();
    if (stroke == null) return;
    setState(() {
      _annotationState.addStroke(_currentPage, stroke);
    });
  }

  void _onTap() {
    if (_currentTool == AnnotationTool.eraser) {
      if (_annotationState.canUndo) {
        setState(() {
          _annotationState.undo();
        });
      }
    }
  }

  void _undo() {
    if (_annotationState.canUndo) {
      setState(() {
        _annotationState.undo();
      });
    }
  }

  void _redo() {
    if (_annotationState.canRedo) {
      setState(() {
        _annotationState.redo();
      });
    }
  }

  /// Flattens the annotations into a PDF written to a temp file without
  /// blocking the UI isolate. Unannotated pages pass their native JPEG bytes
  /// straight through with zero decode/re-encode.
  Future<String> _renderAnnotatedPdf() async {
    final compositeImages = <Uint8List>[];
    for (int i = 0; i < _pageCount; i++) {
      final page = await _ensurePageLoaded(i);
      final strokes = _annotationState.strokes(i);
      if (strokes.isEmpty) {
        compositeImages.add(page.bytes);
      } else {
        final composited = await compositePageImage(
          pageImagePng: page.bytes,
          strokes: strokes,
          pageWidth: page.width,
          pageHeight: page.height,
        );
        compositeImages.add(composited);
      }
    }
    final pdfBytes = await buildAnnotatedPdf(
      compositeImages: compositeImages,
      jpegQuality: 85,
    );
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}/annotated.pdf');
    await file.writeAsBytes(pdfBytes);
    return file.path;
  }

  Future<void> _saveAndShare() async {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Saving annotated PDF...')),
    );
    try {
      final path = await _renderAnnotatedPdf();
      await Share.shareXFiles([XFile(path, mimeType: 'application/pdf')]);
    } on Exception catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Share failed: ${friendlyApiMessage(e)}')),
        );
      }
    }
  }

  Future<void> _saveToFolder() async {
    if (!mounted) return;
    try {
      await saveToFolderWithFallback(
        context: context,
        ref: ref,
        produceFiles: () async {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Saving annotated PDF...')),
            );
          }
          final path = await _renderAnnotatedPdf();
          if (mounted) ScaffoldMessenger.of(context).hideCurrentSnackBar();
          return [
            (
              path: path,
              name: exportFileName(
                widget.title,
                fallback: 'annotated',
                suffix: '_annotated.pdf',
              ),
            ),
          ];
        },
      );
    } on Exception catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).hideCurrentSnackBar();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Save failed: ${friendlyApiMessage(e)}')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final currentPageImage = _pages[_currentPage];
    final currentPageError = _pageErrors[_currentPage];
    final committedStrokes = _annotationState.strokes(_currentPage);

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(
          widget.title,
          style: const TextStyle(color: Colors.white),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.undo),
            tooltip: 'Undo',
            onPressed: _annotationState.canUndo ? _undo : null,
          ),
          IconButton(
            icon: const Icon(Icons.redo),
            tooltip: 'Redo',
            onPressed: _annotationState.canRedo ? _redo : null,
          ),
          IconButton(
            icon: const Icon(Icons.share),
            tooltip: 'Share',
            onPressed: _saveAndShare,
          ),
          IconButton(
            icon: const Icon(Icons.folder_outlined),
            tooltip: 'Save to folder',
            onPressed: _saveToFolder,
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.error_outline,
                          size: 48, color: Colors.white54),
                      const SizedBox(height: 16),
                      const Text(
                        'Failed to load PDF',
                        style: TextStyle(color: Colors.white),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        _error!,
                        style: const TextStyle(
                            color: Colors.white54, fontSize: 12),
                        textAlign: TextAlign.center,
                      ),
                    ],
                  ),
                )
              : _pageCount == 0
                  ? const Center(
                      child: Text(
                        'No pages found',
                        style: TextStyle(color: Colors.white54),
                      ),
                    )
                  : Column(
                      children: [
                        // Page canvas
                        Expanded(
                          child: GestureDetector(
                            onPanStart: _onPanStart,
                            onPanUpdate: _onPanUpdate,
                            onPanEnd: _onPanEnd,
                            onTap: _onTap,
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                // PDF page image cached on GPU so drawing never
                                // re-rasterizes the page bitmap.
                                RepaintBoundary(
                                  child: InteractiveViewer(
                                    minScale: 0.5,
                                    maxScale: 4.0,
                                    child: currentPageImage != null
                                        ? Image.memory(
                                            currentPageImage.bytes,
                                            fit: BoxFit.contain,
                                            gaplessPlayback: true,
                                          )
                                        : currentPageError != null
                                            ? Center(
                                                child: Column(
                                                  mainAxisSize: MainAxisSize.min,
                                                  children: [
                                                    const Icon(
                                                      Icons.error_outline,
                                                      size: 40,
                                                      color: Colors.white54,
                                                    ),
                                                    const SizedBox(height: 8),
                                                    Text(
                                                      currentPageError,
                                                      style: const TextStyle(
                                                        color: Colors.white70,
                                                      ),
                                                      textAlign: TextAlign.center,
                                                    ),
                                                    const SizedBox(height: 12),
                                                    FilledButton.tonal(
                                                      onPressed: () {
                                                        setState(() {
                                                          _pageErrors.remove(
                                                            _currentPage,
                                                          );
                                                        });
                                                        unawaited(
                                                          _ensurePageLoaded(
                                                            _currentPage,
                                                          ).catchError(
                                                            (Object _) =>
                                                                RenderedPdfPage(
                                                              bytes:
                                                                  Uint8List(0),
                                                              width: 0,
                                                              height: 0,
                                                            ),
                                                          ),
                                                        );
                                                      },
                                                      child:
                                                          const Text('Retry'),
                                                    ),
                                                  ],
                                                ),
                                              )
                                            : const Center(
                                                child:
                                                    CircularProgressIndicator(),
                                              ),
                                  ),
                                ),
                                // C1: ignoring: false intercepts pointer events
                                // above InteractiveViewer so outer GestureDetector
                                // draws strokes instead of InteractiveViewer
                                // stealing drags (unless page errored and Retry
                                // button needs taps).
                                IgnorePointer(
                                  ignoring: currentPageError != null,
                                  child: RepaintBoundary(
                                    child: CustomPaint(
                                      painter: AnnotationPainter(
                                        strokes: committedStrokes,
                                      ),
                                      child: const SizedBox.expand(),
                                    ),
                                  ),
                                ),
                                // Active stroke repaints independently at 120fps.
                                IgnorePointer(
                                  child: RepaintBoundary(
                                    child: CustomPaint(
                                      painter: ActiveStrokePainter(
                                        _activeStroke,
                                      ),
                                      child: const SizedBox.expand(),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        // Page navigation row
                        if (_pageCount > 1)
                          Container(
                            color: Colors.black,
                            padding: const EdgeInsets.symmetric(vertical: 4),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                IconButton(
                                  icon: const Icon(Icons.chevron_left,
                                      color: Colors.white),
                                  onPressed: _currentPage > 0
                                      ? () => _goToPage(_currentPage - 1)
                                      : null,
                                ),
                                Text(
                                  'Page ${_currentPage + 1} of $_pageCount',
                                  style: const TextStyle(color: Colors.white),
                                ),
                                IconButton(
                                  icon: const Icon(Icons.chevron_right,
                                      color: Colors.white),
                                  onPressed: _currentPage < _pageCount - 1
                                      ? () => _goToPage(_currentPage + 1)
                                      : null,
                                ),
                              ],
                            ),
                          ),
                        // Toolbar
                        _AnnotationToolbar(
                          currentTool: _currentTool,
                          penColor: _penColor,
                          penWidth: _penWidth,
                          onToolChanged: (tool) =>
                              setState(() => _currentTool = tool),
                          onColorChanged: (color) =>
                              setState(() => _penColor = color),
                          onWidthChanged: (width) =>
                              setState(() => _penWidth = width),
                        ),
                      ],
                    ),
    );
  }
}

class _AnnotationToolbar extends StatelessWidget {
  final AnnotationTool currentTool;
  final Color penColor;
  final double penWidth;
  final ValueChanged<AnnotationTool> onToolChanged;
  final ValueChanged<Color> onColorChanged;
  final ValueChanged<double> onWidthChanged;

  const _AnnotationToolbar({
    required this.currentTool,
    required this.penColor,
    required this.penWidth,
    required this.onToolChanged,
    required this.onColorChanged,
    required this.onWidthChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      color: Colors.black87,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
      child: SafeArea(
        top: false,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            _ToolButton(
              icon: Icons.edit,
              label: 'Pen',
              selected: currentTool == AnnotationTool.pen,
              onTap: () => onToolChanged(AnnotationTool.pen),
            ),
            _ToolButton(
              icon: Icons.highlight,
              label: 'Highlight',
              selected: currentTool == AnnotationTool.highlight,
              onTap: () => onToolChanged(AnnotationTool.highlight),
            ),
            _ToolButton(
              icon: Icons.rectangle,
              label: 'Redact',
              selected: currentTool == AnnotationTool.redact,
              onTap: () => onToolChanged(AnnotationTool.redact),
            ),
            _ToolButton(
              icon: Icons.cleaning_services,
              label: 'Eraser',
              selected: currentTool == AnnotationTool.eraser,
              onTap: () => onToolChanged(AnnotationTool.eraser),
            ),
            if (currentTool == AnnotationTool.pen) ...[
              _ColorPicker(
                currentColor: penColor,
                onColorChanged: onColorChanged,
              ),
              _WidthPicker(
                currentWidth: penWidth,
                onWidthChanged: onWidthChanged,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ToolButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _ToolButton({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: label,
      button: true,
      selected: selected,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: selected ? Colors.white24 : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, color: Colors.white, size: 22),
              const SizedBox(height: 2),
              Text(
                label,
                style: const TextStyle(color: Colors.white70, fontSize: 10),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ColorPicker extends StatelessWidget {
  final Color currentColor;
  final ValueChanged<Color> onColorChanged;

  static const _colors = [
    Colors.red,
    Colors.blue,
    Colors.green,
    Colors.yellow,
    Colors.black,
  ];

  const _ColorPicker({
    required this.currentColor,
    required this.onColorChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: _colors.map((color) {
        final selected = currentColor.toARGB32() == color.toARGB32();
        return Semantics(
          label: 'Color ${_colors.indexOf(color) + 1}',
          button: true,
          selected: selected,
          child: GestureDetector(
            onTap: () => onColorChanged(color),
            child: Container(
              margin: const EdgeInsets.symmetric(horizontal: 3),
              width: 22,
              height: 22,
              decoration: BoxDecoration(
                color: color,
                shape: BoxShape.circle,
                border: selected
                    ? Border.all(color: Colors.white, width: 2)
                    : Border.all(color: Colors.white38, width: 1),
              ),
            ),
          ),
        );
      }).toList(),
    );
  }
}

class _WidthPicker extends StatelessWidget {
  final double currentWidth;
  final ValueChanged<double> onWidthChanged;

  static const _widths = [2.0, 4.0, 7.0];

  const _WidthPicker({
    required this.currentWidth,
    required this.onWidthChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: _widths.map((w) {
        final selected = currentWidth == w;
        return Semantics(
          label: 'Stroke width ${w.round()}',
          button: true,
          selected: selected,
          child: GestureDetector(
            onTap: () => onWidthChanged(w),
            child: Container(
              margin: const EdgeInsets.symmetric(horizontal: 4),
              width: w + 10,
              height: w + 10,
              decoration: BoxDecoration(
                color: selected ? Colors.white : Colors.white38,
                shape: BoxShape.circle,
              ),
            ),
          ),
        );
      }).toList(),
    );
  }
}
