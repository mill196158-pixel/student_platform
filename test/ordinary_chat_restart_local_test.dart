import 'dart:async';
import 'dart:convert';
import 'dart:ffi' hide Size;
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:student_platform/src/ui/learning/state/team_cubit.dart';
import 'package:student_platform/src/ui/learning/models/message.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_windows/shared_preferences_windows.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:path_provider_windows/path_provider_windows.dart';
import 'package:student_platform/src/ui/learning/account_draft_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqlite3/open.dart';
import 'package:student_platform/src/core/app_connection_status.dart';
import 'package:student_platform/src/core/auth_session_scope.dart';
import 'package:student_platform/src/core/auth_session_scope_host.dart';
import 'package:student_platform/src/core/offline_policy_grant.dart';
import 'package:student_platform/src/core/session_capabilities.dart';
import 'package:student_platform/src/themes/themes.dart';
import 'package:student_platform/src/ui/chats/core/cached_chat_composer.dart';
import 'package:student_platform/src/ui/chats/core/project_chat_server_cache.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/composer/chat_composer_gate.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/composer/chat_composer_bar.dart';
import 'package:student_platform/src/ui/chats/my_chats_screen.dart';
import 'package:student_platform/src/ui/info/info_screen.dart';
import 'package:student_platform/src/ui/navigation/cached_team_chat_directory.dart';
import 'package:student_platform/src/ui/learning/team_details_screen.dart';
import 'package:student_platform/src/ui/learning/tabs/chat_tab.dart';
import 'package:student_platform/src/ui/learning/models/team.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'support/in_memory_realtime_socket.dart';

class _DraftDirectory extends PathProviderWindows {
  _DraftDirectory(this.folder);
  final String folder;
  @override
  Future<String?> getApplicationSupportPath() async => folder;
}

// Use real, isolated Windows preferences except for the specific pre-send
// receipt write. A normal draft must already exist on disk in each case.
class _InterruptibleDraftPreferences extends SharedPreferencesWindows {
  String? fault;
  int intercepted = 0;
  final release = Completer<void>();

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (fault != null && key.startsWith('flutter.account_draft_v1_') &&
        value is String && value.contains('"pendingTextClientId"')) {
      intercepted++;
      switch (fault) {
        case 'false':
          return false;
        case 'exception':
          throw const FileSystemException('QA preferences write denied');
        case 'timeout':
          await release.future;
      }
    }
    return super.setValue(valueType, key, value);
  }
}

class _Sockets extends HttpOverrides {}

class _Loopback extends http.BaseClient {
  _Loopback(this.offline);
  bool offline;
  final http.Client inner =
      IOClient(_Sockets().createHttpClient(null)..findProxy = (_) => 'DIRECT');
  final requests = <String>[];
  final chatPageBodies = <Map<String, dynamic>>[];
  Completer<void>? chatPageGate;
  Future<http.StreamedResponse> Function(http.Request)? interceptSend;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.origin != 'http://127.0.0.1:55321')
      throw StateError('Only local Supabase is allowed');
    requests.add(request.url.path);
    if (offline) throw const SocketException('Offline phase');
    if (interceptSend != null && request.url.path == '/rest/v1/rpc/send_chat_message') {
      return interceptSend!(request as http.Request);
    }
    if (request.url.path == '/rest/v1/rpc/get_chat_messages_page' &&
        chatPageGate != null) {
      chatPageBodies.add(
          jsonDecode((request as http.Request).body) as Map<String, dynamic>);
      await chatPageGate!.future;
    }
    return inner.send(request);
  }

  @override
  void close() => inner.close();
}

