import 'dart:async';
import 'dart:convert';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:student_platform/src/core/app_connection_status.dart';
import 'package:student_platform/src/ui/notifications/notification_settings_screen.dart';
import 'package:student_platform/src/ui/profile/edit_profile_screen.dart';
import 'package:student_platform/src/ui/profile/profile_screen.dart';
import 'package:student_ui/student_ui.dart' show StudentProfileScreenPreview;
import 'package:supabase_flutter/supabase_flutter.dart';

import 'home_progressive_loading_test.dart' show signIn;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  var pointsCalls = 0;
  final counterResponses = <String, Object?>{};
  final profileWrites = <String>[];
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({
      'user':
          jsonEncode({'id': 'owner', 'name': 'Тест', 'group_name': 'Группа'}),
    });
    await Supabase.initialize(
      url: 'https://profile.test',
      publishableKey: 'test',
      authOptions: const FlutterAuthClientOptions(
          autoRefreshToken: false, detectSessionInUri: false),
      httpClient: MockClient((request) async {
        if (request.method == 'PATCH' || request.method == 'PUT' ||
            request.url.path.contains('/storage/v1/')) {
          profileWrites.add('${request.method} ${request.url.path}');
        }
        final rpc = request.url.pathSegments.last;
        if (counterResponses.containsKey(rpc)) {
          final result = await counterResponses[rpc];
          return http.Response(jsonEncode(result ?? {'message': 'offline'}),
              result == null ? 503 : 200,
              request: request, headers: {'content-type': 'application/json'});
        }
        if (request.url.path.endsWith('get_my_points_summary')) {
          pointsCalls++;
          return http.Response(
              '{"user_id":"owner","balance":3,"entries":[]}', 200,
              request: request, headers: {'content-type': 'application/json'});
        }
        final body = request.url.path.endsWith('/users') ? 'null' : '[]';
        return http.Response(body, 200,
            request: request, headers: {'content-type': 'application/json'});
      }),
    );
    await signIn(Supabase.instance.client, 'owner');
  });
  tearDownAll(() => Supabase.instance.dispose());

  testWidgets('device permission refreshes on resume despite a slow initial query',
      (tester) async {
    addTearDown(counterResponses.clear);
    counterResponses['get_my_notification_preferences'] = {'dm_messages': false};
    final delayed = Completer<AuthorizationStatus>();
    var calls = 0;
    await tester.pumpWidget(MaterialApp(home: NotificationSettingsScreen(
      readAuthorizationStatus: () => ++calls == 1
          ? delayed.future
          : Future.value(AuthorizationStatus.authorized),
    )));
    await tester.pumpAndSettle();
    expect(find.text('Личные сообщения'), findsOneWidget);
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pumpAndSettle();
    expect(find.text('Уведомления включены'), findsOneWidget);
    delayed.complete(AuthorizationStatus.denied);
    await tester.pumpAndSettle();
    expect(find.text('Уведомления включены'), findsOneWidget);
    expect(tester.widget<Switch>(find.byType(Switch).first).value, isFalse);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('profile never flashes or loads deferred points', (tester) async {
    final active = ValueNotifier<bool>(false);
    addTearDown(active.dispose);
    await tester
        .pumpWidget(MaterialApp(home: ProfileScreen(activeListenable: active)));
    expect(find.textContaining('балл'), findsNothing);
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.textContaining('балл'), findsNothing);
    }
    active.value = true;
    await tester.pump();
    final refresh = find.byTooltip('Обновить');
    expect(refresh, findsOneWidget);
    await tester.tap(refresh);
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.textContaining('балл'), findsNothing);
    }
    expect(pointsCalls, 0);
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });

  testWidgets('partial profile refresh keeps unavailable badges until verified zero',
      (tester) async {
    addTearDown(counterResponses.clear);
    counterResponses['get_profile_counters'] = {'requests_count': 4};
    counterResponses['unread_total'] = 7;
    await tester.pumpWidget(const MaterialApp(home: ProfileScreen()));
    Future<void> checkBadges(int friends, int messages) async {
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      final preview = tester.widget<StudentProfileScreenPreview>(
          find.byType(StudentProfileScreenPreview));
      expect(preview.friendsBadge, friends);
      expect(preview.messagesBadge, messages);
    }

    await checkBadges(4, 7);
    final refresh = find.byTooltip('Обновить');
    counterResponses['get_profile_counters'] = null;
    counterResponses['unread_total'] = 2;
    await tester.tap(refresh);
    await checkBadges(4, 2);
    counterResponses['get_profile_counters'] = {'requests_count': 0};
    counterResponses['unread_total'] = null;
    await tester.tap(refresh);
    await checkBadges(0, 2);
    counterResponses['unread_total'] = 0;
    await tester.tap(refresh);
    await checkBadges(0, 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a delayed unread poll cannot block or overwrite the next owner',
      (tester) async {
    addTearDown(counterResponses.clear);
    final old = Completer<int>();
    counterResponses['unread_total'] = old.future;
    await tester.pumpWidget(const MaterialApp(home: ProfileScreen()));
    await tester.pump();
    await tester.pump();
    counterResponses['unread_total'] = 3;
    await signIn(Supabase.instance.client, 'another-owner');
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
    int badge() => tester.widget<StudentProfileScreenPreview>(
        find.byType(StudentProfileScreenPreview)).messagesBadge;
    expect(badge(), 3);
    old.complete(8);
    await tester.pump();
    await tester.pump();
    expect(badge(), 3);
    await tester.pumpWidget(const SizedBox());
    await signIn(Supabase.instance.client, 'owner');
  });

  testWidgets('settings stay open but do not write after network loss',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(430, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final prefs = await SharedPreferences.getInstance();
    final original = jsonEncode({
      'id': 'owner',
      'name': 'Тест',
      'group_name': 'Группа',
      'status': 'На паре',
    });
    await prefs.setString('user', original);
    profileWrites.clear();
    var online = true;
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, __) => const ProfileScreen()),
      GoRoute(path: '/edit-profile', builder: (_, __) => const EditProfileScreen()),
    ]);
    addTearDown(router.dispose);
    await tester.pumpWidget(AppConnectionStatusHost(
      probe: () async => online,
      child: MaterialApp.router(routerConfig: router),
    ));
    await tester.pump();
    await tester.tap(find.byTooltip('Редактировать'));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
    expect(find.text('Настройки профиля'), findsOneWidget);
    final status = find.descendant(
        of: find.byType(EditProfileScreen), matching: find.text('На паре'));
    await tester.tap(status);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
    expect(find.text('В библиотеке'), findsOneWidget);

    online = false;
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    await tester.tap(find.text('В библиотеке'));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
    expect(find.text('Настройки профиля'), findsOneWidget);
    expect(status, findsOneWidget);
    expect(prefs.getString('user'), original);
    expect(profileWrites, isEmpty);
    await tester.tap(status);
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('В библиотеке'), findsNothing);

    online = true;
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    final password = find.text('Сменить пароль');
    final settingsList = find.descendant(
      of: find.byType(EditProfileScreen), matching: find.byType(Scrollable));
    await tester.scrollUntilVisible(password, 180, scrollable: settingsList);
    await tester.tap(password);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
    final fields = find.byType(TextFormField);
    expect(fields, findsNWidgets(2));
    await tester.enterText(fields.at(0), 'synthetic-pass');
    await tester.enterText(fields.at(1), 'synthetic-pass');
    online = false;
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    final submit = find.text('Сохранить пароль');
    await tester.ensureVisible(submit);
    await tester.tap(submit);
    await tester.pump();
    expect(profileWrites, isEmpty);
    expect(find.text('Пароль изменён'), findsNothing);
    expect(prefs.getString('user'), original);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('only the selected status is shown, including after account change',
      (tester) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('user', jsonEncode({
      'id': 'owner',
      'name': 'Тест',
      'group_name': 'Группа',
      'status': 'На паре',
    }));
    final firstResult = Completer<bool>();
    var online = false;
    var probes = 0;
    await tester.pumpWidget(AppConnectionStatusHost(
      probe: () {
        return ++probes == 1 ? firstResult.future : Future.value(online);
      },
      child: const MaterialApp(home: ProfileScreen()),
    ));
    await tester.pump();
    final beforeProbe = tester.getTopLeft(find.text('На паре'));
    void expectOwnStatus() {
      expect(find.text('Онлайн'), findsNothing);
      expect(find.text('Офлайн'), findsNothing);
      expect(find.text('На паре'), findsOneWidget);
      expect(tester.getTopLeft(find.text('На паре')), beforeProbe);
    }

    expectOwnStatus();
    firstResult.complete(false);
    await tester.pump();
    expectOwnStatus();

    online = true;
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expectOwnStatus();

    await prefs.setString('user', jsonEncode({
      'id': 'another-owner',
      'name': 'Другое имя',
      'group_name': 'Другая группа',
      'status': 'Отошёл',
    }));
    await signIn(Supabase.instance.client, 'another-owner');
    await tester.pump();
    expect(find.text('На паре'), findsNothing);
    expect(find.text('Отошёл'), findsOneWidget);
    expect(find.text('Другое имя'), findsOneWidget);
    expect(find.text('Тест'), findsNothing);
    expect(find.text('Онлайн'), findsNothing);
    expect(find.text('Офлайн'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await signIn(Supabase.instance.client, 'owner');
    expect(tester.takeException(), isNull);
  });

  testWidgets('connection badge stays current across tabs and resets on restart',
      (tester) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('user', jsonEncode({
      'id': 'owner',
      'name': 'Тест',
      'group_name': 'Группа',
      'status': 'Онлайн',
    }));
    final active = ValueNotifier<bool>(true);
    addTearDown(active.dispose);
    var online = false;
    var probes = 0;
    Completer<bool>? pending;
    Future<bool> probe() {
      probes++;
      return pending?.future ?? Future.value(online);
    }

    Widget workspace() => AppConnectionStatusHost(
          probe: probe,
          child: MaterialApp(
            home: ValueListenableBuilder<bool>(
              valueListenable: active,
              child: ProfileScreen(activeListenable: active),
              builder: (_, visible, profile) => IndexedStack(
                index: visible ? 0 : 1,
                children: [profile!, const Text('Другой раздел')],
              ),
            ),
          ),
        );

    pending = Completer<bool>();
    await tester.pumpWidget(workspace());
    await tester.pump();
    expect(find.text('Онлайн'), findsNothing);
    expect(find.text('Офлайн'), findsNothing);
    final initialPosition = tester.getTopLeft(find.text('Сообщения'));
    pending.complete(false);
    pending = null;
    await tester.pump();
    expect(find.text('Офлайн'), findsOneWidget);
    expect(tester.getTopLeft(find.text('Сообщения')), initialPosition);

    online = true;
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();
    expect(find.text('Онлайн'), findsOneWidget);
    expect(find.text('Офлайн'), findsNothing);
    active.value = false;
    await tester.pump();
    expect(find.text('Другой раздел'), findsOneWidget);
    final beforeHiding = probes;
    online = false;
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();
    expect(probes, greaterThan(beforeHiding));

    pending = Completer<bool>();
    await tester.pump(const Duration(seconds: 4));
    final beforeReturning = probes;
    active.value = true;
    await tester.pump();
    expect(probes, beforeReturning);
    expect(find.text('Офлайн'), findsOneWidget);
    expect(find.text('Онлайн'), findsNothing);
    expect(find.text('группа Группа'), findsOneWidget);
    expect(tester.getTopLeft(find.text('Сообщения')), initialPosition);
    pending.complete(true);
    pending = null;
    online = true;
    await tester.pump();
    expect(find.text('Онлайн'), findsOneWidget);
    expect(find.text('Офлайн'), findsNothing);

    final beforeClosing = probes;
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
    expect(probes, beforeClosing);

    pending = Completer<bool>();
    await tester.pumpWidget(workspace());
    await tester.pump();
    expect(find.text('Онлайн'), findsNothing);
    expect(find.text('Офлайн'), findsNothing);
    pending.complete(false);
    await tester.pump();
    expect(find.text('Офлайн'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });
}
