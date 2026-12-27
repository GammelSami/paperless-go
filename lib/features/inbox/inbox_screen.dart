import 'dart:async';
import 'dart:math' as math;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/api/api_error_mapper.dart';
import '../../core/api/api_providers.dart';
import '../../core/api/server_capabilities.dart';
import '../../core/design_tokens.dart';
import '../../core/models/custom_field.dart';
import '../../core/models/document.dart';
import '../../core/models/tag.dart';
import '../../core/services/document_pdf_cache.dart';
import '../../shared/error_banner.dart';
import '../../shared/format.dart';
import '../../shared/widgets/stamp_chip.dart';
import '../../shared/widgets/document_paper.dart';
import '../../shared/widgets/tag_chip.dart';
import '../documents/document_detail_screen.dart' show displayCustomFieldValue;
import 'inbox_edit_page.dart';
import 'inbox_document_zoom.dart';
import 'inbox_notifier.dart';
import '../upload_queue/queue_status_banner.dart';

/// Inbox as a swipeable card stack — the highest-frequency workflow.
///
/// Swipe right / ✓ = accept (files the document out of the inbox).
/// Swipe left / ✎ = edit page. Tap dates = full detail.
/// The on-card buttons are the accessible, non-gesture path to every action.
class InboxScreen extends ConsumerWidget {
  const InboxScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final inboxState = ref.watch(inboxNotifierProvider);

    ref.listen(inboxNotifierProvider, (prev, next) {
      final prevVal = prev?.valueOrNull;
      final nextVal = next.valueOrNull;
      if (nextVal == null || !context.mounted) return;

      final loadMoreError = nextVal.loadMoreError;
      if (loadMoreError != null && loadMoreError != prevVal?.loadMoreError) {
        showErrorBanner(context, loadMoreError);
      }

      if (nextVal.actionError != null &&
          nextVal.actionErrorSeq != prevVal?.actionErrorSeq) {
        final retry = nextVal.failedEditRetry;
        showErrorBanner(
          context,
          nextVal.actionError!,
          actionLabel: retry != null ? 'Erneut versuchen' : null,
          onAction: retry != null
              ? () => ref
                  .read(inboxNotifierProvider.notifier)
                  .editDocumentOptimistic(
                    original: retry.original,
                    optimisticDoc: retry.optimisticDoc,
                    patch: retry.patch,
                  )
              : null,
        );
      }
    });

