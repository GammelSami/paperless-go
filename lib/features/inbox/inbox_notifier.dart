import 'dart:async';

import 'package:dio/dio.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import '../../core/api/api_providers.dart';
import '../../core/api/api_error_mapper.dart';
import '../../core/models/document.dart';
import '../../core/models/tag.dart';
import '../../core/services/document_pdf_cache.dart';
import '../scanner/processing/metadata_matcher.dart';

part 'inbox_notifier.g.dart';

/// Captures a failed optimistic edit so the user can retry saving without
/// re-typing anything (M5).
class FailedEditRetry {
  const FailedEditRetry({
    required this.original,
    required this.optimisticDoc,
    required this.patch,
  });

  final Document original;
  final Document optimisticDoc;
  final Map<String, dynamic> patch;
}

class InboxState {
  final List<Document> documents;
  final int totalCount;
  final bool isLoadingMore;
  final bool hasMore;
  final int currentPage;
  final String? loadMoreError;
  final String? actionError;
  final int actionErrorSeq;
  final FailedEditRetry? failedEditRetry;
  final bool canUndo;

  const InboxState({
    this.documents = const [],
    this.totalCount = 0,
    this.isLoadingMore = false,
    this.hasMore = true,
    this.currentPage = 1,
    this.loadMoreError,
    this.actionError,
    this.actionErrorSeq = 0,
    this.failedEditRetry,
    this.canUndo = false,
  });

  InboxState copyWith({
    List<Document>? documents,
    int? totalCount,
    bool? isLoadingMore,
    bool? hasMore,
    int? currentPage,
    String? loadMoreError,
    bool clearLoadMoreError = false,
    String? actionError,
    int? actionErrorSeq,
    FailedEditRetry? failedEditRetry,
    bool clearFailedEditRetry = false,
    bool? canUndo,
  }) {
    return InboxState(
      documents: documents ?? this.documents,
      totalCount: totalCount ?? this.totalCount,
      isLoadingMore: isLoadingMore ?? this.isLoadingMore,
      hasMore: hasMore ?? this.hasMore,
      currentPage: currentPage ?? this.currentPage,
      loadMoreError: clearLoadMoreError
          ? null
          : (loadMoreError ?? this.loadMoreError),
      actionError: actionError ?? this.actionError,
      actionErrorSeq: actionErrorSeq ?? this.actionErrorSeq,
      failedEditRetry: clearFailedEditRetry
          ? null
          : (failedEditRetry ?? this.failedEditRetry),
      canUndo: canUndo ?? this.canUndo,
    );
  }
}

class _UndoEntry {
  _UndoEntry({
    required this.doc,
    required this.previous,
    this.dependsOnEditSeq,
  });

  Document doc;
  final Map<String, dynamic> previous;

  /// Sequence ID of an in-flight optimistic edit that this accept was queued
  /// behind (H4/R3). Null when no edit was in flight at accept time.
  final int? dependsOnEditSeq;

  bool acceptFailed = false;
  bool undone = false;
}

class _FailedEditRecord {
  const _FailedEditRecord({
    required this.seq,
    required this.original,
    required this.retry,
  });

  final int seq;
  final Document original;
  final FailedEditRetry retry;
}

@riverpod
class InboxNotifier extends _$InboxNotifier {
  static const _pageSize = 25;

  bool _disposed = false;

  /// Incremented on every full rebuild/refresh so `loadMore()` discards only
  /// responses predating a refresh, never responses concurrent with swipes (H5).
  int _refreshEpoch = 0;

  /// Accepted documents, newest last, so swipes can be undone in order.
  final List<_UndoEntry> _undo = [];

  /// Per-document serialized mutation chain so rapid accept -> undo -> accept
  /// or edit -> accept never race on the server.
  final Map<int, Future<void>> _docQueues = {};

  /// Tracks the sequence number of a currently in-flight optimistic edit per
  /// document, and any failed edit record keyed by `(docId, seq)` so ONLY an
  /// accept queued behind that specific failed edit is aborted (H4/R3/R5).
  int _editSeqCounter = 0;
  final Map<int, int> _inFlightEditSeq = {};
  final Map<int, _FailedEditRecord> _failedEdits = {};

  /// Document IDs removed optimistically (and not undone), so `loadMore()`
  /// paging from page 1 over a shrinking inbox never re-adds them (R4).
  final Set<int> _optimisticallyAcceptedIds = {};

