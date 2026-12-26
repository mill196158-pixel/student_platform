import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:student_platform/src/ui/learning/state/team_cubit.dart';
import 'package:student_platform/src/ui/learning/models/message.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/actions/chat_actions.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/composer/chat_composer_bar.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/search/inline_search_bar.dart';
import 'package:flutter/services.dart';
import 'package:student_platform/src/services/push/push_navigation.dart';
import 'package:student_platform/src/services/push/push_payload.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:student_platform/src/core/auth_session_scope_host.dart';
import 'package:student_platform/src/themes/themes.dart';
import 'package:student_platform/src/ui/info/info_screen.dart';
import 'package:student_platform/src/ui/chats/core/chat_message_cache_store.dart';
import 'package:student_platform/src/ui/chats/my_chats_screen.dart';
import 'package:student_platform/src/ui/learning/team_details_screen.dart';
import 'package:student_platform/src/ui/learning/widgets/fullscreen_image.dart';
import 'package:student_platform/src/ui/learning/tabs/files_tab.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _LocalTransport extends http.BaseClient {
  final inner = IOClient(
      _RealSockets().createHttpClient(null)..findProxy = (_) => 'DIRECT');
  final paths = <String>{};
  String? heldChat;
  final received = Completer<void>(), release = Completer<void>();
  bool failOlder = false;
  bool failSource = false;
  Completer<void>? beforeSourceRead;
  int sourceRequests = 0;
  int olderFailures = 0;
  int olderRequests = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.origin != 'http://127.0.0.1:55321') {
      throw StateError('Local Supabase is required');
    }
    paths.add(request.url.path);
    if (request.url.path.endsWith('/messages') &&
        request.url.queryParameters['select'] == 'created_at') {
      sourceRequests++;
      if (failSource)
        throw const SocketException('Offline reading attachment source');
      await beforeSourceRead?.future.timeout(const Duration(seconds: 15));
    }
    if (request is http.Request &&
        request.url.path.endsWith('/get_chat_messages_page')) {
      final body = jsonDecode(request.body) as Map;
      if (body['p_before_at'] != null) olderRequests++;
      if (failOlder && body['p_before_at'] != null) {
        olderFailures++;
        throw const SocketException('Interrupted older page');
      }
      if (heldChat != null &&
          body['p_chat_id'] == heldChat &&
          !received.isCompleted) {
        final response = await inner.send(request);
        final data = await response.stream.toBytes();
        received.complete();
        await release.future;
        return http.StreamedResponse(Stream.value(data), response.statusCode,
            headers: response.headers, request: request);
      }
    }
    final response = await inner.send(request);
    if (response.statusCode >= 400 &&
        request.url.path.endsWith('/get_chat_messages_page')) {
      final bytes = await response.stream.toBytes();
      final data = jsonDecode(utf8.decode(bytes)) as Map;
      print(
          'History RPC returned HTTP ${response.statusCode} ${data["code"]} ${data["message"]}');
      return http.StreamedResponse(Stream.value(bytes), response.statusCode,
          headers: response.headers, request: request);
    }
    return response;
  }

  @override
  void close() => inner.close();
}

class _RealSockets extends HttpOverrides {}

