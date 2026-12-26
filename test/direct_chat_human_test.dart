import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:student_platform/src/config/supabase_config.dart';
import 'package:student_platform/src/core/app_connection_status.dart';
import 'package:student_platform/src/core/auth_session_scope_host.dart';
import 'package:student_platform/src/ui/chats/core/chat_messages_load_state.dart';
import 'package:student_platform/src/ui/chats/core/dm_composer_bar.dart';
import 'package:student_platform/src/ui/chats/core/i_chat_service.dart';
import 'package:student_platform/src/ui/chats/core/unified_chat_screen.dart';
import 'package:student_platform/src/ui/learning/account_draft_store.dart';
import 'package:student_platform/src/ui/learning/models/message.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

const _mine = 'Встречаемся в 11';
const _peer = 'Где встретимся?';
const _draft = 'В библиотеке,\nвторой этаж';
const _corrected = 'Встречаемся в 12';
const _uid = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';

class _PendingPicker extends FilePicker {
  final result = Completer<FilePickerResult?>();
  int calls = 0;
  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) {
    calls++;
    return result.future;
  }
}

class _Chat extends Fake implements IChatService {
  int resolutions = 0;
  final edits = <(String, String)>[];
  final sent = <(String, String?)>[];
  Completer<void>? save;
  @override
  ChatMode get mode => ChatMode.dm;
  @override
  bool get supportsAssignments => false;
  @override
  bool get supportsNotes => false;
  @override
  String get currentUserId => _uid;
  @override
  String get chatId => '11111111-1111-4111-8111-111111111111';
  @override
  Future<String> ensureChatId() async {
    resolutions++;
    return chatId;
  }

  @override
  late final currentMessages = [
    Message(
        id: 'own',
        chatId: chatId,
        authorId: currentUserId,
        authorLogin: 'a',
        authorName: 'Анна',
        text: _mine,
        at: DateTime.now().toUtc().subtract(const Duration(minutes: 2))),
    Message(
        id: 'peer',
        chatId: chatId,
        authorId: 'b',
        authorLogin: 'b',
        authorName: 'Борис',
        text: _peer,
        at: DateTime.now().toUtc().subtract(const Duration(minutes: 1))),
  ];
  @override
  ChatMessagesViewState get messagesViewState => ChatMessagesViewState(
      phase: ChatMessagesLoadPhase.ready,
      messages: currentMessages,
      hasSnapshot: true);
  @override
  Stream<ChatMessagesViewState> watchMessagesState() =>
      Stream.value(messagesViewState);
  @override
  Stream<List<Message>> watchMessages() => Stream.value(currentMessages);
  @override
  Future<Map<String, dynamic>> getUnreadMeta() async => {};
  @override
  Future<void> markRead(String lastMessageId) async {}
  @override
  Future<String> sendText(String text,
      {String? replyToId, List<String>? fileIds}) async {
    sent.add((text, replyToId));
    return 'new';
  }

  @override
  Future<Message> editOwnMessage(String messageId, String text) async {
    edits.add((messageId, text));
    if (save != null) await save!.future;
    return currentMessages.first.copyWith(text: text);
  }
}

class _LiveChat extends _Chat {
  final pages = StreamController<ChatMessagesViewState>.broadcast();
  @override
  Stream<ChatMessagesViewState> watchMessagesState() => pages.stream;

  void replacePage(List<Message> page) {
    pages.add(ChatMessagesViewState(
        phase: ChatMessagesLoadPhase.ready, messages: page, hasSnapshot: true));
  }
}

Future<void> _open(WidgetTester tester, _Chat service) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(375, 812);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  SharedPreferences.setMockInitialValues({});
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const links = MethodChannel('com.llfbandit.app_links/events');
  messenger.setMockMethodCallHandler(links, (_) async => null);
  addTearDown(() => messenger.setMockMethodCallHandler(links, null));
  await initializeDateFormatting('ru');
  await tester.runAsync(() async {
    String part(Object value) =>
        base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final payload = part({
      'iss': '${SupabaseConfig.url}/auth/v1',
      'aud': 'authenticated',
      'role': 'authenticated',
      'sub': _uid,
      'session_id': 'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
      'iat': now,
      'exp': now + 3600
    });
    String session(String marker) => jsonEncode({
          'access_token': '${part({'alg': 'none'})}.$payload.$marker',
          'expires_in': 3600,
          'refresh_token': 'test',
          'token_type': 'bearer',
          'expires_at': now + 3600,
          'user': {
            'id': _uid,
            'aud': 'authenticated',
            'app_metadata': {},
            'user_metadata': {},
            'created_at': '2026-01-01T00:00:00Z'
          },
        });
    await Supabase.initialize(
      url: 'https://example.invalid',
      publishableKey: 'test',
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false),
      httpClient: MockClient((request) async => http.Response(
          request.url.path.endsWith('/auth/v1/token')
              ? session('refreshed')
              : '[]',
          200,
          request: request,
          headers: {'content-type': 'application/json'})),
    );
    await Supabase.instance.client.auth.setInitialSession(session('synthetic'));
  });
  addTearDown(() => tester.runAsync(Supabase.instance.dispose));
  await _mount(tester, service);
}

