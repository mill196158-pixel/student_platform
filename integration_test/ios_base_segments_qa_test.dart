import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:student_platform/src/data/academic_context_service.dart';
import 'package:student_platform/src/ui/info/info_screen.dart';
import 'package:student_platform/src/ui/info/reference_service.dart';
import 'package:student_platform/src/ui/info/vacancy_service.dart';
import 'package:student_platform/src/ui/schedule/models/lesson.dart';
import 'package:student_platform/src/ui/schedule/models/schedule_group_action_event.dart';
import 'package:student_platform/src/ui/schedule/schedule_screen.dart';
import 'package:student_platform/src/ui/shared/student_section_headers.dart';
import 'package:student_ui/student_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

const _fixtureOwner = 'student-ios-base-segments-qa';

class _MissingReferenceRpc implements ReferenceRpcClient {
  @override
  Future<dynamic> rpc(String function, {Map<String, dynamic>? params}) async {
    throw const PostgrestException(
      message: 'Could not find the function public.get_my_reference_bundle',
      code: 'PGRST202',
    );
  }
}

class _EmptyVacancyRpc implements VacancyRpcClient {
  @override
  Future<dynamic> rpc(String function, {Map<String, dynamic>? params}) async =>
      [];
}

class _EmptySchedule implements ScheduleRepository {
  @override
  Future<List<Lesson>> loadMonth(DateTime anchor,
          {bool strict = false}) async =>
      [];

  @override
  Future<List<ScheduleAssignment>> loadMonthAssignments(
          DateTime anchor) async =>
      [];

  @override
  Future<List<ScheduleGroupActionEvent>> loadMonthGroupActions(
          DateTime anchor) async =>
      [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

InfoPlanState _emptyPlan() => InfoPlanState(
      contextData: const AcademicContext(
        userId: _fixtureOwner,
        groupId: 'fixture-group',
        groupName: 'QA-001',
        hasActiveEnrollment: true,
      ),
      subjects: const [],
    );

Future<void> _capture(GlobalKey boundary, String name) async {
  final render =
      boundary.currentContext!.findRenderObject() as RenderRepaintBoundary;
  final raster = await render.toImage(pixelRatio: 1);
  try {
    final png = (await raster.toByteData(format: ui.ImageByteFormat.png))!;
    final docs = await getApplicationDocumentsDirectory();
    final folder = await Directory('${docs.path}/base-compact-qa').create();
    await File('${folder.path}/$name.png').writeAsBytes(
        png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes));
  } finally {
    raster.dispose();
  }
}

Widget _workspace(GlobalKey boundary, Widget base, {required bool narrow}) {
  var current = 1;
  final schedule = ScheduleScreen(
    subscribeRealtime: false,
    repository: _EmptySchedule(),
    now: () => DateTime(2026, 11, 28, 12),
  );
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ProductTheme.build(
        brightness: narrow ? Brightness.dark : Brightness.light),
    builder: (context, child) {
      final data = MediaQuery.of(context);
      final size = narrow ? Size(320, data.size.height) : data.size;
      return Center(
        child: SizedBox.fromSize(
          size: size,
          child: RepaintBoundary(
            key: boundary,
            child: MediaQuery(
              data: data.copyWith(
                  size: size, textScaler: TextScaler.linear(narrow ? 1.5 : 1)),
              child: child!,
            ),
          ),
        ),
      );
    },
    home: StatefulBuilder(builder: (context, setState) {
      return StudentWorkspaceFrame(
        index: current,
        onSelected: (selected) => setState(() => current = selected),
        child: IndexedStack(
          index: current,
          children: [
            const SizedBox.shrink(),
            base,
            const SizedBox.shrink(),
            if (narrow) const SizedBox.shrink() else schedule,
            const SizedBox.shrink(),
          ],
        ),
      );
    }),
  );
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  if (!Platform.isIOS) return;