    return Scaffold(
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Renders nothing unless an upload has actually stopped trying.
            const QueueStatusBanner(),
            Expanded(
              child: inboxState.when(
                loading: () => const _StackSkeleton(),
                error: (err, _) => _ErrorPanel(
                  message: friendlyApiMessage(
                    err,
                    fallback: 'Failed to load inbox.',
                  ),
                  onRetry: () => ref.invalidate(inboxNotifierProvider),
                ),
                data: (inbox) => inbox.documents.isEmpty
                    ? _EmptyInbox(canUndo: inbox.canUndo)
                    : _CardStack(
                        documents: inbox.documents,
                        canUndo: inbox.canUndo,
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Optimistically revert the last accepted swipe; the document returns on top
/// of the stack immediately while the server PATCH runs in the background.
void _undoLastSwipe(WidgetRef ref) {
  ref.read(inboxNotifierProvider.notifier).undoLastAcceptOptimistic();
}

class _FlyingCard {
  _FlyingCard({
    required this.id,
    required this.document,
    required this.startOffset,
    required this.canUndo,
    required this.page,
    required this.frozenPageBytes,
    required this.controller,
  });

  final int id;
  final Document document;
  final Offset startOffset;
  final bool canUndo;
  final int page;
  final Uint8List? frozenPageBytes;
  final AnimationController controller;
}

class _CardStack extends ConsumerStatefulWidget {
  const _CardStack({required this.documents, required this.canUndo});

  final List<Document> documents;
  final bool canUndo;

  @override
  ConsumerState<_CardStack> createState() => _CardStackState();
}

enum _DeletePagesChoice { undo, confirm }

class _CardStackState extends ConsumerState<_CardStack>
    with TickerProviderStateMixin {
  static const _swipeThreshold = 110.0;
  static const _maxFlyingCards = 3;

  late final AnimationController _snapController = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
  );
  Animation<Offset>? _snapAnimation;

  /// Driven directly by gestures & snap animation without rebuilding the cards.
  final ValueNotifier<Offset> _dragNotifier = ValueNotifier(Offset.zero);
  final ValueNotifier<bool> _acceptingNotifier = ValueNotifier(false);

  final List<_FlyingCard> _flyingCards = [];
  int _nextFlyingId = 0;

  bool _confirmingDelete = false;
  int? _marksDocId;
  int? _dragDocId;
  double _lastWidth = 0;
  int _activePage = 1;
  final _markedPages = <int>{};

  @override
  void initState() {
    super.initState();
    _marksDocId = widget.documents.first.id;
    _dragDocId = _marksDocId;
    _snapController.addListener(_onSnapTick);
    _schedulePrefetchAndLoadMore();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _lastWidth = MediaQuery.sizeOf(context).width;
  }

  @override
  void didUpdateWidget(_CardStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    final activeId = widget.documents.first.id;
    if (_marksDocId != activeId) {
      _marksDocId = activeId;
      _activePage = 1;
      _markedPages.clear();
      // M2: Invalidate any in-progress drag immediately for this frame without
      // mutating ValueNotifiers or reading context.size during build; reset the
      // notifiers cleanly after the frame.
      _snapController.stop();
      _snapAnimation = null;
      _dragDocId = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (_dragDocId == null) {
          _dragDocId = _marksDocId;
          _setDrag(Offset.zero);
        }
      });
    }
    if (oldWidget.documents.length != widget.documents.length ||
        oldWidget.documents.first.id != activeId) {
      _schedulePrefetchAndLoadMore();
    }
  }

  void _schedulePrefetchAndLoadMore() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final docs = widget.documents;
      if (docs.length < 5) {
        ref.read(inboxNotifierProvider.notifier).loadMore();
      }
      final api = ref.read(paperlessApiProvider);
      final cache = DocumentPdfCache.instance;
      // Preload the next 2 behind cards so promoting them after a swipe is 0ms.
      for (var i = 1; i < docs.length && i <= 2; i++) {
        cache.prefetchDocument(api, docs[i].id);
      }
    });
  }

  void _onSnapTick() {
    final a = _snapAnimation;
    if (a != null) {
      _setDrag(a.value);
    }
  }

  void _setDrag(Offset value) {
    _dragNotifier.value = value;
    final width = _lastWidth;
    final accepting = width > 0 && (value.dx / width) > 0.15;
    if (_acceptingNotifier.value != accepting) {
      _acceptingNotifier.value = accepting;
    }
  }

  @override
  void dispose() {
    _snapController.removeListener(_onSnapTick);
    _snapController.dispose();
    for (final flying in _flyingCards) {
      flying.controller.dispose();
    }
    _flyingCards.clear();
    _dragNotifier.dispose();
    _acceptingNotifier.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final docs = widget.documents;
    final active = docs.first;
    final width = MediaQuery.sizeOf(context).width;
    final activeMarks = _marksDocId == active.id
        ? Set<int>.of(_markedPages)
        : const <int>{};

    return Padding(
      padding: const EdgeInsets.fromLTRB(Spacing.xl, 0, Spacing.xl, Spacing.sm),
      child: Stack(
        alignment: Alignment.center,
        children: [
          // Behind-cards show queue depth: card 2 is almost completely occluded
          // by card 1, so render a lightweight deck shell for i >= 2 while
          // DocumentPdfCache still prefetches its PDF in the background.
          for (var i = (docs.length - 1).clamp(0, 2); i >= 1; i--)
            Positioned.fill(
              key: ValueKey('behind_${docs[i].id}'),
              child: ValueListenableBuilder<Offset>(
                valueListenable: _dragNotifier,
                builder: (context, drag, child) {
                  final effective = _dragDocId == active.id ? drag : Offset.zero;
                  final progress = (effective.dx / width).abs().clamp(0.0, 1.0);
                  final dy = -10.0 * i + 10.0 * progress;
                  final scale = 1 - 0.04 * i + 0.04 * progress.clamp(0, 1 / i);
                  return Transform.translate(
                    offset: Offset(0, dy),
                    child: Transform.scale(scale: scale, child: child),
                  );
                },
                child: RepaintBoundary(
                  child: i == 1
                      ? _InboxCard(document: docs[i], dimmed: true)
                      : const _DeckDepthCard(),
                ),
              ),
            ),

          // Active card: static child inside RepaintBoundary, moved purely via
          // ValueListenableBuilder<Offset> with zero card rebuilds per frame.
          Positioned.fill(
            key: ValueKey('active_${active.id}'),
            child: GestureDetector(
              onPanUpdate: _confirmingDelete
                  ? null
                  : (d) {
                      if (_snapController.isAnimating) {
                        _snapController.stop();
                        _snapAnimation = null;
                      }
                      final base = _dragDocId == active.id
                          ? _dragNotifier.value
                          : Offset.zero;
                      _dragDocId = active.id;
                      _setDrag(base + Offset(d.delta.dx, 0));
                    },
              onPanEnd: _confirmingDelete ? null : (_) => _onPanEnd(active),
              child: ValueListenableBuilder<Offset>(
                valueListenable: _dragNotifier,
                builder: (context, drag, child) {
                  final effective = _dragDocId == active.id ? drag : Offset.zero;
                  final progress = (effective.dx / width).clamp(-1.0, 1.0);
                  return Transform.translate(
                    offset: effective,
                    child: Transform.rotate(
                      angle: progress * 0.06,
                      child: child,
                    ),
                  );
                },
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    RepaintBoundary(
                      child: _InboxCard(
                        document: active,
                        onAccept: () => _accept(active),
                        onUndo: widget.canUndo
                            ? () => _undoLastSwipe(ref)
                            : null,
                        onEdit: () => _openEditSheet(active),
                        onDetails: () =>
                            context.push('/documents/${active.id}'),
                        markedPages: activeMarks,
                        onToggleMark: (page) => _toggleMark(active.id, page),
                        onPageChanged: (page) => _activePage = page,
                      ),
                    ),
                    // Lightweight accept-threshold border overlay: never dirties
                    // the card's RepaintBoundary when crossing progress > 0.15.
                    IgnorePointer(
                      child: ValueListenableBuilder<bool>(
                        valueListenable: _acceptingNotifier,
                        builder: (context, accepting, _) {
                          if (!accepting) return const SizedBox.shrink();
                          final tokens = AppTokens.of(context);
                          return DecoratedBox(
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(Radii.xl),
                              border: Border.all(
                                color: tokens.accentEmphasis,
                                width: 2,
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),

          // Detached flying-out cards glide off-screen on top while the next
          // card underneath is already interactive.
          for (final flying in _flyingCards)
            Positioned.fill(
              key: ValueKey('flying_${flying.id}'),
              child: IgnorePointer(
                child: AnimatedBuilder(
                  animation: flying.controller,
                  builder: (context, child) {
                    final t = Curves.easeOutCubic.transform(
                      flying.controller.value,
                    );
                    final offset = Offset.lerp(
                      flying.startOffset,
                      Offset(width * 1.25, 0),
                      t,
                    )!;
                    final progress = (offset.dx / width).clamp(-1.0, 1.0);
                    return Transform.translate(
                      offset: offset,
                      child: Transform.rotate(
                        angle: progress * 0.06,
                        child: child,
                      ),
                    );
                  },
                  // C3: Flying cards are strictly non-interactive so they never
                  // trigger downloads or re-cache a PDF being deleted.
                  child: RepaintBoundary(
                    child: _InboxCard(
                      document: flying.document,
                      interactive: false,
                      initialPage: flying.page,
                      frozenPageBytes: flying.frozenPageBytes,
                      onAccept: _noop,
                      onEdit: _noop,
                      onDetails: _noop,
                      onUndo: flying.canUndo ? _noop : null,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  void _onPanEnd(Document active) {
    if (_dragDocId != active.id) {
      _dragDocId = active.id;
      _setDrag(Offset.zero);
      return;
    }
    final dx = _dragNotifier.value.dx;
    if (dx > _swipeThreshold) {
      _accept(active);
    } else if (dx < -_swipeThreshold) {
      _snapBack();
      _openEditSheet(active);
    } else {
      _snapBack();
    }
  }

  Future<void> _snapBack() {
    if (_dragNotifier.value == Offset.zero) return Future.value();
    _snapAnimation = Tween(
      begin: _dragNotifier.value,
      end: Offset.zero,
    ).animate(
      CurvedAnimation(parent: _snapController, curve: Curves.easeOutCubic),
    );
    return _snapController.forward(from: 0).orCancel.then((_) {
      _snapAnimation = null;
      _setDrag(Offset.zero);
    }, onError: (_) => _snapAnimation = null);
  }

  void _toggleMark(int docId, int page) {
    if (_confirmingDelete) return;
    setState(() {
      if (_marksDocId != docId) {
        _marksDocId = docId;
        _markedPages.clear();
      }
      if (!_markedPages.remove(page)) {
        _markedPages.add(page);
      }
    });
  }

  Future<_DeletePagesChoice?> _confirmDeleteMarkedPages(List<int> pages) {
    final n = pages.length;
    final title = n == 1 ? '1 Seite löschen?' : '$n Seiten löschen?';
    final hasVersions =
        ref.read(effectiveServerCapabilitiesProvider).version != null;
    final versionNote = hasVersions
        ? 'Die alte Fassung bleibt in Paperless unter „Versionen“ erhalten.'
        : 'Paperless überschreibt die Datei, das lässt sich nicht rückgängig machen.';
    final which = n == 1
        ? 'Seite ${pages.first} wird'
        : 'Seiten ${pages.take(n - 1).join(', ')} und ${pages.last} werden';
    final content = '$which beim Annehmen entfernt. $versionNote';
    return showDialog<_DeletePagesChoice>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(content),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, _DeletePagesChoice.undo),
            child: const Text('Rückgängig'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, _DeletePagesChoice.confirm),
            child: const Text('Löschen & annehmen'),
          ),
        ],
      ),
    );
  }

  static void _noop() {}

  void _launchFlyOut(
    Document doc,
    Offset startOffset,
    Uint8List? frozenPageBytes,
  ) {
    // Keep flying overlays bounded during very rapid bursts.
    while (_flyingCards.length >= _maxFlyingCards) {
      final oldest = _flyingCards.removeAt(0);
      oldest.controller.dispose();
    }
    final controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 200),
    );
    final flying = _FlyingCard(
      id: _nextFlyingId++,
      document: doc,
      startOffset: startOffset,
      canUndo: widget.canUndo,
      page: _activePage,
      frozenPageBytes: frozenPageBytes,
      controller: controller,
    );
    controller.addStatusListener((status) {
      if (status == AnimationStatus.completed && mounted) {
        setState(() {
          _flyingCards.remove(flying);
        });
        controller.dispose();
      }
    });
    _flyingCards.add(flying);
    controller.forward();
  }

  Future<void> _accept(Document doc) async {
    if (_confirmingDelete) return;

    final marked = _marksDocId == doc.id && _markedPages.isNotEmpty
        ? (_markedPages.toList()..sort())
        : const <int>[];

    if (marked.isNotEmpty) {
      setState(() => _confirmingDelete = true);
      final choice = await _confirmDeleteMarkedPages(marked);
      if (!mounted) return;
      if (choice != _DeletePagesChoice.confirm) {
        if (choice == _DeletePagesChoice.undo) {
          setState(() => _markedPages.clear());
        }
        await _snapBack();
        if (mounted) setState(() => _confirmingDelete = false);
        return;
      }
      if (_marksDocId == doc.id) {
        _markedPages.clear();
      }
      _confirmingDelete = false;
    }

    // Capture the active rendered page before acceptOptimistic invalidates the
    // cache (for deletePages) so the flying card keeps showing the exact page.
    final api = ref.read(paperlessApiProvider);
    final snap = DocumentPdfCache.instance.peek(api.baseUrl, doc.id);
    final frozenBytes = snap?.pages[_activePage] ?? snap?.pages[1];

    // Detach the outgoing card into a smooth non-blocking fly-out animation
    // and immediately promote the next card so input is never blocked by RTT.
    final startOffset = _dragNotifier.value;
    _snapController.stop();
    _snapAnimation = null;
    _setDrag(Offset.zero);
    setState(() {
      _launchFlyOut(doc, startOffset, frozenBytes);
    });

    // Fork: accepting never applies Paperless' own guesses; the AI already
    // filled the fields, accept only removes the inbox tag (plus any marked
    // page deletions, sequenced in the background).
    ref
        .read(inboxNotifierProvider.notifier)
        .acceptOptimistic(doc, deletePages: marked);
  }

  void _openEditSheet(Document doc) {
    // Full page above the bottom navigation; predictive back animates it.
    Navigator.of(context, rootNavigator: true).push(
      MaterialPageRoute<void>(builder: (_) => InboxEditPage(document: doc)),
    );
  }
}

/// Fork: one type scale and one spacing rhythm for the inbox card, so sizes
/// and gaps don't drift apart. Type steps 16 / 12 / 11 come from the classic
/// modular scale (Bringhurst, The Elements of Typographic Style); every gap
/// sits on the 4-px grid.
abstract final class _CardStyle {
  static const edge = Spacing.lg; // 16: text inset from the card edge
  static const block = Spacing.sm; // 8: between blocks (title, chips, buttons)
  static const gap = Spacing.xs; // 4: between chips and tight pairs

  static TextStyle? title(BuildContext c) => Theme.of(c).textTheme.titleMedium
      ?.copyWith(fontSize: 16, fontWeight: FontWeight.w600, height: 1.25);
  static TextStyle? meta(BuildContext c) =>
      Theme.of(c).textTheme.bodySmall?.copyWith(fontSize: 12, height: 1.35);
  static TextStyle? chip(BuildContext c) => Theme.of(c).textTheme.labelSmall
      ?.copyWith(fontSize: 11, fontWeight: FontWeight.w500, height: 1.3);

  /// Shared chip box: tags and field chips are the same height.
  static const chipBorder = 1.2;
  static const chipPadV = 1.0;
}

/// Fork: Sam's layout. Everything above the button row is one big tap area
/// for paging (right half = next page, left half = previous), so the thumb
/// never has to reach the top. The info block is as tall as its content and
/// only scrolls past 60 % of the card; the page gets everything else.
/// Only the bottom row acts: pencil = quick edit, page-x = mark current page
/// for deletion (applied on accept), dates = full detail view, ✓ accepts.
class _InboxCard extends ConsumerWidget {
  const _InboxCard({
    required this.document,
    this.onAccept,
    this.onUndo,
    this.onEdit,
    this.onDetails,
    this.markedPages = const {},
    this.onToggleMark,
    this.onPageChanged,
    this.dimmed = false,
    this.interactive = true,
    this.initialPage = 1,
    this.frozenPageBytes,
  });

  final Document document;
  final VoidCallback? onAccept;

  /// Reverts the last swipe; null disables it (nothing to undo).
  final VoidCallback? onUndo;
  final VoidCallback? onEdit;

  /// Dates in the button row open the full detail view (all settings).
  final VoidCallback? onDetails;
  final Set<int> markedPages;
  final ValueChanged<int>? onToggleMark;
  final ValueChanged<int>? onPageChanged;
  final bool dimmed;
  final bool interactive;
  final int initialPage;
  final Uint8List? frozenPageBytes;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tokens = AppTokens.of(context);
    final fieldDefs = ref.watch(customFieldsProvider).valueOrNull ?? {};
    final dateFields = [
      for (final f in document.customFields)
        if (fieldDefs[f.field] case final def?
            when def.dataType == 'date' && f.value != null)
          (def.name, DateTime.tryParse(f.value.toString())),
    ];

    Widget dateLine(IconData icon, String tooltip, DateTime? d) => Tooltip(
      message: tooltip,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: tokens.inkSoft),
          const SizedBox(width: _CardStyle.gap),
          Text(
            d != null ? formatDate(d) : '—',
            // Tabular digits: every number is equally wide, so stacked
            // dates line up exactly.
            style: _CardStyle.meta(context)?.copyWith(
              color: tokens.inkSoft,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );

    final content = LayoutBuilder(
      builder: (context, box) => _PagedPreview(
        key: ValueKey(document.id),
        document: document,
        interactive: interactive && !dimmed,
        initialPage: initialPage,
        frozenPageBytes: frozenPageBytes,
        markedPages: dimmed ? const {} : markedPages,
        onToggleMark: dimmed ? null : onToggleMark,
        onPageChanged: dimmed ? null : onPageChanged,
        maxInfoHeight: box.maxHeight * 0.6,
        info: _CardInfo(
          document: document,
          maxHeight: math.max(
            0,
            box.maxHeight * 0.6 - 2 * _CardStyle.block,
          ),
        ),
        footer: dimmed
            ? null
            : (deletePageButton) => Padding(
                padding: const EdgeInsets.fromLTRB(
                  Spacing.sm,
                  0,
                  Spacing.lg,
                  Spacing.md,
                ),
                child: Row(
                  children: [
                    IconButton(
                      onPressed: onEdit,
                      tooltip: 'Bearbeiten',
                      iconSize: 28,
                      icon: Icon(
                        Icons.edit,
                        color: tokens.stamp.withValues(alpha: 0.85),
                      ),
                    ),
                    deletePageButton,
                    Expanded(
                      child: InkWell(
                        onTap: onDetails,
                        borderRadius: BorderRadius.circular(Radii.md),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            vertical: Spacing.sm,
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              dateLine(
                                Icons.description_outlined,
                                'Dokumentdatum',
                                document.created,
                              ),
                              for (final (name, d) in dateFields)
                                dateLine(Icons.priority_high, name, d),
                            ],
                          ),
                        ),
                      ),
                    ),
                    IconButton(
                      onPressed: onUndo,
                      tooltip: 'Rückgängig',
                      iconSize: 28,
                      icon: const Icon(Icons.undo),
                    ),
                    IconButton.filled(
                      onPressed: onAccept,
                      tooltip: 'Annehmen',
                      iconSize: 28,
                      padding: const EdgeInsets.all(Spacing.md),
                      icon: const Icon(Icons.check),
                    ),
                  ],
                ),
              ),
      ),
    );

    return DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.card,
        borderRadius: BorderRadius.circular(Radii.xl),
        border: Border.all(color: tokens.line, width: 1),
      ),
      child: Material(
        type: MaterialType.transparency,
        // Zero-saveLayer dimming for behind cards: a simple scrim over the card
        // avoids an expensive full-screen Opacity FBO allocation every frame.
        child: Padding(
          padding: const EdgeInsets.all(1),
          child: dimmed
              ? Stack(
                  fit: StackFit.expand,
                  children: [
                    content,
                    IgnorePointer(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: tokens.paper.withValues(alpha: 0.45),
                          borderRadius: BorderRadius.circular(Radii.xl - 1),
                        ),
                      ),
                    ),
                  ],
                )
              : content,
        ),
      ),
    );
  }
}

/// Lightweight visual shell for the 3rd card in the deck (occluded behind
/// card 2 except for a 10px top peek); avoids rasterizing a 3rd hidden PDF
/// on every drag frame while its PDF still prefetches in the background.
class _DeckDepthCard extends StatelessWidget {
  const _DeckDepthCard();

  @override
  Widget build(BuildContext context) {
    final tokens = AppTokens.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Color.alphaBlend(
          tokens.paper.withValues(alpha: 0.45),
          tokens.card,
        ),
        borderRadius: BorderRadius.circular(Radii.xl),
        border: Border.all(color: tokens.line, width: 1),
      ),
    );
  }
}

