import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show ValueListenable, mapEquals;
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:student_platform/router_observer.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'package:student_ui/student_ui.dart';

import 'package:student_platform/src/core/app_connection_status.dart';
import 'package:student_platform/src/core/auth_session.dart';
import 'package:student_platform/src/core/auth_session_scope.dart';
import 'package:student_platform/src/core/auth_session_scope_host.dart';
import 'package:student_platform/src/core/legacy_user_cache.dart';
import 'package:student_platform/src/core/online_side_effect_barrier.dart';
import 'package:student_platform/src/config/supabase_config.dart';
import 'package:student_platform/src/services/auth_service.dart';
import 'package:student_platform/src/ui/chats/my_chats_screen.dart';
import 'package:student_platform/src/ui/home/cached_home_schedule_reader.dart';
import 'package:student_platform/src/ui/home/home_snapshot_cache.dart';
import 'package:student_platform/src/ui/chats/core/project_chat_server_cache.dart';
import 'package:student_platform/src/core/session_capabilities.dart';
import 'package:student_platform/src/ui/friends/my_friends_screen.dart';
import 'package:student_platform/src/ui/content/content_nav_executor.dart';
import 'package:student_platform/src/ui/info/content_media_service.dart';
import 'package:student_platform/src/ui/profile/profile_feed_service.dart';
import 'package:student_platform/src/ui/profile/cache_diagnostics_screen.dart';
import 'package:student_platform/src/ui/profile/edit_profile_screen.dart';
import 'package:student_platform/src/ui/profile/profile_card_media_loader.dart';
import 'package:student_platform/src/ui/profile/profile_avatar_image.dart';
import 'package:student_platform/src/ui/profile/my_reviews_screen.dart';

class ProfileScreen extends StatefulWidget {
  final ValueListenable<bool>? activeListenable;
  const ProfileScreen(
      {super.key,
      this.activeListenable,
      this.onlineBarrier,
      this.cachedReader,
      this.cachedChats,
      this.cachedCapabilities});
  final OnlineSideEffectBarrier? onlineBarrier;
  final CachedHomeScheduleReader? cachedReader;
  final ProjectChatServerCache? cachedChats;
  final SessionCapabilities? cachedCapabilities;

  @override
  State<ProfileScreen> createState() => _ProfileScreenState();
}