  /// Document ids with a non-optimistic remove in flight.
  final Set<int> _removing = {};

  bool get canUndo => _undo.isNotEmpty;

  @override
  Future<InboxState> build() async {
    _disposed = false;
    _refreshEpoch++;
    _optimisticallyAcceptedIds.clear();
    _inFlightEditSeq.clear();
    _failedEdits.clear();
    ref.onDispose(() {
      _disposed = true;
    });
    final api = ref.watch(paperlessApiProvider);
    final response = await api.getDocuments(
      isInInbox: true,
      pageSize: _pageSize,
      ordering: '-created',
    );
    return InboxState(
      documents: response.results,
      totalCount: response.count,
      hasMore: response.next != null,
      currentPage: 1,
      canUndo: _undo.isNotEmpty,
    );
  }

  /// Loads additional inbox documents without wedging on concurrent swipes (H5)
  /// or skipping documents that shifted upward when earlier items left the
  /// inbox (R4).
  ///
  /// Once any document has been accepted in this session, pages from page 1
  /// forward and deduplicates until new unseen items arrive or the server
  /// reports no further pages (`next == null`).
  Future<void> loadMore() async {
    final current = state.valueOrNull;
    if (current == null || current.isLoadingMore || !current.hasMore) return;

    final epoch = _refreshEpoch;
    state = AsyncData(current.copyWith(isLoadingMore: true));

    try {
      final api = ref.read(paperlessApiProvider);
      final shrinking = _optimisticallyAcceptedIds.isNotEmpty;
      var pageToFetch = shrinking ? 1 : current.currentPage + 1;

      final collected = <Document>[];
      var lastPageFetched = pageToFetch;
      var serverHasMore = false;
      var restartedFromPage1 = false;
      const maxPagesPerLoad = 6;

      for (var attempt = 0; attempt < maxPagesPerLoad; attempt++) {
        try {
          final response = await api.getDocuments(
            isInInbox: true,
            pageSize: _pageSize,
            page: pageToFetch,
            ordering: '-created',
          );
          if (_disposed || epoch != _refreshEpoch) return;

          final latest = state.valueOrNull;
          if (latest == null) return;

          final existingIds = {
            ...latest.documents.map((d) => d.id),
            ...collected.map((d) => d.id),
          };
          for (final doc in response.results) {
            if (!existingIds.contains(doc.id) &&
                !_optimisticallyAcceptedIds.contains(doc.id)) {
              collected.add(doc);
            }
          }

          lastPageFetched = pageToFetch;
          final pageHasNext = response.next != null;
          // While shrinking, in-flight accept PATCHes that commit between page
          // 1 and page N can shift unseen docs back onto page 1, making page N
          // return next==null even though docs remain on page 1. Only trust
          // "no more" from a page 1 response while shrinking.
          serverHasMore = shrinking && pageToFetch > 1 ? true : pageHasNext;

          if (collected.isNotEmpty) break;
          if (!pageHasNext) {
            if (shrinking && pageToFetch > 1 && !restartedFromPage1) {
              restartedFromPage1 = true;
              pageToFetch = 1;
              continue;
            }
            break;
          }
          pageToFetch++;
        } on DioException catch (e) {
          // Paperless/DRF returns 404 "Invalid page." when the inbox shrank
          // below the requested offset. While shrinking, restart from page 1
          // once because shifted unseen docs may now live on page 1.
          if (e.response?.statusCode == 404 && pageToFetch > 1) {
            if (shrinking && collected.isEmpty && !restartedFromPage1) {
              restartedFromPage1 = true;
              pageToFetch = 1;
              continue;
            }
            serverHasMore = shrinking;
            break;
          }
          rethrow;
        }
      }

      if (_disposed || epoch != _refreshEpoch) return;
      final latest = state.valueOrNull;
      if (latest == null) return;

      // Re-filter against any swipes that happened during the awaits.
      final finalIds = latest.documents.map((d) => d.id).toSet();
      final fresh = collected
          .where(
            (d) =>
                !finalIds.contains(d.id) &&
                !_optimisticallyAcceptedIds.contains(d.id),
          )
          .toList();

      state = AsyncData(
        latest.copyWith(
          documents: [...latest.documents, ...fresh],
          isLoadingMore: false,
          hasMore: serverHasMore,
          currentPage: lastPageFetched,
        ),
      );
    } on Exception catch (e) {
      if (_disposed || epoch != _refreshEpoch) return;
      final latest = state.valueOrNull;
      if (latest == null) return;
      state = AsyncData(
        latest.copyWith(
          isLoadingMore: false,
          loadMoreError: 'Failed to load more: ${friendlyApiMessage(e)}',
        ),
      );
    }
  }

