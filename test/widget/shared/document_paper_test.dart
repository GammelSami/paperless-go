import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:paperless_go/core/theme.dart';
import 'package:paperless_go/shared/widgets/document_paper.dart';

void main() {
  testWidgets('transparent and opaque paper keep readable ink across themes', (
    tester,
  ) async {
    final boundaryKey = GlobalKey();
    for (final dark in [false, true, false]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: dark ? AppTheme.dark() : AppTheme.light(),
          home: Center(
            child: RepaintBoundary(
              key: boundaryKey,
              child: const SizedBox(
                width: 40,
                height: 10,
                child: DocumentPaper(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(child: ColoredBox(color: Colors.transparent)),
                      Expanded(child: ColoredBox(color: Colors.black)),
                      Expanded(child: ColoredBox(color: Colors.white)),
                      Expanded(child: ColoredBox(color: Colors.blue)),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final boundary =
          boundaryKey.currentContext!.findRenderObject()!
              as RenderRepaintBoundary;
      final pixels = (await tester.runAsync(() async {
        final image = await boundary.toImage();
        final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
        image.dispose();
        return data!;
      }))!;
      Color pixel(int x) {
        final offset = (5 * 40 + x) * 4;
        return Color.fromARGB(
          pixels.getUint8(offset + 3),
          pixels.getUint8(offset),
          pixels.getUint8(offset + 1),
          pixels.getUint8(offset + 2),
        );
      }

      final paper = dark ? const Color(0xFF0D0D0D) : Colors.white;
      final ink = dark ? const Color(0xFFF2F2F2) : Colors.black;
      expect(pixel(5), paper, reason: 'Transparent paper must be flattened.');
      expect(
        pixel(15),
        ink,
        reason: 'Black document text needs contrasting ink.',
      );
      expect(
        pixel(25),
        paper,
        reason: 'Opaque and transparent pages must match.',
      );
      if (dark) {
        final blue = pixel(35);
        expect(blue.b, greaterThan(blue.g));
        expect(
          blue.g,
          greaterThan(blue.r),
          reason: 'Paperless hue correction must keep blue blue, not yellow.',
        );
      } else {
        expect(pixel(35).toARGB32(), Colors.blue.toARGB32());
      }
    }
  });

  testWidgets('OpaqueDocumentPaperImage pre-baked dark mode matches DocumentPaper', (
    tester,
  ) async {
    addTearDown(clearDarkBakedDocumentImages);
    final pngBytes = (await tester.runAsync(() async {
      final rec = ui.PictureRecorder();
      final c = Canvas(rec);
      c.drawRect(const Rect.fromLTWH(0, 0, 20, 10), Paint()..color = Colors.black);
      c.drawRect(const Rect.fromLTWH(20, 0, 20, 10), Paint()..color = Colors.white);
      final pic = rec.endRecording();
      final img = await pic.toImage(40, 10);
      final bd = await img.toByteData(format: ui.ImageByteFormat.png);
      img.dispose();
      pic.dispose();
      return bd!.buffer.asUint8List();
    }))!;
    final provider = MemoryImage(pngBytes);
    final boundaryKey = GlobalKey();

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(),
        home: Center(
          child: RepaintBoundary(
            key: boundaryKey,
            child: SizedBox(
              width: 40,
              height: 10,
              child: OpaqueDocumentPaperImage(
                image: provider,
                fit: BoxFit.fill,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.runAsync(
      () => precacheImage(provider, tester.element(find.byType(OpaqueDocumentPaperImage))),
    );
    await tester.pumpAndSettle();

    final boundary =
        boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final pixels = (await tester.runAsync(() async {
      final image = await boundary.toImage();
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      image.dispose();
      return data!;
    }))!;

    Color pixel(int x) {
      final offset = (5 * 40 + x) * 4;
      return Color.fromARGB(
        pixels.getUint8(offset + 3),
        pixels.getUint8(offset),
        pixels.getUint8(offset + 1),
        pixels.getUint8(offset + 2),
      );
    }

    expect(pixel(10), const Color(0xFFF2F2F2));
    expect(pixel(30), const Color(0xFF0D0D0D));
  });

  MemoryImage solidImage(int v, [int salt = 0]) {
    final i = img.Image(width: 20 + salt, height: 20);
    img.fill(i, color: img.ColorRgb8(v, v, v));
    return MemoryImage(Uint8List.fromList(img.encodePng(i)));
  }

  testWidgets('switching to undecoded page 2 never bakes page 1 under page 2 key (C2)', (
    tester,
  ) async {
    addTearDown(clearDarkBakedDocumentImages);
    final p1 = solidImage(0);
    final p2 = solidImage(255);
    final key = GlobalKey();
    Widget app(ImageProvider p) => MaterialApp(
      theme: AppTheme.dark(),
      home: Center(
        child: RepaintBoundary(
          key: key,
          child: SizedBox(
            width: 20,
            height: 20,
            child: OpaqueDocumentPaperImage(image: p, fit: BoxFit.fill),
          ),
        ),
      ),
    );

    await tester.pumpWidget(app(p1));
    await tester.runAsync(
      () => precacheImage(p1, tester.element(find.byType(OpaqueDocumentPaperImage))),
    );
    await tester.pumpAndSettle();

    await tester.pumpWidget(app(p2));
    await tester.runAsync(
      () => precacheImage(p2, tester.element(find.byType(OpaqueDocumentPaperImage))),
    );
    await tester.pumpAndSettle();

    final px = await tester.runAsync(() async {
      final im =
          await (key.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary)
              .toImage();
      final val = (await im.toByteData(format: ui.ImageByteFormat.rawRgba))!
          .getUint8((10 * 20 + 10) * 4);
      im.dispose();
      return val;
    });
    expect(px, 0x0D, reason: 'white page 2 must bake to 0x0D, not page 1');
  });

  testWidgets('behind card survives dark-baked LRU eviction without debugDisposed crash (H6)', (
    tester,
  ) async {
    addTearDown(clearDarkBakedDocumentImages);
    final behind = solidImage(10);
    final pages = [for (var i = 1; i <= 11; i++) solidImage(100 + i, i)];
    final active = ValueNotifier<int>(0);
    final h = ValueNotifier<double>(50);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(),
        home: Column(
          children: [
            ValueListenableBuilder(
              valueListenable: h,
              child: OpaqueDocumentPaperImage(image: behind),
              builder: (_, v, c) => SizedBox(width: 50, height: v, child: c),
            ),
            ValueListenableBuilder(
              valueListenable: active,
              builder: (_, v, __) => SizedBox(
                width: 50,
                height: 50,
                child: OpaqueDocumentPaperImage(image: pages[v]),
              ),
            ),
          ],
        ),
      ),
    );
    final ctx = tester.element(find.byType(Column).first);
    await tester.runAsync(() async {
      await precacheImage(behind, ctx);
      for (final p in pages) {
        await precacheImage(p, ctx);
      }
    });
    await tester.pumpAndSettle();

    for (var i = 0; i < pages.length; i++) {
      active.value = i;
      await tester.pump();
      await tester.pump();
    }
    h.value = 80;
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