class _ProfileScreenState extends State<ProfileScreen>
    with WidgetsBindingObserver, RouteAware {
  // ----- state -----
  Map<String, dynamic>? _user;
  bool _loading = true;
  bool _cachedUnavailable = false;
  int _cachedProfileGeneration = 0;
  Uint8List? _cachedAvatar;
  ImageProvider? _onlineAvatar;
  String? _onlineOwner;
  int _onlineProfileGeneration = 0;
  int _headerRevision = 0;
  AuthSessionScope? _profileScope;
  int? _scopeGeneration;
  Future<void>? _localHeader;
  StreamSubscription<AuthState>? _authChanges;
  bool _boundaryInvalidated = false;
  final _cachedBoundaryEnd = Completer<void>();
  bool get _cacheOnly =>
      widget.cachedReader != null ||
      widget.cachedChats != null ||
      widget.cachedCapabilities != null;

  // ----- deps -----
  final SupabaseClient _sb = Supabase.instance.client;
  final ProfileFeedService _feedService = ProfileFeedService();
  final ContentMediaService _contentMedia =
      ContentMediaService(persistBytes: true);
  ProfileFeedLoadResult _feed =
      const ProfileFeedLoadResult(intentionallyEmpty: true);
  final Set<String> _recordedFeedImpressions = {};
  int _feedLoadGeneration = 0;
  Future<void>? _feedRefresh;
  AuthOperationScope? _feedIdentity;
  DateTime? _preparedWhileHiddenAt;
  bool _placementConfirmed = false;
  String? _visibleCarouselCardId;
  Future<void>? _localFeed;
  Timer? _feedExpiryTimer;
  final _mediaExpiry = Expando<DateTime>();

  // ----- badges -----
  int _friendsCount = 0; // (сейчас не рисуем, но оставил)
  int _requestsCount = 0; // бейдж "Заявки"
  int _unreadTotal = 0; // бейдж "Сообщения"

  // ----- polling -----
  Timer? _pollTimer;
  static const Duration _pollEvery = Duration(seconds: 20);
  AppConnectionStatus? _connection;
  bool _watchingConnection = false;
  bool _pollInFlight = false;
  bool _repollPending = false;
  DateTime? _lastPollStartedAt;

  // ----- visibility gate -----
  bool _wasVisible = false;
  bool _editingProfile = false;

  // chat ids для суммирования unread

  String? get _uid => _sb.auth.currentUser?.id;

  // ——— helpers for logs ———
  String _ts() => DateTime.now().toIso8601String().substring(11, 23);

  @override
  void initState() {
    super.initState();
    if (_cacheOnly) {
      widget.cachedReader?.accessChanges.addListener(_onCachedAccessChanged);
      if (!identical(widget.cachedCapabilities, widget.cachedReader?.accessChanges)) {
        widget.cachedCapabilities?.addListener(_onCachedAccessChanged);
      }
      CachedHomeScheduleReader.homeRefreshFor(widget.cachedReader)
          ?.addListener(_onCachedProfileRefresh);
      unawaited(_loadCachedProfile());
      return;
    }
    _onlineOwner = _sb.auth.currentUser?.id;
    _authChanges = _sb.auth.onAuthStateChange.listen(
      (_) => _onOnlineOwnerChanged(),
      // Session/admission owners handle auth errors. This subscriber only
      // synchronizes the displayed owner and must not emit an uncaught error.
      onError: (Object _, StackTrace __) => _onOnlineOwnerChanged(),
    );
    WidgetsBinding.instance.addObserver(this);
    // слушаем активность от родителя
    widget.activeListenable?.addListener(_onActiveChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _cacheOnly || _boundaryInvalidated) return;
      unawaited(_warmLocalHeader());
      if (widget.activeListenable?.value == false) unawaited(_refreshFeed());
      _onActiveChanged();
    });
  }

  Future<void> _refreshFeed({bool supersede = false}) {
    final pending = _feedRefresh;
    final identity = _feedIdentity;
    if (!supersede && pending != null &&
        (identity == null || _profileScope?.isCurrent(identity) == true)) {
      return pending;
    }
    final barrier = widget.onlineBarrier;
    if (barrier?.isOpen == false) return Future.value();
    final generation = ++_feedLoadGeneration;
    _feedIdentity = null;
    // These are fenced reads. A stalled download must not hold the online
    // barrier open while the app switches to its offline workspace.
    final request = _loadFeed(generation, barrier);
    _feedRefresh = request;
    return request.whenComplete(() {
      if (identical(_feedRefresh, request)) _feedRefresh = null;
    });
  }

  Future<void> _loadFeed(int generation, OnlineSideEffectBarrier? barrier) async {
    final owner = _onlineOwner;
    final ownerGeneration = _onlineProfileGeneration;
    final scope = _profileScope;
    if (owner == null) return;
    bool sameBoundary() => _isOnlineProfileCurrent(owner, ownerGeneration) &&
        generation == _feedLoadGeneration &&
        identical(barrier, widget.onlineBarrier) &&
        barrier?.isOpen != false;
    if (scope != null) await scope.ready;
    if (!sameBoundary()) return;
    // Let authorized disk media win a normal cold opening, without coupling
    // the tab or the rest of the header to network work.
    await _warmLocalFeed().timeout(const Duration(milliseconds: 250),
        onTimeout: () {});
    final identity = scope?.capture();
    bool current() => sameBoundary() &&
        (scope == null || (identity != null && scope.isCurrent(identity)));
    if (!current()) return;
    _feedIdentity = identity;
    var acceptingResponse = true;
    try {
      final fresh = await _feedService
          .load(isCurrent: () => current() && acceptingResponse)
          .timeout(const Duration(seconds: 12), onTimeout: () {
        acceptingResponse = false;
        throw TimeoutException('Profile placement refresh');
      });
      if (!current()) return;
      if (fresh.rpcUnavailable) return;

      _placementConfirmed = true;
      if (fresh.cards.isEmpty) {
        _publishFeed(fresh);
        if (!_wasVisible) _preparedWhileHiddenAt = DateTime.now();
        return;
      }

      // Keep decoded media only when the server still returns the same asset.
      // A removed placement or replaced asset must disappear immediately.
      final previous = {for (final card in _feed.cards) card.id: card};
      final candidates = [
        for (final card in fresh.cards)
          _reuseFeedMedia(card, previous[card.id]),
      ];
      void publish() {
        if (current()) {
          _publishFeed(ProfileFeedLoadResult(cards: List.of(candidates)));
        }
      }

      publish();
      await _prepareFeedCards(
        candidates,
        network: true,
        current: current,
        onUpdate: publish,
      );
      if (current() && !_wasVisible &&
          readyProfileFeedCards(candidates).length == candidates.length) {
        _preparedWhileHiddenAt = DateTime.now();
      }
    } catch (error) {
      if (!current()) return;
      if (ProfileFeedService.isAccessDenied(error)) {
        _placementConfirmed = true;
        _publishFeed(const ProfileFeedLoadResult(intentionallyEmpty: true));
      }
      debugPrint('[profile] feed refresh failed: ${error.runtimeType}');
    }
  }

  ManagedProfileFeedCard _reuseFeedMedia(
    ManagedProfileFeedCard next,
    ManagedProfileFeedCard? previous,
  ) {
    if (previous == null) return next;
    final image =
        next.payload.imageAssetId == previous.payload.imageAssetId &&
            _hasValidMedia(previous.imageBytes)
        ? previous.imageBytes
        : null;
    final icon =
        next.payload.iconAssetId == previous.payload.iconAssetId &&
            _hasValidMedia(previous.iconBytes)
        ? previous.iconBytes
        : null;
    return next.copyWith(imageBytes: image, iconBytes: icon);
  }

  Future<void> _warmLocalFeed() => _localFeed ??= _loadLocalFeed();

  Future<void> _loadLocalFeed() async {
    final owner = _onlineOwner;
    final generation = _onlineProfileGeneration;
    final scope = _profileScope;
    if (owner == null) return;
    if (scope != null) await scope.ready;
    final identity = scope?.capture();
    bool current() =>
        _isOnlineProfileCurrent(owner, generation) &&
        !_placementConfirmed &&
        (scope == null || (identity != null && scope.isCurrent(identity)));
    if (!current()) return;
    final feed = await _readLocalFeed(current);
    if (!current()) return;
    if (feed.cards.isNotEmpty) _publishFeed(feed);
  }

  Future<ProfileFeedLoadResult> _readLocalFeed(bool Function() current) async {
    final saved = await _feedService.loadCached(isCurrent: current);
    final candidates = saved.cards.toList();
    await _prepareFeedCards(candidates, network: false, current: current);
    final prepared = readyProfileFeedCards(candidates);
    return prepared.isEmpty
        ? const ProfileFeedLoadResult(intentionallyEmpty: true)
        : ProfileFeedLoadResult(cards: prepared);
  }

  Future<void> _prepareFeedCards(
    List<ManagedProfileFeedCard> cards, {
    required bool network,
    required bool Function() current,
    VoidCallback? onUpdate,
  }) async {
    Future<Uint8List?> prepare(String id, String version) async {
      if (!current()) return null;
      var saved = await _contentMedia.readCachedImage(
        id,
        contentVersion: version,
      );
      if (saved == null && network && current()) {
        await _contentMedia.fetchBytes(id,
            contentVersion: version, isCurrent: current);
        if (current()) {
          saved = await _contentMedia.readCachedImage(
            id,
            contentVersion: version,
          );
        }
      }
      if (saved == null || !current()) return null;
      var decoded = true;
      await precacheImage(
        MemoryImage(saved.bytes),
        context,
        onError: (_, __) => decoded = false,
      ).timeout(const Duration(seconds: 2), onTimeout: () => decoded = false);
      if (!decoded || !current() || !saved.expiresAt.isAfter(DateTime.now())) {
        return null;
      }
      _mediaExpiry[saved.bytes] = saved.expiresAt;
      return saved.bytes;
    }

    Future<void> prepareCard(int index) => hydrateProfileCardMedia(
      cards[index],
      fetch: prepare,
      onUpdate: (card) {
        if (!current()) return;
        cards[index] = card;
        onUpdate?.call();
      },
    );

    for (var start = 0; current() && start < cards.length; start += 2) {
      await Future.wait([
        for (var i = start; i < cards.length && i < start + 2; i++)
          prepareCard(i),
      ]);
    }
  }

  bool _hasValidMedia(Uint8List? bytes) =>
      bytes != null && (_mediaExpiry[bytes]?.isAfter(DateTime.now()) ?? false);

  List<ManagedProfileFeedCard> get _visibleFeedCards {
    final now = DateTime.now();
    final cards = [
      for (final card in _feed.displayCards)
        if ((card.endsAt?.isAfter(now) ?? true) &&
            (card.imageBytes == null || _hasValidMedia(card.imageBytes)))
          _hasValidMedia(card.iconBytes)
              ? card
              : card.copyWith(clearIconBytes: true),
    ];
    return readyProfileFeedCards(cards);
  }

  void _publishFeed(ProfileFeedLoadResult feed) {
    setState(() => _feed = feed);
    _scheduleFeedExpiry();
  }

  void _scheduleFeedExpiry() {
    _feedExpiryTimer?.cancel();
    final now = DateTime.now();
    DateTime? first;
    for (final card in _feed.cards) {
      for (final expiry in [
        card.endsAt,
        if (card.imageBytes case final bytes?) _mediaExpiry[bytes],
        if (card.iconBytes case final bytes?) _mediaExpiry[bytes],
      ]) {
        if (expiry != null &&
            expiry.isAfter(now) &&
            (first == null || expiry.isBefore(first))) {
          first = expiry;
        }
      }
    }
    if (first != null) {
      _feedExpiryTimer = Timer(first.difference(now), () {
        if (!mounted) return;
        setState(() {});
        _scheduleFeedExpiry();
      });
    }
  }

  void _recordVisibleFeedImpression(ManagedProfileFeedCard card) {
    _visibleCarouselCardId = card.id;
    if (_cacheOnly || _boundaryInvalidated || !mounted ||
        widget.onlineBarrier?.isOpen == false || _connection?.value == false) return;
    if (!(widget.activeListenable?.value ?? true) ||
        ModalRoute.of(context)?.isCurrent == false) return;
    if (_feed.isDemoFallback || _feed.hideFeed || _feed.showLoadError) return;
    if (!_isVisibleFeedCard(card)) return;
    if (card.showDemoBadge || card.id.startsWith('demo-')) return;
    if (!_recordedFeedImpressions.add(card.id)) return;
    unawaited(_feedService.recordEvent(card.id, 'impression'));
  }

  Future<void> _onManagedFeedTap(ManagedProfileFeedCard card) async {
    final owner = _onlineOwner;
    final generation = _onlineProfileGeneration;
    bool current() => owner != null && _isOnlineProfileCurrent(owner, generation) &&
        widget.onlineBarrier?.isOpen != false && _connection?.value != false;
    if (_connection?.value == false) {
      _explainOfflineProfileAction();
      return;
    }
    if (!current() || !_isVisibleFeedCard(card)) return;
    if (!card.showDemoBadge && !card.id.startsWith('demo-')) {
      await _feedService.recordEvent(card.id, 'click');
    }
    if (!current()) return;
    final payload = _visibleFeedCards
        .where((candidate) => candidate.id == card.id).firstOrNull?.payload;
    if (payload == null || payload.ctaRoute != card.payload.ctaRoute ||
        payload.ctaUrl != card.payload.ctaUrl ||
        !mapEquals(payload.action, card.payload.action)) return;
    final intent = ContentNavResolver.resolve(
      action: payload.action,
      ctaRoute: payload.ctaRoute,
      ctaUrl: payload.ctaUrl,
    );
    if (!mounted) return;
    if (intent is ContentNavNone) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(payload.title)),
      );
      return;
    }
    await const ContentNavExecutor().execute(
      context,
      intent,
      onUnavailable: () {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Контент недоступен')),
        );
      },
      onDisabled: () {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Действие недоступно')),
        );
      },
    );
  }

  bool _isVisibleFeedCard(ManagedProfileFeedCard card) =>
      _visibleFeedCards.any((candidate) => candidate.id == card.id &&
          identical(candidate.payload, card.payload));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_cacheOnly || _boundaryInvalidated) return;
    final connection = AppConnectionStatusHost.maybeOf(context);
    if (!identical(connection, _connection)) {
      _stopWatchingConnection();
      _connection = connection;
    }
    _profileScope = AuthSessionScopeHost.maybeOf(context);
    _onOnlineOwnerChanged();
    _syncConnectionWatcher();
    final route = ModalRoute.of(context);
    if (route is PageRoute) {
      routeObserver.subscribe(this, route);
    }
  }

  @override
  void dispose() {
    if (!_cachedBoundaryEnd.isCompleted) _cachedBoundaryEnd.complete();
    widget.cachedReader?.accessChanges.removeListener(_onCachedAccessChanged);
    widget.cachedCapabilities?.removeListener(_onCachedAccessChanged);
    CachedHomeScheduleReader.homeRefreshFor(widget.cachedReader)
        ?.removeListener(_onCachedProfileRefresh);
    unawaited(_authChanges?.cancel());
    widget.activeListenable?.removeListener(_onActiveChanged);
    routeObserver.unsubscribe(this);
    WidgetsBinding.instance.removeObserver(this);
    _stopWatchingConnection();
    _stopPolling();
    _feedExpiryTimer?.cancel();
    super.dispose();
  }

  // ===== RouteAware callbacks =====
  @override
  void didPush() {
    debugPrint('${_ts()} [Profile] didPush -> start polling');
    _syncConnectionWatcher();
    _onActiveChanged();
  }

  @override
  void didPopNext() {
    debugPrint('${_ts()} [Profile] didPopNext -> resume polling');
    _syncConnectionWatcher();
    _onActiveChanged();
  }

  @override
  void didPushNext() {
    debugPrint('${_ts()} [Profile] didPushNext -> stop polling');
    _wasVisible = false;
    _stopWatchingConnection();
    _stopPolling();
  }

  @override
  void didPop() {
    debugPrint('${_ts()} [Profile] didPop -> stop polling');
    _wasVisible = false;
    _stopWatchingConnection();
    _stopPolling();
  }

  // ===== lifecycle =====
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_cacheOnly || _boundaryInvalidated) return;
    if (state == AppLifecycleState.resumed) {
      _syncConnectionWatcher();
      if (_watchingConnection) unawaited(_connection?.refresh());
      setState(() {});
      _onActiveChanged();
    } else {
      debugPrint(
          '${_ts()} [Profile] lifecycle -> $state (stop polling)');
      _wasVisible = false;
      _stopWatchingConnection();
      _stopPolling();
    }
  }

  Future<void> _warmLocalHeader() => _localHeader ??= _loadLocal();

  bool get _isVisible =>
      (widget.activeListenable?.value ?? true) &&
      (ModalRoute.of(context)?.isCurrent ?? true);

  void _onActiveChanged() {
    if (!mounted || _cacheOnly || _boundaryInvalidated || _editingProfile) return;
    final active = _isVisible;
    if (active == _wasVisible) return;
    _wasVisible = active;
    if (!active) {
      _stopPolling();
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_wasVisible) return;
      final id = _visibleCarouselCardId;
      final card = _visibleFeedCards.where((card) => card.id == id).firstOrNull;
      if (card != null) _recordVisibleFeedImpression(card);
    });
    _startPolling();
    unawaited(_refreshVisibleProfile());
  }

  Future<void> _refreshVisibleProfile() async {
    final owner = _onlineOwner;
    final generation = _onlineProfileGeneration;
    await _warmLocalHeader();
    if (owner == null || !_isOnlineProfileCurrent(owner, generation) ||
        !_wasVisible) return;
    final prepared = _preparedWhileHiddenAt;
    _preparedWhileHiddenAt = null;
    await _refreshFromServer(
        feedPrepared: prepared != null &&
            DateTime.now().difference(prepared) < const Duration(seconds: 10));
  }

  void _onOnlineOwnerChanged() {
    if (!mounted || _cacheOnly || _boundaryInvalidated) return;
    final scope = _profileScope;
    final owner = scope?.logoutFenced == true ? null : _uid;
    final scopeGeneration = scope?.generation;
    if (owner == _onlineOwner && scopeGeneration == _scopeGeneration) return;
    _onlineOwner = owner;
    _scopeGeneration = scopeGeneration;
    _onlineProfileGeneration++;
    _headerRevision++;
    _localHeader = null;
    _localFeed = null;
    _placementConfirmed = false;
    _preparedWhileHiddenAt = null;
    _visibleCarouselCardId = null;
    _feedExpiryTimer?.cancel();
    _lastPollStartedAt = null;
    _feedLoadGeneration++;
    _feedRefresh = null;
    _recordedFeedImpressions.clear();
    _stopWatchingConnection();
    _stopPolling();
    setState(() {
      _user = null;
      _onlineAvatar = null;
      _feed = const ProfileFeedLoadResult(intentionallyEmpty: true);
      _friendsCount = _requestsCount = _unreadTotal = 0;
      _loading = owner != null;
    });
    if (owner != null) {
      _syncConnectionWatcher();
      unawaited(_warmLocalHeader());
      if (widget.activeListenable?.value == false) unawaited(_refreshFeed());
      if (_wasVisible) {
        _startPolling();
        unawaited(_refreshVisibleProfile());
      }
    }
  }

  bool _isOnlineProfileCurrent(String owner, int generation) =>
      mounted &&
      !_cacheOnly &&
      !_boundaryInvalidated &&
      generation == _onlineProfileGeneration &&
      _profileScope?.logoutFenced != true &&
      _profileScope?.generation == _scopeGeneration &&
      _uid == owner;

  HomeSnapshotCache? _profileSnapshots(AuthSessionScope? scope) {
    if (scope == null) return null;
    return HomeSnapshotCache(
      project: SupabaseConfig.url,
      authScope: scope,
      currentUserId: () => scope.capture()?.userId,
      sessionGeneration: () => scope.generation,
      sessionIdentity: scope.capture,
    );
  }

  String _avatarUrl(Map<String, dynamic>? profile) {
    final url = profile?['avatar_url'];
    return url is String ? url.trim() : '';
  }

  Future<bool> _prepareAvatar(ImageProvider provider,
      bool Function() current,
      {Duration budget = const Duration(milliseconds: 850)}) async {
    if (!current()) return false;
    var decoded = true;
    await precacheImage(provider, context, onError: (_, __) => decoded = false)
        .timeout(budget, onTimeout: () {
      decoded = false;
    });
    return decoded && current();
  }

  Future<Uint8List?> _readySavedAvatar(String owner, String url,
      bool Function() current) async {
    if (url.isEmpty || !current()) return null;
    final bytes = await readSavedProfileAvatar(owner, url, isCurrent: current)
        .timeout(const Duration(milliseconds: 850), onTimeout: () => null);
    if (bytes == null || !current()) return null;
    return await _prepareAvatar(MemoryImage(bytes), current) ? bytes : null;
  }

  Future<void> _loadLocal() async {
    final owner = _onlineOwner;
    if (owner == null) return;
    final localFeed = _warmLocalFeed();
    final generation = _onlineProfileGeneration;
    final revision = ++_headerRevision;
    final scope = _profileScope;
    bool current() => _isOnlineProfileCurrent(owner, generation) &&
        revision == _headerRevision;
    try {
      if (scope != null) await scope.ready;
      if (!current() || (scope != null && scope.capture()?.userId != owner)) return;
      final cached = await LegacyUserCache.read(
          currentSession: () => _sb.auth.currentSession);
      if (!current()) return;
      final saved = cached == null
          ? await _profileSnapshots(scope)
              ?.read(owner, HomeSnapshotSection.profile)
              .timeout(const Duration(milliseconds: 850), onTimeout: () => null)
          : null;
      final candidate = cached ?? saved?.items.singleOrNull;
      if (!current() || candidate?['id'] != owner || candidate == null) return;
      final url = _avatarUrl(candidate);
      final provider = _user?['id'] == owner && _avatarUrl(_user) == url &&
              _onlineAvatar != null
          ? _onlineAvatar
          : switch (await _readySavedAvatar(owner, url, current)) {
              final bytes? => MemoryImage(bytes),
              null => null,
            };
      // The same local preload runs while Home is visible. Bound the local
      // I/O budget for immediate taps and do not wait for the network.
      await localFeed.timeout(const Duration(milliseconds: 250),
          onTimeout: () {});
      if (!current()) return;
      setState(() {
        _user = candidate;
        _onlineAvatar = provider;
        _loading = false;
      });
    } catch (_) {
      // A malformed or unavailable local profile must not break navigation.
    } finally {
      if (current() && _loading) setState(() => _loading = false);
    }
  }

  // ===== session keep-alive (без realtime) =====
  Future<void> _ensureSession() async {
    final owner = _onlineOwner;
    if (owner == null || !_isOnlineProfileCurrent(owner, _onlineProfileGeneration)) return;
    try {
      await AuthSession.ensureFreshSession(_sb);
    } catch (e) {
      debugPrint('${_ts()} [Profile] ensureSession error: $e');
    }
  }

  // ===== polling =====
  void _startPolling() {
    final owner = _onlineOwner;
    if (owner == null || !_isOnlineProfileCurrent(owner, _onlineProfileGeneration)) return;
    if (_pollTimer != null) return; // уже запущен
    _pollTimer = Timer.periodic(_pollEvery, (_) {
      debugPrint('${_ts()} [Profile] tick');
      // ignore: discarded_futures
      _pollOnce();
    });
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  void _syncConnectionWatcher() {
    final owner = _onlineOwner;
    final connection = _connection;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (connection == null ||
        owner == null ||
        !_isOnlineProfileCurrent(owner, _onlineProfileGeneration) ||
        (lifecycle != null && lifecycle != AppLifecycleState.resumed) ||
        ModalRoute.isCurrentOf(context) == false) {
      _stopWatchingConnection();
      return;
    }
    if (_watchingConnection) return;
    // The workspace remains mounted on tab changes. Keep reachability current
    // while other tabs are shown, without polling profile data offstage.
    _watchingConnection = true;
    connection.addListener(_onConnectionChanged);
  }

  void _stopWatchingConnection() {
    if (!_watchingConnection) return;
    _watchingConnection = false;
    _connection?.removeListener(_onConnectionChanged);
  }

  void _onConnectionChanged() {
    if (mounted && _watchingConnection) setState(() {});
  }

  String? _customStatusLabel(Object? value) {
    if (value is! String) return null;
    final status = value.trim();
    return const {'', 'онлайн', 'офлайн', 'не в сети', 'online', 'offline'}
            .contains(status.toLowerCase())
        ? null
        : status;
  }

  String? get _connectionLabel {
    final connection = _connection;
    if (connection == null) return null;
    return switch (connection.value) {
      true => 'Онлайн',
      false => 'Офлайн',
      null => '',
    };
  }

  Future<void> _pollOnce() async {
    if (_connection?.value == false) return;
    final id = _onlineOwner;
    final generation = _onlineProfileGeneration;
    if (id == null || !_isOnlineProfileCurrent(id, generation)) return;
    final now = DateTime.now();
    final lastStartedAt = _lastPollStartedAt;
    if (lastStartedAt != null &&
        now.difference(lastStartedAt) < const Duration(seconds: 2)) {
      return;
    }
    if (_pollInFlight) {
      _repollPending = true;
      return;
    }
    _lastPollStartedAt = now;
    _pollInFlight = true;
    debugPrint('${_ts()} [Profile] pollOnce begin');
    try {
      // не обновляем сессию на каждом тике — это медленно

      // параллельно тянем счётчики друзей/заявок и суммарные непрочитанные
      final friendsAndReqF = _fetchFriendsAndRequests(id);
      final unreadF = _fetchUnreadTotal();

      final fr = await friendsAndReqF;
      final ut = await unreadF;

      if (!_isOnlineProfileCurrent(id, generation)) return;

      final (fc, rc) = fr;
      final newFriends = fc ?? 0;
      final newReq = rc ?? 0;
      final newUnread = ut ?? 0;
      if (newFriends != _friendsCount ||
          newReq != _requestsCount ||
          newUnread != _unreadTotal) {
        setState(() {
          _friendsCount = newFriends;
          _requestsCount = newReq;
          _unreadTotal = newUnread;
        });
      }
    } catch (e) {
      debugPrint('${_ts()} [Profile] pollOnce error: $e');
    } finally {
      debugPrint('${_ts()} [Profile] pollOnce end');
      _pollInFlight = false;
      if (_repollPending) {
        _repollPending = false;
        // ignore: discarded_futures
        _pollOnce();
      }
    }
  }

  // безопасное преобразование значений из RPC к int
  int _asInt(dynamic v) {
    if (v is int) return v;
    if (v is double) return v.toInt();
    if (v is String) return int.tryParse(v) ?? 0;
    return 0;
  }

  // friends + requests via RPC
  Future<(int?, int?)> _fetchFriendsAndRequests(String userId) async {
    try {
      final res = await _sb.rpc('get_profile_counters',
          params: {'p_uid': userId}).timeout(const Duration(seconds: 30));
      debugPrint(
          '${_ts()} [Counters] rpc=get_profile_counters -> ${res.runtimeType} $res');

      int friends = 0;
      int requests = 0;

      if (res is List && res.isNotEmpty) {
        final m = Map<String, dynamic>.from(res.first as Map);
        friends = _asInt(m['friends_count']);
        requests = _asInt(m['requests_count']);
      } else if (res is Map) {
        final m = Map<String, dynamic>.from(res);
        friends = _asInt(m['friends_count']);
        requests = _asInt(m['requests_count']);
      }

      return (friends, requests);
    } catch (e) {
      debugPrint('${_ts()} [Counters] error: $e');
      return (null, null);
    }
  }

  // unread (сумма по всем main chat’ам)
  Future<int?> _fetchUnreadTotal() async {
    try {
      final res =
          await _sb.rpc('unread_total').timeout(const Duration(seconds: 30));
      if (res is int) return res;
      if (res is num) return res.toInt();
      if (res is Map) {
        final m = Map<String, dynamic>.from(res);
        final key = m.keys.firstWhere(
          (k) => k.contains('unread'),
          orElse: () => m.keys.first,
        );
        return _asInt(m[key]);
      }
      if (res is List && res.isNotEmpty) {
        final m = Map<String, dynamic>.from(res.first as Map);
        final key = m.keys.firstWhere(
          (k) => k.contains('unread'),
          orElse: () => m.keys.first,
        );
        return _asInt(m[key]);
      }
      return 0;
    } catch (e) {
      debugPrint('${_ts()} [UnreadTotal] error: $e');
      return null;
    }
  }

  // realtime disabled — polling only

  // ===== ручной refresh =====
  Future<void> _refreshHeader() async {
    final id = _onlineOwner;
    if (id == null) return;
    final generation = _onlineProfileGeneration;
    final revision = ++_headerRevision;
    final scope = _profileScope;
    final owner = scope?.capture();
    bool current() => _connection?.value != false &&
        _isOnlineProfileCurrent(id, generation) &&
        revision == _headerRevision &&
        (scope == null || (owner != null && scope.isCurrent(owner)));
    if (!current()) return;
    final snapshots = _profileSnapshots(scope);
    final snapshotOwner = snapshots?.captureScope(id);
    final fresh = await _sb
        .from('users')
        .select(
            'id, login, name, surname, university, group_name, avatar_url, status')
        .eq('id', id)
        .maybeSingle()
        .timeout(const Duration(seconds: 10));
    if (!current() || fresh == null || fresh['id'] != id) return;
    final url = _avatarUrl(fresh);
    final ImageProvider? existing = _user?['id'] == id && _avatarUrl(_user) == url
        ? _onlineAvatar
        : null;
    final next = existing ?? profileAvatarImage(id, url);
    final preparation = existing != null || next == null
        ? null
        : _prepareAvatar(next, current, budget: const Duration(seconds: 8));
    final ready = await preparation?.then<bool?>((ready) => ready).timeout(
        const Duration(milliseconds: 850), onTimeout: () => null);
    if (!current()) return;
    setState(() {
      _user = fresh;
      _onlineAvatar = existing ?? (ready == true ? next : null);
      _loading = false;
    });
    if (ready == null && preparation != null) {
      unawaited(preparation.then((decoded) {
        if (decoded && current() && _avatarUrl(_user) == url) {
          setState(() => _onlineAvatar = next);
        }
      }));
    }
    if (snapshots != null && snapshotOwner != null) {
      unawaited(snapshots.write(
          scope: snapshotOwner,
          section: HomeSnapshotSection.profile,
          items: [fresh],
          savedAt: DateTime.now()).catchError((Object _) => false));
    }
    final prefs = await SharedPreferences.getInstance();
    if (!current()) return;
    await prefs.setString('user', jsonEncode(fresh));
  }

  Future<void> _refreshFromServer({
    bool refreshFeedNow = false,
    bool feedPrepared = false,
  }) async {
    final owner = _onlineOwner;
    final generation = _onlineProfileGeneration;
    bool current() => owner != null && _isOnlineProfileCurrent(owner, generation);
    if (!current()) return;
    await _warmLocalHeader();
    if (!current()) return;
    try {
      await _ensureSession();
      if (!current()) return;
      await Future.wait([
        _refreshHeader(),
        _pollOnce(),
        if (!feedPrepared) _refreshFeed(supersede: refreshFeedNow),
      ]);
    } catch (e) {
      debugPrint('[Profile] refreshFromServer error: $e');
    }
  }

  Future<void> _refreshProfileByRequest() async {
    if (_connection?.value == false || _cacheOnly) {
      _explainOfflineProfileAction();
      return;
    }
    await _refreshFromServer(refreshFeedNow: true);
  }

  // ===== logout =====
  Future<void> _logout() async {
    try {
      await AuthService.signOut(context);
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('Не удалось завершить выход. Повторите попытку.'),
      ));
    }
  }

  @override
  void didUpdateWidget(covariant ProfileScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.onlineBarrier, widget.onlineBarrier) &&
        !_cacheOnly && !_boundaryInvalidated) {
      _feedLoadGeneration++;
      _feedRefresh = null;
      _preparedWhileHiddenAt = null;
      unawaited(_refreshFeed());
    }
    if (identical(oldWidget.cachedReader, widget.cachedReader) &&
        identical(oldWidget.cachedChats, widget.cachedChats) &&
        identical(oldWidget.cachedCapabilities, widget.cachedCapabilities))
      return;
    oldWidget.cachedReader?.accessChanges
        .removeListener(_onCachedAccessChanged);
    oldWidget.cachedCapabilities?.removeListener(_onCachedAccessChanged);
    CachedHomeScheduleReader.homeRefreshFor(oldWidget.cachedReader)
        ?.removeListener(_onCachedProfileRefresh);
    _boundaryInvalidated = true;
    if (!_cachedBoundaryEnd.isCompleted) _cachedBoundaryEnd.complete();
    _feedLoadGeneration++;
    _feedExpiryTimer?.cancel();
    _feed = const ProfileFeedLoadResult(intentionallyEmpty: true);
    _stopWatchingConnection();
    _stopPolling();
    _cachedProfileGeneration++;
    _user = null;
    _cachedAvatar = null;
    _onlineAvatar = null;
    _loading = false;
    _cachedUnavailable = true;
  }

  void _onCachedAccessChanged() {
    if (!mounted) return;
    final reader = widget.cachedReader;
    final caps = widget.cachedCapabilities;
    final permit = caps?.capture(SessionCapability.cachedRead);
    if (reader != null && caps != null && permit != null &&
        reader.permitsContent(caps, permit)) return;
    _cachedProfileGeneration++;
    _feedExpiryTimer?.cancel();
    setState(() {
      _feed = const ProfileFeedLoadResult(intentionallyEmpty: true);
      _user = null;
      _cachedAvatar = null;
      _loading = false;
      _cachedUnavailable = true;
    });
  }

  void _onCachedProfileRefresh() {
    if (mounted) unawaited(_loadCachedProfile());
  }

  Future<void> _loadCachedProfile() async {
    final reader = widget.cachedReader;
    final caps = widget.cachedCapabilities;
    final permit = caps?.capture(SessionCapability.cachedRead);
    if (reader == null ||
        widget.cachedChats == null ||
        caps == null ||
        permit == null ||
        !reader.permitsContent(caps, permit)) {
      if (mounted) {
        setState(() {
          _loading = false;
          _cachedUnavailable = true;
        });
      }
      return;
    }
    final generation = ++_cachedProfileGeneration;
    bool current() =>
        mounted &&
        !_boundaryInvalidated &&
        identical(reader, widget.cachedReader) &&
        identical(caps, widget.cachedCapabilities) &&
        generation == _cachedProfileGeneration &&
        reader.permitsContent(caps, permit);
    try {
      final localFeed = _readLocalFeed(() => current() && _uid == permit.userId);
      final profile = await reader.readProfile();
      if (!current()) return;
      if (profile == null || profile.id != permit.userId) {
        setState(() {
          _user = null;
          _cachedAvatar = null;
          _loading = false;
          _cachedUnavailable = true;
        });
        return;
      }
      final url = profile.avatarUrl;
      final avatar = _user?['id'] == profile.id && _avatarUrl(_user) == url &&
              _cachedAvatar != null
          ? _cachedAvatar
          : await _readySavedAvatar(profile.id, url, current);
      final feed = await localFeed.timeout(const Duration(milliseconds: 250),
          onTimeout: () => const ProfileFeedLoadResult(intentionallyEmpty: true));
      if (!current()) return;
      _publishFeed(_uid == permit.userId
          ? feed
          : const ProfileFeedLoadResult(intentionallyEmpty: true));
      setState(() {
        _user = {
          'id': profile.id,
          'name': profile.name,
          'surname': profile.surname,
          'group_name': profile.groupName,
          'university': profile.university,
          'status': profile.status,
          'avatar_url': url,
        };
        _cachedAvatar = avatar;
        _loading = false;
        _cachedUnavailable = false;
      });
    } catch (_) {
      if (current() && _user == null) {
        setState(() {
          _loading = false;
          _cachedUnavailable = true;
        });
      }
    }
  }

  void _explainOfflineProfileAction() {
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
      content: Text('Это действие доступно после подключения к интернету.'),
    ));
  }

  void _openCachedMessages() {
    final cache = widget.cachedChats, caps = widget.cachedCapabilities;
    if (!mounted ||
        _boundaryInvalidated ||
        cache == null ||
        caps == null ||
        !(widget.cachedReader?.canRead ?? false)) return;
    Navigator.of(context).push(MaterialPageRoute(
        builder: (_) =>
            MyChatsScreen(cachedStore: cache, cachedCapabilities: caps)));
  }

  Widget? _cachedStorageButton() {
    final reader = widget.cachedReader, caps = widget.cachedCapabilities;
    final permit = caps?.capture(SessionCapability.cachedRead);
    if (reader == null || caps == null || permit == null) return null;
    bool current() =>
        mounted &&
        !_cachedBoundaryEnd.isCompleted &&
        identical(widget.cachedReader, reader) &&
        identical(widget.cachedCapabilities, caps) &&
        reader.permitsContent(caps, permit);
    if (!current()) return null;
    return TextButton.icon(
        icon: const Icon(Icons.storage_outlined),
        label: const Text('Данные приложения'),
        onPressed: () {
          if (!current()) return;
          final access = Listenable.merge([caps, reader.accessChanges]);
          Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => FutureBuilder<void>(
                  future: _cachedBoundaryEnd.future,
                  builder: (_, __) => ListenableBuilder(
                      listenable: access,
                      builder: (_, __) => current()
                          ? CacheDiagnosticsScreen(canAccess: current)
                          : Scaffold(
                              appBar: AppBar(),
                              body: const Center(
                                  child: Text('Данные недоступны.')))))));
        });
  }

  Widget _buildCachedProfile(BuildContext context) {
    if (_loading)
      return const Scaffold(
          body: Center(child: ProductLoadingIndicator.page()));
    final canRead =
        !_boundaryInvalidated && (widget.cachedReader?.canRead ?? false);
    final storage = canRead ? _cachedStorageButton() : null;
    if (_cachedUnavailable || _user == null || !canRead) {
      return Scaffold(
          body: Center(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
        if (canRead) const Text('Офлайн'),
        const Text('Сохранённый профиль недоступен.'),
        if (storage != null) storage,
        if (canRead &&
            widget.cachedChats != null &&
            widget.cachedCapabilities != null)
          TextButton(
              onPressed: _openCachedMessages, child: const Text('Сообщения')),
        if (canRead)
          TextButton(
              onPressed: _logout, child: const Text('Выйти из аккаунта')),
      ])));
    }
    final u = _user!;
    final caps = widget.cachedCapabilities;
    final permit = caps?.capture(SessionCapability.cachedRead);
    final canShowFeed = caps != null && permit != null &&
        _uid == permit.userId &&
        widget.cachedReader!.permitsContent(caps, permit);
    final name = [u['name'], u['surname']]
        .whereType<String>()
        .where((s) => s.isNotEmpty)
        .join(' ');
    return Scaffold(
        extendBodyBehindAppBar: true,
        appBar: _profileToolbar(offline: true, storage: storage),
        body: StudentProfileScreenPreview(
          displayName: name.isEmpty ? 'Студент' : name,
          groupLabel: (u['group_name'] ?? '').toString(),
          universityLabel: (u['university'] ?? '').toString(),
          statusLabel: _customStatusLabel(u['status']) ?? 'Офлайн',
          avatarBytes: _cachedAvatar,
          feedCards: canShowFeed ? _visibleFeedCards : const [],
          onFeedTap: (_) => _explainOfflineProfileAction(),
          onFriendsTap: _explainOfflineProfileAction,
          onDiaryTap: _explainOfflineProfileAction,
          onMapTap: _explainOfflineProfileAction,
          onReviewsTap: _explainOfflineProfileAction,
          padding: EdgeInsets.fromLTRB(16, _headerTopPadding(context), 16, 24),
          onMessagesTap:
              widget.cachedChats == null || widget.cachedCapabilities == null
                  ? null
                  : _openCachedMessages,

        ));
  }

  double _headerTopPadding(BuildContext context) =>
      MediaQuery.paddingOf(context).top + kToolbarHeight - 16;

  AppBar _profileToolbar({bool offline = false, Widget? storage}) => AppBar(
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        systemOverlayStyle: Theme.of(context).appBarTheme.systemOverlayStyle,
        title: storage,
        centerTitle: true,
        leading: IconButton(
          tooltip: 'Редактировать',
          icon: const Icon(Icons.tune),
          onPressed: () => _openProfileSettings(offline: offline),
        ),
        actions: [
          IconButton(
            tooltip: 'Обновить',
            icon: const Icon(Icons.refresh),
            onPressed: _refreshProfileByRequest,
          ),
          IconButton(
            tooltip: 'Выйти',
            icon: const Icon(Icons.logout),
            onPressed: _logout,
          ),
        ],
      );

  Future<void> _openProfileSettings({required bool offline}) async {
    if (offline) {
      final reader = widget.cachedReader, caps = widget.cachedCapabilities;
      final permit = caps?.capture(SessionCapability.cachedRead);
      if (reader == null || caps == null || permit == null) return;
      bool current() => mounted && !_cachedBoundaryEnd.isCompleted &&
          identical(widget.cachedReader, reader) &&
          identical(widget.cachedCapabilities, caps) &&
          reader.permitsContent(caps, permit);
      if (!current()) return;
      await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => FutureBuilder<void>(
          future: _cachedBoundaryEnd.future,
          builder: (_, __) => ListenableBuilder(
            listenable: caps,
            builder: (context, _) => current()
                ? EditProfileScreen(
                    readOnly: true,
                    savedProfile: _user,
                    savedAvatar: _cachedAvatar,
                    canReadSaved: current,
                  )
                : Scaffold(
                    appBar: AppBar(title: const Text('Настройки профиля')),
                    body: const Center(child: Text('Данные недоступны.'))),
          ),
        ),
      ));
      return;
    }
    _editingProfile = true;
    try {
      await context.push('/edit-profile');
      if (mounted) await _loadLocal();
    } finally {
      _editingProfile = false;
      if (mounted) _onActiveChanged();
    }
  }

  // ===== UI =====
  @override
  Widget build(BuildContext context) {
    if (_cacheOnly || _boundaryInvalidated) return _buildCachedProfile(context);
    if (_loading) {
      return Scaffold(
        appBar: AppBar(),
        body: const Center(child: ProductLoadingIndicator.page()),
      );
    }

    final u = _profileScope?.logoutFenced != true &&
            _user?['id'] == _uid ? _user : null;
    final owner = _onlineOwner;
    final profileIsCurrent = owner != null &&
        _isOnlineProfileCurrent(owner, _onlineProfileGeneration);
    final cards = profileIsCurrent && widget.onlineBarrier?.isOpen != false
        ? _visibleFeedCards
        : const <ManagedProfileFeedCard>[];
    final first = (u?['name'] ?? '') as String;
    final last = (u?['surname'] ?? '') as String;
    final uni = (u?['university'] ?? '') as String;
    final group = (u?['group_name'] ?? '') as String;
    final fullName = [first, last].where((s) => s.isNotEmpty).join(' ').trim();

    final headerTopPad = _headerTopPadding(context);

    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      extendBodyBehindAppBar: true,
      appBar: _profileToolbar(),
      body: Theme(
        data: Theme.of(context).copyWith(
          textTheme: Theme.of(context).textTheme.apply(
              bodyColor: Theme.of(context).colorScheme.onSurface,
              displayColor: Theme.of(context).colorScheme.onSurface),
        ),
        child: RefreshIndicator(
          onRefresh: _refreshProfileByRequest,
          child: StudentProfileScreenPreview(
            padding: EdgeInsets.fromLTRB(16, headerTopPad, 16, 24),
            displayName: fullName.isEmpty ? 'Без имени' : fullName,
            groupLabel: group,
            universityLabel: uni.isEmpty ? null : uni,
            statusLabel: _customStatusLabel(u?['status']) ??
                (profileIsCurrent ? _connectionLabel : null),
            avatarImage: u == null ? null : _onlineAvatar,
            messagesBadge: _unreadTotal,
            friendsBadge: _requestsCount,
            feedCards: cards,
            onFeedTap: _onManagedFeedTap,
            onFeedVisible: _recordVisibleFeedImpression,
            onDiaryTap: _connection?.value == false
                ? _explainOfflineProfileAction : () => context.push('/my-diary'),
            onMapTap: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => const MapSpbgasuScreen(),
              ),
            ),
            onReviewsTap: () {
              if (_connection?.value == false) {
                _explainOfflineProfileAction();
                return;
              }
              Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const MyReviewsScreen()),
              );
            },
            onMessagesTap: () async {
              await Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const MyChatsScreen()),
              );
              if (!mounted) return;
              await _ensureSession();
              await _pollOnce();
            },
            onFriendsTap: () async {
              if (_connection?.value == false) {
                _explainOfflineProfileAction();
                return;
              }
              await Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const MyFriendsScreen()),
              );
              if (!mounted) return;
              await _ensureSession();
              await _pollOnce();
            },
          ),
        ),
      ),
    );
  }
}

