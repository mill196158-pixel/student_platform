import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:student_platform/src/data/academic_context_service.dart';
import 'package:student_platform/src/ui/info/info_screen.dart';
import 'package:student_platform/src/ui/info/reference_service.dart';
import 'package:student_platform/src/ui/info/subject_info_screen.dart';
import 'package:student_platform/src/ui/info/useful_subject.dart';
import 'package:student_platform/src/ui/info/vacancy_service.dart';
import 'package:student_platform/src/ui/shared/student_section_headers.dart';
import 'package:student_ui/student_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

const _fixtureOwner = 'base-popup-ios-qa';
const _sections = ['Предметы', 'Справка', 'Вакансии'];
const _subjectTitle = 'Гидравлика и надёжность инженерных систем водоснабжения';
const _subjectDescription = 'Тестовое описание учебной дисциплины.';
const _fixtureSubject = UsefulSubject(
  id: 'a42827a6-6307-47fe-a851-173fbd759ac7',
  subjectId: 'c0a235eb-a344-4d95-a7a2-d328bfd0ec08',
  groupId: 'fixture-group',
  semesterNumber: 4,
  title: _subjectTitle,
  controlForm: 'Экзамен',
  description: _subjectDescription,
  teacherName: '',
  teamName: '',
  teamIcon: '',
  teamGroupName: '',
);

class _FixtureReference implements ReferenceRpcClient {
  @override
  Future<dynamic> rpc(String function, {Map<String, dynamic>? params}) async {
    throw const PostgrestException(
      message: 'Could not find the function public.get_my_reference_bundle',
      code: 'PGRST202',
    );
  }
}

class _FixtureVacancies implements VacancyRpcClient {
  @override
  Future<dynamic> rpc(String function, {Map<String, dynamic>? params}) async =>
      [];
}

InfoPlanState _fixturePlan() => InfoPlanState(
      contextData: const AcademicContext(
        userId: _fixtureOwner,
        groupId: 'fixture-group',
        groupName: 'QA-001',
        currentSemesterNumber: 4,
        hasActiveEnrollment: true,
      ),
      subjects: const [_fixtureSubject],
    );

Future<void> _initSubjectFixture() async {
  await Supabase.initialize(
    url: 'https://base-popup.fixture.invalid',
    publishableKey: 'fixture-key',
    httpClient: MockClient((request) async {
      final result = switch (request.url.path) {
        '/rest/v1/rpc/get_subject_card' => {
            'subject_id': _fixtureSubject.subjectId,
            'subject_offering_id': _fixtureSubject.id,
            'canonical_name': _subjectTitle,
            'description': _subjectDescription,
            'section_order': ['description'],
          },
        _ => [],
      };
      return http.Response(jsonEncode(result), 200,
          headers: {'content-type': 'application/json'}, request: request);
    }),
    authOptions: const FlutterAuthClientOptions(
      autoRefreshToken: false,
      detectSessionInUri: false,
      localStorage: EmptyLocalStorage(),
    ),
  );
}

Future<void> _capture(GlobalKey boundary, String name) async {
  final paint =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final raster = await paint.toImage(pixelRatio: 1);
  try {
    final png = (await raster.toByteData(format: ui.ImageByteFormat.png))!;
    final docs = await getApplicationDocumentsDirectory();
    final folder =
        await Directory('${docs.path}/base-schedule-popup-qa').create();
    await File('${folder.path}/$name.png').writeAsBytes(
      png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
    );
  } finally {
    raster.dispose();
  }
}

