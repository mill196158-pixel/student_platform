import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:student_platform/src/data/academic_context_service.dart';
import 'package:student_platform/src/ui/guest/guest_surface.dart';
import 'package:student_platform/src/ui/info/info_screen.dart';
import 'package:student_platform/src/ui/info/my_vacancy_submissions_screen.dart';
import 'package:student_platform/src/ui/info/propose_vacancy_screen.dart';
import 'package:student_platform/src/ui/info/reference_service.dart';
import 'package:student_platform/src/ui/info/vacancy_service.dart';
import 'package:student_platform/src/ui/info/vacancy_submission_service.dart';
import 'package:student_ui/student_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _FakeVacancyRpc implements VacancyRpcClient {
  _FakeVacancyRpc({this.response, this.error});

  dynamic response;
  Object? error;

  @override
  Future<dynamic> rpc(String function, {Map<String, dynamic>? params}) async {
    if (error != null) throw error!;
    return response;
  }
}

class _MissingReferenceRpc implements ReferenceRpcClient {
  @override
  Future<dynamic> rpc(String function, {Map<String, dynamic>? params}) async {
    throw const PostgrestException(
      message: 'Could not find the function public.get_my_reference_bundle',
      code: 'PGRST202',
    );
  }
}

class _MissingSubmitRpc implements VacancySubmissionRpcClient {
  @override
  Future<dynamic> rpc(String function, {Map<String, dynamic>? params}) async {
    throw const PostgrestException(
      message: 'Could not find the function public.submit_vacancy',
      code: 'PGRST202',
    );
  }
}

class _CountingSubmitRpc implements VacancySubmissionRpcClient {
  int calls = 0;

  @override
  Future<dynamic> rpc(String function, {Map<String, dynamic>? params}) async {
    calls++;
    throw StateError('Invalid forms must not reach RPC');
  }
}

VacancySubmissionService _testSubmissionService() {
  return VacancySubmissionService(
    rpcClient: _MissingSubmitRpc(),
    currentUserId: () => 'user-a',
  );
}

ReferenceService _testReferenceService() {
  return ReferenceService(
    rpcClient: _MissingReferenceRpc(),
    currentUserId: () => 'user-a',
  );
}