// ===== banners =====

class _SectionTitle extends StatelessWidget {
  final String title;
  const _SectionTitle(this.title);

  @override
  Widget build(BuildContext context) {
    return Text(
      title,
      style: Theme.of(context)
          .textTheme
          .titleMedium
          ?.copyWith(fontWeight: FontWeight.w700),
    );
  }
}

/// Study shortcuts on the profile tab (kept public for focused widget tests).
class ProfileStudySection extends StatelessWidget {
  final VoidCallback onDiaryTap;
  final VoidCallback onMapTap;

  const ProfileStudySection({
    super.key,
    required this.onDiaryTap,
    required this.onMapTap,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SectionTitle('Учёба'),
        const SizedBox(height: 14),
        _PersonalDiaryBanner(onTap: onDiaryTap),
        const SizedBox(height: 14),
        _MapBanner(onTap: onMapTap),
      ],
    );
  }
}

class _MapBanner extends StatelessWidget {
  final VoidCallback onTap;
  const _MapBanner({required this.onTap});

  @override
  Widget build(BuildContext context) {
    final colors = [
      const Color(0xFFC5EFE5),
      const Color(0xFFAEE3D8),
    ];
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 64,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          gradient: LinearGradient(
              colors: colors,
              begin: Alignment.topLeft,
              end: Alignment.bottomRight),
          boxShadow: [
            BoxShadow(
                color: colors.last.withValues(alpha: .25),
                blurRadius: 16,
                offset: const Offset(0, 10))
          ],
        ),
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Row(
          children: [
            const Icon(Icons.map_outlined, size: 24, color: Color(0xFF2F9D84)),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                'Карта СПБГАСУ',
                style: Theme.of(context)
                    .textTheme
                    .titleMedium
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            const Icon(Icons.chevron_right),
          ],
        ),
      ),
    );
  }
}

