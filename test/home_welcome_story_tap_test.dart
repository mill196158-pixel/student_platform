import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:student_platform/src/services/push/app_notifications_api.dart';
import 'package:student_platform/src/ui/home/home_dashboard_service.dart';
import 'package:student_platform/src/ui/home/home_promo_service.dart';
import 'package:student_platform/src/ui/home/home_screen.dart';
import 'package:student_platform/src/ui/home/models/home_dashboard_data.dart';
import 'package:student_ui/student_ui.dart';

class _Dashboard implements HomeDashboardService {
  _Dashboard(this.news, {this.sibling});

  final HomeNewsItem news;
  final HomeNewsItem? sibling;
  final unavailableImages = <String>[];
  final reread = Completer<List<HomeNewsItem>>();

  @override
  String get currentUserId => 'test-student';

  @override
  Future<HomeDashboardData> load({
    void Function(HomeDashboardData)? onUpdate,
    HomeDashboardData? previous,
  }) async =>
      HomeDashboardData(
        profile: HomeUserProfile(id: currentUserId),
        scheduleDate: DateTime.now(),
        todayLessons: const [],
        assignments: const [],
        news: [news, if (sibling != null) sibling!],
      );

  @override
  Future<List<HomeNewsItem>> validateNewsImages(List<HomeNewsItem> items) =>
      reread.future;

  @override
  Future<Uint8List?> resolveNewsImageBytes(HomeNewsItem item) async {
    unavailableImages.add(item.id);
    return null;
  }

  @override
  Future<void> markNewsSeen(String id, {bool closed = false}) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Promos implements HomePromoService {
  @override
  Future<HomePromoLoadResult> loadCached() async =>
      const HomePromoLoadResult(intentionallyEmpty: true);

  @override
  Future<HomePromoLoadResult> load({bool writeCache = true}) => loadCached();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Notifications implements AppNotificationsApi {
  @override
  Future<int> unreadCount() async => 0;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('a revised welcome article stays readable when its new cover fails',
      (tester) async {
    final welcome = HomeNewsItem(
      id: '9658bbcf-7fc8-48cc-ae1f-21b1a0ad1523',
      title: 'Новая редакция',
      subtitle: 'Новости',
      body: 'Новый текст доступен даже без фотографии',
      icon: Icons.article,
      gradientColors: const [Colors.blue, Colors.purple],
      type: HomeNewsType.update,
      createdAt: DateTime.utc(2026, 7, 22),
      updatedAt: DateTime.utc(2026, 12, 11),
      variant: StudentHomeNewsVariant.imageOverlay,
      imagePath: 'news/fixture/new-cover.jpg',
    );
    final sibling = HomeNewsItem(
      id: 'second-article',
      title: 'Соседняя новость',
      subtitle: '',
      body: 'Другой текст',
      icon: Icons.article,
      gradientColors: const [Colors.blue, Colors.purple],
      type: HomeNewsType.update,
      createdAt: DateTime.utc(2026, 7, 21),
    );
    final dashboard = _Dashboard(welcome, sibling: sibling)
      ..reread.complete([]);
    await tester.pumpWidget(MaterialApp(
      home: HomeScreen(
        dashboardService: dashboard,
        promoService: _Promos(),
        notificationsApi: _Notifications(),
      ),
    ));
    await tester.pumpAndSettle();
    final card = find.widgetWithText(StudentHomeNewsCard, welcome.title);
    expect(card.hitTestable(), findsOneWidget);
    expect(tester.widget<StudentHomeNewsCard>(card).item.imageProvider, isNull);
    await tester.tap(card);
    await tester.pumpAndSettle();
    expect(find.text(welcome.body), findsOneWidget);
    expect(dashboard.unavailableImages, contains(welcome.id));
    await tester.tap(find.byTooltip('Закрыть'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(StudentHomeNewsCard, sibling.title));
    await tester.pumpAndSettle();
    expect(find.text(sibling.body), findsOneWidget);
    await tester.fling(find.byType(PageView), const Offset(600, 0), 1500);
    await tester.pumpAndSettle();
    expect(find.text(welcome.body), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'one tap opens the already decoded welcome cover during a stalled reread',
      (tester) async {
    final dashboard = _Dashboard(HomeNewsItem(
      id: '9658bbcf-7fc8-48cc-ae1f-21b1a0ad1523',
      title: 'Добро пожаловать',
      subtitle: 'Новости',
      body: 'Содержание новости',
      icon: Icons.article,
      gradientColors: const [Colors.blue, Colors.purple],
      type: HomeNewsType.update,
      createdAt: DateTime.utc(2026, 7, 22),
      variant: StudentHomeNewsVariant.imageOverlay,
      imagePath: 'news/fixture/welcome.png',
      imageBytes: base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAgAAAAICAIAAABLbSncAAAAEUlEQVR4nGPQ3dKDFTEMLQkAkBVbQXClKcwAAAAASUVORK5CYII='),
    ));
    addTearDown(() => dashboard.reread.complete([]));
    await tester.pumpWidget(MaterialApp(
      home: HomeScreen(
        dashboardService: dashboard,
        promoService: _Promos(),
        notificationsApi: _Notifications(),
      ),
    ));
    final card = find.byType(StudentHomeNewsCard).hitTestable();
    for (var i = 0; card.evaluate().isEmpty && i < 100; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
    }
    expect(card, findsOneWidget);
    final cover = tester.widget<StudentHomeNewsCard>(card).item.imageProvider;
    expect(cover, isNotNull);

    await tester.tap(card);
    await tester.pump();
    final story = find.byType(StudentNewsStorySheet);
    expect(story, findsOneWidget);
    expect(
        tester.widget<StudentNewsStorySheet>(story).news.single.imageProvider,
        same(cover));
    expect(dashboard.reread.isCompleted, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
