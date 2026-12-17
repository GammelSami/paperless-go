import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdfx/pdfx.dart';

import '../../shared/widgets/document_paper.dart'
    show clearDarkBakedDocumentImages;
import '../api/download_file_type.dart';
import '../api/paperless_api.dart';

/// Snapshot of what is currently cached for a single document's PDF.
class CachedPdfSnapshot {
  const CachedPdfSnapshot({
    required this.pageCount,
    required this.pages,
    required this.isNonPdf,
    this.awaitingServerMutation = false,
  });

  final int pageCount;
  final Map<int, Uint8List> pages;
  final bool isNonPdf;

  /// True while a server-side async PDF mutation (e.g. `delete_pages`,
  /// `rotate`, `split`, `reprocess`) has not yet been observed in the fetched
  /// PDF. Callers should disable page-marking until resolved (R1).
  final bool awaitingServerMutation;
}

class _RenderRequest {
  _RenderRequest(this.page, this.priority);

  final int page;
  bool priority;
  final Completer<Uint8List?> completer = Completer<Uint8List?>();
}

class _CachedDocEntry {
  _CachedDocEntry({required this.cacheKey, required this.generation});

  final String cacheKey;
  final int generation;
  String? filePath;
  String? fileFingerprint;
  bool isNonPdf = false;
  int pageCount = 0;
  PdfDocument? pdf;
  final Map<int, Uint8List> pages = {};
  int totalBytes = 0;

  Future<void>? openFuture;

  // Serialized per-document render queue: Android's PdfRenderer only permits
  // one open page per PdfDocument at a time. Priority requests (active page
  // taps) jump ahead of background prefetches.
  final List<_RenderRequest> _queue = [];
  final Map<int, _RenderRequest> _pendingByPage = {};
  bool _draining = false;
  Future<void>? _drainFuture;
  bool closed = false;

  Future<Uint8List?> enqueueRender(
    int page, {
    required bool priority,
    required Future<Uint8List?> Function(PdfDocument pdf, int page) renderFn,
    required Future<PdfDocument> Function(String path) openPdfFn,
    required Future<File> Function() redownloadFn,
    required VoidCallback onBytesAdded,
  }) {
    final existing = pages[page];
    if (existing != null) return Future.value(existing);

    final pending = _pendingByPage[page];
    if (pending != null) {
      if (priority && !pending.priority) {
        pending.priority = true;
        _queue.remove(pending);
        _queue.insert(0, pending);
      }
      return pending.completer.future;
    }

    final req = _RenderRequest(page, priority);
    _pendingByPage[page] = req;
    if (priority) {
      final insertAt = _queue.indexWhere((r) => !r.priority);
      if (insertAt < 0) {
        _queue.add(req);
      } else {
        _queue.insert(insertAt, req);
      }
    } else {
      _queue.add(req);
    }

    if (!_draining) {
      _drainFuture = _drain(renderFn, openPdfFn, redownloadFn, onBytesAdded);
    }
    return req.completer.future;
  }

  Future<void> _drain(
    Future<Uint8List?> Function(PdfDocument pdf, int page) renderFn,
    Future<PdfDocument> Function(String path) openPdfFn,
    Future<File> Function() redownloadFn,
    VoidCallback onBytesAdded,
  ) async {
    _draining = true;
    try {
      while (_queue.isNotEmpty && !closed) {
        final req = _queue.removeAt(0);
        try {
          final cached = pages[req.page];
          if (cached != null) {
            if (!req.completer.isCompleted) req.completer.complete(cached);
            continue;
          }
          var doc = pdf;
          if (doc == null && !isNonPdf && !closed) {
            var path = filePath;
            if (path == null || !File(path).existsSync()) {
              final fresh = await redownloadFn();
              if (closed) {
                if (!req.completer.isCompleted) req.completer.complete(null);
                continue;
              }
              path = fresh.path;
              filePath = path;
              if (!isPdfFile(path)) {
                isNonPdf = true;
                if (!req.completer.isCompleted) req.completer.complete(null);
                continue;
              }
            }
            doc = await openPdfFn(path);
            if (closed) {
              await doc.close();
              doc = null;
            } else {
              pdf = doc;
              pageCount = doc.pagesCount;
            }
          }
          if (doc == null ||
              closed ||
              req.page < 1 ||
              req.page > doc.pagesCount) {
            if (!req.completer.isCompleted) req.completer.complete(null);
            continue;
          }
          final bytes = await renderFn(doc, req.page);
          if (!closed && bytes != null) {
            final prev = pages[req.page];
            if (prev != null) totalBytes -= prev.length;
            pages[req.page] = bytes;
            totalBytes += bytes.length;
            onBytesAdded();
          }
          if (!req.completer.isCompleted) {
            req.completer.complete(closed ? null : bytes);
          }
        } on Exception {
          if (!req.completer.isCompleted) req.completer.complete(null);
        } finally {
          _pendingByPage.remove(req.page);
        }
      }
    } finally {
      _draining = false;
      _drainFuture = null;
      while (_queue.isNotEmpty) {
        final req = _queue.removeAt(0);
        _pendingByPage.remove(req.page);
        if (!req.completer.isCompleted) req.completer.complete(null);
      }
      // If dispose() was called while a page was open/rendering, close the
      // PdfDocument handle now that the active page has finished closePage() (H7).
      if (closed) {
        await closeHandle();
      }
    }
  }

