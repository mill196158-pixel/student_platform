import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:student_platform/src/core/auth_session_scope.dart';
import 'package:student_platform/src/core/auth_session_scope_host.dart';
import 'package:student_platform/src/ui/learning/models/message.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/forward_group_bubble.dart';
import 'package:student_ui/student_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'auth_session_scope_test.dart' show fakeSession;

String nestedForward(int level) => '__FG__:${jsonEncode({
          'fg': 1,
          'caption': 'Подпись $level',
          'items': [
            {
              'id': 'source-$level',
              'aid': '',
              'a': 'Очень длинное имя автора пересылки номер $level',
              'at': '2026-10-31T08:00:00Z',
              'x': level > 0
                  ? nestedForward(level - 1)
                  : 'Полный текст исходного сообщения без потери содержимого.',
              'f': level == 0
                  ? [
                      {
                        'name': 'Длинное название расчётной записки.pdf',
                        'mime': 'application/pdf',
                        'size': 1024
                      }
                    ]
                  : [],
            }
          ]
        })}';

void main() {
  for (final size in [
    const Size(320, 568),
    const Size(390, 844),
    const Size(834, 1112),
    const Size(1440, 900)
  ]) {
    for (final dark in [false, true]) {
      testWidgets('nested forward remains readable at $size dark=$dark',
          (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        var retries = 0;
        var reactions = 0;
        final message = Message(
            id: 'message',
            chatId: 'chat',
            authorId: 'author',
            authorLogin: 'login',
            authorName: 'Автор',
            text: nestedForward(2),
            at: DateTime(2026, 10, 31),
            deliveryStatus: MessageDeliveryStatus.failed);
        await tester.pumpWidget(MaterialApp(
            theme: ProductTheme.build(
                brightness: dark ? Brightness.dark : Brightness.light),
            home: MediaQuery(
                data: MediaQueryData(
                    size: size, textScaler: TextScaler.linear(1.5)),
                child: Scaffold(
                    body: SingleChildScrollView(
                        child: Align(
                            alignment: Alignment.topLeft,
                            child: ForwardGroupBubble(
                                message: message,
                                time: '11:00',
                                isMe: dark,
                                selected: dark,
                                idToFile: const {},
                                onRetryFailed: () => retries++,
                                onReact: () => reactions++,
                                reactions: const {'👍': 2})))))));
        await tester.pumpAndSettle();
        final body = find
            .text('Полный текст исходного сообщения без потери содержимого.');
        expect(body, findsOneWidget);
        expect(tester.getSize(body).width, greaterThan(130));
        expect(find.textContaining('31.10.2026'), findsWidgets);
        expect(find.text('Подпись 0'), findsOneWidget);
        expect(find.text('Подпись 1'), findsOneWidget);
        expect(find.text('Подпись 2'), findsOneWidget);
        expect(find.text('Длинное название расчётной записки.pdf'),
            findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.ensureVisible(find.text('Не отправлено · Повторить'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Не отправлено · Повторить'));
        await tester.ensureVisible(find.text('👍 2'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('👍 2'));
        expect(retries, 1);
        expect(reactions, 1);
        final reaction =
            tester.getSize(find.byKey(const ValueKey('forward-reaction-👍')));
        expect(reaction.width, inInclusiveRange(48, 120));
        expect(reaction.height, greaterThanOrEqualTo(48));
        expect(tester.takeException(), isNull);
      });
    }
  }
  testWidgets('deep forward never displays serialized payload', (tester) async {
    final message = Message(
        id: 'deep',
        chatId: 'chat',
        authorId: 'author',
        authorLogin: '',
        authorName: 'Автор',
        text: nestedForward(5),
        at: DateTime.utc(2026));
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: SingleChildScrollView(
                child: ForwardGroupBubble(
                    message: message,
                    time: '11:00',
                    isMe: false,
                    idToFile: const {})))));
    expect(find.textContaining('__FG__:'), findsNothing);
    expect(tester.takeException(), isNull);
  });
  testWidgets('malformed nested forward does not hang or show its payload',
      (tester) async {
    final message = Message(
        id: 'bad',
        chatId: 'chat',
        authorId: 'author',
        authorLogin: '',
        authorName: 'Автор',
        text: '__FG__:${jsonEncode({
              'fg': 1,
              'items': [
                {'a': 'Автор', 'x': '__FG__:{}'}
              ]
            })}',
        at: DateTime.utc(2026));
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: ForwardGroupBubble(
                message: message,
                time: '11:00',
                isMe: false,
                idToFile: const {}))));
    expect(find.textContaining('__FG__:'), findsNothing);
    expect(find.text('Пересланное сообщение'), findsWidgets);
    expect(tester.takeException(), isNull);
  });
  testWidgets('nested forward with invalid items shape stays readable', (tester) async {
    final message = Message(id: 'bad-items', chatId: 'chat', authorId: 'author', authorLogin: '', authorName: 'Автор', text: '__FG__:${jsonEncode({'fg': 1, 'items': [{'a': 'Автор', 'x': '__FG__:{"fg":1,"items":[1]}'}]})}', at: DateTime.utc(2026));
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: ForwardGroupBubble(message: message, time: '11:00', isMe: false, idToFile: const {}))));
    expect(find.textContaining('__FG__:'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('nested forward reveals only the verified name without moving content',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    const links = MethodChannel('com.llfbandit.app_links/events');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(links, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(links, null));
    final requested = Completer<void>();
    final response = Completer<void>();
    const realName = 'Длинное подтверждённое имя автора вложенной пересылки';
    await tester.runAsync(() => Supabase.initialize(
      url: 'https://forward-fixture.invalid',
      publishableKey: 'fixture',
      authOptions: const FlutterAuthClientOptions(
          autoRefreshToken: false, detectSessionInUri: false),
      httpClient: MockClient((request) async {
        expect(request.url.host, 'forward-fixture.invalid');
        final Object result;
        switch (request.url.path) {
          case '/rest/v1/messages':
            expect(request.url.queryParameters['chat_id'], 'eq.original-chat');
            expect(request.url.queryParameters['id'], 'eq.inner-message');
            expect(request.url.queryParameters['select'],
                'id,chat_id,author_id,created_at');
            result = [
              {
                'id': 'inner-message',
                'chat_id': 'original-chat',
                'author_id': 'inner-author',
                'created_at': '2026-11-28T13:00:00Z',
              }
            ];
          case '/rest/v1/rpc/get_chat_messages_page':
            expect(jsonDecode(request.body), {
              'p_chat_id': 'original-chat',
              'p_limit': 1,
              'p_before_at': '2026-11-28T13:00:00.000001Z',
            });
            requested.complete();
            await response.future;
            result = [
              {
                'id': 'inner-message',
                'chat_id': 'original-chat',
                'author_id': 'inner-author',
                'author_login': 'fixture',
                'author_name': realName,
                'author_avatar_url': 'unused-avatar',
                'text': 'Текст вложенной пересылки',
                'type': 'text',
                'has_more': false,
                'attachments': <Object>[],
                'created_at': '2026-11-28T13:00:00Z',
              }
            ];
          default:
            throw StateError('Unexpected local mock request: ${request.url.path}');
        }
        return http.Response(jsonEncode(result), 200, request: request,
            headers: const {'content-type': 'application/json'});
      }),
    ));

    final events = StreamController<AuthState>.broadcast(sync: true);
    final owner = fakeSession('owner');
    final scope = AuthSessionScope(
        currentSession: () => owner, authEvents: events.stream);
    events.add(AuthState(AuthChangeEvent.initialSession, owner));

    final nested = '__FG__:${jsonEncode({
      'fg': 1,
      'from': 'original-chat',
      'items': [
        {
          'id': 'inner-message',
          'aid': 'inner-author',
          'a': 'Студент',
          'at': '2026-11-28T13:00:00Z',
          'x': 'Текст вложенной пересылки',
          'f': [
            {'name': 'Расчёт.pdf', 'mime': 'application/pdf', 'size': 1024},
          ],
        },
      ],
    })}';
    final message = Message(
      id: 'forward',
      chatId: 'destination',
      authorId: 'sender',
      authorLogin: 'sender',
      authorName: 'Отправитель',
      at: DateTime.utc(2026, 11, 28),
      text: '__FG__:${jsonEncode({
        'fg': 1,
        'from': 'outer-chat',
        'items': [{'id': 'outer-message', 'a': 'Первый автор', 'x': nested}],
      })}',
    );
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Center(
                child: SizedBox(
      width: 280,
      child: AuthSessionScopeHost(
          createScope: () => scope,
          child: ForwardGroupBubble(
              message: message, time: '12:00', isMe: false, idToFile: const {})),
    )))));
    await tester.pump();
    expect(requested.isCompleted, isTrue);
    expect(find.textContaining('Студент'), findsNothing);
    expect(find.byIcon(Icons.person_outline_rounded), findsOneWidget);
    expect(find.text('Первый автор'), findsOneWidget);
    final body = find.text('Текст вложенной пересылки');
    final pdf = find.text('Расчёт.pdf');
    final bodyBefore = tester.getRect(body);
    final pdfBefore = tester.getRect(pdf);
    response.complete();
    await tester.pumpAndSettle();
    expect(find.textContaining(realName), findsOneWidget);
    expect(find.textContaining('Студент'), findsNothing);
    expect(tester.getRect(body), bodyBefore);
    expect(tester.getRect(pdf), pdfBefore);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await events.close();
    await tester.runAsync(() => Supabase.instance.dispose());
  });
}