/// Cached cap-height / baseline offsets and type length for [_CardInfo]'s
/// sideways type rule.
final _ruleMetricCache = <String, (double, double, double)>{};

/// Document type written sideways along the left edge; next to it the title,
/// "Kategorie / Absender", then non-date custom fields and finally the tags.
/// Inbox tags are left out (redundant here); dates live in the button row.
class _CardInfo extends ConsumerWidget {
  const _CardInfo({required this.document, required this.maxHeight});

  /// Same space left and right of the sideways type.
  static const _labelGap = 10.0;

  /// The info block grows up to this much (at text scale 1) so the sideways
  /// type fits next to short details; anything longer is cut off with "…".
  static const _maxLabelLength = 140.0;

  final Document document;

  /// Visible height of the info block; the sideways type never grows it past
  /// this, or its start would sit below the scroll fold.
  final double maxHeight;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tokens = AppTokens.of(context);
    final correspondents = ref.watch(correspondentsProvider).valueOrNull ?? {};
    final docTypes = ref.watch(documentTypesProvider).valueOrNull ?? {};
    final storagePaths = ref.watch(storagePathsProvider).valueOrNull ?? {};
    final tags = ref.watch(tagsProvider).valueOrNull ?? {};
    final fieldDefs = ref.watch(customFieldsProvider).valueOrNull ?? {};

