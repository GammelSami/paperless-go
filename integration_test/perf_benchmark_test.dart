import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdf/pdf.dart' as pdf_pkg;
import 'package:pdf/widgets.dart' as pw;
import 'package:pdfx/pdfx.dart';

import 'package:paperless_go/core/api/api_providers.dart';
import 'package:paperless_go/core/api/paperless_api.dart';
import 'package:paperless_go/core/api/server_capabilities.dart';
import 'package:paperless_go/core/models/api_response.dart';
import 'package:paperless_go/core/models/correspondent.dart';
import 'package:paperless_go/core/models/custom_field.dart';
import 'package:paperless_go/core/models/document.dart';
import 'package:paperless_go/core/models/document_type.dart';
import 'package:paperless_go/core/models/storage_path.dart';
import 'package:paperless_go/core/models/tag.dart';
import 'package:paperless_go/core/services/pdf_renderer_channel.dart';
import 'package:paperless_go/core/services/pdf_tools_service.dart';
import 'package:paperless_go/core/theme.dart';
import 'package:paperless_go/features/annotate/annotate_screen.dart';
import 'package:paperless_go/features/annotate/annotation_export.dart';
import 'package:paperless_go/features/annotate/annotation_model.dart';
import 'package:paperless_go/features/inbox/inbox_screen.dart';
import 'package:paperless_go/features/upload_queue/upload_queue_notifier.dart';

/// Generates a realistic 6-page invoice/contract PDF for real Android PdfRenderer
/// and pdfx benchmarking.
Future<File> _createSamplePdf(String path, {int pages = 6}) async {
  final doc = pw.Document();
  for (var i = 1; i <= pages; i++) {
    doc.addPage(
      pw.Page(
        pageFormat: pdf_pkg.PdfPageFormat.a4,
        build: (ctx) => pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            pw.Container(
              padding: const pw.EdgeInsets.all(12),
              color: pdf_pkg.PdfColors.grey200,
              child: pw.Row(
                mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                children: [
                  pw.Text(
                    'Stadtwerke Musterstadt GmbH - Rechnung #$i',
                    style: pw.TextStyle(
                      fontSize: 18,
                      fontWeight: pw.FontWeight.bold,
                    ),
                  ),
                  pw.Text('Seite $i von $pages'),
                ],
              ),
            ),
            pw.SizedBox(height: 16),
            for (var line = 0; line < 22; line++)
              pw.Padding(
                padding: const pw.EdgeInsets.symmetric(vertical: 3),
                child: pw.Row(
                  mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                  children: [
                    pw.Text(
                      'Position ${i * 100 + line}: Strom & Netznutzung Abrechnungszeitraum 2026',
                      style: const pw.TextStyle(fontSize: 10),
                    ),
                    pw.Text(
                      '${(12.50 + line * 3.17).toStringAsFixed(2)} EUR',
                      style: const pw.TextStyle(fontSize: 10),
                    ),
                  ],
                ),
              ),
            pw.Spacer(),
            pw.Divider(),
            pw.Text(
              'Kundennummer 99482716 - IBAN DE89370400440532013000 - Zahlbar bis 30.12.2026',
              style: const pw.TextStyle(fontSize: 9),
            ),
          ],
        ),
      ),
    );
  }
  final bytes = await doc.save();
  final file = File(path);
  await file.writeAsBytes(bytes, flush: true);
  return file;
}

class _BenchPaperlessApi extends PaperlessApi {
  _BenchPaperlessApi({
    required this.samplePdfPath,
    required this.initialDocs,
  }) : super(Dio(BaseOptions(baseUrl: 'http://127.0.0.1:9/'))) {
    for (final d in initialDocs) {
      _store[d.id] = d;
    }
  }

  final String samplePdfPath;
  final List<Document> initialDocs;
  final Duration patchDelay = const Duration(milliseconds: 220);
  final Duration deletePagesDelay = const Duration(milliseconds: 280);
  final Duration downloadDelay = const Duration(milliseconds: 180);
  final Duration listDelay = const Duration(milliseconds: 260);

