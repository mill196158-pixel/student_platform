import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:student_platform/src/config/supabase_config.dart';
import 'package:student_platform/src/core/auth_session_scope.dart';
import 'package:student_platform/src/core/auth_session_scope_host.dart';
import 'package:student_platform/src/core/online_side_effect_barrier.dart';
import 'package:student_platform/src/core/session_capabilities.dart';
import 'package:student_platform/src/ui/chats/core/project_chat_server_cache.dart';
import 'package:student_platform/src/ui/home/cached_home_schedule_reader.dart';
import 'package:student_platform/src/ui/home/home_snapshot_cache.dart';
import 'package:student_platform/src/ui/home/news_image_disk_cache.dart';
import 'package:student_platform/src/ui/info/content_media_service.dart';
import 'package:student_platform/src/ui/navigation/navigation_screen.dart';
import 'package:student_platform/src/ui/profile/profile_feed_service.dart';
import 'package:student_platform/src/ui/profile/profile_screen.dart';
import 'package:student_platform/src/ui/schedule/schedule_month_cache.dart';
import 'package:student_ui/student_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

const _project = SupabaseConfig.url;
const _title = 'Изображение профиля: тестовый баннер';
const _promoColor = Color(0xff1e926a);
const _replacementColor = Color(0xffbd6540);
const _profileName = 'Профиль для проверки баннера';

class _OfflineChats implements ProjectChatServerCache {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SyntheticSocketsOnly extends HttpOverrides {
  int? mediaPort;
  var rejected = 0;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..findProxy = ((uri) {
          if (uri.host == '127.0.0.1' && uri.port == mediaPort) return 'DIRECT';
          rejected++;
          return 'PROXY 127.0.0.1:1';
        });
}

String _session(String owner, String sessionId) {
  String encode(Map<String, Object> value) =>
      base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
  final expires = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600;
  final claims = encode({
    'iss': '$_project/auth/v1',
    'sub': owner,
    'session_id': sessionId,
    'aud': 'authenticated',
    'role': 'authenticated',
    'iat': expires - 3660,
    'exp': expires,
  });
  return jsonEncode({
    'access_token': '${encode({'alg': 'HS256'})}.$claims.fixture',
    'refresh_token': 'fixture-profile-promo',
    'token_type': 'bearer',
    'expires_in': 3600,
    'expires_at': expires,
    'user': {'id': owner, 'aud': 'authenticated', 'created_at': '2026-01-01'},
  });
}

Future<Uint8List> _promoBytes([Color color = _promoColor]) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawColor(color, BlendMode.src);
  final picture = recorder.endRecording();
  final image = await picture.toImage(600, 240);
  try {
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    return png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
  } finally {
    image.dispose();
    picture.dispose();
  }
}

void _cold() {
  PaintingBinding.instance.imageCache.clear();
  PaintingBinding.instance.imageCache.clearLiveImages();
  NewsImageBytesCache.instance.clear();
}

