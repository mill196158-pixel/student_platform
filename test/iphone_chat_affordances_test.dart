import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:student_platform/src/core/auth_session_scope_host.dart';
import 'package:student_platform/src/ui/chats/forward/forward_picker.dart';
import 'package:student_platform/src/ui/chats/my_chats_screen.dart';
import 'package:student_platform/src/ui/learning/models/message.dart';
import 'package:student_platform/src/ui/learning/models/team.dart';
import 'package:student_platform/src/ui/learning/state/team_cubit.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/actions/chat_actions.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/composer/chat_composer_gate.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/message_bubble.dart';
import 'package:student_ui/student_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'package:student_platform/src/ui/learning/tabs/chat/messages/chat_message_list.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/search/chat_search_controller.dart';

import 'chat_file_durable_receipt_test.dart' show signInWithFileSession;
import 'my_chats_cache_only_widget_test.dart'
    show captureChatFrame, loadChatFonts;

const _owner = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const _chatId = '11111111-1111-4111-8111-111111111111';
const _teamId = '22222222-2222-4222-8222-222222222222';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadChatFonts);

  void portrait(WidgetTester tester) {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    tester.view.padding = const FakeViewPadding(top: 47, bottom: 34);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetPadding);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  }

  Future<void> initSupabase(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    const links = MethodChannel('com.llfbandit.app_links/events');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(links, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(links, null));
    await tester.runAsync(() async {
      await Supabase.initialize(
        url: 'https://example.test',
        publishableKey: 'test',
        authOptions: const FlutterAuthClientOptions(autoRefreshToken: false),
        httpClient: MockClient((request) async {
          final data = request.url.path.endsWith('/get_my_chat_summaries')
              ? [
                  {
                    'chat_id': _chatId,
                    'chat_type': 'team_main',
                    'team_id': _teamId,
                    'team_name': 'Проектная команда',
                    'title': 'Проектная команда',
                    'settings_exists': true,
                    'unread_count': 0,
                    'last_message_at': '2026-01-01T00:00:00Z',
                  },
                  {
                    'chat_id': '33333333-3333-4333-8333-333333333333',
                    'chat_type': 'team_main',
                    'team_id': '44444444-4444-4444-8444-444444444444',
                    'team_name': 'Физика',
                    'title': 'Физика',
                    'settings_exists': true,
                    'unread_count': 0,
                    'last_message_at': '2025-12-24T00:00:00Z',
                  },
                ]
              : const [];
          return http.Response(jsonEncode(data), 200,
              request: request, headers: {'content-type': 'application/json'});
        }),
      );
      await signInWithFileSession(Supabase.instance.client, 'owner', _owner);
    });
    addTearDown(() async => Supabase.instance.dispose());
  }

  testWidgets('composer keeps its footprint while the session is pending',
      (tester) async {
    portrait(tester);
    final status = ValueNotifier<String?>('Подключение к чату…');
    final input = FocusNode();
    final controller = TextEditingController();
    addTearDown(status.dispose);
    addTearDown(input.dispose);
    addTearDown(controller.dispose);
    var sends = 0;

    const viewport = Key('short-chat-viewport');
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(platform: TargetPlatform.iOS),
      home: Scaffold(
        body: Column(
          children: [
            const Expanded(child: SizedBox(key: viewport)),
            ValueListenableBuilder(
              valueListenable: status,
              builder: (_, state, __) => ChatComposerGate(
                status: state,
                child: SafeArea(
                  top: false,
                  child: Row(
                    children: [
                      Expanded(
                          child: TextField(
                              controller: controller, focusNode: input)),
                      IconButton(
                          onPressed: () => sends++,
                          icon: const Icon(Icons.send)),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    ));
    final before = tester.getRect(find.byKey(viewport));
    expect(find.byTooltip('Подключение к чату…'), findsOneWidget);
    expect(find.byType(TextField).hitTestable(), findsNothing);
    await tester.tapAt(tester.getCenter(find.byType(TextField)));
    expect(input.hasFocus, isFalse);
    expect(sends, 0);
    status.value = null;
    await tester.pump();
    expect(tester.getRect(find.byKey(viewport)), before);
    await tester.enterText(find.byType(TextField), 'Готово');
    await tester.tap(find.byIcon(Icons.send));
    expect(sends, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('short and quoted previews stay in their measured bounds',
      (tester) async {
    portrait(tester);
    for (final width in [96.0, 105.0, 320.0, 390.0]) {
      final bubble = GlobalKey();
      await tester.pumpWidget(MaterialApp(
        theme: ProductTheme.build().copyWith(platform: TargetPlatform.iOS),
        home: Scaffold(
          body: SizedBox(
            width: width,
            child: MessageBubble(
              boundaryKey: bubble,
              selected: true,
              localOnlyUserId: _owner,
              showAvatar: false,
              reserveAvatarSpace: false,
              time: '12:40',
              replyPreview: 'Завтра?',
              message: Message(
                id: 'reply',
                chatId: _chatId,
                authorId: 'peer',
                authorLogin: 'peer',
                authorName: 'Собеседник',
                text: 'После занятий',
                at: DateTime(2026, 11, 25),
              ),
            ),
          ),
        ),
      ));
      expect(tester.takeException(), isNull, reason: 'preview width $width');
      expect(tester.getRect(find.byKey(bubble)).right, lessThanOrEqualTo(width));
      expect(find.text('Завтра?'), findsOneWidget);
      expect(find.text('После занятий'), findsOneWidget);
    }
  });

  testWidgets('first outside tap dismisses a long-press menu without actions',
      (tester) async {
    portrait(tester);
    await initSupabase(tester);
    const team = Team(
        id: _teamId,
        name: 'Проектная команда',
        teacher: '',
        groupCode: '',
        icon: '📚');
    final cubit = TeamCubit(team);
    final message = Message(
        id: 'm1',
        chatId: _chatId,
        authorId: 'peer',
        authorLogin: 'peer',
        authorName: 'Собеседник',
        text: 'Открыть меню',
        at: DateTime(2026, 11, 25));
    addTearDown(cubit.close);
    var menuActions = 0;
    var sourceTaps = 0;
    var selections = 0;
    Rect? anchor;
    final boundary = GlobalKey();
    final menuBoundary = GlobalKey();
    final destinations = <ForwardTarget?>[];
    Future<void> waitForRecipient() async {
      for (var i = 0;
          i < 80 && find.text('Проектная команда').evaluate().isEmpty;
          i++) {
        await tester.pump(const Duration(milliseconds: 30));
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)));
      }
      expect(find.text('Проектная команда'), findsOneWidget);
    }

    await tester.pumpWidget(AuthSessionScopeHost(
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ProductTheme.build().copyWith(platform: TargetPlatform.iOS),
        builder: (_, child) => RepaintBoundary(key: menuBoundary, child: child),
        home: BlocProvider.value(
          value: cubit,
          child: Scaffold(body: Builder(builder: (context) {
            void countAction() => menuActions++;
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => sourceTaps++,
              child: Stack(
                children: [
                  const SizedBox.expand(),
                  Positioned(
                    left: 24,
                    top: 200,
                    child: Builder(builder: (bubbleContext) {
                      return GestureDetector(
                        onLongPress: () {
                          final box =
                              bubbleContext.findRenderObject()! as RenderBox;
                          ChatActions.showMessageActions(
                            context,
                            message,
                            targetRect: anchor ??
                                (box.localToGlobal(Offset.zero) & box.size),
                            onReply: countAction,
                            onForward: () async {
                              countAction();
                              final result = await Navigator.of(context)
                                  .push<ForwardTarget>(
                                MaterialPageRoute(
                                    builder: (context) => RepaintBoundary(
                                      key: boundary,
                                      child: MediaQuery(
                                        data: MediaQuery.of(context).copyWith(
                                          textScaler: const TextScaler.linear(1.4),
                                        ),
                                        child: MyChatsScreen(
                                          pickMode: true,
                                          pickIsCurrent: () => true,
                                          enableRealtime: false,
                                        ),
                                      ),
                                    )),
                              );
                              destinations.add(result);
                            },
                            onTogglePin: () async => countAction(),
                            onDeleteIfAllowed: () async => countAction(),
                            onReact: (_) => countAction(),
                            onSelect: () => selections++,
                          );
                        },
                        child: Text(message.text),
                      );
                    }),
                  ),
                ],
              ),
            );
          })),
        ),
      ),
    ));

    Future<void> openMenu() async {
      await tester.longPress(find.text(message.text).first);
      await tester.pumpAndSettle();
      expect(find.text('Переслать'), findsOneWidget);
    }

    tester.view.physicalSize = const Size(320, 640);
    await tester.pumpAndSettle();
    await openMenu();
    await captureChatFrame(tester, menuBoundary, 'long-press');
    expect(find.byType(MessageBubble), findsNothing);
    expect(find.text('👍').hitTestable(), findsOneWidget);
    for (final label in [
      'Ответить', 'Скопировать', 'Закрепить', 'Переслать', 'Выбрать'
    ]) {
      expect(find.text(label).hitTestable(), findsOneWidget);
    }
    await tester.tapAt(const Offset(308, 606));
    await tester.pumpAndSettle();
    expect(find.text('Переслать'), findsNothing);
    expect(menuActions, 0);
    expect(sourceTaps, 0);
    anchor = const Rect.fromLTWH(24, -240, 230, 1040);
    await openMenu();
    await captureChatFrame(tester, menuBoundary, 'long-press-tall');
    expect(find.text('Выбрать').hitTestable(), findsOneWidget);
    await tester.tapAt(const Offset(310, 28));
    await tester.pumpAndSettle();
    expect(find.text('Переслать'), findsNothing);
    expect(sourceTaps, 0);

    // If the keyboard leaves a scrollable action menu, a drag must scroll
    // the menu without executing the command under the releasing finger.
    tester.view.viewInsets = const FakeViewPadding(bottom: 350);
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpAndSettle();
    await openMenu();
    await tester.drag(find.text('Закрепить'), const Offset(0, -68));
    await tester.pumpAndSettle();
    expect(menuActions, 0);
    expect(selections, 0);
    expect(find.text('Выбрать').hitTestable(), findsOneWidget);
    await captureChatFrame(tester, menuBoundary, 'long-press-keyboard');
    await tester.tap(find.text('Выбрать').hitTestable());
    await tester.pumpAndSettle();
    expect(selections, 1);
    tester.view.resetViewInsets();
    await tester.pumpAndSettle();

    Future<void> choose() async {
      await openMenu();
      await tester.tap(find.text('Переслать'));
      await tester.pump();
      await waitForRecipient();
      await tester.pumpAndSettle();
      expect(
          tester
              .widget<FilledButton>(
                  find.widgetWithText(FilledButton, 'Продолжить'))
              .onPressed,
          isNull);
      await tester.tap(find.text('Проектная команда').hitTestable());
      await tester.pump();
      final tile = tester
          .widget<ListTile>(find.widgetWithText(ListTile, 'Проектная команда'));
      expect(tile.selected, isTrue);
      expect(find.text('Кому: Проектная команда'), findsOneWidget);
      expect(destinations, hasLength(menuActions - 1));
    }

    anchor = const Rect.fromLTWH(24, 150, 218, 100);
    await choose();
    tester.view.padding = const FakeViewPadding(top: 47);
    tester.view.viewInsets = const FakeViewPadding(bottom: 282);
    // Editing the search must not leave a hidden recipient actionable, even
    // during the normal list-search debounce or after clearing the field.
    await tester.enterText(find.byType(TextField), 'Физика');
    await tester.pump();
    final proceed = find.widgetWithText(FilledButton, 'Продолжить');
    expect(tester.widget<FilledButton>(proceed).onPressed, isNull);
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('Кому: Проектная команда'), findsNothing);
    expect(find.text('Проектная команда'), findsNothing);
    final physics = find.widgetWithText(ListTile, 'Физика').hitTestable();
    expect(physics, findsOneWidget);
    await captureChatFrame(tester, boundary, 'forward-search');
    await tester.tap(physics);
    tester.view.resetViewInsets();
    await tester.pumpAndSettle();
    expect(find.text('Кому: Физика'), findsOneWidget);
    expect(tester.widget<FilledButton>(proceed).onPressed, isNotNull);
    await captureChatFrame(tester, boundary, 'forward-selected');
    await tester.enterText(find.byType(TextField), 'нет адресата');
    await tester.pump();
    await tester.enterText(find.byType(TextField), '');
    await tester.pump(const Duration(milliseconds: 200));
    expect(tester.widget<FilledButton>(proceed).onPressed, isNull);
    expect(find.text('Проектная команда'), findsOneWidget);
    await tester.tap(find.byTooltip('Отмена'));
    await tester.pumpAndSettle();
    expect(destinations, [null]);

    tester.view.physicalSize = const Size(390, 844);
    await tester.pumpAndSettle();
    await openMenu();
    await captureChatFrame(tester, menuBoundary, 'long-press-regular');
    expect(find.byType(MessageBubble), findsOneWidget);
    expect(find.text('Выбрать').hitTestable(), findsOneWidget);
    await tester.tapAt(const Offset(380, 28));
    await tester.pumpAndSettle();
    await choose();
    await tester.tap(find.widgetWithText(FilledButton, 'Продолжить'));
    await tester.pumpAndSettle();
    expect(destinations.last?.chatId, _chatId);
    expect(destinations.last?.title, 'Проектная команда');
    expect(sourceTaps, 0);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets(
      'a blank spot beside a real message menu dismisses on the first tap',
      (tester) async {
    portrait(tester);
    await initializeDateFormatting('ru');
    await initSupabase(tester);
    final scroll = ScrollController();
    final search = ChatSearchController();
    addTearDown(scroll.dispose);
    addTearDown(search.dispose);
    final actions = <String>[];
    var underlyingTaps = 0;
    const body = 'Рядовое сообщение';
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.iOS),
        home: Scaffold(
          body: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => underlyingTaps++,
            child: ChatMessageList(
              messages: [
                Message(
                    id: 'example',
                    chatId: 'chat',
                    authorId: 'peer',
                    authorLogin: 'student',
                    authorName: 'Студент',
                    text: body,
                    at: DateTime(2026, 11, 25)),
              ],
              controller: scroll,
              messageKeys: {},
              search: search,
              currentUserId: 'student',
              selectingMessages: false,
              selectedMessageIds: const {},
              onReply: (_) => actions.add('Ответить'),
              onToggleSelect: null,
              onLongPress: (_, __, ___, ____, _____, ______) {},
              onReplyTap: (_) {},
              onReact: (_, label) => actions.add(label),
              onMenuAction: (_, action) => actions.add(action),
            ),
          ),
        ),
      ),
    );

    Future<void> open() async {
      await tester.longPress(find.text(body));
      await tester.pumpAndSettle();
      expect(find.text('Переслать'), findsOneWidget);
    }

    await open();
    final menuText = tester.getCenter(find.text('Переслать'));
    // The overlay's scroll view extends further than the actual menu panel.
    await tester.tapAt(Offset(320, menuText.dy));
    await tester.pumpAndSettle();
    expect(find.text('Переслать'), findsNothing);
    expect(underlyingTaps, 0);
    expect(actions, isEmpty);

    await open();
    await tester.tap(find.text('Переслать'));
    await tester.pumpAndSettle();
    expect(actions, ['Переслать']);
    expect(find.text('Переслать'), findsNothing);
    expect(underlyingTaps, 0);
  });
}
