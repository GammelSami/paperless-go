import 'dart:io';
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperless_go/core/api/api_providers.dart';
import 'package:paperless_go/core/api/paperless_api.dart';
import 'package:paperless_go/core/api/server_capabilities.dart';
import 'package:paperless_go/core/models/api_response.dart';
import 'package:paperless_go/core/models/correspondent.dart';
import 'package:paperless_go/core/models/document.dart';
import 'package:paperless_go/core/models/document_type.dart';
import 'package:paperless_go/core/models/tag.dart';
import 'package:paperless_go/core/theme.dart';
import 'package:paperless_go/features/inbox/inbox_document_zoom.dart';
import 'package:paperless_go/features/inbox/inbox_screen.dart';
import 'package:paperless_go/features/upload_queue/upload_queue_notifier.dart';

import '../../test_utils/load_app_fonts.dart';

/// Set to a directory to save a PNG of every case.
final _shotDir = Platform.environment['INBOX_SHOTS'];

class _OneDocumentApi extends PaperlessApi {
  _OneDocumentApi(this.document)
    : super(Dio(BaseOptions(baseUrl: 'http://sideways.local/')));

  final Document document;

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
    count: 1,
    next: null,
    previous: null,
    results: [document],
  );

  @override
  Future<File> downloadDocumentTyped(
    int id,
    String Function(String) pathFor, {
    String? originalFileName,
  }) async => throw DioException(
    requestOptions: RequestOptions(path: 'api/documents/$id/download/'),
    type: DioExceptionType.connectionError,
  );
}

/// Like Android 14+: small text grows by the full factor, large sizes don't.
class _NonLinearScaler extends TextScaler {
  const _NonLinearScaler();

  @override
  double scale(double fontSize) => fontSize < 30 ? fontSize * 1.8 : fontSize;

