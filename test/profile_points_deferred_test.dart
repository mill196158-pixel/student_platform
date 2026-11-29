import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:student_platform/src/core/app_connection_status.dart';
import 'package:student_platform/src/ui/profile/profile_screen.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'home_progressive_loading_test.dart' show signIn;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  var pointsCalls = 0;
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
    expect(find.text('Проверка соединения…'), findsOneWidget);
    expect(find.text('Онлайн'), findsNothing);
    expect(find.text('На паре'), findsOneWidget);

    firstResult.complete(false);
    await tester.pump();
    expect(find.text('Офлайн'), findsOneWidget);
    expect(find.text('Онлайн'), findsNothing);

    for (final connected in [true, false, true]) {
      online = connected;
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      expect(find.text(connected ? 'Онлайн' : 'Офлайн'), findsOneWidget);
      expect(find.text(connected ? 'Офлайн' : 'Онлайн'), findsNothing);
      expect(find.text('Тест'), findsOneWidget);
      expect(find.text('группа Группа'), findsOneWidget);
      expect(find.text('На паре'), findsOneWidget);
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