  Future<void> refresh() async {
    ref.invalidateSelf();
  }

  Future<Map<int, Tag>> _getTags() async {
    final cached = ref.read(tagsProvider).valueOrNull;
    if (cached != null) return cached;
    return ref.read(tagsProvider.future);
  }

  Future<void> _enqueueDocOp(int docId, Future<void> Function() op) {
    final prev = _docQueues[docId] ?? Future<void>.value();
    final next = prev.catchError((Object _) {}).then((_) => op());
    _docQueues[docId] = next;
    next.whenComplete(() {
      if (identical(_docQueues[docId], next)) {
        _docQueues.remove(docId);
      }
    });
    return next;
  }

  void _emitActionError(String message, {FailedEditRetry? failedEditRetry}) {
    if (_disposed) return;
    final current = state.valueOrNull;
    if (current == null) return;
    state = AsyncData(
      current.copyWith(
        actionError: message,
        actionErrorSeq: current.actionErrorSeq + 1,
        failedEditRetry: failedEditRetry,
        clearFailedEditRetry: failedEditRetry == null,
        canUndo: _undo.isNotEmpty,
      ),
    );
  }

  /// Optimistically accepts [doc] (and optionally deletes [deletePages] on the
  /// server in the background), immediately removing the card from the stack
  /// so the next card is interactive without waiting for network round-trips.
  void acceptOptimistic(
    Document doc, {
    MetadataSuggestions suggestions = const MetadataSuggestions(),
    List<int> deletePages = const [],
  }) {
    final current = state.valueOrNull;
    if (current == null) return;
    if (!current.documents.any((d) => d.id == doc.id)) return;

    final previous = <String, dynamic>{
      'tags': doc.tags,
      'correspondent': doc.correspondent,
      'document_type': doc.documentType,
    };
    // R3: Bind this accept ONLY to an edit currently in flight for doc.id,
    // never to a previously failed edit whose restored card the user chose to swipe.
    final dependsOnEditSeq = _inFlightEditSeq[doc.id];
    final entry = _UndoEntry(
      doc: doc,
      previous: previous,
      dependsOnEditSeq: dependsOnEditSeq,
    );
    _undo.add(entry);
    _optimisticallyAcceptedIds.add(doc.id);

    state = AsyncData(
      current.copyWith(
        documents: current.documents.where((d) => d.id != doc.id).toList(),
        totalCount: (current.totalCount - 1).clamp(0, current.totalCount),
        canUndo: _undo.isNotEmpty,
      ),
    );

    final api = ref.read(paperlessApiProvider);
    final prevPageCount = deletePages.isNotEmpty
        ? DocumentPdfCache.instance.peek(api.baseUrl, doc.id)?.pageCount
        : null;

    unawaited(
      _enqueueDocOp(doc.id, () async {
        // M1: If the user already tapped Undo while this accept was queued,
        // skip both deletePages and updateDocument.
        if (entry.undone) {
          entry.acceptFailed = true;
          return;
        }

        // H4 / R3 / R5: If the specific edit this accept depended on failed,
        // abort the accept, restore the original card, AND keep the edit retry!
        final depSeq = entry.dependsOnEditSeq;
        if (depSeq != null) {
          final failed = _failedEdits[doc.id];
          if (failed != null && failed.seq == depSeq) {
            _failedEdits.remove(doc.id);
            entry.acceptFailed = true;
            entry.doc = failed.original;
            _rollbackFailedAccept(
              entry,
              'Speichern fehlgeschlagen: Dokument wurde nicht angenommen.',
              failedEditRetry: failed.retry,
            );
            return;
          }
        }

        // H3: Wrap tag resolution + API mutations in one try block so a
        // tagsProvider failure cleanly rolls back instead of losing the card.
        var deleting = false;
        try {
          final tagsMap = await _getTags();
          if (entry.undone) {
            entry.acceptFailed = true;
            return;
          }

          final inboxTagIds = tagsMap.values
              .where((t) => t.isInboxTag)
              .map((t) => t.id)
              .toSet();

          final latestDoc = entry.doc;
          final newTags = <int>{
            ...latestDoc.tags.where((id) => !inboxTagIds.contains(id)),
            ...suggestions.tagIds,
          }.toList();

          final data = <String, dynamic>{'tags': newTags};
          if (suggestions.correspondentId != null &&
              latestDoc.correspondent == null) {
            data['correspondent'] = suggestions.correspondentId;
          }
          if (suggestions.documentTypeId != null &&
              latestDoc.documentType == null) {
            data['document_type'] = suggestions.documentTypeId;
          }

          if (deletePages.isNotEmpty) {
            deleting = true;
            // Mark mutating before the request so an Undo mid-delete never
            // re-caches stale pages (R1/C3).
            await DocumentPdfCache.instance.markServerPdfMutated(
              api.baseUrl,
              latestDoc.id,
              previousPageCount: prevPageCount,
              blockPageDeletion: true,
              notify: false,
            );
            await api.deletePages(latestDoc.id, deletePages);
            // R1 / C3: Notify mounted previews AFTER deletePages returns;
            // bypasses disk cache and re-checks until Celery finishes.
            await DocumentPdfCache.instance.markServerPdfMutated(
              api.baseUrl,
              latestDoc.id,
              previousPageCount: prevPageCount,
              blockPageDeletion: true,
              notify: true,
            );
            deleting = false;
          }

          await api.updateDocument(latestDoc.id, data);
        } on Exception catch (e) {
          entry.acceptFailed = true;
          if (deleting) {
            if (_deleteDefinitelyDidNotRun(e)) {
              DocumentPdfCache.instance.clearServerPdfMutation(
                api.baseUrl,
                entry.doc.id,
              );
              _rollbackFailedAccept(
                entry,
                'Seiten löschen fehlgeschlagen: ${friendlyApiMessage(e)}',
              );
            } else {
              // Ambiguous outcome (e.g. receiveTimeout, dropped connection,
              // 502/504): the server may have already applied the delete. Keep
              // the mutation guard active and notify previews to re-check so
              // the user cannot accidentally delete a shifted page on retry.
              unawaited(
                DocumentPdfCache.instance.markServerPdfMutated(
                  api.baseUrl,
                  entry.doc.id,
                  previousPageCount: prevPageCount,
                  blockPageDeletion: true,
                  notify: true,
                ),
              );
              _rollbackFailedAccept(
                entry,
                'Seitenlöschen-Status unklar (${friendlyApiMessage(e)}). Vorschau wird aktualisiert.',
              );
            }
          } else {
            _rollbackFailedAccept(
              entry,
              'Annehmen fehlgeschlagen: ${friendlyApiMessage(e)}',
            );
          }
        }
      }),
    );
  }