class _PersonalDiaryBanner extends StatelessWidget {
  final VoidCallback onTap;
  const _PersonalDiaryBanner({required this.onTap});

  @override
  Widget build(BuildContext context) {
    final colors = const [
      Color(0xFFDCD0FA),
      Color(0xFFC5EFE5),
    ];
    return GestureDetector(
      onTap: onTap,
      child: Container(
        constraints: const BoxConstraints(minHeight: 72),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          gradient: LinearGradient(
            colors: colors,
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ),
          boxShadow: [
            BoxShadow(
              color: colors.last.withValues(alpha: .25),
              blurRadius: 16,
              offset: const Offset(0, 10),
            )
          ],
        ),
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Row(
          children: [
            const Icon(Icons.menu_book_outlined,
                size: 24, color: Color(0xFF7C63D8)),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Мой дневник',
                    style: Theme.of(context)
                        .textTheme
                        .titleMedium
                        ?.copyWith(fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    'Записи, конспекты и файлы по предметам текущего семестра',
                    style: Theme.of(context)
                        .textTheme
                        .bodySmall
                        ?.copyWith(color: Colors.black54),
                  ),
                ],
              ),
            ),
            const Icon(Icons.chevron_right),
          ],
        ),
      ),
    );
  }
}

// ===== map screen =====

