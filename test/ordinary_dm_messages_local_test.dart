import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:student_platform/src/core/auth_session_scope_host.dart';
import 'package:student_platform/src/config/supabase_config.dart';
import 'package:student_platform/src/themes/themes.dart';
import 'package:student_platform/src/ui/chats/core/chat_message_cache_store.dart';
import 'package:student_platform/src/ui/chats/core/dm_composer_bar.dart';
import 'package:student_platform/src/ui/chats/forward/forward_outbox_host.dart';
import 'package:student_platform/src/ui/chats/data/dm_api.dart';
import 'package:student_platform/src/ui/chats/direct_chat_screen.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/messages/chat_message_list.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/search/inline_search_bar.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/search/search_highlight.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:web_socket_channel/io.dart';

const _origin = 'http://127.0.0.1:55321';

class _LocalSockets extends HttpOverrides {}

class _LocalTransport extends http.BaseClient {
  final inner = IOClient(
      _LocalSockets().createHttpClient(null)..findProxy = (_) => 'DIRECT');
  final releaseFirst = Completer<void>();
  final firstCommitted = Completer<void>();
  final firstPageReceived = Completer<void>();
  final releasePage = Completer<void>();
  int sends = 0;
  final historyCursors = <String>[];
  bool offlineSend = false;
  bool offlineEdit = false;
  bool disconnected = false;
  bool loseAcknowledgement = false;
  var offlineAttempt = Completer<void>();
  var failOfflineAttempt = Completer<void>();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.origin != _origin)
      throw StateError('Local test service required');
    if (disconnected) throw const SocketException('Student is offline');
    if (offlineEdit && request.url.path.endsWith('/rpc/edit_own_message')) {
      throw const SocketException('Test edit interrupted');
    }
    if (request is http.Request && request.url.path.endsWith('/rpc/get_chat_messages_page')) {
      final cursor = (jsonDecode(request.body) as Map)['p_before_id'];
      if (cursor is String) historyCursors.add(cursor);
    }
    final isSend = request.url.path.endsWith('/rpc/send_dm_message_once');
    final delay = isSend && ++sends == 1;
    if (isSend && offlineSend) {
      offlineAttempt.complete();
      await failOfflineAttempt.future;
      throw const SocketException('Test delivery interrupted');
    }
    final response = await inner.send(request);
    if (request.url.path.endsWith('/rpc/get_chat_messages_page') &&
        response.statusCode == 200 &&
        !firstPageReceived.isCompleted) {
      final bytes = await response.stream.toBytes();
      firstPageReceived.complete();
      await releasePage.future;
      return http.StreamedResponse(Stream.value(bytes), response.statusCode,
          headers: response.headers, request: request);
    }
    if (isSend && loseAcknowledgement && response.statusCode == 200) {
      loseAcknowledgement = false;
      await response.stream.drain<void>();
      throw const SocketException('Test acknowledgement interrupted');
    }
    if (!delay || response.statusCode != 200) return response;
    final data = await response.stream.toBytes();
    firstCommitted.complete();
    await releaseFirst.future;
    return http.StreamedResponse(Stream.value(data), response.statusCode,
        headers: response.headers, request: request);
  }

  @override
  void close() => inner.close();
}