  /// Returns true only when [e] proves the server never applied `deletePages`
  /// (client-side connect/DNS/offline error, connect timeout, cancellation, or
  /// 4xx rejection). Ambiguous errors (`receiveTimeout`, mid-response socket
  /// drop `unknown`, 5xx/proxy timeouts) return false so page-marking stays
  /// guarded against shifted page indices.
  bool _deleteDefinitelyDidNotRun(Exception e) {
    if (e is DioException) {
      if (e.type == DioExceptionType.connectionTimeout ||
          e.type == DioExceptionType.connectionError ||
          e.type == DioExceptionType.cancel) {
        return true;
      }
      final status = e.response?.statusCode;
      if (status != null && status >= 400 && status < 500) {
        return true;
      }
    }
    return false;
  }

  void _rollbackFailedAccept(
    _UndoEntry entry,
    String errorMessage, {
    FailedEditRetry? failedEditRetry,
  }) {
    _optimisticallyAcceptedIds.remove(entry.doc.id);
    if (_disposed) return;
    // If the user already tapped Undo while this accept was in flight, the card
    // is already back on the stack and the server never removed it.
    if (entry.undone) return;
    _undo.remove(entry);
    final current = state.valueOrNull;
    if (current == null) return;
    final alreadyPresent = current.documents.any((d) => d.id == entry.doc.id);
    state = AsyncData(
      current.copyWith(
        documents: alreadyPresent
            ? current.documents
            : [entry.doc, ...current.documents],
        totalCount: alreadyPresent ? current.totalCount : current.totalCount + 1,
        actionError: errorMessage,
        actionErrorSeq: current.actionErrorSeq + 1,
        failedEditRetry: failedEditRetry,
        clearFailedEditRetry: failedEditRetry == null,
        canUndo: _undo.isNotEmpty,
      ),
    );
  }

