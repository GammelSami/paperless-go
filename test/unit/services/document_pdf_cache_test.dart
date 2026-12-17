// ignore_for_file: implementation_imports
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperless_go/core/api/paperless_api.dart';
import 'package:paperless_go/core/services/document_pdf_cache.dart';
import 'package:pdfx/pdfx.dart';
import 'package:pdfx/src/renderer/interfaces/platform.dart';
import 'package:pdfx/src/renderer/io/pigeon.dart';
import 'package:pdfx/src/renderer/io/platform_pigeon.dart';

class _CountingDownloadApi extends PaperlessApi {
  _CountingDownloadApi(
    String baseUrl, {
    this.delay = Duration.zero,
    this.midDownload,
    this.serverPayload = 'v1',
  }) : super(Dio(BaseOptions(baseUrl: baseUrl)));

  final Duration delay;
  Completer<void>? midDownload;
  String serverPayload;
  int downloads = 0;

  @override
  Future<File> downloadDocumentTyped(
    int id,
    String Function(String extension) pathFor, {
    String? originalFileName,
  }) async {
    downloads++;
    final file = File(pathFor('pdf'));
    if (midDownload != null) {
      // Simulate Dio streaming partial bytes before completion.
      await file.writeAsString('%PDF-partial');
      await midDownload!.future;
    } else if (delay > Duration.zero) {
      await Future<void>.delayed(delay);
    }
    await file.writeAsString('%PDF-1.4 mock $baseUrl $id $serverPayload #$downloads');
    return file;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('doc_pdf_cache_test_');
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (call) async =>
              call.method == 'getTemporaryDirectory' ? tempDir.path : null,
        );
    await DocumentPdfCache.instance.clearAll();
  });

  tearDown(() async {
    DocumentPdfCache.instance.openPdfFile = PdfDocument.openFile;
    await DocumentPdfCache.instance.clearAll();
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  test('disk cache hit avoids redundant network download', () async {
    final api = _CountingDownloadApi('https://server-a.test/');
    final f1 = await DocumentPdfCache.instance.getOrDownloadFile(api, 42);
    final f2 = await DocumentPdfCache.instance.getOrDownloadFile(api, 42);

    expect(api.downloads, 1);
    expect(f1.path, f2.path);
    expect(await f2.readAsString(), contains('#1'));
  });

  test('concurrent downloads for same doc deduplicate into one request', () async {
    final api = _CountingDownloadApi(
      'https://server-a.test/',
      delay: const Duration(milliseconds: 30),
    );
    final results = await Future.wait([
      DocumentPdfCache.instance.getOrDownloadFile(api, 7),
      DocumentPdfCache.instance.getOrDownloadFile(api, 7),
      DocumentPdfCache.instance.getOrDownloadFile(api, 7),
    ]);

    expect(api.downloads, 1);
    expect(results.map((f) => f.path).toSet(), hasLength(1));
  });

  test('different server URLs with same doc ID never collide', () async {
    final apiA = _CountingDownloadApi('https://server-a.test/');
    final apiB = _CountingDownloadApi('https://server-b.test/');

    final fA = await DocumentPdfCache.instance.getOrDownloadFile(apiA, 10);
    final fB = await DocumentPdfCache.instance.getOrDownloadFile(apiB, 10);

    expect(fA.path, isNot(fB.path));
    expect(await fA.readAsString(), contains('server-a.test'));
    expect(await fB.readAsString(), contains('server-b.test'));
  });

  test('invalidate forces a fresh download on next access', () async {
    final api = _CountingDownloadApi('https://server-a.test/');
    await DocumentPdfCache.instance.getOrDownloadFile(api, 99);
    expect(api.downloads, 1);

    await DocumentPdfCache.instance.invalidate(api.baseUrl, 99);
    final fresh = await DocumentPdfCache.instance.getOrDownloadFile(api, 99);
    expect(api.downloads, 2);
    expect(await fresh.readAsString(), contains('#2'));
  });

  test('second caller never receives a half-written file (H2)', () async {
    final gate = Completer<void>();
    final api = _CountingDownloadApi(
      'https://server-a.test/',
      midDownload: gate,
    );
    final first = DocumentPdfCache.instance.getOrDownloadFile(api, 1);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    String? earlyContent;
    final second = DocumentPdfCache.instance.getOrDownloadFile(api, 1).then((
      f,
    ) {
      earlyContent = f.readAsStringSync();
      return f;
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(earlyContent, isNull, reason: 'must not return partial download');
    gate.complete();
    await Future.wait([first, second]);
    expect(earlyContent, contains('v1'));
    expect(api.downloads, 1);
  });

  test('fresh process: clearAll and invalidate wipe leftover disk files (H1)', () async {
    File leftover(int docId) => File(
      '${tempDir.path}/paperless_doc_cache/doc_${DocumentPdfCache.keyFor('https://server-a.test/', docId)}_v0.pdf',
    )
      ..createSync(recursive: true)
      ..writeAsStringSync('%PDF OLD');

    final f1 = leftover(1);
    await DocumentPdfCache.instance.clearAll();
    expect(f1.existsSync(), isFalse);

    final f2 = leftover(2);
    await DocumentPdfCache.instance.invalidate('https://server-a.test/', 2);
    expect(f2.existsSync(), isFalse);
  });

  test('fresh session wipes previous session disk files before serving (H1)', () async {
    final leftover = File(
      '${tempDir.path}/paperless_doc_cache/doc_${DocumentPdfCache.keyFor('https://server-a.test/', 77)}_v0.pdf',
    )
      ..createSync(recursive: true)
      ..writeAsStringSync('%PDF OLD');
    expect(leftover.existsSync(), isTrue);

    final api = _CountingDownloadApi(
      'https://server-a.test/',
      serverPayload: 'NEW',
    );
    final file = await DocumentPdfCache.instance.getOrDownloadFile(api, 77);
    expect(await file.readAsString(), contains('NEW'));
    expect(api.downloads, 1);
  });

  test('eviction/invalidation closes page before closing PdfDocument handle (H7)', () async {
    PdfxPlatform.instance = PdfxPlatformPigeon();
    DocumentPdfCache.instance.openPdfFile =
        (path) => PdfxPlatform.instance.openFile(path);
    final order = <String>[];
    final gate = Completer<void>();
    final started = Completer<void>();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    void mockPdfx(String name, Future<Object?> Function(Object?) handler) {
      messenger.setMockDecodedMessageHandler<Object?>(
        BasicMessageChannel<Object?>(
          'dev.flutter.pigeon.PdfxApi.$name',
          PdfxApi.codec,
        ),
        (m) async {
          order.add(name);
          return {'result': await handler(m)};
        },
      );
    }

    mockPdfx('openDocumentFile', (_) async => OpenReply()..id = 'd'..pagesCount = 3);
    mockPdfx('getPage', (_) async => GetPageReply()..id = 'p'..width = 100..height = 100);
    mockPdfx('renderPage', (_) async {
      started.complete();
      await gate.future;
      return RenderPageReply()
        ..data = Uint8List.fromList([1, 2])
        ..width = 1
        ..height = 1;
    });
    mockPdfx('closePage', (_) async => null);
    mockPdfx('closeDocument', (_) async => null);

    final api = _CountingDownloadApi('https://server-a.test/');
    final renderFuture = DocumentPdfCache.instance.renderPage(api, 1, 1);
    await started.future;
    final invalidateFuture = DocumentPdfCache.instance.invalidate(
      api.baseUrl,
      1,
    );
    gate.complete();
    await Future.wait([renderFuture, invalidateFuture]);

    expect(order, containsAll(['closePage', 'closeDocument']));
    expect(order.indexOf('closePage'), lessThan(order.indexOf('closeDocument')));
  });

  test('clearAll during in-flight download leaves zero files on disk (M-a)', () async {
    final gate = Completer<void>();
    final api = _GatedHeaderApi(gate);

    final future = DocumentPdfCache.instance.getOrDownloadFile(api, 1);
    Object? downloadErr;
    unawaited(
      future.then<void>((_) {}, onError: (Object e) {
        downloadErr = e;
      }),
    );

    await Future<void>.delayed(const Duration(milliseconds: 30));
    await DocumentPdfCache.instance.clearAll();
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 60));

    final dir = Directory('${tempDir.path}/paperless_doc_cache');
    final left = dir.existsSync() ? dir.listSync() : const <FileSystemEntity>[];
    expect(left, isEmpty);
    expect(downloadErr, isA<PdfCacheCancelledException>());
  });

  test('invalidation mid-download retries on new generation and returns live file', () async {
    final midDownload = Completer<void>();
    final api = _CountingDownloadApi(
      'https://server-a.test/',
      midDownload: midDownload,
      serverPayload: 'v1',
    );

    final future = DocumentPdfCache.instance.getOrDownloadFile(api, 9);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // Invalidate while v1 download is still streaming, and update server payload.
    api.serverPayload = 'v2';
    api.midDownload = null;
    await DocumentPdfCache.instance.invalidate(api.baseUrl, 9);
    midDownload.complete();

    final file = await future;
    expect(file.existsSync(), isTrue);
    expect(await file.readAsString(), contains('v2'));
  });
}

class _GatedHeaderApi extends PaperlessApi {
  _GatedHeaderApi(this.gate)
    : super(Dio(BaseOptions(baseUrl: 'https://server-a.test/')));

  final Completer<void> gate;

  @override
  Future<File> downloadDocumentTyped(
    int id,
    String Function(String extension) pathFor, {
    String? originalFileName,
  }) async {
    await gate.future;
    final file = File(pathFor('pdf'))..createSync(recursive: true);
    await file.writeAsString('%PDF secret');
    return file;
  }
}
