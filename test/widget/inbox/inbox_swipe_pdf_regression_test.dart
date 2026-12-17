// ignore_for_file: implementation_imports
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:paperless_go/core/api/api_providers.dart';
import 'package:paperless_go/core/api/paperless_api.dart';
import 'package:paperless_go/core/api/server_capabilities.dart';
import 'package:paperless_go/core/models/api_response.dart';
import 'package:paperless_go/core/models/document.dart';
import 'package:paperless_go/core/models/tag.dart';
import 'package:paperless_go/core/services/document_pdf_cache.dart';
import 'package:paperless_go/core/theme.dart';
import 'package:paperless_go/features/inbox/inbox_screen.dart';
import 'package:paperless_go/features/upload_queue/upload_queue_notifier.dart';
import 'package:paperless_go/shared/widgets/document_paper.dart';
import 'package:pdfx/pdfx.dart';
import 'package:pdfx/src/renderer/interfaces/platform.dart';
import 'package:pdfx/src/renderer/io/pigeon.dart';
import 'package:pdfx/src/renderer/io/platform_pigeon.dart';

class _RegressionApi extends PaperlessApi {
  _RegressionApi()
    : super(
        Dio(
          BaseOptions(
            baseUrl: 'http://regression.local/',
            headers: {'Authorization': 'Token x'},
          ),
        ),
      );

  final pagesOnServer = {1: 3, 2: 3, 3: 3};
  final payloadSuffix = <int, String>{};
  final downloads = <int>[];
  Completer<void>? del;
  Completer<void>? dl;
  bool asyncDelete = false;
  bool loseDeleteResponse = false;
  bool rejectDelete400 = false;
  bool offlineDelete = false;
  int failNextDownloads = 0;
  final deleteCalls = <List<int>>[];
  void Function()? pendingDelete;
  Completer<Document>? upd;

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
  }) async => PaginatedResponse(
    count: 3,
    next: null,
    previous: null,
    results: [
      for (var i = 1; i <= 3; i++)
        Document(id: i, title: 'Doc $i', tags: const [1]),
    ],
  );

  @override
  Future<void> deletePages(int d, List<int> p) async {
    await del?.future;
    deleteCalls.add(List.of(p));
    if (offlineDelete) {
      offlineDelete = false;
      throw DioException(
        requestOptions: RequestOptions(path: 'api/documents/bulk_edit/'),
        type: DioExceptionType.connectionError,
      );
    }
    if (rejectDelete400) {
      rejectDelete400 = false;
      throw DioException(
        requestOptions: RequestOptions(path: 'api/documents/bulk_edit/'),
        type: DioExceptionType.badResponse,
        response: Response(
          requestOptions: RequestOptions(path: 'api/documents/bulk_edit/'),
          statusCode: 400,
        ),
      );
    }
    if (loseDeleteResponse) {
      loseDeleteResponse = false;
      // Server applied the delete; archive PDF is rebuilt later; response lost.
      pendingDelete = () => pagesOnServer[d] = pagesOnServer[d]! - p.length;
      throw DioException(
        requestOptions: RequestOptions(path: 'api/documents/bulk_edit/'),
        type: DioExceptionType.receiveTimeout,
      );
    }
    if (asyncDelete) {
      pendingDelete = () => pagesOnServer[d] = pagesOnServer[d]! - p.length;
    } else {
      pagesOnServer[d] = pagesOnServer[d]! - p.length;
    }
  }

  @override
  Future<Document> updateDocument(int id, Map<String, dynamic> data) async {
    final u = upd;
    if (u != null) return u.future;
    return Document(
      id: id,
      title: 'Doc $id',
      tags: (data['tags'] as List).cast<int>(),
    );
  }

  @override
  Future<File> downloadDocumentTyped(
    int id,
    String Function(String) pathFor, {
    String? originalFileName,
  }) async {
    downloads.add(id);
    if (failNextDownloads > 0 && id == 1) {
      failNextDownloads--;
      throw DioException(
        requestOptions: RequestOptions(path: 'api/documents/$id/download/'),
        type: DioExceptionType.connectionError,
      );
    }
    final count = pagesOnServer[id];
    final suffix = payloadSuffix[id] ?? '';
    final path = pathFor('pdf');
    if (dl != null && id == 1) await dl!.future;
    return File(path)
      ..createSync(recursive: true)
      ..writeAsStringSync('$count$suffix');
  }
}