void main() {
  final configs = Platform.environment['STUDENT_ORDINARY_DM_CONFIGS'];
  if (configs != null) {
    // The Navigator cancels the original pointer when a long-press opens a
    // menu. LiveTestWidgetsFlutterBinding otherwise drops that framework
    // cancellation, leaving the next hold on the same message unrecognised.
    LiveTestWidgetsFlutterBinding()
      ..framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps
      ..shouldPropagateDevicePointerEvents = true;
  }
  testWidgets(
      'two students exchange, quote and edit a direct message through the composer',
      (tester) async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final paths = (jsonDecode(configs!) as List).cast<String>();
      final accounts = [
        for (final p in paths) jsonDecode(File(p).readAsStringSync()) as Map
      ];
      if (SupabaseConfig.url != _origin) {
        throw StateError(
            'Use --dart-define=SUPABASE_URL=$_origin for the local session issuer');
      }
      if (accounts.length != 2 ||
          accounts.any((a) =>
              a['port'] != 55321 ||
              !(a['login'] as String).startsWith('e2e_')) ||
          accounts[0]['recipientId'] == accounts[1]['recipientId']) {
        throw StateError('Two distinct local test students required');
      }
      SharedPreferences.setMockInitialValues({});
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
          const MethodChannel('com.llfbandit.app_links/events'),
          (_) async => null);
      messenger.setMockMethodCallHandler(
          const MethodChannel('keyboard_image_channel'), (_) async => null);
      await initializeDateFormatting('ru');
      final transport = _LocalTransport();
      final holdPage = Platform.environment['STUDENT_DM_HOLD_PAGE'] == '1';
      if (!holdPage) transport.releasePage.complete();
      var allowRealtime = Completer<void>();
      var socketAttempts = 0;
      late WebSocket socket;
      await Supabase.initialize(
          url: _origin,
          publishableKey: accounts.first['anonKey'],
          httpClient: transport,
          realtimeClientOptions:
              RealtimeClientOptions(transport: (url, headers) {
            final uri = Uri.parse(url);
            if (uri.scheme != 'ws' ||
                uri.host != '127.0.0.1' ||
                uri.port != 55321) {
              throw StateError('Local WebSocket required');
            }
            socketAttempts++;
            return IOWebSocketChannel(allowRealtime.future.then((_) async {
              socket = await WebSocket.connect(url, headers: headers);
              return socket;
            }));
          }),
          authOptions: const FlutterAuthClientOptions(
              autoRefreshToken: false, detectSessionInUri: false));
      final me = Supabase.instance.client;
      final peer = SupabaseClient(_origin, accounts.last['anonKey']);
      try {
        for (final (client, account) in [
          (me, accounts.first),
          (peer, accounts.last)
        ]) {
          final login = await client.auth.signInWithPassword(
              email: account['email'], password: account['password']);
          expect(login.user?.id, account['recipientId']);
        }
        final peerId = peer.auth.currentUser!.id;
        final chat = await me
            .rpc('ensure_dm_chat', params: {'p_partner': peerId}) as String;
        final tag = Platform.environment['STUDENT_DM_MARKER'] ??
            DateTime.now().microsecondsSinceEpoch.toString();
        final first = 'Исходящее $tag',
            incoming = 'Входящее $tag',
            quote = 'Ответ $tag',
            edited = 'Правка $tag';
        await ChatMessageCacheStore.initializeCurrentUser();
        Future<List<Map<String, dynamic>>> page() async => (await peer
                    .rpc('get_chat_messages_page', params: {'p_chat_id': chat})
                as List)
            .cast<Map<String, dynamic>>();
        Future<void> until(
            FutureOr<bool> Function() condition, String checkpoint) async {
          final deadline = DateTime.now().add(const Duration(seconds: 18));
          while (DateTime.now().isBefore(deadline)) {
            if (await condition()) return;
            await tester.pump(const Duration(milliseconds: 65));
          }
          fail(checkpoint);
        }

        tester.binding
            .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        final human = Platform.environment['STUDENT_DM_HUMAN'] == '1';
        final app = MaterialApp(
            theme: AppTheme.light().data,
            home: Scaffold(
                body: Builder(
                    builder: (context) => TextButton(
                        onPressed: () => Navigator.of(context).push(
                            MaterialPageRoute<void>(
                                builder: (_) => DirectChatScreen(
                                    peerId: peerId,
                                    peerName: 'Тестовый собеседник',
                                    initialChatId: chat))),
                        child: const Text('Переписка')))));
        await tester.pumpWidget(AuthSessionScopeHost(
            child: human ? ForwardOutboxHost(child: app) : app));
        final field = find.byType(EditableText);
        final send = find.byTooltip('Отправить');
        Future<void> open() async {
          await tester.tap(find.text('Переписка'));
          await until(() => field.evaluate().isNotEmpty,
              'The ordinary DM composer did not open');
          await tester.pump(const Duration(milliseconds: 350));
        }

        Future<void> closeChat() async {
          await tester.binding.handlePopRoute();
          await until(
              () =>
                  find
                      .byType(DirectChatScreen, skipOffstage: false)
                      .evaluate()
                      .isEmpty &&
                  find.text('Переписка').hitTestable().evaluate().isNotEmpty,
              'Chat did not close');
        }

        Future<void> type(String text) async {
          await until(
              () =>
                  field.hitTestable().evaluate().isNotEmpty &&
                  send.hitTestable().evaluate().isNotEmpty,
              'Composer is not ready for input');
          await tester.enterText(field, text);
          await tester.tap(send);
        }

        Future<void> action(String messageId, String text, String name) async {
          final row =
              find.byKey(ValueKey('message-$messageId'), skipOffstage: false);
          final bubble = find.descendant(
              of: row,
              matching: find.text(text, skipOffstage: false),
              skipOffstage: false);
          await until(() => bubble.evaluate().isNotEmpty,
              'The confirmed message did not render');
          await tester.ensureVisible(bubble);
          await tester.pump();
          await tester.longPress(bubble.hitTestable());
          await until(() => find.text(name).hitTestable().evaluate().isNotEmpty,
              'Message action missing: $name');
          await tester.tap(find.text(name).hitTestable().last);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          if (human) {
            await until(() => find.text('Ответить').evaluate().isEmpty,
                'The menu did not dismiss after $name');
          }
        }

        if (Platform.environment['STUDENT_DM_HISTORY'] == '1') {
          allowRealtime.complete();
          await open();
          ChatMessageList history() =>
              tester.widget<ChatMessageList>(find.byType(ChatMessageList));
          await until(() => DmApi.viewStateFor(chat).hasSnapshot &&
              history().messages.isNotEmpty, 'No first page of personal history');
          final initial = history().messages;
          expect(initial.length, lessThan(120));
          expect(initial.any((m) => m.text.startsWith('Аудитория')), isFalse);
          expect(initial.map((m) => m.at).toSet(), hasLength(1));
          await tester.tap(find.descendant(
              of: find.byType(AppBar), matching: find.byIcon(Icons.more_horiz)));
          await until(() => find.text('Поиск сообщений').hitTestable().evaluate().isNotEmpty,
              'History search not accessible');
          await tester.tap(find.text('Поиск сообщений'));
          final bar = find.byType(InlineSearchBar);
          final input = find.descendant(of: bar, matching: field);
          await until(() => input.hitTestable().evaluate().isNotEmpty, 'Search not open');
          await tester.enterText(input, 'аудитория 305');
          final more = find.text('Искать в более ранних сообщениях').hitTestable();
          final count = ((120 - initial.length) / 50).ceil();
          for (var i = 0; i < count; i++) {
            await until(() => more.evaluate().isNotEmpty, 'Earlier page not reachable');
            final before = history().messages;
            final firstId = (before.map((m) => m.id).toList()..sort()).first;
            await tester.tap(more);
            await until(() => transport.historyCursors.length > i, 'No page request');
            expect(transport.historyCursors[i], firstId);
            await until(() => history().messages.length > before.length,
                'Page did not advance beyond messages sharing a timestamp');
          }
          await until(() => find.text('Аудитория 305 $tag').hitTestable().evaluate().isNotEmpty,
              'Oldest message was not visible after searching its page');
          expect(history().messages.map((m) => m.id).toSet(), hasLength(120));
          expect(transport.historyCursors, hasLength(count));
          expect(find.text('1/1'), findsOneWidget);
          expect(more, findsNothing);
          expect(transport.sends, 0);
          debugPrint('PASS DM oldest of 120 reached through $count pages with 119 identical timestamps');
          return;
        }
        await open();
        await until(() => transport.firstPageReceived.isCompleted,
            'The initial history request did not reach PostgREST');
        if (!holdPage) {
          await until(() => DmApi.viewStateFor(chat).hasSnapshot,
              'The initial history was not applied');
        }
        final feedReady = Completer<void>();
        Iterable<RealtimeChannel> dmChannels() => me.getChannels().where(
            // The pinned SDK exposes the topic only for diagnostic use.
            // ignore: invalid_use_of_internal_member
            (channel) => channel.topic == 'realtime:dm:messages:$chat');
        dmChannels().single.onSystemEvents((payload) {
          if (!feedReady.isCompleted &&
              payload is Map &&
              payload['extension'] == 'postgres_changes' &&
              payload['status'] == 'ok') {
            feedReady.complete();
          }
        });
        final duringJoin = 'До подключения $tag';
        await peer.rpc('send_dm_message_once', params: {
          'p_chat_id': chat,
          'p_client_key': 'qa-before-join-$tag',
          'p_text': duringJoin
        });
        expect(
            (await page()).where((r) => r['text'] == duringJoin), hasLength(1));
        expect(find.text(duringJoin), findsNothing);
        allowRealtime.complete();
        await until(() => feedReady.isCompleted,
            'Postgres change feed did not become ready');
        if (holdPage) transport.releasePage.complete();
        await until(
            () => find.text(duringJoin).hitTestable().evaluate().isNotEmpty,
            'Committed peer message missed before Realtime join was not recovered in the open chat');
        Future<String> peerWrites(String label, String clientKey) async {
          final text = '$label $tag';
          await peer.rpc('send_dm_message_once', params: {
            'p_chat_id': chat,
            'p_client_key': '$clientKey-$tag',
            'p_text': text,
          });
          expect(
              (await page()).where((row) => row['text'] == text), hasLength(1));
          return text;
        }

        if (human) {
          transport.releaseFirst.complete();
          final composer = find.byType(DmComposerBar);
          DmComposerBar bar() => tester.widget<DmComposerBar>(composer);
          ChatMessageList history() =>
              tester.widget<ChatMessageList>(find.byType(ChatMessageList));
          Finder row(String id) =>
              find.byKey(ValueKey('message-$id'), skipOffstage: false);
          Finder rowText(String id, String text) => find.descendant(
              of: row(id),
              matching: find.text(text, skipOffstage: false),
              skipOffstage: false);
          Future<String> idFor(String text) async =>
              (await page()).singleWhere((r) => r['text'] == text)['id']
                  as String;
          Future<void> shown(String id, String text) async {
            await until(() => row(id).evaluate().isNotEmpty,
                'Missing server message row');
            await tester.ensureVisible(row(id));
            await tester.pump();
            await until(() => rowText(id, text).evaluate().isNotEmpty,
                'Expected server revision was not rendered in the message row');
            await tester.ensureVisible(rowText(id, text));
            await tester.pump(const Duration(milliseconds: 250));
            expect(rowText(id, text).hitTestable(), findsOneWidget);
          }

          Future<void> changeQuestion(String id, String text) async {
            await peer.rpc('edit_own_message',
                params: {'p_message_id': id, 'p_text': text});
            expect(
                (await page()).singleWhere((r) => r['id'] == id)['text'], text);
            await until(
                () =>
                    history().messages.any((m) => m.id == id && m.text == text),
                'The other student edited the original but the history stayed stale');
          }

          Future<void> checkReply(
              String id, String question, String draft) async {
            await until(
                () => bar().replyTo?.id == id && bar().controller.text == draft,
                'The unsent reply was not retained');
            expect(find.descendant(of: composer, matching: find.text(question)),
                findsOneWidget,
                reason:
                    'The visible reply must use the current version of the parent');
          }

          Future<String> confirm(String text, String? parent) async {
            expect(bar().controller.text, text);
            await tester.pump(const Duration(milliseconds: 120));
            await tester.tap(send.hitTestable());
            await until(
                () async => (await page()).any(
                    (r) => r['text'] == text && r['reply_to_id'] == parent),
                'Reply was not delivered');
            final saved = (await page()).singleWhere(
                (r) => r['text'] == text && r['reply_to_id'] == parent);
            expect(saved['author_id'], me.auth.currentUser!.id);
            final id = saved['id'] as String;
            await shown(id, text);
            await until(
                () => !bar().isSending, 'The confirmed send did not finish');
            expect(bar().replyTo, isNull);
            expect(bar().controller.text, isEmpty);
            return id;
          }

          Future<void> back() async {
            await tester.binding.handlePopRoute();
            await tester.pump(const Duration(milliseconds: 450));
          }

          final oldId = await idFor(duringJoin);
          var question = await peerWrites('Где встречаемся?', 'place');
          final questionId = await idFor(question);
          await shown(questionId, question);
          final intent = 'Отвечаю на второй вопрос $tag';
          await action(oldId, duringJoin, 'Ответить');
          await tester.enterText(field, intent);
          await checkReply(oldId, duringJoin, intent);
          await action(questionId, question, 'Ответить');
          await checkReply(questionId, question, intent);
          await confirm(intent, questionId);
          expect(
              (await page()).where((r) => r['text'] == intent), hasLength(1));
          debugPrint(
              'PASS DM-H01 switch the quoted question without losing input');

          final plain = 'Всем привет $tag';
          await action(oldId, duringJoin, 'Ответить');
          await tester.enterText(field, plain);
          await checkReply(oldId, duringJoin, plain);
          await tester.pump(const Duration(milliseconds: 200));
          await tester.tap(find
              .descendant(of: composer, matching: find.byIcon(Icons.close))
              .hitTestable());
          await until(
              () => bar().replyTo == null, 'Dismissed quote stayed attached');
          final plainId = await confirm(plain, null);
          debugPrint(
              'PASS DM-H02 dismiss quote then send as a standalone message');

          final location = 'Хорошо, приду $tag';
          await action(questionId, question, 'Ответить');
          await tester.enterText(field, location);
          question = 'Аудитория 821-А $tag';
          await changeQuestion(questionId, question);
          await checkReply(questionId, question, location);
          await confirm(location, questionId);
          debugPrint(
              'PASS DM-H03 peer corrects question while student is composing');

          await tester.tap(find.descendant(
              of: find.byType(AppBar),
              matching: find.byIcon(Icons.more_horiz)));
          await until(
              () => find
                  .text('Поиск сообщений')
                  .hitTestable()
                  .evaluate()
                  .isNotEmpty,
              'Search unavailable');
          await tester.tap(find.text('Поиск сообщений'));
          final search = find.byType(InlineSearchBar);
          final input = find.descendant(of: search, matching: field);
          await until(() => input.hitTestable().evaluate().isNotEmpty,
              'No search field');
          await tester.enterText(input, 'Аудитория 821-А');
          await until(() => history().search.currentTargetId == questionId,
              'The first room number was not found');
          question = 'Аудитория 629-Б $tag';
          await changeQuestion(questionId, question);
          await until(
              () =>
                  history().search.total.value == 0 &&
                  history().search.currentTargetId.isEmpty &&
                  find.text('Не найдено').evaluate().isNotEmpty,
              'Search kept a superseded room number');
          await tester.enterText(input, 'Аудитория 629-Б');
          await until(
              () =>
                  history().search.currentTargetId == questionId &&
                  find.text('1/1').evaluate().isNotEmpty,
              'Search did not find the corrected room');
          await back();
          expect(search, findsNothing);
          debugPrint(
              'PASS DM-H04 obsolete search match disappears after a live edit');

          final afterReturn = 'Спрошу после звонка $tag';
          await action(questionId, question, 'Ответить');
          await tester.enterText(field, afterReturn);
          await closeChat();
          question = 'Встречаемся у деканата $tag';
          await peer.rpc('edit_own_message',
              params: {'p_message_id': questionId, 'p_text': question});
          expect(await idFor(question), questionId);
          await open();
          await until(
              () => history()
                  .messages
                  .any((m) => m.id == questionId && m.text == question),
              'Returned DM history did not pick up the correction made while closed');
          await shown(questionId, question);
          await checkReply(questionId, question, afterReturn);
          await confirm(afterReturn, questionId);
          debugPrint(
              'PASS DM-H05 reopen a pending reply after the peer edited its parent');

          final same = 'Да $tag';
          await action(oldId, duringJoin, 'Ответить');
          await tester.enterText(field, same);
          final firstYes = await confirm(same, oldId);
          await action(questionId, question, 'Ответить');
          await tester.enterText(field, same);
          final secondYes = await confirm(same, questionId);
          expect(firstYes, isNot(secondYes));
          expect((await page()).where((r) => r['text'] == same), hasLength(2));
          debugPrint(
              'PASS DM-H06 identical answers to distinct questions keep two IDs');

          final retained = 'Это ещё не отправлено $tag';
          await tester.enterText(field, retained);
          final countBefore = (await page()).length;
          await action(secondYes, same, 'Выбрать');
          await tester.tap(find.text('Переслать').hitTestable().last);
          await until(() => find.text('Переслать в чат').evaluate().isNotEmpty,
              'Forward picker did not open');
          await tester.pump(const Duration(milliseconds: 400));
          await tester.tap(find.byTooltip('Отмена').hitTestable().last);
          await tester.pump(const Duration(milliseconds: 500));
          expect(find.text('Выбрано 1'), findsOneWidget);
          await back();
          expect(bar().controller.text, retained);
          expect(bar().forwardCount, 0);
          expect((await page()).length, countBefore);
          debugPrint(
              'PASS DM-H07 cancel recipient picker and resume an unsent draft');

          await action(secondYes, same, 'Выбрать');
          await tester.ensureVisible(rowText(questionId, question));
          await tester.pump();
          // In selection mode the row handles taps, not the inner text.
          await tester.tapAt(tester.getCenter(rowText(questionId, question)));
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.text('Выбрано 2'), findsOneWidget);
          await tester.tap(find.text('Удалить').hitTestable().last);
          await tester.pump(const Duration(milliseconds: 350));
          expect(find.text('Будет удалено 1 из 2. Остальные нельзя удалить.'),
              findsOneWidget);
          await tester.tap(find.text('Отмена'));
          await tester.pump(const Duration(milliseconds: 350));
          expect(find.text('Выбрано 2'), findsOneWidget);
          await back();
          expect(bar().controller.text, retained);
          expect((await page()).map((r) => r['id']),
              containsAll([secondYes, questionId]));
          debugPrint(
              'PASS DM-H08 mixed deletion explains the count and cancel preserves both');

          final revision = 'Всем добрый вечер $tag';
          await action(plainId, plain, 'Изменить');
          transport.offlineEdit = true;
          await type(revision);
          await until(
              () => find
                  .text('Не удалось изменить сообщение')
                  .evaluate()
                  .isNotEmpty,
              'The student did not see that the save failed');
          expect(await idFor(plain), plainId);
          expect(bar().controller.text, revision);
          transport.offlineEdit = false;
          await until(() => find.byType(SnackBar).evaluate().isEmpty,
              'Error obscured the retry button');
          await tester.tap(send.hitTestable());
          await until(
              () =>
                  !bar().isSending &&
                  find
                      .byTooltip('Отменить редактирование')
                      .evaluate()
                      .isEmpty &&
                  bar().controller.text == retained,
              'The corrected message did not save after reconnecting');
          expect(await idFor(revision), plainId);
          await shown(plainId, revision);
          expect(bar().controller.text, retained);
          expect((await page()).length, countBefore);
          debugPrint(
              'PASS DM-H09 retry a failed edit without a duplicate or lost draft');

          await action(questionId, question, 'Ответить');
          await checkReply(questionId, question, retained);
          expect(
              history().canEditMessage!(
                  history().messages.singleWhere((m) => m.id == plainId)),
              isTrue,
              reason: 'A recently edited text remains editable by its author');
          await action(plainId, revision, 'Изменить');
          await tester.enterText(field, 'Не сохранять эту правку $tag');
          question = 'Перенесли на завтра $tag';
          await changeQuestion(questionId, question);
          await tester.tap(find.byTooltip('Отменить редактирование'));
          await tester.pump(const Duration(milliseconds: 350));
          await checkReply(questionId, question, retained);
          await confirm(retained, questionId);
          expect(await idFor(revision), plainId);
          expect((await page()).length, countBefore + 1);
          expect(tester.takeException(), isNull);
          debugPrint(
              'PASS DM-H10 cancel correction and use the updated suspended reply');
          return;
        }
        if (!holdPage) {
          final previousAttempts = socketAttempts;
          allowRealtime = Completer<void>();
          await socket.close(WebSocketStatus.goingAway);
          await until(() => socketAttempts > previousAttempts,
              'The SDK never tried reconnecting the dropped socket');
          final missed = await peerWrites('Пока сеть отключена', 'reconnect');
          expect(find.text(missed), findsNothing);
          allowRealtime.complete();
          await until(
              () => find.text(missed).hitTestable().evaluate().isNotEmpty,
              'Message sent during socket downtime missing after reconnection');
          final previous = dmChannels().single;
          expect(await previous.unsubscribe(), 'ok');
          final afterClose =
              await peerWrites('После закрытия канала', 'terminal');
          await until(() => dmChannels().any((c) => !identical(c, previous)),
              'An active chat kept a terminally closed subscription');
          await until(
              () => find.text(afterClose).hitTestable().evaluate().isNotEmpty,
              'Message missing after replacing a terminally closed subscription');
        }
        await type(first);
        await until(() => transport.firstCommitted.isCompleted,
            'The first send was not acknowledged by PostgREST');
        await tester.tap(send);
        expect((await page()).where((r) => r['text'] == first), hasLength(1));
        transport.releaseFirst.complete();
        await until(() => find.text(first).hitTestable().evaluate().isNotEmpty,
            'Sender did not render the sent message');
        expect(transport.sends, 1);
        final incomingId = await peer.rpc('send_dm_message_once', params: {
          'p_chat_id': chat,
          'p_client_key': 'qa-peer-$tag',
          'p_text': incoming
        });
        await until(
            () => find.text(incoming).hitTestable().evaluate().isNotEmpty,
            'Peer message did not arrive in the open conversation');
        await until(() async {
          final notices = await me
              .rpc('get_my_app_notifications', params: {'p_limit': 50}) as List;
          return notices.any((row) =>
              row['data']['message_id'] == incomingId &&
              row['read_at'] != null);
        }, 'A visible incoming message kept an unread notification');
        await action(incomingId as String, incoming, 'Ответить');
        await type(quote);
        await until(
            () async => (await page()).any((r) =>
                r['text'] == quote &&
                r['reply_to_id'] == incomingId &&
                r['author_id'] == me.auth.currentUser?.id),
            'The quote was not stored with its parent');
        await until(() => find.text(quote).hitTestable().evaluate().isNotEmpty,
            'Quoted message did not appear');
        final replyId = (await page())
            .singleWhere((row) => row['text'] == quote)['id'] as String;
        const unfinished = 'Обсудим после пары?';
        await tester.enterText(field, unfinished);
        await action(replyId, quote, 'Изменить');
        await until(() => find.text('Редактирование').evaluate().isNotEmpty,
            'Inline editing did not open');
        await type(edited);
        await until(
            () async => (await page()).any((r) =>
                r['text'] == edited &&
                r['edited_at'] != null &&
                r['reply_to_id'] == incomingId),
            'The edit was not persisted');
        await until(() => find.text('Редактирование').evaluate().isEmpty,
            'Editing did not finish after the server confirmed the change');
        expect(tester.widget<EditableText>(field).controller.text, unfinished);
        expect((await page()).where((r) => r['text'] == unfinished), isEmpty);
        debugPrint('PASS DM saved edit kept the unsent draft and the server quote');
        await closeChat();
        await open();
        await until(
            () =>
                find.text(edited).evaluate().isNotEmpty &&
                find.text(first).evaluate().isNotEmpty,
            'Reopened conversation did not restore the edited history');
        final saved = await page();
        expect(
            saved.where((r) => [first, incoming, edited].contains(r['text'])),
            hasLength(3));
        expect(saved.where((r) => r['text'] == quote), isEmpty);
        if (!holdPage) {
          ChatMessageList messages() =>
              tester.widget<ChatMessageList>(find.byType(ChatMessageList));
          final received = <String>[];
          for (var cycle = 0; cycle < 2; cycle++) {
            final attempts = socketAttempts;
            allowRealtime = Completer<void>();
            transport.disconnected = true;
            await socket.close(WebSocketStatus.goingAway);
            await until(() => socketAttempts > attempts, 'Socket stayed open');
            for (var i = 0; i < 2; i++) {
              final number = received.length + 1;
              final text = await peerWrites('Номер $number', 'ordinal-$number');
              received.add(text);
              expect(find.text(text), findsNothing);
            }
            transport.disconnected = false;
            allowRealtime.complete();
            await until(
                () => messages().messages.any((m) => m.text == received.last),
                'History did not recover after outage ${cycle + 1}');
          }
          final server = (await page())
              .where((r) => received.contains(r['text'])).toList()
            ..sort((a, b) {
              final time = a['created_at'].compareTo(b['created_at']) as int;
              return time == 0 ? a['id'].compareTo(b['id']) as int : time;
            });
          expect(server.map((r) => r['text']), orderedEquals(received));
          final visible = messages().messages.where((m) => received.contains(m.text));
          expect(visible.map((m) => m.id), orderedEquals(server.map((r) => r['id'])));
          debugPrint('PASS E2E-029 four unique server IDs in UI history after two offline cycles');

          final twin = 'Одинаковый текст $tag';
          Future<String> write(SupabaseClient client, String key, String body,
              {String? reply}) async => await client.rpc('send_dm_message_once', params: {
            'p_chat_id': chat, 'p_client_key': '$key-$tag', 'p_text': body,
            if (reply != null) 'p_reply_to': reply,
          }) as String;
          final original = await write(peer, 'twin-original', twin);
          final other = await write(me, 'twin-other', twin);
          for (var i = 0; i < 16; i++) {
            await write(peer, 'distance-$i', 'Сообщение между цитатой и ответом $i $tag');
          }
          final quoted = await write(peer, 'twin-quote', 'Цитата близнеца $tag', reply: original);
          Finder row(String id) => find.byKey(ValueKey('message-$id'));
          final preview = find.descendant(of: row(quoted), matching: find.text(twin));
          await until(() => preview.evaluate().isNotEmpty, 'Duplicate-text quote did not render');
          await tester.ensureVisible(preview);
          expect(row(original).hitTestable(), findsNothing,
              reason: 'The quoted original must be outside the visible viewport');
          await tester.tap(preview);
          await until(() => messages().hoveredMessageId == original &&
              row(original).hitTestable().evaluate().isNotEmpty, 'Original author row was not highlighted');
          expect(messages().hoveredMessageId, isNot(other));
          await until(() => messages().hoveredMessageId == null, 'Quote highlight did not clear');
          debugPrint('PASS E2E-038 tapped an actual quote and highlighted only the original author ID');

          // The student is drafting a reply and wants to check which of two
          // identical messages came first. Keep the draft intact.
          const draft = 'Сначала уточню аудиторию';
          await tester.enterText(field, draft);
          final bar = find.byType(InlineSearchBar);
          final query = find.descendant(of: bar, matching: field);
          Finder control(IconData icon) =>
              find.descendant(of: bar, matching: find.byIcon(icon));
          Future<void> startSearch() async {
            await tester.tap(find.descendant(
                of: find.byType(AppBar), matching: find.byIcon(Icons.more_horiz)));
            await until(() => find.text('Поиск сообщений').hitTestable().evaluate().isNotEmpty,
                'The search menu was not reachable');
            await tester.tap(find.text('Поиск сообщений'));
            await until(() => query.hitTestable().evaluate().isNotEmpty,
                'No search input after tapping the menu item');
            await tester.pump(const Duration(milliseconds: 350));
            expect(tester.widget<EditableText>(query).controller.text, isEmpty);
          }

          await startSearch();
          await tester.enterText(query, '  ОДИНАКОВЫЙ текст  ');
          await tester.pump(const Duration(milliseconds: 450));
          expect(find.text('1/2'), findsOneWidget,
              reason: 'Results must update without a new message or a screen refresh');
          expect(messages().search.currentTargetId, other);
          await tester.tap(control(Icons.keyboard_arrow_up));
          await until(() => row(original).hitTestable().evaluate().isNotEmpty &&
              find.text('2/2').evaluate().isNotEmpty, 'Older result did not come into view');
          expect(messages().search.currentTargetId, original);
          final recent = await write(peer, 'third-twin', twin);
          await until(() => find.text('3/3').evaluate().isNotEmpty,
              'Incoming message changed the selected search result');
          expect(messages().search.currentTargetId, original);
          expect(row(original).hitTestable(), findsOneWidget);
          await tester.tap(control(Icons.keyboard_arrow_up));
          await until(() => row(recent).hitTestable().evaluate().isNotEmpty &&
              find.text('1/3').evaluate().isNotEmpty, 'Newest result did not come into view');
          expect(messages().search.currentTargetId, recent);
          await tester.tap(control(Icons.keyboard_arrow_down));
          await until(() => row(original).hitTestable().evaluate().isNotEmpty &&
              find.text('3/3').evaluate().isNotEmpty, 'Reverse search did not wrap');
          await tester.enterText(query, 'ыъ ьъ');
          await tester.pump();
          expect(messages().search.currentTargetId, isEmpty);
          expect(messages().search.total.value, 0);
          await tester.enterText(query, 'между цитатой');
          await tester.pump();
          expect(messages().search.total.value, 16);
          await tester.tap(control(Icons.close));
          await tester.pump(const Duration(milliseconds: 400));
          expect(bar, findsNothing);
          expect(tester.widget<EditableText>(field).controller.text, draft);
          await startSearch();
          await tester.enterText(query, 'Одинаковый');
          await until(() => row(recent).hitTestable().evaluate().isNotEmpty &&
              find.text('1/3').evaluate().isNotEmpty, 'Same search did not reopen');
          await tester.pump(const Duration(milliseconds: 400));
          await action(recent, twin, 'Выбрать');
          expect(find.text('Выбрано 1'), findsOneWidget);
          expect(bar, findsNothing);
          expect(find.byWidgetPredicate((w) => w is SearchHighlight && w.active),
              findsNothing, reason: 'Do not draw a second highlight during selection');
          await tester.binding.handlePopRoute();
          await tester.pump(const Duration(milliseconds: 350));
          expect(find.text('Выбрано 1'), findsNothing);
          expect(tester.widget<EditableText>(query).controller.text, 'Одинаковый');
          expect(messages().search.currentTargetId, recent);
          await tester.binding.handlePopRoute();
          await tester.pump(const Duration(milliseconds: 350));
          expect(bar, findsNothing);
          expect(find.byType(DirectChatScreen), findsOneWidget);
          expect(tester.widget<EditableText>(field).controller.text, draft);
          expect((await page()).where((r) => r['text'] == draft), isEmpty);
          debugPrint('PASS DM search: duplicate IDs, live insert, arrows, empty, reopen and draft');
        }
        final lost = 'Повтор $tag';
        transport.offlineSend = true;
        await type(lost);
        await until(() => transport.offlineAttempt.isCompleted,
            'Offline send was not attempted');
        final nextDraft = 'Следующее сообщение $tag';
        await tester.enterText(field, nextDraft);
        transport.failOfflineAttempt.complete();
        final retry = find.text('Повторить').hitTestable();
        await until(() => retry.evaluate().isNotEmpty,
            'Offline message missing a retry action');
        expect((await page()).where((r) => r['text'] == lost), isEmpty);
        transport.offlineSend = false;
        transport.loseAcknowledgement = true;
        await tester.tap(retry);
        await until(
            () async =>
                !transport.loseAcknowledgement &&
                (await page()).any((r) => r['text'] == lost) &&
                retry.evaluate().isNotEmpty,
            'The chat lost its pending message after a missing acknowledgement');
        await tester.tap(retry);
        await until(
            () =>
                retry.evaluate().isEmpty &&
                find.text(lost).evaluate().length == 1,
            'Acknowledged retry was not reconciled in the chat');
        expect((await page()).where((r) => r['text'] == lost), hasLength(1));
        expect(tester.widget<EditableText>(field).controller.text, nextDraft);
        final sendError =
            find.text('Отправка не подтверждена. Проверьте сообщение в чате.');
        // A failed retry can enqueue a second snackbar over the send button.
        await until(() => find.byType(SnackBar).evaluate().isEmpty,
            'Earlier send feedback did not dismiss');
        final departed = 'После возврата $tag';
        transport.offlineAttempt = Completer<void>();
        transport.failOfflineAttempt = Completer<void>();
        transport.offlineSend = true;
        await type(departed);
        await until(() => transport.offlineAttempt.isCompleted,
            'Closing scenario did not start a send');
        await closeChat();
        transport.offlineSend = false;
        transport.failOfflineAttempt.complete();
        await tester.pump(const Duration(milliseconds: 250));
        expect(sendError, findsNothing);
        await open();
        await until(() => retry.evaluate().isNotEmpty,
            'Pending send unavailable after leaving the conversation');
        await tester.tap(retry);
        await until(
            () async =>
                (await page()).where((r) => r['text'] == departed).length ==
                    1 &&
                retry.evaluate().isEmpty,
            'Retry failed after reopening the conversation');
        if (!holdPage) {
          await closeChat();
          expect(await dmChannels().single.unsubscribe(), 'ok');
          final inactive = await peerWrites('Пока чат закрыт', 'inactive');
          await tester.pump(const Duration(milliseconds: 1500));
          expect(dmChannels(), isEmpty);
          await open();
          await until(
              () =>
                  dmChannels().length == 1 &&
                  find.text(inactive).hitTestable().evaluate().isNotEmpty,
              'The reopened chat failed to restore its subscription and missed history');
          expect(await dmChannels().single.unsubscribe(), 'ok');
          await tester.pumpWidget(const SizedBox.shrink());
          await DmApi.clearSessionState();
          await me.auth.signOut(scope: SignOutScope.local);
          await tester.pump(const Duration(milliseconds: 1500));
          expect(dmChannels(), isEmpty,
              reason: 'A pending retry recreated the old account subscription');
        }
        expect(tester.takeException(), isNull);
      } finally {
        if (!allowRealtime.isCompleted) allowRealtime.complete();
        if (!transport.releasePage.isCompleted)
          transport.releasePage.complete();
        if (!transport.releaseFirst.isCompleted)
          transport.releaseFirst.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await DmApi.clearSessionState();
        await peer.dispose();
        await Supabase.instance.dispose();
        transport.close();
      }
    }, _LocalSockets());
  }, skip: configs == null);
}