    final origin = [
      storagePaths[document.storagePath]?.name,
      correspondents[document.correspondent]?.name,
    ].whereType<String>().join(' / ');
    final docType = docTypes[document.documentType]?.name;
    final visibleTags = [
      for (final id in document.tags)
        if (tags[id] case final t? when !t.isInboxTag) t,
    ];
    final fields = [
      for (final f in document.customFields)
        if (fieldDefs[f.field] case final def?
            when f.value != null && def.dataType != 'date')
          _fieldLabel(f.value, def),
    ];

    final details = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(document.title, style: _CardStyle.title(context)),
        const SizedBox(height: _CardStyle.gap),
        Text(
          origin.isEmpty ? 'Kein Absender' : origin,
          style: _CardStyle.meta(context),
        ),
        if (fields.isNotEmpty || visibleTags.isNotEmpty) ...[
          const SizedBox(height: _CardStyle.block),
          if (fields.isNotEmpty) _PackedChips(fieldLabels: fields),
          if (fields.isNotEmpty && visibleTags.isNotEmpty)
            const SizedBox(height: _CardStyle.gap),
          if (visibleTags.isNotEmpty) _PackedChips(tags: visibleTags),
        ],
      ],
    );
    // Info inset is 10 (see _PagedPreview); without the sideways type the
    // text gets the card's normal 16.
    if (docType == null) {
      return Padding(
        padding: const EdgeInsets.only(left: _CardStyle.edge - _labelGap),
        child: details,
      );
    }

    // Sideways label in a Stack (not IntrinsicHeight, which can't measure the
    // LayoutBuilder in the tag block): it spans exactly the details' height,
    // which is at least the label's own length.
    const labelWidth = 16.0;
    final rule = Container(
      height: 1.5,
      color: tokens.inkSoft.withValues(alpha: 0.45),
    );

    final hasChips = fields.isNotEmpty || visibleTags.isNotEmpty;
    final titleStyle = _CardStyle.title(context);
    final metaStyle = _CardStyle.meta(context);
    final scaler = MediaQuery.textScalerOf(context);
    // height 1: the line box must fit the 16-px column, or descenders (the g
    // in "Vertrag") get clipped.
    final labelStyle = _CardStyle.chip(
      context,
    )?.copyWith(
      color: tokens.inkSoft,
      height: 1,
      // Text applies the system's bold setting itself; the measurement below
      // has to see it too.
      fontWeight: MediaQuery.boldTextOf(context) ? FontWeight.bold : null,
    );
    const labelPadding = EdgeInsets.symmetric(horizontal: _CardStyle.gap);
    final (top, bottom, labelLength) = _measureRuleBounds(
      docType: docType,
      hasChips: hasChips,
      titleStyle: titleStyle,
      metaStyle: metaStyle,
      labelStyle: labelStyle,
      scaler: scaler,
    );
    // Scale by the label's own factor: Android 14+ scales non-linearly, so
    // scale(140) would hardly grow at all.
    final labelSize = labelStyle?.fontSize ?? 11;
    final minLabelLength = math.min(
      labelLength,
      _maxLabelLength * scaler.scale(labelSize) / labelSize,
    );

    return Stack(
      children: [
        Padding(
          padding: const EdgeInsets.only(left: labelWidth + _labelGap),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: math.min(
                top + minLabelLength + labelPadding.horizontal + bottom,
                maxHeight,
              ),
            ),
            child: details,
          ),
        ),
        Positioned(
          // Measured on screen: centred between card edge and text (the
          // title's side bearing and the card border shift it by ~1.5).
          left: 1.5,
          top: top,
          bottom: bottom,
          width: labelWidth,
          // Rule – type – rule, turned upright: marks the info block from the
          // title to the last tag, with the type centred in the line.
          child: RotatedBox(
            quarterTurns: 3,
            child: LayoutBuilder(
              builder: (context, box) => Row(
                children: [
                  Expanded(child: rule),
                  // A Row measures non-flex children unbounded, so the type
                  // needs its own limit or it runs up over the page.
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: box.maxWidth),
                    child: Padding(
                      padding: labelPadding,
                      child: Text(
                        docType,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: labelStyle,
                      ),
                    ),
                  ),
                  Expanded(child: rule),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  static (double, double, double) _measureRuleBounds({
    required String docType,
    required bool hasChips,
    required TextStyle? titleStyle,
    required TextStyle? metaStyle,
    required TextStyle? labelStyle,
    required TextScaler scaler,
  }) {
    final scaleKey = [
      for (final style in [titleStyle, metaStyle, labelStyle])
        scaler.scale(style?.fontSize ?? 16).toStringAsFixed(2),
    ].join('/');
    final cacheKey =
        '${titleStyle?.fontFamily}|${titleStyle?.fontSize}|$scaleKey|$hasChips|${labelStyle?.fontWeight}|$docType';
    final cached = _ruleMetricCache[cacheKey];
    if (cached != null) return cached;

    const interCapHeight = 0.727; // Inter: capHeight 1490 / unitsPerEm 2048
    final titlePainter = TextPainter(
      text: TextSpan(text: 'Ag', style: titleStyle),
      textDirection: TextDirection.ltr,
      textScaler: scaler,
      maxLines: 1,
    )..layout();
    final top =
        titlePainter.computeDistanceToActualBaseline(TextBaseline.alphabetic) -
        scaler.scale(titleStyle?.fontSize ?? 16) * interCapHeight;
    titlePainter.dispose();

    double bottom = 0.0;
    if (!hasChips) {
      final metaPainter = TextPainter(
        text: TextSpan(text: 'Ag', style: metaStyle),
        textDirection: TextDirection.ltr,
        textScaler: scaler,
        maxLines: 1,
      )..layout();
      bottom =
          metaPainter.height -
          metaPainter.computeDistanceToActualBaseline(TextBaseline.alphabetic);
      metaPainter.dispose();
    }

    final labelPainter = TextPainter(
      text: TextSpan(text: docType, style: labelStyle),
      textDirection: TextDirection.ltr,
      textScaler: scaler,
      maxLines: 1,
    )..layout();
    final labelLength = labelPainter.width.ceilToDouble();
    labelPainter.dispose();

    if (_ruleMetricCache.length > 32) _ruleMetricCache.clear();
    final result = (top, bottom, labelLength);
    _ruleMetricCache[cacheKey] = result;
    return result;
  }

  static String _fieldLabel(dynamic value, CustomField def) {
    // The amount speaks for itself (sign and €), no "Betrag:" prefix.
    if (def.dataType == 'monetary') return formatMoney(value.toString());
    if (def.dataType == 'boolean') {
      return value == true ? '${def.name} ✓' : '${def.name} ✗';
    }
    final shown = displayCustomFieldValue(
      value,
      def.dataType,
      extraData: def.extraData,
    );
    return '${def.name}: $shown';
  }
}

/// Cached chip packing layout (indices into the input chip list + shared hPad).
final _packedChipsCache = <String, ({List<List<int>> lines, double space})>{};

/// Chips packed to fill the width: longest first into the first line they fit
/// (first-fit decreasing), then every chip gets the same extra padding,
/// as much as the fullest line allows (capped), to use spare width evenly.
class _PackedChips extends StatelessWidget {
  const _PackedChips({this.tags = const [], this.fieldLabels = const []});

  final List<Tag> tags;
  final List<String> fieldLabels;

  /// Inner padding (text to pill edge) and outer gap (pill to pill) are one
  /// value, so the space inside and between pills looks the same.
  static const _minSpace = 4.0;
  static const _maxSpace = 10.0;

  @override
  Widget build(BuildContext context) {
    final style = InboxTagChip.textStyle(context);
    final scaler = MediaQuery.textScalerOf(context);
    final chips = <({String label, Tag? tag})>[
      for (final label in fieldLabels) (label: label, tag: null),
      for (final tag in tags) (label: tag.name, tag: tag),
    ];
    return LayoutBuilder(
      builder: (context, box) {
        final effectiveWidth = box.maxWidth.floorToDouble();
        final packed = _packChips(chips, effectiveWidth, style, scaler);
        final lines = packed.lines;
        final space = packed.space;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var j = 0; j < lines.length; j++)
              Padding(
                padding: EdgeInsets.only(top: j == 0 ? 0 : _CardStyle.gap),
                child: Row(
                  children: [
                    // Every second line runs short-to-long, so the long
                    // pills don't all pile up on the left.
                    for (final (i, idx)
                        in (j.isOdd ? lines[j].reversed : lines[j])
                            .indexed) ...[
                      if (i > 0) SizedBox(width: space),
                      if (chips[idx].tag case final tag?)
                        InboxTagChip(tag: tag, hPad: space)
                      else
                        _FieldChip(label: chips[idx].label, hPad: space),
                    ],
                  ],
                ),
              ),
          ],
        );
      },
    );
  }

  static ({List<List<int>> lines, double space}) _packChips(
    List<({String label, Tag? tag})> chips,
    double maxWidth,
    TextStyle? style,
    TextScaler scaler,
  ) {
    // Use floor() so a layout computed for 319.6px is never reused for 319.4px.
    final cacheKey =
        '${maxWidth.floor()}|${scaler.scale(11).toStringAsFixed(2)}|'
        '${style?.fontFamily}|${chips.map((c) => c.label).join('\x1f')}';
    final cached = _packedChipsCache[cacheKey];
    if (cached != null) return cached;

    final cs = List<double>.generate(chips.length, (i) {
      final painter = TextPainter(
        text: TextSpan(text: chips[i].label, style: style),
        textDirection: TextDirection.ltr,
        textScaler: scaler,
        maxLines: 1,
      )..layout();
      final w = painter.width + 2 * InboxTagChip.borderWidth;
      painter.dispose();
      return w;
    });

    final sortedIndices = List<int>.generate(chips.length, (i) => i)
      ..sort((a, b) => cs[b].compareTo(cs[a]));

    double need(double c, int n) => c + (3 * n - 1) * _minSpace;
    var lines = <List<int>>[];
    var cores = <double>[];
    for (var count = 1; count <= chips.length; count++) {
      lines = [for (var j = 0; j < count; j++) <int>[]];
      cores = List.filled(count, 0.0);
      for (final idx in sortedIndices) {
        var j = 0;
        for (var k = 1; k < count; k++) {
          if (need(cores[k], lines[k].length) <
              need(cores[j], lines[j].length)) {
            j = k;
          }
        }
        lines[j].add(idx);
        cores[j] += cs[idx];
      }
      var fitsAll = true;
      for (var j = 0; j < count; j++) {
        if (need(cores[j], lines[j].length) > maxWidth) {
          fitsAll = false;
          break;
        }
      }
      if (fitsAll) break;
    }

    var minSpace = _maxSpace;
    for (var j = 0; j < lines.length; j++) {
      if (lines[j].isEmpty) continue;
      final s = (maxWidth - cores[j]) / (3 * lines[j].length - 1);
      if (s < minSpace) minSpace = s;
    }
    final space = minSpace.clamp(_minSpace, _maxSpace);

    if (_packedChipsCache.length > 64) _packedChipsCache.clear();
    final result = (lines: lines, space: space);
    _packedChipsCache[cacheKey] = result;
    return result;
  }
}

