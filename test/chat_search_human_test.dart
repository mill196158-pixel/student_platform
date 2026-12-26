import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:student_platform/src/config/supabase_config.dart';
import 'package:student_platform/src/core/auth_session_scope_host.dart';
import 'package:student_platform/src/ui/learning/data/learning_repository.dart';
import 'package:student_platform/src/ui/learning/models/chat_file.dart';
import 'package:student_platform/src/ui/learning/models/message.dart';
import 'package:student_platform/src/ui/learning/models/team.dart';
import 'package:student_platform/src/ui/learning/state/team_cubit.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/composer/chat_composer_bar.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/composer/chat_plus_menu.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/messages/chat_message_list.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/search/chat_search_controller.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/search/inline_search_bar.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/search/search_highlight.dart';
import 'package:student_platform/src/ui/learning/tabs/chat_tab.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'my_chats_cache_only_widget_test.dart'
    show captureChatFrame, loadChatFonts;
import 'support/scoped_draft_test_session.dart';

class _Gallery extends ImagePickerPlatform {
  int calls = 0;

  @override
  Future<List<XFile>> getMultiImageWithOptions({
    MultiImagePickerOptions options = const MultiImagePickerOptions(),
  }) async {
    calls++;
    return [];
  }
}

class _Repo implements LearningRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _team = Team(
    id: 'team', name: 'Учебная группа', teacher: '', groupCode: '', icon: 'Г');

Message _message(int minute, String text, {String author = 'student'}) =>
    Message(
        id: 'm$minute',
        chatId: 'chat',
        authorId: author,
        authorName: 'Иван',
        authorLogin: 'login',
        text: text,
        at: DateTime(2026, 1, 1, 11, minute));

final _initial = [
  _message(0, 'ВК 12'),
  _message(1, 'План начальный'),
  _message(2, 'Чертёж').copyWith(attachments: [
    ChatFile(
        id: 'file',
        chatId: 'chat',
        messageId: 'm2',
        fileName: 'Разрез здания.DWG',
        fileKey: 'test/plan.dwg',
        fileUrl: 'https://example.invalid/plan.dwg',
        fileType: 'application/octet-stream',
        fileSize: 1024,
        uploadedBy: 'student',
        uploadedAt: DateTime.utc(2026)),
  ]),
  for (var n = 3; n < 22; n++) _message(n, 'Вопрос $n'),
  _message(22, 'План итоговый'),
  _message(23, 'Скрытый ответ', author: 'blocked'),
];

Finder get _bar => find.byType(InlineSearchBar);
Finder get _field =>
    find.descendant(of: _bar, matching: find.byType(TextField));

Future<void> _openSearch(WidgetTester tester) async {
  await tester.tap(find.byType(ChatPlusButton));
  await tester.pumpAndSettle();
  final item = find.text('Поиск по чату');
  await tester.ensureVisible(item);
  await tester.pumpAndSettle();
  await tester.tap(item);
  await tester.pumpAndSettle();
  expect(_field, findsOneWidget);
}

