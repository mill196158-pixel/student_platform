import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdf/widgets.dart' as pdf;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import 'package:student_platform/main.dart' as app;
import 'package:student_platform/src/config/supabase_config.dart';
import 'package:student_platform/src/core/auth_session_scope.dart';
import 'package:student_platform/src/core/qa_no_automatic_writes.dart';
import 'package:student_platform/src/core/session_capabilities.dart';
import 'package:student_platform/src/core/session_capabilities_host.dart';
import 'package:student_platform/src/services/chat_file_access.dart';
import 'package:student_platform/src/ui/chats/core/cached_chat_attachment.dart';
import 'package:student_platform/src/ui/chats/core/project_chat_server_cache.dart';
import 'package:student_platform/src/ui/chats/core/cached_chat_composer.dart';
import 'package:student_platform/src/ui/chats/core/cached_chat_message_bubble.dart';
import 'package:student_platform/src/ui/chats/core/forward_author_proof_cache.dart';
import 'package:student_platform/src/ui/chats/core/forward_payload.dart';
import 'package:student_platform/src/ui/chats/data/chat_archive_api.dart';
import 'package:student_platform/src/ui/home/home_snapshot_cache.dart';
import 'package:student_platform/src/ui/info/offline_subject_catalog.dart';
import 'package:student_platform/src/ui/info/subject_info_screen.dart';
import 'package:student_platform/src/ui/info/useful_subject.dart';
import 'package:student_platform/src/ui/learning/account_draft_store.dart';
import 'package:student_platform/src/ui/learning/models/chat_file.dart';
import 'package:student_platform/src/ui/learning/models/message.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/composer.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/composer/chat_composer_gate.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/forward_group_bubble.dart';
import 'package:student_platform/src/ui/learning/team_details_screen.dart';
import 'package:student_platform/src/ui/navigation/navigation_screen.dart';
import 'package:student_platform/src/ui/profile/cache_diagnostics_screen.dart';
import 'package:student_platform/src/ui/profile/edit_profile_screen.dart';
import 'package:student_platform/src/ui/profile/profile_screen.dart';
import 'package:student_platform/src/ui/schedule/models/lesson.dart';
import 'package:student_platform/src/ui/schedule/schedule_month_cache.dart';
import 'package:student_platform/src/ui/schedule/utils/msk_date.dart';
import 'package:student_ui/student_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../test/support/in_memory_realtime_socket.dart';

const _project = 'https://offline-qa.example.invalid';
const _emptyColdStart = bool.fromEnvironment('OFFLINE_EMPTY_COLD_START');
const _owner = '8ce21252-540d-48bd-a935-734b956756ae';
final _sessionId = _newFixtureSessionId();

String _newFixtureSessionId() {
  final nonce = DateTime.now().microsecondsSinceEpoch.toRadixString(16);
  final suffix = nonce.padLeft(12, '0');
  return '72f37590-f20b-4efd-8f43-${suffix.substring(suffix.length - 12)}';
}

const _profileName = 'Тестовый студент офлайн';
const _noNetwork = 'Нет сети. Отправка недоступна.';
const _readOnly = 'Только чтение. Отправка недоступна.';
const _message = 'Сохранённое обсуждение о расчёте балки';
const _savedDraft = 'Черновик расчёта нагрузки';
const _liveDraft = 'Обновление черновика при потере сети';
const _chat = 'qa-subject-history-chat';
const _team = 'qa-subject-history-team';
const _subjectTitle = 'Расчёт и испытание конструкций';
const _emptyChat = 'qa-empty-history-chat';
const _emptyTitle = 'Геодезия';
const _missingTitle = 'Механика грунтов';
const _photoMessageId = 'qa-local-photo';
const _firstPdfMessageId = 'qa-pdf-first';
const _secondPdfMessageId = 'qa-pdf-second';
const _hiddenCardId = 'qa-unsupported-card';
const _samePdfName = 'Расчёт.pdf';
const _hiddenCardText = 'Не удалось загрузить карточку';
const _forwardMessage = 'qa-nested-forward';
const _forwardSource = 'qa-forward-source-chat';
const _forwardOriginal = 'qa-verified-outer';
const _forwardAuthorId = 'qa-verified-author';
const _forwardName = 'Подтверждённый Автор';
const _forwardInnerText = 'Текст внутренней пересылки';
const _forwardMissingText = 'Пересылка с неизвестным автором';
const _profile = {
  'id': _owner,
  'name': _profileName,
  'login': 'offline-ios-fixture',
  'group_name': 'QA-01',
  'status': 'Онлайн',
  'must_change_password': false,
};

String _oldNestedForward() {
  final originalTime = DateTime.utc(2026, 6, 21, 17, 9);
  final inner = ForwardPayload(
    fromChatId: 'qa-nested-forward-source',
    items: [
      ForwardItem(
        messageId: 'qa-inner-message',
        authorId: 'qa-known-inner-author',
        authorName: 'Внутренний Автор',
        at: originalTime,
        text: _forwardInnerText,
        files: const [],
      ),
    ],
  );
  return ForwardPayload(
    fromChatId: _forwardSource,
    items: [
      ForwardItem(
        messageId: _forwardOriginal,
        authorId: _forwardAuthorId,
        authorName: 'Студент',
        at: originalTime,
        text: inner.encodeForText(),
        files: const [],
      ),
      ForwardItem(
        messageId: 'qa-unavailable-original',
        authorId: 'qa-unavailable-author',
        authorName: 'Студент',
        at: originalTime,
        text: ForwardPayload(
          fromChatId: 'qa-missing-outer-nested-source',
          items: [
            ForwardItem(
              messageId: 'qa-known-leaf-message',
              authorId: 'qa-known-leaf-author',
              authorName: 'Известный Автор',
              at: originalTime,
              text: _forwardMissingText,
              files: const [],
            ),
          ],
        ).encodeForText(),
        files: const [],
      ),
    ],
  ).encodeForText();
}