Widget _workspace(GlobalKey boundary, Completer<InfoPlanState> plan,
        ValueNotifier<int> active,
        {required bool narrow, required Brightness brightness}) =>
    MaterialApp(
      theme: ProductTheme.build(brightness: brightness),
      debugShowCheckedModeBanner: false,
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
                    size: size,
                    textScaler: TextScaler.linear(narrow ? 1.5 : 1)),
                child: child!,
              ),
            ),
          ),
        );
      },
      home: ValueListenableBuilder<int>(
        valueListenable: active,
        builder: (_, index, tabs) => StudentWorkspaceFrame(
          index: index,
          onSelected: (selected) => active.value = selected,
          child: tabs!,
        ),
        child: ValueListenableBuilder<int>(
          valueListenable: active,
          builder: (_, index, __) => IndexedStack(index: index, children: [
            const Center(child: Text('Тестовая главная')),
            InfoScreen(
              debugUserId: _fixtureOwner,
              planLoader: () => plan.future,
              vacancyService: VacancyService(
                rpcClient: _FixtureVacancies(),
                currentUserId: () => _fixtureOwner,
              ),
              referenceService: ReferenceService(
                rpcClient: _FixtureReference(),
                currentUserId: () => _fixtureOwner,
              ),
            ),
            const Center(child: Text('Тестовые команды')),
            Column(children: [
              StudentScheduleHeader(
                title: 'Расписание',
                subtitle: 'Тестовый день',
                day: DateTime(2026, 11, 29),
                eventColors: (_) => const [],
                onDatePicked: (_) {},
                menuBuilder: (_) =>
                    StudentScheduleMenu(weekMode: false, onSelected: (_) {}),
              ),
              const Expanded(child: Center(child: Text('Тестовое расписание'))),
            ]),
            const Center(child: Text('Тестовый профиль')),
          ]),
        ),
      ),
    );

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  if (!Platform.isIOS) return;

  for (final (mode, narrow, brightness) in [
    ('standard-light', false, Brightness.light),
    ('narrow-light-150pct', true, Brightness.light),
    ('narrow-dark-150pct', true, Brightness.dark),
  ]) {
    testWidgets(
        'Base is a compact Schedule-style popup from bottom navigation: $mode',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      InfoScreen.debugClearMemoryCache();
      await _initSubjectFixture();
      addTearDown(() => Supabase.instance.dispose());
      final boundary = GlobalKey();
      final active = ValueNotifier(0);
      final plan = Completer<InfoPlanState>();
      addTearDown(() {
        if (!plan.isCompleted) plan.complete(_fixturePlan());
        active.dispose();
      });
      await tester.pumpWidget(_workspace(boundary, plan, active,
          narrow: narrow, brightness: brightness));
      await tester.pump();

      Future<void> frames() async {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
      }

      Future<void> tab(String label, int index) async {
        final nav = find.byType(StudentBottomNav);
        final button =
            find.descendant(of: nav, matching: find.text(label)).hitTestable();
        expect(button, findsOneWidget);
        await tester.tap(button);
        await frames();
        expect(tester.widget<StudentBottomNav>(nav).currentIndex, index);
      }

      Finder popupWithin(Finder header) => find.descendant(
          of: header,
          matching:
              find.byWidgetPredicate((widget) => widget is PopupMenuButton));
      Finder row(String title) => find
          .ancestor(
              of: find.text(title).hitTestable(),
              matching:
                  find.byWidgetPredicate((widget) => widget is PopupMenuItem))
          .hitTestable();
      void notClipped(Finder text) {
        final paragraph = tester.renderObject<RenderParagraph>(text);
        expect(paragraph.didExceedMaxLines, isFalse,
            reason: '$text must be readable');
      }

      // Reference geometry is from the production Schedule header/menu widget.
      await tab('Расписание', 3);
      final scheduleHeader = find.byType(StudentScheduleHeader);
      final scheduleMenu = popupWithin(scheduleHeader).hitTestable();
      expect(scheduleMenu, findsOneWidget);
      final scheduleAnchor = tester.getRect(scheduleMenu);
      final scheduleModel =
          tester.widget<PopupMenuButton<dynamic>>(scheduleMenu);
      await tester.tap(scheduleMenu);
      await frames();
      expect(row('По дням'), findsOneWidget);
      final scheduleSelected = find.descendant(
          of: row('По дням'),
          matching: find.byIcon(Icons.check_circle_rounded));
      expect(scheduleSelected, findsOneWidget);
      final scheduleRow = tester.getRect(row('По дням'));
      await _capture(boundary, '$mode-schedule-menu-reference');
      // Dismiss via the separate active popup route, not an underlying toolbar tap.
      final nav = tester.state<NavigatorState>(find.byType(Navigator));
      nav.pop();
      await frames();

      await tab('База', 1);
      final header = find.byType(StudentInfoHeader);
      final headerContext = tester.element(header);
      expect(Theme.of(headerContext).brightness, brightness);
      expect(
          MediaQuery.textScalerOf(headerContext).scale(20), narrow ? 30 : 20);
      if (narrow) expect(MediaQuery.sizeOf(headerContext).width, 320);
      final title = find.descendant(of: header, matching: find.text('База'));
      final headerTexts =
          find.descendant(of: header, matching: find.byType(Text));
      expect(tester.widgetList<Text>(headerTexts).map((widget) => widget.data),
          ['База']);
      expect(title.hitTestable(), findsOneWidget);
      notClipped(title);
      expect(find.text('учебный план'), findsNothing);
      expect(find.text('Справочный раздел'), findsNothing);
      for (final option in _sections) {
        expect(find.text(option), findsNothing);
      }
      expect(find.byType(SegmentedButton<dynamic>), findsNothing);
      expect(find.descendant(of: header, matching: find.byType(Icon)),
          findsNWidgets(3));
      final baseIcon = find.descendant(
          of: header, matching: find.byIcon(Icons.auto_stories_outlined));
      expect(baseIcon, findsOneWidget);
      expect(tester.getRect(baseIcon).right, lessThan(tester.getRect(title).left));
      final info = find.byTooltip('Информация').hitTestable();
      final menu = popupWithin(header).hitTestable();
      expect(info, findsOneWidget);
      expect(menu, findsOneWidget);
      expect(
          find.descendant(
              of: menu, matching: find.byIcon(Icons.more_horiz_rounded)),
          findsOneWidget);
      final menuRect = tester.getRect(menu);
      final infoRect = tester.getRect(info);
      expect(menuRect.size, const Size.square(48));
      expect(infoRect.size, const Size.square(48));
      expect(infoRect.right, lessThanOrEqualTo(menuRect.left));
      expect(tester.getRect(title).right, lessThanOrEqualTo(infoRect.left));
      expect(infoRect.center.dy, closeTo(menuRect.center.dy, .5));
      expect(menuRect.right, closeTo(scheduleAnchor.right, .5));
      final model = tester.widget<PopupMenuButton<dynamic>>(menu);
      expect(model.tooltip, 'Разделы базы');
      expect(model.position, scheduleModel.position);
      expect(model.offset, scheduleModel.offset);
      expect(model.constraints?.minWidth, scheduleModel.constraints?.minWidth);
      await _capture(boundary, '$mode-base-header');

      Future<void> select(String next, String current,
          {bool capture = false}) async {
        await tester.tap(menu);
        await frames();
        expect(find.byType(BottomSheet), findsNothing,
            reason: 'The rightmost control opens a Schedule-style popup');
        final rows = _sections.map(row).toList();
        for (final option in rows) {
          expect(option, findsOneWidget);
        }
        final positions = rows.map((item) => tester.getRect(item)).toList();
        expect(positions[0].top, lessThan(positions[1].top));
        expect(positions[1].top, lessThan(positions[2].top));
        for (var i = 0; i < rows.length; i++) {
          final option = rows[i];
          final label = _sections[i];
          final rect = positions[i];
          final selected = find.descendant(
              of: option, matching: find.byIcon(Icons.check_circle_rounded));
          expect(selected, label == current ? findsOneWidget : findsNothing);
          notClipped(find.descendant(of: option, matching: find.text(label)));
          expect(rect.right, closeTo(scheduleRow.right, 12));
          expect(rect.height, greaterThanOrEqualTo(48));
        }
        if (capture) await _capture(boundary, '$mode-base-popup');
        final selection = tester.getRect(row(next));
        await tester.tapAt(
            Offset(selection.left + selection.width * .8, selection.center.dy));
        await frames();
        expect(row(next), findsNothing);
      }

      await select('Справка', 'Предметы', capture: true);
      expect(find.text('Справочная информация').hitTestable(), findsOneWidget);
      expect(plan.isCompleted, isFalse);
      await _capture(boundary, '$mode-base-reference');
      await select('Вакансии', 'Справка');
      expect(find.text('Вакансии пока пусты').hitTestable(), findsOneWidget);
      expect(plan.isCompleted, isFalse);
      await _capture(boundary, '$mode-base-jobs');
      await select('Предметы', 'Вакансии');
      plan.complete(_fixturePlan());
      await tester.pumpAndSettle();
      final subject = find.byType(InfoSubjectCard);
      expect(subject, findsOneWidget);
      await tester.ensureVisible(subject);
      await tester.pumpAndSettle();
      expect(subject.hitTestable(), findsOneWidget);
      final subjectTitle =
          find.descendant(of: subject, matching: find.text(_subjectTitle));
      notClipped(subjectTitle);
      final paragraph = tester.renderObject<RenderParagraph>(subjectTitle);
      for (final word in RegExp(r'\S+').allMatches(_subjectTitle)) {
        final lines = paragraph.getBoxesForSelection(TextSelection(
            baseOffset: word.start, extentOffset: word.end));
        expect(lines.map((box) => box.top).toSet(), hasLength(1),
            reason: 'Keep ${word.group(0)} together');
      }
      await _capture(boundary, '$mode-base-subjects');

      await tester.tap(subject.hitTestable());
      await tester.pumpAndSettle();
      final detail = find.byType(SubjectInfoScreen);
      expect(detail, findsOneWidget);
      final subjectDetail = tester.widget<SubjectInfoScreen>(detail);
      expect(subjectDetail.subjectOfferingId, _fixtureSubject.id);
      expect(subjectDetail.semesterNumber, _fixtureSubject.semesterNumber);
      expect(find.text(_subjectTitle).hitTestable(), findsWidgets);
      await _capture(boundary, '$mode-base-subject-detail');
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(detail, findsNothing);
      expect(subject.hitTestable(), findsOneWidget);
      expect(
          tester
              .widget<StudentBottomNav>(find.byType(StudentBottomNav))
              .currentIndex,
          1);
      await select('Предметы', 'Предметы');
      expect(subject.hitTestable(), findsOneWidget);

      await tester.tap(info);
      await tester.pumpAndSettle();
      expect(find.text('Что внутри раздела').hitTestable(), findsOneWidget);
      await _capture(boundary, '$mode-base-information');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      debugPrint('IOS_BASE_SCHEDULE_POPUP_ORDER_GEOMETRY_AND_INFO_OK $mode');
    });
  }
}