class MapSpbgasuScreen extends StatefulWidget {
  const MapSpbgasuScreen({super.key});

  @override
  State<MapSpbgasuScreen> createState() => _MapSpbgasuScreenState();
}

class _MapSpbgasuScreenState extends State<MapSpbgasuScreen> {
  static final _mapUrl = Uri.parse('https://map.spbgasu.ru/');
  final _controller = WebViewController();
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_openMap());
  }

  Future<void> _openMap() async {
    if (_failed) setState(() => _failed = false);
    try {
      await _controller.setJavaScriptMode(JavaScriptMode.unrestricted);
      if (!mounted) return;
      await _controller.setNavigationDelegate(NavigationDelegate(
        onWebResourceError: (error) {
          if (error.isForMainFrame == true) _showLoadError();
        },
        onPageFinished: _hideSiteNavigation,
      ));
      if (mounted) await _controller.loadRequest(_mapUrl);
    } on Exception {
      _showLoadError();
    }
  }

  void _showLoadError() {
    if (mounted && !_failed) setState(() => _failed = true);
  }

  Future<void> _hideSiteNavigation(String url) async {
    if (!mounted || _failed || Uri.tryParse(url)?.host != _mapUrl.host) return;
    try {
      await _controller.runJavaScript("""
        document.querySelectorAll('header, footer').forEach(function(element) {
          element.style.display = 'none';
        });
      """);
    } on Exception {
      // The native view can close while the optional page styling is running.
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Карта СПБГАСУ')),
      body: Stack(fit: StackFit.expand, children: [
        Offstage(
            offstage: _failed, child: WebViewWidget(controller: _controller)),
        if (_failed)
          Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Text('Не удалось загрузить карту',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 8),
                const Text('Проверь подключение к интернету.',
                    textAlign: TextAlign.center),
                const SizedBox(height: 16),
                OutlinedButton(
                    onPressed: _openMap, child: const Text('Повторить')),
              ]),
            ),
          ),
      ]),
    );
  }
}