Future<void> _mount(WidgetTester tester, _Chat service,
    {Brightness brightness = Brightness.light,
    Future<bool> Function()? probe}) async {
  await tester.pumpWidget(AuthSessionScopeHost(
      child: AppConnectionStatusHost(
          probe: probe,
          child: MaterialApp(
              theme: ThemeData(
                  platform: TargetPlatform.iOS, brightness: brightness),
              home: UnifiedChatScreen(service: service, title: 'Борис')))));
  for (var i = 0; i < 50 && _field.hitTestable().evaluate().isEmpty; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  await tester.pump(const Duration(milliseconds: 400));
  expect(_field.hitTestable(), findsOneWidget);
}

Finder get _field => find.descendant(
    of: find.byType(DmComposerBar), matching: find.byType(TextField));
DmComposerBar _bar(WidgetTester t) =>
    t.widget<DmComposerBar>(find.byType(DmComposerBar));

Future<void> _menu(WidgetTester t, String text, String action) async {
  await t.longPress(find.text(text).first);
  await t.pump(const Duration(milliseconds: 300));
  await t.tap(find.text(action).last);
  await t.pump();
  await t.pump(const Duration(milliseconds: 350));
}

Future<void> _editWithDraft(WidgetTester t) async {
  await _menu(t, _peer, 'Ответить');
  await t.enterText(_field, _draft);
  await t.pump(const Duration(milliseconds: 400));
  expect(_bar(t).replyTo?.id, 'peer');
  await _menu(t, _mine, 'Изменить');
  expect(find.text('Редактирование'), findsOneWidget);
  expect(_bar(t).controller.text, _mine);
  expect(_bar(t).replyTo, isNull);
  await t.enterText(_field, _corrected);
  await t.pump();
}

Future<void> _submit(WidgetTester t) async {
  await t.tap(find.byTooltip('Отправить'));
  await t.pump();
  await t.pump(const Duration(milliseconds: 400));
}

Future<void> _verifyDraft(WidgetTester t, _Chat service) async {
  expect(find.text('Редактирование'), findsNothing);
  expect(_bar(t).controller.text, _draft);
  expect(_bar(t).replyTo?.id, 'peer');
  await t.pumpWidget(const SizedBox.shrink());
  await t.pump(const Duration(milliseconds: 400));
  final draft = await AccountDraftStore()
      .read(SupabaseConfig.url, _uid, service.chatId, () => true);
  expect(draft?['text'], _draft);
  expect(draft?['reply']?['id'], 'peer');
  expect(service.sent, isEmpty);
}

void main() {
  for (final editing in [false, true]) {
    testWidgets(
        'a new DM quote survives stale and shorter pages, editing=$editing',
        (t) async {
      final service = _LiveChat();
      addTearDown(service.pages.close);
      await _open(t, service);
      if (editing) {
        await _editWithDraft(t);
      } else {
        await _menu(t, _peer, 'Ответить');
        await t.enterText(_field, _draft);
      }
      final original = service.currentMessages.last;
      final revised = original.copyWith(
          text: 'Теперь в 812-й',
          editedAt: original.at.add(const Duration(seconds: 5)));
      service.replacePage([service.currentMessages.first, revised]);
      await t.pumpAndSettle();
      if (!editing) expect(_bar(t).replyTo?.text, revised.text);
      service.replacePage(service.currentMessages);
      await t.pumpAndSettle();
      service.replacePage([service.currentMessages.first]);
      await t.pumpAndSettle();
      if (editing) {
        await t.tap(find.byTooltip('Отменить редактирование'));
        await t.pumpAndSettle();
      }
      expect(_bar(t).replyTo?.text, revised.text);
      await _verifyDraft(t, service);
      final disk = await AccountDraftStore()
          .read(SupabaseConfig.url, _uid, service.chatId, () => true);
      expect(Message.fromJson(Map<String, dynamic>.from(disk!['reply'])).text,
          revised.text);
    });
  }

  for (final slide in [false, true]) {
    testWidgets(
        slide
            ? 'slide within the held message menu to Reply and release once'
            : 'release a held message under the menu without picking an action',
        (t) async {
      final service = _Chat();
      final own = service.currentMessages.first;
      for (var i = -12; i <= 12; i++) {
        if (i == 0) continue;
        service.currentMessages.add(own.copyWith(
            id: 'other-$i',
            text: 'Уточнение $i',
            at: own.at.add(Duration(seconds: i))));
      }
      await _open(t, service);
      t.view.physicalSize = const Size(320, 568);
      await t.pumpAndSettle();
      final target = find.text(_mine, skipOffstage: false);
      await Scrollable.ensureVisible(t.element(target), alignment: .55);
      await t.pumpAndSettle();
      final down = t.getCenter(target.hitTestable());
      final gesture = await t.startGesture(down);
      await t.pump(const Duration(milliseconds: 650));
      await t.pumpAndSettle();
      final reply = find.text('Ответить');
      expect(down.dy, greaterThan(t.getCenter(reply).dy));
      expect(down.dy, lessThan(t.getCenter(find.text('Выбрать')).dy));
      await gesture.up();
      await t.pumpAndSettle();
      expect(reply.hitTestable(), findsOneWidget,
          reason: 'Opening the menu alone must not execute a command');
      if (slide) {
        final slideGesture =
            await t.startGesture(t.getCenter(find.text('Изменить')));
        await slideGesture.moveTo(t.getCenter(reply));
        await t.pump();
        await slideGesture.up();
      } else {
        await t.tap(reply);
      }
      await t.pumpAndSettle();
      expect(reply, findsNothing);
      expect(find.text('Редактирование'), findsNothing);
      expect(_bar(t).replyTo?.id, 'own');
      expect(service.sent, isEmpty);
      expect(service.edits, isEmpty);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final leave in [true, false]) {
    testWidgets(
        leave
            ? 'late file picker result cannot start an upload after sign out'
            : 'the same file picker result stays attached in the active conversation',
        (t) async {
      final service = _Chat();
      await _open(t, service);
      FilePicker? previous;
      try {
        previous = FilePicker.platform;
      } on Error {
        // Windows widget tests have no registered native picker.
      }
      final picker = _PendingPicker();
      FilePicker.platform = picker;
      final dir = (await t
          .runAsync(() => Directory.systemTemp.createTemp('student-picker-')))!;
      final file = File('${dir.path}/fixture.txt');
      await t.runAsync(() => file.writeAsString('test'));
      addTearDown(() async {
        if (previous != null) FilePicker.platform = previous;
        await t.runAsync(() async {
          await file.delete();
          await dir.delete();
        });
      });
      await t.tap(find.byTooltip('Прикрепить файл'));
      await t.pump();
      expect(picker.calls, 1);
      if (leave) {
        await t.runAsync(() =>
            Supabase.instance.client.auth.signOut(scope: SignOutScope.local));
        await t.pump();
      }
      final before = service.resolutions;
      picker.result.complete(FilePickerResult([
        PlatformFile(name: 'fixture.txt', path: file.path, size: 4),
      ]));
      for (var n = 0; n < 12; n++) {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await t.pump();
      }
      if (leave) {
        expect(service.resolutions, before,
            reason: 'No chat resolution for a stale upload');
        expect(find.text('fixture.txt'), findsNothing);
      } else {
        expect(service.resolutions, greaterThan(before));
        expect(_bar(t).attachedFiles.single.name, 'fixture.txt');
      }
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets(
      'switching accounts dismisses the pending deletion, leaving history alone',
      (t) async {
    final service = _Chat();
    await _open(t, service);
    await _menu(t, _mine, 'Выбрать');
    await t.tap(find.text('Удалить'));
    await t.pumpAndSettle();
    expect(find.text('Удалить сообщение?'), findsOneWidget);
    await t.runAsync(
        () => Supabase.instance.client.auth.signOut(scope: SignOutScope.local));
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text(_mine), findsNothing);
    expect(find.text('Сессия изменилась. Откройте чат снова.'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'saving a correction returns to unfinished reply and preserves it on disk',
      (t) async {
    final service = _Chat();
    await _open(t, service);
    await _editWithDraft(t);
    await _submit(t);
    expect(service.edits, [('own', _corrected)]);
    await _verifyDraft(t, service);
  });

  testWidgets(
      'reply during edit cannot replace the draft or silently change the intended action',
      (t) async {
    final service = _Chat();
    await _open(t, service);
    await _editWithDraft(t);
    await _menu(t, _peer, 'Ответить');
    expect(_bar(t).replyTo, isNull);
    expect(find.text('Сначала сохраните или отмените правку.'), findsOneWidget);
    expect(_bar(t).controller.text, _corrected);
    await t.tap(find.byTooltip('Отменить редактирование'));
    await t.pump(const Duration(milliseconds: 400));
    expect(service.edits, isEmpty);
    await _verifyDraft(t, service);
  });

  testWidgets(
      'a slow save cannot erase the next correction typed before it returns',
      (t) async {
    final service = _Chat()..save = Completer<void>();
    await _open(t, service);
    await _editWithDraft(t);
    await _submit(t);
    await t.enterText(_field, 'Встречаемся в 13');
    await t.testTextInput.receiveAction(TextInputAction.send);
    await t.pump();
    expect(service.edits, [('own', _corrected)]);
    service.save!.complete();
    await t.pump(const Duration(milliseconds: 400));
    expect(_bar(t).controller.text, 'Встречаемся в 13');
    await _submit(t);
    expect(service.edits, [('own', _corrected), ('own', 'Встречаемся в 13')]);
    await _verifyDraft(t, service);
  });

  testWidgets('a rejected correction keeps its text until cancelled',
      (t) async {
    final service = _Chat()..save = Completer<void>();
    await _open(t, service);
    await _editWithDraft(t);
    await _submit(t);
    service.save!.completeError(
        const PostgrestException(message: 'edit_window_expired'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 350));
    expect(find.text('Редактирование доступно 12 часов'), findsOneWidget);
    expect(_bar(t).controller.text, _corrected);
    expect(find.text('Редактирование'), findsOneWidget);
    await t.tap(find.byTooltip('Отменить редактирование'));
    await t.pump();
    expect(service.edits, [('own', _corrected)]);
    await _verifyDraft(t, service);
  });

  testWidgets(
      'unchanged edit restores the cursor and sends only the pending reply',
      (t) async {
    final service = _Chat();
    await _open(t, service);
    await _menu(t, _peer, 'Ответить');
    await t.enterText(_field, _draft);
    _bar(t).controller.selection = const TextSelection.collapsed(offset: 6);
    await _menu(t, _mine, 'Изменить');
    await _submit(t);
    expect(service.edits, isEmpty);
    expect(_bar(t).replyTo?.id, 'peer');
    expect(_bar(t).controller.selection.baseOffset, 6);
    await _submit(t);
    expect(service.sent, [(_draft, 'peer')]);
    expect(_bar(t).controller.text, isEmpty);
    expect(_bar(t).replyTo, isNull);
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(milliseconds: 400));
  });

  testWidgets(
      'closing a chat during correction restores the unsent reply on re-entry',
      (t) async {
    final service = _Chat();
    await _open(t, service);
    await _editWithDraft(t);
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(milliseconds: 400));
    await _mount(t, service);
    expect(_bar(t).controller.text, _draft);
    expect(_bar(t).replyTo?.id, 'peer');
    expect(find.text('Редактирование'), findsNothing);
    expect(service.edits, isEmpty);
    await _verifyDraft(t, service);
  });

  testWidgets('a file staged for the unsent reply stays out of the correction',
      (t) async {
    final service = _Chat();
    await _open(t, service);
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(milliseconds: 400));
    expect(
        await AccountDraftStore().write(
            SupabaseConfig.url,
            _uid,
            service.chatId,
            {
              'text': _draft,
              'reply': service.currentMessages.last.toJson(),
              'files': [
                {
                  'name': 'Лекция.pdf',
                  'path': 'notes.pdf',
                  'size': 512,
                  'mimeType': 'application/pdf',
                  'uploadedFileId': 'uploaded',
                  'localId': 'local',
                  'isImage': false
                }
              ]
            },
            () => true),
        isTrue);
    await _mount(t, service);
    expect(_bar(t).attachedFiles.single.name, 'Лекция.pdf');
    await _menu(t, _mine, 'Изменить');
    expect(_bar(t).attachedFiles, isEmpty);
    await t.enterText(_field, _corrected);
    await t.pump();
    await _submit(t);
    expect(_bar(t).attachedFiles.single.uploadedFileId, 'uploaded');
    expect(service.edits, [('own', _corrected)]);
    await _verifyDraft(t, service);
  });

  testWidgets(
      'the edit preview is readable and cancellable above the keyboard in dark mode',
      (t) async {
    final service = _Chat();
    await _open(t, service);
    await _mount(t, service, brightness: Brightness.dark);
    await _editWithDraft(t);
    t.view.viewInsets = const FakeViewPadding(bottom: 300);
    addTearDown(t.view.resetViewInsets);
    await t.pump(const Duration(milliseconds: 400));
    final preview = find.descendant(
        of: find
            .ancestor(
                of: find.text('Редактирование'), matching: find.byType(Column))
            .first,
        matching: find.text(_mine));
    final previewStyle = t.widget<Text>(preview).style!;
    expect(previewStyle.color,
        Theme.of(t.element(preview)).colorScheme.onSurfaceVariant);
    final cancel = find.byTooltip('Отменить редактирование');
    expect(t.getBottomRight(_field).dy, lessThanOrEqualTo(812 - 300));
    expect(cancel.hitTestable(), findsOneWidget);
    await t.tap(cancel);
    await t.pump();
    await _verifyDraft(t, service);
  });

  testWidgets(
      'token refresh and offline round trip preserve the open editor and the reply',
      (t) async {
    final service = _Chat();
    await _open(t, service);
    var online = true;
    await _mount(t, service, probe: () async => online);
    await _editWithDraft(t);
    final auth = Supabase.instance.client.auth;
    final before = auth.currentSession!.accessToken;
    await t.runAsync(() => auth.refreshSession());
    await t.pump();
    await t.pump(const Duration(milliseconds: 250));
    expect(auth.currentSession!.accessToken, isNot(before));
    expect(_bar(t).controller.text, _corrected);
    final link = AppConnectionStatusHost.maybeRead(t.element(_field))!;
    online = false;
    await link.refresh();
    await t.pump();
    expect(find.text(_peer), findsOneWidget);
    expect(find.text('Редактирование'), findsOneWidget);
    expect(_field.hitTestable(), findsNothing);
    expect(_bar(t).controller.text, _corrected);
    expect(service.edits, isEmpty);
    online = true;
    await link.refresh();
    await t.pump();
    expect(_field.hitTestable(), findsOneWidget);
    await _submit(t);
    expect(service.edits, [('own', _corrected)]);
    await _verifyDraft(t, service);
  });

  testWidgets('a message menu cannot outlive its signed-in student', (t) async {
    final service = _Chat();
    await _open(t, service);
    await t.longPress(find.text(_peer));
    await t.pump(const Duration(milliseconds: 300));
    expect(find.text('Ответить'), findsOneWidget);
    await t.runAsync(() => Supabase.instance.client.auth.refreshSession());
    await t.pump();
    expect(find.text('Ответить'), findsOneWidget);
    final navigator = t.state<NavigatorState>(find.byType(Navigator));
    unawaited(navigator.push(MaterialPageRoute<void>(
      builder: (_) => const Scaffold(body: Text('Другая страница')),
    )));
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    await t.runAsync(
        () => Supabase.instance.client.auth.signOut(scope: SignOutScope.local));
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    expect(find.text('Другая страница'), findsOneWidget);
    expect(find.text('Ответить', skipOffstage: false), findsNothing);
    navigator.pop();
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(find.text('Ответить'), findsNothing);
    expect(find.text(_peer), findsNothing);
    expect(find.text('Сессия изменилась. Откройте чат снова.'), findsOneWidget);
    expect(service.edits, isEmpty);
    expect(service.sent, isEmpty);
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(milliseconds: 400));
  });

  testWidgets(
      'signing out during a pending save hides the editor and suspended draft',
      (t) async {
    final service = _Chat()..save = Completer<void>();
    await _open(t, service);
    await _editWithDraft(t);
    await _submit(t);
    expect(find.text('Сохраняем…'), findsOneWidget);
    await t.runAsync(
        () => Supabase.instance.client.auth.signOut(scope: SignOutScope.local));
    await t.pump(const Duration(milliseconds: 100));
    service.save!.complete();
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    expect(find.text('Сохраняем…'), findsNothing);
    expect(find.text('Редактирование'), findsNothing);
    expect(find.text(_draft), findsNothing);
    expect(find.text(_corrected), findsNothing);
    expect(find.text(_peer), findsNothing);
    expect(find.text(_mine), findsNothing);
    expect(find.text('Сессия изменилась. Откройте чат снова.'), findsOneWidget);
    expect(_field, findsNothing);
    expect(service.edits, [('own', _corrected)]);
    expect(service.sent, isEmpty);
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(milliseconds: 400));
  });
}