void main() {
  final storage = Platform.environment['STUDENT_RESTART_STORAGE'];
  final offline = Platform.environment['STUDENT_RESTART_PHASE'] == 'offline';
  final clean = Platform.environment['STUDENT_RESTART_PHASE'] == 'clean-device';
  final onlineRestart =
      Platform.environment['STUDENT_RESTART_PHASE'] == 'online-restart';
  final enableOnlineRestart =
      Platform.environment['STUDENT_ONLINE_RESTART_PROBE'] == '1';
  if (storage != null) {
    LiveTestWidgetsFlutterBinding().framePolicy =
        LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  }
  testWidgets(
      'materials and chat on a new process using existing SQLite history',
      (tester) async {
    final cfg = jsonDecode(
        File(Platform.environment['STUDENT_MATERIALS_LOCAL_CONFIG']!)
            .readAsStringSync()) as Map;
    final ids = jsonDecode(
        File(Platform.environment['STUDENT_MATERIALS_LOCAL_MANIFEST']!)
            .readAsStringSync()) as Map;
    final sessionFile = File('$storage/session.json');
    if (clean) {
      expect(sessionFile.existsSync(), isFalse);
      expect(File('$storage/history.db').existsSync(), isFalse);
    }
    final transport = _Loopback(offline);
    if (ids['interrupted'] == true) {
      SharedPreferencesStorePlatform.instance = _InterruptibleDraftPreferences()
        ..pathProvider = _DraftDirectory(storage!);
    } else if (ids['drafts'] == true || enableOnlineRestart) {
      SharedPreferencesStorePlatform.instance = SharedPreferencesWindows()
        ..pathProvider = _DraftDirectory(storage!);
    } else {
      SharedPreferences.setMockInitialValues({});
    }
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final channel in [
      'com.llfbandit.app_links/events',
      'keyboard_image_channel'
    ]) {
      messenger.setMockMethodCallHandler(
          MethodChannel(channel), (_) async => null);
    }
    await initializeDateFormatting('ru');
    if (Platform.isWindows)
      open.overrideFor(
          OperatingSystem.windows, () => DynamicLibrary.open('winsqlite3.dll'));
    sqfliteFfiInit();
    await tester.runAsync(() => Supabase.initialize(
        url: 'http://127.0.0.1:55321',
        publishableKey: cfg['anonKey'] as String,
        httpClient: transport,
        realtimeClientOptions: ids['events'] == true && !offline
            ? const RealtimeClientOptions()
            : RealtimeClientOptions(
                transport: (_, __) => InMemoryRealtimeSocket()),
        authOptions: const FlutterAuthClientOptions(
            autoRefreshToken: false, detectSessionInUri: false)));
    final auth = Supabase.instance.client.auth;
    if (offline || onlineRestart || (ids['interrupted'] == true && sessionFile.existsSync())) {
      await tester
          .runAsync(() => auth.recoverSession(sessionFile.readAsStringSync()));
    } else {
      await tester.runAsync(() => auth.signInWithPassword(
          email: cfg['email'] as String, password: cfg['password'] as String));
      sessionFile.writeAsStringSync(jsonEncode(auth.currentSession!.toJson()),
          flush: true);
    }
    expect(auth.currentUser!.id, cfg['recipientId']);
    final scope = AuthSessionScope(
        currentSession: () => auth.currentSession,
        authEvents: auth.onAuthStateChange);
    await tester
        .runAsync(() => scope.ready.timeout(const Duration(seconds: 6)));
    final jwt = auth.currentSession!.accessToken;
    final claims = jsonDecode(utf8.decode(
        base64Url.decode(base64Url.normalize(jwt.split('.')[1])))) as Map;
    final issuer = claims['iss'] as String;
    final binding =
        OfflineSessionBinding.fromSession(auth.currentSession!, issuer);
    expect(binding, isNotNull);
    final db = (await tester.runAsync(() => openProjectChatServerDatabase(
        '$storage/history.db',
        factory: databaseFactoryFfi)))!;
    final store = ProjectChatServerCache(
        db: db,
        scope: scope,
        currentBinding: () => binding,
        project: 'http://127.0.0.1:55321');
    ProjectChatServerCache.qaInstance = store;
    final caps = SessionCapabilities(scope);
    expect(
        caps.grant(
            offline
                ? SessionCapabilityMode.cacheOnly
                : SessionCapabilityMode.online,
            caps.beginAuthorization(scope.capture()!)!),
        isTrue);
    final start = Stopwatch()..start();
    final Future<bool> Function() reachability = () async => !transport.offline;
    Future<void> mount(Widget home) => tester.pumpWidget(AuthSessionScopeHost(
        createScope: () => scope,
        child: AppConnectionStatusHost(
            probe: enableOnlineRestart ? reachability : null,
            child: MaterialApp(key: ObjectKey(home),
                theme: AppTheme.light().data, home: home))));
    Future<void> wait(Finder finder) async {
      for (var t = 0; t < 180 && finder.evaluate().isEmpty; t++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 35)));
        await tester.pump(const Duration(milliseconds: 35));
      }
      expect(finder, findsWidgets);
    }

    final subjectTitle = 'QA subject ${(ids['offering'] as String).substring(0, 8)}';
    final primaryHistory = !clean &&
        ids['drafts'] != true && ids['events'] != true && ids['ack'] != true;
    if (offline && primaryHistory) {
      Future<void> openSavedEntry(String label, Widget home) async {
        await mount(home);
        final tile = find.text(subjectTitle).hitTestable();
        await wait(tile);
        await tester.tap(tile);
        final screen = find.byType(TeamDetailsScreen);
        final empty = find.descendant(
            of: screen, matching: find.text('Сообщений пока нет'));
        final saved = find.descendant(
            of: screen,
            matching: find.textContaining(RegExp(r'^Sequence \d+$')))
            .hitTestable();
        for (var frame = 0; frame < 180; frame++) {
          await tester.pump(const Duration(milliseconds: 20));
          expect(empty, findsNothing, reason: '$label: false empty at frame $frame');
          if (saved.evaluate().isNotEmpty) break;
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)));
        }
        expect(saved, findsWidgets);
        expect(tester.widget<TeamDetailsScreen>(screen).team.id, ids['team']);
        await tester.pump(const Duration(milliseconds: 350));
        expect(empty, findsNothing);
        expect(saved, findsWidgets);
        expect(transport.requests, isEmpty);
        print('PASS $label opens saved group history without false empty or HTTP; pid=$pid');
      }

      // Teams is the first chat route entered in the second OS process.
      await openSavedEntry('Teams', CachedTeamChatDirectory(
          store: store, capabilities: caps, subjectsOnly: false));
      await openSavedEntry('Messages',
          MyChatsScreen(cachedStore: store, cachedCapabilities: caps));
    }
    await mount(clean
        ? const SizedBox()
        : offline
            ? InfoScreen(cachedStore: store, cachedCapabilities: caps)
            : const InfoScreen());

    Future<void> openDirect(String role, bool cached) async {
      final team = Team(
          id: ids[role.isEmpty ? 'team' : '${role}Team'] as String,
          name: 'QA $role',
          teacher: '',
          groupCode: '',
          icon: '');
      await tester.pumpWidget(AuthSessionScopeHost(
          createScope: () => scope,
          child: MaterialApp(
              key: ValueKey('$role-$cached'),
              theme: AppTheme.light().data,
              home: TeamDetailsScreen(
                  team: team,
                  cachedStore: cached ? store : null,
                  cachedCapabilities: cached ? caps : null,
                  cachedChatId:
                      cached ? ids[role.isEmpty ? 'chat' : '${role}Chat'] as String : null))));
    }

    if (clean) {
      transport.requests.clear();
      transport.offline = true;
      expect(
          caps.grant(SessionCapabilityMode.cacheOnly,
              caps.beginAuthorization(scope.capture()!)!),
          isTrue);
      await openDirect('cold', true);
      await wait(find.text('Сохранённые сообщения недоступны.'));
      expect(transport.requests, isEmpty);
      transport.offline = false;
      expect(
          caps.grant(SessionCapabilityMode.online,
              caps.beginAuthorization(scope.capture()!)!),
          isTrue);
      // Each online conversation is opened for the first time. SQLite rejects
      // either the cache ticket or the confirmed page, while PostgREST is live.
      for (final (table, role, chat, marker) in [
        ('chat_server_attempt', 'cold', ids['coldChat'], 'Cold history marker'),
        ('chat_server_snapshot', 'other', ids['otherChat'], 'Sibling source ${ids['chat']}'),
      ]) {
        await tester.runAsync(() => db.execute('''
          CREATE TRIGGER qa_refuse_history BEFORE INSERT ON $table
          BEGIN SELECT RAISE(ABORT, 'history write unavailable'); END
        '''));
        try {
          transport.requests.clear();
          await openDirect(role, false);
          await wait(find.text(marker));
          expect(transport.requests, contains('/rest/v1/rpc/get_chat_messages_page'));
          final snapshots = await tester.runAsync(() => db.query(
              'chat_server_snapshot', where: 'chat = ?', whereArgs: [chat]));
          expect(snapshots, isEmpty);
        } finally {
          await tester.runAsync(() => db.execute('DROP TRIGGER qa_refuse_history'));
        }
      }
      print(
          'PASS 026 new independent Windows process, absent database and preferences, original student signed in online before first chat, no history offline, same real server marker after reconnect');
      print('PASS online rows remain visible after real SQLite ticket and snapshot write failures');
      final reachedWrite = Completer<void>(), releaseWrite = Completer<void>();
      store.debugBeforePageCommit = () async {
        if (!reachedWrite.isCompleted) reachedWrite.complete();
        await releaseWrite.future;
        throw StateError('Failed cache commit after identity change');
      };
      try {
        await openDirect('', false);
        await wait(find.byType(ChatTab));
        final cubit = tester.element(find.byType(ChatTab)).read<TeamCubit>();
        for (var i = 0; i < 180 && !reachedWrite.isCompleted; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 35)));
          await tester.pump(const Duration(milliseconds: 35));
        }
        expect(reachedWrite.isCompleted, isTrue);
        await tester.runAsync(() => auth.signInWithPassword(
            email: cfg['peerEmail'] as String, password: cfg['peerPassword'] as String));
        expect(auth.currentUser?.id, cfg['peerId']);
        releaseWrite.complete();
        for (var i = 0; i < 180 && !cubit.isClosed && cubit.state.chatRefreshing; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 35)));
          await tester.pump(const Duration(milliseconds: 35));
        }
        expect(cubit.isClosed || !cubit.state.chatRefreshing, isTrue);
        expect(cubit.state.chat.any((m) => m.id == ids['message']), isFalse);
        expect(find.text('QA subject discussion ${(ids['message'] as String).substring(0, 8)}'), findsNothing);
        print('PASS a failed cache commit finishing after a real account switch cannot publish the former owner\'s server page');
      } finally {
        if (!releaseWrite.isCompleted) releaseWrite.complete();
        store.debugBeforePageCommit = null;
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      ProjectChatServerCache.qaInstance = null;
      await tester.runAsync(() => db.close());
      caps.dispose();
      await Supabase.instance.dispose();
      transport.close();
      return;
    }
    final subject =
        find.text('QA subject ${(ids['offering'] as String).substring(0, 8)}');
    await wait(subject);
    await tester.ensureVisible(subject.first);
    await tester.tap(subject.first);
    final action = find.text(offline ? 'Открыть чат' : 'Чат');
    await wait(action);
    await tester.ensureVisible(action.first);
    await tester.tap(action.first);
    if (onlineRestart) {
      final release = Completer<void>();
      transport.chatPageGate = release;
      final chat = find.byType(TeamDetailsScreen);
      final empty = find.descendant(
          of: chat, matching: find.text('Сообщений пока нет'));
      final saved = find.descendant(
          of: chat,
          matching: find.textContaining(RegExp(r'^Sequence \d+$'))).hitTestable();
      try {
        for (var frame = 0; frame < 180; frame++) {
          await tester.pump(const Duration(milliseconds: 20));
          expect(empty, findsNothing, reason: 'False empty at frame $frame');
          if (saved.evaluate().isNotEmpty && transport.chatPageBodies.isNotEmpty) {
            break;
          }
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)));
        }
        expect(saved, findsWidgets,
            reason: 'Local history must render with the server page still held');
        expect(transport.chatPageBodies, [{
          'p_chat_id': ids['chat'],
          'p_limit': 100,
        }], reason: 'One latest page; no repeated or paginated full history');
      } finally {
        release.complete();
      }
      final cubit = tester.element(find.byType(ChatTab)).read<TeamCubit>();
      for (var frame = 0; frame < 180 && cubit.state.chatRefreshing; frame++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 20));
        expect(empty, findsNothing, reason: 'False empty during reconciliation');
        expect(saved, findsWidgets);
      }
      expect(cubit.state.chatRefreshing, isFalse);
      expect(transport.chatPageBodies, hasLength(1));
      print('PASS cold online process rendered Windows cache before a single latest-page response; pid=$pid');

      final editor = find.descendant(
          of: chat, matching: find.byType(EditableText));
      await wait(editor.hitTestable());
      const existing = 'Existing draft before airplane mode';
      await tester.enterText(editor, existing);
      final userId = auth.currentUser!.id;
      final teamId = ids['team'] as String;
      final drafts = AccountDraftStore();
      Future<Map<String, dynamic>?> readDraft() => drafts.read(
          'http://127.0.0.1:55321', userId, teamId, () => true);
      for (var frame = 0; frame < 180; frame++) {
        await tester.pump(const Duration(milliseconds: 30));
        if ((await tester.runAsync(readDraft))?['text'] == existing) break;
      }
      expect((await tester.runAsync(readDraft))?['text'], existing);
      tester.testTextInput.hide();
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump(const Duration(milliseconds: 400));
      final viewport = find.descendant(of: chat, matching: find.byType(ListView)).last;
      final bounds = tester.getRect(viewport);
      final send = find.descendant(of: chat, matching: find.byTooltip('Отправить'));
      final position = tester.getCenter(send);
      final before = await tester.runAsync(() async => jsonEncode(await readDraft()));
      await tester.enterText(editor, 'An update still waiting for its debounce');
      transport.requests.clear();
      transport.offline = true;
      final connection = AppConnectionStatusHost.maybeRead(tester.element(chat))!;
      await tester.runAsync(connection.refresh);
      await tester.pump();
      expect(find.byTooltip(ChatComposerGate.offlineStatus), findsOneWidget);
      expect(editor.hitTestable(), findsNothing);
      expect(saved, findsWidgets);
      expect(tester.getRect(viewport), bounds);
      expect(tester.getCenter(send), position);
      await tester.tapAt(position);
      // Leaving a chat while offline must not force a local draft write.
      await tester.binding.handlePopRoute();
      for (var frame = 0; frame < 25; frame++) {
        await tester.pump(const Duration(milliseconds: 30));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
      }
      expect(await tester.runAsync(() async => jsonEncode(await readDraft())), before);
      expect(transport.requests.where((path) =>
          path.contains('send') || path.contains('mark_read') ||
          path.contains('reaction') || path.contains('notification')), isEmpty);
      print('PASS in-place airplane mode retained history/composer geometry with draft unchanged and no write RPC');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      ProjectChatServerCache.qaInstance = null;
      await tester.runAsync(() => db.close());
      caps.dispose();
      await Supabase.instance.dispose();
      transport.close();
      return;
    }
    await wait(find.byType(TeamDetailsScreen));
    if (ids['interrupted'] == true) {
      await _interruptedTeamSend(tester, transport, ids, auth.currentUser!.id,
          storage!, Platform.environment['STUDENT_RESTART_PHASE']!, wait, openDirect);
    } else if (ids['drafts'] == true) {
      Future<void> checkDraft(String id, String value) async {
        final screen = find.byType(TeamDetailsScreen);
        final editable =
            find.descendant(of: screen, matching: find.byType(EditableText));
        if (offline) {
          final cachedComposer = find.descendant(
              of: screen, matching: find.byType(CachedChatComposer));
          final preview = find.descendant(
              of: cachedComposer, matching: find.textContaining(value));
          await wait(preview);
          // A read-only preview is painted inside IgnorePointer. Verify its
          // on-screen geometry separately from the intentionally disabled input.
          final bounds = tester.getRect(preview);
          expect(bounds.isEmpty, isFalse);
          expect(tester.getRect(screen).contains(bounds.center), isTrue);
          expect(tester.getRect(cachedComposer).contains(bounds.center), isTrue);
          expect(preview.hitTestable(), findsNothing);
          expect(tester.widget<CachedChatComposer>(cachedComposer).draftText,
              value);
          final gate = tester.widget<ChatComposerGate>(find.descendant(
              of: cachedComposer, matching: find.byType(ChatComposerGate)));
          expect(gate.child, isNull);
          expect(
              gate.status,
              anyOf(ChatComposerGate.offlineStatus,
                  ChatComposerGate.offlineReadOnlyStatus));
          expect(editable, findsNothing);
          final saved = await tester.runAsync(() => AccountDraftStore().read(
              'http://127.0.0.1:55321', auth.currentUser!.id, id, () => true));
          expect(saved?['text'], value);
          return;
        }

        await wait(editable);
        await tester.enterText(editable.first, value);
        for (var n = 0; n < 100; n++) {
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 35)));
          await tester.pump(const Duration(milliseconds: 35));
          final draft = await tester.runAsync(() => AccountDraftStore().read(
              'http://127.0.0.1:55321', auth.currentUser!.id, id, () => true));
          if (draft?['text'] == value) return;
        }
        fail('Draft was not saved through the ordinary composer');
      }

      await checkDraft(ids['team'] as String, 'My primary draft');
      final second = Team(
          id: ids['emptyTeam'] as String,
          name: 'Second group',
          teacher: '',
          groupCode: '',
          icon: '');
      await tester.pumpWidget(AuthSessionScopeHost(
          createScope: () => scope,
          child: MaterialApp(
              key: const ValueKey('second'),
              home: TeamDetailsScreen(
                  team: second,
                  cachedStore: offline ? store : null,
                  cachedCapabilities: offline ? caps : null,
                  cachedChatId: offline ? ids['emptyChat'] as String : null))));
      await checkDraft(ids['emptyTeam'] as String, 'My secondary draft');
      expect(transport.requests.isEmpty, offline);
      if (offline)
        print(
            'PASS 030 two independent group drafts restored from real on-disk Windows preferences without requests');
    } else if (ids['events'] == true) {
      final edited = find.text('Peer revised marker');
      final removed = find.text('Peer to remove marker');
      if (!offline) {
        await wait(removed);
        final peer = SupabaseClient(
            'http://127.0.0.1:55321', cfg['anonKey'] as String,
            httpClient: _Loopback(false),
            authOptions: const AuthClientOptions(autoRefreshToken: false));
        await tester.runAsync(() => peer.auth.signInWithPassword(
            email: cfg['peerEmail'] as String,
            password: cfg['peerPassword'] as String));
        expect(peer.auth.currentUser?.id, cfg['peerId']);
        // A real broadcast subscription receives the replica's committed events.
        await tester
            .runAsync(() => Future<void>.delayed(const Duration(seconds: 2)));
        await tester.runAsync(() => peer.rpc('edit_own_message', params: {
              'p_message_id': ids['eventEdit'],
              'p_text': 'Peer revised marker'
            }));
        await wait(edited);
        expect(find.text('Peer original marker'), findsNothing);
        await tester.runAsync(() => peer
            .from('messages')
            .delete()
            .eq('id', ids['eventDelete'] as String)
            .eq('author_id', cfg['peerId'] as String));
        for (var n = 0; n < 250 && removed.evaluate().isNotEmpty; n++) {
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 32)));
          await tester.pump(const Duration(milliseconds: 32));
        }
        expect(removed, findsNothing);
        await tester.runAsync(peer.dispose);
        print('PASS live peer edit and deletion observed before restarting');
      } else {
        await wait(edited);
        expect(edited, findsOneWidget);
        expect(find.text('Peer original marker'), findsNothing);
        expect(removed, findsNothing);
        expect(transport.requests, isEmpty);
        print(
            'PASS 023 peer revision alone visible from SQLite in a new offline process');
        print(
            'PASS 024 confirmed deletion did not return from cache in a new offline process');
      }
    } else if (ids['ack'] == true) {
      final text = 'Confirmed outgoing ${ids['message']}';
      if (!offline) {
        final entry = find.descendant(
            of: find.byType(TeamDetailsScreen),
            matching: find.byType(EditableText)).hitTestable();
        await wait(entry);
        await tester.enterText(entry.first, text);
        await tester.pump();
        await tester.tap(find.byTooltip('Отправить'));
        final cubit = tester.element(entry.first).read<TeamCubit>();
        for (var n = 0;
            n < 160 &&
                !cubit.state.chat.any((m) =>
                    m.text == text &&
                    !m.isLocal &&
                    m.deliveryStatus == MessageDeliveryStatus.sent);
            n++) {
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 18)));
          await tester.pump(const Duration(milliseconds: 18));
        }
        final sent = cubit.state.chat.singleWhere((m) =>
            m.text == text &&
            !m.isLocal &&
            m.deliveryStatus == MessageDeliveryStatus.sent);
        print('Server-confirmed outgoing displayed in chat pid=$pid');
        if (ids['crash'] == true) {
          File('$storage/confirmed-before-exit')
              .writeAsStringSync(sent.id, flush: true);
          exit(73);
        }
        final rows = await tester.runAsync(() => Supabase.instance.client
            .from('messages')
            .select('id')
            .eq('chat_id', ids['chat'] as String)
            .eq('body', text));
        expect(rows!.single['id'], sent.id);
      } else {
        await wait(find.text(text));
        expect(find.text(text), findsOneWidget);
        expect(transport.requests, isEmpty);
        print(
            'PASS 022 unique server-confirmed own message restored offline pid=$pid');
      }
    } else {
      final sixty = find.text('Sequence 60');
      final scroller = find.descendant(
          of: find.byType(TeamDetailsScreen), matching: find.byType(ListView));
      await wait(scroller);
      for (var step = 0;
          step < 50 && sixty.hitTestable().evaluate().isEmpty;
          step++) {
        await tester.drag(scroller.last, const Offset(0, 250));
        await tester.pump(const Duration(milliseconds: 100));
      }
      await wait(sixty);
      await Scrollable.ensureVisible(tester.element(sixty.first),
          alignment: 0.5);
      await tester.pump(const Duration(milliseconds: 400));
      expect(sixty.hitTestable(), findsOneWidget);
      final position = tester.getCenter(sixty);
      final before = find.text('Sequence 59');
      final after = find.text('Sequence 61');
      expect(before, findsOneWidget);
      expect(after, findsOneWidget);
      expect(tester.getCenter(before).dy, lessThan(position.dy));
      expect(tester.getCenter(after).dy, greaterThan(position.dy));
      if (offline) {
        expect(transport.requests, isEmpty);
        print(
            'PASS 021 new process opened material and restored middle sequence 59, 60, 61 without HTTP in ${start.elapsedMilliseconds} ms; pid=$pid');
      } else {
        expect(transport.requests,
            contains('/rest/v1/rpc/get_chat_messages_page'));
        print(
            'PASS online real materials and 120-message server history, reached 59, 60, 61 in ${start.elapsedMilliseconds} ms; pid=$pid');
        // The minimal local RPC projects only the server-confirmed chat/team
        // IDs. Supply the remaining presentation fields from the QA manifest.
        await tester.runAsync(() async {
          final rows = await Supabase.instance.client.rpc('get_my_chat_summaries') as List;
          final row = rows.singleWhere((r) => r['chat_id'] == ids['chat']);
          expect(row['team_id'], ids['team']);
          expect(row['chat_type'], 'team_main');
          final ticket = await store.begin(ProjectChatServerCache.summaryChatKey);
          expect(await store.saveSummaries(ticket!, [{
            'team': {'id': row['team_id'], 'name': subjectTitle,
              'teacher': '', 'groupCode': '', 'icon': '', 'kind': 'subject'},
            'title': subjectTitle,
            'chatId': row['chat_id'], 'isDm': false,
            'unread': 0, 'pinned': false, 'muted': false,
          }]), isTrue);
        });
      }
      Future<void> back() async {
        await tester.binding.handlePopRoute();
        for (var n = 0; n < 8; n++) {
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 40)));
          await tester.pump(const Duration(milliseconds: 45));
        }
      }

      await back();
      await back();
      final sort = find.text('Текущий семестр');
      await wait(sort);
      await tester.ensureVisible(sort.first);
      await tester.tap(sort.first);
      final sheet = find.byType(BottomSheet);
      await wait(sheet);
      final archived = find.descendant(of: sheet, matching: find.text('1'));
      await wait(archived);
      Future<void> tapVisible(Finder child) async {
        for (var frame = 0; frame < 20; frame++) {
          await tester.ensureVisible(child.first);
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 32)));
          await tester.pump(const Duration(milliseconds: 32));
          if (child.hitTestable().evaluate().isNotEmpty) break;
        }
        expect(child.hitTestable(), findsWidgets);
        await tester.tap(child.hitTestable().first);
      }

      await tapVisible(archived);
      await tapVisible(find.text('Показать предметы'));
      await wait(find.text('1-й семестр'));
      await tester.ensureVisible(subject.first);
      await tester.tap(subject.first);
      await wait(action);
      await tester.ensureVisible(action.first);
      await tester.tap(action.first);
      final sibling = find.text('Sibling source ${ids['chat']}');
      await wait(sibling);
      expect(sixty, findsNothing);
      if (offline)
        print(
            'PASS 027 same subject title in two semesters: both histories restored independently');
      if (!offline) {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(390, 570);
        await tester.binding.setSurfaceSize(const Size(390, 570));
      }
      await openDirect('empty', offline);
      await wait(find.text('Сообщений пока нет'));
      if (!offline) {
        expect(find.text('Написать'), findsNothing);
        expect(tester.getSize(find.byType(Scaffold).last).width, 390);
        final composer = find.byType(EditableText).hitTestable();
        await wait(composer);
        expect(composer.hitTestable(), findsOneWidget);
        await tester.tap(composer);
        await tester.pump();
        expect(tester.widget<EditableText>(composer).focusNode.hasFocus, isTrue);
        print('PASS 025 portrait 390x570 empty state has a single writing entry point');
        await tester.binding.setSurfaceSize(null);
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      }
      if (offline) {
        print(
            'PASS 025 known empty conversation distinguished after process restart');
        await openDirect('cold', true);
        await wait(find.text('Сохранённые сообщения недоступны.'));
        expect(find.text('Сообщений пока нет'), findsNothing);
        expect(transport.requests, isEmpty);
        transport.offline = false;
        expect(
            caps.grant(SessionCapabilityMode.online,
                caps.beginAuthorization(scope.capture()!)!),
            isTrue);
        await openDirect('cold', false);
        await wait(find.text('Cold history marker'));
        print(
            'PASS 026 absent saved conversation on second process; real messages appear with connectivity and online route');
      }
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    ProjectChatServerCache.qaInstance = null;
    await tester.runAsync(() => db.close());
    caps.dispose();

    await Supabase.instance.dispose();
    transport.close();
  }, skip: storage == null);
}

