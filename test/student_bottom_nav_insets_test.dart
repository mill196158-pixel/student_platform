import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:student_ui/student_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    final font = FontLoader('packages/student_ui/WorkspaceSans')
      ..addFont(rootBundle
          .load('packages/student_ui/assets/fonts/NotoSans-Regular.ttf'));
    final icons = FontLoader('MaterialIcons')
      ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
    await Future.wait([font.load(), icons.load()]);
  });

  for (final (bottom, expected) in [
    (0.0, 0.0),
    (8.0, 8.0),
    (16.0, 16.0),
    (18.0, 18.0),
    (24.0, 18.0),
    (34.0, 26.0),
  ]) {
    testWidgets('workspace navigation at 360x800, bottom inset $bottom',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(360, 800);
      tester.view.viewPadding = FakeViewPadding(bottom: bottom);
      tester.view.padding = FakeViewPadding(bottom: bottom);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetPadding);
      addTearDown(tester.view.resetViewPadding);
      final boundary = GlobalKey();
      int selected = 0;
      await tester.pumpWidget(RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ProductTheme.build(),
          home: StatefulBuilder(
            builder: (_, update) => StudentWorkspaceFrame(
              index: selected,
              onSelected: (next) => update(() => selected = next),
              child: const SizedBox.expand(),
            ),
          ),
        ),
      ));
      expect(tester.takeException(), isNull);
      final bar = find.byType(StudentBottomNav);
      expect(tester.getSize(bar).height, closeTo(64 + expected, .1));
      final schedule = find.text('Расписание');
      expect(schedule.hitTestable(), findsOneWidget);
      await tester.tap(schedule);
      await tester.pumpAndSettle();
      expect(selected, 3);
      final directory = Platform.environment['STUDENT_NAV_CAPTURES'];
      if (directory != null && (bottom == 0 || bottom == 16)) {
        final surface = boundary.currentContext!.findRenderObject()
            as RenderRepaintBoundary;
        await tester.runAsync(() async {
          final image = await surface.toImage(pixelRatio: 2);
          try {
            final data =
                (await image.toByteData(format: ui.ImageByteFormat.png))!;
            await Directory(directory).create(recursive: true);
            await File('$directory/nav-${bottom.toInt()}.png').writeAsBytes(
                data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
          } finally {
            image.dispose();
          }
        });
      }
      for (final item in studentBottomNavItems) {
        final label = find.text(item.label);
        final text = tester.renderObject<RenderParagraph>(label);
        expect(text.didExceedMaxLines, isFalse, reason: item.label);
        final boxes = text.getBoxesForSelection(
            TextSelection(baseOffset: 0, extentOffset: item.label.length));
        expect(boxes.map((b) => b.top).toSet(), hasLength(1),
            reason: item.label);
        expect(tester.getRect(label).bottom, lessThanOrEqualTo(800 - bottom));
      }
      expect(tester.takeException(), isNull);
    });
  }
}
