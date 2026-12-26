import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:path_provider_windows/path_provider_windows.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:shared_preferences_windows/shared_preferences_windows.dart';
import 'package:student_platform/src/config/supabase_config.dart';
import 'package:student_platform/src/core/auth_session_scope_host.dart';
import 'package:student_platform/src/themes/themes.dart';
import 'package:student_platform/src/ui/chats/core/chat_message_cache_store.dart';
import 'package:student_platform/src/ui/chats/core/dm_composer_bar.dart';
import 'package:student_platform/src/ui/chats/data/dm_api.dart';
import 'package:student_platform/src/ui/chats/direct_chat_screen.dart';
import 'package:student_platform/src/ui/learning/account_draft_store.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/messages/chat_message_list.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/in_memory_realtime_socket.dart';

const _origin = 'http://127.0.0.1:55321';

class _Directory extends PathProviderWindows {
  _Directory(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

class _Sockets extends HttpOverrides {}

class _Disk extends SharedPreferencesWindows {
  bool reject = false, pause = false;
  final entered = Completer<void>(), proceed = Completer<void>();
  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (key.startsWith('flutter.chat_msg_cache_v1_') &&
        value.toString().contains('"delivery_status":"sending"')) {
      if (reject) return false;
      if (pause) {
        if (!entered.isCompleted) entered.complete();
        await proceed.future;
      }
    }
    return super.setValue(type, key, value);
  }
}

class _Picker extends FilePicker {
  late File file;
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
  }) async {
    calls++;
    return FilePickerResult([
      PlatformFile(
          name: file.uri.pathSegments.last,
          path: file.path,
          size: file.lengthSync())
    ]);
  }
}

// Only the signer is simulated. The production uploader PUTs each file to
// a loopback store which checks the entire PDF before recording provenance.
class _Transport extends http.BaseClient {
  final inner = IOClient();
  final store = Platform.environment['STUDENT_PDF_STORE']!;
  final prefix = Platform.environment['STUDENT_PDF_PREFIX']!;
  final historyReady = Completer<void>();
  final historyRequested = Completer<void>();
  int? pick;
  int signs = 0, sends = 0, discards = 0;
  bool offline = false, hold = false;
  var committed = Completer<void>(), release = Completer<void>();
  http.StreamedResponse json(
          http.BaseRequest request, Map<String, dynamic> data) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(data))), 200,
          request: request, headers: {'content-type': 'application/json'});

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.origin != _origin) throw StateError('Loopback only');
    final method = request.url.pathSegments.last;
    if (method == 'get_chat_messages_page' && !historyRequested.isCompleted) {
      historyRequested.complete();
      await historyReady.future;
    }
    if (method == 'generate-upload-url') {
      final args = jsonDecode(await request.finalize().bytesToString());
      if (Uri.parse(store).host != '127.0.0.1' ||
          Uri.parse(store).scheme != 'http' ||
          args['scope'] != 'chat' ||
          args['chatId'] != prefix.split('/')[1] ||
          args['contentType'] != 'application/pdf')
        throw StateError('Unexpected upload target');
      final key = '$prefix/$pick.pdf';
      signs++;
      return json(request, {
        'uploadUrl': '$store/$key',
        'fileUrl': '$store/$key',
        'fileKey': key,
        'headers': {}
      });
    }
    if (method == 'chat-file-access') {
      final args = jsonDecode(await request.finalize().bytesToString());
      return json(request, {
        'confirmed':
            args['action'] == 'confirm' && args['key'] == '$prefix/$pick.pdf'
      });
    }
    if (method == 'discard_unattached_chat_upload') discards++;
    if (method != 'send_dm_message_once') return inner.send(request);
    sends++;
    if (offline) throw const SocketException('No connection before RPC');
    final response = await inner.send(request);
    if (response.statusCode == 200 && hold) {
      committed.complete();
      await release.future;
    }
    return response;
  }

  @override
  void close() => inner.close();
}

