import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:paperless_go/features/annotate/annotate_screen.dart';

void main() {
  testWidgets('a finger drag draws and commits a stroke (C1 regression)', (
    tester,
  ) async {
    final png = Uint8List.fromList(
      img.encodePng(img.Image(width: 200, height: 300)),
    );
    const channel = MethodChannel('com.ventoux.paperlessgo/pdf_renderer');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (call) async {
        switch (call.method) {
          case 'getPageCount':
            return 1;
          case 'renderPage':
            return {'bytes': png, 'width': 200, 'height': 300};
          case 'renderPages':
            return [png];
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );

    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          home: AnnotateScreen(pdfPath: '/x.pdf', title: 'Test PDF'),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final gesture = await tester.startGesture(const Offset(400, 250));
    for (var i = 0; i < 20; i++) {
      await gesture.moveBy(const Offset(6, 3));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await gesture.up();
    await tester.pumpAndSettle();

    final undo = tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, Icons.undo).first,
    );
    expect(undo.onPressed, isNotNull, reason: 'stroke must be committed');
  });

  testWidgets('failed lazy page render shows retry instead of endless spinner (M8)', (
    tester,
  ) async {
    final png = Uint8List.fromList(
      img.encodePng(img.Image(width: 200, height: 300)),
    );
    var failPage1 = true;
    const channel = MethodChannel('com.ventoux.paperlessgo/pdf_renderer');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (call) async {
        switch (call.method) {
          case 'getPageCount':
            return 2;
          case 'renderPage':
            final pageIdx = (call.arguments as Map)['pageIndex'] as int;
            if (pageIdx == 1 && failPage1) {
              throw PlatformException(
                code: 'RENDER_ERROR',
                message: 'corrupt page',
              );
            }
            return {'bytes': png, 'width': 200, 'height': 300};
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );

    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          home: AnnotateScreen(pdfPath: '/x.pdf', title: 'Test PDF'),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.chevron_right));
    await tester.pumpAndSettle();

    expect(find.text('Retry'), findsOneWidget);
    failPage1 = false;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('Retry'), findsNothing);
    expect(find.byType(Image), findsOneWidget);
  });
}