  for (final narrow in [false, true]) {
    final mode = narrow ? 'narrow-dark-150pct' : 'standard-light';
    testWidgets('iOS compact Base heading and direct sections: $mode',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      InfoScreen.debugClearMemoryCache();
      final boundary = GlobalKey();
      final plan = Completer<InfoPlanState>();
      addTearDown(() {
        if (!plan.isCompleted) plan.complete(_emptyPlan());
      });
      await tester.pumpWidget(_workspace(
        boundary,
        InfoScreen(
          debugUserId: _fixtureOwner,
          planLoader: () => plan.future,
          vacancyService: VacancyService(
            rpcClient: _EmptyVacancyRpc(),
            currentUserId: () => _fixtureOwner,
          ),
          referenceService: ReferenceService(
            rpcClient: _MissingReferenceRpc(),
            currentUserId: () => _fixtureOwner,
          ),
        ),
        narrow: narrow,
      ));
      await tester.pump();

      final header = find.byType(StudentInfoHeader);
      final info = find.byTooltip('Информация').hitTestable();
      final segments = find
          .byWidgetPredicate((widget) => widget is SegmentedButton<dynamic>);
      Finder segment(String title) => find
          .descendant(
              of: segments, matching: find.widgetWithText(TextButton, title))
          .hitTestable();
      Finder navTab(String title) => find
          .descendant(
              of: find.byType(StudentBottomNav), matching: find.text(title))
          .hitTestable();
      String selected() =>
          (tester.widget<SegmentedButton<dynamic>>(segments).selected.single
                  as Enum)
              .name;

      Finder within(Finder parent, String label) =>
          find.descendant(of: parent, matching: find.text(label));
      final baseTitle = within(header, 'База');
      final baseSubtitle = within(header, 'Учебный план');
      final titleRect = tester.getRect(baseTitle);
      final subtitleRect = tester.getRect(baseSubtitle);
      final titleStyle = tester.widget<Text>(baseTitle).style;
      final subtitleStyle = tester.widget<Text>(baseSubtitle).style;
      final actionRect = tester.getRect(info);
      expect(subtitleRect.left, titleRect.left);
      expect(subtitleRect.top, closeTo(titleRect.bottom + 4, 1));
      expect(
        actionRect.center.dy,
        closeTo((titleRect.top + subtitleRect.bottom) / 2, 1),
      );
      expect(tester.getSize(info), const Size(48, 48));
      final topInset = MediaQuery.paddingOf(tester.element(header)).top;
      expect(
        tester.getSize(header).height - topInset,
        lessThanOrEqualTo(narrow ? 96 : 76),
      );
      final segmentTop = tester.getRect(segments).top;
      expect(segmentTop, closeTo(tester.getRect(header).bottom + 4, 1));
      for (final label in ['Предметы', 'Справка', 'Вакансии']) {
        final button = segment(label);
        expect(button, findsOneWidget);
        expect(tester.getSize(button).height, greaterThanOrEqualTo(44));
        final paragraph = tester.renderObject<RenderParagraph>(find.descendant(
            of: button, matching: find.byType(RichText)));
        final textLines = paragraph
            .getBoxesForSelection(
                TextSelection(baseOffset: 0, extentOffset: label.length))
            .map((box) => box.top)
            .toSet();
        expect(paragraph.didExceedMaxLines, isFalse);
        expect(textLines, hasLength(1), reason: 'Keep $label on one line');
      }
      expect(selected(), 'subjects');

      Future<void> select(String title, String name) async {
        await tester.tap(segment(title));
        await tester.pump();
        expect(selected(), name);
        expect(tester.getRect(segments).top, closeTo(segmentTop, 1));
        expect(find.text('Раздел базы'), findsNothing);
      }

      await select('Справка', 'help');
      expect(find.text('Справочная информация').hitTestable(), findsOneWidget);
      expect(plan.isCompleted, isFalse);
      await _capture(boundary, '$mode-reference');

      await select('Вакансии', 'jobs');
      expect(find.text('Вакансии пока пусты').hitTestable(), findsOneWidget);
      expect(plan.isCompleted, isFalse);
      await _capture(boundary, '$mode-jobs');

      await tester.tap(navTab(narrow ? 'Главная' : 'Расписание'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      if (!narrow) {
        expect(find.byType(ScheduleScreen).hitTestable(), findsOneWidget);
        final scheduleHeader = find.byType(StudentScheduleHeader);
        final scheduleTitle = within(scheduleHeader, 'Расписание');
        final scheduleSubtitle = within(scheduleHeader, 'Ноябрь 2026');
        final scheduleMenu =
            find.byTooltip('Действия с расписанием').hitTestable();
        expect(tester.widget<Text>(scheduleTitle).style, titleStyle);
        expect(tester.widget<Text>(scheduleSubtitle).style, subtitleStyle);
        expect(tester.getTopLeft(scheduleTitle).dx, titleRect.left);
        expect(tester.getTopLeft(scheduleSubtitle).dx, subtitleRect.left);
        expect(tester.getRect(scheduleMenu).right, actionRect.right);
        expect(tester.getSize(scheduleMenu), actionRect.size);
        await _capture(boundary, '$mode-schedule-header');
        await tester.tap(scheduleMenu);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        for (final label in ['Сегодня', 'По дням', 'По неделям']) {
          expect(find.text(label).hitTestable(), findsOneWidget);
        }
        await _capture(boundary, '$mode-schedule-reference');
        await tester.tap(find.text('По неделям'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(
            tester
                .widget<StudentScheduleMenu>(find.byType(StudentScheduleMenu))
                .weekMode,
            isTrue);
      }

      await tester.tap(navTab('База'));
      await tester.pump();
      expect(selected(), 'jobs');
      expect(find.text('Вакансии пока пусты').hitTestable(), findsOneWidget);
      await _capture(boundary, '$mode-return');

      await select('Предметы', 'subjects');
      plan.complete(_emptyPlan());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('Предметы учебного плана пока не найдены').hitTestable(),
          findsOneWidget);
      await _capture(boundary, '$mode-subjects');

      await tester.tap(info);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('Что внутри раздела').hitTestable(), findsOneWidget);
      expect(find.text('Справочный раздел'), findsOneWidget);
      expect(find.text('Выбери нужный раздел на панели под шапкой «База».'),
          findsOneWidget);
      await _capture(boundary, '$mode-info');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      debugPrint('IOS_BASE_COMPACT_SCHEDULE_STYLE_AND_DIRECT_SECTIONS_OK $mode');
    });
  }
}