  Future<void> closeHandle() async {
    final handle = pdf;
    pdf = null;
    if (handle != null) {
      try {
        await handle.close();
      } on Exception {
        // Ignore already-closed handle errors.
      }
    }
  }

  /// Marks this entry closed and waits for any in-flight page render to close
  /// its page BEFORE closing the underlying `PdfDocument` handle (H7).
  Future<void> dispose() async {
    closed = true;
    pages.clear();
    totalBytes = 0;
    final activeDrain = _drainFuture;
    if (activeDrain != null) {
      await activeDrain;
    } else {
      await closeHandle();
    }
  }
}

/// Thrown when an in-flight PDF download is cancelled because the cache was
/// cleared (e.g. logout) or invalidated mid-flight. Implements [Exception] so
/// callers' `on Exception` handlers catch it without leaking unhandled errors.
class PdfCacheCancelledException implements Exception {
  const PdfCacheCancelledException(this.message);
  final String message;

  @override
  String toString() => 'PdfCacheCancelledException: $message';
}

class _PendingServerMutation {
  _PendingServerMutation({
    this.previousPageCount,
    this.previousFingerprint,
    this.blockPageDeletion = false,
    this.overlapping = false,
  });

  final bool overlapping;
  final int? previousPageCount;
  String? previousFingerprint;
  final bool blockPageDeletion;
  Timer? recheckTimer;
  int attempts = 0;
  bool recheckInFlight = false;
}

/// Shared disk + bounded LRU memory cache for downloaded documents and rendered
/// inbox PDF pages.
///
/// Keyed by server base URL + document ID, wiped once on first use per app
/// process (so changes made on the Paperless web UI in an earlier session are
/// never stale), and invalidated with async-mutation awareness on server PDF
/// operations (`delete_pages`, `rotate`, `split`, `merge`, `reprocess`).
class DocumentPdfCache {
  DocumentPdfCache._();

  static final DocumentPdfCache instance = DocumentPdfCache._();

  /// Maximum documents kept in the in-memory page cache.
  /// Covers top card + 2 behind cards + ~7 recently swiped cards for instant Undo.
  static const int maxCachedDocs = 10;

  /// Maximum simultaneous open native `PdfDocument` file descriptors.
  static const int maxOpenHandles = 4;

  /// Maximum total bytes of rendered page images retained in RAM.
  static const int maxMemoryBytes = 24 * 1024 * 1024; // 24 MB

  /// Maximum downloaded document files kept on disk in the temp cache dir.
  static const int maxDiskFiles = 30;

  /// Upper bound on rendered width in pixels (matches 1080p card width cleanly
  /// for fast GPU upload while staying sharp on 2x-3x pinch zoom).
  static const double minRenderWidth = 600.0;
  static const double maxRenderWidth = 1080.0;

  final LinkedHashMap<String, _CachedDocEntry> _entries =
      LinkedHashMap<String, _CachedDocEntry>();
  final Map<String, Future<File>> _inFlightDownloads = {};
  final Map<String, int> _generations = {};
  final Set<String> _prefetching = {};
  final Map<String, Set<VoidCallback>> _listeners = {};

  /// Keys whose PDF was mutated asynchronously on the server (Celery task).
  /// Never served from stale disk cache; while a previous page count hasn't
  /// changed yet, page-marking stays disabled and mounted previews re-check (R1).
  final Map<String, _PendingServerMutation> _pendingMutations = {};

  /// Monotonically incremented on [clearMemory]/[clearAll] so an in-flight
  /// download that finishes after logout deletes its temp file and never
  /// persists anything to disk (M-a).
  int _cacheEpoch = 0;

  int _activePrefetches = 0;
  int _tmpSeq = 0;
  static const int _maxConcurrentPrefetches = 2;

  /// Overridable PDF file opener for host tests (pdfx's `PdfDocument.openFile`
  /// rejects Linux hosts via `hasPdfSupport()`).
  @visibleForTesting
  Future<PdfDocument> Function(String path) openPdfFile = PdfDocument.openFile;

  /// Default backoff schedule for background re-checks of pending server PDF
  /// mutations (capped at the last interval while a delete preview is mounted).
  static const List<Duration> defaultMutationRecheckDelays = [
    Duration(milliseconds: 300),
    Duration(milliseconds: 600),
    Duration(milliseconds: 1200),
    Duration(milliseconds: 2500),
    Duration(milliseconds: 5000),
    Duration(milliseconds: 10000),
  ];

  /// Overridable re-check backoff schedule for deterministic tests.
  @visibleForTesting
  List<Duration> mutationRecheckDelays = defaultMutationRecheckDelays;

  /// Bounded attempt cap for non-delete mutations (rotate/reprocess) so an open
  /// card never polls indefinitely if server bytes don't change.
  static const int _maxNonDeleteRecheckAttempts = 5;

  String? _cacheDirPath;
  bool _sessionWiped = false;
  Future<String>? _initDirFuture;