  final Map<int, Document> _store = {};
  int downloadCount = 0;
  int patchCount = 0;
  int deletePagesCount = 0;
  int listCount = 0;

  @override
  Future<PaginatedResponse<Document>> getDocuments({
    int page = 1,
    int pageSize = 25,
    String? query,
    String ordering = '-created',
    bool? isInInbox,
    List<int>? tagIds,
    int? correspondentId,
    int? documentTypeId,
    int? moreLikeId,
    bool truncateContent = true,
    DateTime? createdDateFrom,
    DateTime? createdDateTo,
  }) async {
    listCount++;
    if (listCount > 1) {
      await Future<void>.delayed(listDelay);
    }
    final docs = _store.values
        .where((d) => isInInbox != true || d.tags.contains(1))
        .toList()
      ..sort((a, b) => a.id.compareTo(b.id));
    return PaginatedResponse(
      count: docs.length,
      next: null,
      previous: null,
      results: docs,
    );
  }

  @override
  Future<Document> updateDocument(int id, Map<String, dynamic> data) async {
    patchCount++;
    await Future<void>.delayed(patchDelay);
    final cur = _store[id]!;
    final updated = cur.copyWith(
      title: (data['title'] as String?) ?? cur.title,
      tags: (data['tags'] as List?)?.cast<int>() ?? cur.tags,
      correspondent: data.containsKey('correspondent')
          ? data['correspondent'] as int?
          : cur.correspondent,
      documentType: data.containsKey('document_type')
          ? data['document_type'] as int?
          : cur.documentType,
      storagePath: data.containsKey('storage_path')
          ? data['storage_path'] as int?
          : cur.storagePath,
      modified: DateTime.now(),
    );
    _store[id] = updated;
    return updated;
  }

  @override
  Future<void> deletePages(int documentId, List<int> pages) async {
    deletePagesCount++;
    await Future<void>.delayed(deletePagesDelay);
  }

  @override
  Future<List<DateTime>> getSuggestedDates(int documentId) async {
    await Future<void>.delayed(const Duration(milliseconds: 60));
    return [DateTime(2026, 12, 1), DateTime(2026, 11, 15)];
  }

  @override
  Future<File> downloadDocumentTyped(
    int id,
    String Function(String extension) pathFor, {
    String? originalFileName,
  }) async {
    downloadCount++;
    await Future<void>.delayed(downloadDelay);
    final target = pathFor('pdf');
    return File(samplePdfPath).copy(target);
  }
}

Map<String, dynamic> _summarizeTimings(List<FrameTiming> timings) {
  if (timings.isEmpty) {
    return {
      'frames': 0,
      'build_p50_ms': 0.0,
      'build_p95_ms': 0.0,
      'build_max_ms': 0.0,
      'raster_p50_ms': 0.0,
      'raster_p95_ms': 0.0,
      'raster_max_ms': 0.0,
      'total_p50_ms': 0.0,
      'total_p95_ms': 0.0,
      'total_max_ms': 0.0,
      'pct_under_8_33ms_120fps': 0.0,
      'pct_under_16_67ms_60fps': 0.0,
    };
  }
  double pct(List<double> sorted, double q) {
    final idx = ((sorted.length - 1) * q).round().clamp(0, sorted.length - 1);
    return double.parse(sorted[idx].toStringAsFixed(2));
  }

  final builds = timings.map((t) => t.buildDuration.inMicroseconds / 1000.0).toList()
    ..sort();
  final rasters = timings.map((t) => t.rasterDuration.inMicroseconds / 1000.0).toList()
    ..sort();
  final totals = timings.map((t) => t.totalSpan.inMicroseconds / 1000.0).toList()
    ..sort();
  final under120 = totals.where((ms) => ms <= 8.33).length;
  final under60 = totals.where((ms) => ms <= 16.67).length;
  final buildUnder120 = builds.where((ms) => ms <= 8.33).length;

  return {
    'frames': timings.length,
    'build_p50_ms': pct(builds, 0.50),
    'build_p95_ms': pct(builds, 0.95),
    'build_max_ms': pct(builds, 1.0),
    'raster_p50_ms': pct(rasters, 0.50),
    'raster_p95_ms': pct(rasters, 0.95),
    'raster_max_ms': pct(rasters, 1.0),
    'total_p50_ms': pct(totals, 0.50),
    'total_p95_ms': pct(totals, 0.95),
    'total_max_ms': pct(totals, 1.0),
    'pct_build_under_8_33ms':
        double.parse((100.0 * buildUnder120 / timings.length).toStringAsFixed(1)),
    'pct_under_8_33ms_120fps':
        double.parse((100.0 * under120 / timings.length).toStringAsFixed(1)),
    'pct_under_16_67ms_60fps':
        double.parse((100.0 * under60 / timings.length).toStringAsFixed(1)),
  };
}

