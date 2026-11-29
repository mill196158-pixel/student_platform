import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:student_platform/src/config/supabase_config.dart';
import 'package:student_platform/src/core/auth_session_scope.dart';
import 'package:student_platform/src/core/session_capabilities.dart';
import 'package:student_platform/src/ui/chats/core/cached_chat_message_bubble.dart';
import 'package:student_platform/src/ui/chats/core/dm_chat_service.dart';
import 'package:student_platform/src/ui/chats/core/forward_author_proof_cache.dart';
import 'package:student_platform/src/ui/chats/core/forward_payload.dart';
import 'package:student_platform/src/ui/chats/core/project_chat_server_cache.dart';
import 'package:student_platform/src/ui/chats/core/scoped_forward_author_resolver.dart';
import 'package:student_platform/src/ui/learning/models/message.dart';
import 'package:student_platform/src/ui/learning/models/chat_file.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'forward_author_label_test.dart' show boundSession, forwardProofTestFile;

class _Service implements DmChatService {
  @override
  String get currentUserId => 'owner';
  @override
  bool get canReadCached => true;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _ForwardSnapshot implements ProjectChatServerCache {
  _ForwardSnapshot(this.scope);
  @override
  final AuthSessionScope scope;
  @override
  String get project => SupabaseConfig.url;
  final readResult = Completer<List<Message>?>();
  var reads = 0;
  @override
  Future<List<Message>?> read(String chat, SessionCapabilities caps) {
    reads++;
    return readResult.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets(
      'cached nested outer author is stable on the first rendered frame',
      (tester) async {
    final file = forwardProofTestFile();
    final events = StreamController<AuthState>.broadcast(sync: true);
    final session =
        boundSession('owner', '11111111-1111-4111-8111-111111111111');
    final scope = AuthSessionScope(
        currentSession: () => session, authEvents: events.stream);
    events.add(AuthState(AuthChangeEvent.initialSession, session));
    final owner = scope.capture()!;
    final caps = SessionCapabilities(scope);
    expect(
        caps.grant(
            SessionCapabilityMode.cacheOnly, caps.beginAuthorization(owner)!),
        isTrue);
    final store = _ForwardSnapshot(scope);
    String key(String chat, String message, String author) =>
        ForwardAuthorProofCache.sourceKey(
            scope: scope,
            owner: owner,
            project: store.project,
            chatId: chat,
            messageId: message,
            authorId: author)!;
    final outerKey = key('outer-chat', 'outer-id', 'outer-author');
    final innerKey = key('inner-chat', 'inner-id', 'inner-author');
    final cold = ForwardAuthorProofCache(storageFile: file);
    await tester.runAsync(() async {
      final old = ForwardAuthorProofCache(storageFile: file);
      await old.initialize();
      for (final (key, name) in [
        (outerKey, 'Проверенный внешний автор'),
        (innerKey, 'Проверенный вложенный автор'),
      ]) {
        final check = old.beginCheck(key);
        await old.remember(key, name, check);
        old.endCheck(key, check);
      }
      old.dispose();
      await cold.initialize();
    });
    final resolver = ScopedForwardAuthorResolver(
        store: store, capabilities: caps, debugProofs: cold);
    final fixtureTime = DateTime.utc(2026);
    final inner = ForwardPayload(fromChatId: 'inner-chat', items: [
      ForwardItem(
          messageId: 'inner-id',
          authorId: 'inner-author',
          authorName: 'Студент',
          at: fixtureTime,
          text: 'Вложенный текст',
          files: const []),
    ]);
    Widget bubble(String originalId) {
      final payload = ForwardPayload(fromChatId: 'outer-chat', items: [
        ForwardItem(
            messageId: originalId,
            authorId: 'outer-author',
            authorName: 'Студент',
            at: fixtureTime,
            text: inner.encodeForText(),
            files: const []),
      ]);
      return MaterialApp(
          home: Scaffold(
              body: CachedChatMessageBubble(
        message: Message(
            id: 'forward-destination',
            chatId: 'destination',
            authorId: 'sender',
            authorLogin: '',
            authorName: '',
            text: payload.encodeForText(),
            at: fixtureTime),
        service: _Service(),
        showAuthor: false,
        authorResolver: resolver,
      )));
    }

    final verifiedOuter = find.text('Проверенный внешний автор');
    final verifiedInner =
        find.text('Проверенный вложенный автор: Вложенный текст');
    final neutral = find.byIcon(Icons.person_outline_rounded);
    await tester.pumpWidget(bubble('outer-id'));
    expect(verifiedOuter, findsOneWidget);
    expect(verifiedInner, findsOneWidget);
    expect(neutral, findsNothing);
    expect(store.reads, 0);
    final innerTop = tester.getTopLeft(verifiedInner).dy;
    await tester.pumpWidget(bubble('unknown-outer'));
    expect(verifiedOuter, findsNothing);
    expect(verifiedInner, findsOneWidget);
    expect(neutral, findsOneWidget);
    expect(find.textContaining('Студент'), findsNothing);
    expect(tester.getTopLeft(verifiedInner).dy, innerTop);
    store.readResult.complete(null);
    await tester.pumpWidget(bubble('outer-id'));
    final denied = cold.beginCheck(outerKey);
    await tester.runAsync(() => cold.deny(outerKey, denied));
    await tester.pump();
    expect(verifiedOuter, findsNothing);
    expect(neutral, findsOneWidget);
    expect(
        await resolver.resolve(
            sourceChatId: 'outer-chat',
            messageId: 'outer-id',
            authorId: 'outer-author'),
        isNull);
    expect(verifiedInner, findsOneWidget);
    expect(tester.getTopLeft(verifiedInner).dy, innerTop);
    await tester.pumpWidget(const SizedBox.shrink());
    cold.dispose();
    caps.dispose();
    scope.dispose();
    await events.close();
  });

  testWidgets(
      'local bubble renders author, time, reactions and forward without network',
      (tester) async {
    final service = _Service();
    final at = DateTime(2026, 11, 6, 10, 42);
    final forward = ForwardPayload(fromChatId: 'chat', items: [
      ForwardItem(
          messageId: 'm',
          authorId: 'a',
          authorName: 'Автор',
          at: at,
          text: 'Текст пересылки',
          files: [
            const ForwardFileRef(
                url: 'https://untrusted.invalid/private',
                name: 'file.pdf',
                type: 'application/pdf',
                size: 42)
          ])
    ]);
    final message = Message(
        id: 'id',
        chatId: 'chat',
        authorId: 'other',
        authorLogin: 'other',
        authorName: 'Собеседник',
        text: forward.encodeForText(),
        at: at,
        reactions: const {'❤️': 2});
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: CachedChatMessageBubble(
                message: message, service: service, showAuthor: true))));
    expect(find.text('Собеседник'), findsOneWidget);
    expect(find.textContaining('Автор: Текст пересылки'), findsOneWidget);
    expect(find.textContaining('file.pdf'), findsOneWidget);
    expect(find.text('❤️ 2'), findsOneWidget);
    expect(find.textContaining('10:42'), findsOneWidget);
    expect(find.byWidgetPredicate((w) => w is Image && w.image is NetworkImage),
        findsNothing);
    expect(find.textContaining('__FG__:'), findsNothing);
  });

  testWidgets('serialized forward keeps text, verified author and canonical file', (tester) async {
    final now = DateTime.utc(2026, 1, 2);
    final file = ChatFile(id: 'file-id', chatId: 'chat', messageId: 'outer',
      fileName: 'a.pdf', fileKey: 'chats/a', fileUrl: 'https://example.test/chats/a',
      fileType: 'application/pdf', fileSize: 9, uploadedBy: 'a', uploadedAt: now,
      deletionVerified: true);
    final source = Message.fromJson({
      'id': 'outer', 'chat_id': 'chat', 'author_id': 'a',
      'author_name': 'Студент', 'author_login': '', 'author_name_verified': true,
      'created_at': now.toIso8601String(), 'msg_type': 'forward',
      'content': {'from_chat_id': 'chat', 'items': [{
        'id': 'inner', 'author_id': 'b', 'author_name': 'Автор',
        'created_at': now.toIso8601String(), 'text': 'Студент',
        'attachments': [{'id': file.id, 'url': file.fileUrl,
          'name': file.fileName, 'mime': file.fileType, 'size': file.fileSize}]
      }]}, 'attachments': [file.toJson()],
    });
    final restored = Message.fromJson(source.toJson());
    expect(restored.forward!.items.single.attachments.single.url, file.fileUrl);
    expect(restored.forward!.items.single.text, 'Студент');
    expect(restored.authorNameVerified, isTrue);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: CachedChatMessageBubble(
      message: restored, service: _Service(), showAuthor: true,
      debugForwardAttachmentBuilder: (f) => Text('local:${f.id}')))));
    expect(find.text('local:file-id'), findsOneWidget);
    expect(find.textContaining('Автор: Студент'), findsOneWidget);
    expect(find.text('Студент'), findsOneWidget);

    final unknown = restored.copyWith(authorNameVerified: false);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: CachedChatMessageBubble(
      message: unknown, service: _Service(), showAuthor: true,
      debugForwardAttachmentBuilder: (f) => Text('local:${f.id}')))));
    expect(find.text('Студент'), findsNothing);
    expect(find.textContaining('Автор: Студент'), findsOneWidget);
  });

  testWidgets('cached nested forward omits only the generated author', (tester) async {
    final at = DateTime.utc(2026);
    final inner = ForwardPayload(fromChatId: 'source', items: [
      ForwardItem(messageId: 'inner', authorId: 'author', authorName: 'Студент',
          at: at, text: 'Студент', files: const []),
    ]);
    final outer = ForwardPayload(fromChatId: 'wrapper', items: [
      ForwardItem(messageId: 'outer', authorId: 'sender', authorName: 'Отправитель',
          at: at, text: inner.encodeForText(), files: const []),
    ]);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: CachedChatMessageBubble(
      message: Message(id: 'copy', chatId: 'destination', authorId: 'sender',
          authorLogin: '', authorName: 'Отправитель', at: at, text: outer.encodeForText()),
      service: _Service(), showAuthor: false,
    ))));
    expect(find.textContaining('Пересланные сообщения\nСтудент'), findsOneWidget);
    expect(find.textContaining('Студент:'), findsNothing);
    expect(find.textContaining('имя не подтверждено'), findsNothing);
  });

  testWidgets('nested forward opens only exact, nondeleted canonical references', (tester) async {
    final at = DateTime.utc(2026, 1, 2);
    final file = ChatFile(id: 'file-id', chatId: 'chat', messageId: 'outer',
      fileName: 'a.pdf', fileKey: 'chats/a', fileUrl: 'https://example.test/chats/a',
      fileType: 'application/pdf', fileSize: 9, uploadedBy: 'a', uploadedAt: at,
      deletionVerified: true);
    final nested = ForwardPayload(fromChatId: 'chat', items: [ForwardItem(
      messageId: 'inner', authorId: 'a', authorName: 'Автор', at: at, text: '',
      files: [ForwardFileRef(id: file.id, url: file.fileUrl, name: file.fileName,
        type: file.fileType, size: file.fileSize)])]);
    final outer = ForwardPayload(fromChatId: 'chat', items: [ForwardItem(
      messageId: 'outer', authorId: 'a', authorName: 'Автор', at: at,
      text: nested.encodeForText(), files: const [])]);
    Message make(ChatFile f) => Message(id: 'm', chatId: 'chat', authorId: 'a',
      authorLogin: 'a', authorName: 'Автор', text: outer.encodeForText(), at: at,
      attachments: [f]);
    Future<void> show(ChatFile f) => tester.pumpWidget(MaterialApp(home: Scaffold(
      body: CachedChatMessageBubble(message: make(f), service: _Service(), showAuthor: false,
        debugForwardAttachmentBuilder: (f) => Text('local:${f.fileUrl}')))));
    await show(file);
    expect(find.text('local:https://example.test/chats/a'), findsOneWidget);
    await show(file.copyWith(fileUrl: 'https://example.test/chats/different'));
    expect(find.text('local:https://example.test/chats/a'), findsNothing);
    expect(find.text('local:https://example.test/chats/different'), findsNothing);
    expect(find.textContaining('a.pdf'), findsWidgets);
    await show(file.copyWith(isDeleted: true));
    expect(find.textContaining('local:'), findsNothing);
    // A historical snapshot with an implicit false deletion flag must not
    // promote the forwarded reference to a verified local attachment.
    final oldFile = ChatFile.fromJson({...file.toJson()}..remove('deletion_verified'));
    expect(oldFile.isDeleted, isFalse);
    expect(oldFile.deletionVerified, isFalse);
    await show(oldFile);
    expect(find.textContaining('📎 a.pdf'), findsOneWidget);
    expect(find.textContaining('local:'), findsNothing);
    final ambiguous = make(file).copyWith(attachments: [
      file, file.copyWith(fileUrl: 'https://example.test/chats/other')]);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: CachedChatMessageBubble(
      message: ambiguous, service: _Service(), showAuthor: false,
      debugForwardAttachmentBuilder: (f) => Text('local:${f.fileUrl}')))));
    expect(find.textContaining('📎 a.pdf'), findsOneWidget);
    expect(find.textContaining('local:'), findsNothing);
  });
}