  void addListener(String baseUrl, int docId, VoidCallback listener) {
    final key = keyFor(baseUrl, docId);
    _listeners.putIfAbsent(key, () => <VoidCallback>{}).add(listener);
  }

  /// Called when an interactive preview mounts onto [docId]. If a server PDF
  /// mutation is still pending (e.g. after swipe-away then undo), resets the
  /// backoff and kicks off a silent background re-check without resetting the
  /// displayed page unless the server's PDF bytes actually changed.
  void ensureMutationRecheck(PaperlessApi api, int docId) {
    final key = keyFor(api.baseUrl, docId);
    final pending = _pendingMutations[key];
    if (pending == null) return;
    pending.attempts = 0;
    if (pending.recheckInFlight || (pending.recheckTimer?.isActive ?? false)) {
      return;
    }
    final entry = _entries[key];
    if (entry != null && entry.openFuture != null) return;
    _scheduleMutationRecheck(api, docId, key, pending);
  }

  void removeListener(String baseUrl, int docId, VoidCallback listener) {
    final key = keyFor(baseUrl, docId);
    final set = _listeners[key];
    if (set == null) return;
    set.remove(listener);
    if (set.isEmpty) {
      _listeners.remove(key);
      _pendingMutations[key]?.recheckTimer?.cancel();
      _pendingMutations[key]?.recheckTimer = null;
    }
  }

  void _notifyListeners(String key) {
    final set = _listeners[key];
    if (set == null || set.isEmpty) return;
    for (final cb in List<VoidCallback>.of(set)) {
      cb();
    }
  }