/// Fork: inbox tag look — outline in a softened tag colour, a faint tint
/// inside, and text that is mostly ink with a touch of the tag colour.
class InboxTagChip extends StatelessWidget {
  const InboxTagChip({super.key, required this.tag, required this.hPad});

  final Tag tag;
  final double hPad;

  static const borderWidth = _CardStyle.chipBorder;

  static TextStyle? textStyle(BuildContext context) => _CardStyle.chip(context);

  @override
  Widget build(BuildContext context) {
    final c = TagChip.colorOf(context, tag);
    return Semantics(
      label: '${tag.name} tag',
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: hPad,
          vertical: _CardStyle.chipPadV,
        ),
        decoration: BoxDecoration(
          color: TagChip.fill(c),
          border: Border.all(color: TagChip.outline(c), width: borderWidth),
          borderRadius: BorderRadius.circular(Radii.pill),
        ),
        child: Text(
          tag.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: textStyle(
            context,
          )?.copyWith(color: TagChip.textColor(context, c)),
        ),
      ),
    );
  }
}

class _FieldChip extends StatelessWidget {
  const _FieldChip({required this.label, required this.hPad});

  final String label;
  final double hPad;

  @override
  Widget build(BuildContext context) {
    final tokens = AppTokens.of(context);
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: hPad,
        vertical: _CardStyle.chipPadV,
      ),
      decoration: BoxDecoration(
        border: Border.all(color: tokens.line, width: _CardStyle.chipBorder),
        borderRadius: BorderRadius.circular(Radii.pill),
      ),
      child: Text(label, style: _CardStyle.chip(context)),
    );
  }
}