Future<void> _studentJourney(
  WidgetTester tester,
  SupabaseClient client,
  Map ids,
  String owner,
  String peer,
  String body,
  Future<void> Function(Finder) waitFor,
) async {
  final chat = ids['chat'] as String;
  final first = ids['firstQuestion'] as String;
  final last = ids['lastQuestion'] as String;
  final forwarded = ids['forwarded'] as String;
  final question = ids['question'] as String;
  final answer = ids['answer'] as String;
  final composer = find.byType(ChatComposerBar);
  final field = find.descendant(of: composer, matching: find.byType(TextField));
  final search = find.byType(InlineSearchBar);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final clipboard = <String>[];
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') {
      clipboard.add((call.arguments as Map)['text'] as String);
    }
    return null;
  });
  addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null));

  TeamCubit cubit() => tester.element(composer).read<TeamCubit>();
  ChatComposerBar editor() => tester.widget<ChatComposerBar>(composer);
  Finder row(String id, String text) => find.descendant(
      of: find.byKey(ValueKey('message-$id')),
      matching: find.textContaining(text, findRichText: true));
  Finder tab(String name) =>
      find.descendant(of: find.byType(TabBar), matching: find.text(name));
  Future<void> tap(Finder target) async {
    final visible = target.hitTestable();
    await waitFor(visible);
    await tester.tap(visible.first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
  }

  Future<void> toggleSelection(String id, String text) async {
    // In selection mode the full row is interactive, its Text is inside
    // IgnorePointer. Tap the visible text position in the row.
    final target = row(id, text);
    await waitFor(target);
    await tester.ensureVisible(target.first);
    await tester.pump();
    await tester.tapAt(tester.getCenter(target.first));
    await tester.pump(const Duration(milliseconds: 350));
  }

  Future<void> press(String id, String text, String action) async {
    final target = row(id, text);
    await waitFor(target);
    await tester.ensureVisible(target.first);
    await waitFor(target.hitTestable());
    await tester.longPress(target.hitTestable().first);
    await tester.pump(const Duration(milliseconds: 350));
    await tap(find.text(action));
  }

  Future<void> filesAndBack() async {
    await tap(tab('Файлы'));
    await waitFor(find.byWidgetPredicate((w) => w is FilesTab && w.isActive));
    await tap(tab('Чат'));
    await waitFor(field);
  }

  Future<List<Map<String, dynamic>>> history() async =>
      (await tester.runAsync(() => client
          .from('messages')
          .select('id,author_id,body,reply_to_id')
          .eq('chat_id', chat)
          .order('created_at', ascending: true)))!;

  Future<void> sent(int count) async {
    for (var i = 0; i < 180; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pump(const Duration(milliseconds: 35));
      final rows = cubit().state.chat.where((m) => m.text == answer);
      if (editor().controller.text.isEmpty &&
          rows.length == count &&
          rows.every((m) => !m.isLocal && !m.isSending && !m.isFailed)) break;
    }
    expect(editor().controller.text, isEmpty);
    expect(editor().replyTo, isNull);
    final visible = cubit().state.chat.where((m) => m.text == answer).toList();
    expect(visible, hasLength(count));
    final committed =
        (await history()).where((m) => m['body'] == answer).toList();
    expect(committed, hasLength(count));
    expect(committed.map((m) => m['id']).toSet(),
        visible.map((m) => m.id).toSet());
    expect(committed.every((m) => m['author_id'] == owner), isTrue);
    expect(
        committed.map((m) => m['reply_to_id']), [last, if (count == 2) null]);
    expect(visible.map((m) => m.replyToId), [last, if (count == 2) null]);
    await waitFor(row(visible.last.id, answer).hitTestable());
  }

  await waitFor(field);
  final before = await history();
  expect(before, hasLength(4));
  expect(before.last['body'], body);
  expect(before.where((m) => m['author_id'] == peer).map((m) => m['id']),
      [first, last, forwarded]);
  await tap(find.byTooltip('Ещё'));
  await waitFor(find.text('Поиск по чату'));
  await tester.ensureVisible(find.text('Поиск по чату'));
  await tap(find.text('Поиск по чату'));
  final query = find.descendant(of: search, matching: find.byType(TextField));
  await waitFor(query);
  await tester.enterText(query, question);
  await waitFor(find.text('1/2'));
  expect(
      tester.widget<InlineSearchBar>(search).controller.currentTargetId, last);
  await tap(find.descendant(of: search, matching: find.byTooltip('Вперёд')));
  await waitFor(find.text('2/2'));
  expect(
      tester.widget<InlineSearchBar>(search).controller.currentTargetId, first);
  await waitFor(row(first, question).hitTestable());
  print(
      'PASS SUBJECT 01 two identical questions navigated by ID, later to earlier');

  await filesAndBack();
  await waitFor(find.text('2/2'));
  expect(tester.widget<TextField>(query).controller!.text, question);
  expect(
      tester.widget<InlineSearchBar>(search).controller.currentTargetId, first);
  await waitFor(row(first, question).hitTestable());
  await tap(find.descendant(of: search, matching: find.byTooltip('Закрыть')));
  expect(search, findsNothing);
  print(
      'PASS SUBJECT 02 Files round-trip kept both search text and the older result');

  await tester.enterText(field, answer);
  await tester.pump(const Duration(milliseconds: 400));
  await press(first, question, 'Ответить');
  expect(editor().replyTo?.id, first);
  await filesAndBack();
  expect(editor().controller.text, answer);
  expect(editor().replyTo?.id, first);
  expect(editor().focusNode.hasFocus, isFalse);
  print(
      'PASS SUBJECT 03 leaving focused multiline draft for Files retained exact quote and draft');

  await tap(find.descendant(of: composer, matching: find.byIcon(Icons.close)));
  expect(editor().replyTo, isNull);
  expect(editor().controller.text, answer);
  expect(await history(), before);
  print(
      'PASS SUBJECT 04 cancelling a quote left the draft, with no database writes');

  await press(last, question, 'Ответить');
  expect(editor().replyTo?.id, last);
  await tap(find.byTooltip('Отправить'));
  await sent(1);
  print(
      'PASS SUBJECT 05 changed reply to identical later question and sent once, exact reply_to_id');

  final mine = cubit().state.chat.singleWhere((m) => m.text == answer).id;
  await press(mine, answer, 'Выбрать');
  await waitFor(find.text('Выбрано 1'));
  await toggleSelection(mine, answer);
  await waitFor(field);
  expect(find.text('Копировать'), findsNothing);
  expect(clipboard, isEmpty);
  print(
      'PASS SUBJECT 06 deselecting the final item restored typing without copying');

  await press(mine, answer, 'Выбрать');
  await waitFor(find.text('Выбрано 1'));
  await toggleSelection(forwarded, 'Захватите тетрадь');
  await waitFor(find.text('Выбрано 2'));
  final preserved = await history();
  await tap(find.text('Удалить'));
  await waitFor(find.text('Будет удалено 1 из 2. Остальные нельзя удалить.'));
  await tap(find.text('Отмена'));
  await waitFor(find.text('Выбрано 2'));
  expect(await history(), preserved);
  print(
      'PASS SUBJECT 07 mixed delete only offered my row, cancellation retained both');

  await tap(find.text('Копировать'));
  await waitFor(find.text('Скопировано'));
  expect(clipboard, ['Семинар\nЗахватите тетрадь\n\n$answer']);
  expect(await history(), preserved);
  await tester.binding.handlePopRoute();
  await waitFor(field);
  print(
      'PASS SUBJECT 08 reversed multi-copy ordered visible text, omitted forward metadata');

  await tester.enterText(field, answer);
  await tester.pump();
  await tap(find.byTooltip('Отправить'));
  await sent(2);
  print(
      'PASS SUBJECT 09 deliberately resent identical text without attaching stale quote');

  await tester.binding.handlePopRoute();
  await waitFor(find.text('Информация о предмете'));
  await tap(find.text('Чат'));
  await waitFor(find.byType(TeamDetailsScreen));
  await waitFor(field);
  await waitFor(find.byKey(ValueKey('message-$mine')));
  expect(cubit().state.team.id, ids['team']);
  expect(cubit().state.chat.map((m) => m.chatId).toSet(), {chat});
  expect(cubit().state.chat.map((m) => m.id).toSet(), hasLength(6));
  expect(cubit().state.chat, hasLength(6));
  await sent(2);
  print(
      'PASS SUBJECT 10 reentry via materials restored both distinct sends, blank editor and no duplicates');
}

