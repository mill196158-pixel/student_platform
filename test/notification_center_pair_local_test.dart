import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:student_platform/src/core/auth_session_scope_host.dart';
import 'package:student_platform/src/services/push/app_notifications_api.dart';
import 'package:student_platform/src/ui/notifications/notification_center_sheet.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

const _origin = 'http://127.0.0.1:55321';

class _Sockets extends HttpOverrides {}

// Each Flutter process uses a separate login, HTTP transport and navigator.
// Rendezvous before the two writes so neither client can win by refreshing
// its UI before the other begins. The HTTP responses are not mocked.
class _Pair {
  _Pair(this.dir, this.primary);
  final String dir;
  final bool primary;
  String get role => primary ? 'primary' : 'secondary';
  String get other => primary ? 'secondary' : 'primary';
  File _file(String name) => File('$dir/$name');

  void signal(String name, [String value = 'ok']) {
    final temp = _file('$name.pending');
    temp.writeAsStringSync(value, flush: true);
    temp.renameSync(_file(name).path);
  }

  Future<String> wait(String name) async {
    final end = DateTime.now().add(const Duration(seconds: 35));
    while (!_file(name).existsSync()) {
      if (_file('failed-$other').existsSync() || DateTime.now().isAfter(end)) {
        throw StateError('$role interrupted while waiting for $name');
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    return _file(name).readAsStringSync();
  }

  Future<void> meet(String phase, [String value = 'ok']) async {
    signal('$role-$phase', value);
    expect(await wait('$other-$phase'), value);
  }
}

class _Local extends http.BaseClient {
  _Local(this.port, this.pair);
  final int port;
  final _Pair pair;
  final transport =
      IOClient(_Sockets().createHttpClient(null)..findProxy = (_) => 'DIRECT');
  bool offline = false, failHide = false;
  int all = 0, single = 0;
  Completer<void>? holdCursor;
  final cursorStarted = Completer<String>();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.origin != _origin) throw StateError('Local traffic only');
    if (offline) throw const SocketException('Second client disconnected');
    request.followRedirects = false;
    const rest = '/rest/v1';
    if (!request.url.path.startsWith('$rest/')) return transport.send(request);
    final uri = request.url
        .replace(port: port, path: request.url.path.substring(rest.length));
    final copy = http.Request(request.method, uri)
      ..followRedirects = false
      ..headers.addAll(request.headers)
      ..bodyBytes = await request.finalize().toBytes();
    switch (uri.pathSegments.last) {
      case 'mark_chat_read':
        final hold = holdCursor;
        if (hold != null) {
          holdCursor = null;
          cursorStarted
              .complete(jsonDecode(copy.body)['p_message_id'] as String);
          await hold.future;
        }
      case 'mark_all_notifications_read':
        all++;
        if (all == 1) await pair.meet('bulk-rpc');
      case 'mark_notification_read':
        final target = jsonDecode(copy.body)['p_notification_id'] as String;
        if (synchronizeSingle) {
          single++;
          await pair.meet('same-row', target);
        }
      case 'hide_notification_for_me':
        if (failHide) throw const SocketException('Connection lost hiding');
    }
    return transport.send(copy);
  }

  bool synchronizeSingle = false;
  @override
  void close() => transport.close();
}

void main() => runPair(primary: true);

