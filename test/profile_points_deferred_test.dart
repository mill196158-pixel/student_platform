import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:student_platform/src/core/app_connection_status.dart';
import 'package:student_platform/src/ui/profile/edit_profile_screen.dart';
import 'package:student_platform/src/ui/profile/profile_screen.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'home_progressive_loading_test.dart' show signIn;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  var pointsCalls = 0;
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

  testWidgets('connection changes independently of the saved profile',
      (tester) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('user', jsonEncode({
      'id': 'owner',
      'name': 'Тест',
      'group_name': 'Группа',
      'status': 'На паре',
    }));
    final firstResult = Completer<bool>();
    final active = ValueNotifier<bool>(true);
    addTearDown(active.dispose);
    var online = false;
    var probes = 0;
    await tester.pumpWidget(AppConnectionStatusHost(
      probe: () {
        return ++probes == 1 ? firstResult.future : Future.value(online);
      },
      child: MaterialApp(home: ProfileScreen(activeListenable: active)),
    ));
    await tester.pump();
    expect(find.text('Проверка соединения…'), findsNothing);
    final beforeProbe = tester.getTopLeft(find.text('На паре'));
    expect(find.text('Онлайн'), findsNothing);
    expect(find.text('На паре'), findsOneWidget);

    firstResult.complete(false);
    await tester.pump();
    expect(find.text('Офлайн'), findsOneWidget);
    expect(find.text('Онлайн'), findsNothing);
    expect(tester.getTopLeft(find.text('На паре')), beforeProbe);

    for (final connected in [true, false, true]) {
      online = connected;
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      expect(find.text(connected ? 'Онлайн' : 'Офлайн'), findsOneWidget);
      expect(find.text(connected ? 'Офлайн' : 'Онлайн'), findsNothing);
      expect(find.text('Тест'), findsOneWidget);
      expect(find.text('группа Группа'), findsOneWidget);
      expect(find.text('На паре'), findsOneWidget);
      expect(tester.getTopLeft(find.text('На паре')), beforeProbe);
    }
    active.value = false;
    final beforeHiding = probes;
    await tester.pump(const Duration(seconds: 5));
    expect(probes, beforeHiding);
    active.value = true;
    await tester.pump();
    expect(probes, beforeHiding + 1);
    expect(find.text('Онлайн'), findsOneWidget);

    final beforeClosing = probes;
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
    expect(probes, beforeClosing);
    expect(tester.takeException(), isNull);
  });
}
