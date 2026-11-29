import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:student_platform/src/config/supabase_config.dart';
import 'package:student_platform/src/core/auth_session_scope.dart';
import 'package:student_platform/src/core/auth_session_scope_host.dart';
import 'package:student_platform/src/core/session_capabilities.dart';
import 'package:student_platform/src/core/session_capabilities_host.dart';
import 'package:student_platform/src/ui/chats/core/forward_author_proof_cache.dart';
import 'package:student_platform/src/ui/learning/models/message.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/forward_author_label.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'auth_session_scope_test.dart' show fakeSession;

Message source(
        {String chat = 'source',
        String id = 'message',
        String author = 'author'}) =>
    Message(
      id: id,
      chatId: chat,
      authorId: author,
      authorLogin: '',
      authorName: 'Real name',
      authorNameVerified: true,
      text: '',
      at: DateTime.utc(2026),
    );

Session boundSession(String user, String sessionId) {
  final claims = base64Url
      .encode(utf8.encode(jsonEncode({
        'iss': '${SupabaseConfig.url.replaceFirst(RegExp(r'/+$'), '')}/auth/v1',
        'sub': user,
        'session_id': sessionId,
        'aud': 'authenticated',
        'role': 'authenticated',
        'iat': 1700000000,
        'exp': 1800000000,
      })))
      .replaceAll('=', '');
  return fakeSession(user, access: 'header.$claims.signature');
}