Future<void> _writeFixtureForwardProof(String persistedSession) async {
  final session = Session.fromJson(jsonDecode(persistedSession))!;
  final events = StreamController<AuthState>();
  final scope = AuthSessionScope(
      currentSession: () => session, authEvents: events.stream);
  final proofs = ForwardAuthorProofCache();
  try {
    events.add(AuthState(AuthChangeEvent.initialSession, session));
    await scope.ready;
    await proofs.initialize();
    for (final (chat, message, author, name) in [
      (_forwardSource, _forwardOriginal, _forwardAuthorId, _forwardName),
      (
        'qa-nested-forward-source',
        'qa-inner-message',
        'qa-known-inner-author',
        'Внутренний Автор'
      ),
      (
        'qa-missing-outer-nested-source',
        'qa-known-leaf-message',
        'qa-known-leaf-author',
        'Известный Автор'
      ),
    ]) {
      final key = ForwardAuthorProofCache.sourceKey(
        scope: scope,
        owner: scope.capture()!,
        project: _project,
        chatId: chat,
        messageId: message,
        authorId: author,
      )!;
      final check = proofs.beginCheck(key);
      await proofs.remember(key, name, check);
      proofs.endCheck(key, check);
    }
  } finally {
    proofs.dispose();
    scope.dispose();
    await events.close();
  }
}

UsefulSubject _subject(String id, String title, String team, String chat) =>
    UsefulSubject.fromRpcMap({
      'subject_offering_id': id,
      'subject_title': title,
      'group_id': 'qa-group',
      'semester_number': 4,
      'control_form': 'Экзамен',
      'short_description': 'Учебная дисциплина для проверки чата.',
      'team_id': team,
      'chat_id': chat,
      'can_open_chat': true,
    });

class _NoExternalHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..findProxy =
            ((_) => throw const SocketException('Fixture transport only'));
}

String _session() {
  String part(Object json) =>
      base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final expiry = now + 3600;
  final claims = part({
    'iss': '$_project/auth/v1',
    'sub': _owner,
    'session_id': _sessionId,
    'aud': 'authenticated',
    'role': 'authenticated',
    'iat': now - 60,
    'exp': expiry,
  });
  return jsonEncode({
    'access_token': '${part({'alg': 'HS256'})}.$claims.fixture',
    'refresh_token': 'synthetic-fixture',
    'token_type': 'bearer',
    'expires_in': 3600,
    'expires_at': expiry,
    'user': {'id': _owner, 'aud': 'authenticated', 'created_at': '2026-01-01'},
  });
}

Future<void> _capture(GlobalKey boundary, String name) async {
  final paint =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = await paint.toImage(pixelRatio: 1);
  try {
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    final docs = await getApplicationDocumentsDirectory();
    final folder = await Directory('${docs.path}/offline-profile-routes-qa')
        .create(recursive: true);
    await File('${folder.path}/$name.png').writeAsBytes(
      png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
    );
  } finally {
    image.dispose();
  }
}

Future<Uint8List> _fixturePng() async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder)
    ..drawColor(const Color(0xff346dbe), BlendMode.src)
    ..drawRect(const Rect.fromLTWH(16, 8, 64, 32),
        Paint()..color = const Color(0xff51de94));
  final picture = recorder.endRecording();
  final image = await picture.toImage(96, 48);
  try {
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    return png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
  } finally {
    image.dispose();
    picture.dispose();
  }
}

Future<Uint8List> _fixturePdf(String text) async {
  final document = pdf.Document();
  document.addPage(pdf.Page(build: (_) => pdf.Text(text)));
  return document.save();
}

