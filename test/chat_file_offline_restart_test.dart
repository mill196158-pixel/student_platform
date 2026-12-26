import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pdf/widgets.dart' as pdf;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:student_platform/src/services/chat_file_access.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'chat_file_durable_receipt_test.dart' show signInWithFileSession;

// scripts/qa_chat_file_restart.py also runs these checks across process death.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const uid = 'offline-student';
  const sid = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
  const otherSid = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
  const prefix = 'https://studentsplatform.storage.yandexcloud.net/chats/qa/';
  const photo = '${prefix}field.png';
  const plan = '${prefix}plan.pdf';
  const denied = '${prefix}revoked.pdf';
  const unfinished = '${prefix}unknown.pdf';
  const interrupted = '${prefix}transport.pdf';
  const renewed = '${prefix}confirmed.pdf';
  Future<Uint8List> document() async {
    final doc = pdf.Document();
    doc.addPage(pdf.Page(build: (_) => pdf.Text('Student plan 42')));
    return doc.save();
  }

  final fixture = Platform.environment['STUDENT_FILE_RESTART_ROOT'];
  final phase = Platform.environment['STUDENT_FILE_RESTART_PHASE'];
  test('offline re-entry retains only proven grants across interrupted checks',
      () async {
    final dir = fixture == null
        ? await Directory.systemTemp.createTemp('offline-chat-files-')
        : Directory(fixture);
    if (fixture != null) {
      expect(['stop', 'resume'], contains(phase));
      expect(
          await File('${dir.path}/fixture').readAsString(), 'chat-restart-v1');
    }
    final png = await File('assets/icons/launcher_icon.png').readAsBytes();
    final original = File('${dir.path}/source.pdf');
    if (phase != 'resume') await original.writeAsBytes(await document());
    final bytes = await original.readAsBytes();
    SharedPreferences.setMockInitialValues({});
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => dir.path);
    var mode = 'online';
    var downloads = 0;
    var checks = 0;
    final reached = Completer<void>();
    final pause = Completer<bool>();
    final inFlight = Completer<http.Response>();
    final sent = Completer<void>();
    final client = MockClient((request) async {
      checks++;
      expect(request.url.path, endsWith('/chat-file-access'));
      final key = jsonDecode(request.body)['key'] as String;
      if (mode == 'sent') {
        sent.complete();
        return inFlight.future;
      }
      if (mode == 'stalled') {
        if (!reached.isCompleted) reached.complete();
        await pause.future;
        throw const SocketException('offline');
      }
      if (mode == 'offline' || mode == 'transport') {
        throw const SocketException('offline');
      }
      final reject = mode == 'denied';
      return http.Response(
          jsonEncode(reject
              ? {'error': 'file_unavailable', 'reason': 'access_denied_v1'}
              : {
                  'url':
                      'https://studentsplatform.storage.yandexcloud.net/$key',
                  'accessPolicyVersion': 1,
                  'cacheable': false
                }),
          reject ? 403 : 200,
          request: request,
          headers: {'content-type': 'application/json'});
    });
    await Supabase.initialize(
        url: 'https://example.test',
        publishableKey: 'test',
        httpClient: client,
        authOptions: const FlutterAuthClientOptions(autoRefreshToken: false));
    final sdk = Supabase.instance.client;
    ChatFileAccess.debugHttpClientFactory = () => MockClient((request) async {
          downloads++;
          expect(mode, 'online');
          return http.Response.bytes(
              request.url.toString() == photo ? png : bytes, 200,
              request: request);
        });
    addTearDown(() async {
      ChatFileAccess.debugFailDenialPersistence = false;
      ChatFileAccess.debugHttpClientFactory = null;
      if (!pause.isCompleted) pause.complete(false);
      if (!inFlight.isCompleted) inFlight.complete(http.Response('{}', 500));
      await Supabase.instance.dispose();
      messenger.setMockMethodCallHandler(channel, null);
      if (fixture == null && await dir.exists())
        await dir.delete(recursive: true);
    });
    await signInWithFileSession(sdk, uid, sid);
    var probes = 0;
    ChatFileAccess.bindServerContact(sdk, () async {
      probes++;
      if (mode == 'stalled') {
        if (!reached.isCompleted) reached.complete();
        return pause.future;
      }
      return mode != 'offline';
    });
    Future<Uint8List?> cached(String url) =>
        ChatFileAccess.readCachedOnly(url, permit: () => true);
    Future<String?> path(String url) =>
        ChatFileAccess.cachedPathForOpen(url, permit: () => true);
    if (phase != 'resume') {
      for (final url in [
        photo,
        plan,
        denied,
        unfinished,
        interrupted,
        renewed
      ]) {
        final expected = url == photo ? png : bytes;
        expect(await ChatFileAccess.readBytes(url), expected);
        expect(await cached(url), expected);
      }
      expect(downloads, 6);
      ChatFileAccess.debugResetProcessMemory();
      expect(await ChatFileAccess.resolve(renewed), renewed);
      expect(await cached(renewed), bytes);
      mode = 'denied';
      ChatFileAccess.debugFailDenialPersistence = true;
      await expectLater(
          ChatFileAccess.resolve(denied), throwsA(isA<FunctionException>()));
      ChatFileAccess.debugFailDenialPersistence = false;
      mode = 'transport';
      final beforeTransport = checks;
      await expectLater(
          ChatFileAccess.resolve(interrupted), throwsA(isA<SocketException>()));
      expect(checks, beforeTransport + 1);
      mode = 'sent';
      final unknown = expectLater(
          ChatFileAccess.resolve(unfinished),
          throwsA(
              anyOf(isA<SocketException>(), isA<ChatFileSessionChanged>())));
      await sent.future.timeout(const Duration(seconds: 5));
      mode = 'stalled';
      final before = checks;
      expect(await ChatFileAccess.readBytes(photo), png);
      await reached.future.timeout(const Duration(seconds: 5));
      final checking = expectLater(
          ChatFileAccess.resolve(plan),
          throwsA(
              anyOf(isA<SocketException>(), isA<ChatFileSessionChanged>())));
      // Drain the file queue before killing the process, without a sleep.
      expect(await cached(plan), bytes);
      if (phase == 'stop') {
        await File('${dir.path}/stop').writeAsString('$pid', flush: true);
        exit(73);
      }
      ChatFileAccess.debugResetProcessMemory();
      pause.complete(false);
      inFlight.completeError(const SocketException('offline'));
      await Future.wait([unknown, checking]);
      expect(checks, before,
          reason: 'No file request can start during loss of contact');
    }
    mode = 'offline';
    final before = checks;
    final offlineImage = await cached(photo);
    expect(offlineImage, png);
    final codec = await ui.instantiateImageCodec(offlineImage!);
    final frame = await codec.getNextFrame();
    expect(frame.image.width, greaterThan(0));
    frame.image.dispose();
    codec.dispose();
    expect(await cached(plan), bytes);
    expect(await cached(interrupted), bytes);
    expect(await cached(renewed), bytes);
    final diskPath = await path(plan);
    expect(diskPath, isNotNull);
    expect(await File(diskPath!).readAsBytes(), bytes);
    expect(await cached(denied), isNull);
    expect(await path(denied), isNull);
    expect(await cached(unfinished), isNull);
    expect(await path(unfinished), isNull);
    expect(
        await ChatFileAccess.readCachedOnly(plan, permit: () => false), isNull);
    expect(checks, before);
    final previousProbes = probes;
    expect(await ChatFileAccess.readBytes(photo), png);
    await expectLater(
        ChatFileAccess.resolve(photo), throwsA(isA<SocketException>()));
    expect(probes, greaterThan(previousProbes));
    expect(checks, before);
    await signInWithFileSession(sdk, uid, otherSid);
    expect(await cached(plan), isNull);
    await signInWithFileSession(sdk, 'another-student', otherSid);
    expect(await path(photo), isNull);
    await signInWithFileSession(sdk, uid, sid);
    mode = 'online';
    final oldDownloads = downloads;
    expect(await ChatFileAccess.resolve(unfinished), unfinished);
    expect(await cached(unfinished), bytes);
    expect(downloads, oldDownloads);
    mode = 'denied';
    await expectLater(
        ChatFileAccess.resolve(photo), throwsA(isA<FunctionException>()));
    ChatFileAccess.debugResetProcessMemory();
    expect(await cached(photo), isNull);
    expect(await cached(denied), isNull);
    expect(await cached(plan), bytes);
    print(
        'PASS offline photo and PDF, refusal, unresolved request, account and session, reconnect. pid=$pid');
  });
}