void main() {
  final pair = Platform.environment['STUDENT_PDF_PAIR'];
  if (pair != null) {
    LiveTestWidgetsFlutterBinding()
      ..framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps
      ..shouldPropagateDevicePointerEvents = true;
  }
  testWidgets(
      'DM attachments survive PUT interruption, process exits and lost receipts',
      (tester) async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final phase = Platform.environment['STUDENT_PDF_PHASE']!;
      final root = Platform.environment['STUDENT_PDF_DIR']!;
      final accounts = [
        for (final p in jsonDecode(pair!) as List)
          jsonDecode(File(p).readAsStringSync()) as Map
      ];
      if (SupabaseConfig.url != _origin ||
          accounts.length != 2 ||
          accounts.any((a) =>
              a['port'] != 55321 ||
              !(a['login'] as String).startsWith('e2e_')) ||
          accounts.first['recipientId'] == accounts.last['recipientId'])
        throw StateError('Local disposable students required');
      final disk = _Disk()..pathProvider = _Directory(root);
      SharedPreferencesStorePlatform.instance = disk;
      final picker = _Picker();
      FilePicker.platform = picker;
      for (final channel in [
        'com.llfbandit.app_links/events',
        'keyboard_image_channel'
      ]) {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            MethodChannel(channel), (_) async => null);
      }
      await initializeDateFormatting('ru');
      final net = _Transport();
      if (phase != 'recover') net.historyReady.complete();
      await Supabase.initialize(
          url: _origin,
          publishableKey: accounts.first['anonKey'],
          httpClient: net,
          realtimeClientOptions: RealtimeClientOptions(
              transport: (_, __) => InMemoryRealtimeSocket()),
          authOptions: const FlutterAuthClientOptions(
              autoRefreshToken: false,
              detectSessionInUri: false,
              localStorage: EmptyLocalStorage()));
      final me = Supabase.instance.client;
      final peer = SupabaseClient(_origin, accounts.last['anonKey']);
      try {
        for (final (client, account) in [
          (me, accounts.first),
          (peer, accounts.last)
        ]) {
          final login = await client.auth.signInWithPassword(
              email: account['email'], password: account['password']);
          expect(login.user?.id, account['recipientId']);
        }
        final uid = me.auth.currentUser!.id, peerId = peer.auth.currentUser!.id;
        final chat = await me
            .rpc('ensure_dm_chat', params: {'p_partner': peerId}) as String;
        expect(chat, net.prefix.split('/')[1]);
        await ChatMessageCacheStore.initializeCurrentUser();
        if (phase == 'recover') {
          final pending = ChatMessageCacheStore.messagesSync(chat, userId: uid)
              .singleWhere((m) => m.isLocal);
          expect(pending.isFailed, isTrue);
          expect(pending.outboundFileIds, hasLength(1));
          expect(pending.clientId, File('$root/client').readAsStringSync());
        }
        Future<List> page() async => await peer
            .rpc('get_chat_messages_page', params: {'p_chat_id': chat}) as List;
        Future<void> until(
            FutureOr<bool> Function() condition, String stage) async {
          final deadline = DateTime.now().add(const Duration(seconds: 13));
          while (DateTime.now().isBefore(deadline)) {
            if (await condition()) return;
            await tester.pump(const Duration(milliseconds: 60));
          }
          fail('$stage (signatures ${net.signs}, sends ${net.sends})');
        }

        tester.binding
            .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pumpWidget(AuthSessionScopeHost(
            child: MaterialApp(
                theme: AppTheme.light().data,
                home: DirectChatScreen(
                    peerId: peerId, peerName: 'Друг', initialChatId: chat))));
        final field = find.byType(EditableText);
        await until(() => field.evaluate().isNotEmpty, 'Open chat');
        await tester.pump(const Duration(milliseconds: 350));
        DmComposerBar bar() =>
            tester.widget<DmComposerBar>(find.byType(DmComposerBar));
        ChatMessageList history() =>
            tester.widget<ChatMessageList>(find.byType(ChatMessageList));
        String input() => tester.widget<EditableText>(field).controller.text;
        const first = 'Два варианта\nСравни страницы', second = 'Мои пометки';
        Future<void> pick(int i) async {
          final before = picker.calls;
          final name = ['Plan', 'Plan', 'Notes', 'Final'][i];
          picker.file = File('$root/$i/$name.pdf');
          net.pick = i;
          await tester.tap(find.byTooltip('Прикрепить файл'));
          await until(() => picker.calls > before, 'Pick $name');
          await tester.pump(const Duration(milliseconds: 150));
        }

        Future<void> tapSend() async {
          final button = find.byTooltip('Отправить').hitTestable();
          await until(() => !bar().isSending && button.evaluate().isNotEmpty,
              'Send action');
          await tester.tap(button);
          await tester.pump();
        }

        void checkpoint() =>
            File('$root/$phase').writeAsStringSync('$pid', flush: true);
        Future<void> stop() async {
          await stdout.flush();
          checkpoint();
          exit(
              73); // no Navigator pop, disposal, pause callback or last-minute save
        }

        if (phase == 'pick') {
          await tester.enterText(field, first);
          await pick(0);
          await until(() => bar().attachedFiles.singleOrNull?.isFailed == true,
              'Failed PUT visible');
          expect(input(), first);
          expect(find.byTooltip('Отправить'), findsNothing);
          expect(await page(), isEmpty);
          print(
              'PASS PDF-01 interrupted PDF upload retains caption and blocks partial send');
          await pick(1);
          await until(
              () =>
                  bar().attachedFiles.length == 2 &&
                  bar().attachedFiles.last.isUploaded,
              'Second same-name PDF');
          await pick(1);
          final drafts = AccountDraftStore();
          await until(() async {
            final draft = await drafts.read(_origin, uid, chat, () => true);
            final files = draft?['files'] as List?;
            return draft?['text'] == first &&
                files?.length == 2 &&
                files!.first['uploadedFileId'] == null &&
                files.last['uploadedFileId'] != null;
          }, 'Save mixed draft');
          expect(net.signs, 2);
          expect(bar().attachedFiles.first.isFailed, isTrue);
          expect(bar().attachedFiles.last.isUploaded, isTrue);
          print(
              'PASS PDF-02 two different Plan.pdf files survive reselection without a third slot');
          await stop();
        } else if (phase == 'send') {
          await until(() => input() == first && bar().attachedFiles.length == 2,
              'Hydrate mixed draft');
          expect(bar().attachedFiles.first.isFailed, isTrue);
          expect(bar().attachedFiles.last.isUploaded, isTrue);
          expect(net.signs, 0);
          expect(net.sends, 0);
          net.pick = 0;
          await tester.tap(find.byTooltip('Повторить'));
          await until(
              () =>
                  bar().attachedFiles.length == 2 &&
                  bar().attachedFiles.every((f) => f.isUploaded),
              'Retry failed PDF only');
          expect(net.signs, 1);
          expect(await page(), isEmpty);
          print(
              'PASS PDF-03 process restart restores caption and retries only the missing PDF');
          disk.reject = true;
          await tapSend();
          await until(
              () => find
                  .textContaining('Проверьте свободное место')
                  .evaluate()
                  .isNotEmpty,
              'Rejected local write keeps the original draft');
          expect(input(), first);
          expect(bar().attachedFiles, hasLength(2));
          expect(history().messages, isEmpty);
          expect(net.sends, 0);
          disk.reject = false;
          await until(() => find.byType(SnackBar).evaluate().isEmpty,
              'Disk warning closes');
          net.hold = true;
          disk.pause = true;
          await tapSend();
          await until(
              () => disk.entered.isCompleted, 'Delay saving the retry key');
          final remove = find.byTooltip('Удалить').hitTestable();
          await tester.tap(remove.first);
          await tester.pump();
          expect(bar().attachedFiles, hasLength(2));
          expect(net.discards, 0);
          expect(net.sends, 0);
          disk.proceed.complete();
          await until(() => net.committed.isCompleted, 'First server commit');
          final delivered = (await page()).single;
          expect(delivered['text'], first);
          expect((delivered['attachments'] as List).map((f) => f['file_key']),
              unorderedEquals(['${net.prefix}/0.pdf', '${net.prefix}/1.pdf']));
          await tester.enterText(field, second);
          await pick(2);
          await until(
              () => bar()
                  .attachedFiles
                  .any((f) => f.name == 'Notes.pdf' && f.isUploaded),
              'Attach during delayed response');
          net.hold = false;
          net.release.complete();
          await until(
              () =>
                  !bar().isSending &&
                  history().messages.any((m) => m.text == first && !m.isLocal),
              'First confirmation');
          expect(input(), second);
          expect(bar().attachedFiles.map((f) => f.name), ['Notes.pdf']);
          expect(net.discards, 0);
          print(
              'PASS PDF-04 delayed receipt for both plans keeps the next draft and attachment');
          net.offline = true;
          await tapSend();
          final retry = find.text('Повторить').hitTestable();
          await until(
              () =>
                  retry.evaluate().isNotEmpty &&
                  find.byType(SnackBar).evaluate().isEmpty,
              'Failed send offers retry');
          expect(input(), isEmpty);
          expect(bar().attachedFiles, isEmpty);
          expect(
              history()
                  .messages
                  .singleWhere((m) => m.text == second && m.isFailed)
                  .outboundFileIds,
              hasLength(1));
          expect(await page(), hasLength(1));
          print(
              'PASS PDF-05 no connection after upload leaves one retry with the file, no duplicate draft');
          File('$root/client').writeAsStringSync(
              history()
                  .messages
                  .singleWhere((m) => m.text == second && m.isFailed)
                  .clientId!,
              flush: true);
          final retryNet = Completer<void>();
          net.offline = false;
          net.hold = true;
          net.committed = retryNet;
          net.release = Completer<void>();
          await tester.tap(retry);
          await until(() => retryNet.isCompleted, 'Second server commit');
          expect(
              (await page()).where((m) => m['text'] == second), hasLength(1));
          expect(net.signs, 2);
          expect(net.sends, 3);
          await stop();
        } else {
          expect(phase, 'recover');
          final retry = find.text('Повторить').hitTestable();
          await until(
              () =>
                  net.historyRequested.isCompleted &&
                  retry.evaluate().isNotEmpty,
              'Retry is available even before the first page returns');
          expect(net.sends, 0);
          expect(net.signs, 0);
          expect(bar().attachedFiles, isEmpty);
          expect(input(), isEmpty);
          await tester.tap(retry);
          await until(() => net.sends == 1, 'Explicit retry');
          net.historyReady.complete();
          await until(
              () =>
                  history()
                      .messages
                      .any((m) => m.text == second && !m.isLocal) &&
                  !history().messages.any((m) => m.isLocal),
              'Reconcile with original key');
          expect(
              history().messages.where((m) => m.text == second), hasLength(1));
          final rows = await page();
          expect(rows, hasLength(2));
          final notes = rows.singleWhere((row) => row['text'] == second);
          expect((notes['attachments'] as List).single['file_key'],
              '${net.prefix}/2.pdf');
          expect(net.signs, 0);
          expect(net.sends, 1);
          print(
              'PASS PDF-06 exit in retry after commit, then sign in and reconcile a single notes message');
          await pick(3);
          await until(
              () => bar().attachedFiles.singleOrNull?.isUploaded == true,
              'File-only message ready');
          await tapSend();
          await until(
              () =>
                  !bar().isSending &&
                  history().messages.where((m) => !m.isLocal).length == 3,
              'Send file without caption');
          final rowsAfter = await page();
          expect(rowsAfter, hasLength(3));
          final last = rowsAfter
              .singleWhere((row) => ![first, second].contains(row['text']));
          expect((last['attachments'] as List).single['file_key'],
              '${net.prefix}/3.pdf');
          expect(net.signs, 1);
          expect(net.discards, 0);
          expect(bar().attachedFiles, isEmpty);
          print(
              'PASS PDF-07 file-only send after recovery has its own message and no previous caption');
          checkpoint();
        }
      } finally {
        if (!disk.proceed.isCompleted) disk.proceed.complete();
        if (!net.historyReady.isCompleted) net.historyReady.complete();
        if (!net.release.isCompleted) net.release.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await DmApi.clearSessionState();
        await peer.dispose();
        await Supabase.instance.dispose();
        net.close();
      }
    }, _Sockets());
  }, skip: pair == null, timeout: const Timeout(Duration(minutes: 2)));
}