void runPair({required bool primary}) {
  final raw = Platform.environment['STUDENT_CENTER_PAIR'];
  if (raw != null) {
    LiveTestWidgetsFlutterBinding().framePolicy =
        LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  }
  testWidgets(
      'notification center on ${primary ? "primary" : "secondary"} client',
      (tester) async {
    final data = jsonDecode(raw!) as Map;
    final schema = data['schema'] as String;
    expect(schema, matches(RegExp(r'^e2e_center_[0-9a-f]{12}$')));
    final pair = _Pair(data['signals'] as String, primary);
    final port = data['restPort'] as int;
    final chat = data['chat'] as String;
    final students = data['accounts'] as List;
    final owner = students.first['id'] as String;
    final http = _Local(port, pair);
    final senderHttp = _Local(port, pair);
    final rest = PostgrestClientOptions(schema: schema);
    final anon = data['anon'] as String;
    final old = Completer<void>();
    final role = pair.role;
    pair.signal(role, pid.toString());
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('com.llfbandit.app_links/events'),
            (_) async => null);
    await initializeDateFormatting('ru_RU');
    await Supabase.initialize(
        url: _origin,
        publishableKey: anon,
        postgrestOptions: rest,
        httpClient: http,
        authOptions: const FlutterAuthClientOptions(
            autoRefreshToken: false,
            detectSessionInUri: false,
            localStorage: EmptyLocalStorage()));
    final client = Supabase.instance.client;
    final sender = primary
        ? SupabaseClient(_origin, anon,
            postgrestOptions: rest,
            httpClient: senderHttp,
            authOptions: const AuthClientOptions(autoRefreshToken: false))
        : null;
    Future<void>? stale;
    try {
      for (final (sdk, student) in [
        (client, students.first),
        if (sender != null) (sender, students.last)
      ]) {
        final response = await sdk.auth.signInWithPassword(
            email: student['email'], password: student['password']);
        expect(response.user?.id, student['id']);
      }
      final api = AppNotificationsApi(client: client);
      await tester.binding.setSurfaceSize(const Size(390, 844));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(AuthSessionScopeHost(
          child: MaterialApp(
              home: Scaffold(
                  body: Builder(
                      builder: (context) => TextButton(
                          onPressed: () => showNotificationCenterSheet(context),
                          child: const Text('Inbox')))))));
      await AuthSessionScopeHost.maybeRead(tester.element(find.text('Inbox')))!
          .ready;
      final all = find.widgetWithText(TextButton, 'Прочитать все');
      Finder label(String name) => find.byWidgetPredicate(
          (w) => w is Semantics && w.properties.label == name);

      Future<void> until(bool Function() condition, String what) async {
        final end = DateTime.now().add(const Duration(seconds: 7));
        while (!condition() && DateTime.now().isBefore(end)) {
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(condition(), isTrue, reason: '$role: $what');
      }

      Future<void> checkSheet(int latest, int count) async {
        final expected = label('Непрочитанных: $count');
        final dot = label('Есть непрочитанные');
        await until(
            () =>
                find.text('pair-$latest').evaluate().isNotEmpty &&
                all.evaluate().isNotEmpty &&
                tester.widget<TextButton>(all).enabled == (count > 0) &&
                (count == 0
                    ? dot.evaluate().isEmpty
                    : expected.evaluate().isNotEmpty),
            'expected row #$latest and $count unread');
        await tester.pump(const Duration(milliseconds: 350));
        expect(dot, count == 0 ? findsNothing : findsOneWidget);
        expect(find.textContaining(RegExp(r'^-\d+$')), findsNothing);
      }

      Future<void> open(int latest, int count) async {
        await tester.tap(find.text('Inbox'));
        await checkSheet(latest, count);
      }

      Future<void> close() async {
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(find.byType(BottomSheet), findsNothing);
      }

      Future<String> send(int n) async {
        if (sender != null) {
          final id = await sender.rpc('send_message_in_chat_with_files',
              params: {'p_chat_id': chat, 'p_text': 'pair-$n'}) as String;
          pair.signal('message-$n', id);
          return id;
        }
        return pair.wait('message-$n');
      }

      Future<void> confirm(String lastId, Set<String> unread) async {
        final cursor = await client
            .from('chat_reads')
            .select('last_read_message_id,last_read_at')
            .eq('chat_id', chat)
            .eq('user_id', owner)
            .single();
        final message = await client
            .from('messages')
            .select('created_at')
            .eq('chat_id', chat)
            .eq('id', lastId)
            .single();
        expect(cursor['last_read_message_id'], lastId);
        expect(cursor['last_read_at'], message['created_at']);
        final rows = await api.listMine();
        expect(
            rows.where((r) => r.isUnread).map((r) => r.body).toSet(), unread);
        expect(await api.unreadCount(), unread.length);
        final read =
            await api.readDeliveredIds(owner, rows.map((r) => r.id).toSet());
        expect(read, rows.where((r) => !r.isUnread).map((r) => r.id).toSet());
        if (sender != null) {
          expect(await sender.from('chat_reads').select('user_id'), isEmpty);
          expect(await sender.from('app_notifications').select('id'), isEmpty);
          expect(await AppNotificationsApi(client: sender).unreadCount(), 0);
        }
      }

      await pair.meet('logged-in');
      final first = await send(1);
      if (primary) {
        http.holdCursor = old;
        stale = api.markLatestChatRead(chat, isCurrent: () => true);
        expect(
            await http.cursorStarted.future.timeout(const Duration(seconds: 8)),
            first);
      }
      final second = await send(2);
      if (primary) {
        await open(2, 2);
        for (final state in [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
        pair.signal('background');
        await pair.wait('offline');
      } else {
        await pair.wait('background');
        final timeline = await client
            .from('messages')
            .select('id,body')
            .eq('chat_id', chat)
            .order('created_at', ascending: true);
        expect(timeline.map((r) => r['body']), ['pair-1', 'pair-2']);
        await api.markLatestChatRead(chat, isCurrent: () => true);
        await confirm(second, {});
        http.offline = true;
        await expectLater(api.unreadCount(), throwsA(isA<Exception>()));
        pair.signal('offline');
      }
      final third = await send(3);
      if (primary) {
        for (final state in [
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
        await checkSheet(3, 1);
        await confirm(second, {'pair-3'});
        await close();
        pair.signal('synchronized');
      } else {
        await pair.wait('synchronized');
        http.offline = false;
        await confirm(second, {'pair-3'});
      }
      debugPrint(
          'PASS 011 $role: #1/#2 read on secondary, only #3 unread after sync');
      await pair.meet('both-confirmed-third');

      if (primary) {
        await api.markLatestChatRead(chat, isCurrent: () => true);
        await confirm(third, {});
        old.complete();
        await stale;
        pair.signal('delayed-cursor');
      } else {
        await pair.wait('delayed-cursor');
      }
      await confirm(third, {});
      await open(3, 0);
      await close();
      debugPrint(
          'PASS 012 $role: delayed #1 after #3, ID and time remain at #3, unread 0');

      await pair.meet('checked-cursor');
      await send(4);
      await open(4, 1);
      await pair.meet('bulk-ready');
      await tester.tap(all);
      await tester.tap(all);
      await until(() => http.all > 0, 'mark all requested');
      await checkSheet(4, 0);
      expect(http.all, 1);
      await confirm(third, {});
      await pair.meet('bulk-confirmed');
      debugPrint(
          'PASS 013 $role: double tap sent one write per client, both show zero');

      await send(5);
      await close();
      await open(5, 1);
      await confirm(third, {'pair-5'});
      debugPrint(
          'PASS 014 $role: sent #5 after both confirmations, one unread on reopen');

      await close();
      await pair.meet('read-latest');
      await send(6);
      await open(6, 2);
      http.synchronizeSingle = true;
      await pair.meet('both-visible');
      await tester.tap(find.text('pair-6'));
      await until(() => find.byType(BottomSheet).evaluate().isEmpty,
          'both clients opened #6');
      expect(http.single, 1);
      await pair.meet('both-read');
      await open(6, 1);
      await confirm(third, {'pair-5'});
      await tester.tap(find.text('История (6)'));
      await until(() => find.text('pair-5').evaluate().isNotEmpty,
          '#5 remains in the same thread');
      debugPrint(
          'PASS 020 $role: concurrent read of #6, #5 still unread on both clients');
      if (primary) {
        http.failHide = true;
        await tester.longPress(find.text('pair-6'));
        await until(
            () => find
                .text('Не удалось скрыть уведомление')
                .evaluate()
                .isNotEmpty,
            'offline hide must report failure without dropping the row');
        await checkSheet(6, 1);
        await confirm(third, {'pair-5'});
        debugPrint(
            'PASS offline hide retains the row and reports the failed write');
      }
      expect(tester.takeException(), isNull);
    } catch (_) {
      pair.signal('failed-$role');
      rethrow;
    } finally {
      http.offline = false;
      if (tester.binding.lifecycleState == AppLifecycleState.paused) {
        for (final state in [
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
      }
      if (!old.isCompleted) old.complete();
      await stale?.catchError((Object _) {});
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.binding.setSurfaceSize(null);
      await sender?.dispose();
      await Supabase.instance.dispose();
      senderHttp.close();
      http.close();
    }
  }, skip: raw == null, timeout: const Timeout(Duration(minutes: 3)));
}