  /// Accept OCR/match suggestions for [doc]: applies suggested tags,
  /// correspondent, and document type in a single update that also strips the
  /// inbox tags (so accepting files the document out of the inbox).
  ///
  /// Returns the document's previous values for those fields; the accept is
  /// also pushed onto the undo stack ([undoLastAccept]). Throws on API failure.
  Future<Map<String, dynamic>?> acceptSuggestions(
    Document doc,
    MetadataSuggestions suggestions,
  ) async {
    if (!_removing.add(doc.id)) return null;
    try {
      final api = ref.read(paperlessApiProvider);
      final tagsMap = await _getTags();
      final inboxTagIds = tagsMap.values
          .where((t) => t.isInboxTag)
          .map((t) => t.id)
          .toSet();

      final newTags = <int>{
        ...doc.tags.where((id) => !inboxTagIds.contains(id)),
        ...suggestions.tagIds,
      }.toList();

      final previous = <String, dynamic>{
        'tags': doc.tags,
        'correspondent': doc.correspondent,
        'document_type': doc.documentType,
      };

      final data = <String, dynamic>{'tags': newTags};
      if (suggestions.correspondentId != null && doc.correspondent == null) {
        data['correspondent'] = suggestions.correspondentId;
      }
      if (suggestions.documentTypeId != null && doc.documentType == null) {
        data['document_type'] = suggestions.documentTypeId;
      }

      await api.updateDocument(doc.id, data);
      _undo.add(_UndoEntry(doc: doc, previous: previous));

      final current = state.valueOrNull;
      if (!_disposed && current != null) {
        state = AsyncData(
          current.copyWith(
            documents: current.documents.where((d) => d.id != doc.id).toList(),
            totalCount: (current.totalCount - 1).clamp(0, current.totalCount),
            canUndo: _undo.isNotEmpty,
          ),
        );
      }
      return previous;
    } finally {
      _removing.remove(doc.id);
    }
  }

  /// Optimistically reverts the most recent accept and puts that document back
  /// on top of the stack immediately (<1ms UI latency). Multiple rapid taps
  /// each undo another card without blocking or dropping inputs.
  void undoLastAcceptOptimistic() {
    if (_undo.isEmpty) return;
    final entry = _undo.removeLast();
    entry.undone = true;
    _optimisticallyAcceptedIds.remove(entry.doc.id);

    final current = state.valueOrNull;
    if (current != null) {
      state = AsyncData(
        current.copyWith(
          documents: [
            entry.doc,
            ...current.documents.where((d) => d.id != entry.doc.id),
          ],
          totalCount: current.totalCount + 1,
          canUndo: _undo.isNotEmpty,
        ),
      );
    }

    final api = ref.read(paperlessApiProvider);
    unawaited(
      _enqueueDocOp(entry.doc.id, () async {
        // If the paired accept never succeeded (or was cancelled before it ran),
        // the inbox tag is still intact server-side — no restore PATCH needed.
        if (entry.acceptFailed) return;
        try {
          await api.updateDocument(entry.doc.id, entry.previous);
        } on Exception catch (e) {
          if (_disposed) return;
          entry.undone = false;
          _undo.add(entry);
          _optimisticallyAcceptedIds.add(entry.doc.id);
          final latest = state.valueOrNull;
          if (latest == null) return;
          final hadDoc = latest.documents.any((d) => d.id == entry.doc.id);
          state = AsyncData(
            latest.copyWith(
              documents: latest.documents
                  .where((d) => d.id != entry.doc.id)
                  .toList(),
              totalCount: hadDoc
                  ? (latest.totalCount - 1).clamp(0, latest.totalCount)
                  : latest.totalCount,
              actionError: 'Rückgängig fehlgeschlagen: ${friendlyApiMessage(e)}',
              actionErrorSeq: latest.actionErrorSeq + 1,
              clearFailedEditRetry: true,
              canUndo: _undo.isNotEmpty,
            ),
          );
        }
      }),
    );
  }