Future<void> _interruptedTeamSend(
  WidgetTester tester,
  _Loopback transport,
  Map ids,
  String owner,
  String storage,
  String phase,
  Future<void> Function(Finder) wait,
  Future<void> Function(String, bool) openDirect,
) async {
  final composer = find.byType(ChatComposerBar);
  final field = find.descendant(of: composer, matching: find.byType(TextField));
  final send = find.byTooltip('Отправить');
  final confirm = find.text('Отправить ещё раз');
  final question = ids['questionId'] as String;
  final answer = ids['answer'] as String;
  final committed = ids['committed'] as String;
  final delayed = ids['delayed'] as String;
  final next = ids['next'] as String;
  final team = ids['team'] as String;
  final secondTeam = ids['coldTeam'] as String;
  TeamCubit cubit() => tester.element(composer).read<TeamCubit>();
  ChatComposerBar editor() => tester.widget<ChatComposerBar>(composer);
  Future<void> until(bool Function() done, String description) async {
    for (var i = 0; i < 180 && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump(const Duration(milliseconds: 25));
    }
    expect(done(), isTrue, reason: description);
  }
  Future<void> tap(Finder target) async {
    await wait(target.hitTestable());
    await tester.tap(target.hitTestable().first);
    await tester.pump();
  }
  Future<Map<String, dynamic>?> draft(String id) => tester.runAsync<Map<String, dynamic>?>(
      () => AccountDraftStore().read('http://127.0.0.1:55321', owner, id, () => true));
  Future<void> type(String text) async {
    await wait(field);
    await tester.enterText(field, text);
    await tester.pump();
    expect(editor().controller.text, text);
  }
  final attempts = <Map<String, dynamic>>[];
  final delayedReply = Completer<void>();
  String? verifiedRetry;
  void checkpoint() {
    File('$storage/$phase').writeAsStringSync(
        jsonEncode({'pid': pid, 'attempts': attempts, 'verifiedRetry': verifiedRetry}),
        flush: true);
  }
  void crash() {
    checkpoint();
    exit(73);
  }
  transport.interceptSend = (request) async {
    final body = jsonDecode(request.body) as Map;
    final current = cubit();
    final pending = current.state.chat.singleWhere((m) => m.isSending);
    expect(pending.id, pending.clientId);
    expect(pending.id, startsWith(Message.teamSendClientIdPrefix));
    expect(pending.authorId, owner);
    expect(pending.text, body['p_text']);
    expect(pending.replyToId, body['p_reply_to']);
    expect(current.state.team.id, body['p_team_id']);
    final record = <String, dynamic>{'client': pending.id, 'server': null};
    attempts.add(record);
    if (phase == 'before-rpc') {
      if ((SharedPreferencesStorePlatform.instance as _InterruptibleDraftPreferences).fault != null) {
        throw StateError('Send attempted after failed receipt');
      }
      expect(pending.text, answer);
      expect(pending.replyToId, question);
      crash();
    }
    final response = await transport.inner.send(request);
    final bytes = await response.stream.toBytes();
    expect(response.statusCode, 200);
    record['server'] = jsonDecode(utf8.decode(bytes)) as String;
    if (phase == 'after-commit' && pending.text == committed) {
      // PostgreSQL has committed. No response or Realtime event reached Flutter.
      expect(pending.replyToId, isNull);
      crash();
    }
    if (pending.text == delayed && body['p_team_id'] == team) {
      await delayedReply.future;
    }
    return http.StreamedResponse(Stream.value(bytes), response.statusCode,
        headers: response.headers, request: request);
  };
  Future<void> sent(int index, String text, {String? parent}) async {
    await until(() => attempts.length > index &&
        attempts[index]['server'] != null &&
        !editor().isSending && editor().controller.text.isEmpty &&
        cubit().state.chat.any((m) => m.id == attempts[index]['server'] && !m.isLocal),
        'Send $index must settle with the exact server id');
    final rows = cubit().state.chat.where((m) => m.text == text);
    expect(rows, hasLength(1));
    expect(rows.single.replyToId, parent);
    expect(rows.single.id, attempts[index]['server']);
    expect(rows.single.clientId, isNull);
    expect(rows.single.authorId, owner);
    expect(attempts, hasLength(index + 1));
    await wait(find.byKey(ValueKey('message-${rows.single.id}')));
  }
  await wait(field);
  expect(cubit().state.team.id, team);
  if (phase == 'before-rpc') {
    final peer = find.descendant(
        of: find.byKey(ValueKey('message-$question')),
        matching: find.textContaining('Who has the plans?', findRichText: true));
    await wait(peer.hitTestable());
    await tester.longPress(peer.hitTestable().first);
    await tester.pump(const Duration(milliseconds: 350));
    await tap(find.text('Ответить'));
    await tester.pump(const Duration(milliseconds: 350));
    expect(editor().replyTo?.id, question);
    await type(answer);
    await tester.pump(const Duration(milliseconds: 450));
    final prefs = SharedPreferencesStorePlatform.instance as _InterruptibleDraftPreferences;
    Future<void> checkOrdinaryDraft() async {
      expect((await draft(team))?['text'], answer);
      final disk = SharedPreferencesWindows()..pathProvider = _DraftDirectory(storage);
      final persisted = (await tester.runAsync(disk.getAll))!;
      final record = persisted.entries
          .where((entry) => entry.key.startsWith('flutter.account_draft_v1_'))
          .map((entry) => jsonDecode(entry.value as String) as Map)
          .singleWhere((row) => row['owner'] == owner && row['conversation'] == team);
      expect(record['draft']['text'], answer);
      expect(record['draft']['reply']['id'], question);
      expect(record['draft']['pendingTextClientId'], isNull);
    }
    await checkOrdinaryDraft();
    for (final fault in ['false', 'exception', 'timeout']) {
      final hits = prefs.intercepted;
      prefs.fault = fault;
      await tap(send);
      await until(() => prefs.intercepted > hits && !editor().isSending,
          'Failed receipt must release the composer');
      expect(attempts, isEmpty, reason: 'No send RPC after a $fault preferences write');
      expect(transport.requests.where((p) => p.endsWith('/send_chat_message')), isEmpty);
      expect(editor().controller.text, answer);
      expect(editor().replyTo?.id, question);
      expect(find.textContaining('Сообщение не отправлено'), findsOneWidget);
      expect(confirm, findsNothing);
      prefs.fault = null;
      if (fault == 'timeout') prefs.release.complete();
      await tester.pump(const Duration(milliseconds: 350));
      await checkOrdinaryDraft();
      ScaffoldMessenger.of(tester.element(composer)).removeCurrentSnackBar();
      await tester.pump();
      print('PASS TEAM receipt $fault: zero send RPCs, visible error, draft and parent retained on disk');
    }
    await type('$answer.');
    await type(answer);
    await tap(send);
    await until(() => false, 'Expected pre-RPC process exit');
  }
  final before = phase == 'after-commit';
  final previous = jsonDecode(File('$storage/${before ? 'before-rpc' : 'after-commit'}')
      .readAsStringSync()) as Map;
  final attempt = (previous['attempts'] as List).last as Map;
  final oldText = before ? answer : committed;
  await until(() => editor().controller.text == oldText, 'Interrupted draft restored');
  expect(editor().replyTo?.id, before ? question : null);
  final saved = await draft(team);
  expect(saved?['text'], oldText);
  expect((saved?['reply'] as Map?)?['id'], before ? question : null);
  expect(attempts, isEmpty);
  if (before) {
    expect(cubit().state.chat.where((m) => m.text == answer), isEmpty);
    print('PASS TEAM 01 process died before dispatch, restored exact parent + unsent draft, no automatic send pid=$pid');
  } else {
    await wait(find.byKey(ValueKey('message-${attempt['server']}')));
    expect(cubit().state.chat.where((m) => m.text == committed), hasLength(1));
    expect(cubit().state.chat.where((m) => m.isSending || m.isUnconfirmed), isEmpty);
  }
  await tap(send);
  await wait(confirm);
  expect(saved?['pendingTextClientId'], attempt['client'],
      reason: 'Remember the interrupted attempt, not just a matching text');
  await tap(find.text('Отмена'));
  await tester.pump(const Duration(milliseconds: 350));
  expect(attempts, isEmpty);
  expect(editor().controller.text, oldText);
  expect(editor().replyTo?.id, before ? question : null);
  if (before) {
    await tap(send);
    await tap(confirm);
    await sent(0, answer, parent: question);
    verifiedRetry = attempts.single['server'] as String;
    await type(committed);
    await tap(send);
    await until(() => false, 'Expected process exit after PostgreSQL commit');
  }
  print('PASS TEAM 03 crash after commit, exact row restored, canceled accidental duplicate pid=$pid');
  await type(delayed);
  await tap(send);
  await until(() => attempts.isNotEmpty && attempts.first['server'] != null,
      'Wait for first chat write with blocked response');
  await tester.tapAt(tester.getCenter(send));
  await tester.pump();
  expect(attempts, hasLength(1));
  expect(cubit().state.chat.singleWhere((m) => m.isSending).clientId,
      attempts.first['client']);
  await type(next);
  await tester.pump(const Duration(milliseconds: 450));
  expect((await draft(team))?['text'], next);
  expect((await draft(team))?['pendingTextClientId'], isNull);
  print('PASS TEAM 04 edited recovered draft, ignored second tap, next draft saved during pending ack');
  final prior = cubit();
  await tester.binding.handlePopRoute();
  await tester.pump(const Duration(milliseconds: 400));
  await openDirect('cold', false);
  await wait(field);
  await wait(find.text('Cold history marker'));
  expect(prior.isClosed, isTrue);
  expect(cubit().state.team.id, secondTeam);
  expect(editor().controller.text, isEmpty);
  await type(delayed);
  await tap(send);
  await sent(1, delayed);
  delayedReply.complete();
  await tester.pump(const Duration(milliseconds: 450));
  expect(cubit().state.chat.any((m) => m.id == attempts.first['server']), isFalse);
  expect(cubit().state.chat.where((m) => m.text == delayed), hasLength(1));
  expect((await draft(team))?['text'], next);
  expect((await draft(secondTeam))?['text'], isEmpty);
  print('PASS TEAM 05 identical text in a second team while first ack delayed, distinct IDs and drafts');
  await openDirect('', false);
  await wait(field);
  await until(() => editor().controller.text == next, 'First team must retain the new draft');
  await wait(find.byKey(ValueKey('message-${attempts.first['server']}')));
  expect(cubit().state.team.id, team);
  expect(cubit().state.chat.where((m) => m.text == delayed), hasLength(1));
  expect(cubit().state.chat.where((m) => m.isLocal), isEmpty);
  expect(editor().replyTo, isNull);
  await tap(send);
  await sent(2, next);
  expect((await draft(team))?['text'], isEmpty);
  print('PASS TEAM 06 returned to first team after late ack, sent retained draft once');
  checkpoint();
}