Future<void> _capture(
  WidgetTester tester,
  GlobalKey boundary,
  String name, {
  Finder? card,
  String? expectedHash,
  bool replacement = false,
}) async {
  final paint =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = await paint.toImage(pixelRatio: 1);
  try {
    final docs = await getApplicationDocumentsDirectory();
    final folder = await Directory('${docs.path}/profile-promo-qa').create();
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    await File('${folder.path}/$name.png').writeAsBytes(
      png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
    );
    if (card == null) return;
    expect(
      card.hitTestable(),
      findsOneWidget,
      reason: '$name must already show the actual profile promo',
    );
    final model = tester.widget<StudentProfileFeedCard>(card);
    final bytes = model.imageBytes;
    expect(bytes, isNotNull, reason: '$name needs promo image bytes');
    expect(sha256.convert(bytes!).toString(), expectedHash);
    final raw = find.descendant(of: card, matching: find.byType(RawImage));
    expect(
      tester.widgetList<RawImage>(raw).any((item) => item.image != null),
      isTrue,
      reason: '$name must already have decoded image pixels',
    );

    final bounds = tester.getRect(card);
    final origin = paint.globalToLocal(bounds.topLeft);
    final pixels = (await image.toByteData(
      format: ui.ImageByteFormat.rawRgba,
    ))!;
    var matchingPixels = 0;
    var samples = 0;
    // Sample the top of the full-bleed image, away from the text and corners.
    for (var y = (origin.dy + bounds.height * .15).round();
        y < origin.dy + bounds.height * .35 && y < image.height;
        y += 3) {
      for (var x = (origin.dx + bounds.width * .17).round();
          x < origin.dx + bounds.width * .82 && x < image.width;
          x += 3) {
        if (x < 0 || y < 0) continue;
        final offset = (y * image.width + x) * 4;
        final red = pixels.getUint8(offset);
        final green = pixels.getUint8(offset + 1);
        final blue = pixels.getUint8(offset + 2);
        if (replacement
            ? red > green + 30 && red > blue + 45
            : green > red + 28 && green > blue + 12) {
          matchingPixels++;
        }
        samples++;
      }
    }
    expect(samples, greaterThan(100));
    expect(
      matchingPixels / samples,
      greaterThan(.8),
      reason: '$name must paint the fixture photo, not its fallback',
    );
  } finally {
    image.dispose();
  }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  if (!Platform.isIOS) return;

  final sockets = _SyntheticSocketsOnly();
  setUpAll(() => HttpOverrides.global = sockets);
  tearDownAll(() => HttpOverrides.global = null);

  const cases = [
    'cached-slow-online',
    'cached-offline',
    'empty-cache',
    'legacy-array',
    'ready-before-profile-selection',
    'online-expired-grant',
    'live-replacement-removal',
    'offline-mismatched-owner',
    'offline-expired-grant',
    'revoked-during-prewarm',
  ];
  for (var index = 0; index < cases.length; index++) {
    final mode = cases[index];
    testWidgets('actual iOS profile promo and first visible frame: $mode', (
      tester,
    ) async {
      final replacement = mode == 'live-replacement-removal';
      final mismatched = mode == 'offline-mismatched-owner';
      final offlineExpired = mode == 'offline-expired-grant';
      final onlineExpired = mode == 'online-expired-grant';
      final expired = offlineExpired || onlineExpired;
      final offline = mode == 'cached-offline' || mismatched || offlineExpired;
      final legacy = mode == 'legacy-array';
      final revoked = mode == 'revoked-during-prewarm';
      final readyBeforeSelection = mode == 'ready-before-profile-selection';
      final empty = mode == 'empty-cache' || legacy || readyBeforeSelection || revoked;
      final prepareFromHome = empty || onlineExpired;
      final owner = '82177b25-8dc2-4dc1-9e16-d3797bf6541$index';
      final sessionId = 'b7e0298e-2300-43ec-8a0a-9ead42945c9$index';
      final cardId = 'd9092452-0209-46d8-a510-9eac2d6bc28$index';
      final asset = '2ad75eed-e489-4f33-b6de-0df76b1be72$index';
      final replacementAsset = '2ad75eed-e489-4f33-b6de-0df76b1be82$index';
      final profile = <String, dynamic>{
        'id': owner,
        'name': _profileName,
        'surname': '',
        'university': 'СПбГАСУ',
        'group_name': 'QA-01',
        'avatar_url': null,
      };
      final promo = <String, dynamic>{
        'id': cardId,
        'origin': 'admin',
        'template_key': 'profile_feed_card_v1',
        'schema_version': 2,
        'placement': 'profile_feed',
        'sort_order': 0,
        'payload': {
          'title': _title,
          'subtitle': 'Фотография промобаннера из локального кэша',
          'cta_label': 'Открыть',
          'card_variant': prepareFromHome ? 'image_overlay' : 'image_full',
          'image_asset_id': asset,
        },
      };
      final replacementPromo = <String, dynamic>{
        ...promo,
        'payload': {
          ...promo['payload'] as Map<String, dynamic>,
          'image_asset_id': replacementAsset,
        },
      };
      final about = <String, dynamic>{
        ...promo,
        'id': 'f8bb0452-0209-46d8-a510-9eac2d6bc28$index',
        'sort_order': 1,
        'payload': {
          'title': 'О нас',
          'subtitle': 'Текстовая карточка вторая по порядку',
          'cta_label': 'Открыть',
          'card_variant': 'gradient_text',
        },
      };
      final textThird = <String, dynamic>{
        ...about,
        'id': 'f8bb0452-0209-46d8-a510-9eac2d6bc29$index',
        'sort_order': 2,
        'payload': {
          ...(about['payload'] as Map<String, dynamic>),
          'title': 'Третья карточка',
        },
      };
      expect(ManagedProfileFeedCard.tryParse(promo), isNotNull);
      expect(ManagedProfileFeedCard.tryParse(about), isNotNull);
      expect(ManagedProfileFeedCard.tryParse(textThird), isNotNull);
      var returnedRows = <Map<String, dynamic>>[
        promo,
        if (prepareFromHome) ...[about, textThird],
      ];
      var placementCalls = 0;
      final bytes = await _promoBytes();
      final expectedHash = sha256.convert(bytes).toString();
      final replacementBytes =
          replacement || legacy ? await _promoBytes(_replacementColor) : null;
      final replacementHash = replacementBytes == null
          ? null
          : sha256.convert(replacementBytes).toString();
      final media = prepareFromHome
          ? await HttpServer.bind(InternetAddress.loopbackIPv4, 0)
          : null;
      sockets.mediaPort = media?.port;
      final rejectedAtStart = sockets.rejected;
      final mediaRequested = Completer<void>();
      final mediaSent = Completer<void>();
      final releaseMedia = Completer<void>();
      final releaseGrant = Completer<void>();
      var grantCalls = 0;
      final releaseRpc = Completer<void>();
      final calls = <String>[];
      final mediaPath = '/profile-promo-synthetic.png';
      media?.listen((request) async {
        if (request.uri.path != mediaPath) {
          request.response.statusCode = 404;
          await request.response.close();
          return;
        }
        if (!mediaRequested.isCompleted) mediaRequested.complete();
        await releaseMedia.future;
        request.response.headers.contentType = ContentType('image', 'png');
        request.response.add(bytes);
        await request.response.close();
        if (!mediaSent.isCompleted) mediaSent.complete();
      });
      final localUrl = 'http://127.0.0.1:${media?.port ?? 1}$mediaPath';
      final cacheKey = '$owner|$asset|$cardId|0';
      final replacementKey = '$owner|$replacementAsset|$cardId|0';
      String grant({bool expired = false}) => jsonEncode({
            'signedUrl': localUrl,
            'expiresAt': DateTime.now()
                .add(Duration(hours: expired ? -1 : 1))
                .toUtc()
                .toIso8601String(),
            'mimeType': 'image/png',
          });
      SharedPreferences.setMockInitialValues({
        'user': jsonEncode(profile),
        if (legacy)
          '${ProfileFeedService.keyPrefix}__$owner':
              jsonEncode([replacementPromo]),
        if (!empty)
          '${ProfileFeedService.keyPrefix}__$owner': jsonEncode({
            'owner':
                mismatched ? '82177b25-8dc2-4dc1-9e16-d3797bf65410' : owner,
            'project': _project,
            'rows': [promo],
          }),
        if (!empty) 'content_media_url_v2__$cacheKey': grant(expired: expired),
        if (replacement || legacy)
          'content_media_url_v2__$replacementKey': grant(),
      });
      final directory = await getTemporaryDirectory();
      final root = Directory('${directory.path}/content_media_images_v1');
      final disk = NewsImageDiskCache(rootOverride: () => root);
      final diskKey = NewsImageCacheKey(
        path: 'content-media/$cacheKey',
        version: 'asset-v1',
      );
      final replacementDiskKey = NewsImageCacheKey(
          path: 'content-media/$replacementKey', version: 'asset-v1');
      // The fixture owns only its unique synthetic media keys, not other cache.
      await disk.invalidatePath(diskKey.path);
      if (!empty) await disk.put(diskKey, bytes);
      if (replacementBytes != null) {
        await disk.invalidatePath(replacementDiskKey.path);
        await disk.put(replacementDiskKey, replacementBytes);
      }
      _cold();

      final transport = MockClient((request) async {
        final path = request.url.path;
        calls.add(path);
        http.Response json(Object body) => http.Response(
              jsonEncode(body),
              200,
              request: request,
              headers: {'content-type': 'application/json'},
            );
        if (path == '/functions/v1/content-media') {
          if (prepareFromHome) {
            final body = jsonDecode(request.body) as Map;
            if (body['assetId'] != asset) {
              return http.Response(
                  'No grant for the obsolete fixture asset', 403,
                  request: request);
            }
            grantCalls++;
            if (onlineExpired) await releaseGrant.future;
            return json({
              'signedUrl': localUrl,
              'expiresIn': 3600,
              'mimeType': 'image/png',
            });
          }
          return http.Response(
            'Unexpected synthetic media request',
            503,
            request: request,
          );
        }
        if (path == '/rest/v1/rpc/get_my_content_for_placement') {
          final body = jsonDecode(request.body) as Map;
          if (body['p_placement'] != 'profile_feed') return json([]);
          placementCalls++;
          await releaseRpc.future;
          return json(returnedRows);
        }
        if (path == '/rest/v1/users') return json([profile]);
        return json([]);
      });
      await Supabase.initialize(
        url: _project,
        publishableKey: 'fixture-key',
        httpClient: transport,
        authOptions: const FlutterAuthClientOptions(
          autoRefreshToken: false,
          detectSessionInUri: false,
          localStorage: EmptyLocalStorage(),
        ),
      );
      final client = Supabase.instance.client;
      await client.auth.setInitialSession(_session(owner, sessionId));
      if (!empty) {
        final probe = ContentMediaService(persistBytes: true);
        expect(
          await probe.readCachedBytes(asset, contentVersion: '$cardId|0'),
          expired ? isNull : orderedEquals(bytes),
          reason:
              'Grant expiry controls access to the real disk-backed fixture',
        );
        _cold();
      }
      final scope = AuthSessionScope(
        currentSession: () => client.auth.currentSession,
        authEvents: client.auth.onAuthStateChange,
      );
      await scope.ready.timeout(const Duration(seconds: 3));
      final permitOwner = scope.capture()!;
      final caps = SessionCapabilities(scope);
      expect(
        caps.grant(
          offline
              ? SessionCapabilityMode.cacheOnly
              : SessionCapabilityMode.online,
          caps.beginAuthorization(permitOwner)!,
        ),
        isTrue,
      );
      CachedHomeScheduleReader? reader;
      if (offline) {
        final home = HomeSnapshotCache(
          project: _project,
          authScope: scope,
          currentUserId: () => scope.capture()?.userId,
          sessionGeneration: () => scope.generation,
          sessionIdentity: scope.capture,
        );
        expect(
          await home.write(
            scope: home.captureScope(owner)!,
            section: HomeSnapshotSection.profile,
            items: [profile],
            savedAt: DateTime.now(),
          ),
          isTrue,
        );
        reader = CachedHomeScheduleReader(
          capabilities: caps,
          home: home,
          schedule: ScheduleMonthCache(scope, _project),
        );
      }

      final boundary = GlobalKey();
      final barrier = OnlineSideEffectBarrier(
          ownerIsCurrent: () => scope.isCurrent(permitOwner));
      final active = ValueNotifier(false);
      final revision = ValueNotifier(0);
      final chats = offline ? _OfflineChats() : null;
      final promoCard = find.byWidgetPredicate(
        (widget) =>
            widget is StudentProfileFeedCard && widget.payload.title == _title,
      );
      final profileScreen = find.byType(StudentProfileScreenPreview);
      final hidden = find.byType(
        StudentProfileScreenPreview,
        skipOffstage: false,
      );
      Future<void> until(bool Function() ready, String reason) async {
        final wait = Stopwatch()..start();
        while (!ready() && wait.elapsed < const Duration(seconds: 10)) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(ready(), isTrue, reason: reason);
      }

      Future<void> shot(String phase) => _capture(
            tester,
            boundary,
            '$mode-$phase',
            card: promoCard,
            expectedHash: expectedHash,
          );
      var profileSelections = 0;
      int selectedTab() => tester
          .widget<StudentWorkspaceFrame>(find.byType(StudentWorkspaceFrame))
          .index;
      final carousel = find.byType(StudentProfileFeedCarousel);
      Iterable<String> visibleCardIds() => tester
          .widget<StudentProfileFeedCarousel>(carousel)
          .cards
          .map((item) => item.id);
      void expectFullAuthoredOrder() {
        expect(visibleCardIds(), [cardId, about['id'], textThird['id']]);
        expect(tester.getCenter(promoCard).dx,
            closeTo(tester.getCenter(carousel).dx, 12),
            reason:
                'The decoded first-position promo replaces the interim text at the center');
      }

      Future<double> expectTextWhileImagePending() async {
        await until(
            () => find.text('О нас').hitTestable().evaluate().isNotEmpty,
            'Available authored text cards are shown while image bytes are held');
        expect(visibleCardIds(), [about['id'], textThird['id']]);
        expect(promoCard, findsNothing);
        return tester.getTopLeft(find.text('Учёба')).dy;
      }

      Future<void> go(String tab) async {
        if (tab == 'Профиль') profileSelections++;
        final text = find.text(tab);
        final button = prepareFromHome
            ? find.descendant(of: find.byType(StudentBottomNav), matching: text)
            : text;
        await tester.tap(button);
        await tester.pump();
      }

      try {
        await tester.pumpWidget(
          RepaintBoundary(
            key: boundary,
            child: AuthSessionScopeHost(
              createScope: () => scope,
              child: MaterialApp(
                theme: ProductTheme.build(),
                debugShowCheckedModeBanner: false,
                home: prepareFromHome
                    ? NavigationScreen(onlineBarrier: barrier)
                    : ValueListenableBuilder<bool>(
                        valueListenable: active,
                        builder: (_, visible, profileTab) => Scaffold(
                          body: IndexedStack(
                            index: visible ? 0 : 1,
                            children: [
                              profileTab!,
                              const Center(child: Text('Другой раздел')),
                            ],
                          ),
                          bottomNavigationBar: SafeArea(
                            top: false,
                            child: Row(
                              children: [
                                TextButton(
                                  onPressed: () => active.value = false,
                                  child: const Text('Главная'),
                                ),
                                TextButton(
                                  onPressed: () => active.value = true,
                                  child: const Text('Профиль'),
                                ),
                              ],
                            ),
                          ),
                        ),
                        child: ValueListenableBuilder<int>(
                          valueListenable: revision,
                          builder: (_, stamp, __) => ProfileScreen(
                            key: ValueKey(stamp),
                            activeListenable: active,
                            cachedReader: reader,
                            cachedChats: chats,
                            cachedCapabilities: offline ? caps : null,
                          ),
                        ),
                      ),
              ),
            ),
          ),
        );

        if (prepareFromHome) {
          await until(() => placementCalls > 0,
              'Authorized Profile placement must begin on Home');
          expect(selectedTab(), 0);
          expect(profileScreen, findsNothing);
          expect(profileSelections, 0);
          await _capture(tester, boundary, '$mode-prewarming-home');
          if (revoked) {
            releaseRpc.complete();
            await until(() => mediaRequested.isCompleted,
                'Authorized download is pending while Home stays visible');
            expect(await barrier.closeAndDrain(
                timeout: const Duration(milliseconds: 100)), isTrue);
            releaseMedia.complete();
            await until(() => mediaSent.isCompleted, 'Late media response arrives');
            for (var frame = 0; frame < 6; frame++) {
              await tester.pump(const Duration(milliseconds: 16));
            }
            expect(await disk.peek(diskKey), isNull);
            await go('Профиль');
            expect(promoCard, findsNothing);
            expect(sockets.rejected, rejectedAtStart);
            debugPrint('IOS_PROFILE_PROMO_REVOKED_PREWARM_DRAINS');
            return;
          }
          if (readyBeforeSelection) {
            releaseRpc.complete();
            await until(() => mediaRequested.isCompleted,
                'Media preparation must also begin from Home');
            expect(selectedTab(), 0);
            releaseMedia.complete();
            final hiddenPromo = find.byWidgetPredicate(
                (widget) =>
                    widget is StudentProfileFeedCard &&
                    widget.payload.title == _title,
                skipOffstage: false);
            await until(() => hiddenPromo.evaluate().isNotEmpty,
                'Image is prepared on the hidden Profile');
            expect(selectedTab(), 0);
            expect(profileSelections, 0);
            await go('Профиль');
            expect(selectedTab(), 4);
            await shot('first-profile-ready');
            expectFullAuthoredOrder();
          } else {
            await go('Профиль');
            expect(selectedTab(), 4);
            await until(() => profileScreen.evaluate().isNotEmpty,
                'Profile header does not wait for a cold feed');
            expect(find.text(_profileName), findsOneWidget);
            expect(find.byType(StudentProfileFeedCard), findsNothing,
                reason:
                    'No stale legacy or unauthorized expired banner placeholder');
            await _capture(tester, boundary, '$mode-first-profile-pending');
            releaseRpc.complete();
            late final double studyTop;
            if (onlineExpired) {
              await until(() => grantCalls > 0,
                  'Expired bytes require a renewed authorized media grant');
              studyTop = await expectTextWhileImagePending();
              releaseGrant.complete();
              // On iOS disk-ready bytes may be reused after the renewed grant.
              releaseMedia.complete();
            } else {
              await until(() => mediaRequested.isCompleted,
                  'Authorized placement requests media');
              studyTop = await expectTextWhileImagePending();
              await _capture(tester, boundary, '$mode-image-bytes-pending');
              releaseMedia.complete();
            }
            await until(() => promoCard.evaluate().isNotEmpty,
                'Decoded promo appears on the same open Profile without re-tap');
            await shot('same-profile-decoded');
            expectFullAuthoredOrder();
            expect(
                tester.getTopLeft(find.text('Учёба')).dy, closeTo(studyTop, 1),
                reason:
                    'Inserting the first card does not move the rest of Profile when the carousel already has text');
          }
          expect(profileSelections, 1, reason: 'One real selection only');
          expect(selectedTab(), 4);
          expect(placementCalls, 1,
              reason:
                  'Activation coalesces with the already-running preparation');
          expect(grantCalls, 1);
          final diskCopy = await NewsImageDiskCache(
              memory: NewsImageBytesCache(),
              rootOverride: () => root).peek(diskKey);
          expect(diskCopy, orderedEquals(bytes));
          debugPrint(
              'IOS_PROFILE_PROMO_PREWARMS_FROM_HOME_AND_SHOWS_WITHOUT_RETAP $mode');
        } else if (mismatched || offlineExpired) {
          await until(() => hidden.evaluate().isNotEmpty,
              'Valid cached owner profile is ready');
          await go('Профиль');
          expect(find.text(_profileName), findsOneWidget);
          expect(find.byType(StudentProfileFeedCard), findsNothing,
              reason:
                  'A mismatched owner or expired media grant cannot display a banner');
          expect(calls, isEmpty);
          await _capture(tester, boundary, '$mode-unavailable');
        } else if (replacement) {
          await until(() => hidden.evaluate().isNotEmpty,
              'Saved old placement is ready');
          await go('Профиль');
          await shot('old-visible');
          await until(() => placementCalls > 0,
              'Initial automatic metadata request is in flight');
          final prefs = await SharedPreferences.getInstance();
          final placementKey = '${ProfileFeedService.keyPrefix}__$owner';
          returnedRows = [
            {...promo, 'priority': 11}
          ];
          releaseRpc.complete();
          await until(
              () =>
                  prefs.getString(placementKey)?.contains('"priority":11') ==
                  true,
              'Initial automatic request confirms the existing placement');
          for (var frame = 0; frame < 6; frame++) {
            await tester.pump(const Duration(milliseconds: 16));
          }
          final callsBeforeReplacement = placementCalls;
          returnedRows = [replacementPromo];
          await tester.tap(find.byTooltip('Обновить'));
          await until(() {
            if (placementCalls <= callsBeforeReplacement) return false;
            final items = tester.widgetList<StudentProfileFeedCard>(promoCard);
            return items.any((card) =>
                card.imageBytes != null &&
                sha256.convert(card.imageBytes!).toString() == replacementHash);
          }, 'An explicit refresh replaces the same card asset during this visit');
          await _capture(tester, boundary, '$mode-replaced',
              card: promoCard,
              expectedHash: replacementHash,
              replacement: true);
          final callsBeforeRemoval = placementCalls;
          returnedRows = [];
          await tester.tap(find.byTooltip('Обновить'));
          await until(
              () =>
                  placementCalls > callsBeforeRemoval &&
                  promoCard.evaluate().isEmpty,
              'Confirmed empty placement removes the existing card immediately');
          expect(find.text(_profileName), findsOneWidget);
          await _capture(tester, boundary, '$mode-removed');
          await go('Главная');
          await go('Профиль');
          expect(promoCard, findsNothing);
          expect(calls, isNot(contains('/functions/v1/content-media')));
        } else {
          await until(
            () => hidden.evaluate().isNotEmpty,
            'Cached profile can prewarm in another tab',
          );
          await go('Профиль');
          expect(find.text(_profileName), findsOneWidget);
          await shot('first-visible');
          await go('Главная');
          expect(find.text('Другой раздел'), findsOneWidget);
          await go('Профиль');
          await shot('tab-return');

          // A new State with empty Flutter/global image memory must read disk.
          await go('Главная');
          _cold();
          revision.value++;
          await tester.pump();
          await until(
            () => hidden.evaluate().isNotEmpty,
            'Cold reconstructed profile is ready',
          );
          await go('Профиль');
          await shot('cold-return');
          expect(releaseRpc.isCompleted, isFalse);
          if (offline) {
            expect(calls, isEmpty);
            caps.block();
            await tester.pump();
            expect(promoCard, findsNothing);
          } else {
            expect(calls, isNot(contains('/functions/v1/content-media')));
            expect(
              calls,
              contains('/rest/v1/rpc/get_my_content_for_placement'),
            );
          }
        }
        expect(
          sockets.rejected,
          rejectedAtStart,
          reason: 'Test must not attempt a production socket',
        );
        debugPrint('IOS_PROFILE_PROMO_FIRST_VISIBLE_OK $mode');
      } finally {
        barrier.close();
        await tester.pumpWidget(const SizedBox.shrink());
        if (!releaseGrant.isCompleted) releaseGrant.complete();
        if (!releaseMedia.isCompleted) releaseMedia.complete();
        if (!releaseRpc.isCompleted) releaseRpc.complete();
        active.dispose();
        revision.dispose();
        caps.dispose();
        await Supabase.instance.dispose();
        await media?.close(force: true);
        await NewsImageDiskCache(
          rootOverride: () => root,
        ).invalidatePath(diskKey.path);
        if (replacement || legacy)
          await NewsImageDiskCache(rootOverride: () => root)
              .invalidatePath(replacementDiskKey.path);
        transport.close();
      }
    });
  }
}