Future<TeamCubit> _openTeam(WidgetTester tester,
    {GlobalKey? surface, bool dark = false}) async {
  tester.view.physicalSize = const Size(320, 690);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final cubit = TeamCubit(_team, repository: _Repo());
  addTearDown(cubit.close);
  cubit.emit(TeamState(team: _team, chatHasSnapshot: true, chat: _initial));
  await tester.pumpWidget(RepaintBoundary(
      key: surface,
      child: AuthSessionScopeHost(
          child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
            brightness: dark ? Brightness.dark : Brightness.light,
            fontFamily: 'packages/student_ui/WorkspaceSans'),
        home: BlocProvider.value(
            value: cubit, child: const Scaffold(body: ChatTab())),
      ))));
  await tester.pumpAndSettle();
  return cubit;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await loadChatFonts();
    await initializeDateFormatting('ru');
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: SupabaseConfig.url,
      publishableKey: 'test',
      authOptions: const FlutterAuthClientOptions(
          autoRefreshToken: false,
          detectSessionInUri: false,
          localStorage: EmptyLocalStorage()),
      httpClient: MockClient((request) async {
        final Object data = switch (request.url.path) {
          '/rest/v1/chats' => {'id': 'chat'},
          '/rest/v1/team_members' => [
              {'team_id': 'team', 'user_id': 'user'}
            ],
          '/rest/v1/rpc/get_my_chat_summaries' => [
              {'chat_id': 'chat', 'team_id': 'team', 'chat_type': 'team_main'},
            ],
          '/rest/v1/rpc/get_my_blocked_user_ids' => ['blocked'],
          _ => const [],
        };
        return http.Response(jsonEncode(data), 200,
            request: request, headers: {'content-type': 'application/json'});
      }),
    );
    await signInForScopedDraft(Supabase.instance.client);
  });
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('keyboard_image_channel'), (_) async => null);
  });
  tearDownAll(() => Supabase.instance.dispose());

  testWidgets('photo modes open the gallery once each, cancel never opens it',
      (tester) async {
    final previous = ImagePickerPlatform.instance;
    final gallery = _Gallery();
    ImagePickerPlatform.instance = gallery;
    addTearDown(() => ImagePickerPlatform.instance = previous);
    tester.platformDispatcher.textScaleFactorTestValue = 1.6;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await _openTeam(tester);
    var expected = 0;
    for (final mode in [null, 'Фото — уменьшить', 'Оригинал без изменений']) {
      await tester.tap(find.byTooltip('Прикрепить изображение'));
      await tester.pumpAndSettle();
      expect(find.text('Как отправить изображение?'), findsOneWidget);
      if (mode == null) {
        await tester.binding.handlePopRoute();
      } else {
        await tester.ensureVisible(find.text(mode));
        await tester.tap(find.text(mode));
        expected++;
      }
      await tester.pumpAndSettle();
      expect(gallery.calls, expected);
      expect(tester.takeException(), isNull);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test(
      'an incoming match keeps the message being read, even in reordered snapshots',
      () {
    final c = ChatSearchController()..setActive(true);
    addTearDown(c.dispose);
    c.field.text = 'план';
    void snapshot(List<Message> list) =>
        c.recompute(list, (m, q) => m.text.toLowerCase().contains(q));
    snapshot(_initial);
    c.next();
    expect(c.currentTargetId, 'm1');
    snapshot([_message(35, 'Новый план'), ..._initial.reversed]);
    expect(c.currentTargetId, 'm1');
    expect(c.index.value, 3);
    snapshot(_initial.sublist(2));
    expect(c.currentTargetId, 'm22');
    expect(c.index.value, 1);
    snapshot([]);
    expect(c.currentTargetId, isEmpty);
    expect(c.index.value, 0);
  });

  testWidgets(
      'result arrows respond immediately to typing without a parent rebuild',
      (tester) async {
    final c = ChatSearchController()..setActive(true);
    addTearDown(c.dispose);
    c.field.addListener(() =>
        c.recompute(_initial, (m, q) => m.text.toLowerCase().contains(q)));
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: InlineSearchBar(
                controller: c, onClose: () => c.setActive(false)))));
    await tester.enterText(_field, 'план');
    await tester.pump();
    await tester.tap(find.byTooltip('Вперёд'));
    await tester.pump();
    expect(find.text('2/2'), findsOneWidget);
    await tester.tap(find.byTooltip('Назад'));
    await tester.pump();
    expect(find.text('1/2'), findsOneWidget);
    await tester.enterText(_field, 'расчёт');
    await tester.pump();
    expect(find.text('Не найдено'), findsOneWidget);
    await tester.tap(find.byTooltip('Очистить поиск'));
    await tester.pump();
    expect(c.field.text, isEmpty);
    expect(c.isActive, isTrue);
    expect(
        tester
            .widget<EditableText>(find.byType(EditableText))
            .focusNode
            .hasFocus,
        isTrue);
  });

  testWidgets(
      'team plus menu finds an older message, survives incoming data, closes and finds it again',
      (tester) async {
    final cubit = await _openTeam(tester);
    await _openSearch(tester);
    await tester.enterText(_field, '  ПЛАН  ');
    await tester.pumpAndSettle();
    expect(find.text('1/2'), findsOneWidget);
    await tester.tap(find.byTooltip('Вперёд'));
    await tester.pumpAndSettle();
    expect(find.text('2/2'), findsOneWidget);
    final current = find
        .byWidgetPredicate((w) => w is SearchHighlight && w.isCurrent)
        .hitTestable();
    expect(current, findsOneWidget);
    final c = tester.widget<InlineSearchBar>(_bar).controller;
    expect(c.currentTargetId, 'm1');
    cubit.emit(TeamState(
        team: _team,
        chatHasSnapshot: true,
        chat: [..._initial, _message(35, 'Новый план')]));
    await tester.pumpAndSettle();
    expect(find.text('3/3'), findsOneWidget);
    expect(c.currentTargetId, 'm1');
    expect(current, findsOneWidget);
    await tester
        .tap(find.descendant(of: _bar, matching: find.byTooltip('Закрыть')));
    await tester.pumpAndSettle();
    expect(_bar, findsNothing);
    await _openSearch(tester);
    expect(c.field.text, isEmpty);
    await tester.enterText(_field, 'начальный');
    await tester.pumpAndSettle();
    expect(current, findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(_bar, findsNothing);
    expect(find.byType(ChatTab), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'a short course code, a hidden author, an absent phrase and a new time query',
      (tester) async {
    await _openTeam(tester);
    await _openSearch(tester);
    for (final query in [
      'ВК 12',
      'вк   12',
      'Иван начальный',
      '11:22',
      'здания.dwg',
      'Иван DWG'
    ]) {
      await tester.enterText(_field, query);
      await tester.pumpAndSettle();
      expect(find.text('1/1'), findsOneWidget, reason: query);
    }
    for (final query in ['ВК 19', 'план 37', 'скрытый']) {
      await tester.enterText(_field, query);
      await tester.pumpAndSettle();
      expect(find.text('Не найдено'), findsOneWidget, reason: query);
    }
    await tester.enterText(_field, 'план');
    await tester.enterText(_field, 'ВК 12');
    await tester.pumpAndSettle();
    expect(
        tester.widget<InlineSearchBar>(_bar).controller.currentTargetId, 'm0');
    expect(
        find
            .byWidgetPredicate((w) => w is SearchHighlight && w.isCurrent)
            .hitTestable(),
        findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('the author changes rooms while a student types a group reply',
      (tester) async {
    final cubit = await _openTeam(tester);
    final target = find.text('План итоговый', findRichText: true);
    await tester.ensureVisible(target.first);
    await tester.pumpAndSettle();
    await tester.longPress(target.first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ответить').last);
    await tester.pumpAndSettle();
    ChatComposerBar editor() => tester.widget(find.byType(ChatComposerBar));
    expect(editor().replyTo?.id, 'm22');
    await tester.enterText(find.byType(TextField).last, 'Я приду');
    final source = _initial[22];
    final revision = source.copyWith(
        text: 'Аудитория 812',
        editedAt: source.at.add(const Duration(minutes: 5)));
    Future<void> showRevision(Message row) async {
      final list = [..._initial]..[22] = row;
      cubit.emit(TeamState(team: _team, chatHasSnapshot: true, chat: list));
      await tester.pumpAndSettle();
      expect(editor().replyTo?.id, 'm22');
      expect(editor().controller.text, 'Я приду');
    }

    await showRevision(revision);
    expect(editor().replyTo?.text, 'Аудитория 812');
    await showRevision(source);
    expect(editor().replyTo?.text, 'Аудитория 812');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('highlighting never changes the size of a search result',
      (tester) async {
    Future<Size> size(bool current) async {
      await tester.pumpWidget(MaterialApp(
          home: Center(
              child: SearchHighlight(
                  active: true,
                  isCurrent: current,
                  onTap: () {},
                  child: const SizedBox(width: 160, height: 52)))));
      await tester.pumpAndSettle();
      return tester.getSize(find.byType(SearchHighlight));
    }

    final before = await size(false);
    expect(await size(true), before);
    expect(await size(false), before);
  });

  for (final dark in [false, true]) {
    testWidgets(
        'narrow ${dark ? 'dark' : 'light'} chat with keyboard keeps draft and first result on Search',
        (tester) async {
      final surface = GlobalKey();
      tester.platformDispatcher.textScaleFactorTestValue = 1.6;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await _openTeam(tester, surface: surface, dark: dark);
      await tester.enterText(
          find.byType(TextField).last, 'Оставлю этот вопрос');
      await tester.pumpAndSettle();
      await _openSearch(tester);
      tester.view.viewInsets = const FakeViewPadding(bottom: 275);
      await tester.pumpAndSettle();
      await tester.enterText(_field, 'план');
      await tester.pumpAndSettle();
      expect(find.text('1/2'), findsOneWidget);
      expect(tester.getSize(_field).width, greaterThan(65));
      final tone = dark ? 'dark' : 'light';
      await captureChatFrame(tester, surface, 'search-$tone');
      final draft =
          tester.state<EditableTextState>(find.byType(EditableText).last);
      final word = draft.renderEditable.getBoxesForSelection(
          const TextSelection(baseOffset: 0, extentOffset: 'Оставлю'.length));
      expect(word.map((box) => box.top).toSet(), hasLength(1),
          reason: 'Keep a short word together between attachment controls');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pumpAndSettle();
      expect(find.text('1/2'), findsOneWidget);
      await tester.enterText(_field, 'Пропущенная лекция');
      await tester.pumpAndSettle();
      expect(find.text('Не найдено'), findsOneWidget);
      await captureChatFrame(tester, surface, 'search-empty-$tone');
      await tester.tap(find.byTooltip('Очистить поиск'));
      await tester.pumpAndSettle();
      expect(find.text('Не найдено'), findsNothing);
      await tester
          .tap(find.descendant(of: _bar, matching: find.byTooltip('Закрыть')));
      await tester.pumpAndSettle();
      expect(find.text('Оставлю этот вопрос'), findsOneWidget);
      await tester.enterText(find.byType(TextField).last, '');
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets(
      'search keeps visible forwarded text but ignores wire data and missing assignments',
      (tester) async {
    final cubit = await _openTeam(tester);
    final forwarded = _message(
        24,
        '__FG__:${jsonEncode({
              'fg': 1,
              'from': 'internal-source-id',
              'caption': 'Материалы к семинару',
              'items': [
                {'id': 'm0', 'a': 'Ольга', 'x': 'Теория'},
                {'id': 'm2', 'a': 'Михаил', 'x': 'Практическая часть'},
              ],
            })}');
    final hidden = _message(25, 'Скрытая карточка')
        .copyWith(type: MessageType.assignmentPublished);
    cubit.emit(TeamState(
        team: _team, chatHasSnapshot: true, chat: [forwarded, hidden]));
    await tester.pumpAndSettle();
    await _openSearch(tester);
    for (final query in ['Материалы', 'Михаил', 'Практическая']) {
      await tester.enterText(_field, query);
      await tester.pumpAndSettle();
      expect(find.text('1/1'), findsOneWidget, reason: query);
    }
    for (final query in ['internal-source-id', 'Скрытая карточка']) {
      await tester.enterText(_field, query);
      await tester.pumpAndSettle();
      expect(find.text('Не найдено'), findsOneWidget, reason: query);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'closing a search cancels its pending scroll, and retyping the same query finds it',
      (tester) async {
    await _openTeam(tester);
    await _openSearch(tester);
    final scroll =
        tester.widget<ChatMessageList>(find.byType(ChatMessageList)).controller;
    final start = scroll.offset;
    await tester.enterText(_field, 'начальный');
    await tester
        .tap(find.descendant(of: _bar, matching: find.byTooltip('Закрыть')));
    await tester.pumpAndSettle();
    expect(_bar, findsNothing);
    expect(scroll.offset, closeTo(start, 1));
    await _openSearch(tester);
    await tester.enterText(_field, 'начальный');
    await tester.pumpAndSettle();
    expect(scroll.offset, greaterThan(start + 100));
    expect(
        find
            .byWidgetPredicate((w) => w is SearchHighlight && w.isCurrent)
            .hitTestable(),
        findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