File forwardProofTestFile() {
  final dir = Directory.systemTemp.createTempSync('forward_proofs_');
  addTearDown(() => dir.deleteSync(recursive: true));
  return File('${dir.path}/proofs.json');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('initial auth event may arrive after the forward is mounted',
      (tester) async {
    final events = StreamController<AuthState>.broadcast(sync: true);
    final current = fakeSession('owner');
    final scope = AuthSessionScope(
        currentSession: () => current, authEvents: events.stream);
    await tester.pumpWidget(MaterialApp(
        home: AuthSessionScopeHost(
            createScope: () => scope,
            child: ForwardAuthorLabel(
                originalChatId: 'source',
                messageId: 'message',
                authorId: 'author',
                storedName: 'Студент',
                debugLoader: ({required chatId, required messageId}) async =>
                    source(),
                builder: (_, name) => Text(name)))));
    expect(find.text('Студент'), findsNothing);
    events.add(AuthState(AuthChangeEvent.initialSession, current));
    await tester.pumpAndSettle();
    expect(find.text('Real name'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await events.close();
  });
  testWidgets(
      'only exact authorized original restores a generic forward author',
      (tester) async {
    final events = StreamController<AuthState>.broadcast(sync: true);
    var current = fakeSession('owner');
    final scope = AuthSessionScope(
        currentSession: () => current, authEvents: events.stream);
    events.add(AuthState(AuthChangeEvent.initialSession, current));
    final pending = Completer<Message?>();
    await tester.pumpWidget(MaterialApp(
        home: AuthSessionScopeHost(
            createScope: () => scope,
            child: ForwardAuthorLabel(
                originalChatId: 'source',
                messageId: 'message',
                authorId: 'author',
                storedName: 'Студент',
                debugLoader: ({required chatId, required messageId}) =>
                    pending.future,
                builder: (_, name) => Text(name)))));
    await tester.pump();
    expect(find.text('Студент'), findsNothing);
    pending.complete(source());
    await tester.pumpAndSettle();
    expect(find.text('Real name'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await events.close();
  });

  for (final mismatch in [
    'chat',
    'message',
    'author',
    'unverified',
    'denied'
  ]) {
    testWidgets(
        'does not reveal author for mismatched or unreadable original: $mismatch',
        (tester) async {
      final events = StreamController<AuthState>.broadcast(sync: true);
      final current = fakeSession('owner');
      final scope = AuthSessionScope(
          currentSession: () => current, authEvents: events.stream);
      events.add(AuthState(AuthChangeEvent.initialSession, current));
      await tester.pumpWidget(MaterialApp(
          home: AuthSessionScopeHost(
              createScope: () => scope,
              child: ForwardAuthorLabel(
                  originalChatId: 'source',
                  messageId: 'message',
                  authorId: 'author',
                  storedName: 'Студент',
                  debugLoader: ({required chatId, required messageId}) async {
                    if (mismatch == 'denied')
                      throw StateError('not authorized');
                    return source(
                            chat: mismatch == 'chat' ? 'other' : 'source',
                            id: mismatch == 'message' ? 'other' : 'message',
                            author: mismatch == 'author' ? 'other' : 'author')
                        .copyWith(authorNameVerified: mismatch != 'unverified');
                  },
                  builder: (_, name) => Text(name)))));
      await tester.pumpAndSettle();
      expect(find.text('Студент'), findsNothing);
      expect(find.text('Real name'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await events.close();
    });
  }

  testWidgets('late result from a previous account is never displayed',
      (tester) async {
    final events = StreamController<AuthState>.broadcast(sync: true);
    var current = fakeSession('a');
    final scope = AuthSessionScope(
        currentSession: () => current, authEvents: events.stream);
    events.add(AuthState(AuthChangeEvent.initialSession, current));
    final first = Completer<Message?>();
    var calls = 0;
    await tester.pumpWidget(MaterialApp(
        home: AuthSessionScopeHost(
            createScope: () => scope,
            child: ForwardAuthorLabel(
                originalChatId: 'source',
                messageId: 'message',
                authorId: 'author',
                storedName: 'Студент',
                debugLoader: ({required chatId, required messageId}) {
                  calls++;
                  return calls == 1 ? first.future : Future.value(null);
                },
                builder: (_, name) => Text(name)))));
    await tester.pump();
    current = fakeSession('b');
    events.add(AuthState(AuthChangeEvent.signedIn, current));
    await tester.pump();
    first.complete(source());
    await tester.pumpAndSettle();
    expect(find.text('Студент'), findsNothing);
    expect(find.text('Real name'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await events.close();
  });
  testWidgets(
      'cache-only never requests a name or accepts a late online result',
      (tester) async {
    final events = StreamController<AuthState>.broadcast(sync: true);
    final owner = fakeSession('owner');
    final scope = AuthSessionScope(
        currentSession: () => owner, authEvents: events.stream);
    events.add(AuthState(AuthChangeEvent.initialSession, owner));
    final pending = Completer<Message?>();
    var calls = 0;
    late SessionCapabilities capabilities;
    await tester.pumpWidget(MaterialApp(
      home: AuthSessionScopeHost(
        createScope: () => scope,
        child: SessionCapabilitiesHost(
          child: Builder(builder: (context) {
            capabilities = SessionCapabilitiesHost.maybeOf(context)!;
            return ForwardAuthorLabel(
              originalChatId: 'source',
              messageId: 'message',
              authorId: 'author',
              storedName: 'Студент',
              debugLoader: ({required chatId, required messageId}) {
                calls++;
                return pending.future;
              },
              builder: (_, name) => Text(name),
            );
          }),
        ),
      ),
    ));
    bool grant(SessionCapabilityMode mode) => capabilities.grant(
        mode, capabilities.beginAuthorization(scope.capture()!)!);
    expect(grant(SessionCapabilityMode.cacheOnly), isTrue);
    await tester.pump();
    expect(calls, 0);
    expect(find.text('Студент'), findsNothing);
    expect(grant(SessionCapabilityMode.online), isTrue);
    await tester.pump();
    expect(calls, 1);
    expect(grant(SessionCapabilityMode.cacheOnly), isTrue);
    pending.complete(source());
    await tester.pumpAndSettle();
    expect(calls, 1);
    expect(find.text('Real name'), findsNothing);
    expect(find.text('Студент'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await events.close();
  });
  testWidgets(
      'verified name survives airplane and reconnect only for its original session',
      (tester) async {
    final events = StreamController<AuthState>.broadcast(sync: true);
    var owner = fakeSession('owner');
    final scope = AuthSessionScope(
        currentSession: () => owner, authEvents: events.stream);
    events.add(AuthState(AuthChangeEvent.initialSession, owner));
    late SessionCapabilities capabilities;
    var calls = 0;
    final widget = MaterialApp(
      home: AuthSessionScopeHost(
        createScope: () => scope,
        child: SessionCapabilitiesHost(
          child: Builder(builder: (context) {
            capabilities = SessionCapabilitiesHost.maybeOf(context)!;
            return ForwardAuthorLabel(
              originalChatId: 'source',
              messageId: 'message',
              authorId: 'author',
              storedName: 'Студент',
              debugLoader: ({required chatId, required messageId}) async {
                calls++;
                return calls == 1 ? source() : null;
              },
              builder: (_, name) => Text(name),
            );
          }),
        ),
      ),
    );
    await tester.pumpWidget(widget);
    bool grant(SessionCapabilityMode mode) => capabilities.grant(
        mode, capabilities.beginAuthorization(scope.capture()!)!);
    expect(grant(SessionCapabilityMode.online), isTrue);
    await tester.pumpAndSettle();
    expect(find.text('Real name'), findsOneWidget);
    final airplane = capabilities.beginAuthorization(scope.capture()!)!;
    await tester.pump(); // Temporary blocked frame before cache-only.
    expect(find.text('Real name'), findsOneWidget);
    expect(
        capabilities.grant(SessionCapabilityMode.cacheOnly, airplane), isTrue);
    await tester.pump();
    expect(find.text('Real name'), findsOneWidget);
    expect(grant(SessionCapabilityMode.online), isTrue);
    await tester.pumpAndSettle();
    expect(find.text('Real name'), findsOneWidget);
    expect(calls, 1);

    owner = fakeSession('different-owner');
    events.add(AuthState(AuthChangeEvent.signedIn, owner));
    await tester.pump();
    expect(find.text('Real name'), findsNothing);
    expect(find.text('Студент'), findsNothing);
    expect(grant(SessionCapabilityMode.online), isTrue);
    await tester.pumpAndSettle();
    expect(calls, 2);
    expect(find.text('Real name'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await events.close();
  });

  testWidgets('cold and reopened forward paint saved proof before any lookup',
      (tester) async {
    final file = forwardProofTestFile();
    final events = StreamController<AuthState>.broadcast(sync: true);
    const sessionId = '11111111-1111-4111-8111-111111111111';
    var session = boundSession('owner', sessionId);
    final scope = AuthSessionScope(
        currentSession: () => session, authEvents: events.stream);
    events.add(AuthState(AuthChangeEvent.initialSession, session));
    final key = ForwardAuthorProofCache.sourceKey(
        scope: scope,
        owner: scope.capture()!,
        project: SupabaseConfig.url,
        chatId: 'source',
        messageId: 'message',
        authorId: 'author')!;
    final cold = ForwardAuthorProofCache(storageFile: file);
    await tester.runAsync(() async {
      final previousProcess = ForwardAuthorProofCache(storageFile: file);
      await previousProcess.initialize();
      final check = previousProcess.beginCheck(key);
      await previousProcess.remember(key, 'Real name', check);
      previousProcess.endCheck(key, check);
      previousProcess.dispose();
      await cold.initialize();
    });
    final reopen = ValueNotifier(false);
    late SessionCapabilities caps;
    final verification = [Completer<Message?>(), Completer<Message?>()];
    var loads = 0;
    await tester.pumpWidget(MaterialApp(
        home: AuthSessionScopeHost(
      createScope: () => scope,
      child: SessionCapabilitiesHost(child: Builder(builder: (context) {
        caps = SessionCapabilitiesHost.maybeOf(context)!;
        return ValueListenableBuilder(
            valueListenable: reopen,
            builder: (_, opened, __) => !opened
                ? const SizedBox.shrink()
                : ForwardAuthorLabel(
                    originalChatId: 'source',
                    messageId: 'message',
                    authorId: 'author',
                    storedName: 'Студент',
                    debugCache: cold,
                    debugLoader: ({required chatId, required messageId}) {
                      return verification[loads++].future;
                    },
                    builder: (_, name) => Text(name)));
      })),
    )));
    void grant(SessionCapabilityMode mode) => expect(
        caps.grant(mode, caps.beginAuthorization(scope.capture()!)!), isTrue);
    grant(SessionCapabilityMode.cacheOnly);
    reopen.value = true;
    await tester.pump();
    expect(find.text('Real name'), findsOneWidget);
    expect(loads, 0);
    reopen.value = false;
    await tester.pump();
    grant(SessionCapabilityMode.online);
    reopen.value = true;
    await tester.pump();
    expect(find.text('Real name'), findsOneWidget);
    expect(loads, 1);
    verification[0].completeError(TimeoutException('source refresh delayed'));
    await tester.pumpAndSettle();
    expect(find.text('Real name'), findsOneWidget);
    reopen.value = false;
    await tester.pump();
    reopen.value = true;
    await tester.pump();
    expect(find.text('Real name'), findsOneWidget);
    expect(loads, 2);

    // A different user and a fresh session of the original user both miss.
    for (final other in [
      boundSession('different-owner', sessionId),
      boundSession('owner', '22222222-2222-4222-8222-222222222222'),
    ]) {
      session = other;
      events.add(AuthState(AuthChangeEvent.signedIn, session));
      grant(SessionCapabilityMode.cacheOnly);
      await tester.pump();
      expect(find.text('Real name'), findsNothing);
    }
    verification[1].complete(source());
    await tester.pumpAndSettle();
    expect(find.text('Real name'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    reopen.dispose();
    cold.dispose();
    await events.close();
  });

  test('proof expires and cannot reappear on cold initialization', () async {
    final file = forwardProofTestFile();
    var now = DateTime.utc(2026, 11, 29);
    final events = StreamController<AuthState>.broadcast(sync: true);
    final session =
        boundSession('owner', '11111111-1111-4111-8111-111111111111');
    final scope = AuthSessionScope(
        currentSession: () => session, authEvents: events.stream);
    events.add(AuthState(AuthChangeEvent.initialSession, session));
    final key = ForwardAuthorProofCache.sourceKey(
        scope: scope,
        owner: scope.capture()!,
        project: SupabaseConfig.url,
        chatId: 'source',
        messageId: 'message',
        authorId: 'author')!;
    final cache = ForwardAuthorProofCache(now: () => now, storageFile: file);
    await cache.initialize();
    final check = cache.beginCheck(key);
    await cache.remember(key, 'Real name', check);
    cache.endCheck(key, check);
    expect(cache.peek(key), 'Real name');
    now = now.add(const Duration(days: 1));
    expect(cache.peek(key), isNull);
    cache.dispose();
    final reopened = ForwardAuthorProofCache(now: () => now, storageFile: file);
    await reopened.initialize();
    expect(reopened.peek(key), isNull);
    reopened.dispose();
    scope.dispose();
    await events.close();
  });

  test('pending history hide fences every check across process restart',
      () async {
    final file = forwardProofTestFile();
    final events = StreamController<AuthState>.broadcast(sync: true);
    final session =
        boundSession('owner', '11111111-1111-4111-8111-111111111111');
    final scope = AuthSessionScope(
        currentSession: () => session, authEvents: events.stream);
    events.add(AuthState(AuthChangeEvent.initialSession, session));
    final owner = scope.capture()!;
    String key(String chat, String id) => ForwardAuthorProofCache.sourceKey(
        scope: scope,
        owner: owner,
        project: SupabaseConfig.url,
        chatId: chat,
        messageId: id,
        authorId: 'author')!;
    final original = key('source', 'original');
    final freshAttempt = key('source', 'other-message');
    final unrelated = key('different-chat', 'original');
    Future<void> verify(ForwardAuthorProofCache target, String key) async {
      final token = target.beginCheck(key);
      await target.remember(key, 'Verified name', token);
      target.endCheck(key, token);
    }

    final unavailableFile = File('${file.parent.path}/missing/proofs.json');
    final unavailable = ForwardAuthorProofCache(storageFile: unavailableFile);
    await unavailable.initialize();
    await verify(unavailable, original);
    expect(unavailable.peek(original), isNull);
    expect(unavailable.peek(original, allowVolatile: true), 'Verified name');
    expect(
        await unavailable.beginChatHistoryHide(
            scope: scope,
            owner: owner,
            project: SupabaseConfig.url,
            chatId: 'source'),
        isNull);
    expect(unavailableFile.existsSync(), isFalse);
    unavailable.dispose();

    final cache = ForwardAuthorProofCache(storageFile: file);
    await cache.initialize();
    await verify(cache, original);
    await verify(cache, unrelated);
    final oldCheck = cache.beginCheck(original);
    final oldHide = (await cache.beginChatHistoryHide(
        scope: scope,
        owner: owner,
        project: SupabaseConfig.url,
        chatId: 'source'))!;
    final supersedingHide = (await cache.beginChatHistoryHide(
        scope: scope,
        owner: owner,
        project: SupabaseConfig.url,
        chatId: 'source'))!;
    await cache.finishChatHistoryHide(
        scope: scope,
        owner: owner,
        project: SupabaseConfig.url,
        chatId: 'source',
        token: oldHide);
    expect(cache.isLookupBlocked(original), isTrue);
    await cache.remember(original, 'Delayed old result', oldCheck);
    await verify(cache, freshAttempt);
    expect(cache.peek(original), isNull);
    expect(cache.isDenied(freshAttempt), isTrue);
    expect(cache.peek(unrelated), 'Verified name');
    expect(file.existsSync(), isTrue);
    expect(File('${file.path}.next').existsSync(), isFalse);
    cache.dispose();

    final restarted = ForwardAuthorProofCache(storageFile: file);
    await restarted.initialize();
    final duringRecovery = restarted.beginCheck(freshAttempt);
    expect(restarted.isLookupBlocked(original), isTrue);
    expect(restarted.isLookupBlocked(freshAttempt), isTrue);
    expect(restarted.peek(original), isNull);
    expect(restarted.peek(unrelated), 'Verified name');
    await restarted.finishChatHistoryHide(
        scope: scope,
        owner: owner,
        project: SupabaseConfig.url,
        chatId: 'source',
        token: supersedingHide);
    expect(restarted.isLookupBlocked(freshAttempt), isTrue);
    final confirmedRetry = (await restarted.beginChatHistoryHide(
        scope: scope,
        owner: owner,
        project: SupabaseConfig.url,
        chatId: 'source'))!;
    final blockedStaging = Directory('${file.path}.next')..createSync();
    await restarted.finishChatHistoryHide(
        scope: scope,
        owner: owner,
        project: SupabaseConfig.url,
        chatId: 'source',
        token: confirmedRetry);
    expect(restarted.isLookupBlocked(freshAttempt), isTrue);
    final afterFailedRelease = ForwardAuthorProofCache(storageFile: file);
    await afterFailedRelease.initialize();
    expect(afterFailedRelease.isLookupBlocked(freshAttempt), isTrue);
    afterFailedRelease.dispose();
    blockedStaging.deleteSync();
    await restarted.finishChatHistoryHide(
        scope: scope,
        owner: owner,
        project: SupabaseConfig.url,
        chatId: 'source',
        token: confirmedRetry);
    expect(restarted.isLookupBlocked(freshAttempt), isFalse);
    expect(restarted.isDenied(original), isTrue);
    await restarted.remember(freshAttempt, 'Delayed result', duringRecovery);
    expect(restarted.peek(freshAttempt), isNull);
    await verify(restarted, freshAttempt);
    expect(restarted.peek(freshAttempt), 'Verified name');
    final staleCheck = restarted.beginCheck(freshAttempt);
    final revokeCheck = restarted.beginCheck(freshAttempt);
    await restarted.deny(freshAttempt, revokeCheck);
    await restarted.remember(freshAttempt, 'Old result', staleCheck);
    expect(restarted.peek(freshAttempt), isNull);
    final afterDenial = ForwardAuthorProofCache(storageFile: file);
    await afterDenial.initialize();
    expect(afterDenial.isDenied(freshAttempt), isTrue);
    expect(afterDenial.peek(freshAttempt), isNull);
    afterDenial.dispose();
    await verify(restarted, freshAttempt);
    await restarted.deny(freshAttempt, staleCheck);
    expect(restarted.peek(freshAttempt), 'Verified name');
    restarted.dispose();
    scope.dispose();
    await events.close();
  });
}