InfoPlanState _emptyPlan() {
  return InfoPlanState(
    contextData: const AcademicContext(
      userId: 'user-a',
      groupId: 'group-1',
      groupName: 'Test',
      hasActiveEnrollment: true,
    ),
    subjects: const [],
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    InfoScreen.debugClearMemoryCache();
  });

  testWidgets(
      'phone Base opens reference and jobs while the study plan is pending',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    tester.view.padding = const FakeViewPadding(top: 59, bottom: 34);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetPadding);

    final plan = Completer<InfoPlanState>();
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(platform: TargetPlatform.iOS),
      home: InfoScreen(
        debugUserId: 'user-a',
        planLoader: () => plan.future,
        vacancyService: VacancyService(
          rpcClient: _FakeVacancyRpc(response: []),
          currentUserId: () => 'user-a',
        ),
        referenceService: _testReferenceService(),
      ),
    ));

    final menu = find.byTooltip('Разделы базы').hitTestable();
    final menuItems =
        find.byWidgetPredicate((widget) => widget is PopupMenuItem<dynamic>);
    Finder choice(String title) => find.ancestor(
          of: find.text(title).hitTestable(),
          matching: menuItems,
        );

    Future<void> select(String title, String active) async {
      final anchorBottom = tester.getRect(menu).bottom;
      await tester.tap(menu);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      for (final label in ['Предметы', 'Справка', 'Вакансии']) {
        final item = choice(label);
        expect(item, findsOneWidget);
        expect(
            find.descendant(
                of: item, matching: find.byIcon(Icons.check_circle_rounded)),
            label == active ? findsOneWidget : findsNothing);
      }
      expect(tester.getTopLeft(choice('Предметы')).dy,
          greaterThanOrEqualTo(anchorBottom));
      await tester.tap(choice(title));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(menuItems, findsNothing);
    }

    expect(menuItems, findsNothing);
    expect(find.byWidgetPredicate((widget) => widget is SegmentedButton<dynamic>),
        findsNothing);
    await select('Справка', 'Предметы');
    expect(find.text('Справочная информация').hitTestable(), findsOneWidget);
    await select('Вакансии', 'Справка');
    expect(find.text('Вакансии пока пусты').hitTestable(), findsOneWidget);
    await select('Предметы', 'Вакансии');
    plan.complete(_emptyPlan());
    await tester.pumpAndSettle();
    expect(
        find.text('Предметы учебного плана пока не найдены'), findsOneWidget);
    expect(find.text('База'), findsOneWidget);
    expect(find.text('Учебный план'), findsNothing);
    final info = find.byTooltip('Информация').hitTestable();
    expect(tester.getSize(info), const Size(48, 48));
    expect(tester.getSize(menu), const Size(48, 48));
    expect(tester.getRect(info).right, lessThanOrEqualTo(tester.getRect(menu).left));
    expect(tester.getCenter(info).dy, tester.getCenter(menu).dy);
    await tester.tap(info);
    await tester.pumpAndSettle();
    expect(find.text('Что внутри раздела'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final titleFilled in [false, true]) {
    testWidgets(
        'invalid vacancy reveals first error from footer: title=$titleFilled',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final rpc = _CountingSubmitRpc();
      await tester.pumpWidget(MaterialApp(
        theme: ProductTheme.build(brightness: Brightness.light),
        home: ProposeVacancyScreen(
            submissionService: VacancySubmissionService(
                rpcClient: rpc, currentUserId: () => 'user-a')),
      ));
      if (titleFilled) {
        await tester.enterText(find.widgetWithText(TextFormField, 'Название *'),
            'Тестовая вакансия');
      }
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();
      final submit =
          find.widgetWithText(FilledButton, 'Отправить на модерацию');
      await tester.scrollUntilVisible(submit, 250,
          scrollable: find.byType(Scrollable).first);
      await tester.ensureVisible(submit);
      await tester.pumpAndSettle();
      expect(submit.hitTestable(), findsOneWidget);
      expect(find.text('Обязательное поле').hitTestable(), findsNothing);
      await tester.tap(submit);
      await tester.pumpAndSettle();
      final firstInvalid = find.widgetWithText(
          TextFormField, titleFilled ? 'Краткое описание *' : 'Название *');
      expect(firstInvalid.hitTestable(), findsOneWidget);
      expect(tester.getRect(firstInvalid).top,
          greaterThanOrEqualTo(tester.getRect(find.byType(ListView)).top));
      final error = find.descendant(
          of: firstInvalid, matching: find.text('Обязательное поле'));
      expect(error, findsOneWidget);
      expect(tester.getRect(error).bottom,
          lessThanOrEqualTo(tester.getRect(find.byType(ListView)).bottom));
      expect(rpc.calls, 0);
      expect(tester.takeException(), isNull);
    });
  }

  for (final size in [
    const Size(320, 568),
    const Size(834, 1112),
    const Size(1440, 900)
  ]) {
    testWidgets(
        'vacancy form remains reachable with large text and keyboard at $size',
        (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(MaterialApp(
        theme: ProductTheme.build(brightness: Brightness.dark),
        home: MediaQuery(
          data: MediaQueryData(
              size: size,
              textScaler: TextScaler.linear(1.5),
              viewInsets: const EdgeInsets.only(bottom: 280)),
          child:
              ProposeVacancyScreen(submissionService: _testSubmissionService()),
        ),
      ));
      await tester.pump();
      expect(
          tester.getSize(find.byType(ListView)).width, lessThanOrEqualTo(680));
      await tester.scrollUntilVisible(find.text('Название *'), 160,
          scrollable: find.byType(Scrollable).first);
      await tester.enterText(find.widgetWithText(TextFormField, 'Название *'),
          'Тестовая вакансия');
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
          find.byKey(const ValueKey('employment-null')), 220,
          scrollable: find.byType(Scrollable).first);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('employment-null')));
      await tester.pumpAndSettle();
      final longest = VacancyEmploymentType.values
          .reduce((a, b) => a.labelRu.length >= b.labelRu.length ? a : b);
      await tester.scrollUntilVisible(find.text(longest.labelRu), 100,
          scrollable: find.byType(Scrollable).last);
      await tester.tap(find.text(longest.labelRu).hitTestable());
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('employment-$longest')), findsOneWidget);
      await tester.scrollUntilVisible(find.text('Телефон'), 220,
          scrollable: find.byType(Scrollable).first);
      await tester.scrollUntilVisible(find.text('Отправить на модерацию'), 180,
          scrollable: find.byType(Scrollable).first);
      final submit =
          find.widgetWithText(FilledButton, 'Отправить на модерацию');
      await tester.ensureVisible(submit);
      await tester.pumpAndSettle();
      expect(submit.hitTestable(), findsOneWidget);
      expect(tester.getRect(submit).bottom,
          lessThanOrEqualTo(tester.getRect(find.byType(ListView)).bottom + 1));
      expect(tester.takeException(), isNull);
    });
  }

  Future<void> pumpJobsSection(
    WidgetTester tester, {
    required VacancyService vacancyService,
    VacancySubmissionService? submissionService,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: InfoScreen(
          initialSectionName: 'jobs',
          vacancyService: vacancyService,
          vacancySubmissionService:
              submissionService ?? _testSubmissionService(),
          referenceService: _testReferenceService(),
          debugUserId: 'user-a',
          planLoader: () async => _emptyPlan(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }

  testWidgets('demo fallback shows labeled StudentVacancyCard list',
      (tester) async {
    final service = VacancyService(
      rpcClient: _FakeVacancyRpc(
        error: const PostgrestException(
          message: 'Could not find the function public.get_my_vacancies',
          code: 'PGRST202',
        ),
      ),
      currentUserId: () => 'user-a',
    );

    await pumpJobsSection(tester, vacancyService: service);
    await tester.pumpAndSettle();

    expect(find.text('Доска вакансий'), findsOneWidget);
    expect(find.byType(StudentVacancyCard), findsNWidgets(3));
    expect(find.text('Пример'), findsNWidgets(3));
    expect(find.text('Junior Flutter Developer'), findsOneWidget);
  });

  testWidgets('successful empty hides vacancy cards without demo resurrection',
      (tester) async {
    final service = VacancyService(
      rpcClient: _FakeVacancyRpc(response: []),
      currentUserId: () => 'user-a',
    );

    await pumpJobsSection(tester, vacancyService: service);
    await tester.pumpAndSettle();

    expect(find.text('Вакансии пока пусты'), findsOneWidget);
    expect(find.byType(StudentVacancyCard), findsNothing);
    expect(find.text('Junior Flutter Developer'), findsNothing);
  });

  testWidgets(
      'managed vacancies render via StudentVacancyCard and filter search',
      (tester) async {
    final service = VacancyService(
      rpcClient: _FakeVacancyRpc(
        response: [
          {
            'id': '11111111-1111-1111-1111-111111111111',
            'title': 'Backend Engineer',
            'company_name': 'Tech Co',
            'summary': 'API work',
            'employment_type': 'full_time',
            'work_format': 'remote',
            'origin': 'admin',
            'is_demo': false,
            'has_contacts': true,
          },
          {
            'id': '22222222-2222-2222-2222-222222222222',
            'title': 'Design Intern',
            'company_name': 'Studio',
            'summary': 'UI tasks',
            'employment_type': 'internship',
            'work_format': 'hybrid',
            'origin': 'admin',
            'is_demo': false,
            'has_contacts': false,
          },
        ],
      ),
      currentUserId: () => 'user-a',
    );

    await pumpJobsSection(tester, vacancyService: service);
    await tester.pumpAndSettle();

    expect(find.byType(StudentVacancyCard), findsNWidgets(2));
    expect(find.text('Backend Engineer'), findsOneWidget);
    expect(find.text('Design Intern'), findsOneWidget);
    expect(find.text('Пример'), findsNothing);

    await tester.enterText(find.byType(TextField), 'backend');
    await tester.pump();

    expect(find.text('Backend Engineer'), findsOneWidget);
    expect(find.text('Design Intern'), findsNothing);
    expect(find.text('Результаты поиска'), findsOneWidget);
  });

  for (final brightness in Brightness.values) {
    testWidgets('Base vacancies use product action tiles and keep both routes: '
        '$brightness', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 640);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      await tester.pumpWidget(MaterialApp(
        theme: ProductTheme.build(brightness: brightness),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: const TextScaler.linear(1.6),
          ),
          child: child!,
        ),
        home: InfoScreen(
          vacancyService: VacancyService(
            rpcClient: _FakeVacancyRpc(response: []),
            currentUserId: () => 'user-a',
          ),
          vacancySubmissionService: _testSubmissionService(),
          referenceService: _testReferenceService(),
          debugUserId: 'user-a',
          planLoader: () async => _emptyPlan(),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.text('База'), findsOneWidget);
      expect(find.byIcon(Icons.auto_stories_outlined), findsOneWidget);
      expect(find.byTooltip('Информация').hitTestable(), findsOneWidget);
      await tester.tap(find.byTooltip('Разделы базы').hitTestable());
      await tester.pumpAndSettle();
      await tester.tap(find.text('Вакансии').hitTestable());
      await tester.pumpAndSettle();
      expect(find.text('Вакансии пока пусты'), findsOneWidget);

      final propose = find.widgetWithText(GuestActionTile, 'Предложить');
      final mine = find.widgetWithText(GuestActionTile, 'Мои заявки');
      expect(propose.hitTestable(), findsOneWidget);
      expect(mine.hitTestable(), findsOneWidget);
      expect(tester.getRect(propose).bottom,
          lessThanOrEqualTo(tester.getRect(mine).top));
      expect(tester.getSize(propose).height, greaterThanOrEqualTo(48));
      expect(tester.getSize(mine).height, greaterThanOrEqualTo(48));
      expect(tester.takeException(), isNull);

      await tester.tap(propose);
      await tester.pumpAndSettle();
      expect(find.byType(ProposeVacancyScreen), findsOneWidget);
      expect(find.text('Название *'), findsOneWidget);
      expect(find.textContaining('не публикуется сразу'), findsOneWidget);

      tester.state<NavigatorState>(find.byType(Navigator)).pop();
      await tester.pumpAndSettle();
      await tester.tap(mine.hitTestable());
      await tester.pumpAndSettle();
      expect(find.byType(MyVacancySubmissionsScreen), findsOneWidget);
      expect(find.text('Мои заявки на вакансии'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