  /// Stable short key scoping a document to its Paperless server instance.
  static String keyFor(String baseUrl, int docId) {
    // FNV-1a 32-bit hash of baseUrl so file names stay short and filesystem-safe.
    var hash = 0x811c9dc5;
    for (final unit in baseUrl.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return '${hash.toRadixString(36)}_$docId';
  }

  Future<String?> _tryResolveCacheDirPath() async {
    try {
      final tmp = await getTemporaryDirectory();
      return '${tmp.path}/paperless_doc_cache';
    } on MissingPluginException {
      return null;
    } on FlutterError {
      return null;
    }
  }

  Future<String> _resolveCacheDirPath() async {
    final tmp = await getTemporaryDirectory();
    return '${tmp.path}/paperless_doc_cache';
  }

  /// Ensures the cache directory exists and wipes stale files from previous
  /// app sessions once per process (H1).
  Future<String> _ensureCacheDir() async {
    final cached = _cacheDirPath;
    if (_sessionWiped && cached != null && Directory(cached).existsSync()) {
      return cached;
    }
    final inFlight = _initDirFuture;
    if (inFlight != null) return inFlight;

    final task = () async {
      final path = await _resolveCacheDirPath();
      final dir = Directory(path);
      if (!_sessionWiped) {
        _sessionWiped = true;
        if (await dir.exists()) {
          try {
            await dir.delete(recursive: true);
          } on FileSystemException {
            // Best-effort cleanup of previous session files.
          }
        }
      }
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      _cacheDirPath = path;
      return path;
    }();
    _initDirFuture = task;
    try {
      return await task;
    } finally {
      if (identical(_initDirFuture, task)) _initDirFuture = null;
    }
  }

  /// Synchronous peek at cached state for [docId] (for instant 0ms first frame
  /// on swipe promotion or Undo).
  CachedPdfSnapshot? peek(String baseUrl, int docId) {
    final key = keyFor(baseUrl, docId);
    final entry = _entries[key];
    if (entry == null || entry.closed) return null;
    if (entry.pageCount == 0 && !entry.isNonPdf) return null;
    _touch(key, entry);
    return CachedPdfSnapshot(
      pageCount: entry.pageCount,
      pages: Map<int, Uint8List>.unmodifiable(entry.pages),
      isNonPdf: entry.isNonPdf,
      awaitingServerMutation:
          _pendingMutations[key]?.blockPageDeletion ?? false,
    );
  }

  /// Whether [docId] is currently waiting for an asynchronous server PDF
  /// mutation (such as `delete_pages`) to finish rebuilding the file (R1).
  bool isAwaitingServerMutation(String baseUrl, int docId) =>
      _pendingMutations[keyFor(baseUrl, docId)]?.blockPageDeletion ?? false;

  /// Downloads [docId] to the shared disk cache or returns the cached file
  /// immediately if already present on disk.
  ///
  /// - Registers the deduplicated in-flight future synchronously BEFORE any
  ///   `await`, and writes to a temporary file renamed atomically on completion
  ///   so a half-written file can never be returned as a cache hit (H2).
  /// - Bypasses disk cache hits for documents with pending server PDF mutations
  ///   so Celery-rebuilt PDFs are always fetched fresh (R1).
  /// - Checks [_cacheEpoch] before renaming so a download finishing after
  ///   logout never leaves a document on disk (M-a).
  Future<File> getOrDownloadFile(
    PaperlessApi api,
    int docId, {
    String? originalFileName,
  }) => _getOrDownloadFile(
    api,
    docId,
    originalFileName: originalFileName,
    retryDepth: 0,
  );

  Future<File> _getOrDownloadFile(
    PaperlessApi api,
    int docId, {
    String? originalFileName,
    required int retryDepth,
  }) {
    final key = keyFor(api.baseUrl, docId);
    final bypassDisk = _pendingMutations.containsKey(key);
    final gen = _generations[key] ?? 0;
    final epoch = _cacheEpoch;
    final inFlightKey = '${key}_e${epoch}_v$gen';

    if (!bypassDisk) {
      final existingInFlight = _inFlightDownloads[inFlightKey];
      if (existingInFlight != null) return existingInFlight;
    }

    late final Future<File> future;
    future = () async {
      final dirPath = await _ensureCacheDir();
      if (_cacheEpoch != epoch) {
        throw const PdfCacheCancelledException(
          'PDF cache cleared during download',
        );
      }
      if (!bypassDisk) {
        final existing = await _findCachedDiskFile(dirPath, key, gen);
        if (existing != null) {
          // Touch mtime so disk pruning is true LRU, not FIFO (M6).
          unawaited(
            existing
                .setLastModified(DateTime.now())
                .catchError((Object _) => existing),
          );
          return existing;
        }
      }
      final downloaded = await _downloadToCache(
        api,
        docId,
        dirPath,
        key: key,
        generation: gen,
        epoch: epoch,
        persistToCache: !bypassDisk,
        originalFileName: originalFileName,
      );
      if (downloaded == null) {
        // Invalidated mid-download (same session): retry once against the new
        // generation so callers never receive a deleted path.
        if (_cacheEpoch == epoch && retryDepth < 1) {
          return _getOrDownloadFile(
            api,
            docId,
            originalFileName: originalFileName,
            retryDepth: retryDepth + 1,
          );
        }
        throw const PdfCacheCancelledException(
          'PDF cache cleared or invalidated during download',
        );
      }
      return downloaded;
    }();

    if (!bypassDisk) {
      _inFlightDownloads[inFlightKey] = future;
      return future.whenComplete(() {
        if (identical(_inFlightDownloads[inFlightKey], future)) {
          _inFlightDownloads.remove(inFlightKey);
        }
      });
    }
    return future;
  }

  Future<File?> _findCachedDiskFile(
    String dirPath,
    String key,
    int generation,
  ) async {
    final prefix = 'doc_${key}_v$generation.';
    final dir = Directory(dirPath);
    if (!await dir.exists()) return null;
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last;
        if (!name.startsWith(prefix)) continue;
        final stat = await entity.stat();
        if (stat.size > 0) return entity;
      }
    } on FileSystemException {
      return null;
    }
    return null;
  }

  /// Returns `null` if invalidated mid-download (caller should retry), or
  /// throws [StateError] if the whole cache was cleared on logout (M-a).
  Future<File?> _downloadToCache(
    PaperlessApi api,
    int docId,
    String dirPath, {
    required String key,
    required int generation,
    required int epoch,
    required bool persistToCache,
    String? originalFileName,
  }) async {
    final tmpToken = _tmpSeq++;
    String? resolvedExt;
    File? tmpFile;
    var committed = false;
    try {
      tmpFile = await api.downloadDocumentTyped(
        docId,
        (ext) {
          resolvedExt = ext;
          return '$dirPath/.tmp_${key}_v${generation}_$tmpToken.$ext';
        },
        originalFileName: originalFileName,
      );

      // M-a: If logout/clearAll occurred while waiting for headers/body,
      // delete the temp file immediately and never persist anything to disk.
      if (_cacheEpoch != epoch) {
        await _safeDeleteFile(tmpFile);
        await _deleteDirIfEmpty(dirPath);
        return null;
      }

      // If this doc was invalidated while downloading, discard the stale temp
      // file and let the caller retry on the new generation.
      if ((_generations[key] ?? 0) != generation) {
        await _safeDeleteFile(tmpFile);
        return null;
      }

      final ext = resolvedExt ?? fileExtensionOf(tmpFile.path);
      if (!persistToCache) {
        // Pending server PDF mutation (R1): return a fresh file under a unique
        // uncached name so subsequent calls never mistake it for a valid cache hit.
        final freshPath = '$dirPath/fresh_${key}_$tmpToken.$ext';
        final freshFile = await tmpFile.rename(freshPath);
        committed = true;
        unawaited(_pruneDiskCache(dirPath));
        return freshFile;
      }

      final finalPath = '$dirPath/doc_${key}_v$generation.$ext';
      final finalFile = await tmpFile.rename(finalPath);
      committed = true;
      await deleteOtherTypeVariants(finalPath);
      unawaited(_pruneDiskCache(dirPath));
      return finalFile;
    } finally {
      if (!committed && tmpFile != null) {
        await _safeDeleteFile(tmpFile);
        if (_cacheEpoch != epoch) {
          await _deleteDirIfEmpty(dirPath);
        }
      }
    }
  }

  Future<void> _deleteDirIfEmpty(String dirPath) async {
    try {
      final dir = Directory(dirPath);
      if (await dir.exists() && await dir.list(followLinks: false).isEmpty) {
        await dir.delete();
      }
    } on FileSystemException {
      // Best-effort cleanup.
    }
  }

  Future<void> _safeDeleteFile(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      // Best-effort cleanup.
    }
  }

  Future<void> _pruneDiskCache(String dirPath) async {
    try {
      final dir = Directory(dirPath);
      if (!await dir.exists()) return;
      final files = <(File, DateTime)>[];
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last;
        if (name.startsWith('.tmp_')) continue;
        final stat = await entity.stat();
        files.add((entity, stat.modified));
      }
      if (files.length <= maxDiskFiles) return;
      files.sort((a, b) => a.$2.compareTo(b.$2));
      final toDelete = files.length - maxDiskFiles;
      for (var i = 0; i < toDelete; i++) {
        await _safeDeleteFile(files[i].$1);
      }
    } on FileSystemException {
      // Ignore cleanup errors.
    }
  }

  /// Ensures [docId] is downloaded and opened as a PDF, returning its page count
  /// (or 0 if the document is not a PDF).
  Future<int> ensureOpened(PaperlessApi api, int docId) async {
    final key = keyFor(api.baseUrl, docId);
    final entry = _getOrCreateEntry(key);
    if (entry.isNonPdf) return 0;
    if (entry.pageCount > 0) return entry.pageCount;

    final existingFuture = entry.openFuture;
    if (existingFuture != null) {
      await existingFuture;
      return entry.isNonPdf ? 0 : entry.pageCount;
    }

    final openTask = () async {
      try {
        final file = await getOrDownloadFile(api, docId);
        if (entry.closed || (_generations[key] ?? 0) != entry.generation) return;
        entry.filePath = file.path;
        entry.fileFingerprint = await _fingerprintFile(file);
        if (entry.closed || (_generations[key] ?? 0) != entry.generation) return;
        if (!isPdfFile(file.path)) {
          entry.isNonPdf = true;
          return;
        }
        final pdf = await openPdfFile(file.path);
        if (entry.closed || (_generations[key] ?? 0) != entry.generation) {
          await pdf.close();
          return;
        }
        entry.pdf = pdf;
        entry.pageCount = pdf.pagesCount;
        _enforceOpenHandleLimit(keepKey: key);

        // R1: If this doc had a pending server PDF mutation (e.g. async Celery
        // delete_pages, rotate, reprocess), check whether the server has
        // finished updating the PDF.
        final pending = _pendingMutations[key];
        if (pending != null) {
          if (_isMutationResolved(
            pending,
            newPageCount: entry.pageCount,
            newFingerprint: entry.fileFingerprint,
          )) {
            _resolve(key, pending, entry.fileFingerprint, entry.pageCount);
            final next = _pendingMutations[key];
            if (next != null) _scheduleMutationRecheck(api, docId, key, next);
            _notifyListeners(key);
          } else {
            _scheduleMutationRecheck(api, docId, key, pending);
          }
        }
      } on Exception {
        // Keep re-checking on transient open failures while a server mutation
        // is pending so the preview recovers automatically once network returns.
        final pending = _pendingMutations[key];
        if (pending != null) {
          _scheduleMutationRecheck(api, docId, key, pending);
        }
        rethrow;
      }
    }();
    entry.openFuture = openTask;
    try {
      await openTask;
    } finally {
      if (identical(entry.openFuture, openTask)) {
        entry.openFuture = null;
      }
    }
    return entry.isNonPdf ? 0 : entry.pageCount;
  }

  static Future<String?> _fingerprintFile(File file) {
    final path = file.path;
    return Isolate.run(() => _fingerprintSync(path));
  }

  static String? _fingerprintSync(String path) {
    try {
      final bytes = File(path).readAsBytesSync();
      var h1 = 0x811c9dc5;
      var h2 = 0x01000193;
      for (var i = 0; i < bytes.length; i++) {
        final b = bytes[i];
        h1 ^= b;
        h1 = (h1 * 0x01000193) & 0xffffffff;
        h2 = ((h2 << 5) + h2 + b) & 0xffffffff;
      }
      return '${bytes.length}_${h1.toRadixString(16)}_${h2.toRadixString(16)}';
    } on FileSystemException {
      return null;
    }
  }

  bool _isMutationResolved(
    _PendingServerMutation pending, {
    required int? newPageCount,
    required String? newFingerprint,
  }) {
    if (pending.blockPageDeletion) {
      if (pending.previousPageCount != null && newPageCount != null) {
        return newPageCount != pending.previousPageCount;
      }
    }
    if (pending.previousFingerprint != null && newFingerprint != null) {
      return newFingerprint != pending.previousFingerprint;
    }
    if (pending.previousPageCount != null && newPageCount != null) {
      return newPageCount != pending.previousPageCount;
    }
    return false;
  }

  void _resolve(String key, _PendingServerMutation p, String? fp, int? count) {
    p.recheckTimer?.cancel();
    if (p.overlapping) {
      _pendingMutations[key] = _PendingServerMutation(
        previousPageCount: count,
        previousFingerprint: fp,
      );
    } else {
      _pendingMutations.remove(key);
    }
  }

  void _scheduleMutationRecheck(
    PaperlessApi api,
    int docId,
    String key,
    _PendingServerMutation pending,
  ) {
    if (pending.recheckInFlight || (pending.recheckTimer?.isActive ?? false)) {
      return;
    }
    if (!pending.blockPageDeletion &&
        pending.attempts >= _maxNonDeleteRecheckAttempts) {
      return;
    }
    final listeners = _listeners[key];
    if (listeners == null || listeners.isEmpty) return;

    // For page-deletion mutations, keep checking at the capped final interval
    // while a preview stays mounted (unmount cancels via removeListener). For
    // non-delete mutations (rotate/reprocess), stop after the bounded cap.
    final delays = mutationRecheckDelays;
    final idx = pending.attempts < delays.length
        ? pending.attempts
        : delays.length - 1;
    final delay = delays[idx];
    pending.attempts++;
    final epoch = _cacheEpoch;
    pending.recheckTimer = Timer(delay, () {
      unawaited(_runMutationRecheck(api, docId, key, pending, epoch));
    });
  }

  /// Silently checks the server in the background for an updated PDF.
  ///
  /// Only invalidates & swaps the mounted preview when the PDF bytes actually
  /// change (or when the card had no loaded PDF yet after an earlier network
  /// error), so an open card never flashes to the thumbnail or jumps back to
  /// page 1 while Celery is still working.
  Future<void> _runMutationRecheck(
    PaperlessApi api,
    int docId,
    String key,
    _PendingServerMutation pending,
    int epoch,
  ) async {
    if (_cacheEpoch != epoch) return;
    if (!identical(_pendingMutations[key], pending)) return;
    final activeListeners = _listeners[key];
    if (activeListeners == null || activeListeners.isEmpty) return;
    if (pending.recheckInFlight) return;

    pending.recheckInFlight = true;
    File? freshFile;
    var shouldReschedule = false;
    try {
      freshFile = await getOrDownloadFile(api, docId);
      if (_cacheEpoch != epoch || !identical(_pendingMutations[key], pending)) {
        return;
      }

      final newFingerprint = await _fingerprintFile(freshFile);
      final currentEntry = _entries[key];
      final baselineFingerprint =
          pending.previousFingerprint ?? currentEntry?.fileFingerprint;

      // If the card is still stuck on the thumbnail (e.g. initial open failed
      // during a network blip), notify listeners so it loads the PDF now.
      if (currentEntry == null ||
          currentEntry.closed ||
          (currentEntry.pageCount == 0 && !currentEntry.isNonPdf)) {
        if (!pending.blockPageDeletion &&
            baselineFingerprint != null &&
            newFingerprint != null &&
            newFingerprint != baselineFingerprint) {
          pending.recheckTimer?.cancel();
          _pendingMutations.remove(key);
        }
        shouldReschedule = true;
        await invalidate(api.baseUrl, docId, notify: true);
        return;
      }

      // Card already displays a PDF: keep it undisturbed unless bytes changed.
      final bytesChanged =
          baselineFingerprint != null &&
          newFingerprint != null &&
          newFingerprint != baselineFingerprint;
      if (!bytesChanged) {
        shouldReschedule = true;
        return;
      }

      if (!pending.blockPageDeletion) {
        // Rotate / reprocess finished on the server: promote freshFile into the
        // new cache generation and swap preview once (no second download!).
        _resolve(key, pending, newFingerprint, null);
        final promoted = freshFile;
        freshFile = null;
        await _promoteFreshAndInvalidate(api.baseUrl, docId, promoted);
        return;
      }

      // Page-deletion mutation: confirm page count changed before lifting the
      // page-marking guard (a concurrent rotate could change bytes without
      // changing page count yet).
      int? newPageCount;
      if (isPdfFile(freshFile.path)) {
        final probePdf = await openPdfFile(freshFile.path);
        try {
          newPageCount = probePdf.pagesCount;
        } finally {
          await probePdf.close();
        }
      }
      if (_cacheEpoch != epoch || !identical(_pendingMutations[key], pending)) {
        return;
      }

      if (_isMutationResolved(
        pending,
        newPageCount: newPageCount,
        newFingerprint: newFingerprint,
      )) {
        _resolve(key, pending, newFingerprint, null);
        final promoted = freshFile;
        freshFile = null;
        await _promoteFreshAndInvalidate(api.baseUrl, docId, promoted);
      } else {
        // Bytes changed (e.g. concurrent rotate) while delete is still pending:
        // update baseline fingerprint, swap to fresh bytes, keep delete guarded.
        pending.previousFingerprint = newFingerprint;
        shouldReschedule = true;
        await invalidate(api.baseUrl, docId, notify: true);
      }
    } on Exception {
      // Transient network error must not permanently kill re-checking.
      if (_cacheEpoch == epoch && identical(_pendingMutations[key], pending)) {
        shouldReschedule = true;
      }
    } finally {
      pending.recheckInFlight = false;
      if (freshFile != null) {
        await _safeDeleteFile(freshFile);
      }
      if (shouldReschedule &&
          _cacheEpoch == epoch &&
          identical(_pendingMutations[key], pending)) {
        _scheduleMutationRecheck(api, docId, key, pending);
      }
    }
  }

  /// Promotes an already-downloaded [freshFile] into the next cache generation
  /// and notifies listeners so mounted previews swap immediately without a
  /// redundant second network download.
  Future<void> _promoteFreshAndInvalidate(
    String baseUrl,
    int docId,
    File freshFile,
  ) async {
    final key = keyFor(baseUrl, docId);
    final newGen = (_generations[key] ?? 0) + 1;
    _generations[key] = newGen;
    final entry = _entries.remove(key);
    if (entry != null) {
      await entry.dispose();
    }
    final dirPath = _cacheDirPath ?? await _tryResolveCacheDirPath();
    if (dirPath != null) {
      final ext = fileExtensionOf(freshFile.path);
      final finalPath = '$dirPath/doc_${key}_v$newGen.$ext';
      try {
        if (await freshFile.exists()) {
          await freshFile.rename(finalPath);
        }
      } on FileSystemException {
        await _safeDeleteFile(freshFile);
      }
      await _cleanupOlderDiskFiles(dirPath, key, newGen);
    } else {
      await _safeDeleteFile(freshFile);
    }
    _notifyListeners(key);
  }

  Future<void> _cleanupOlderDiskFiles(
    String dirPath,
    String key,
    int newGen,
  ) async {
    final dir = Directory(dirPath);
    if (!await dir.exists()) return;
    final docPrefix = 'doc_${key}_v';
    final tmpPrefix = '.tmp_${key}_v';
    final freshPrefix = 'fresh_${key}_';
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last;
        if (name.startsWith(freshPrefix)) {
          await _safeDeleteFile(entity);
          continue;
        }
        String? rest;
        if (name.startsWith(docPrefix)) {
          rest = name.substring(docPrefix.length);
        } else if (name.startsWith(tmpPrefix)) {
          rest = name.substring(tmpPrefix.length);
        }
        if (rest == null) continue;
        final genMatch = RegExp(r'^(\d+)').firstMatch(rest);
        final fileGen =
            genMatch != null ? int.tryParse(genMatch.group(1)!) : null;
        if (fileGen == null || fileGen < newGen) {
          await _safeDeleteFile(entity);
        }
      }
    } on FileSystemException {
      // Ignore listing errors.
    }
  }

  /// Renders [page] (1-indexed) of [docId], returning cached bytes immediately
  /// if already rendered.
  Future<Uint8List?> renderPage(
    PaperlessApi api,
    int docId,
    int page, {
    bool priority = true,
  }) async {
    final key = keyFor(api.baseUrl, docId);
    final count = await ensureOpened(api, docId);
    if (count == 0 || page < 1 || page > count) return null;
    final entry = _entries[key];
    if (entry == null || entry.closed) return null;
    _touch(key, entry);

    final cached = entry.pages[page];
    if (cached != null) return cached;

    return entry.enqueueRender(
      page,
      priority: priority,
      renderFn: _renderSinglePdfPage,
      openPdfFn: openPdfFile,
      redownloadFn: () => getOrDownloadFile(api, docId),
      onBytesAdded: () {
        _evictIfNeeded(protectKey: key);
        _notifyListeners(key);
      },
    );
  }

  /// Preloads [docId] (download + page 1 render) in the background for upcoming
  /// cards in the inbox stack. Safe to call repeatedly; bounded concurrency.
  void prefetchDocument(PaperlessApi api, int docId) {
    final key = keyFor(api.baseUrl, docId);
    if (_pendingMutations.containsKey(key)) return;
    final snap = peek(api.baseUrl, docId);
    if (snap != null && (snap.isNonPdf || snap.pages.containsKey(1))) return;
    if (_prefetching.contains(key)) return;
    if (_activePrefetches >= _maxConcurrentPrefetches) return;

    _prefetching.add(key);
    _activePrefetches++;
    unawaited(() async {
      try {
        final count = await ensureOpened(api, docId);
        if (count > 0) {
          await renderPage(api, docId, 1, priority: false);
        }
      } on Exception {
        // Prefetch is best-effort; foreground load handles any error.
      } finally {
        _prefetching.remove(key);
        _activePrefetches--;
      }
    }());
  }

  /// Marks [docId] as having an asynchronous server-side PDF mutation in flight
  /// (e.g. Paperless Celery task for `delete_pages`, `rotate`, `split`, `merge`,
  /// or `reprocess`) and invalidates any cached copy (R1).
  ///
  /// Until the new PDF is observed (or the session ends), [getOrDownloadFile]
  /// bypasses disk cache hits so stale pre-mutation PDFs are never cached, and
  /// page-marking stays disabled on mounted previews.
  Future<void> markServerPdfMutated(
    String baseUrl,
    int docId, {
    int? previousPageCount,
    bool blockPageDeletion = false,
    bool notify = true,
  }) async {
    final key = keyFor(baseUrl, docId);
    final existing = _pendingMutations[key];
    existing?.recheckTimer?.cancel();
    // Preserve an existing pending delete's guard and baseline page count so a
    // concurrent rotate/reprocess never downgrades page-deletion protection.
    final prevCount =
        existing?.previousPageCount ??
        previousPageCount ??
        _entries[key]?.pageCount;
    final prevFingerprint =
        existing?.previousFingerprint ?? _entries[key]?.fileFingerprint;
    final mergedBlock =
        (existing?.blockPageDeletion ?? false) || blockPageDeletion;
    _pendingMutations[key] = _PendingServerMutation(
      previousPageCount: (prevCount != null && prevCount > 0)
          ? prevCount
          : null,
      previousFingerprint: prevFingerprint,
      blockPageDeletion: mergedBlock,
      overlapping:
          (existing?.overlapping ?? false) ||
          (existing != null && !blockPageDeletion),
    );
    await invalidate(baseUrl, docId, notify: notify);
  }

  /// Clears a pending server mutation marker (e.g. if `deletePages` failed on
  /// the server so the original PDF was never modified).
  void clearServerPdfMutation(String baseUrl, int docId) {
    final key = keyFor(baseUrl, docId);
    final pending = _pendingMutations.remove(key);
    pending?.recheckTimer?.cancel();
    if (pending != null) {
      _notifyListeners(key);
    }
  }

  /// Invalidates both in-memory pages and older on-disk cached files for [docId].
  ///
  /// Only deletes disk files belonging to generations strictly older than the
  /// newly bumped generation, so a concurrent download for the newer generation
  /// is never deleted out from under itself.
  Future<void> invalidate(
    String baseUrl,
    int docId, {
    bool notify = true,
  }) async {
    final key = keyFor(baseUrl, docId);
    final newGen = (_generations[key] ?? 0) + 1;
    _generations[key] = newGen;
    final entry = _entries.remove(key);
    if (entry != null) {
      await entry.dispose();
    }
    final dirPath = _cacheDirPath ?? await _tryResolveCacheDirPath();
    if (dirPath != null) {
      await _cleanupOlderDiskFiles(dirPath, key, newGen);
    }
    if (notify) {
      _notifyListeners(key);
    }
  }

  /// Clears all in-memory entries (for tests or logout).
  Future<void> clearMemory() async {
    _cacheEpoch++;
    clearDarkBakedDocumentImages();
    for (final m in _pendingMutations.values) {
      m.recheckTimer?.cancel();
    }
    _pendingMutations.clear();
    final entries = _entries.values.toList();
    _entries.clear();
    _prefetching.clear();
    _inFlightDownloads.clear();
    for (final e in entries) {
      await e.dispose();
    }
  }

  /// Clears both in-memory pages and cached document files on disk (e.g. logout).
  /// Always resolves the cache directory even on a fresh process (H1) and bumps
  /// [_cacheEpoch] so late-finishing downloads never recreate disk files (M-a).
  Future<void> clearAll() async {
    await clearMemory();
    final dirPath = _cacheDirPath ?? await _tryResolveCacheDirPath();
    if (dirPath != null) {
      final dir = Directory(dirPath);
      try {
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      } on FileSystemException {
        // Best-effort cleanup on logout.
      }
    }
    _cacheDirPath = null;
    _sessionWiped = false;
  }

  _CachedDocEntry _getOrCreateEntry(String key) {
    final existing = _entries[key];
    if (existing != null && !existing.closed) {
      _touch(key, existing);
      return existing;
    }
    final entry = _CachedDocEntry(
      cacheKey: key,
      generation: _generations[key] ?? 0,
    );
    _entries[key] = entry;
    _evictIfNeeded(protectKey: key);
    return entry;
  }

  void _touch(String key, _CachedDocEntry entry) {
    _entries.remove(key);
    _entries[key] = entry;
  }

  void _enforceOpenHandleLimit({String? keepKey}) {
    var openCount = _entries.values.where((e) => e.pdf != null).length;
    if (openCount <= maxOpenHandles) return;
    for (final entry in _entries.values) {
      if (openCount <= maxOpenHandles) break;
      if (entry.cacheKey == keepKey || entry.pdf == null || entry._draining) {
        continue;
      }
      unawaited(entry.closeHandle());
      openCount--;
    }
  }

  void _evictIfNeeded({String? protectKey}) {
    int totalBytes() =>
        _entries.values.fold<int>(0, (sum, e) => sum + e.totalBytes);

    while (_entries.length > maxCachedDocs || totalBytes() > maxMemoryBytes) {
      final candidateKey = _entries.keys.firstWhere(
        (k) => k != protectKey,
        orElse: () => '',
      );
      if (candidateKey.isEmpty) break;
      final evicted = _entries.remove(candidateKey);
      if (evicted != null) {
        unawaited(evicted.dispose());
      }
    }
  }

  static Future<Uint8List?> _renderSinglePdfPage(
    PdfDocument pdf,
    int page,
  ) async {
    try {
      final p = await pdf.getPage(page);
      try {
        final aspect = p.width > 0 ? p.height / p.width : 1.414;
        final desiredWidth = (p.width * 2).clamp(
          minRenderWidth,
          maxRenderWidth,
        );
        final desiredHeight = desiredWidth * aspect;
        final img = await p.render(
          width: desiredWidth,
          height: desiredHeight,
          format: PdfPageImageFormat.jpeg,
          quality: 85,
          backgroundColor: '#FFFFFF',
        );
        return img?.bytes;
      } finally {
        await p.close();
      }
    } on Exception {
      return null;
    }
  }
}