/// Measures maximum main-isolate event-loop stall while [action] runs,
/// by firing a 4ms periodic timer on the UI isolate and recording the worst gap.
Future<(T, double)> _measureUiStall<T>(Future<T> Function() action) async {
  var maxGapMs = 0.0;
  final sw = Stopwatch()..start();
  var lastUs = sw.elapsedMicroseconds;
  final timer = Timer.periodic(const Duration(milliseconds: 4), (_) {
    final now = sw.elapsedMicroseconds;
    final gapMs = (now - lastUs) / 1000.0;
    if (gapMs > maxGapMs) maxGapMs = gapMs;
    lastUs = now;
  });
  try {
    final res = await action();
    final now = sw.elapsedMicroseconds;
    final gapMs = (now - lastUs) / 1000.0;
    if (gapMs > maxGapMs) maxGapMs = gapMs;
    return (res, double.parse(maxGapMs.toStringAsFixed(2)));
  } finally {
    timer.cancel();
  }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final results = <String, dynamic>{};

  late String samplePdfPath;
  late List<Document> sampleDocs;
  late Map<int, Tag> sampleTags;
  late Map<int, Correspondent> sampleCorrespondents;
  late Map<int, DocumentType> sampleDocTypes;
  late Map<int, StoragePath> sampleStoragePaths;
  late Map<int, CustomField> sampleFields;

  setUpAll(() async {
    final tmp = await getTemporaryDirectory();
    final pdfFile = await _createSamplePdf('${tmp.path}/bench_sample_6p.pdf');
    samplePdfPath = pdfFile.path;

    sampleTags = {
      1: const Tag(id: 1, name: 'Inbox', slug: 'inbox', isInboxTag: true),
      2: const Tag(id: 2, name: 'Steuer 2026', slug: 'steuer', colour: '#2b7a78'),
      3: const Tag(id: 3, name: 'Wichtig', slug: 'wichtig', colour: '#d9534f'),
      4: const Tag(id: 4, name: 'Energie', slug: 'energie', colour: '#f0ad4e'),
      5: const Tag(id: 5, name: 'Bezahlt', slug: 'bezahlt', colour: '#5cb85c'),
      6: const Tag(id: 6, name: 'Vertragslaufzeit', slug: 'laufzeit', colour: '#337ab7'),
      7: const Tag(id: 7, name: 'Hausverwaltung', slug: 'haus', colour: '#8e44ad'),
      8: const Tag(id: 8, name: 'Garantie', slug: 'garantie', colour: '#16a085'),
      9: const Tag(id: 9, name: 'Privat', slug: 'privat', colour: '#7f8c8d'),
    };
    sampleCorrespondents = {
      10: const Correspondent(id: 10, name: 'Stadtwerke Musterstadt', slug: 'sw'),
      11: const Correspondent(id: 11, name: 'Allianz Versicherung', slug: 'allianz'),
      12: const Correspondent(id: 12, name: 'Finanzamt Mitte', slug: 'fa'),
    };
    sampleDocTypes = {
      20: const DocumentType(id: 20, name: 'Rechnung', slug: 'rechnung'),
      21: const DocumentType(id: 21, name: 'Vertrag', slug: 'vertrag'),
      22: const DocumentType(id: 22, name: 'Bescheid', slug: 'bescheid'),
    };
    sampleStoragePaths = {
      30: const StoragePath(id: 30, name: 'Wohnen', slug: 'wohnen', path: 'wohnen/'),
      31: const StoragePath(id: 31, name: 'Finanzen', slug: 'finanzen', path: 'finanzen/'),
    };
    sampleFields = {
      1: const CustomField(id: 1, name: 'Betrag', dataType: 'monetary'),
      2: const CustomField(id: 2, name: 'Frist', dataType: 'date'),
      3: const CustomField(id: 3, name: 'Erledigt', dataType: 'boolean'),
    };

    sampleDocs = [
      for (var i = 1; i <= 8; i++)
        Document(
          id: 100 + i,
          title: 'Jahresabrechnung Strom & Gas 2026 Dokument #$i',
          correspondent: 10 + (i % 3),
          documentType: 20 + (i % 3),
          storagePath: 30 + (i % 2),
          tags: [1, 2, 3, 4, 5, 6, 7, 8, 9],
          created: DateTime(2026, 12, i),
          modified: DateTime(2026, 12, 17, 12, i),
          customFields: [
            CustomFieldInstance(field: 1, value: 'EUR-${120 + i * 17}.45'),
            const CustomFieldInstance(field: 2, value: '2026-12-30'),
            const CustomFieldInstance(field: 3, value: false),
          ],
        ),
    ];
  });

  Widget buildInboxApp(_BenchPaperlessApi api) {
    return ProviderScope(
      overrides: [
        paperlessApiProvider.overrideWithValue(api),
        tagsProvider.overrideWith((ref) async => sampleTags),
        correspondentsProvider.overrideWith((ref) async => sampleCorrespondents),
        documentTypesProvider.overrideWith((ref) async => sampleDocTypes),
        storagePathsProvider.overrideWith((ref) async => sampleStoragePaths),
        customFieldsProvider.overrideWith((ref) async => sampleFields),
        uploadsNeedingAttentionProvider.overrideWithValue(0),
        uploadsWaitingProvider.overrideWithValue(0),
        effectiveServerCapabilitiesProvider.overrideWithValue(
          const ServerCapabilities(
            version: '3.2.0',
            aiEnabled: false,
            permissions: {},
          ),
        ),
      ],
      child: MaterialApp(
        theme: AppTheme.dark(),
        home: const InboxScreen(),
      ),
    );
  }

  Finder iconButtonByTooltip(String tooltip) => find
      .byWidgetPredicate((w) => w is IconButton && w.tooltip == tooltip)
      .hitTestable();

  bool isOnScreen(WidgetTester tester, Finder finder) {
    if (finder.evaluate().isEmpty) return false;
    final box = tester.renderObject<RenderBox>(finder.first);
    final topLeft = box.localToGlobal(Offset.zero);
    return topLeft.dx >= -10 && topLeft.dx < 380;
  }

  /// Finds the title currently displayed on the active interactive card
  /// (ignoring any detached flying-out overlay wrapped in IgnorePointer).
  String? activeCardTitle(WidgetTester tester) {
    final activeFinder = find
        .byWidgetPredicate(
          (w) =>
              w.key is ValueKey<String> &&
              (w.key! as ValueKey<String>).value.startsWith('active_'),
        );
    if (activeFinder.evaluate().isEmpty) return null;
    final texts = tester.widgetList<Text>(
      find.descendant(
        of: activeFinder.first,
        matching: find.textContaining('Dokument #'),
      ),
    );
    return texts.isEmpty ? null : texts.first.data;
  }

  testWidgets('Full Performance Benchmark Suite', (tester) async {
    // -------------------------------------------------------------------------
    // CASE 1: Swipe Drag 60+ frames (120fps / 60fps frame timings)
    // -------------------------------------------------------------------------
    final api = _BenchPaperlessApi(
      samplePdfPath: samplePdfPath,
      initialDocs: sampleDocs,
    );
    await tester.pumpWidget(buildInboxApp(api));
    // Wait for first card + PDF page 1 to load.
    await tester.pump(const Duration(milliseconds: 800));
    await tester.pumpAndSettle(const Duration(milliseconds: 500));

    final dragTimings = <FrameTiming>[];
    void dragListener(List<FrameTiming> list) => dragTimings.addAll(list);
    SchedulerBinding.instance.addTimingsCallback(dragListener);

    final center = tester.getCenter(find.byType(InboxScreen));
    final gesture = await tester.startGesture(center);
    for (var step = 0; step < 60; step++) {
      final dx = math.sin(step / 60.0 * math.pi * 2) * 14.0;
      await gesture.moveBy(Offset(dx, 0));
      await tester.pump(const Duration(milliseconds: 8));
    }
    await gesture.up();
    await tester.pumpAndSettle();

    SchedulerBinding.instance.removeTimingsCallback(dragListener);
    results['case1_swipe_drag_frames'] = _summarizeTimings(dragTimings);

    // -------------------------------------------------------------------------
    // CASE 2: Swipe Accept -> Next Card Interactive & 3-Card Rapid Burst
    // -------------------------------------------------------------------------
    final acceptSw = Stopwatch()..start();
    final acceptBtn = iconButtonByTooltip('Annehmen');
    expect(acceptBtn, findsOneWidget);
    await tester.tap(acceptBtn);
    await tester.pump();
    // Wait until Dokument #2 is the active interactive card and Annehmen is hit-testable.
    while (activeCardTitle(tester) == null ||
        !activeCardTitle(tester)!.contains('Dokument #2') ||
        !isOnScreen(tester, iconButtonByTooltip('Annehmen'))) {
      await tester.pump(const Duration(milliseconds: 8));
    }
    acceptSw.stop();
    results['case2_accept_single_ms'] = acceptSw.elapsedMilliseconds;

    // Wait for any fly-out animation to settle before 3-card burst.
    await tester.pumpAndSettle();
    final burstSw = Stopwatch()..start();
    for (final nextExpected in [3, 4, 5]) {
      await tester.tap(iconButtonByTooltip('Annehmen'));
      await tester.pump();
      while (activeCardTitle(tester) == null ||
          !activeCardTitle(tester)!.contains('Dokument #$nextExpected') ||
          !isOnScreen(tester, iconButtonByTooltip('Annehmen'))) {
        await tester.pump(const Duration(milliseconds: 8));
      }
    }
    burstSw.stop();
    results['case2_accept_burst3_ms'] = burstSw.elapsedMilliseconds;

    // -------------------------------------------------------------------------
    // CASE 4: Undo Latency (Single + Rapid 3x Undo + PDF Re-Ready)
    // -------------------------------------------------------------------------
    await tester.pumpAndSettle();
    final downloadsBeforeUndo = api.downloadCount;
    final undoSingleSw = Stopwatch()..start();
    await tester.tap(iconButtonByTooltip('Rückgängig'));
    await tester.pump();
    while (activeCardTitle(tester) == null ||
        !activeCardTitle(tester)!.contains('Dokument #4')) {
      await tester.pump(const Duration(milliseconds: 8));
    }
    final undoVisibleMs = undoSingleSw.elapsedMilliseconds;
    // Wait until PDF is loaded (delete-page button becomes enabled).
    while (true) {
      final delFinder = iconButtonByTooltip('Seite zum Löschen markieren');
      if (delFinder.evaluate().isNotEmpty) {
        final btn = tester.widget<IconButton>(delFinder.first);
        if (btn.onPressed != null) break;
      }
      if (undoSingleSw.elapsedMilliseconds > 4000) break;
      await tester.pump(const Duration(milliseconds: 8));
    }
    undoSingleSw.stop();
    final undoDownloads = api.downloadCount - downloadsBeforeUndo;
    results['case4_undo_single_visible_ms'] = undoVisibleMs;
    results['case4_undo_single_pdf_ready_ms'] = undoSingleSw.elapsedMilliseconds;
    results['case4_undo_redownloads'] = undoDownloads;

    // Rapid 3x Undo: tap 3 times 50ms apart to recover #3, #2, #1!
    await tester.pumpAndSettle();
    final rapidUndoSw = Stopwatch()..start();
    for (var i = 0; i < 3; i++) {
      final undoBtn = iconButtonByTooltip('Rückgängig');
      if (undoBtn.evaluate().isNotEmpty &&
          tester.widget<IconButton>(undoBtn.first).onPressed != null) {
        await tester.tap(undoBtn.first);
      }
      await tester.pump(const Duration(milliseconds: 50));
    }
    final rapidUndoDoneMs = rapidUndoSw.elapsedMilliseconds;
    await tester.pumpAndSettle(const Duration(milliseconds: 500));
    rapidUndoSw.stop();
    final topAfterRapidUndo = activeCardTitle(tester) ?? '';
    var restoredCount = 0;
    if (topAfterRapidUndo.contains('Dokument #1')) {
      restoredCount = 3;
    } else if (topAfterRapidUndo.contains('Dokument #2')) {
      restoredCount = 2;
    } else if (topAfterRapidUndo.contains('Dokument #3')) {
      restoredCount = 1;
    }
    results['case4_rapid_undo3_restored_count'] = restoredCount;
    results['case4_rapid_undo3_total_ms'] = rapidUndoDoneMs;

    // Ensure we have at least 1 item in undo stack before Case 5.
    if (restoredCount == 3) {
      await tester.tap(iconButtonByTooltip('Annehmen'));
      await tester.pumpAndSettle(const Duration(milliseconds: 600));
    }

    // -------------------------------------------------------------------------
    // CASE 5: Inbox Edit Page Save -> Return to Card Interactive & Undo Intact
    // -------------------------------------------------------------------------
    await tester.tap(iconButtonByTooltip('Bearbeiten'));
    await tester.pumpAndSettle();
    final listCountBeforeSave = api.listCount;
    final editSaveSw = Stopwatch()..start();
    await tester.tap(find.widgetWithText(FilledButton, 'OK'));
    await tester.pump();
    while (iconButtonByTooltip('Annehmen').evaluate().isEmpty) {
      await tester.pump(const Duration(milliseconds: 8));
    }
    editSaveSw.stop();
    // Wait for background PATCH to finish and verify undo STILL survived!
    await tester.pumpAndSettle(const Duration(milliseconds: 400));
    final undoBtnWidget = tester.widget<IconButton>(
      iconButtonByTooltip('Rückgängig').first,
    );
    results['case5_edit_save_to_card_ms'] = editSaveSw.elapsedMilliseconds;
    results['case5_edit_triggered_full_reload'] =
        api.listCount > listCountBeforeSave;
    results['case5_edit_preserved_undo'] = undoBtnWidget.onPressed != null;

    // -------------------------------------------------------------------------
    // CASE 3: Swipe Accept WITH Marked PDF Page Deletion
    // -------------------------------------------------------------------------
    await tester.pumpAndSettle(const Duration(milliseconds: 400));
    final waitPdfSw = Stopwatch()..start();
    while (waitPdfSw.elapsedMilliseconds < 3000) {
      final delFinder = iconButtonByTooltip('Seite zum Löschen markieren');
      if (delFinder.evaluate().isNotEmpty &&
          tester.widget<IconButton>(delFinder.first).onPressed != null) {
        break;
      }
      await tester.pump(const Duration(milliseconds: 8));
    }
    final activeTitleBeforeDelete = activeCardTitle(tester)!;
    await tester.tap(iconButtonByTooltip('Seite zum Löschen markieren'));
    await tester.pump();
    await tester.tap(iconButtonByTooltip('Annehmen'));
    await tester.pumpAndSettle();
    expect(find.text('Löschen & annehmen'), findsOneWidget);

    final deleteAcceptSw = Stopwatch()..start();
    await tester.tap(find.text('Löschen & annehmen'));
    await tester.pump();
    while (activeCardTitle(tester) == activeTitleBeforeDelete ||
        !isOnScreen(tester, iconButtonByTooltip('Annehmen'))) {
      await tester.pump(const Duration(milliseconds: 8));
    }
    deleteAcceptSw.stop();
    results['case3_delete_pages_accept_ms'] = deleteAcceptSw.elapsedMilliseconds;
    await tester.pumpAndSettle(const Duration(milliseconds: 600));

    // -------------------------------------------------------------------------
    // CASE 6: PDF Rendering Microbenchmark (pdfx PNG vs JPEG, Concurrent Bug)
    // -------------------------------------------------------------------------
    final pdfDoc = await PdfDocument.openFile(samplePdfPath);
    try {
      // Measure PNG render at 2x (current baseline)
      final pngSw = Stopwatch()..start();
      var pngTotalBytes = 0;
      for (var pNum = 1; pNum <= 3; pNum++) {
        final p = await pdfDoc.getPage(pNum);
        final img = await p.render(
          width: p.width * 2,
          height: p.height * 2,
          format: PdfPageImageFormat.png,
          backgroundColor: '#FFFFFF',
        );
        pngTotalBytes += img?.bytes.length ?? 0;
        await p.close();
      }
      pngSw.stop();

      // Measure concurrent getPage (reproduces inbox_screen lines 921-923 bug!)
      var concurrentFailures = 0;
      await Future.wait([
        for (final pNum in [2, 3, 4])
          () async {
            try {
              final p = await pdfDoc.getPage(pNum);
              try {
                await p.render(
                  width: p.width * 2,
                  height: p.height * 2,
                  format: PdfPageImageFormat.png,
                  backgroundColor: '#FFFFFF',
                );
              } finally {
                await p.close();
              }
            } catch (_) {
              concurrentFailures++;
            }
          }(),
      ]);

      // Measure JPEG render at display-fitted resolution (for reference)
      final jpgSw = Stopwatch()..start();
      var jpgTotalBytes = 0;
      for (var pNum = 1; pNum <= 3; pNum++) {
        final p = await pdfDoc.getPage(pNum);
        final img = await p.render(
          width: p.width * 1.8,
          height: p.height * 1.8,
          format: PdfPageImageFormat.jpeg,
          quality: 85,
          backgroundColor: '#FFFFFF',
        );
        jpgTotalBytes += img?.bytes.length ?? 0;
        await p.close();
      }
      jpgSw.stop();

      results['case6_pdfx_3pages_png_ms'] = pngSw.elapsedMilliseconds;
      results['case6_pdfx_3pages_png_kb'] = (pngTotalBytes / 1024).round();
      results['case6_pdfx_3pages_jpg_ms'] = jpgSw.elapsedMilliseconds;
      results['case6_pdfx_3pages_jpg_kb'] = (jpgTotalBytes / 1024).round();
      results['case6_pdfx_concurrent_failures'] = concurrentFailures;
    } finally {
      await pdfDoc.close();
    }

    // -------------------------------------------------------------------------
    // CASE 7: PDF Editing — PdfRendererChannel, AnnotateScreen, compressPdf
    // -------------------------------------------------------------------------
    // 7a: Native PdfRendererChannel.renderPages UI-thread stall & duration
    final renderSw = Stopwatch()..start();
    final (renderedPages, renderUiStallMs) = await _measureUiStall(
      () => PdfRendererChannel.renderPages(samplePdfPath, scale: 2.0),
    );
    renderSw.stop();
    results['case7a_native_render_6p_ms'] = renderSw.elapsedMilliseconds;
    results['case7a_native_render_ui_stall_ms'] = renderUiStallMs;
    results['case7a_native_render_pages'] = renderedPages.length;

    // 7b: AnnotateScreen open -> first page visible + UI stall
    final annotateOpenSw = Stopwatch()..start();
    final (_, annotateOpenUiStallMs) = await _measureUiStall(() async {
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: AnnotateScreen(
              pdfPath: samplePdfPath,
              title: 'Benchmark PDF',
            ),
          ),
        ),
      );
      while (find.byType(CircularProgressIndicator).evaluate().isNotEmpty) {
        await tester.pump(const Duration(milliseconds: 16));
      }
    });
    annotateOpenSw.stop();
    results['case7b_annotate_open_ms'] = annotateOpenSw.elapsedMilliseconds;
    results['case7b_annotate_open_ui_stall_ms'] = annotateOpenUiStallMs;

    // 7c: AnnotateScreen freehand drawing 60 points frame timings
    await tester.pumpAndSettle();
    final drawTimings = <FrameTiming>[];
    void drawListener(List<FrameTiming> list) => drawTimings.addAll(list);
    SchedulerBinding.instance.addTimingsCallback(drawListener);

    final canvasCenter = tester.getCenter(find.byType(InteractiveViewer));
    final drawGesture = await tester.startGesture(
      canvasCenter - const Offset(100, 50),
    );
    for (var i = 0; i < 60; i++) {
      await drawGesture.moveBy(const Offset(3.5, 1.5));
      await tester.pump(const Duration(milliseconds: 8));
    }
    await drawGesture.up();
    await tester.pumpAndSettle();
    SchedulerBinding.instance.removeTimingsCallback(drawListener);
    // Verify the drawn stroke actually committed (guards C1).
    final annotateUndo = tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, Icons.undo).first,
    );
    expect(annotateUndo.onPressed, isNotNull, reason: 'stroke must commit');
    results['case7c_annotate_draw_frames'] = _summarizeTimings(drawTimings);

    // 7d: Annotation export (buildAnnotatedPdf) duration + UI stall
    // Uses JPEG pages matching AnnotateScreen's real export path.
    final annotatePages = await PdfRendererChannel.renderPagesWithInfo(
      samplePdfPath,
      scale: 2.0,
      format: 'jpeg',
      quality: 90,
    );
    final exportSw = Stopwatch()..start();
    final (_, exportUiStallMs) = await _measureUiStall(() async {
      final stroke = Stroke(
        tool: AnnotationTool.pen,
        points: [
          for (var i = 0; i < 40; i++) Offset(50.0 + i * 5, 100.0 + i * 3),
        ],
        color: Colors.red,
        strokeWidth: 4.0,
      );
      final composited = <Uint8List>[];
      for (var i = 0; i < annotatePages.length; i++) {
        composited.add(
          await compositePageImage(
            pageImagePng: annotatePages[i].bytes,
            strokes: i == 0 ? [stroke] : const [],
            pageWidth: annotatePages[i].width,
            pageHeight: annotatePages[i].height,
          ),
        );
      }
      return buildAnnotatedPdf(
        compositeImages: composited,
        jpegQuality: 85,
      );
    });
    exportSw.stop();
    results['case7d_annotate_export_6p_ms'] = exportSw.elapsedMilliseconds;
    results['case7d_annotate_export_ui_stall_ms'] = exportUiStallMs;

    // 7e: compressPdf (6 pages, medium quality) duration + UI stall
    final compressSw = Stopwatch()..start();
    final (compressedPath, compressUiStallMs) = await _measureUiStall(
      () => compressPdf(
        inputPath: samplePdfPath,
        quality: CompressionQuality.medium,
      ),
    );
    compressSw.stop();
    final compressedKb = (await File(compressedPath).length() / 1024).round();
    results['case7e_compress_pdf_6p_ms'] = compressSw.elapsedMilliseconds;
    results['case7e_compress_pdf_ui_stall_ms'] = compressUiStallMs;
    results['case7e_compress_pdf_kb'] = compressedKb;

    binding.reportData = results;
    debugPrint('BENCH_RESULTS: $results');
  });
}