  /// Backwards-compatible async undo wrapper.
  Future<void> undoLastAccept() async {
    undoLastAcceptOptimistic();
  }

  /// Optimistically applies metadata edits from [InboxEditPage] in-place,
  /// avoiding a full inbox reload (which previously flashed the loading
  /// skeleton, wiped the undo stack, and dropped rendered PDFs).
  ///
  /// On failure, restores [original], aborts any accept queued behind THIS edit
  /// (H4) without rejecting a subsequent deliberate swipe (R3), and keeps a
  /// [FailedEditRetry] so the user can retry without re-typing (M5/R5).
  void editDocumentOptimistic({
    required Document original,
    required Document optimisticDoc,
    required Map<String, dynamic> patch,
  }) {
    final editSeq = ++_editSeqCounter;
    _inFlightEditSeq[original.id] = editSeq;
    _failedEdits.remove(original.id);

    final current = state.valueOrNull;
    if (current != null) {
      final updatedList = [
        for (final d in current.documents)
          if (d.id == original.id) optimisticDoc else d,
      ];
      state = AsyncData(
        current.copyWith(documents: updatedList, clearFailedEditRetry: true),
      );
    }

    final api = ref.read(paperlessApiProvider);
    unawaited(
      _enqueueDocOp(original.id, () async {
        try {
          final serverDoc = await api.updateDocument(original.id, patch);
          if (_inFlightEditSeq[original.id] == editSeq) {
            _inFlightEditSeq.remove(original.id);
          }
          if (_disposed) return;
          final merged = serverDoc.copyWith(
            userCanChange: serverDoc.userCanChange ?? original.userCanChange,
          );
          for (final entry in _undo) {
            if (entry.doc.id == original.id) {
              entry.doc = merged;
            }
          }
          final latest = state.valueOrNull;
          if (latest != null && latest.documents.any((d) => d.id == merged.id)) {
            state = AsyncData(
              latest.copyWith(
                documents: [
                  for (final d in latest.documents)
                    if (d.id == merged.id) merged else d,
                ],
              ),
            );
          }
        } on Exception catch (e) {
          if (_inFlightEditSeq[original.id] == editSeq) {
            _inFlightEditSeq.remove(original.id);
          }
          final retry = FailedEditRetry(
            original: original,
            optimisticDoc: optimisticDoc,
            patch: patch,
          );
          _failedEdits[original.id] = _FailedEditRecord(
            seq: editSeq,
            original: original,
            retry: retry,
          );
          if (_disposed) return;
          final latest = state.valueOrNull;
          if (latest != null &&
              latest.documents.any((d) => d.id == original.id)) {
            state = AsyncData(
              latest.copyWith(
                documents: [
                  for (final d in latest.documents)
                    if (d.id == original.id) original else d,
                ],
                actionError: 'Speichern fehlgeschlagen: ${friendlyApiMessage(e)}',
                actionErrorSeq: latest.actionErrorSeq + 1,
                failedEditRetry: retry,
              ),
            );
          } else {
            _emitActionError(
              'Speichern fehlgeschlagen: ${friendlyApiMessage(e)}',
              failedEditRetry: retry,
            );
          }
        }
      }),
    );
  }

  /// Remove a document from inbox by removing inbox tags.
  /// Throws on API failure so the caller can handle rollback. A concurrent
  /// remove already in flight for the same document is a no-op.
  Future<void> removeFromInbox(Document doc) async {
    if (!_removing.add(doc.id)) return;
    try {
      final api = ref.read(paperlessApiProvider);
      final tagsMap = await _getTags();
      final inboxTagIds = tagsMap.values
          .where((t) => t.isInboxTag)
          .map((t) => t.id)
          .toSet();
      final newTags = doc.tags
          .where((id) => !inboxTagIds.contains(id))
          .toList();

      // API call first — if it fails, exception propagates to caller
      await api.updateDocument(doc.id, {'tags': newTags});

      // Only update local state on success
      final current = state.valueOrNull;
      if (!_disposed && current != null) {
        final remaining = current.documents
            .where((d) => d.id != doc.id)
            .toList();
        state = AsyncData(
          current.copyWith(
            documents: remaining,
            totalCount: (current.totalCount - 1).clamp(0, current.totalCount),
          ),
        );
      }
    } finally {
      _removing.remove(doc.id);
    }
  }
}
