import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:student_platform/src/core/auth_session_scope.dart';
import 'package:student_platform/src/core/session_capabilities.dart';
import 'package:student_platform/src/ui/chats/core/project_chat_server_cache.dart';
import 'package:student_platform/src/ui/chats/my_chats_screen.dart';
import 'package:student_ui/student_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'auth_session_scope_test.dart' show fakeSession;

class _Cache implements ProjectChatServerCache {
  int calls = 0;
  @override
  Future<List<Map<String, dynamic>>?> readSummaries(
      SessionCapabilities caps) async {
    calls++;
    return [
      {
        'team': {
          'id': '',
          'name': 'Peer',
          'teacher': '',
          'groupCode': '',
          'icon': ''
        },
        'title': 'Сохранённый чат',
        'chatId': 'chat',
        'isDm': true,
        'peerId': 'peer',
        'unread': 23,
        'pinned': false,
        'muted': false
      },
      for (final entry in [
        ('Группа тем', 'Карточка тем', true),
        ('Группа сбора', 'Карточка сбора', true),
        ('Обычный текст', 'Карточка тем', false),
      ])
        {
          'team': {'id': entry.$1, 'name': entry.$1, 'teacher': '', 'groupCode': '', 'icon': ''},
          'title': entry.$1,
          'chatId': entry.$1,
          'isDm': false,
          'lastAuthor': 'Автор',
          'lastMsgPreview': entry.$2,
          if (entry.$3) 'lastActionCard': true,
          'unread': entry.$1 == 'Группа тем' ? 1003 : 0,
          'pinned': false,
          'muted': entry.$1 == 'Группа тем',
        },
      {
        'team': {'id': 'f', 'name': 'Пересылка', 'teacher': '', 'groupCode': '', 'icon': ''},
        'title': 'Пересылка', 'chatId': 'f', 'isDm': false,
        'lastMsgPreview': '__FG__:${jsonEncode({'from': 'source', 'items': [{'id': 'm', 'text': 'hello'}]})}',
        'unread': 0, 'pinned': false, 'muted': false,
      }
    ];
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

Future<void> captureChatFrame(
    WidgetTester tester, GlobalKey key, String name) async {
  final dir = Platform.environment['STUDENT_CHAT_UX_DIR'];
  if (dir == null) return;
  final surface = key.currentContext!.findRenderObject() as RenderRepaintBoundary;
  await tester.runAsync(() async {
    final image = await surface.toImage(pixelRatio: 2);
    try {
      final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      await Directory(dir).create(recursive: true);
      await File('$dir/$name.png').writeAsBytes(
          data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
    } finally {
      image.dispose();
    }
  });
}

Future<void> loadChatFonts() async {
  final font = FontLoader('packages/student_ui/WorkspaceSans')
    ..addFont(rootBundle
        .load('packages/student_ui/assets/fonts/NotoSans-Regular.ttf'));
  final icons = FontLoader('MaterialIcons')
    ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
  await Future.wait([font.load(), icons.load()]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadChatFonts);

  Future<SessionCapabilities> mount(WidgetTester tester, GlobalKey key,
      {Brightness brightness = Brightness.dark}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    tester.view.padding = const FakeViewPadding(top: 47, bottom: 34);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetPadding);
    addTearDown(tester.view.resetViewInsets);
    final events = StreamController<AuthState>.broadcast(sync: true);
    final session = fakeSession('a');
    final scope = AuthSessionScope(
        currentSession: () => session, authEvents: events.stream);
    events.add(AuthState(AuthChangeEvent.initialSession, session));
    final caps = SessionCapabilities(scope);
    caps.grant(SessionCapabilityMode.cacheOnly,
        caps.beginAuthorization(scope.capture()!)!);
    addTearDown(events.close);
    addTearDown(scope.dispose);
    addTearDown(caps.dispose);
    await tester.pumpWidget(RepaintBoundary(
      key: key,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ProductTheme.build(brightness: brightness)
            .copyWith(platform: TargetPlatform.iOS),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(1.4)),
          child: child!,
        ),
        home: MyChatsScreen(cachedStore: _Cache(), cachedCapabilities: caps),
      ),
    ));
    await tester.pumpAndSettle();
    return caps;
  }

  for (final brightness in Brightness.values) {
    testWidgets('chat counts remain readable at 320px in ${brightness.name}',
        (tester) async {
      final boundary = GlobalKey();
      await mount(tester, boundary, brightness: brightness);
      await captureChatFrame(tester, boundary, 'list-${brightness.name}');
      for (final label in ['23', '999+']) {
        final badge = tester.widgetList<Container>(find.byType(Container))
            .singleWhere((c) => c.child is Text && (c.child as Text).data == label);
        final fill = (badge.decoration! as BoxDecoration).color!;
        final surface = Theme.of(tester.element(find.text(label)))
            .scaffoldBackgroundColor;
        final a = Color.alphaBlend(fill, surface).computeLuminance();
        final b = (badge.child! as Text).style!.color!.computeLuminance();
        expect((math.max(a, b) + .05) / (math.min(a, b) + .05),
            greaterThanOrEqualTo(4.5), reason: 'Unread count $label');
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('offline refresh retains the typed chat filter', (tester) async {
    final boundary = GlobalKey();
    await mount(tester, boundary);
    await tester.enterText(find.byType(TextField), 'группа');
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('Сохранённый чат'), findsNothing);
    await tester.drag(find.byType(ListView), const Offset(0, 360));
    await tester.pumpAndSettle();
    await captureChatFrame(tester, boundary, 'filtered-refresh');
    expect(find.text('Группа тем'), findsOneWidget);
    expect(find.text('Группа сбора'), findsOneWidget);
    expect(find.text('Сохранённый чат'), findsNothing);
  });

  testWidgets('search never matches an unverified preview or its author',
      (tester) async {
    final boundary = GlobalKey();
    await mount(tester, boundary);
    for (final query in ['карточка тем', 'автор']) {
      await tester.enterText(find.byType(TextField), query);
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('Обычный текст'), findsOneWidget);
      expect(find.text('Группа тем'), findsNothing);
      expect(find.text('Группа сбора'), findsNothing);
    }
  });

  testWidgets('empty search is recoverable above a narrow keyboard',
      (tester) async {
    final boundary = GlobalKey();
    await mount(tester, boundary, brightness: Brightness.light);
    tester.view.viewInsets = const FakeViewPadding(bottom: 282);
    await tester.enterText(find.byType(TextField), 'экология');
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 200));
    await captureChatFrame(tester, boundary, 'empty-search');
    expect(find.text('Чаты не найдены'), findsOneWidget);
    await tester.tap(find.byTooltip('Очистить поиск').hitTestable());
    await tester.pumpAndSettle();
    expect(find.text('экология'), findsNothing);
    expect(find.text('Сохранённый чат').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('revoking cached access clears an unfinished query',
      (tester) async {
    final caps = await mount(tester, GlobalKey());
    await tester.enterText(find.byType(TextField), 'поиск по имени');
    caps.block();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('поиск по имени'), findsNothing);
    expect(find.text('Сохранённые чаты недоступны.'), findsOneWidget);
  });

  testWidgets('cached chat list does not use v1 and disappears on revoke',
      (tester) async {
    final events = StreamController<AuthState>.broadcast(sync: true),
        session = fakeSession('a');
    final scope = AuthSessionScope(
        currentSession: () => session, authEvents: events.stream);
    events.add(AuthState(AuthChangeEvent.initialSession, session));
    final caps = SessionCapabilities(scope), cache = _Cache();
    caps.grant(SessionCapabilityMode.cacheOnly,
        caps.beginAuthorization(scope.capture()!)!);
    await tester.pumpWidget(MaterialApp(
        home: MyChatsScreen(cachedStore: cache, cachedCapabilities: caps)));
    await tester.pump();
    await tester.pump();
    expect(find.text('Сохранённый чат'), findsOneWidget);
    expect(find.text('Группа тем'), findsOneWidget);
    expect(find.text('Группа сбора'), findsOneWidget);
    expect(find.text('Карточка тем'), findsOneWidget);
    expect(find.text('Карточка сбора'), findsNothing);
    expect(find.text('Пересланное сообщение'), findsOneWidget);
    expect(find.text('Автор'), findsOneWidget);
    expect(cache.calls, 1);
    expect(find.byTooltip('Ещё'), findsNothing);
    caps.block();
    await tester.pump();
    expect(find.text('Сохранённый чат'), findsNothing);
    expect(find.text('Сохранённые чаты недоступны.'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    caps.dispose();
    scope.dispose();
    await events.close();
  });
  testWidgets('switching existing chat-list route cannot re-enable network',
      (tester) async {
    final events = StreamController<AuthState>.broadcast(sync: true),
        session = fakeSession('a');
    final scope = AuthSessionScope(
        currentSession: () => session, authEvents: events.stream);
    events.add(AuthState(AuthChangeEvent.initialSession, session));
    final caps = SessionCapabilities(scope), cache = _Cache();
    caps.grant(SessionCapabilityMode.cacheOnly,
        caps.beginAuthorization(scope.capture()!)!);
    await tester.pumpWidget(MaterialApp(
        home: MyChatsScreen(
            key: const ValueKey('list'),
            cachedStore: cache,
            cachedCapabilities: caps)));
    await tester.pump();
    await tester.pump();
    expect(find.text('Сохранённый чат'), findsOneWidget);
    await tester.pumpWidget(
        const MaterialApp(home: MyChatsScreen(key: ValueKey('list'))));
    await tester.pump();
    expect(find.text('Сохранённый чат'), findsNothing);
    expect(find.text('Сохранённые чаты недоступны.'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    caps.dispose();
    scope.dispose();
    await events.close();
  });
}