void main() {
  final configFile = Platform.environment['STUDENT_MATERIALS_LOCAL_CONFIG'];
  final manifestFile = Platform.environment['STUDENT_MATERIALS_LOCAL_MANIFEST'];
  if (configFile != null && manifestFile != null) {
    // Preserve Navigator's pointer cancellation when a menu opens mid-hold.
    LiveTestWidgetsFlutterBinding()
      ..framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps
      ..shouldPropagateDevicePointerEvents = true;
  }
  test('copy keeps nested forward text without transport keys or file URLs',
      () {
    String forward(String caption, String text) => '__FG__:${jsonEncode({
              'fg': 1,
              'from': 'source-id',
              'caption': caption,
              'items': [
                {
                  'id': 'message-id',
                  'x': text,
                  'f': [
                    {'url': 'https://example.invalid/private'}
                  ]
                },
              ],
            })}';
    final note = Message(
        id: 'note',
        chatId: 'chat',
        authorId: 'author',
        authorName: 'QA',
        authorLogin: 'qa',
        at: DateTime.utc(2026),
        text: forward('К зачёту', forward('Семинар', 'Захватите тетрадь')));
    expect(ChatActions.copyTextForMessage(note),
        'К зачёту\nСеминар\nЗахватите тетрадь');
    expect(
        ChatActions.copyTextForMessage(
            note.copyWith(text: '__FG__:{"from":"invalid"')),
        isEmpty);
    expect(
        ChatActions.copyTextForMessage(
            note.copyWith(text: '  Вторая пара\nКорпус Б  ')),
        'Вторая пара\nКорпус Б');
  });
  test('copy a server forward without exposing its serialized body', () {
    final note = Message.fromJson({
      'msg_type': 'forward',
      'body': jsonEncode({
        'from_chat_id': 'internal-source',
        'items': [
          {
            'text': 'Принесите чертёж',
            'attachments': [
              {'name': 'Схема.dwg', 'url': 'https://example.invalid/private'}
            ],
          },
          {'text': 'На следующую пару', 'attachments': []},
        ],
      }),
    });
    expect(note.forward?.items, hasLength(2));
    expect(ChatActions.copyTextForMessage(note),
        'Принесите чертёж\nНа следующую пару');
  });
  const rejected = '{"from_chat_id":"internal","items":[{"text":"Ответ"}]}';
  Message serverForward(String body) =>
      Message.fromJson({'msg_type': 'forward', 'body': body});
  test('copy rejects a missing or oversized server payload', () {
    for (final body in [
      rejected,
      jsonEncode({
        'from_chat_id': 'private',
        'items': List.filled(31, {'text': 'Скрыто', 'attachments': []}),
      }),
      '{"forward":{"from_chat_id":"internal","items":[',
    ]) {
      final message = serverForward(body);
      expect(message.forward, isNull);
      expect(ChatActions.copyTextForMessage(message), isEmpty);
    }
  });
  test('copy drops transport JSON inside a group forward without losing adjacent text', () {
    final wire = '__FG__:${jsonEncode({
      'fg': 1,
      'caption': 'Лекция',
      'items': [
        {'x': rejected},
        {'x': jsonEncode({'forward': jsonDecode(rejected)})},
        {'x': 'Дополнение'},
      ],
    })}';
    final message = Message.fromJson({'msg_type': 'text', 'body': wire});
    expect(ChatActions.copyTextForMessage(message), 'Лекция\nДополнение');
  });
  test('copy drops transport JSON nested inside typed items', () {
    final message = serverForward(jsonEncode({
      'from_chat_id': 'source',
      'items': [
        {'text': 'Задание', 'attachments': []},
        {'text': rejected, 'attachments': []},
        {'text': '{"fg":1,"from":"source","items":[]}', 'attachments': []},
      ],
    }));
    expect(message.forward?.items, hasLength(3));
    expect(ChatActions.copyTextForMessage(message), 'Задание');
  });
  test('copy preserves ordinary JSON code sent by students', () {
    const code = '{"forward":true, "items":[{"text":"Ответ"}], "page":3}';
    final message = Message.fromJson({'msg_type': 'text', 'body': code});
    expect(ChatActions.copyTextForMessage(message), code);
    final forwarded = serverForward(jsonEncode({
      'from_chat_id': 'source',
      'items': [{'text': code, 'attachments': []}],
    }));
    expect(ChatActions.copyTextForMessage(forwarded), code);
  });
  testWidgets('online subject opens its real team chat and returns from Files',
      (tester) async {
    final config = jsonDecode(File(configFile!).readAsStringSync()) as Map;
    final ids = jsonDecode(File(manifestFile!).readAsStringSync()) as Map;
    final title = 'QA subject ${(ids['offering'] as String).substring(0, 8)}';
    final body =
        'QA subject discussion ${(ids['message'] as String).substring(0, 8)}';
    final transport = _LocalTransport();
    SharedPreferences.setMockInitialValues({});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.app_links/events'),
        (_) async => null);
    messenger.setMockMethodCallHandler(
        const MethodChannel('keyboard_image_channel'), (_) async => null);
    await initializeDateFormatting('ru');
    await tester.runAsync(() => Supabase.initialize(
        url: 'http://127.0.0.1:55321',
        publishableKey: config['anonKey'] as String,
        httpClient: transport,
        authOptions: const FlutterAuthClientOptions(
            autoRefreshToken: false, detectSessionInUri: false)));
    final client = Supabase.instance.client;
    addTearDown(transport.close);
    await tester.runAsync(() => client.auth.signInWithPassword(
        email: config['email'] as String,
        password: config['password'] as String));
    expect(client.auth.currentUser?.id == config['recipientId'], isTrue);
    await tester.pumpWidget(AuthSessionScopeHost(
        child: MaterialApp(
            theme: AppTheme.light().data, home: const InfoScreen())));
    Future<void> waitFor(Finder finder) async {
      for (var frame = 0; frame < 140 && finder.evaluate().isEmpty; frame++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)));
        await tester.pump(const Duration(milliseconds: 30));
      }
      if (finder.evaluate().isEmpty && ids.containsKey('older')) {
        final panel = find.byType(FilesTab, skipOffstage: false);
        if (panel.evaluate().isNotEmpty) {
          final rows = panel.evaluate().first.read<TeamCubit>().state.chat;
          print(
              'UI missing $finder, requests=${transport.paths}, rows=${rows.length}, targetLoaded=${rows.any((r) => r.id == ids['older'])}, labels=${find.byType(Text).evaluate().map((e) => (e.widget as Text).data).whereType<String>().where((s) => s.contains('source') || s.contains('недоступно')).take(6).toList()}');
        }
      }
      expect(finder, findsWidgets);
      await tester.pump(const Duration(milliseconds: 300));
    }

    if (ids['switch'] == true) {
      transport.heldChat = ids['chat'] as String;
      await tester.pumpWidget(AuthSessionScopeHost(
          child: MaterialApp(
              theme: AppTheme.light().data, home: const MyChatsScreen())));
      final first = find.byKey(ValueKey<String>(ids['chat'] as String));
      final second = find.byKey(ValueKey<String>(ids['otherChat'] as String));
      await waitFor(first);
      await tester.ensureVisible(first);
      await waitFor(first.hitTestable());
      await tester.tap(first.hitTestable().first);
      for (var n = 0; n < 140 && !transport.received.isCompleted; n++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump(const Duration(milliseconds: 30));
      }
      expect(transport.received.isCompleted, isTrue);
      await tester.binding.handlePopRoute();
      await waitFor(second);
      await tester.ensureVisible(second);
      await waitFor(second.hitTestable());
      await tester.tap(second.hitTestable().first);
      final sibling = find.text('Sibling source ${ids['chat']}');
      await waitFor(sibling);
      transport.release.complete();
      for (var i = 0; i < 15; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump(const Duration(milliseconds: 30));
      }
      expect(sibling.hitTestable(), findsOneWidget);
      expect(find.text(body), findsNothing);
      final state = tester.element(sibling.first).read<TeamCubit>().state;
      expect(state.team.id, ids['otherTeam']);
      expect(state.chat.map((m) => m.chatId).toSet(), {ids['otherChat']});
      print('PASS 034 late response from first team left second chat intact');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await Supabase.instance.dispose();
      return;
    }
    await waitFor(find.text(title));
    await tester.ensureVisible(find.text(title).first);
    await tester.tap(find.text(title).first);
    await waitFor(find.text('Информация о предмете'));
    final action = find.text('Чат');
    await waitFor(action);
    await tester.ensureVisible(action.first);
    await tester.tap(action.first);
    await waitFor(find.byType(TeamDetailsScreen));
    await waitFor(find.text(body));
    if (ids['uiStudent'] == true) {
      await _studentJourney(tester, client, ids, config['recipientId'] as String,
          config['peerId'] as String, body, waitFor);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await Supabase.instance.dispose().timeout(const Duration(seconds: 12));
      return;
    }
    if (ids['pushSame'] == true) {
      PushNavigation.markReady();
      final current = tester.element(find.text(body).first);
      unawaited(PushNavigation.handle(
          current,
          PushPayload(
            type: 'team_message',
            version: 1,
            chatId: ids['chat'],
            teamId: ids['team'],
            messageId: ids['message'],
          ),
          force: true));
      for (var i = 0; i < 28; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump(const Duration(milliseconds: 30));
      }
      expect(
          find.byType(TeamDetailsScreen, skipOffstage: false), findsOneWidget);
      expect(find.text(body).hitTestable(), findsOneWidget);
      await tester.binding.handlePopRoute();
      await waitFor(find.text('Информация о предмете'));
      final outgoing = find.byType(TeamDetailsScreen, skipOffstage: false);
      for (var frame = 0;
          frame < 80 && outgoing.evaluate().isNotEmpty;
          frame++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 25));
      }
      expect(outgoing, findsNothing);
      PushNavigation.markNotReady();
      await tester.pumpWidget(const SizedBox.shrink());
      await Supabase.instance.dispose();
      print(
          'PASS 037 PushNavigation delivered an actual data payload to the open subject route; one Back returned to materials. Transport delivery independent.');
      return;
    }
    if (ids['uiSearch'] == true) {
      final cubit = tester.element(find.text(body).first).read<TeamCubit>();
      expect(cubit.state.chat, hasLength(100));
      final source = 'Older source: ${ids['chat']}';
      expect(cubit.state.chat.any((m) => m.id == ids['older']), isFalse);
      // Opening history must work even if sending has not been authorised.
      final menu = find.byTooltip('Ещё').hitTestable();
      await waitFor(menu);
      await tester.tap(menu);
      final search = find.text('Поиск по чату');
      await waitFor(search);
      await tester.ensureVisible(search);
      await waitFor(search.hitTestable());
      await tester.tap(search);
      final bar = find.byType(InlineSearchBar);
      final query = find.descendant(of: bar, matching: find.byType(TextField));
      await waitFor(query);
      await tester.enterText(query, 'older source');
      final more = find.text('Искать в более ранних сообщениях');
      await waitFor(more.hitTestable());
      expect(transport.olderRequests, 0);
      transport.failOlder = true;
      await tester.tap(more);
      final retry = find.text('Не удалось загрузить. Повторить');
      await waitFor(retry.hitTestable());
      expect(transport.olderFailures, 1);
      expect(cubit.state.chat, hasLength(100));
      transport.failOlder = false;
      await tester.tap(retry);
      await tester.tap(retry);
      await waitFor(find.text(source).hitTestable());
      expect(find.text('1/1'), findsOneWidget);
      expect(tester.widget<InlineSearchBar>(bar).controller.currentTargetId, ids['older']);
      expect(cubit.state.chat.map((m) => m.id).toSet(), hasLength(123));
      expect(transport.olderRequests, 2);
      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(milliseconds: 350));
      expect(bar, findsNothing);
      expect(find.byType(TeamDetailsScreen), findsOneWidget);
      expect(find.text(source).hitTestable(), findsOneWidget);
      print('PASS subject search: 100 loaded, fault, double retry, target visible among 123, Back kept chat');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await Supabase.instance.dispose();
      return;
    }
    if (ids['uiPaging'] == true) {
      final list = find.descendant(
          of: find.byType(TeamDetailsScreen), matching: find.byType(ListView));
      await waitFor(list);
      final scrollable = find
          .descendant(of: list.last, matching: find.byType(Scrollable))
          .first;
      final position = tester.state<ScrollableState>(scrollable).position;
      final cubit = tester.element(scrollable).read<TeamCubit>();
      final initial = cubit.state.chat.map((m) => m.id).toSet();
      expect(initial, hasLength(100));
      transport.failOlder = true;
      position.jumpTo(position.maxScrollExtent);
      for (var i = 0; i < 100 && transport.olderFailures == 0; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump(const Duration(milliseconds: 30));
      }
      expect(transport.olderFailures, greaterThan(0));
      expect(cubit.state.chat.map((m) => m.id).toSet(), initial);
      transport.failOlder = false;
      position.jumpTo(position.maxScrollExtent - 450);
      await tester.pump();
      position.jumpTo(position.maxScrollExtent);
      for (var i = 0; i < 150 && cubit.state.chat.length < 123; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump(const Duration(milliseconds: 30));
      }
      final all = cubit.state.chat;
      expect(all, hasLength(123));
      expect(all.map((m) => m.id).toSet(), hasLength(123));
      expect(all.map((m) => m.id).toSet(), containsAll(initial));
      expect(
          [for (final m in all) m.text].where((s) => s.startsWith('Sequence ')),
          [for (var n = 1; n <= 120; n++) 'Sequence $n']);
      print(
          'PASS 028 ordinary scroll retained 100 entries on network failure, retried to all 123 rows, ordered, no duplicates');
      final sent = await tester.runAsync(
          () => cubit.sendMessage('CAD student', 'After older pages'));
      expect(sent, isNotNull);
      final confirmed = await tester.runAsync(() => client
          .from('messages')
          .select('id')
          .eq('id', sent!)
          .eq('chat_id', ids['chat'])
          .single());
      expect(confirmed?['id'], sent);
      expect(cubit.state.chat.map((m) => m.id).toSet(),
          {...all.map((m) => m.id), sent});
      print(
          'PASS 028 all previously loaded older rows survived a confirmed ordinary send');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await Supabase.instance.dispose();
      return;
    }
    await tester.tap(find.text('Файлы').first);
    await tester.pump(const Duration(milliseconds: 350));
    if (ids.containsKey('older')) {
      final panel = find.byType(FilesTab);
      final documents =
          find.descendant(of: panel, matching: find.text('Файлы'));
      await waitFor(documents);
      await tester.tap(documents.first);
      await waitFor(find.text('Plan.dwg'));
      final sibling = await tester.runAsync(() => client
          .from('chat_files')
          .select('id')
          .eq('file_name', 'Plan.dwg')
          .inFilter('chat_id', [ids['chat'], ids['otherChat']]));
      expect(sibling, hasLength(2));
      await tester.tap(find.text('Plan.dwg').first);
      await waitFor(find.byType(FullscreenFileViewer));
      await tester.binding.handlePopRoute();
      await waitFor(find.text('Plan.dwg').hitTestable());
      expect(find.byType(TeamDetailsScreen), findsOneWidget);
      print('PASS 036 preview returned to the same Files tab');

      Finder source(String name) => find.byTooltip('К сообщению: $name');
      Future<void> returnAfterFailedLookup() async {
        final error = find.text('Не удалось загрузить сообщение. Попробуйте ещё раз.');
        await waitFor(error);
        // A second failed lookup must not match the first, still visible toast
        // while the controller is animating to Chat.
        ScaffoldMessenger.of(tester.element(find.byType(TeamDetailsScreen))).removeCurrentSnackBar();
        await tester.pump();
        expect(error, findsNothing);
        final files = find.text('Файлы').first.hitTestable();
        await waitFor(files);
        await tester.tap(files);
        await waitFor(find.byWidgetPredicate((w) => w is FilesTab && w.isActive));
      }
      expect(source('Unattached.dwg'), findsNothing);
      await waitFor(source('Plan.dwg'));
      transport.failSource = true;
      await tester.tap(source('Plan.dwg'));
      await returnAfterFailedLookup();
      expect(find.text('Сообщение не найдено или недоступно.'), findsNothing);
      transport.failSource = false;
      await waitFor(source('Plan.dwg'));
      print(
          'PASS 039 connection failure was distinguished from a removed attachment source');
      final clock = Stopwatch()..start();
      await tester.tap(source('Plan.dwg'));
      final target = find.byKey(ValueKey('message-${ids['older']}'));
      await waitFor(target);
      await waitFor(find
          .descendant(of: target, matching: find.textContaining('Plan.dwg'))
          .hitTestable());
      final active = tester
          .element(find.byType(FilesTab, skipOffstage: false).first)
          .read<TeamCubit>();
      final sourceRow =
          active.state.chat.singleWhere((m) => m.id == ids['older']);
      expect(sourceRow.chatId, ids['chat']);
      expect(sourceRow.authorId, config['peerId'] ?? config['recipientId']);
      expect(
          active.state.chat.any((m) => m.id == ids['otherMessage']), isFalse);
      print(
          'PASS 033 duplicate file name isolated to selected material, original author verified');
      print(
          'PASS 032 selected visible original outside first 100, ${clock.elapsedMilliseconds} ms');
      await tester.tap(find.text('Файлы').first);
      await waitFor(source('Removed.dwg'));
      final chat = ids['chat'] as String;
      final unavailable = ids['unavailable'] as String;
      final originalIds = active.state.chat.map((row) => row.id).toSet();
      expect(originalIds, contains(unavailable));

      // The older page is outside the normal 120-message tail. Also reproduce
      // a previous launch whose saved tail still included both drawings.
      final previous = active.state.chat.take(100).toList();
      final previousIds = previous.map((row) => row.id).toSet();
      expect(previousIds, containsAll([unavailable, sourceRow.id]));
      await ChatMessageCacheStore.replace(chatId: chat, messages: previous);
      final prefs = await SharedPreferences.getInstance();
      final legacyKey = 'team_chat_snapshot_v1_${active.state.team.id}';
      await prefs.setString(legacyKey, jsonEncode(previous));
      transport.failSource = true;
      await tester.tap(source('Removed.dwg'));
      await returnAfterFailedLookup();
      expect(active.state.chat.map((row) => row.id).toSet(), originalIds);
      expect(ChatMessageCacheStore.peek(chat).messages.map((row) => row.id),
          contains(unavailable));
      transport.failSource = false;
      await waitFor(source('Removed.dwg'));
      await tester.ensureVisible(source('Removed.dwg'));
      await waitFor(source('Removed.dwg').hitTestable());
      // Race the real deletion against an already initiated lookup. Otherwise
      // a fast Files realtime update can remove the button before the tap.
      final paused = transport.beforeSourceRead = Completer<void>();
      final beforeDelete = transport.sourceRequests;
      try {
        await tester.tap(source('Removed.dwg'));
        for (var n = 0; n < 100 && transport.sourceRequests == beforeDelete; n++) {
          await tester.pump(const Duration(milliseconds: 25));
        }
        expect(transport.sourceRequests, greaterThan(beforeDelete));
        await tester.runAsync(() => client
            .from('messages')
            .delete()
            .eq('id', unavailable)
            .eq('chat_id', chat));
        final deleted = await tester.runAsync(() => client
            .from('messages')
            .select('id')
            .eq('id', unavailable)
            .maybeSingle());
        expect(deleted, isNull);
      } finally {
        transport.beforeSourceRead = null;
        paused.complete();
      }
      await waitFor(find.text('Сообщение не найдено или недоступно.'));
      expect(find.byType(TeamDetailsScreen), findsOneWidget);
      expect(find.text('Removed source ${ids['chat']}').hitTestable(),
          findsNothing);
      expect(active.state.chat.map((row) => row.id).toSet(),
          originalIds.difference({unavailable}));
      expect(ChatMessageCacheStore.peek(chat).messages.map((row) => row.id),
          isNot(contains(unavailable)));
      await ChatMessageCacheStore.clearUser(client.auth.currentUser!.id);
      final saved = await ChatMessageCacheStore.read(chat);
      expect(saved.messages.map((row) => row.id).toSet(),
          previousIds.difference({unavailable}));
      final legacy = jsonDecode(prefs.getString(legacyKey)!) as List;
      expect(legacy.map((row) => row['id']).toSet(),
          previousIds.difference({unavailable}));
      print('PASS 039 offline retained the page, confirmed deletion removed '
          'only the missing source from chat, memory and both saved snapshots');
      await tester.tap(find.text('Файлы').first);
      await waitFor(source('Plan.dwg'));
      final ack =
          File(manifestFile.replaceFirst(RegExp(r'\.json$'), '.revoked'));
      await tester.runAsync(() async {
        await File(manifestFile.replaceFirst(RegExp(r'\.json$'), '.revoke'))
            .create();
        for (var i = 0; i < 180 && !await ack.exists(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 60));
        }
      });
      expect(ack.existsSync(), isTrue);
      final previousRequests = transport.sourceRequests;
      ScaffoldMessenger.of(tester.element(source('Plan.dwg')))
          .removeCurrentSnackBar();
      await tester.pump();
      await tester.tap(source('Plan.dwg'));
      for (var n = 0;
          n < 120 && transport.sourceRequests == previousRequests;
          n++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 25));
      }
      expect(transport.sourceRequests, greaterThan(previousRequests));
      await waitFor(find.text('Сообщение не найдено или недоступно.'));
      expect(find.byType(TeamDetailsScreen), findsOneWidget);
      final denial = await tester.runAsync(() async {
        try {
          await client.rpc('get_chat_messages_page',
              params: {'p_chat_id': ids['chat'], 'p_limit': 1});
          return null;
        } on PostgrestException catch (error) {
          return (error.code, error.message);
        }
      });
      expect(denial, ('P0001', 'forbidden'));
      expect(active.state.chat.map((row) => row.id),
          isNot(contains(sourceRow.id)));
      expect(find.byKey(ValueKey('message-${sourceRow.id}')), findsNothing);
      print(
          'PASS 032/039 stale file click after membership removal received denial from current-user history RPC');

      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(milliseconds: 400));
      await waitFor(find.text('Информация о предмете'));
      for (var frame = 0;
          frame < 40 && find.byType(TeamDetailsScreen).evaluate().isNotEmpty;
          frame++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump(const Duration(milliseconds: 25));
      }
      expect(find.byType(TeamDetailsScreen), findsNothing);
    } else {
      await tester.tap(find.text('Чат').first);

      await waitFor(find.text(body));
    }
    expect(
        transport.paths,
        containsAll([
          '/auth/v1/token',
          '/rest/v1/teams',
          '/rest/v1/chats',
          '/rest/v1/rpc/get_chat_messages_page'
        ]));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await Supabase.instance.dispose().timeout(const Duration(seconds: 12));
  }, skip: configFile == null || manifestFile == null);
}
