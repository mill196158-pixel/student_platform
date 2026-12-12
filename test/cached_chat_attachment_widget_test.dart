import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ffi';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:student_platform/src/ui/learning/widgets/file_card.dart';
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqlite3/open.dart';
import 'package:student_platform/src/core/auth_session_scope.dart';
import 'package:student_platform/src/core/offline_policy_grant.dart';
import 'package:student_platform/src/core/session_capabilities.dart';
import 'package:student_platform/src/services/chat_file_access.dart';
import 'package:student_platform/src/ui/chats/core/cached_chat_attachment.dart';
import 'package:student_platform/src/ui/chats/core/cached_chat_message_bubble.dart';
import 'package:student_platform/src/ui/chats/core/forward_payload.dart';
import 'package:student_platform/src/ui/chats/core/project_chat_server_cache.dart';
import 'package:student_platform/src/ui/chats/core/scoped_forward_author_resolver.dart';
import 'package:student_platform/src/ui/chats/core/dm_chat_service.dart';
import 'package:student_platform/src/ui/learning/models/chat_file.dart';
import 'package:student_platform/src/ui/learning/models/message.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'chat_file_durable_receipt_test.dart' show signInWithFileSession;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('source change, revoke and local document open stay offline', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final dir = (await tester.runAsync(() => Directory.systemTemp.createTemp('cached-widget-')))!;
    const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathChannel, (_) async => dir.path);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('com.llfbandit.app_links/events'), (_) async => null);
    var requests = 0;
    await Supabase.initialize(url: 'https://example.test', publishableKey: 'test',
      httpClient: MockClient((_) async { requests++; throw const SocketException('offline'); }),
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false));
    const uid = 'widget-owner';
    const sid = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
    await signInWithFileSession(Supabase.instance.client, uid, sid);
    final session = Supabase.instance.client.auth.currentSession!;
    final events = StreamController<AuthState>.broadcast(sync: true);
    final scope = AuthSessionScope(currentSession: () => session, authEvents: events.stream);
    events.add(AuthState(AuthChangeEvent.initialSession, session));
    final caps = SessionCapabilities(scope);
    caps.grant(SessionCapabilityMode.cacheOnly, caps.beginAuthorization(scope.capture()!)!);
    var service = DmChatService.cachedOnly(peerId: 'peer', initialChatId: 'chat', capabilities: caps,
      cacheReader: (_, __) async => throw StateError('not used'));
    expect(service.canReadCached, isTrue);
    ChatFile makeFile(String name, String mime, {bool deleted = false}) => ChatFile(
      id: name, chatId: 'chat', messageId: 'm', fileName: name, fileKey: name,
      fileUrl: 'https://studentsplatform.storage.yandexcloud.net/chats/test/$name',
      fileType: mime, fileSize: 3, uploadedBy: uid, uploadedAt: DateTime.utc(2026), isDeleted: deleted);
    final first = makeFile('first.png', 'image/png');
    final second = makeFile('second.png', 'image/png');
    final document = makeFile('document.pdf', 'application/pdf')
        .copyWith(deletionVerified: true);
    final missingDocument = makeFile('missing.docx',
        'application/vnd.openxmlformats-officedocument.wordprocessingml.document');
    // Distinct, decodable 2×2 PNGs for the disk copy and the two thumbnails.
    final png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAE0lEQVR4nGP8//8/AwMDEwMYAAAkBgMBXaJOiAAAAABJRU5ErkJggg==');
    final firstPng = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAEElEQVR4nGP8zwACTGCSAQANHQEDgslx/wAAAABJRU5ErkJggg==');
    final secondPng = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAEklEQVR4nGNkYPjPwMDAxAAGAAsfAQMU4wsAAAAAAElFTkSuQmCC');
    Future<void> save(ChatFile item, List<int> bytes) async {
      final key = ChatFileAccess.keyFor(item.fileUrl)!;
      final file = File('${dir.path}/authorized_chat_files/$uid/${sha256.convert(utf8.encode('$uid:$key'))}');
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes);
      await File('${file.path}.grant').writeAsString('chat-file-grant-v2:$sid');
    }
    await tester.runAsync(() async {
      await save(first, png);
      await save(second, png);
      await save(document, [7, 8, 9]);
    });
    final gate = Completer<void>();
    Future<void> mount(ChatFile file, {Future<void> Function()? beforeRead,
        Future<bool> Function(String)? open, bool actualRead = false,
        Future<Uint8List?> Function(ChatFile)? read}) async {
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: CachedChatAttachment(
        file: file, service: service, debugBeforeRead: beforeRead, debugOpen: open,
        debugRead: read ?? (actualRead ? null : (item) async => item.isImage
            ? (item.id == first.id ? firstPng : secondPng)
            : Uint8List.fromList([7, 8, 9]))))));
      await tester.pump();
    }
    final thumbnail = find.descendant(
      of: find.byType(CachedChatAttachment),
      matching: find.byWidgetPredicate((widget) => widget is RawImage && widget.image != null),
    ).hitTestable();
    Future<void> waitForThumbnail() async {
      final deadline = Stopwatch()..start();
      while (thumbnail.evaluate().isEmpty && deadline.elapsed < const Duration(seconds: 10)) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
      expect(thumbnail, findsOneWidget, reason: 'The decoded thumbnail must accept a tap');
    }
    await mount(first, beforeRead: () => gate.future);
    await mount(second);
    gate.complete();
    await waitForThumbnail();
    expect(find.text('Вложение: first.png'), findsNothing);
    final shown = tester.widget<Image>(find.byType(Image).first).image as MemoryImage;
    expect(shown.bytes, secondPng);
    await tester.tap(thumbnail);
    await tester.pumpAndSettle();
    expect(find.byType(InteractiveViewer), findsOneWidget);
    expect(find.descendant(of: find.byType(InteractiveViewer),
        matching: find.byWidgetPredicate((widget) => widget is RawImage && widget.image != null)),
        findsOneWidget);
    expect(find.byTooltip('Назад'), findsOneWidget);
    expect(tester.widget<Material>(find.ancestor(
      of: find.byType(InteractiveViewer), matching: find.byType(Material)).first).color,
      Colors.white);
    await tester.tap(find.byTooltip('Назад'));
    await tester.pump();
    expect(find.byType(InteractiveViewer), findsNothing);
    expect(tester.state<NavigatorState>(find.byType(Navigator)).canPop(), isFalse);
    await waitForThumbnail();
    await tester.tap(thumbnail);
    // A second tap before the overlay frame must not add another back entry.
    await tester.tap(thumbnail);
    await tester.pumpAndSettle();
    expect(find.byType(InteractiveViewer), findsOneWidget);
    final viewerSize = tester.getSize(find.byType(InteractiveViewer));
    expect(viewerSize, tester.view.physicalSize / tester.view.devicePixelRatio);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.byType(InteractiveViewer), findsNothing);
    expect(tester.state<NavigatorState>(find.byType(Navigator)).canPop(), isFalse);
    await waitForThumbnail();
    await tester.tap(thumbnail);
    await tester.pumpAndSettle();
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: CachedChatAttachment(
      file: makeFile('second.png', 'image/png', deleted: true), service: service))));
    expect(find.byType(InteractiveViewer), findsNothing);
    expect(find.byType(Image), findsNothing);
    final documentReadGate = Completer<void>();
    await mount(document, beforeRead: () => documentReadGate.future);
    tester.widget<AppFileCard>(find.byType(AppFileCard)).onTap!();
    await tester.pump();
    expect(find.text('Файл ещё читается.'), findsOneWidget);
    documentReadGate.complete();
    await tester.pump();
    ScaffoldMessenger.of(tester.element(find.byType(AppFileCard))).clearSnackBars();
    await tester.pumpAndSettle();
    final missingBytes = await tester.runAsync(() => ChatFileAccess.readCachedOnly(
        missingDocument.fileUrl, permit: () => service.canReadCached));
    expect(missingBytes, isNull);
    await mount(missingDocument, read: (_) async => missingBytes);
    await tester.pump();
    expect(find.byType(AppFileCard), findsOneWidget);
    tester.widget<AppFileCard>(find.byType(AppFileCard)).onTap!();
    await tester.pump();
    expect(find.text('Локальная копия недоступна.'), findsOneWidget);
    ScaffoldMessenger.of(tester.element(find.byType(AppFileCard))).clearSnackBars();
    await tester.pumpAndSettle();
    // An interrupted access check is not a grant, even if the file is intact.
    const pendingHint = 'Для проверки доступа подключитесь к сети и снова откройте чат.';
    final pendingDoc = makeFile('pending.pdf', 'application/pdf');
    final pendingImage = makeFile('pending.png', 'image/png');
    final pendingPaths = <String>[];
    await tester.runAsync(() async {
      for (final item in [pendingDoc, pendingImage]) {
        await save(item, png);
        final key = ChatFileAccess.keyFor(item.fileUrl)!;
        final path = '${dir.path}/authorized_chat_files/$uid/${sha256.convert(utf8.encode('$uid:$key'))}';
        await File('$path.grant').rename('$path.pending');
        pendingPaths.add(path);
      }
    });
    await tester.runAsync(() async {
      var hinted = false;
      expect(await ChatFileAccess.readCachedOnly(pendingDoc.fileUrl,
          permit: () => true, onPendingRevalidation: () => hinted = true), isNull);
      expect(hinted, isTrue);
    });
    var openedPending = false;
    await mount(pendingDoc, actualRead: true, open: (_) async {
      openedPending = true;
      return true;
    });
    Future<void> waitForLocalRead() async {
      for (var i = 0; i < 100; i++) {
        final future = tester.widget<FutureBuilder<Uint8List?>>(
            find.byType(FutureBuilder<Uint8List?>)).future!;
        var resolved = false;
        unawaited(future.then((_) { resolved = true; }));
        await tester.pump();
        if (resolved) {
          await tester.pump();
          return;
        }
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      }
      fail('Cached attachment did not resolve');
    }
    await waitForLocalRead();
    tester.widget<AppFileCard>(find.byType(AppFileCard)).onTap!();
    await tester.pump();
    expect(find.text(pendingHint), findsOneWidget,
        reason: tester.widgetList<Text>(find.byType(Text)).map((t) => t.data).join(' | '));
    expect(openedPending, isFalse);
    ScaffoldMessenger.of(tester.element(find.byType(AppFileCard))).clearSnackBars();
    await tester.pumpAndSettle();
    await mount(pendingImage, actualRead: true);
    await waitForLocalRead();
    expect(find.textContaining(pendingHint), findsOneWidget);
    expect(thumbnail, findsNothing);
    await tester.runAsync(() async {
      final base = pendingPaths.first;
      final marker = File('$base.pending');
      final denial = File('$base.denied');
      for (final state in ['different-session', 'first-download', 'denied', 'stale']) {
        if (state == 'denied') await denial.writeAsString('denied');
        await marker.writeAsString(switch (state) {
          'different-session' => 'chat-file-grant-v2:another-session',
          'first-download' => 'chat-file-pending-v1',
          _ => 'chat-file-grant-v2:$sid',
        });
        var hinted = false;
        final bytes = await ChatFileAccess.readCachedOnly(pendingDoc.fileUrl,
            permit: () => state != 'stale',
            onPendingRevalidation: () => hinted = true);
        expect(bytes, isNull, reason: state);
        expect(hinted, isFalse, reason: state);
        if (state == 'denied') await denial.delete();
      }
    });
    expect(requests, 0);
    final openedBytes = Completer<List<int>>();
    final actualDocumentRead = Completer<void>();
    await mount(document, read: (item) async {
      final bytes = await ChatFileAccess.readCachedOnly(item.fileUrl,
          permit: () => service.canReadCached);
      actualDocumentRead.complete();
      return bytes;
    }, open: (path) async {
      openedBytes.complete(File(path).readAsBytes());
      return true;
    });
    expect(find.byType(InteractiveViewer), findsNothing);
    expect(find.byType(Image), findsNothing);
    for (var i = 0; i < 100 && !actualDocumentRead.isCompleted; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(actualDocumentRead.isCompleted, isTrue);
    await tester.pump();
    final button = tester.widget<AppFileCard>(find.byType(AppFileCard));
    final bytesOnOpen = await tester.runAsync(() {
      button.onTap!();
      return openedBytes.future.timeout(const Duration(seconds: 5));
    });
    await tester.pump();
    expect(bytesOnOpen, [7, 8, 9]);
    // Exercise a serialized nested forward through the real SQLite cache and
    // the same session-scoped on-disk file/receipt used by the viewer.
    if (Platform.isWindows) {
      open.overrideFor(OperatingSystem.windows, () => DynamicLibrary.open('winsqlite3.dll'));
    }
    sqfliteFfiInit();
    final nested = ForwardPayload(fromChatId: 'chat', items: [ForwardItem(
      messageId: 'source', authorId: 'author', authorName: 'Студент',
      at: DateTime.utc(2026), text: 'Студент', files: [ForwardFileRef(
        id: document.id, url: document.fileUrl, name: document.fileName,
        type: document.fileType, size: document.fileSize)])]);
    final outer = ForwardPayload(fromChatId: 'chat', items: [ForwardItem(
      messageId: 'nested', authorId: 'author', authorName: 'Автор',
      at: DateTime.utc(2026), text: nested.encodeForText(), files: const [])]);
    final forwarded = Message(id: 'forward-message', chatId: 'chat', authorId: 'author',
      authorLogin: 'author', authorName: 'Автор', text: outer.encodeForText(),
      at: DateTime.utc(2026), attachments: [document]);
    final original = Message(id: 'source', chatId: 'chat', authorId: 'author',
      authorLogin: 'author', authorName: 'Подтверждённый автор', authorNameVerified: true,
      text: 'Студент', at: DateTime.utc(2025));
    final structured = Message.fromJson({'id': 'structured', 'chat_id': 'chat',
      'author_id': 'author', 'author_name': '', 'author_login': '',
      'created_at': DateTime.utc(2026, 1, 2).toIso8601String(), 'msg_type': 'forward',
      'content': {'from_chat_id': 'chat', 'items': [{'id': 'nested',
        'author_id': 'author', 'author_name': 'Автор', 'created_at': DateTime.utc(2026).toIso8601String(),
        'text': 'Студент', 'attachments': [{'id': document.id, 'url': document.fileUrl,
          'name': document.fileName, 'mime': document.fileType, 'size': document.fileSize}]}]},
      'attachments': [document.toJson()]});
    final snapshot = await tester.runAsync(() async {
      var db = await openProjectChatServerDatabase('${dir.path}/chat.db', factory: databaseFactoryFfi);
      final now = DateTime.now().toUtc();
      final binding = OfflineSessionBinding(issuer: 'https://example.test/auth/v1',
        userId: uid, sessionId: sid, notBefore: now.subtract(const Duration(hours: 1)),
        expiresAt: now.add(const Duration(hours: 1)));
      ProjectChatServerCache cache() => ProjectChatServerCache(db: db, scope: scope,
        currentBinding: () => binding,
        project: 'https://example.test');
      var store = cache();
      final ticket = (await store.begin('chat'))!;
      expect(await store.saveServerPage(ticket, [original, forwarded, structured], hasMore: false), isTrue);
      await db.close();
      db = await openProjectChatServerDatabase('${dir.path}/chat.db', factory: databaseFactoryFfi);
      store = cache();
      final result = await store.read('chat', caps);
      return (result, store, db);
    });
    expect(snapshot, isNotNull);
    final structuredReopened = snapshot!.$1!.firstWhere((m) => m.id == 'structured');
    expect(structuredReopened.forward!.items.single.text, 'Студент');
    expect(structuredReopened.authorNameVerified, isFalse);
    var forwardedOpened = false;
    final forwardedRead = Completer<void>();
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: CachedChatMessageBubble(
      message: snapshot.$1!.firstWhere((m) => m.id == 'forward-message'), service: service, showAuthor: false,
      authorResolver: ScopedForwardAuthorResolver(store: snapshot.$2, capabilities: caps),
      debugForwardAttachmentBuilder: (file) => CachedChatAttachment(file: file, service: service,
        debugRead: (file) async {
          final bytes = await ChatFileAccess.readCachedOnly(file.fileUrl, permit: () => service.canReadCached);
          if (!forwardedRead.isCompleted) forwardedRead.complete();
          return bytes;
        },
        debugOpen: (path) async {
          forwardedOpened = true;
          expect(await File(path).readAsBytes(), [7, 8, 9]);
          return true;
        })))));
    for (var i = 0; i < 100 && !forwardedRead.isCompleted; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(forwardedRead.isCompleted, isTrue);
    for (var i = 0; i < 100 && find.textContaining('Подтверждённый автор: Студент').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(find.textContaining('Подтверждённый автор: Студент'), findsOneWidget);
    await tester.pump();
    await tester.runAsync(() async {
      tester.widget<AppFileCard>(find.byType(AppFileCard)).onTap!();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await tester.pump();
    expect(forwardedOpened, isTrue);
    expect(requests, 0);
    var forbiddenOpens = 0;
    Future<void> showUnverified(List<ChatFile> files) async {
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: CachedChatMessageBubble(
        message: forwarded.copyWith(attachments: files), service: service, showAuthor: false,
        debugForwardAttachmentBuilder: (file) => CachedChatAttachment(file: file, service: service,
          debugOpen: (_) async { forbiddenOpens++; return true; })))));
      await tester.pump();
    }
    await showUnverified([document.copyWith(deletionVerified: false)]);
    expect(find.byType(AppFileCard), findsNothing);
    await showUnverified([document, document.copyWith(fileUrl:
        'https://studentsplatform.storage.yandexcloud.net/chats/test/different.pdf')]);
    expect(find.byType(AppFileCard), findsNothing);
    expect(forbiddenOpens, 0);
    expect(requests, 0);
    await tester.runAsync(() => snapshot.$3.close());
    await mount(document, open: (_) async => false);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
    await tester.pump();
    await tester.runAsync(() async {
      tester.widget<AppFileCard>(find.byType(AppFileCard)).onTap!();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await tester.pump();
    expect(find.text('Не удалось открыть сохранённый файл.'), findsOneWidget);
    ScaffoldMessenger.of(tester.element(find.byType(AppFileCard))).clearSnackBars();
    await tester.pumpAndSettle();
    final openEntered = Completer<void>();
    final openResult = Completer<bool>();
    await tester.pumpWidget(const SizedBox.shrink());
    await mount(document, open: (_) async {
      openEntered.complete();
      return openResult.future;
    });
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
    await tester.pump();
    await tester.runAsync(() async {
      tester.widget<AppFileCard>(find.byType(AppFileCard)).onTap!();
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pump();
    expect(openEntered.isCompleted, isTrue);
    caps.block();
    openResult.complete(false);
    await tester.pump();
    expect(find.text('Не удалось открыть сохранённый файл.'), findsNothing);
    await service.dispose();
    caps.grant(SessionCapabilityMode.cacheOnly, caps.beginAuthorization(scope.capture()!)!);
    service = DmChatService.cachedOnly(peerId: 'peer', initialChatId: 'chat', capabilities: caps,
      cacheReader: (_, __) async => throw StateError('not used'));
    await mount(second, actualRead: true);
    for (var i = 0; i < 100 && find.byType(Image).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    final diskImage = tester.widget<Image>(find.byType(Image).first).image as MemoryImage;
    expect(diskImage.bytes, png);
    final revokedRead = Completer<void>();
    await mount(first, beforeRead: () => revokedRead.future);
    await mount(makeFile('first.png', 'image/png', deleted: true));
    revokedRead.complete();
    await tester.pump();
    expect(find.byType(Image), findsNothing);
    await mount(second);
    await waitForThumbnail();
    await tester.tap(thumbnail);
    await tester.pumpAndSettle();
    expect(find.byType(InteractiveViewer), findsOneWidget);
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    expect(navigator.canPop(), isTrue);
    caps.block();
    await tester.pump();
    await tester.pump();
    expect(find.byType(Image), findsNothing);
    expect(find.byType(InteractiveViewer), findsNothing);
    expect(navigator.canPop(), isFalse);
    expect(requests, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    await service.dispose();
    caps.dispose();
    scope.dispose();
    await tester.runAsync(() async {
      await events.close();
    });
    // Supabase is process-scoped in this standalone test. Its desktop app-links
    // mock does not finish dispose; the flutter test worker owns its lifetime.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(pathChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('com.llfbandit.app_links/events'), null);
    await tester.runAsync(() async {
      if (await dir.exists()) {
        final root = await Directory.systemTemp.resolveSymbolicLinks();
        final resolved = await dir.resolveSymbolicLinks();
        if (!p.isWithin(root, resolved) || !p.basename(resolved).startsWith('cached-widget-')) {
          throw StateError('Unsafe test cleanup target');
        }
        await dir.delete(recursive: true);
      }
    });
  });
}