/// Page preview plus [info] below it, as one tap area: tap the right half for
/// the next page, the left half for the previous one (Tinder-style). Shows the
/// cached PDF page immediately when preloaded or undone, falling back to the
/// thumbnail while downloading.
class _PagedPreview extends ConsumerStatefulWidget {
  const _PagedPreview({
    super.key,
    required this.document,
    required this.interactive,
    required this.info,
    required this.maxInfoHeight,
    this.initialPage = 1,
    this.frozenPageBytes,
    this.markedPages = const {},
    this.onToggleMark,
    this.onPageChanged,
    this.footer,
  });

  final Document document;
  final bool interactive;
  final Widget info;
  final double maxInfoHeight;
  final int initialPage;
  final Uint8List? frozenPageBytes;
  final Set<int> markedPages;
  final ValueChanged<int>? onToggleMark;
  final ValueChanged<int>? onPageChanged;
  final Widget Function(Widget deletePageButton)? footer;

  @override
  ConsumerState<_PagedPreview> createState() => _PagedPreviewState();
}

class _PagedPreviewState extends ConsumerState<_PagedPreview> {
  final _pages = <int, Uint8List>{};
  final _imageProviders = <int, MemoryImage>{};
  int _pageCount = 0;
  late int _page = widget.initialPage;
  int _openToken = 0;
  bool _disposed = false;
  String? _listenedBaseUrl;
  int? _listenedDocId;

  @override
  void initState() {
    super.initState();
    if (widget.frozenPageBytes != null) {
      _pages[_page] = widget.frozenPageBytes!;
      _imageProviders[_page] = MemoryImage(widget.frozenPageBytes!);
    }
    _attachCacheListener();
    _hydrateFromCache();
    if (widget.interactive) {
      _open();
      DocumentPdfCache.instance.ensureMutationRecheck(
        ref.read(paperlessApiProvider),
        widget.document.id,
      );
    }
  }

