import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:student_platform/src/config/supabase_config.dart';
import 'package:student_platform/src/core/auth_session_scope_host.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/edit_message_dialog.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

Future<void> _session(String user, String tokenVersion) async {
  String part(Object value) =>
      base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final payload = part({
    'iss': '${SupabaseConfig.url}/auth/v1',
    'aud': 'authenticated',
    'role': 'authenticated',
    'sub': user,
    'session_id': user == 'student-a'
        ? 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
        : 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
    'iat': now,
    'exp': now + 3600,
  });
  await Supabase.instance.client.auth.setInitialSession(jsonEncode({
    'access_token': '${part({'alg': 'none'})}.$payload.$tokenVersion',
    'refresh_token': 'test',
    'token_type': 'bearer',
    'expires_at': now + 3600,
    'user': {
      'id': user,
      'aud': 'authenticated',
      'app_metadata': {},
      'user_metadata': {},
      'created_at': '2026-01-01T00:00:00Z'
    },
  }));
}

void main() {
  for (final scenario in ['open', 'stale tap', 'pending save']) {
    testWidgets(
        'group editor drops private text after account switch, $scenario',
        (t) async {
      final inFlight = scenario == 'pending save';
      SharedPreferences.setMockInitialValues({});
      const links = MethodChannel('com.llfbandit.app_links/events');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(links, (_) async => null);
      addTearDown(() => messenger.setMockMethodCallHandler(links, null));
      await t.runAsync(() async {
        await Supabase.initialize(
          url: 'https://example.invalid',
          publishableKey: 'test',
          authOptions: const FlutterAuthClientOptions(autoRefreshToken: false),
          httpClient: MockClient((request) async => http.Response('[]', 200,
              request: request, headers: {'content-type': 'application/json'})),
        );
        await _session('student-a', 'initial');
      });
      addTearDown(() => t.runAsync(Supabase.instance.dispose));
      final saves = <String>[];
      final release = Completer<void>();
      bool? result;
      await t.pumpWidget(MaterialApp(
          home: AuthSessionScopeHost(
        child: Builder(
            builder: (ctx) => Scaffold(
                body: TextButton(
                    onPressed: () async {
                      result = await showEditMessageDialog(ctx,
                          initialText: 'Старое сообщение',
                          onSave: (text) async {
                        saves.add(text);
                        await release.future;
                      });
                    },
                    child: const Text('Правка')))),
      )));
      await t.tap(find.text('Правка'));
      await t.pumpAndSettle();
      await t.enterText(find.byType(TextField), 'Правка первого студента');
      await t.runAsync(() => _session('student-a', 'refreshed'));
      await t.pumpAndSettle();
      expect(find.text('Правка первого студента'), findsOneWidget);
      final save = t.widget<FilledButton>(find.byType(FilledButton)).onPressed!;
      final navigator = t.state<NavigatorState>(find.byType(Navigator));
      if (inFlight) {
        await t.tap(find.text('Сохранить'));
        await t.pump();
        expect(saves, ['Правка первого студента']);
        unawaited(navigator.push(MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('Следующая страница')))));
        await t.pump();
        await t.pump(const Duration(milliseconds: 500));
      }
      await t.runAsync(() => _session('student-b', 'new'));
      if (scenario == 'stale tap') save(); // Before the next frame.
      release.complete();
      await t.pump();
      await t.pump(const Duration(milliseconds: 500));
      if (inFlight) expect(find.text('Следующая страница'), findsOneWidget);
      await t.pumpAndSettle();
      expect(saves, inFlight ? ['Правка первого студента'] : isEmpty);
      expect(find.text('Правка первого студента', skipOffstage: false),
          findsNothing);
      expect(find.byType(AlertDialog, skipOffstage: false), findsNothing);
      expect(result, isFalse);
      if (inFlight) {
        navigator.pop();
        await t.pumpAndSettle();
      }
      expect(find.text('Правка'), findsOneWidget);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }
}