Uint8List _solidPage(int v) {
  final i = img.Image(width: 60, height: 85);
  img.fill(i, color: img.ColorRgb8(v, v, v));
  return Uint8List.fromList(img.encodePng(i));
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late _RegressionApi api;
  late GlobalKey boundary;

  Future<void> settle(WidgetTester t, [int n = 25]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 8)));
      await t.pump(const Duration(milliseconds: 30));
    }
  }

  void mockPdfx(String method, Object? Function(Object?) handler) {
    binding.defaultBinaryMessenger.setMockDecodedMessageHandler<Object?>(
      BasicMessageChannel<Object?>(
        'dev.flutter.pigeon.PdfxApi.$method',
        PdfxApi.codec,
      ),
      (m) async => {'result': handler((m as List).first)},
    );
  }

  Future<void> start(WidgetTester t) async {
    boundary = GlobalKey();
    PdfxPlatform.instance = PdfxPlatformPigeon();
    DocumentPdfCache.instance.openPdfFile =
        (path) => PdfxPlatform.instance.openFile(path);
    tmp = Directory.systemTemp.createTempSync('inbox_reg_');
    api = _RegressionApi();
    const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      pathChannel,
      (_) async => tmp.path,
    );
    var docSeq = 0;
    mockPdfx(
      'openDocumentFile',
      (m) => OpenReply()
        ..id = 'd${docSeq++}'
        ..pagesCount = int.parse(
          File((m as OpenPathMessage).path!)
              .readAsStringSync()
              .split(':')
              .first,
        ),
    );
    mockPdfx(
      'getPage',
      (m) => GetPageReply()
        ..id = '${(m as GetPageMessage).pageNumber}'
        ..width = 60
        ..height = 85,
    );
    mockPdfx(
      'renderPage',
      (m) => RenderPageReply()
        ..data = _solidPage((m as RenderPageMessage).pageId == '1' ? 0 : 255)
        ..width = 60
        ..height = 85,
    );
    mockPdfx('closePage', (_) => null);
    mockPdfx('closeDocument', (_) => null);

    await t.runAsync(() => DocumentPdfCache.instance.clearAll());
    addTearDown(() async {
      DocumentPdfCache.instance.openPdfFile = PdfDocument.openFile;
      DocumentPdfCache.instance.mutationRecheckDelays =
          DocumentPdfCache.defaultMutationRecheckDelays;
      await DocumentPdfCache.instance.clearAll();
      binding.defaultBinaryMessenger.setMockMethodCallHandler(pathChannel, null);
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    t.view.physicalSize = const Size(400, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);

    await t.pumpWidget(
      ProviderScope(
        overrides: [
          paperlessApiProvider.overrideWithValue(api),
          tagsProvider.overrideWith(
            (ref) async => {
              1: const Tag(id: 1, name: 'I', slug: 'i', isInboxTag: true),
            },
          ),
          correspondentsProvider.overrideWith((ref) async => {}),
          documentTypesProvider.overrideWith((ref) async => {}),
          storagePathsProvider.overrideWith((ref) async => {}),
          customFieldsProvider.overrideWith((ref) async => {}),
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
        child: RepaintBoundary(
          key: boundary,
          child: MaterialApp(theme: AppTheme.dark(), home: const InboxScreen()),
        ),
      ),
    );
    await settle(t);
    // Drain CachedNetworkImage's one-time 10s cache-store cleanup timer so
    // individual tests pass cleanly in any execution order.
    await t.pump(const Duration(seconds: 11));
  }

  Finder active(int id) => find.byKey(ValueKey('active_$id'));
  Finder btn(int id, String tip) => find.descendant(
    of: active(id),
    matching: find.byWidgetPredicate((w) => w is IconButton && w.tooltip == tip),
  );

  testWidgets('deleting pages must not re-cache the pre-delete PDF (C3)', (
    t,
  ) async {
    await start(t);
    final before = api.downloads.where((i) => i == 1).length;
    await t.tapAt(const Offset(300, 200));
    await settle(t, 8);
    await t.tap(btn(1, 'Seite zum Löschen markieren'));
    await t.pump();
    api.del = Completer();
    await t.tap(btn(1, 'Annehmen'));
    await settle(t, 8);
    await t.tap(find.text('Löschen & annehmen'));
    await settle(t);

    final during = api.downloads.where((i) => i == 1).length - before;
    expect(during, 0, reason: 'flying card must not download pre-delete PDF');

    api.del!.complete();
    await settle(t);
    await t.tap(btn(2, 'Rückgängig'));
    await settle(t);

    final shown =
        DocumentPdfCache.instance.peek('http://regression.local/', 1)?.pageCount;
    expect(shown, api.pagesOnServer[1]);
    // Drain CachedNetworkImage's 10s cache-store cleanup timer.
    await t.pump(const Duration(seconds: 11));
  });

  testWidgets('rollback during a drag must not leave the card displaced (M2)', (
    t,
  ) async {
    await start(t);
    final card = find
        .descendant(
          of: active(1),
          matching: find.byType(OpaqueDocumentPaperImage),
        )
        .first;
    final home = t.getTopLeft(card).dx;
    api.upd = Completer();
    await t.tap(btn(1, 'Annehmen'));
    await settle(t, 12);

    final g = await t.startGesture(const Offset(200, 300));
    for (var i = 0; i < 10; i++) {
      await g.moveBy(const Offset(10, 0));
      await t.pump();
    }
    api.upd!.completeError(
      DioException(
        requestOptions: RequestOptions(path: 'x'),
        type: DioExceptionType.connectionError,
      ),
    );
    await settle(t, 5);
    await g.up();
    await settle(t, 30);

    final now = t
        .getTopLeft(
          find
              .descendant(
                of: active(1),
                matching: find.byType(OpaqueDocumentPaperImage),
              )
              .first,
        )
        .dx;
    expect(now, closeTo(home, 1));
    await t.pump(const Duration(seconds: 7));
  });

  testWidgets('paging after image cache cleared shows page 2 in dark mode (C2)', (
    t,
  ) async {
    addTearDown(clearDarkBakedDocumentImages);
    await start(t);
    imageCache.clear();
    imageCache.clearLiveImages();
    await t.tapAt(const Offset(300, 200));
    await settle(t);

    final px = await t.runAsync(() async {
      final im =
          await (boundary.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary)
              .toImage();
      final val = (await im.toByteData(format: ui.ImageByteFormat.rawRgba))!
          .getUint8((200 * 400 + 200) * 4);
      im.dispose();
      return val;
    });
    expect(px, 0x0D, reason: 'page 2 (white) must render as 0x0D in dark mode');
  });

  testWidgets('undo while deletePages and download are in flight still renders PDF (R2)', (
    t,
  ) async {
    await start(t);
    api.del = Completer();

    await t.tapAt(const Offset(300, 200));
    await settle(t, 8);
    await t.tap(btn(1, 'Seite zum Löschen markieren'));
    await t.pump();
    await t.tap(btn(1, 'Annehmen'));
    await settle(t, 8);
    await t.tap(find.text('Löschen & annehmen'));
    await settle(t, 12);

    api.dl = Completer();
    await t.tap(btn(2, 'Rückgängig'));
    await settle(t, 5);
    api.del!.complete();
    await settle(t, 10);
    api.dl!.complete();
    api.dl = null;
    await settle(t, 40);

    final rendered = find
        .descendant(
          of: active(1),
          matching: find.byType(OpaqueDocumentPaperImage),
        )
        .evaluate()
        .length;
    expect(rendered, 1);
    expect(DocumentPdfCache.instance.peek(api.baseUrl, 1)?.pageCount, 2);
  });

  testWidgets('async Celery page deletion never caches stale PDF and refreshes preview (R1)', (
    t,
  ) async {
    await start(t);
    api.asyncDelete = true;

    await t.tapAt(const Offset(300, 200));
    await settle(t, 8);
    await t.tap(btn(1, 'Seite zum Löschen markieren'));
    await t.pump();
    await t.tap(btn(1, 'Annehmen'));
    await settle(t, 8);
    await t.tap(find.text('Löschen & annehmen'));
    await settle(t, 12);

    await t.tap(btn(2, 'Rückgängig'));
    await settle(t);

    // While Celery hasn't finished yet, page deletion must be disabled with a
    // clear status tooltip so the user cannot mark a wrong page index.
    expect(DocumentPdfCache.instance.isAwaitingServerMutation(api.baseUrl, 1), isTrue);
    final markBtn = t.widget<IconButton>(
      btn(1, 'PDF wird auf dem Server aktualisiert…'),
    );
    expect(markBtn.onPressed, isNull);

    // Celery finishes rebuilding the 2-page archive PDF on the server.
    api.pendingDelete!();
    await settle(t, 60);

    expect(DocumentPdfCache.instance.peek(api.baseUrl, 1)?.pageCount, 2);
    expect(DocumentPdfCache.instance.isAwaitingServerMutation(api.baseUrl, 1), isFalse);
    final file = await t.runAsync(
      () => DocumentPdfCache.instance.getOrDownloadFile(api, 1),
    );
    expect(file!.readAsStringSync(), '2');
  });

  Future<void> markAndDelete(WidgetTester t, int id) async {
    await t.tapAt(const Offset(300, 200));
    await settle(t, 8);
    await t.tap(btn(id, 'Seite zum Löschen markieren'));
    await t.pump();
    await t.tap(btn(id, 'Annehmen'));
    await settle(t, 8);
    await t.tap(find.text('Löschen & annehmen'));
    await settle(t, 25);
  }

  testWidgets('lost deletePages response keeps marking blocked until server PDF updates (R3-1)', (
    t,
  ) async {
    await start(t);
    api.loseDeleteResponse = true;
    await markAndDelete(t, 1);

    expect(DocumentPdfCache.instance.isAwaitingServerMutation(api.baseUrl, 1), isTrue);
    final disabledBtn = t.widget<IconButton>(
      btn(1, 'PDF wird auf dem Server aktualisiert…'),
    );
    expect(disabledBtn.onPressed, isNull);

    // Server Celery job finishes rebuilding the 2-page PDF.
    api.pendingDelete!();
    await settle(t, 60);

    expect(DocumentPdfCache.instance.peek(api.baseUrl, 1)?.pageCount, 2);
    expect(DocumentPdfCache.instance.isAwaitingServerMutation(api.baseUrl, 1), isFalse);
    expect(api.deleteCalls, hasLength(1));
    await t.pump(const Duration(seconds: 7));
  });

  testWidgets('400 rejection on deletePages clears mutation guard and re-enables marking (R3-1)', (
    t,
  ) async {
    await start(t);
    api.rejectDelete400 = true;
    await markAndDelete(t, 1);

    expect(DocumentPdfCache.instance.isAwaitingServerMutation(api.baseUrl, 1), isFalse);
    final enabledBtn = t.widget<IconButton>(
      btn(1, 'Seite zum Löschen markieren'),
    );
    expect(enabledBtn.onPressed, isNotNull);
    await t.pump(const Duration(seconds: 7));
  });

  testWidgets('slow Celery job beyond backoff window still resolves while card stays mounted (R3-2a)', (
    t,
  ) async {
    DocumentPdfCache.instance.mutationRecheckDelays = const [
      Duration(milliseconds: 10),
      Duration(milliseconds: 10),
    ];
    await start(t);
    api.asyncDelete = true;
    await markAndDelete(t, 1);
    await t.tap(btn(2, 'Rückgängig'));
    await settle(t, 10);

    // Wait well past the 2-step backoff schedule (8+ ticks with 10ms delays).
    await settle(t, 25);
    expect(DocumentPdfCache.instance.isAwaitingServerMutation(api.baseUrl, 1), isTrue);

    api.pendingDelete!();
    await settle(t, 35);

    expect(DocumentPdfCache.instance.peek(api.baseUrl, 1)?.pageCount, 2);
    expect(DocumentPdfCache.instance.isAwaitingServerMutation(api.baseUrl, 1), isFalse);
  });

  testWidgets('swipe away then undo re-checks pending server mutation on remount (R3-2b)', (
    t,
  ) async {
    await start(t);
    api.asyncDelete = true;
    await markAndDelete(t, 1);
    await t.tap(btn(2, 'Rückgängig'));
    await settle(t, 8);

    // Swipe card 1 away (unmounting cancels its recheck timer).
    await t.tap(btn(1, 'Annehmen'));
    await settle(t, 15);

    // Celery finishes while card 1 is off-screen.
    api.pendingDelete!();

    // Undo brings card 1 back; ensureMutationRecheck picks up 2 pages.
    await t.tap(btn(2, 'Rückgängig'));
    await settle(t, 45);

    expect(DocumentPdfCache.instance.peek(api.baseUrl, 1)?.pageCount, 2);
    expect(DocumentPdfCache.instance.isAwaitingServerMutation(api.baseUrl, 1), isFalse);
  });

  testWidgets('later rotate/reprocess mutation never downgrades pending delete guard (R3-4)', (
    t,
  ) async {
    await start(t);
    api.asyncDelete = true;
    await markAndDelete(t, 1);
    await t.tap(btn(2, 'Rückgängig'));
    await settle(t);

    expect(DocumentPdfCache.instance.isAwaitingServerMutation(api.baseUrl, 1), isTrue);
    await t.runAsync(
      () => DocumentPdfCache.instance.markServerPdfMutated(api.baseUrl, 1),
    );
    await settle(t, 10);

    expect(DocumentPdfCache.instance.isAwaitingServerMutation(api.baseUrl, 1), isTrue);
    final disabledBtn = t.widget<IconButton>(
      btn(1, 'PDF wird auf dem Server aktualisiert…'),
    );
    expect(disabledBtn.onPressed, isNull);
  });

  testWidgets('clearAll during prefetch never leaks unhandled async exception (R3-5)', (
    t,
  ) async {
    await start(t);
    Object? unhandled;
    await t.runAsync(() async {
      await DocumentPdfCache.instance.clearAll();
      await runZonedGuarded(() async {
        api.dl = Completer();
        DocumentPdfCache.instance.prefetchDocument(api, 1);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await DocumentPdfCache.instance.clearAll();
        api.dl!.complete();
        await Future<void>.delayed(const Duration(milliseconds: 60));
      }, (e, _) => unhandled = e);
    });
    expect(unhandled, isNull);
    await t.pump(const Duration(seconds: 11));
  });

  testWidgets('rotate/reprocess never resets open page and caps background polling (R4-1)', (
    t,
  ) async {
    DocumentPdfCache.instance.mutationRecheckDelays = const [
      Duration(milliseconds: 10),
      Duration(milliseconds: 10),
    ];
    await start(t);

    // Simulate Rotate/Reprocess from detail view while bytes haven't changed yet.
    await t.runAsync(
      () => DocumentPdfCache.instance.markServerPdfMutated(api.baseUrl, 1),
    );
    await settle(t, 12);

    // Navigate to page 2 and mark it so any unintended reset back to page 1
    // would immediately make the "Wird beim Annehmen gelöscht" overlay vanish.
    await t.tapAt(const Offset(300, 200));
    await settle(t, 6);
    await t.tap(btn(1, 'Seite zum Löschen markieren'));
    await t.pump();
    expect(find.text('Wird beim Annehmen gelöscht'), findsOneWidget);

    // Let all bounded background attempts complete while server bytes stay identical.
    await settle(t, 30);
    final downloadsAfterCap = api.downloads.where((id) => id == 1).length;

    // Card must stay on page 2 (no thumbnail flash / page-1 jump!).
    expect(find.text('Wird beim Annehmen gelöscht'), findsOneWidget);

    // Wait longer and prove polling stopped cleanly after the cap.
    await settle(t, 20);
    expect(api.downloads.where((id) => id == 1).length, downloadsAfterCap);
  });

  testWidgets('rotate resolves automatically once PDF bytes change on server (R4-1)', (
    t,
  ) async {
    DocumentPdfCache.instance.mutationRecheckDelays = const [
      Duration(milliseconds: 10),
      Duration(milliseconds: 10),
    ];
    await start(t);

    await t.runAsync(
      () => DocumentPdfCache.instance.markServerPdfMutated(api.baseUrl, 1),
    );
    await settle(t, 12);

    // Server finishes rotating PDF (same 3 pages, new bytes).
    api.payloadSuffix[1] = ':rotated';
    await settle(t, 30);

    final downloadsAfterResolve = api.downloads.where((id) => id == 1).length;
    await settle(t, 15);
    // Once resolved, no further background downloads happen (and promoting
    // the fresh file avoided even a second reload download!).
    expect(api.downloads.where((id) => id == 1).length, downloadsAfterResolve);
    final file = await t.runAsync(
      () => DocumentPdfCache.instance.getOrDownloadFile(api, 1),
    );
    expect(file!.readAsStringSync(), '3:rotated');
  });

  testWidgets('offline connectionError on deletePages immediately re-enables marking (R4-2)', (
    t,
  ) async {
    DocumentPdfCache.instance.mutationRecheckDelays = const [
      Duration(milliseconds: 10),
      Duration(milliseconds: 10),
    ];
    await start(t);
    api.offlineDelete = true;
    await markAndDelete(t, 1);

    expect(DocumentPdfCache.instance.isAwaitingServerMutation(api.baseUrl, 1), isFalse);
    final enabledBtn = t.widget<IconButton>(
      btn(1, 'Seite zum Löschen markieren'),
    );
    expect(enabledBtn.onPressed, isNotNull);

    final downloadsBefore = api.downloads.where((id) => id == 1).length;
    await settle(t, 20);
    expect(api.downloads.where((id) => id == 1).length, downloadsBefore);
    await t.pump(const Duration(seconds: 7));
  });

  testWidgets('transient download error during pending mutation does not stop polling (R4-3)', (
    t,
  ) async {
    DocumentPdfCache.instance.mutationRecheckDelays = const [
      Duration(milliseconds: 15),
      Duration(milliseconds: 15),
    ];
    await start(t);
    api.loseDeleteResponse = true;
    // Fail both the initial reload AND the first background re-check!
    api.failNextDownloads = 2;
    await markAndDelete(t, 1);

    // Card is still on thumbnail with mutation pending.
    expect(DocumentPdfCache.instance.isAwaitingServerMutation(api.baseUrl, 1), isTrue);

    // Server finishes delete and network recovers on subsequent re-check.
    api.pendingDelete!();
    await settle(t, 45);

    expect(DocumentPdfCache.instance.peek(api.baseUrl, 1)?.pageCount, 2);
    expect(DocumentPdfCache.instance.isAwaitingServerMutation(api.baseUrl, 1), isFalse);
    final rendered = find
        .descendant(
          of: active(1),
          matching: find.byType(OpaqueDocumentPaperImage),
        )
        .evaluate()
        .length;
    expect(rendered, 1);
    await t.pump(const Duration(seconds: 11));
  });

  testWidgets('delete polling continues after intermediate rotate changes bytes (R5-1)', (
    t,
  ) async {
    DocumentPdfCache.instance.mutationRecheckDelays = const [
      Duration(milliseconds: 15),
      Duration(milliseconds: 15),
    ];
    await start(t);
    api.asyncDelete = true;
    await markAndDelete(t, 1);
    await t.tap(btn(2, 'Rückgängig'));
    await settle(t, 12);

    // Concurrent rotate changes PDF bytes first while page count is still 3.
    api.payloadSuffix[1] = ':rotated';
    await settle(t, 25);
    expect(DocumentPdfCache.instance.peek(api.baseUrl, 1)?.pageCount, 3);
    expect(DocumentPdfCache.instance.isAwaitingServerMutation(api.baseUrl, 1), isTrue);

    // Server now finishes page deletion (2 pages): polling must still be alive
    // and resolve automatically.
    api.pendingDelete!();
    await settle(t, 35);
    expect(DocumentPdfCache.instance.peek(api.baseUrl, 1)?.pageCount, 2);
    expect(DocumentPdfCache.instance.isAwaitingServerMutation(api.baseUrl, 1), isFalse);
  });

  testWidgets('overlapping rotates still pick up the second rotated PDF (R5-2)', (
    t,
  ) async {
    DocumentPdfCache.instance.mutationRecheckDelays = const [
      Duration(milliseconds: 15),
      Duration(milliseconds: 15),
    ];
    await start(t);

    // User triggers Rotate twice before the first completes.
    await t.runAsync(() async {
      await DocumentPdfCache.instance.markServerPdfMutated(api.baseUrl, 1);
      await DocumentPdfCache.instance.markServerPdfMutated(api.baseUrl, 1);
    });
    await settle(t, 12);

    // First rotate completes on server.
    api.payloadSuffix[1] = ':rot1';
    await settle(t, 25);

    // Second rotate completes on server shortly after.
    api.payloadSuffix[1] = ':rot2';
    await settle(t, 30);

    final file = await t.runAsync(
      () => DocumentPdfCache.instance.getOrDownloadFile(api, 1),
    );
    expect(file!.readAsStringSync(), '3:rot2');
  });
}