  @override
  double get textScaleFactor => 1.8;
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadAppFontsOnce);

  Future<void> pumpInbox(
    WidgetTester t, {
    required String type,
    required String title,
    required String sender,
    required double textScale,
    required String shot,
    Size size = const Size(412, 915),
    TextScaler? scaler,
    bool bold = false,
    List<int> tags = const [],
  }) async {
    final tmp = Directory.systemTemp.createTempSync('inbox_type_');
    const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      pathChannel,
      (_) async => tmp.path,
    );
    addTearDown(() {
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        pathChannel,
        null,
      );
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    t.view.physicalSize = size * 2;
    t.view.devicePixelRatio = 2;
    t.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);

    final boundary = GlobalKey();
    await t.pumpWidget(
      ProviderScope(
        overrides: [
          paperlessApiProvider.overrideWithValue(
            _OneDocumentApi(
              Document(
                id: 1,
                title: title,
                tags: [1, ...tags],
                correspondent: 1,
                documentType: 1,
              ),
            ),
          ),
          tagsProvider.overrideWith(
            (ref) async => {
              1: const Tag(id: 1, name: 'I', slug: 'i', isInboxTag: true),
              2: const Tag(id: 2, name: 'Steuer', slug: 'st'),
            },
          ),
          correspondentsProvider.overrideWith(
            (ref) async => {1: Correspondent(id: 1, name: sender, slug: 's')},
          ),
          documentTypesProvider.overrideWith(
            (ref) async => {1: DocumentType(id: 1, name: type, slug: 't')},
          ),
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
          child: MaterialApp(
            theme: AppTheme.dark(),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: scaler, boldText: bold),
              child: child!,
            ),
            home: const InboxScreen(),
          ),
        ),
      ),
    );
    for (var i = 0; i < 25; i++) {
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 8)),
      );
      await t.pump(const Duration(milliseconds: 30));
    }
    // Drain CachedNetworkImage's one-time 10s cache-store cleanup timer.
    await t.pump(const Duration(seconds: 11));

    if (_shotDir case final dir?) {
      await t.runAsync(() async {
        final image =
            await (boundary.currentContext!.findRenderObject()!
                    as RenderRepaintBoundary)
                .toImage(pixelRatio: 2);
        final png = await image.toByteData(format: ui.ImageByteFormat.png);
        File('$dir/$shot.png')
          ..createSync(recursive: true)
          ..writeAsBytesSync(png!.buffer.asUint8List());
        image.dispose();
      });
    }
  }

  /// The type must stay in the info block, below the document preview.
  void expectBelowPreview(WidgetTester t, String type) {
    expect(t.takeException(), isNull, reason: 'nothing may overflow');
    final label = t.getRect(find.text(type));
    final info = t.getRect(
      find.ancestor(
        of: find.text(type),
        matching: find.byType(SingleChildScrollView),
      ),
    );
    expect(label.top, greaterThanOrEqualTo(info.top));
    expect(label.bottom, lessThanOrEqualTo(info.bottom));
    final preview = find.byType(InboxDocumentZoom);
    expect(preview, findsOneWidget);
    expect(label.top, greaterThanOrEqualTo(t.getRect(preview).bottom));
  }

  bool ellipsized(WidgetTester t, String type) => t
      .renderObject<RenderParagraph>(
        find.descendant(
          of: find.text(type),
          matching: find.byType(RichText),
        ),
      )
      .didExceedMaxLines;

  for (final scale in [1.0, 1.3]) {
    testWidgets('long type next to short details stays readable and below the '
        'page (text scale $scale)', (t) async {
      await pumpInbox(
        t,
        type: 'Lohnabrechnung',
        title: 'Bezügemitteilung 11/2026',
        sender: 'Landesamt für Besoldung und Versorgung NRW',
        textScale: scale,
        shot: 'payslip_$scale',
      );
      expectBelowPreview(t, 'Lohnabrechnung');
      expect(ellipsized(t, 'Lohnabrechnung'), isFalse);
    });
  }

  testWidgets('absurdly long type is cut off instead of growing the block', (
    t,
  ) async {
    const type = 'Allgemeine Geschäfts- und Versicherungsbedingungen 2026';
    await pumpInbox(
      t,
      type: type,
      title: 'AGB',
      sender: 'Bank',
      textScale: 1,
      shot: 'terms',
    );
    expectBelowPreview(t, type);
    expect(ellipsized(t, type), isTrue);
  });

  testWidgets('short type does not make the block taller', (t) async {
    await pumpInbox(
      t,
      type: 'Brief',
      title: 'Bescheid',
      sender: 'Landesamt für Besoldung und Versorgung Nordrhein-Westfalen',
      textScale: 1,
      shot: 'letter',
    );
    expectBelowPreview(t, 'Brief');
    final info = t.getRect(
      find.ancestor(
        of: find.text('Brief'),
        matching: find.byType(SingleChildScrollView),
      ),
    );
    // Block padding (8) below the sender line, nothing more.
    expect(info.bottom - t.getRect(find.textContaining('Landesamt')).bottom, 8);
  });

  testWidgets('short lines stay left-aligned in the card', (t) async {
    await pumpInbox(
      t,
      type: 'Brief',
      title: 'AGB',
      sender: 'Bank',
      textScale: 1,
      shot: 'short',
    );
    final info = t.getRect(
      find.ancestor(
        of: find.text('AGB'),
        matching: find.byType(SingleChildScrollView),
      ),
    );
    final card = t.getRect(find.byType(InboxDocumentZoom));
    expect(info.left, card.left);
    expect(info.width, card.width);
  });

  testWidgets('bold system font keeps the type readable', (t) async {
    await pumpInbox(
      t,
      type: 'Lohnabrechnung',
      title: 'AGB',
      sender: 'Bank',
      textScale: 1,
      bold: true,
      shot: 'bold',
    );
    expectBelowPreview(t, 'Lohnabrechnung');
    expect(ellipsized(t, 'Lohnabrechnung'), isFalse);
  });

  testWidgets('non-linear text scaling keeps the type readable', (t) async {
    await pumpInbox(
      t,
      type: 'Lohnabrechnung',
      title: 'AGB',
      sender: 'Bank',
      textScale: 1,
      scaler: const _NonLinearScaler(),
      shot: 'nonlinear',
    );
    expectBelowPreview(t, 'Lohnabrechnung');
    expect(ellipsized(t, 'Lohnabrechnung'), isFalse);
  });

  testWidgets('type stays inside the block next to tags', (t) async {
    await pumpInbox(
      t,
      type: 'Lohnabrechnung',
      title: 'AGB',
      sender: 'Bank',
      textScale: 1,
      tags: const [2],
      shot: 'tags',
    );
    expectBelowPreview(t, 'Lohnabrechnung');
    expect(ellipsized(t, 'Lohnabrechnung'), isFalse);
  });

  testWidgets('low card shortens the type instead of scrolling it away', (
    t,
  ) async {
    await pumpInbox(
      t,
      type: 'Lohnabrechnung',
      title: 'AGB',
      sender: 'Bank',
      textScale: 1.3,
      size: const Size(700, 260),
      shot: 'low',
    );
    expectBelowPreview(t, 'Lohnabrechnung');
    expect(ellipsized(t, 'Lohnabrechnung'), isTrue);
  });
}
