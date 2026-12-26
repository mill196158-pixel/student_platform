import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqlite3/open.dart';
import 'package:student_platform/main.dart' as app;
import 'package:student_platform/src/services/chat_file_access.dart';
import 'package:student_platform/src/ui/chats/core/project_chat_server_cache.dart';
import 'package:student_platform/src/ui/learning/widgets/authorized_file_image.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/in_memory_realtime_socket.dart';
import 'support/scoped_draft_test_session.dart';

class _HealthTransport extends http.BaseClient {
  _HealthTransport(this.inner);
  final http.Client inner;
  bool brokenBody = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (brokenBody && request.url.path.endsWith('/auth/v1/health')) {
      return http.StreamedResponse(
          Stream<List<int>>.error(
              const SocketException('response interrupted')),
          503,
          request: request);
    }
    return inner.send(request);
  }
}

class _Databases implements DatabaseFactory {
  final opened = <Database>[];
  @override
  Future<Database> openDatabase(String path,
      {OpenDatabaseOptions? options}) async {
    final db = await databaseFactoryFfi.openDatabase(path, options: options);
    opened.add(db);
    return db;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets(
      'ordinary mobile startup keeps a visible photo while offline, then honours a denial even with broken health status',
      (tester) async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows, () => DynamicLibrary.open('winsqlite3.dll'));
    }
    sqfliteFfiInit();
    final databases = _Databases();
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final dir = (await tester
        .runAsync(() => Directory.systemTemp.createTemp('chat-mobile-')))!;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    const links = MethodChannel('com.llfbandit.app_links/events');
    messenger.setMockMethodCallHandler(paths, (_) async => dir.path);
    messenger.setMockMethodCallHandler(links, (_) async => null);
    SharedPreferences.setMockInitialValues({});
    const url =
        'https://studentsplatform.storage.yandexcloud.net/chats/qa/field.png';
    var mode = 'allow';
    var checks = 0, probes = 0;
    final reach = Completer<void>();
    final transport = _HealthTransport(MockClient((request) async {
      http.Response json(Object body, int code) =>
          http.Response(jsonEncode(body), code,
              request: request, headers: {'content-type': 'application/json'});
      if (request.url.path.endsWith('/auth/v1/health')) {
        expect(request.url.query, isEmpty);
        probes++;
        if (mode == 'stalled') await reach.future;
        if (mode == 'offline') throw const SocketException('offline');
        return json({}, mode == 'deny' ? 503 : 200);
      }
      if (request.url.path.endsWith('/chat-file-access')) {
        checks++;
        return mode == 'deny'
            ? json({'error': 'file_unavailable', 'reason': 'access_denied_v1'},
                403)
            : json({'url': url, 'accessPolicyVersion': 1, 'cacheable': false},
                200);
      }
      return json([], 200);
    }));
    try {
      await tester.runAsync(() async {
        await app.debugInitializeOrdinaryApp(
            client: transport,
            databasePath: dir.path,
            databaseFactory: databases,
            realtimeOptions: RealtimeClientOptions(
                transport: (_, __) => InMemoryRealtimeSocket()));
        expect(app.debugOrdinaryOfflineEnabled, isTrue);
        await signInForScopedDraft(Supabase.instance.client);
        final data = await File('assets/icons/launcher_icon.png').readAsBytes();
        ChatFileAccess.debugHttpClientFactory =
            () => MockClient((request) async {
                  expect(request.url.toString(), url);
                  return http.Response.bytes(data, 200, request: request);
                });
        expect(await ChatFileAccess.readBytes(url), data);
        expect(checks, 1);
        ChatFileAccess.debugResetProcessMemory();
      });
      final initialProbes = probes;
      mode = 'stalled';
      await tester.pumpWidget(const MaterialApp(
          home: Scaffold(
              body:
                  AuthorizedFileImage(imageUrl: url, width: 90, height: 90))));
      final image =
          find.byWidgetPredicate((w) => w is RawImage && w.image != null);
      for (var i = 0;
          i < 160 && (image.evaluate().isEmpty || probes == initialProbes);
          i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
      expect(image, findsOneWidget);
      expect(probes, greaterThan(initialProbes));
      expect(checks, 1);
      mode = 'offline';
      reach.complete();
      await tester.runAsync(() async {
        await expectLater(
            ChatFileAccess.resolve(url), throwsA(isA<SocketException>()));
        expect(await ChatFileAccess.cachedPathForOpen(url, permit: () => true),
            isNotNull);
      });
      await tester.pump();
      expect(image, findsOneWidget);
      expect(checks, 1);
      mode = 'deny';
      transport.brokenBody = true;
      await tester.runAsync(() async {
        await expectLater(
            ChatFileAccess.resolve(url), throwsA(isA<FunctionException>()));
        expect(await ChatFileAccess.cachedPathForOpen(url, permit: () => true),
            isNull);
      });
      await tester.pump();
      expect(checks, 2);
      expect(image, findsNothing);
    } finally {
      if (!reach.isCompleted) reach.complete();
      await tester.pumpWidget(const SizedBox.shrink());
      ChatFileAccess.debugHttpClientFactory = null;
      debugDefaultTargetPlatformOverride = null;
      await tester.runAsync(() async {
        final cache = ProjectChatServerCache.qaInstance;
        cache?.scope.dispose();
        if (cache != null) await closeProjectChatServerDatabase(cache.db);
        for (final db in databases.opened) {
          if (db.isOpen) await db.close();
        }
        await Supabase.instance.dispose();
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      messenger.setMockMethodCallHandler(paths, null);
      messenger.setMockMethodCallHandler(links, null);
    }
  });
}