Future<Message> _cacheAttachment({
  required Directory cacheRoot,
  required String id,
  required String name,
  required String mime,
  required Uint8List bytes,
  required DateTime at,
  required String uniqueRun,
}) async {
  final key = 'chats/offline-ios-fixture/$uniqueRun/$id';
  final url = 'https://${ChatFileAccess.storageHost}/$key';
  expect(ChatFileAccess.keyFor(url), key);
  final digest = sha256.convert(utf8.encode('$_owner:$key'));
  final file = File('${cacheRoot.path}/authorized_chat_files/$_owner/$digest');
  await file.parent.create(recursive: true);
  await file.writeAsBytes(bytes);
  final grant = await File('${file.path}.grant')
      .writeAsString('chat-file-grant-v2:$_sessionId');
  addTearDown(() async {
    if (await grant.exists()) await grant.delete();
    if (await file.exists()) await file.delete();
  });
  return Message(
    id: id,
    chatId: _chat,
    authorId: _owner,
    authorLogin: 'fixture',
    authorName: _profileName,
    text: '',
    at: at,
    type: MessageType.file,
    attachments: [
      ChatFile(
        id: '$id-file',
        chatId: _chat,
        messageId: id,
        fileName: name,
        fileKey: key,
        fileUrl: url,
        fileType: mime,
        fileSize: bytes.length,
        uploadedBy: _owner,
        uploadedAt: at,
        deletionVerified: true,
      ),
    ],
  );
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  if (!Platform.isIOS) return;

  testWidgets(
      'Ordinary iOS subject chat keeps history and draft across outages',
      (tester) async {
    expect(SupabaseConfig.url, _project);
    expect(SupabaseConfig.anonKey, 'fixture-only');
    expect(qaNoAutomaticWrites, isTrue);
    expect(app.debugOrdinaryOfflineEnabled, isTrue);
    tester.testTextInput.register();
    HttpOverrides.global = _NoExternalHttp();
    addTearDown(() => HttpOverrides.global = null);
    final raw = _session();
    final shell = find.byType(NavigationScreen, skipOffstage: false);
    final boundary = GlobalKey();
    final requestPaths = <String>[];
    final sentPaths = <String>[];
    var healthy = false, isMember = true;
    var liveProfile = _profile;
    var policyReads = 0, memberReads = 0;
    String? hideProofKey;
    var sourceFencedAtHideRpc = false;
    final now = DateTime.now().toUtc();
    final oldForward = _oldNestedForward();
    final liveSummary = {
      'chat_id': _chat,
      'chat_type': 'team_main',
      'team_id': _team,
      'team_kind': 'subject',
      'team_name': _subjectTitle,
    };
    final transport = MockClient((request) async {
      final path = request.url.path;
      if (request.url.origin != _project) {
        throw StateError('A non-fixture HTTP origin was requested');
      }
      requestPaths.add(path);
      if (path == '/rest/v1/rpc/hide_personal_chat_for_me') {
        final proofs = ForwardAuthorProofCache.instance;
        sourceFencedAtHideRpc = proofs.isDenied(hideProofKey);
      }
      if (path.contains('/send_') ||
          request.method == 'PATCH' ||
          request.method == 'DELETE' ||
          path.startsWith('/storage/')) {
        sentPaths.add(path);
      }
      if (!healthy) {
        debugPrint('IOS_OFFLINE_FIXTURE_TRANSPORT socket-loss $path');
        throw const SocketException('Synthetic network loss');
      }
      if (path == '/rest/v1/users' &&
          request.url.queryParameters['select'] == 'id,must_change_password') {
        policyReads++;
      }
      if (path == '/rest/v1/team_members' &&
          request.url.queryParameters['select'] == 'team_id,user_id') {
        memberReads++;
      }
      if (path == '/rest/v1/messages' &&
          request.url.queryParameters['id'] == 'eq.$_forwardOriginal') {
        // The first frame must use the saved proof while the source read fails.
        throw const SocketException(
            'Synthetic original unavailable temporarily');
      }
      final wantsSingleRow = request.headers['accept']
              ?.contains('application/vnd.pgrst.object+json') ==
          true;
      final payload = switch (path) {
        '/auth/v1/token' => jsonDecode(raw),
        '/rest/v1/users' || '/rest/v1/rpc/get_my_profile' => [liveProfile],
        '/rest/v1/rpc/get_my_chat_summaries' => [liveSummary],
        '/rest/v1/chats' when wantsSingleRow => {'id': _chat, ...liveSummary},
        '/rest/v1/chats' => [
            {'id': _chat, ...liveSummary}
          ],
        '/rest/v1/team_members' when isMember => [
            {'team_id': _team, 'user_id': _owner, 'role': 'member'}
          ],
        '/rest/v1/rpc/get_chat_messages_page' => [
            {
              'id': 'qa-message',
              'chat_id': _chat,
              'author_id': _owner,
              'author_name': _profileName,
              'text': _message,
              'type': 'text',
              'attachments': <Object>[],
              'created_at': now.toIso8601String(),
              'has_more': false,
            },
            {
              'id': _forwardMessage,
              'chat_id': _chat,
              'author_id': _owner,
              'author_name': _profileName,
              'text': oldForward,
              'type': 'text',
              'attachments': <Object>[],
              'created_at':
                  now.add(const Duration(seconds: 1)).toIso8601String(),
              'has_more': false,
            },
          ],
        _ => [],
      };
      return http.Response(jsonEncode(payload), 200,
          request: request, headers: {'content-type': 'application/json'});
    });
    SharedPreferences.setMockInitialValues({'sb-offline-qa-auth-token': raw});
    // A separate cache instance writes the proof before the app initializes.
    if (!_emptyColdStart) await _writeFixtureForwardProof(raw);
    final temp = await getTemporaryDirectory();
    final database = await temp.createTemp('offline-ios-qa-');
    addTearDown(() => database.delete(recursive: true));
    await app.debugInitializeOrdinaryApp(
      client: transport,
      databasePath: database.path,
      databaseFactory: databaseFactory,
      realtimeOptions: RealtimeClientOptions(
        transport: (_, __) => InMemoryRealtimeSocket(),
      ),
    );
    final cache = ProjectChatServerCache.qaInstance!;
    final scope = cache.scope;
    await scope.ready;
    expect(scope.capture()?.userId, _owner);
    final owner = scope.capture()!;
    bool currentOwner() => scope.isCurrent(owner);
    late final Uint8List photoBytes;
    if (!_emptyColdStart) {
      final home = HomeSnapshotCache(
        project: _project,
        authScope: scope,
        currentUserId: () => scope.capture()?.userId,
        sessionGeneration: () => scope.generation,
        sessionIdentity: scope.capture,
      );
      expect(
        await home.write(
          scope: home.captureScope(_owner)!,
          section: HomeSnapshotSection.profile,
          items: [_profile],
          savedAt: DateTime.now(),
        ),
        isTrue,
      );
      final schedule = ScheduleMonthCache(scope, _project);
      final today = MskDate.today();
      final months = {
        DateTime(today.year, today.month - 1),
        DateTime(today.year, today.month),
        DateTime(today.year, today.month + 1),
      };
      for (final month in months) {
        final attempt = schedule.begin(month)!;
        final lessons = month.month == today.month && month.year == today.year
            ? [
                Lesson(
                  id: 'qa-cached-lesson',
                  date: today,
                  week: 1,
                  day: 'ПН',
                  pairNum: 1,
                  start: const TimeOfDay(hour: 9, minute: 0),
                  end: const TimeOfDay(hour: 10, minute: 30),
                  subjectRaw: 'Сохранённое занятие',
                ),
              ]
            : <Lesson>[];
        expect(await schedule.write(attempt, lessons), isTrue);
        schedule.finishForeground(attempt);
      }
      final catalog = OfflineSubjectCatalog(cache);
      final ticket = (await catalog.begin(isCurrent: currentOwner))!;
      expect(
        await catalog.commit(ticket, {
          'contextData': {
            'userId': _owner,
            'groupId': 'qa-group',
            'groupName': 'QA-01',
            'currentSemesterNumber': 4,
            'hasActiveEnrollment': true,
          },
          'subjects': [
            _subject('qa-subject-history', _subjectTitle, _team, _chat)
                .toJson(),
            _subject('qa-subject-empty', _emptyTitle, 'qa-empty-team',
                    _emptyChat)
                .toJson(),
            _subject('qa-subject-missing', _missingTitle, 'qa-missing-team',
                    'qa-missing-chat')
                .toJson(),
          ],
          'warning': null,
        }),
        isTrue,
      );
      final mediaRoot = await getApplicationCacheDirectory();
      photoBytes = await _fixturePng();
      final run = now.microsecondsSinceEpoch.toString();
      final photoMessage = await _cacheAttachment(
        cacheRoot: mediaRoot,
        id: _photoMessageId,
        name: 'Фото.png',
        mime: 'image/png',
        bytes: photoBytes,
        at: now.subtract(const Duration(seconds: 4)),
        uniqueRun: run,
      );
      final firstPdf = await _cacheAttachment(
        cacheRoot: mediaRoot,
        id: _firstPdfMessageId,
        name: _samePdfName,
        mime: 'application/pdf',
        bytes: await _fixturePdf('Calculation version 1'),
        at: now.subtract(const Duration(seconds: 3)),
        uniqueRun: run,
      );
      final secondPdf = await _cacheAttachment(
        cacheRoot: mediaRoot,
        id: _secondPdfMessageId,
        name: _samePdfName,
        mime: 'application/pdf',
        bytes: await _fixturePdf('Calculation version 2'),
        at: now.subtract(const Duration(seconds: 2)),
        uniqueRun: run,
      );
      final page = (await cache.begin(_chat))!;
      expect(
        await cache.saveServerPage(
            page,
            [
              photoMessage,
              firstPdf,
              firstPdf,
              secondPdf,
              Message(
                id: _hiddenCardId,
                chatId: _chat,
                authorId: _owner,
                authorLogin: 'fixture',
                authorName: _profileName,
                text: _hiddenCardText,
                at: now.subtract(const Duration(seconds: 1)),
                cardKind: 'topic_selection',
                cardEntityId: 'qa-unavailable-topic',
              ),
              Message(
                id: 'qa-message',
                chatId: _chat,
                authorId: _owner,
                authorLogin: 'fixture',
                authorName: _profileName,
                text: _message,
                at: now,
              ),
              Message(
                id: _forwardMessage,
                chatId: _chat,
                authorId: _owner,
                authorLogin: 'fixture',
                authorName: _profileName,
                text: oldForward,
                at: now.add(const Duration(seconds: 1)),
              ),
            ],
            hasMore: false),
        isTrue,
      );
      final emptyPage = (await cache.begin(_emptyChat))!;
      expect(await cache.saveServerPage(emptyPage, [], hasMore: false), isTrue);
      final drafts = AccountDraftStore();
      expect(
        await drafts.write(
            _project, _owner, _team, {'text': _savedDraft}, currentOwner),
        isTrue,
      );
      expect(
        await drafts.write(_project, 'qa-other-owner', 'qa-empty-team',
            {'text': 'Чужой черновик не показывается'}, () => true),
        isTrue,
      );
    }
    final auth = Supabase.instance.client.auth;
    expect(auth.currentSession?.isExpired, isFalse);
    expect(cache.currentBinding()?.sessionId, _sessionId);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(currentOwner(), isTrue);
    debugPrint(
        'IOS_OFFLINE_FIXTURE_READY scoped-local-cache=${!_emptyColdStart} '
        'authSignals=${scope.authSignalRevision} requests=${requestPaths.length}');

    Future<void> until(bool Function() ready, String reason,
        {Duration deadline = const Duration(seconds: 8)}) async {
      final time = Stopwatch()..start();
      while (!ready() && time.elapsed < deadline) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(ready(), isTrue,
          reason: '$reason (authSignals=${scope.authSignalRevision}, '
              'ownerCurrent=${currentOwner()}, requests=$requestPaths)');
    }

    Future<void> tap(Finder finder, String reason) async {
      await until(() => finder.evaluate().isNotEmpty, reason);
      await tester.ensureVisible(finder.first);
      await tester.pump(const Duration(milliseconds: 250));
      expect(finder.hitTestable(), findsWidgets, reason: reason);
      await tester.tap(finder.hitTestable().first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
    }

    Future<void> back(Finder route) async {
      Navigator.of(tester.element(route)).pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await until(() => route.evaluate().isEmpty, 'Returns to previous route');
    }

    bool inMode(SessionCapabilityMode mode) {
      return shell.evaluate().any((element) {
        final navigation = element.widget as NavigationScreen;
        final caps = SessionCapabilitiesHost.maybeRead(element);
        return caps?.mode == mode &&
            (navigation.cachedReader != null) ==
                (mode == SessionCapabilityMode.cacheOnly);
      });
    }

    try {
      await tester.pumpWidget(RepaintBoundary(
        key: boundary,
        child: const app.StudentPlatformApp(),
      ));
      await until(() => inMode(SessionCapabilityMode.cacheOnly),
          'offline policy mounts the cached workspace');
      expect(tester.widget<NavigationScreen>(shell).cachedReader, isNotNull);
      final nav = find.byType(StudentBottomNav);
      if (!_emptyColdStart) {
        final home = find.byType(StudentHomeView);
        await until(() => home.hitTestable().evaluate().isNotEmpty,
            'saved Home is visible from the normal cold start');
        expect(
            find.textContaining('новости и объявления могут быть недоступны'),
            findsNothing);
        expect(find.textContaining(_profileName), findsOneWidget);
        await tester.pump(const Duration(milliseconds: 350));
        await _capture(boundary, 'offline-home-without-banner');

        await tap(find.descendant(of: nav, matching: find.text('Расписание')),
            'opens saved Schedule from student navigation');
        const warning =
            'Сохранённое расписание. Данные могут быть неактуальны.';
        await until(
            () => find.text(warning).hitTestable().evaluate().isNotEmpty,
            'saved Schedule still explains that its data may be outdated');
        await _capture(boundary, 'offline-schedule-staleness-warning');
      }
      await tap(find.descendant(of: nav, matching: find.text('Профиль')),
          'Profile opens through student navigation');
      final profile = find.byType(ProfileScreen);
      await until(() => profile.evaluate().isNotEmpty,
          'the protected Profile route mounts from the real bottom tab');
      final caps = SessionCapabilitiesHost.maybeRead(tester.element(profile))!;
      expect(caps.capture(SessionCapability.cachedRead)?.userId, _owner);
      expect(caps.capture(SessionCapability.networkRead), isNull);
      expect(caps.capture(SessionCapability.mutation), isNull);
      if (_emptyColdStart) {
        final emptyProfile = find.descendant(
          of: profile,
          matching: find.text('Сохранённый профиль недоступен.'),
        );
        await until(() => emptyProfile.hitTestable().evaluate().isNotEmpty,
            'an empty local profile is visibly absent offline');
        expect(find.descendant(of: profile, matching: find.text('Офлайн')),
            findsOneWidget);
        expect(find.text(_profileName), findsNothing);
        expect(find.text('Онлайн'), findsNothing);
        expect(sentPaths, isEmpty);
        await _capture(boundary, 'offline-cold-empty-profile');
        expect(tester.takeException(), isNull);
        debugPrint('IOS_OFFLINE_EMPTY_COLD_START_PROFILE_OK');
        return;
      }
      await until(
          () => find
              .descendant(of: profile, matching: find.text(_profileName))
              .evaluate()
              .isNotEmpty,
          'the offline Profile draws only the current saved student');
      expect(find.descendant(of: profile, matching: find.text('Офлайн')),
          findsOneWidget);
      expect(find.descendant(of: profile, matching: find.text('Онлайн')),
          findsNothing,
          reason: 'Cached legacy status cannot claim a live connection');
      await _capture(boundary, 'offline-profile');

      final diagnostics = find.byType(CacheDiagnosticsScreen);
      final appData = find.text('Данные приложения');
      Future<void> checkDiagnostics() async {
        await until(() => diagnostics.evaluate().isNotEmpty,
            'opens app data while offline');
        expect(appData.hitTestable(), findsOneWidget);
        final header = find.descendant(
          of: diagnostics,
          matching: find.byType(AppBar),
        );
        expect(find.descendant(of: header, matching: appData), findsOneWidget);
        await tap(
            find.text('Очистить кэш'), 'cache cleanup has an entry point');
        expect(find.text('Очистить кэш?'), findsOneWidget);
        await tap(find.text('Отмена'), 'cancels cleanup without deleting data');
      }

      await tap(find.descendant(of: profile, matching: appData),
          'opens App Data from offline Profile');
      await checkDiagnostics();
      await _capture(boundary, 'offline-app-data-single-title');
      await back(diagnostics);

      await tap(find.byTooltip('Редактировать'),
          'opens read-only profile settings while offline');
      final settings = find.byType(EditProfileScreen);
      await tap(find.descendant(of: settings, matching: appData),
          'opens App Data from read-only profile settings');
      await checkDiagnostics();
      await back(diagnostics);
      await back(settings);
      debugPrint('IOS_OFFLINE_HOME_AND_APP_DATA_OK');

      final detail = find.byType(SavedSubjectInfoScreen);
      final team = find.byType(TeamDetailsScreen);
      final cachedComposer = find.byType(CachedChatComposer);
      final liveComposer = find.byWidgetPredicate(
          (widget) => widget is Composer && !widget.isPreview);
      final liveGate = find.byWidgetPredicate((widget) =>
          widget is ChatComposerGate &&
          (widget.status == _noNetwork || widget.status == _readOnly));
      final offlineStatus = find.byTooltip(_noNetwork);
      final readOnlyStatus = find.byTooltip(_readOnly);
      final marker = find.text(_message, findRichText: true);

      Future<void> openSavedChat(String title, String content) async {
        await tap(find.text(title), 'opens the owned subject from Base');
        await until(() => detail.evaluate().isNotEmpty,
            'the subject detail route mounts for $title');
        await tap(find.text('Открыть чат'), 'opens the cached team for $title');
        await until(
            () =>
                team.evaluate().isNotEmpty &&
                find.text(content).evaluate().isNotEmpty &&
                offlineStatus.evaluate().isNotEmpty,
            'saved team shows $content and offline composer');
        expect(tester.widget<TeamDetailsScreen>(team).cachedStore, same(cache));
        for (final label in ['Задания', 'Чат', 'Файлы']) {
          expect(find.text(label), findsOneWidget);
        }
        expect(cachedComposer, findsOneWidget);
        expect(liveComposer, findsNothing);
        expect(
            tester.getSize(cachedComposer).height,
            closeTo(
                Composer.restingHeightOf(tester.element(cachedComposer)), .5));
        expect(find.textContaining('Чужой черновик не показывается'),
            findsNothing);
        final cachedFields = find.descendant(
            of: cachedComposer, matching: find.byType(TextField));
        for (final field in tester.widgetList<TextField>(cachedFields)) {
          expect(field.readOnly || field.enabled == false, isTrue);
        }
      }

      final offlineRequestCount = requestPaths.length;
      await tap(find.descendant(of: nav, matching: find.text('База')),
          'opens Base from the same Profile workspace');
      await openSavedChat(_emptyTitle, 'Сообщений пока нет');
      await _capture(boundary, 'offline-confirmed-empty-history');
      await back(team);
      await back(detail);
      await openSavedChat(_missingTitle, 'Сохранённые сообщения недоступны.');
      expect(find.text('Сообщений пока нет'), findsNothing);
      await _capture(boundary, 'offline-unsaved-history');
      await back(team);
      await back(detail);
      await openSavedChat(_subjectTitle, _message);
      final savedPage = await cache.read(_chat, caps);
      expect(savedPage?.map((message) => message.id), [
        _photoMessageId,
        _firstPdfMessageId,
        _secondPdfMessageId,
        _hiddenCardId,
        'qa-message',
        _forwardMessage,
      ]);
      final cachedForward = find.byWidgetPredicate((widget) =>
          widget is CachedChatMessageBubble &&
          widget.message.id == _forwardMessage);
      Finder inCachedForward(Finder matching) =>
          find.descendant(of: cachedForward, matching: matching);
      await until(() => cachedForward.evaluate().isNotEmpty,
          'the saved nested forward reaches the ordinary cached team route');
      expect(
        inCachedForward(find.textContaining(_forwardName, findRichText: true)),
        findsWidgets,
      );
      expect(inCachedForward(find.text('ПА')), findsOneWidget);
      expect(
        inCachedForward(
            find.textContaining(_forwardInnerText, findRichText: true)),
        findsWidgets,
      );
      expect(
        inCachedForward(find.textContaining('Студент', findRichText: true)),
        findsNothing,
      );
      expect(inCachedForward(find.byIcon(Icons.person_outline_rounded)),
          findsOneWidget);
      await tester.pump(const Duration(milliseconds: 350));
      await _capture(boundary, 'offline-nested-forward-author');
      final mediaRows = find.byType(CachedChatAttachment);
      final photo = find.byWidgetPredicate((widget) =>
          widget is CachedChatAttachment &&
          widget.file.messageId == _photoMessageId);
      await until(
          () => find
              .descendant(
                  of: photo,
                  matching: find.byWidgetPredicate(
                      (widget) => widget is RawImage && widget.image != null))
              .evaluate()
              .isNotEmpty,
          'retained photo bytes decode offline');
      final image = tester.widget<Image>(
          find.descendant(of: photo, matching: find.byType(Image)));
      expect(
          listEquals((image.image as MemoryImage).bytes, photoBytes), isTrue);
      expect(find.text(_samePdfName), findsNWidgets(2));
      expect(
          tester
              .widgetList<CachedChatAttachment>(mediaRows)
              .where((widget) => widget.file.fileName == _samePdfName)
              .map((widget) => widget.file.messageId),
          unorderedEquals([_firstPdfMessageId, _secondPdfMessageId]));
      expect(find.text(_hiddenCardText, findRichText: true), findsNothing);
      debugPrint('IOS_OFFLINE_HISTORY_MEDIA_PDF_DEDUP_HIDDEN_CARD_OK');
      final savedDraftPreview = find.descendant(
        of: cachedComposer,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is Composer &&
              widget.isPreview &&
              widget.previewText == _savedDraft,
        ),
      );
      final savedDraftText = find.descendant(
          of: savedDraftPreview, matching: find.text(_savedDraft));
      await until(() => savedDraftText.evaluate().isNotEmpty,
          'cached composer draws the authorized draft inside its preview');
      expect(
        find.descendant(
            of: cachedComposer, matching: find.byType(EditableText)),
        findsNothing,
      );
      expect(requestPaths.skip(offlineRequestCount),
          everyElement('/auth/v1/health'));
      await _capture(boundary, 'offline-saved-history-and-draft');

      healthy = true;
      await until(() => inMode(SessionCapabilityMode.online),
          'ordinary health probe and live policy return the same student online',
          deadline: const Duration(seconds: 22));
      expect(requestPaths, contains('/auth/v1/health'));
      expect(Supabase.instance.client.auth.currentUser?.id, _owner);
      await until(
          () =>
              team.evaluate().isNotEmpty &&
              tester.widget<TeamDetailsScreen>(team).cachedStore == null,
          'reconnect authorizes and reinstates the same live team chat');
      await until(() => marker.evaluate().isNotEmpty,
          'the reconnected team draws a confirmed message');
      final liveForward = find.byWidgetPredicate((widget) =>
          widget is ForwardGroupBubble && widget.message.id == _forwardMessage);
      Finder inLiveForward(Finder matching) =>
          find.descendant(of: liveForward, matching: matching);
      await until(() => liveForward.evaluate().isNotEmpty,
          'the same nested forward is rendered in the live team chat');
      expect(inLiveForward(find.textContaining(_forwardName)), findsOneWidget);
      expect(inLiveForward(find.text('ПА')), findsOneWidget);
      expect(inLiveForward(find.text(_forwardInnerText)), findsOneWidget);
      expect(inLiveForward(find.byIcon(Icons.person_outline_rounded)),
          findsOneWidget);
      expect(inLiveForward(find.textContaining('Студент')), findsNothing);
      await tester.pump(const Duration(milliseconds: 350));
      await _capture(boundary, 'live-nested-forward-author-and-neutral-icon');
      debugPrint('IOS_NESTED_FORWARD_VERIFIED_AND_NEUTRAL_OK');
      await until(() => liveComposer.evaluate().isNotEmpty,
          'confirmed membership enables the live composer');
      final teamBeforeLoss = tester.element(team);
      final input =
          find.descendant(of: liveComposer, matching: find.byType(TextField));
      await until(() => input.hitTestable().evaluate().isNotEmpty,
          'live team has a usable composer after membership check');
      expect(memberReads, greaterThan(0));
      expect(policyReads, greaterThan(0));
      expect(
          tester.widget<Composer>(liveComposer).controller.text, _savedDraft);

      Finder composerChild(Finder child) =>
          find.descendant(of: liveComposer, matching: child);

      Rect caretAt(int offset) {
        final editable = tester
            .state<EditableTextState>(composerChild(find.byType(EditableText)))
            .renderEditable;
        expect(editable.hasFocus, isTrue);
        return editable
            .getLocalRectForCaret(TextPosition(offset: offset))
            .shift(editable.localToGlobal(Offset.zero));
      }

      final inputOval = find.ancestor(
        of: input,
        matching: find.byWidgetPredicate((widget) =>
            widget is DecoratedBox &&
            widget.decoration is BoxDecoration &&
            (widget.decoration as BoxDecoration).borderRadius ==
                BorderRadius.circular(24)),
      );
      final plus = find.ancestor(
        of: composerChild(find.byIcon(Icons.add)),
        matching: find.byType(InkWell),
      );

      Future<void> checkComposerLine(String text) async {
        await tester.enterText(input, text);
        await tester.pump(const Duration(milliseconds: 250));
        final caret = caretAt(text.length);
        for (final control in [
          inputOval,
          plus,
          composerChild(find.byTooltip('Прикрепить файл')),
          composerChild(find.byTooltip('Прикрепить изображение')),
          composerChild(
              find.widgetWithIcon(IconButton, Icons.arrow_upward_rounded)),
        ]) {
          expect(caret.center.dy, closeTo(tester.getCenter(control).dy, 1));
        }
      }

      await checkComposerLine('');
      await _capture(boundary, 'live-empty-composer-caret');
      await checkComposerLine('Текст');
      debugPrint('IOS_FOCUSED_CHAT_COMPOSER_CARET_CENTER_OK');
      await tester.enterText(input, _liveDraft);
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump(const Duration(milliseconds: 550));
      final liveHeight = tester.getSize(liveComposer).height;
      final liveAnchor = tester.getRect(marker).bottom;

      healthy = false;
      await until(() => offlineStatus.evaluate().isNotEmpty,
          'connection loss blocks input in the active route',
          deadline: const Duration(seconds: 22));
      expect(tester.element(team), same(teamBeforeLoss));
      expect(marker, findsOneWidget);
      expect(input.hitTestable(), findsNothing);
      expect(tester.widget<Composer>(liveComposer).controller.text, _liveDraft);
      expect(tester.getSize(liveGate).height, closeTo(liveHeight, .5));
      expect(tester.getRect(marker).bottom, closeTo(liveAnchor, .5));
      expect(sentPaths, isEmpty);
      await _capture(boundary, 'live-outage-covered-composer');

      final priorMembershipReads = memberReads;
      healthy = true;
      await until(
          () =>
              input.hitTestable().evaluate().isNotEmpty &&
              offlineStatus.evaluate().isEmpty,
          'connection recovery restores input after new permission checks',
          deadline: const Duration(seconds: 22));
      expect(memberReads, greaterThan(priorMembershipReads));
      expect(tester.element(team), same(teamBeforeLoss));
      expect(tester.widget<Composer>(liveComposer).controller.text, _liveDraft);
      await _capture(boundary, 'live-recovered-draft');

      healthy = false;
      await until(() => offlineStatus.evaluate().isNotEmpty,
          'second cut disables input',
          deadline: const Duration(seconds: 22));
      isMember = false;
      healthy = true;
      await until(() => readOnlyStatus.evaluate().isNotEmpty,
          'loss of membership leaves an explicitly read-only chat',
          deadline: const Duration(seconds: 22));
      expect(tester.element(team), same(teamBeforeLoss));
      expect(offlineStatus, findsNothing);
      expect(input.hitTestable(), findsNothing);
      expect(marker, findsOneWidget);
      expect(tester.getSize(liveGate).height,
          closeTo(Composer.restingHeightOf(tester.element(liveGate)), .5));
      expect(sentPaths, isEmpty);
      await _capture(boundary, 'online-read-only-after-recovery');

      await back(team);
      await tap(find.descendant(of: nav, matching: find.text('Профиль')),
          'returns to the same signed-in workspace Profile');
      final preview = find.descendant(
          of: profile, matching: find.byType(StudentProfileScreenPreview));
      Finder connectionLabel(String status) =>
          find.descendant(of: preview, matching: find.text(status));
      await until(() => connectionLabel('Онлайн').evaluate().isNotEmpty,
          'Profile reports the working connection');
      final mountedProfile = tester.element(profile);
      void expectSameProfile() {
        expect(tester.element(profile), same(mountedProfile));
        final displayed = tester.widget<StudentProfileScreenPreview>(preview);
        expect(displayed.displayName, _profileName);
        expect(displayed.groupLabel, 'QA-01');
      }

      expectSameProfile();
      await _capture(boundary, 'profile-online-before-outage');
      final homeTab = find.descendant(of: nav, matching: find.text('Главная'));
      final profileTab =
          find.descendant(of: nav, matching: find.text('Профиль'));
      await tap(homeTab, 'leaves Profile for Home');
      await tester.tap(profileTab);
      await tester.pump();
      expect(connectionLabel('Онлайн'), findsOneWidget);

      await tap(homeTab, 'leaves Profile before an outage');
      final beforeOutage = requestPaths.length;
      healthy = false;
      await until(
          () => requestPaths.skip(beforeOutage).contains('/auth/v1/health'),
          'connection is checked while Profile is hidden',
          deadline: const Duration(seconds: 12));
      await tester.pump();
      await tester.tap(profileTab);
      await tester.pump();
      expect(connectionLabel('Офлайн'), findsOneWidget);
      expect(connectionLabel('Онлайн'), findsNothing);
      expectSameProfile();
      await _capture(boundary, 'profile-offline-first-frame-on-tab-return');
      healthy = true;
      await until(() => connectionLabel('Онлайн').evaluate().isNotEmpty,
          'the same visible Profile reports recovery',
          deadline: const Duration(seconds: 12));
      expect(connectionLabel('Офлайн'), findsNothing);
      expectSameProfile();
      expect(sentPaths, isEmpty);
      await _capture(boundary, 'profile-recovered-without-reopen');

      liveProfile = {..._profile, 'status': 'Занят'};
      await tap(
          find.byTooltip('Обновить'), 'loads the owner’s selected status');
      await until(() => connectionLabel('Занят').evaluate().isNotEmpty,
          'selected status replaces the connection pill');
      expect(connectionLabel('Занят'), findsOneWidget);
      expect(connectionLabel('Онлайн'), findsNothing);
      expect(connectionLabel('Офлайн'), findsNothing);
      expectSameProfile();
      await _capture(boundary, 'profile-one-selected-status');
      debugPrint('IOS_PROFILE_SINGLE_STATUS_AND_TAB_REENTRY_OK');

      final proofs = ForwardAuthorProofCache.instance;
      final hideOwner = scope.capture()!;
      hideProofKey = ForwardAuthorProofCache.sourceKey(
        scope: scope,
        owner: hideOwner,
        project: _project,
        chatId: _forwardSource,
        messageId: _forwardOriginal,
        authorId: _forwardAuthorId,
      );
      expect(proofs.peek(hideProofKey), _forwardName);
      ProjectChatServerCache.qaInstance = null;
      try {
        await ChatArchiveApi.hidePersonalChatForMe(
          chatId: _forwardSource,
          scope: scope,
          owner: hideOwner,
        );
      } finally {
        ProjectChatServerCache.qaInstance = cache;
      }
      expect(sourceFencedAtHideRpc, isTrue);
      expect(proofs.peek(hideProofKey), isNull);
      debugPrint('IOS_FORWARD_SOURCE_FENCE_WITHOUT_SQLITE_OK');
      expect(tester.takeException(), isNull);
      debugPrint('IOS_OFFLINE_TEAM_ROUTE_HISTORY_DRAFT_RECOVERY_PERMISSION_OK');
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await closeProjectChatServerDatabase(cache.db);
      await Supabase.instance.dispose();
      transport.close();
    }
  });
}