  @override
  void didUpdateWidget(_PagedPreview old) {
    super.didUpdateWidget(old);
    final docChanged = old.document.id != widget.document.id;
    if (docChanged) {
      _detachCacheListener();
      _pages.clear();
      _imageProviders.clear();
      _pageCount = 0;
      _page = widget.initialPage;
      _openToken++;
      if (widget.frozenPageBytes != null) {
        _pages[_page] = widget.frozenPageBytes!;
        _imageProviders[_page] = MemoryImage(widget.frozenPageBytes!);
      }
      _attachCacheListener();
      _hydrateFromCache();
    }
    if (widget.interactive) {
      if (_pageCount == 0 || !_pages.containsKey(_page)) {
        _open();
      }
      if (docChanged || !old.interactive) {
        DocumentPdfCache.instance.ensureMutationRecheck(
          ref.read(paperlessApiProvider),
          widget.document.id,
        );
      }
    }
  }

  void _attachCacheListener() {
    final api = ref.read(paperlessApiProvider);
    _listenedBaseUrl = api.baseUrl;
    _listenedDocId = widget.document.id;
    DocumentPdfCache.instance.addListener(
      api.baseUrl,
      widget.document.id,
      _onCacheUpdated,
    );
  }

  void _detachCacheListener() {
    final url = _listenedBaseUrl;
    final id = _listenedDocId;
    if (url != null && id != null) {
      DocumentPdfCache.instance.removeListener(url, id, _onCacheUpdated);
    }
    _listenedBaseUrl = null;
    _listenedDocId = null;
  }

  void _onCacheUpdated() {
    if (_disposed || !mounted) return;
    if (widget.frozenPageBytes != null) return;
    final url = _listenedBaseUrl;
    final id = _listenedDocId;
    if (url == null || id == null) return;
    final snap = DocumentPdfCache.instance.peek(url, id);
    // C3 / R2: Cache was invalidated (e.g. after deletePages or Celery re-check).
    // Always supersede any in-flight _open() via _openToken and reload whenever
    // interactive, even if _pageCount was still 0 while downloading.
    if (snap == null) {
      final hadData = _pageCount != 0 || _pages.isNotEmpty;
      _pages.clear();
      _imageProviders.clear();
      _pageCount = 0;
      _page = 1;
      if (hadData) {
        setState(() {});
      }
      if (widget.interactive) {
        unawaited(_open());
      }
      return;
    }

    final hadPage = _pages.containsKey(_page);
    final oldCount = _pageCount;
    _hydrateFromCache(baseUrl: url);
    if (!hadPage && _pages.containsKey(_page) || oldCount != _pageCount) {
      setState(() {});
    } else if (widget.interactive) {
      // Rebuild to reflect awaitingServerMutation status on deletePageButton (R1).
      setState(() {});
    }
  }

  /// Synchronously populates pages & pageCount from [DocumentPdfCache] so
  /// preloaded cards and undone cards render their PDF on frame 0 (0ms).
  void _hydrateFromCache({String? baseUrl}) {
    final url = baseUrl ?? _listenedBaseUrl ?? ref.read(paperlessApiProvider).baseUrl;
    final snap = DocumentPdfCache.instance.peek(url, widget.document.id);
    if (snap == null || snap.isNonPdf) return;
    _pageCount = snap.pageCount;
    if (_page > _pageCount && _pageCount > 0) {
      _page = _pageCount;
    }
    for (final entry in snap.pages.entries) {
      _pages[entry.key] = entry.value;
      _imageProviders[entry.key] = MemoryImage(entry.value);
    }
  }

  MemoryImage _providerFor(int page, Uint8List bytes) {
    final existing = _imageProviders[page];
    if (existing != null && identical(existing.bytes, bytes)) return existing;
    final created = MemoryImage(bytes);
    _imageProviders[page] = created;
    return created;
  }

  Future<void> _open() async {
    if (_disposed || !mounted) return;
    final token = ++_openToken;
    try {
      final api = ref.read(paperlessApiProvider);
      final cache = DocumentPdfCache.instance;
      final count = await cache.ensureOpened(api, widget.document.id);
      if (_disposed || token != _openToken || count == 0) return;
      if (_pageCount != count) {
        setState(() => _pageCount = count);
      }
      await _show(_page.clamp(1, count), token: token);
      if (_disposed || token != _openToken) return;
      // Pre-render pages 2..3 in background (serialized cleanly in cache).
      for (var page = 2; page <= count && page <= 3; page++) {
        unawaited(_preloadPage(page, token: token));
      }
    } on Exception {
      // Thumbnail stays; paging just isn't available for this document.
    }
  }

  Future<void> _preloadPage(int page, {required int token}) async {
    if (_disposed || token != _openToken || _pages.containsKey(page)) return;
    final api = ref.read(paperlessApiProvider);
    final bytes = await DocumentPdfCache.instance.renderPage(
      api,
      widget.document.id,
      page,
      priority: false,
    );
    if (_disposed || token != _openToken || bytes == null) return;
    _pages[page] = bytes;
    final provider = _providerFor(page, bytes);
    if (mounted) {
      unawaited(precacheImage(provider, context));
    }
  }

  Future<void> _show(int page, {int? token}) async {
    final activeToken = token ?? _openToken;
    if (_pageCount == 0 || page < 1 || page > _pageCount) return;
    var bytes = _pages[page];
    if (bytes == null) {
      final api = ref.read(paperlessApiProvider);
      bytes = await DocumentPdfCache.instance.renderPage(
        api,
        widget.document.id,
        page,
        priority: true,
      );
      if (_disposed || activeToken != _openToken || bytes == null) return;
      _pages[page] = bytes;
    }

    final provider = _providerFor(page, bytes);
    if (mounted) {
      // M3: Ensure the target page is decoded into ImageCache before swapping
      // `_page`, preventing blank flashes even if ImageCache was evicted.
      await precacheImage(provider, context);
      if (!_disposed && activeToken == _openToken) {
        setState(() => _page = page);
        widget.onPageChanged?.call(page);
      }
    }
    if (page < _pageCount) unawaited(_preloadPage(page + 1, token: activeToken));
  }

  @override
  void deactivate() {
    _detachCacheListener();
    super.deactivate();
  }

  @override
  void activate() {
    super.activate();
    _attachCacheListener();
  }

