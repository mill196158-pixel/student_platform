import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:student_platform/src/ui/chats/core/chat_message_cache_store.dart';
import 'package:student_platform/src/ui/chats/data/dm_api.dart';
import 'package:student_platform/src/ui/learning/models/chat_file.dart';
import 'package:student_platform/src/ui/learning/models/message.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/message_builder.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/message_receipt.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final calls = <http.Request>[];
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'https://example.invalid',
      publishableKey: 'test',
      authOptions: const FlutterAuthClientOptions(
          autoRefreshToken: false, detectSessionInUri: false),
      httpClient: MockClient((request) async {
        calls.add(request);
        return http.Response(jsonEncode('server-id'), 200,
            headers: {'content-type': 'application/json'}, request: request);
      }),
    );
    String part(Object value) =>
        base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final token = '${part({'alg': 'none'})}.${part({
          'sub': 'user',
          'iat': now,
          'exp': now + 3600
        })}.sig';
    await Supabase.instance.client.auth.setInitialSession(jsonEncode({
      'access_token': token,
      'refresh_token': 'test',
      'token_type': 'bearer',
      'expires_at': now + 3600,
      'user': {
        'id': 'user',
        'aud': 'authenticated',
        'app_metadata': {},
        'user_metadata': {},
        'created_at': '2026-01-01T00:00:00Z'
      }
    }));
  });
  tearDownAll(() => Supabase.instance.dispose());
  tearDown(() async {
    calls.clear();
    DmApi.debugLoadMessageById = null;
    await DmApi.clearSessionState();
    await ChatMessageCacheStore.clearOnLogout();
  });

  Message row(String id,
          {String owner = 'user',
          String chat = 'chat',
          bool failed = false,
          bool local = false}) =>
      Message(
        id: id,
        clientId: local || failed ? id : null,
        chatId: chat,
        authorId: owner,
        authorLogin: '',
        authorName: '',
        text: 'ОК',
        at: DateTime.utc(2026, 1, 1),
        deliveryStatus: failed
            ? MessageDeliveryStatus.failed
            : local
                ? MessageDeliveryStatus.sending
                : MessageDeliveryStatus.sent,
      );

  test('stale, wrong-conversation and wrong-account retries cannot dispatch',
      () async {
    for (final stale in [
      row('local_1', failed: true, owner: 'peer'),
      row('local_1', failed: true, chat: 'other'),
      row('local_1', failed: true)
    ]) {
      expect(
          await DmApi.retryFailedText(chatId: 'chat', message: stale), isEmpty);
    }
    await ChatMessageCacheStore.upsert('chat', row('local_1', failed: true));
    expect(
        await DmApi.retryFailedText(
            chatId: 'chat',
            message: row('local_1', failed: true, owner: 'peer')),
        isEmpty);
    expect(calls, isEmpty);
  });

  test('updating an old identical message cannot consume a new attempt',
      () async {
    final old = row('original');
    final next = row('local_1', local: true);
    await ChatMessageCacheStore.replace(chatId: 'chat', messages: [old, next]);
    await ChatMessageCacheStore.reconcileUpsert(
        'chat', old.copyWith(isPinned: true));
    expect(ChatMessageCacheStore.messagesSync('chat').map((m) => m.id),
        unorderedEquals(['original', 'local_1']));
    await ChatMessageCacheStore.replace(chatId: 'chat', messages: [next, old]);
    expect(ChatMessageCacheStore.messagesSync('chat'), hasLength(2));
    await ChatMessageCacheStore.clearAllMemory();
    final disk = await ChatMessageCacheStore.read('chat');
    expect(
        disk.messages.singleWhere((m) => m.id == 'local_1').isFailed, isTrue);
    expect(disk.messages.where((m) => !m.isLocal), hasLength(1));
  });

  test('ambiguous echo does not eat either of two pending sends', () async {
    await ChatMessageCacheStore.replace(
        chatId: 'chat',
        messages: [row('local_1', local: true), row('local_2', local: true)]);
    await ChatMessageCacheStore.reconcileUpsert('chat', row('new'));
    expect(ChatMessageCacheStore.messagesSync('chat'), hasLength(3));
    await ChatMessageCacheStore.reconcileUpsert('chat', row('new'),
        clientId: 'local_1');
    expect(ChatMessageCacheStore.messagesSync('chat').map((m) => m.id),
        unorderedEquals(['new', 'local_2']));
  });

  testWidgets(
      'file-only ACK without metadata still renders an attachment after cache restore',
      (tester) async {
    final restored = await tester.runAsync(() async {
      await ChatMessageCacheStore.initializeCurrentUser();
      DmApi.debugLoadMessageById = (
              {required chatId, required messageId}) async =>
          throw const SocketException('Offline after ACK');
      await DmApi.sendText(chatId: 'chat', text: '', fileIds: ['upload']);
      await ChatMessageCacheStore.clearAllMemory();
      return (await ChatMessageCacheStore.read('chat')).messages.single;
    });
    final row = restored!;
    expect(row.id, 'server-id');
    expect(row.isLocal, isFalse);
    expect(row.outboundFileIds, ['upload']);
    expect(row.attachments ?? const <ChatFile>[], isEmpty);
    final ticks = dmReceiptTicks(
        isMine: row.isMine('user'),
        enableDmReceipts: true,
        messageAt: row.at,
        isSending: row.isSending,
        isFailed: row.isFailed);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 320,
          child: buildBubble(
              m: row,
              time: '14:05',
              receiptTicks: ticks,
              showAvatar: false,
              isMe: true,
              onLongPress: null,
              onReply: () {},
              onReplyTap: (_) {},
              onReact: () {},
              reactions: const {},
              onRetryFailed: () =>
                  fail('Acknowledged files cannot be retried')),
        ),
      ),
    ));
    expect(find.text('14:05 ✓'), findsOneWidget);
    expect(find.text('Вложение'), findsOneWidget);
    expect(find.text('Повторить'), findsNothing);
    expect(calls, hasLength(1));
  });

  for (final (files, realtime) in [
    (false, false),
    (true, false),
    (true, true)
  ]) {
    test(
        'acknowledged DM stays sent after failed hydration, files=$files, realtime=$realtime',
        () async {
      await ChatMessageCacheStore.initializeCurrentUser();
      final ids = files ? ['file-b', 'file-a'] : <String>[];
      final hydrated = <(String, String)>[];
      DmApi.debugLoadMessageById =
          ({required chatId, required messageId}) async {
        hydrated.add((chatId, messageId));
        if (realtime) {
          final sentAt = DateTime.now().toUtc();
          await ChatMessageCacheStore.reconcileUpsert(
              chatId,
              Message(
                id: messageId,
                chatId: chatId,
                authorId: 'user',
                authorLogin: 'owner',
                authorName: 'Анна',
                text: 'Вот ответ',
                type: MessageType.file,
                replyToId: 'parent',
                at: sentAt,
                attachments: [
                  for (final file in ids)
                    ChatFile(
                      id: file,
                      chatId: chatId,
                      messageId: messageId,
                      fileName: '$file.pdf',
                      fileKey: file,
                      fileUrl: '',
                      fileType: 'application/pdf',
                      fileSize: 100,
                      uploadedBy: 'user',
                      uploadedAt: sentAt,
                    ),
                ],
              ));
        }
        if (files) throw const SocketException('Connection lost after ACK');
        return null;
      };

      final id = await DmApi.sendText(
          chatId: 'chat', text: 'Вот ответ', replyToId: 'parent', fileIds: ids);
      expect(id, 'server-id');
      expect(hydrated, [('chat', id)]);
      expect(calls.single.url.path, '/rest/v1/rpc/send_dm_message_once');
      final body = jsonDecode(calls.single.body) as Map;
      expect(body['p_client_key'], isNotEmpty);
      expect(body['p_file_ids'], ids);
      void verify(Message row) {
        expect(row.id, id);
        expect(row.text, 'Вот ответ');
        expect(row.replyToId, 'parent');
        expect(row.type, files ? MessageType.file : MessageType.text);
        if (realtime) {
          expect(row.attachments?.map((a) => a.fileName),
              ['file-b.pdf', 'file-a.pdf']);
        } else {
          expect(row.outboundFileIds, ids);
        }
        expect(row.deliveryStatus, MessageDeliveryStatus.sent);
        expect(row.isLocal, isFalse,
            reason: 'Server acknowledgement takes precedence over hydration');
        expect(row.clientId, isNull);
      }

      verify(DmApi.viewStateFor('chat').messages.single);
      await ChatMessageCacheStore.clearAllMemory();
      final restored =
          (await ChatMessageCacheStore.read('chat')).messages.single;
      verify(restored);
      expect(await DmApi.retryFailedText(chatId: 'chat', message: restored),
          isEmpty);
      expect(calls, hasLength(1));
    });
  }
}
