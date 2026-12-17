import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperless_go/core/api/api_providers.dart';
import 'package:paperless_go/core/api/paperless_api.dart';
import 'package:paperless_go/core/models/api_response.dart';
import 'package:paperless_go/core/models/document.dart';
import 'package:paperless_go/core/models/tag.dart';
import 'package:paperless_go/core/services/document_pdf_cache.dart';
import 'package:paperless_go/features/inbox/inbox_notifier.dart';

class _QueuedFakeApi extends PaperlessApi {
  _QueuedFakeApi(this.initialDocs)
    : super(Dio(BaseOptions(baseUrl: 'http://fake.local/')));

  final List<Document> initialDocs;
  final List<String> ops = [];

  final Map<int, Completer<Document>> updateCompleters = {};
  final Map<int, Completer<void>> deletePagesCompleters = {};
  Completer<void>? page2Completer;
  List<Document>? page2Docs;
  bool hasNextOnPage1 = false;

  bool failNextUpdate = false;
  bool failNextDeletePages = false;
  int updateCallIndex = 0;
  final Map<int, Completer<Document>> updateCallCompleters = {};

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
    ops.add('list:$page');
    if (page == 2) {
      if (page2Completer != null) await page2Completer!.future;
      final p2 = page2Docs ?? const [];
      return PaginatedResponse(
        count: initialDocs.length + p2.length,
        next: null,
        previous: null,
        results: List.of(p2),
      );
    }
    return PaginatedResponse(
      count: initialDocs.length + (page2Docs?.length ?? 0),
      next: hasNextOnPage1 ? 'page2' : null,
      previous: null,
      results: List.of(initialDocs),
    );
  }

  @override
  Future<void> deletePages(int documentId, List<int> pages) async {
    ops.add('deletePages:$documentId:${pages.join(",")}');
    final custom = deletePagesCompleters.remove(documentId);
    if (custom != null) return custom.future;
    if (failNextDeletePages) {
      failNextDeletePages = false;
      throw DioException(
        requestOptions: RequestOptions(path: 'api/documents/bulk_edit/'),
        type: DioExceptionType.badResponse,
        response: Response(
          requestOptions: RequestOptions(path: 'api/documents/bulk_edit/'),
          statusCode: 500,
        ),
      );
    }
  }

  @override
  Future<Document> updateDocument(int id, Map<String, dynamic> data) async {
    final callIdx = updateCallIndex++;
    ops.add('update:$id:${data['tags'] ?? data['title']}');
    final byCall = updateCallCompleters.remove(callIdx);
    if (byCall != null) return byCall.future;
    final custom = updateCompleters.remove(id);
    if (custom != null) return custom.future;
    if (failNextUpdate) {
      failNextUpdate = false;
      throw DioException(
        requestOptions: RequestOptions(path: 'api/documents/$id/'),
        type: DioExceptionType.connectionError,
      );
    }
    final base = initialDocs.firstWhere((d) => d.id == id);
    return base.copyWith(
      title: (data['title'] as String?) ?? base.title,
      tags: (data['tags'] as List?)?.cast<int>() ?? base.tags,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmpDir;
  setUp(() async {
    tmpDir = Directory.systemTemp.createTempSync('inbox_notifier_test_');
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async => tmpDir.path);
    await DocumentPdfCache.instance.clearAll();
  });
  tearDown(() async {
    await DocumentPdfCache.instance.clearAll();
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
  });

  final tags = {
    1: const Tag(id: 1, name: 'Inbox', slug: 'inbox', isInboxTag: true),
    2: const Tag(id: 2, name: 'Tax', slug: 'tax'),
  };

  List<Document> makeDocs() => const [
    Document(id: 1, title: 'Doc 1', tags: [1, 2]),
    Document(id: 2, title: 'Doc 2', tags: [1]),
    Document(id: 3, title: 'Doc 3', tags: [1]),
  ];

  ProviderContainer createContainer(_QueuedFakeApi api) {
    final container = ProviderContainer(
      overrides: [
        paperlessApiProvider.overrideWithValue(api),
        tagsProvider.overrideWith((ref) async => tags),
      ],
    );
    // Keep autoDispose provider alive for the test, mirroring InboxScreen.
    final sub = container.listen(inboxNotifierProvider, (_, __) {});
    addTearDown(() {
      sub.close();
      container.dispose();
    });
    return container;
  }

  group('InboxNotifier optimistic workflows', () {
    test('acceptOptimistic removes card immediately before PATCH finishes', () async {
      final api = _QueuedFakeApi(makeDocs());
      final pendingPatch = Completer<Document>();
      api.updateCompleters[1] = pendingPatch;

      final container = createContainer(api);
      await container.read(tagsProvider.future);
      await container.read(inboxNotifierProvider.future);

      final notifier = container.read(inboxNotifierProvider.notifier);
      notifier.acceptOptimistic(makeDocs().first);

      // UI state updates synchronously while PATCH is still pending.
      final immediate = container.read(inboxNotifierProvider).requireValue;
      expect(immediate.documents.map((d) => d.id), [2, 3]);
      expect(immediate.totalCount, 2);
      expect(immediate.canUndo, isTrue);

      pendingPatch.complete(const Document(id: 1, title: 'Doc 1', tags: [2]));
      await Future<void>.delayed(Duration.zero);
      expect(
        api.ops.where((o) => !o.startsWith('list:')),
        ['update:1:[2]'],
      );
    });

    test('acceptOptimistic rolls back card and emits actionError on API failure', () async {
      final api = _QueuedFakeApi(makeDocs())..failNextUpdate = true;
      final container = createContainer(api);
      await container.read(tagsProvider.future);
      await container.read(inboxNotifierProvider.future);

      container
          .read(inboxNotifierProvider.notifier)
          .acceptOptimistic(makeDocs().first);

      await Future<void>.delayed(const Duration(milliseconds: 20));
      final state = container.read(inboxNotifierProvider).requireValue;
      expect(state.documents.map((d) => d.id), [1, 2, 3]);
      expect(state.totalCount, 3);
      expect(state.canUndo, isFalse);
      expect(state.actionError, contains('Annehmen fehlgeschlagen'));
    });

    test('acceptOptimistic with deletePages runs deletePages before PATCH and rolls back on failure', () async {
      final api = _QueuedFakeApi(makeDocs())..failNextDeletePages = true;
      final container = createContainer(api);
      await container.read(tagsProvider.future);
      await container.read(inboxNotifierProvider.future);

      container
          .read(inboxNotifierProvider.notifier)
          .acceptOptimistic(makeDocs().first, deletePages: const [2, 3]);

      await Future<void>.delayed(const Duration(milliseconds: 20));
      final state = container.read(inboxNotifierProvider).requireValue;
      expect(
        api.ops.where((o) => !o.startsWith('list:')),
        ['deletePages:1:2,3'],
      );
      expect(state.documents.map((d) => d.id), [1, 2, 3]);
      expect(state.actionError, contains('Seitenlöschen-Status unklar'));
      expect(
        DocumentPdfCache.instance.isAwaitingServerMutation(api.baseUrl, 1),
        isTrue,
      );
    });

    test('rapid 3x undoLastAcceptOptimistic restores all 3 cards without dropping taps', () async {
      final docs = makeDocs();
      final api = _QueuedFakeApi(docs);
      final container = createContainer(api);
      await container.read(tagsProvider.future);
      await container.read(inboxNotifierProvider.future);

      final notifier = container.read(inboxNotifierProvider.notifier);
      for (final d in docs) {
        notifier.acceptOptimistic(d);
      }
      expect(container.read(inboxNotifierProvider).requireValue.documents, isEmpty);

      // Rapid back-to-back undos without awaiting network.
      notifier.undoLastAcceptOptimistic();
      notifier.undoLastAcceptOptimistic();
      notifier.undoLastAcceptOptimistic();

      final restored = container.read(inboxNotifierProvider).requireValue;
      expect(restored.documents.map((d) => d.id), [1, 2, 3]);
      expect(restored.totalCount, 3);
      expect(restored.canUndo, isFalse);
    });

    test('undo while accept is failing skips redundant undo PATCH', () async {
      final docs = makeDocs();
      final api = _QueuedFakeApi(docs);
      final failingAccept = Completer<Document>();
      api.updateCallCompleters[0] = failingAccept;

      final container = createContainer(api);
      await container.read(tagsProvider.future);
      await container.read(inboxNotifierProvider.future);

      final notifier = container.read(inboxNotifierProvider.notifier);
      notifier.acceptOptimistic(docs.first);
      // Let the queued accept op start and attach to failingAccept.future.
      await Future<void>.delayed(const Duration(milliseconds: 5));
      notifier.undoLastAcceptOptimistic();

      // Now fail the in-flight accept.
      failingAccept.completeError(
        DioException(
          requestOptions: RequestOptions(path: 'api/documents/1/'),
          type: DioExceptionType.connectionError,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));

      // Only the initial accept PATCH was ever sent; undo saw acceptFailed and skipped.
      expect(api.ops.where((o) => !o.startsWith('list:')), hasLength(1));
      final state = container.read(inboxNotifierProvider).requireValue;
      expect(state.documents.map((d) => d.id), [1, 2, 3]);
      expect(state.actionError, isNull);
    });

    test('editDocumentOptimistic updates in-place, preserves undo, and serializes before accept', () async {
      final docs = makeDocs();
      final api = _QueuedFakeApi(docs);
      final editCompleter = Completer<Document>();
      api.updateCallCompleters[0] = editCompleter;

      final container = createContainer(api);
      await container.read(tagsProvider.future);
      await container.read(inboxNotifierProvider.future);

      final notifier = container.read(inboxNotifierProvider.notifier);
      // Accept doc 1 so undo stack is non-empty.
      notifier.acceptOptimistic(docs[0]);
      await Future<void>.delayed(const Duration(milliseconds: 10));

      // Edit doc 2 optimistically.
      final edited = docs[1].copyWith(title: 'Updated Title', tags: [1, 2]);
      notifier.editDocumentOptimistic(
        original: docs[1],
        optimisticDoc: edited,
        patch: {'title': 'Updated Title', 'tags': [1, 2]},
      );

      final afterEdit = container.read(inboxNotifierProvider).requireValue;
      expect(afterEdit.documents.first.title, 'Updated Title');
      expect(afterEdit.canUndo, isTrue);

      // Immediately accept doc 2 while edit PATCH is still in flight.
      notifier.acceptOptimistic(edited);
      editCompleter.complete(edited);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      // Edit PATCH ran strictly before Accept PATCH for doc 2.
      final doc2Ops = api.ops.where((op) => op.startsWith('update:2:')).toList();
      expect(doc2Ops, ['update:2:[1, 2]', 'update:2:[2]']);
    });

    test('tags failing to load rolls back accept without unhandled error (H3)', () async {
      final api = _QueuedFakeApi(makeDocs());
      Object? unhandled;
      await runZonedGuarded(() async {
        final container = ProviderContainer(
          overrides: [
            paperlessApiProvider.overrideWithValue(api),
            tagsProvider.overrideWith((ref) async {
              throw DioException(
                requestOptions: RequestOptions(path: 'api/tags/'),
                type: DioExceptionType.connectionError,
              );
            }),
          ],
        );
        final sub = container.listen(inboxNotifierProvider, (_, __) {});
        addTearDown(() {
          sub.close();
          container.dispose();
        });
        await container.read(inboxNotifierProvider.future);

        container
            .read(inboxNotifierProvider.notifier)
            .acceptOptimistic(makeDocs().first);
        await Future<void>.delayed(const Duration(milliseconds: 30));

        final state = container.read(inboxNotifierProvider).requireValue;
        expect(state.documents.first.id, 1);
        expect(state.actionError, contains('Annehmen fehlgeschlagen'));
        expect(unhandled, isNull);
      }, (e, _) {
        if (e is TestFailure) throw e;
        unhandled = e;
      });
    });

    test('failed edit followed by accept aborts accept and restores original (H4)', () async {
      final docs = makeDocs();
      final api = _QueuedFakeApi(docs);
      final editCompleter = Completer<Document>();
      api.updateCallCompleters[0] = editCompleter;

      final container = createContainer(api);
      await container.read(tagsProvider.future);
      await container.read(inboxNotifierProvider.future);

      final notifier = container.read(inboxNotifierProvider.notifier);
      final orig = docs.first;
      final edited = orig.copyWith(title: 'Edited Title');
      notifier.editDocumentOptimistic(
        original: orig,
        optimisticDoc: edited,
        patch: {'title': 'Edited Title', 'tags': orig.tags},
      );
      notifier.acceptOptimistic(edited);
      await Future<void>.delayed(const Duration(milliseconds: 5));

      editCompleter.completeError(
        DioException(
          requestOptions: RequestOptions(path: 'api/documents/1/'),
          type: DioExceptionType.connectionError,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));

      // Only the failed edit PATCH was sent — accept aborted without filing doc 1.
      expect(api.ops.where((op) => op.startsWith('update:1:')), hasLength(1));
      final state = container.read(inboxNotifierProvider).requireValue;
      expect(state.documents.first.id, 1);
      expect(state.documents.first.title, 'Doc 1');
    });

    test('swiping during loadMore never wedges paging and appends new docs (H5)', () async {
      final docs = makeDocs();
      final api = _QueuedFakeApi(docs)
        ..hasNextOnPage1 = true
        ..page2Completer = Completer<void>()
        ..page2Docs = const [
          Document(id: 4, title: 'Doc 4', tags: [1]),
          Document(id: 5, title: 'Doc 5', tags: [1]),
        ];

      final container = createContainer(api);
      await container.read(tagsProvider.future);
      await container.read(inboxNotifierProvider.future);

      final notifier = container.read(inboxNotifierProvider.notifier);
      final loadFuture = notifier.loadMore();
      notifier.acceptOptimistic(docs.first);
      api.page2Completer!.complete();
      await loadFuture;

      final state = container.read(inboxNotifierProvider).requireValue;
      expect(state.isLoadingMore, isFalse);
      expect(state.documents.map((d) => d.id), [2, 3, 4, 5]);
    });

    test('undo before a queued accept starts never calls deletePages (M1)', () async {
      final docs = makeDocs();
      final api = _QueuedFakeApi(docs);
      final editCompleter = Completer<Document>();
      api.updateCallCompleters[0] = editCompleter;

      final container = createContainer(api);
      await container.read(tagsProvider.future);
      await container.read(inboxNotifierProvider.future);

      final notifier = container.read(inboxNotifierProvider.notifier);
      notifier.editDocumentOptimistic(
        original: docs.first,
        optimisticDoc: docs.first,
        patch: {'title': 'Doc 1', 'tags': docs.first.tags},
      );
      notifier.acceptOptimistic(docs.first, deletePages: const [2]);
      notifier.undoLastAcceptOptimistic();
      await Future<void>.delayed(const Duration(milliseconds: 5));

      editCompleter.complete(docs.first);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(api.ops.where((op) => op.startsWith('deletePages:')), isEmpty);
    });

    test('failed edit followed by deliberate accept of restored card succeeds (R3)', () async {
      final docs = makeDocs();
      final api = _QueuedFakeApi(docs)..failNextUpdate = true;

      final container = createContainer(api);
      await container.read(tagsProvider.future);
      await container.read(inboxNotifierProvider.future);

      final notifier = container.read(inboxNotifierProvider.notifier);
      final orig = docs.first;
      notifier.editDocumentOptimistic(
        original: orig,
        optimisticDoc: orig.copyWith(title: 'Changed'),
        patch: {'title': 'Changed', 'tags': orig.tags},
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));

      final restored = container.read(inboxNotifierProvider).requireValue.documents.first;
      expect(restored.title, 'Doc 1');

      notifier.acceptOptimistic(restored);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      final state = container.read(inboxNotifierProvider).requireValue;
      expect(state.documents.map((d) => d.id), [2, 3]);
      expect(api.ops.where((op) => op.startsWith('update:1:')), hasLength(2));
    });

    test('failed edit with queued accept preserves failedEditRetry for user recovery (R5)', () async {
      final docs = makeDocs();
      final api = _QueuedFakeApi(docs);
      final editCompleter = Completer<Document>();
      api.updateCallCompleters[0] = editCompleter;

      final container = createContainer(api);
      await container.read(tagsProvider.future);
      await container.read(inboxNotifierProvider.future);

      final notifier = container.read(inboxNotifierProvider.notifier);
      final orig = docs.first;
      final edited = orig.copyWith(title: 'Edited');
      notifier.editDocumentOptimistic(
        original: orig,
        optimisticDoc: edited,
        patch: {'title': 'Edited', 'tags': orig.tags},
      );
      notifier.acceptOptimistic(edited);
      await Future<void>.delayed(const Duration(milliseconds: 5));

      editCompleter.completeError(
        DioException(
          requestOptions: RequestOptions(path: 'api/documents/1/'),
          type: DioExceptionType.connectionError,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));

      final state = container.read(inboxNotifierProvider).requireValue;
      expect(state.documents.first.id, 1);
      expect(state.failedEditRetry, isNotNull);
      expect(state.failedEditRetry!.optimisticDoc.title, 'Edited');

      // Retrying from the banner applies the edit cleanly.
      final retry = state.failedEditRetry!;
      notifier.editDocumentOptimistic(
        original: retry.original,
        optimisticDoc: retry.optimisticDoc,
        patch: retry.patch,
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final afterRetry = container.read(inboxNotifierProvider).requireValue;
      expect(afterRetry.documents.first.title, 'Edited');
      expect(afterRetry.failedEditRetry, isNull);
    });

    test('disposed notifier still finishes queued edit + accept in order', () async {
      final docs = makeDocs();
      final api = _QueuedFakeApi(docs);
      final editCompleter = Completer<Document>();
      api.updateCallCompleters[0] = editCompleter;

      final container = ProviderContainer(
        overrides: [
          paperlessApiProvider.overrideWithValue(api),
          tagsProvider.overrideWith((ref) async => tags),
        ],
      );
      addTearDown(container.dispose);

      final sub = container.listen(inboxNotifierProvider, (_, __) {});
      await container.read(tagsProvider.future);
      await container.read(inboxNotifierProvider.future);

      final notifier = container.read(inboxNotifierProvider.notifier);
      final orig = docs.first;
      notifier.editDocumentOptimistic(
        original: orig,
        optimisticDoc: orig,
        patch: {'title': 'Saved', 'tags': orig.tags},
      );
      notifier.acceptOptimistic(orig);
      sub.close();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      editCompleter.complete(orig);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(api.ops.where((op) => op.startsWith('update:1:')), hasLength(2));
    });

    test('paging over a shrinking 60-doc inbox shows every document without skips (R4)', () async {
      final api = _ShrinkingInboxApi(60);
      final container = ProviderContainer(
        overrides: [
          paperlessApiProvider.overrideWithValue(api),
          tagsProvider.overrideWith((ref) async => tags),
        ],
      );
      addTearDown(container.dispose);

      final sub = container.listen(inboxNotifierProvider, (_, __) {});
      addTearDown(sub.close);

      await container.read(tagsProvider.future);
      await container.read(inboxNotifierProvider.future);

      final notifier = container.read(inboxNotifierProvider.notifier);
      final seen = <int>{};
      for (var i = 0; i < 200; i++) {
        final s = container.read(inboxNotifierProvider).requireValue;
        if (s.documents.isEmpty) break;
        seen.add(s.documents.first.id);
        notifier.acceptOptimistic(s.documents.first);
        await Future<void>.delayed(const Duration(milliseconds: 1));
        if (container.read(inboxNotifierProvider).requireValue.documents.length < 5) {
          await notifier.loadMore();
        }
      }

      expect(seen.length, 60);
      expect(api.inbox, isEmpty);
      expect(container.read(inboxNotifierProvider).requireValue.hasMore, isFalse);
    });

    test('shrinking loadMore never skips docs when PATCHes commit between page 1 and page 2 (R3-3)', () async {
      final api = _ShrinkingInboxApi(40)..gate = Completer<void>();
      final container = ProviderContainer(
        overrides: [
          paperlessApiProvider.overrideWithValue(api),
          tagsProvider.overrideWith((ref) async => tags),
        ],
      );
      addTearDown(container.dispose);
      final sub = container.listen(inboxNotifierProvider, (_, __) {});
      addTearDown(sub.close);

      await container.read(tagsProvider.future);
      await container.read(inboxNotifierProvider.future);

      final notifier = container.read(inboxNotifierProvider.notifier);
      final seen = <int>{};
      InboxState st() => container.read(inboxNotifierProvider).requireValue;
      void swipe() {
        seen.add(st().documents.first.id);
        notifier.acceptOptimistic(st().documents.first);
      }

      for (var i = 0; i < 21; i++) {
        swipe();
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
      api.afterList = (p) {
        if (p == 1 && !api.gate!.isCompleted) api.gate!.complete();
      };
      await notifier.loadMore();

      while (st().documents.isNotEmpty) {
        swipe();
        await Future<void>.delayed(const Duration(milliseconds: 10));
        if (st().documents.length < 5) await notifier.loadMore();
      }

      expect(seen.length, 40);
      expect(api.inbox, isEmpty);
      expect(st().hasMore, isFalse);
    });

    test('shrinking loadMore recovers shifted docs when page 2 returns next==null (R3-3 non-404)', () async {
      // 50 docs: swipe 20 (in-flight). Page 1 returns 1..25 (next != null).
      // All 20 PATCHes commit before page 2 -> server shrinks to 21..50 (30 docs).
      // Page 2 returns 46..50 with next == null (NO 404!), while 26..45 shifted
      // onto page 1. hasMore must stay true so next loadMore walks page 1 and
      // recovers all 26..45 without skipping any document.
      final api = _ShrinkingInboxApi(50)..gate = Completer<void>();
      final container = ProviderContainer(
        overrides: [
          paperlessApiProvider.overrideWithValue(api),
          tagsProvider.overrideWith((ref) async => tags),
        ],
      );
      addTearDown(container.dispose);
      final sub = container.listen(inboxNotifierProvider, (_, __) {});
      addTearDown(sub.close);

      await container.read(tagsProvider.future);
      await container.read(inboxNotifierProvider.future);

      final notifier = container.read(inboxNotifierProvider.notifier);
      final seen = <int>{};
      InboxState st() => container.read(inboxNotifierProvider).requireValue;
      void swipe() {
        seen.add(st().documents.first.id);
        notifier.acceptOptimistic(st().documents.first);
      }

      for (var i = 0; i < 20; i++) {
        swipe();
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
      api.afterList = (p) {
        if (p == 1 && !api.gate!.isCompleted) api.gate!.complete();
      };
      await notifier.loadMore();
      expect(st().hasMore, isTrue);

      while (st().documents.isNotEmpty) {
        swipe();
        await Future<void>.delayed(const Duration(milliseconds: 5));
        if (st().documents.length < 5) await notifier.loadMore();
      }

      expect(seen.length, 50);
      expect(api.inbox, isEmpty);
      expect(st().hasMore, isFalse);
    });
  });
}

class _ShrinkingInboxApi extends PaperlessApi {
  Completer<void>? gate;
  void Function(int page)? afterList;

  _ShrinkingInboxApi(int count)
    : inbox = [for (var i = 1; i <= count; i++) i],
      super(Dio(BaseOptions(baseUrl: 'http://fake.local/')));

  final List<int> inbox;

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
    final start = (page - 1) * pageSize;
    if (start >= inbox.length && page > 1) {
      throw DioException(
        requestOptions: RequestOptions(path: 'api/documents/'),
        type: DioExceptionType.badResponse,
        response: Response(
          requestOptions: RequestOptions(path: 'api/documents/'),
          statusCode: 404,
          data: {'detail': 'Invalid page.'},
        ),
      );
    }
    final ids = inbox.skip(start).take(pageSize).toList();
    final hasNext = start + pageSize < inbox.length;
    final count = inbox.length;
    afterList?.call(page);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    return PaginatedResponse(
      count: count,
      next: hasNext ? 'next' : null,
      previous: null,
      results: [for (final id in ids) Document(id: id, title: 'D$id', tags: const [1])],
    );
  }

  @override
  Future<Document> updateDocument(int id, Map<String, dynamic> data) async {
    final updatedTags = (data['tags'] as List).cast<int>();
    if (gate != null) await gate!.future;
    if (!updatedTags.contains(1)) inbox.remove(id);
    return Document(id: id, title: 'D$id', tags: updatedTags);
  }
}