  @override
  void dispose() {
    _disposed = true;
    _detachCacheListener();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = AppTokens.of(context);
    final api = ref.watch(paperlessApiProvider);
    final count = _pageCount > 0 ? _pageCount : 1;
    final hasPdf = _pageCount > 0;
    final awaitingMutation = DocumentPdfCache.instance.isAwaitingServerMutation(
      api.baseUrl,
      widget.document.id,
    );
    final isMarked = widget.markedPages.contains(_page);
    final canToggleMark =
        widget.onToggleMark != null &&
        hasPdf &&
        !awaitingMutation &&
        count > 1 &&
        (isMarked || widget.markedPages.length < count - 1);
    final bytes = _pages[_page];
    final ImageProvider imageProvider = bytes != null
        ? _providerFor(_page, bytes)
        : CachedNetworkImageProvider(
            api.thumbnailUrl(widget.document.id),
            headers: {'Authorization': api.authToken},
          );

    const topImageRadius = BorderRadius.vertical(
      top: Radius.circular(Radii.xl - 1),
    );
    final Widget paperImage = bytes != null
        ? OpaqueDocumentPaperImage(
            image: imageProvider,
            fit: BoxFit.fitWidth,
            alignment: Alignment.topCenter,
            borderRadius: topImageRadius,
          )
        : ClipRRect(
            borderRadius: topImageRadius,
            child: DocumentPaper(
              child: CachedNetworkImage(
                imageUrl: api.thumbnailUrl(widget.document.id),
                httpHeaders: {'Authorization': api.authToken},
                fit: BoxFit.fitWidth,
                alignment: Alignment.topCenter,
                errorWidget: (_, __, ___) => Icon(
                  Icons.description_outlined,
                  size: 56,
                  color: tokens.inkSoft,
                ),
              ),
            ),
          );

    final deleteButton = IconButton(
      onPressed: canToggleMark ? () => widget.onToggleMark!(_page) : null,
      tooltip: awaitingMutation
          ? 'PDF wird auf dem Server aktualisiert…'
          : (isMarked ? 'Seite behalten' : 'Seite zum Löschen markieren'),
      iconSize: 28,
      color: tokens.stamp.withValues(alpha: 0.85),
      icon: isMarked
          ? const Icon(Icons.restore_page_outlined)
          : SizedBox(
              width: 28,
              height: 28,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  const Icon(Icons.insert_drive_file_outlined),
                  Transform.translate(
                    offset: const Offset(0, 3),
                    child: const Icon(Icons.close, size: 13),
                  ),
                ],
              ),
            ),
    );

    final preview = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: widget.interactive && count > 1
          ? (d) => _show(
              d.localPosition.dx > context.size!.width / 2
                  ? _page + 1
                  : _page - 1,
            )
          : null,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: InboxDocumentZoom(
              fitToImageHeight: true,
              image: imageProvider,
              enabled: widget.interactive,
              fit: BoxFit.fitWidth,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  // Rendered PDFs use OpaqueDocumentPaperImage (zero saveLayer).
                  paperImage,
                  if (isMarked)
                    Positioned.fill(
                      child: IgnorePointer(
                        child: ColoredBox(
                          color: tokens.paper.withValues(alpha: 0.65),
                          child: Center(
                            child: Container(
                              margin: const EdgeInsets.symmetric(
                                horizontal: Spacing.lg,
                              ),
                              padding: const EdgeInsets.symmetric(
                                horizontal: Spacing.lg,
                                vertical: Spacing.md,
                              ),
                              decoration: BoxDecoration(
                                color: tokens.card,
                                borderRadius: BorderRadius.circular(Radii.md),
                                border: Border.all(color: tokens.line),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.delete_outline,
                                    size: 18,
                                    color: tokens.stamp,
                                  ),
                                  const SizedBox(width: Spacing.sm),
                                  Flexible(
                                    child: Text(
                                      'Wird beim Annehmen gelöscht',
                                      style: _CardStyle.meta(
                                        context,
                                      )?.copyWith(color: tokens.ink),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  if (count > 1)
                    Positioned(
                      top: Spacing.sm,
                      left: Spacing.sm,
                      right: Spacing.sm,
                      child: Row(
                        children: [
                          for (var i = 1; i <= count; i++)
                            Expanded(
                              child: Container(
                                height: 4,
                                margin: const EdgeInsets.symmetric(
                                  horizontal: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: widget.markedPages.contains(i)
                                      ? tokens.stamp.withValues(
                                          alpha: i == _page ? 0.9 : 0.45,
                                        )
                                      : tokens.ink.withValues(
                                          alpha: i == _page ? 0.54 : 0.15,
                                        ),
                                  borderRadius: BorderRadius.circular(2),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ),
          ConstrainedBox(
            // Full width: a block with only short lines would shrink and end
            // up centred in the card.
            constraints: BoxConstraints(
              minWidth: double.infinity,
              maxHeight: widget.maxInfoHeight,
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(
                _CardInfo._labelGap,
                _CardStyle.block,
                _CardStyle.edge,
                _CardStyle.block,
              ),
              child: widget.info,
            ),
          ),
        ],
      ),
    );

    return Column(
      children: [
        Expanded(child: preview),
        if (widget.footer != null) widget.footer!(deleteButton),
      ],
    );
  }
}

class _EmptyInbox extends ConsumerWidget {
  const _EmptyInbox({required this.canUndo});

  final bool canUndo;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tokens = AppTokens.of(context);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const StampChip(label: 'ALL CAUGHT UP', rotated: true),
          const SizedBox(height: Spacing.lg),
          Text(
            'Nothing to sort',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: Spacing.xs),
          Text(
            'New documents land here first.',
            style: Theme.of(
              context,
            ).textTheme.bodyMedium?.copyWith(color: tokens.inkSoft),
          ),
          const SizedBox(height: Spacing.lg),
          TextButton.icon(
            onPressed: () => GoRouter.of(context).go('/scan'),
            icon: const Icon(Icons.document_scanner_outlined, size: 18),
            label: const Text('Scan something'),
          ),
          if (canUndo)
            TextButton.icon(
              onPressed: () => _undoLastSwipe(ref),
              icon: const Icon(Icons.undo, size: 18),
              label: const Text('Letzten Swipe rückgängig'),
            ),
        ],
      ),
    );
  }
}

class _StackSkeleton extends StatelessWidget {
  const _StackSkeleton();

  @override
  Widget build(BuildContext context) {
    final tokens = AppTokens.of(context);
    Widget bar(double w) => Container(
      height: 14,
      width: w,
      decoration: BoxDecoration(
        color: tokens.line,
        borderRadius: BorderRadius.circular(Radii.sm),
      ),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Spacing.xl,
        Spacing.sm,
        Spacing.xl,
        Spacing.lg,
      ),
      child: Card(
        child: Padding(
          padding: const EdgeInsets.all(Spacing.lg),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: SizedBox(
                  width: double.infinity,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: tokens.paper,
                      borderRadius: BorderRadius.circular(Radii.md),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: Spacing.lg),
              bar(220),
              const SizedBox(height: Spacing.sm),
              bar(140),
              const SizedBox(height: Spacing.lg),
            ],
          ),
        ),
      ),
    );
  }
}

class _ErrorPanel extends StatelessWidget {
  const _ErrorPanel({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(Spacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.cloud_off,
              size: 48,
              color: Theme.of(context).colorScheme.error,
            ),
            const SizedBox(height: Spacing.lg),
            Text(
              'Failed to load inbox',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: Spacing.sm),
            Text(
              message,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: Spacing.lg),
            FilledButton.tonal(onPressed: onRetry, child: const Text('Retry')),
          ],
        ),
      ),
    );
  }
}
