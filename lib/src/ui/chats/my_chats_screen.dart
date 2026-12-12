import 'dart:convert';
import 'dart:math' as math;
import 'dart:async';
import 'package:student_platform/src/core/qa_no_automatic_writes.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:student_platform/src/ui/learning/data/supabase_learning_repository.dart';
import 'package:student_platform/src/ui/learning/models/team.dart';
import 'package:student_platform/src/ui/learning/team_details_screen.dart';
import 'package:student_platform/src/services/push/active_chat_tracker.dart';
import 'package:student_platform/src/services/push/app_notifications_api.dart';
import 'package:student_platform/src/services/push/chat_read_progress.dart';
import 'package:student_platform/src/services/push/push_navigation.dart';
import 'package:student_platform/src/ui/chats/archive_screen.dart';
import 'package:student_platform/src/ui/chats/direct_chat_screen.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/message_receipt.dart';
import 'package:student_platform/src/ui/chats/dm_title.dart';
import 'package:student_platform/src/ui/chats/core/i_chat_service.dart'
    show ChatMode;
import 'package:student_platform/src/ui/chats/forward/forward_picker.dart'
    show ForwardTarget;
import 'package:student_platform/src/ui/chats/forward/forward_session_guard.dart'
    show resolveForwardTargetForSession;
import 'package:student_platform/src/ui/chats/data/chat_archive_api.dart';
import 'package:student_platform/src/ui/chats/data/dm_api.dart';
import 'package:student_platform/src/ui/chats/data/chat_summaries_cache.dart';
import 'package:student_platform/src/ui/chats/data/chat_summary_card.dart';
import 'package:student_platform/src/core/auth_session_scope_host.dart';
import 'package:student_platform/src/core/auth_session_scope.dart';
import 'package:student_platform/src/core/session_capabilities.dart';
import 'package:student_platform/src/core/reconnect_chat_intent.dart';
import 'package:student_platform/src/core/session_capabilities_host.dart';
import 'package:student_platform/src/ui/learning/widgets/qa_local_image_prewarm.dart';
import 'package:student_platform/src/ui/chats/core/project_chat_server_cache.dart';
import 'package:student_platform/src/ui/chats/core/chat_message_cache_store.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/widgets.dart'; // ChatMessageList
import 'package:student_platform/src/ui/learning/tabs/chat/models/chat_card_envelope.dart';
import 'package:student_platform/src/ui/learning/models/message.dart'; // модель сообщения
import 'package:student_platform/src/ui/learning/models/chat_file.dart';
import 'package:student_platform/src/ui/learning/state/team_cubit.dart';
import 'package:student_platform/src/utils/safe_debug_log.dart';

class MyChatsScreen extends StatefulWidget {
  const MyChatsScreen(
      {super.key,
      this.pickMode = false,
      this.pickIsCurrent,
      this.enableRealtime = true,
      this.readSummaryCache,
      this.onRealtimeSubscribe,
      this.cachedStore,
      this.cachedCapabilities});
  final ProjectChatServerCache? cachedStore;
  final SessionCapabilities? cachedCapabilities;
  final bool pickMode;
  final bool Function()? pickIsCurrent;
  @visibleForTesting
  final bool enableRealtime;
  @visibleForTesting
  final Future<String?> Function(String userId)? readSummaryCache;
  @visibleForTesting
  final void Function(String userId)? onRealtimeSubscribe;
  @override
  State<MyChatsScreen> createState() => _MyChatsScreenState();
}

class _MyChatsScreenState extends State<MyChatsScreen>
    with WidgetsBindingObserver {
  bool _loading = true;
  bool _cachedUnavailable = false;
  bool _boundaryInvalidated = false;
  bool _startedOnline = false;
  AuthSessionScope? _observedScope;
  AuthOperationScope? _visibleOwner;
  PopupRoute<dynamic>? _peekDialog;
  bool get _cacheOnly =>
      widget.cachedStore != null || widget.cachedCapabilities != null;

  List<_ChatSummary> _all = [];
  List<_ChatSummary> _visible = [];
  final _searchController = TextEditingController();
  String _query = '';
  String? _forwardSelection;
  bool _resolvingForwardRecipient = false;


  RealtimeChannel? _channel; // один общий канал для списка чатов
  Timer? _reloadDebounce;
  static const _reloadDebounceEvery = Duration(milliseconds: 300);
  bool _summariesInFlight = false;
  bool _summariesQueued = false;
  Completer<void>? _summariesReloadCompleter;
  int _summaryRevision = 0;

  bool _hydrated = false; // есть ли быстрый кеш на старте
  Timer? _searchDebounce;
  StreamSubscription? _sub; // ➜ NEW: на случай подписки

  // универсальный безопасный setState
  void _safeSetState(VoidCallback fn) {
    if (!mounted) return;
    setState(fn);
  }

  String get _currentUserId =>
      Supabase.instance.client.auth.currentUser?.id ?? '';

  Future<void> _markChatReadServerSide(String chatId, bool Function() current) async {
    try {
      await AppNotificationsApi().markLatestChatRead(chatId, isCurrent: current);
    } catch (e) {
      debugPrint('[MyChatsScreen] mark read RPC error: $e');
    }
  }

  @override
  void initState() {
    super.initState();
    if (_cacheOnly) {
      widget.cachedCapabilities?.addListener(_onCachedAccessChanged);
      unawaited(_loadScopedSummaries());
      return;
    }
    _startedOnline = true;
    ActiveChatTracker.instance.enterMessageList();
    WidgetsBinding.instance.addObserver(this);
    final scope = AuthSessionScopeHost.maybeRead(context);
    final owner = scope?.capture();
    _visibleOwner = owner;
    final raw = widget.readSummaryCache == null && owner != null && owner.userId == _currentUserId
        ? ChatSummariesCache.readSync(owner.userId)
        : null;
    if (raw != null && scope!.isCurrent(owner!)) {
      _applyCachedRaw(raw, notify: false);
    }
    unawaited(_initialize());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_cacheOnly || _boundaryInvalidated) return;
    final scope = AuthSessionScopeHost.maybeOf(context);
    if (identical(scope, _observedScope)) return;
    _observedScope?.removeListener(_onOwnerChanged);
    _observedScope = scope;
    scope?.addListener(_onOwnerChanged);
    _onOwnerChanged();
  }

  void _onOwnerChanged() {
    if (!mounted || _cacheOnly || _boundaryInvalidated) return;
    final next = _observedScope?.capture();
    if (next == _visibleOwner) return;
    _visibleOwner = next;
    _removePeekDialog();
    _summaryRevision++;
    _reloadDebounce?.cancel();
    _channel?.unsubscribe();
    _channel = null;
    setState(() {
      _resetSearchForSession();
      _all = [];
      _visible = [];
      _hydrated = false;
      _loading = next != null;
    });
    if (next != null) {
      unawaited(_hydrateFromCache());
      unawaited(_reloadSummariesFromRpc());
    }
  }

  Future<void> _initialize() async {
    if (!_hydrated) {
      await _hydrateFromCache();
    }
    await _load();
  }

  @override
  void didUpdateWidget(covariant MyChatsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.cachedStore, widget.cachedStore) &&
        identical(oldWidget.cachedCapabilities, widget.cachedCapabilities))
      return;
    // Session-mode transitions require a fresh route and a fresh permit.
    _boundaryInvalidated = true;
    _removePeekDialog();
    _observedScope?.removeListener(_onOwnerChanged);
    _observedScope = null;
    _summaryRevision++;
    _resetSearchForSession();
    _all = [];
    _visible = [];
    _hydrated = false;
    _loading = false;
    _cachedUnavailable = true;
    oldWidget.cachedCapabilities?.removeListener(_onCachedAccessChanged);
    _reloadDebounce?.cancel();
    _channel?.unsubscribe();
    _channel = null;
    if (_startedOnline) {
      ActiveChatTracker.instance.leaveMessageList();
      WidgetsBinding.instance.removeObserver(this);
      _startedOnline = false;
    }
  }

  @override
  void dispose() {
    _removePeekDialog();
    _observedScope?.removeListener(_onOwnerChanged);
    _summaryRevision++;
    if (_cacheOnly)
      widget.cachedCapabilities?.removeListener(_onCachedAccessChanged);
    if (_startedOnline) {
      ActiveChatTracker.instance.leaveMessageList();
      WidgetsBinding.instance.removeObserver(this);
    }
    _reloadDebounce?.cancel();
    _reloadDebounce = null;
    _channel?.unsubscribe();
    _channel = null;
    _searchDebounce?.cancel();
    _searchController.dispose();
    _sub?.cancel();
    _searchDebounce = null;
    _sub = null;
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_reloadSummariesFromRpc());
    }
  }

  Future<void> _load() async {
    if (_boundaryInvalidated) return;
    if (_cacheOnly) return _loadScopedSummaries();
    if (!_hydrated) {
      _safeSetState(() => _loading = true);
    }
    _summariesInFlight = true;
    try {
      final scope = AuthSessionScopeHost.maybeRead(context);
      if (scope == null) {
        _safeSetState(() => _loading = false);
        return;
      }
      await scope.ready;
      final owner = scope.capture();
      final revision = ++_summaryRevision;
      if (owner == null || !mounted) {
        _safeSetState(() => _loading = false);
        return;
      }
      bool current() =>
          mounted && revision == _summaryRevision && scope.isCurrent(owner);
      final sb = Supabase.instance.client;
      final me = sb.auth.currentUser?.id;
      if (me == null || me.isEmpty) {
        _safeSetState(() {
          _resetSearchForSession();
          _all = [];
          _visible = [];
          _hydrated = true;
          _loading = false;
        });
        return;
      }

      final projectCache = ProjectChatServerCache.qaInstance;
      final ticket =
          await projectCache?.begin(ProjectChatServerCache.summaryChatKey);
      if (!current()) return;
      final res = await sb.rpc('get_my_chat_summaries');
      if (!current()) return;
      _saveConfirmedSummaries(projectCache, ticket, res);
      final toMigrate = <Map<String, dynamic>>[];
      final list = _summariesFromServer(res, me, toMigrate);

      if (!current()) return;
      _safeSetState(() {
        _all = list;
        _applyFilter();
        _hydrated = true;
        _loading = false;
      });
      unawaited(_qaPrewarmRecentImages(list, scope, owner, revision));
      unawaited(_verifySummaryActions(list, scope, owner, revision));
      await _saveCache(list, owner: me);
      if (!current()) return;
      unawaited(_hydrateUnresolvedDmTitles());

      if (widget.enableRealtime) _subscribeChatsRealtime();
      await _migrateSettings(toMigrate);
    } catch (_) {
      _safeSetState(() => _loading = false);
    } finally {
      _summariesInFlight = false;
      if (_summariesQueued) {
        _summariesQueued = false;
        unawaited(_reloadSummariesFromRpc());
      }
    }
  }

  List<_ChatSummary> _summariesFromServer(
    dynamic response,
    String owner,
    List<Map<String, dynamic>> toMigrate,
  ) {
    // Локальный кеш — быстрый старт; pin/mute с сервера — источник истины.
    // settings_exists=false → один раз перенести старые локальные pin/mute.
    final localStateByKey = <String, _ChatSummary>{
      for (final item in _all) _summaryIdentity(item): item,
    };
    final list = <_ChatSummary>[];

    for (final raw in response as List? ?? const []) {
      final row = Map<String, dynamic>.from(raw as Map);
      final item = _summaryFromRpcRow(row);
      if (item.isDm && (item.peerId == null || item.peerId!.isEmpty)) {
        continue;
      }

      final settingsExists = row['settings_exists'] == true;
      if (!settingsExists) {
        final local = localStateByKey[_summaryIdentity(item)];
        if (local != null) {
          item.pinned = local.pinned;
          item.muted = local.muted;
        }
        final chatId = item.chatId;
        if (chatId != null && chatId.isNotEmpty) {
          toMigrate.add({
            'user_id': owner,
            'chat_id': chatId,
            'is_pinned': item.pinned,
            'is_muted': item.muted,
            'updated_at': DateTime.now().toUtc().toIso8601String(),
          });
        }
      }
      list.add(item);
    }
    return list..sort(_compareChats);
  }

  Future<void> _migrateSettings(List<Map<String, dynamic>> settings) async {
    if (settings.isEmpty || qaNoAutomaticWrites) return;
    try {
      await Supabase.instance.client.from('chat_user_settings').upsert(
        settings,
        onConflict: 'user_id,chat_id',
        ignoreDuplicates: true,
      );
    } catch (error) {
      safeDebugLog('[MyChatsScreen] settings sync failed error=${error.runtimeType}');
    }
  }

  int _compareChats(_ChatSummary a, _ChatSummary b) {
    if (a.pinned != b.pinned) return a.pinned ? -1 : 1; // закреплённые выше
    final aa = a.lastTime ?? DateTime.fromMillisecondsSinceEpoch(0);
    final bb = b.lastTime ?? DateTime.fromMillisecondsSinceEpoch(0);
    return bb.compareTo(aa); // новые выше
  }

  static bool _qaImagePrewarmBusy = false;
  Future<void> _qaPrewarmRecentImages(List<_ChatSummary> rows,
      AuthSessionScope scope, AuthOperationScope owner, int revision) async {
    if (!const bool.fromEnvironment('QA_LOCAL_IMAGE_PREWARM') ||
        _qaImagePrewarmBusy || !mounted) return;
    final cache = ProjectChatServerCache.qaInstance;
    final caps = SessionCapabilitiesHost.maybeRead(context);
    if (cache == null || caps == null || !identical(cache.scope, scope) ||
        caps.mode != SessionCapabilityMode.online) return;
    final permit = caps.capture(SessionCapability.cachedRead);
    if (permit == null || !caps.owns(permit, owner)) return;
    final client = Supabase.instance.client;
    bool current() => mounted && !_boundaryInvalidated && !_cacheOnly &&
        revision == _summaryRevision && scope.isCurrent(owner) &&
        identical(client, Supabase.instance.client) &&
        caps.mode == SessionCapabilityMode.online &&
        caps.owns(permit, owner) && ModalRoute.of(context)?.isCurrent == true;
    if (!current()) return;
    _qaImagePrewarmBusy = true;
    try {
      final seen = <String>{};
      for (final row in rows.take(3)) {
        final chat = row.chatId;
        if (!current() || chat == null || chat.isEmpty) return;
        final messages = await cache.readForOnlinePrewarm(chat, caps);
        if (!current()) return;
        if (messages == null) continue;
        for (final message in messages.reversed) {
          for (final file in message.attachments ?? const <ChatFile>[]) {
            if (!current()) return;
            if (!file.isImage || file.fileUrl.isEmpty || !seen.add(file.fileUrl)) continue;
            await qaPrewarmLocalImage(file.fileUrl, current: current);
            if (!current() || seen.length >= 2) return;
          }
        }
      }
    } catch (_) {
      // Optional local warmup must not affect the chat list on storage errors.
    } finally {
      _qaImagePrewarmBusy = false;
    }
  }

  Future<void> _verifySummaryActions(List<_ChatSummary> items,
      AuthSessionScope scope, AuthOperationScope owner, int revision) async {
    final byCard = <SummaryActionCard, _ChatSummary>{
      for (final item in items)
        if (item.actionCard != null) item.actionCard!: item,
    };
    bool current(SummaryActionCard card) {
      final item = byCard[card];
      return mounted &&
          revision == _summaryRevision &&
          scope.isCurrent(owner) &&
          item != null &&
          _all.any((value) => identical(value, item)) &&
          item.chatId == card.chatId &&
          item.lastMessageId == card.messageId &&
          identical(item.actionCard, card);
    }

    await verifySummaryActionCards(byCard.keys.toList(),
        isCurrent: current,
        fetch: (card) => Supabase.instance.client
                .rpc('get_chat_action_cards_batch', params: {
              'p_chat_id': card.chatId,
              'p_items': [card.rpcItem]
            }),
        onUnavailable: (card) {
          if (!current(card)) return;
          // The card is hidden in the chat as well. The summary RPC does not
          // provide an earlier visible message, so leave its preview empty.
          setState(() {
            byCard[card]!.verifiedPreview = '';
            if (_query.isNotEmpty) _applyFilter();
          });
        }, onAvailable: (card) {
          if (!current(card)) return;
          setState(() {
            byCard[card]!.verifiedPreview = null;
            if (_query.isNotEmpty) _applyFilter();
          });
        });
  }

  _ChatSummary _summaryFromRpcRow(Map<String, dynamic> row) {
    final chatType = (row['chat_type'] ?? '').toString();
    final isDm = chatType == 'dm';
    final teamId = (row['team_id'] ?? '').toString();
    final teamName = (row['team_name'] ?? '').toString();
    final teamIcon = (row['team_icon'] ?? '').toString();
    final teamTeacher = (row['team_teacher'] ?? '').toString();
    final teamGroupName = (row['team_group_name'] ?? '').toString();
    final teamKind = (row['team_kind'] ?? 'subject').toString();
    final isGroupSpace = !isDm && teamKind == 'group_space';
    final titleRaw = (row['title'] ?? '').toString().trim();
    final peerId = (row['peer_id'] ?? '').toString();
    final avatarRaw = (row['avatar_url'] ?? '').toString().trim();
    final chatId = (row['chat_id'] ?? '').toString();
    final lastMessageId = (row['last_message_id'] ?? '').toString();
    final lastAt = DateTime.tryParse((row['last_message_at'] ?? '').toString());
    final lastAuthorName = (row['last_author_name'] ?? '').toString().trim();
    final unread = (row['unread_count'] as num?)?.toInt() ?? 0;
    final hasLastMessage = lastMessageId.isNotEmpty;
    final preview = hasLastMessage
        ? _buildPreviewFromRow({
            'body': row['body'],
            'content': row['content'],
            'msg_type': row['msg_type'],
          })
        : 'Сообщений пока нет';

    final title = isDm
        ? normalizeDmTitle(titleRaw)
        : (isGroupSpace
            ? (teamGroupName.isNotEmpty
                ? teamGroupName
                : (teamName.isNotEmpty ? teamName : 'Чат группы'))
            : (titleRaw.isNotEmpty
                ? titleRaw
                : (teamName.isNotEmpty ? teamName : 'Чат')));

    final actionCard = isDm ? null : SummaryActionCard.fromRow(row);
    final summary = _ChatSummary(
      team: Team(
        id: isDm ? '' : teamId,
        name: isDm
            ? title
            : (isGroupSpace
                ? 'Чат группы'
                : (teamName.isNotEmpty ? teamName : title)),
        icon: isGroupSpace
            ? (teamIcon.isNotEmpty ? teamIcon : 'groups')
            : teamIcon,
        teacher: teamTeacher,
        groupCode: teamGroupName,
        kind: isDm ? 'dm' : teamKind,
      ),
      title: isGroupSpace ? 'Чат группы' : title,
      subtitle: isDm
          ? null
          : (isGroupSpace
              ? '${teamGroupName.isNotEmpty ? teamGroupName : teamName} · общий чат'
              : (teamTeacher.isNotEmpty
                  ? teamTeacher
                  : (teamGroupName.isNotEmpty ? teamGroupName : null))),
      lastAuthor: lastAuthorName.isNotEmpty ? lastAuthorName : null,
      lastMsgPreview: preview,
      lastTime: lastAt,
      unread: unread,
      pinned: row['is_pinned'] == true,
      muted: row['is_muted'] == true,
      chatId: chatId.isNotEmpty ? chatId : null,
      lastMessageId: hasLastMessage ? lastMessageId : null,
      actionCard: actionCard,
      hasActionCard: !isDm && isSummaryActionCard(row),
      isDm: isDm,
      peerId: peerId.isNotEmpty ? peerId : null,
      avatarUrl: avatarRaw.isNotEmpty ? avatarRaw : null,
    );
    if (summary.hasActionCard) summary.verifiedPreview = '';
    return summary;
  }

  /// Resolve peer names for DMs still showing a neutral/legacy placeholder.
  Future<void> _hydrateUnresolvedDmTitles() async {
    final need = <_ChatSummary>[];
    for (final c in _all) {
      if (!c.isDm) continue;
      final peerId = c.peerId;
      if (peerId == null || peerId.isEmpty) continue;
      if (isUnresolvedDmTitle(c.title) || (c.avatarUrl ?? '').isEmpty) {
        need.add(c);
      }
    }
    if (need.isEmpty) return;

    try {
      // Direct `users` SELECT is RLS-blocked for peers; resolve via RPC.
      var changed = false;
      for (final c in need) {
        final profile = await PushNavigation.resolvePeerProfile(c.peerId!);
        final fullName =
            isUnresolvedDmTitle(profile.name) ? '' : profile.name.trim();
        final avatar = (profile.avatar ?? '').trim();
        if (fullName.isNotEmpty && isUnresolvedDmTitle(c.title)) {
          c.title = fullName;
          changed = true;
        }
        if (avatar.isNotEmpty && (c.avatarUrl ?? '').isEmpty) {
          c.avatarUrl = avatar;
          changed = true;
        }
      }
      if (!changed || !mounted) return;
      _safeSetState(_applyFilter);
      _saveCache(_all);
    } catch (_) {
      // Keep neutral fallback; header/open path also hydrates by peerId.
    }
  }

  Future<void> _togglePinChat(_ChatSummary c, AuthOperationScope owner) async {
    final idx =
        _all.indexWhere((e) => _summaryIdentity(e) == _summaryIdentity(c));
    if (idx == -1) return;

    final prev = _all[idx].pinned;
    final next = !prev;
    _safeSetState(() {
      _all[idx].pinned = next;
      safeDebugLog(
          '[MyChatsScreen] togglePin chat=${maskDebugId(c.chatId)} pinned=$next');
      _all.sort(_compareChats);
      _applyFilter();
    });
    await _saveCache(_all, owner: owner.userId);
    if (!_peekOwnerCurrent(owner)) return;

    final chatId = c.chatId;
    if (chatId == null || chatId.isEmpty)
      return; // без chatId — только локально

    final ok = await _updateChatUserPinned(chatId: chatId, isPinned: next);
    if (ok || !_peekOwnerCurrent(owner)) return;

    _safeSetState(() {
      final i =
          _all.indexWhere((e) => _summaryIdentity(e) == _summaryIdentity(c));
      if (i == -1) return;
      _all[i].pinned = prev;
      _all.sort(_compareChats);
      _applyFilter();
    });
    await _saveCache(_all, owner: owner.userId);
    if (!mounted || !_peekOwnerCurrent(owner)) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Не удалось закрепить')),
    );
  }

  Future<void> _toggleMuteChat(_ChatSummary c, AuthOperationScope owner) async {
    final idx =
        _all.indexWhere((e) => _summaryIdentity(e) == _summaryIdentity(c));
    if (idx == -1) return;

    final prev = _all[idx].muted;
    final next = !prev;
    _safeSetState(() {
      _all[idx].muted = next;
      safeDebugLog(
          '[MyChatsScreen] toggleMute chat=${maskDebugId(c.chatId)} muted=$next');
      _applyFilter();
    });
    await _saveCache(_all, owner: owner.userId);
    if (!_peekOwnerCurrent(owner)) return;

    final chatId = c.chatId;
    if (chatId == null || chatId.isEmpty)
      return; // без chatId — только локально

    final ok = await _updateChatUserMuted(chatId: chatId, isMuted: next);
    if (ok || !_peekOwnerCurrent(owner)) return;

    _safeSetState(() {
      final i =
          _all.indexWhere((e) => _summaryIdentity(e) == _summaryIdentity(c));
      if (i == -1) return;
      _all[i].muted = prev;
      _applyFilter();
    });
    await _saveCache(_all, owner: owner.userId);
    if (!mounted || !_peekOwnerCurrent(owner)) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Не удалось изменить звук')),
    );
  }

  Future<bool> _updateChatUserPinned({
    required String chatId,
    required bool isPinned,
  }) async {
    final me = Supabase.instance.client.auth.currentUser?.id;
    if (me == null || me.isEmpty) return false;
    try {
      final rows = await Supabase.instance.client
          .from('chat_user_settings')
          .update({
            'is_pinned': isPinned,
            'updated_at': DateTime.now().toUtc().toIso8601String(),
          })
          .eq('user_id', me)
          .eq('chat_id', chatId)
          .select('chat_id');
      return rows.isNotEmpty;
    } catch (e) {
      debugPrint('[MyChatsScreen] update chat_user_settings pin error: $e');
      return false;
    }
  }

  Future<bool> _updateChatUserMuted({
    required String chatId,
    required bool isMuted,
  }) async {
    final me = Supabase.instance.client.auth.currentUser?.id;
    if (me == null || me.isEmpty) return false;
    try {
      final rows = await Supabase.instance.client
          .from('chat_user_settings')
          .update({
            'is_muted': isMuted,
            'updated_at': DateTime.now().toUtc().toIso8601String(),
          })
          .eq('user_id', me)
          .eq('chat_id', chatId)
          .select('chat_id');
      return rows.isNotEmpty;
    } catch (e) {
      debugPrint('[MyChatsScreen] update chat_user_settings mute error: $e');
      return false;
    }
  }

  Future<void> _archivePersonalChat(_ChatSummary c, AuthOperationScope owner) async {
    final chatId = c.chatId;
    if (chatId == null || chatId.isEmpty || !c.isDm) return;
    try {
      await ChatArchiveApi.setPersonalChatArchived(
        chatId: chatId,
        archived: true,
      );
      if (!_peekOwnerCurrent(owner)) return;
      _safeSetState(() {
        _all.removeWhere((e) => e.chatId == chatId);
        _applyFilter();
      });
      await _saveCache(_all, owner: owner.userId);
    } catch (e) {
      if (!mounted || !_peekOwnerCurrent(owner)) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Не удалось отправить в архив')),
      );
    }
  }

  Future<void> _hidePersonalChat(_ChatSummary c, AuthOperationScope owner) async {
    final chatId = c.chatId;
    if (chatId == null || chatId.isEmpty || !c.isDm) return;

    final scope = _observedScope;
    if (scope == null || !_peekOwnerCurrent(owner)) return;
    final confirmed = await _pushPeekDialog(DialogRoute<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Удалить переписку у себя?'),
        content: const Text(
          'Переписка исчезнет только у вас. Если собеседник напишет снова, диалог появится в сообщениях.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Отмена'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(ctx).colorScheme.error,
            ),
            child: const Text('Удалить'),
          ),
        ],
      ),
    ));
    if (confirmed != true || !_peekOwnerCurrent(owner)) return;

    try {
      await ChatArchiveApi.hidePersonalChatForMe(
          chatId: chatId, scope: scope, owner: owner);
      if (!_peekOwnerCurrent(owner)) return;
      _safeSetState(() {
        _all.removeWhere((e) => e.chatId == chatId);
        _applyFilter();
      });
      await _saveCache(_all, owner: owner.userId);
    } catch (e) {
      if (!mounted || !_peekOwnerCurrent(owner)) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Не удалось удалить переписку')),
      );
    }
  }

  void _scheduleSummariesReload() {
    _reloadDebounce?.cancel();
    _reloadDebounce = Timer(_reloadDebounceEvery, () {
      unawaited(_reloadSummariesFromRpc());
    });
  }

  Future<void> _reloadSummariesFromRpc() async {
    if (_boundaryInvalidated || _cacheOnly) return;
    if (_summariesInFlight) {
      _summariesQueued = true;
      return _summariesReloadCompleter?.future ?? Future<void>.value();
    }
    _summariesInFlight = true;
    final completer = Completer<void>();
    _summariesReloadCompleter = completer;
    AuthSessionScope? attemptScope;
    AuthOperationScope? attemptOwner;
    int? attemptRevision;
    try {
      do {
        _summariesQueued = false;
        final scope = AuthSessionScopeHost.maybeRead(context);
        if (scope == null) break;
        await scope.ready;
        final owner = scope.capture();
        final revision = ++_summaryRevision;
        attemptScope = scope;
        attemptOwner = owner;
        attemptRevision = revision;
        if (owner == null || !mounted) break;
        bool current() =>
            mounted && revision == _summaryRevision && scope.isCurrent(owner);
        final sb = Supabase.instance.client;
        if (sb.auth.currentUser == null) break;

        final projectCache = ProjectChatServerCache.qaInstance;
        final ticket =
            await projectCache?.begin(ProjectChatServerCache.summaryChatKey);
        if (!current()) break;
        final res = await sb.rpc('get_my_chat_summaries');
        if (!current()) break;
        _saveConfirmedSummaries(projectCache, ticket, res);
        final toMigrate = <Map<String, dynamic>>[];
        final list = _summariesFromServer(res, owner.userId, toMigrate);

        if (!current()) break;
        _safeSetState(() {
          _all = list;
          _applyFilter();
          _hydrated = true;
          _loading = false;
        });
        unawaited(_verifySummaryActions(list, scope, owner, revision));
        await _saveCache(list, owner: owner.userId);
        if (!current()) break;
        if (widget.enableRealtime) _subscribeChatsRealtime();
        await _migrateSettings(toMigrate);
      } while (_summariesQueued && mounted);
    } catch (e) {
      safeDebugLog(
          '[realtime] get_my_chat_summaries failed error=${e.runtimeType}');
      final scope = attemptScope, owner = attemptOwner;
      if (mounted && !_boundaryInvalidated && !_cacheOnly && scope != null &&
          owner != null && scope.isCurrent(owner) && attemptRevision == _summaryRevision) {
        _safeSetState(() => _loading = false);
      }
    } finally {
      final needsAnother = _summariesQueued && mounted;
      _summariesQueued = false;
      _summariesInFlight = false;
      if (!completer.isCompleted) completer.complete();
      if (identical(_summariesReloadCompleter, completer)) {
        _summariesReloadCompleter = null;
      }
      if (needsAnother) {
        unawaited(_reloadSummariesFromRpc());
      }
    }
  }

  Future<void> _refreshAfterReturningFromChat() async {
    _reloadDebounce?.cancel();
    _reloadDebounce = null;
    await _reloadSummariesFromRpc();
  }

  void _subscribeChatsRealtime() {
    final uid = Supabase.instance.client.auth.currentUser?.id;
    if (uid == null || uid.isEmpty) return;
    if (_channel != null) return;
    final scope = AuthSessionScopeHost.maybeRead(context);
    final owner = scope?.capture();
    if (scope == null || owner == null || owner.userId != uid) return;
    final testSubscribe = widget.onRealtimeSubscribe;
    if (testSubscribe != null) {
      testSubscribe(uid);
      return;
    }
    void onChange(PostgresChangePayload _) {
      if (mounted && !_boundaryInvalidated && !_cacheOnly && scope.isCurrent(owner)) {
        _scheduleSummariesReload();
      }
    }

    final userFilter = PostgresChangeFilter(
      type: PostgresChangeFilterType.eq,
      column: 'user_id',
      value: uid,
    );

    _channel = Supabase.instance.client
        .channel('public:my_chats:$uid')
        .onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'messages',
          callback: onChange,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'messages',
          callback: onChange,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.delete,
          schema: 'public',
          table: 'messages',
          callback: onChange,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'chat_reads',
          filter: userFilter,
          callback: onChange,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'chat_reads',
          filter: userFilter,
          callback: onChange,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.delete,
          schema: 'public',
          table: 'chat_reads',
          filter: userFilter,
          callback: onChange,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'chat_user_settings',
          filter: userFilter,
          callback: onChange,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'chat_user_settings',
          filter: userFilter,
          callback: onChange,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.delete,
          schema: 'public',
          table: 'chat_user_settings',
          filter: userFilter,
          callback: onChange,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'chat_members',
          filter: userFilter,
          callback: onChange,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'chat_members',
          filter: userFilter,
          callback: onChange,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.delete,
          schema: 'public',
          table: 'chat_members',
          filter: userFilter,
          callback: onChange,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'chats',
          callback: onChange,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'chats',
          callback: onChange,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.delete,
          schema: 'public',
          table: 'chats',
          callback: onChange,
        )
        .subscribe();
  }

  String _summaryIdentity(_ChatSummary c) {
    final chatId = c.chatId;
    if (chatId != null && chatId.isNotEmpty) return 'chat:$chatId';
    if (c.isDm && (c.peerId ?? '').isNotEmpty) return 'dm:${c.peerId}';
    if (c.team.id.isNotEmpty) return 'team:${c.team.id}';
    return 'title:${c.title}';
  }

  Future<void> _confirmForwardRecipient(_ChatSummary recipient) async {
    if (_resolvingForwardRecipient) return;
    final route = ModalRoute.of(context);
    final owner = _visibleOwner;
    final selection = _summaryIdentity(recipient);
    bool current() => mounted &&
        route?.isCurrent == true &&
        !_boundaryInvalidated &&
        identical(owner, _visibleOwner) &&
        (widget.pickIsCurrent?.call() ?? false) &&
        _forwardSelection == selection &&
        _visible.any((summary) => _summaryIdentity(summary) == selection);

    if (!current()) return;
    FocusScope.of(context).unfocus();
    setState(() => _resolvingForwardRecipient = true);
    try {
      final peerId = recipient.peerId;
      final isDm = recipient.isDm && peerId != null && peerId.isNotEmpty;
      String? chatId = recipient.chatId;
      if (isDm) {
        chatId = await resolveForwardTargetForSession(
          current,
          () => DmApi.getOrCreateChatId(peerId: peerId),
        );
      } else if (chatId == null || chatId.isEmpty) {
        final row = await resolveForwardTargetForSession(
          current,
          () => Supabase.instance.client
              .from('chats')
              .select('id')
              .eq('team_id', recipient.team.id)
              .eq('type', 'team_main')
              .limit(1)
              .maybeSingle(),
        );
        chatId = row?['id']?.toString();
      }
      if (!current()) return;
      final confirmedId = chatId;
      if (confirmedId == null || confirmedId.isEmpty) {
        throw StateError('Forward recipient unavailable');
      }
      if (!mounted) return;
      Navigator.of(context).pop(
        ForwardTarget(
          chatId: confirmedId,
          title: recipient.title,
          mode: isDm ? ChatMode.dm : ChatMode.team,
          avatarUrl: recipient.avatarUrl,
          open: (sourceContext) async {
            if (isDm) {
              final team = sourceContext.read<TeamCubit>();
              await Navigator.of(sourceContext).push(MaterialPageRoute(
                builder: (_) => BlocProvider.value(
                  value: team,
                  child: DirectChatScreen(
                    peerId: peerId,
                    peerName: recipient.title,
                    peerAvatarUrl: recipient.avatarUrl,
                    initialChatId: confirmedId,
                  ),
                ),
              ));
            } else {
              await Navigator.of(sourceContext).push(MaterialPageRoute(
                builder: (_) => TeamDetailsScreen(
                  team: recipient.team,
                  initialTabIndex: 1,
                ),
              ));
            }
          },
        ),
      );
    } catch (_) {
      if (mounted && current()) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('Не удалось открыть чат для пересылки.')),
        );
      }
    } finally {
      if (mounted && identical(owner, _visibleOwner)) {
        setState(() => _resolvingForwardRecipient = false);
      }
    }
  }

  Future<void> _openChat(_ChatSummary c, AuthOperationScope owner) async {
    if (c.isDm && (c.peerId?.isNotEmpty ?? false)) {
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => BlocProvider.value(
            value: context.read<TeamCubit>(),
            child: DirectChatScreen(
              peerId: c.peerId!,
              peerName: c.title,
              peerAvatarUrl: c.avatarUrl,
              initialChatId: c.chatId,
            ),
          ),
        ),
      );
      if (_peekOwnerCurrent(owner)) await _refreshAfterReturningFromChat();
      return;
    }

    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => TeamDetailsScreen(
          team: c.team,
          initialTabIndex: 1,
        ),
      ),
    );
    if (_peekOwnerCurrent(owner)) await _refreshAfterReturningFromChat();
  }

  Future<void> _markChatRead(_ChatSummary c, AuthOperationScope owner) async {
    final chatId = c.chatId;
    final permit = captureChatReadOwner(context);
    bool current() => _peekOwnerCurrent(owner) && (permit?.current() ?? false);
    if (!current()) return;
    setState(() {
      final idx =
          _all.indexWhere((e) => _summaryIdentity(e) == _summaryIdentity(c));
      if (idx != -1) _all[idx].unread = 0;
      _applyFilter();
    });
    await _saveCache(_all, owner: owner.userId);
    if (chatId != null && chatId.isNotEmpty && current()) {
      await _markChatReadServerSide(chatId, current);
      if (current()) await _refreshUnreadFor(chatId, current);
    }
  }

  void _resetSearchForSession() {
    _searchDebounce?.cancel();
    _searchController.clear();
    _query = '';
    _forwardSelection = null;
    _resolvingForwardRecipient = false;
  }

  void _onSearchChanged(String text) {
    _searchDebounce?.cancel();
    final query = text.trim();
    void apply() => _safeSetState(() {
          _query = query;
          _applyFilter();
        });
    // A hidden recipient must stop being actionable in the very same frame.
    if (widget.pickMode || query.isEmpty) {
      apply();
    } else {
      _searchDebounce = Timer(const Duration(milliseconds: 160), apply);
    }
  }

  // Called during initial hydration or in the same setState as the new rows.
  void _applyFilter() {
    final query = _query.toLowerCase();
    _visible = query.isEmpty
        ? List.of(_all)
        : _all.where((c) {
            if (c.title.toLowerCase().contains(query) ||
                (c.subtitle ?? '').toLowerCase().contains(query)) return true;
            // Hidden and unverified previews must not leak via search hits.
            if (c.verifiedPreview == '') return false;
            return (c.lastAuthor ?? '').toLowerCase().contains(query) ||
                (c.verifiedPreview ?? c.lastMsgPreview ?? '')
                    .toLowerCase()
                    .contains(query);
          }).toList();
    if (_forwardSelection != null &&
        !_visible.any((row) => _summaryIdentity(row) == _forwardSelection)) {
      _forwardSelection = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_boundaryInvalidated)
      return const Scaffold(
          body: Center(child: Text('Сохранённые чаты недоступны.')));
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    final searchFill =
        theme.colorScheme.surfaceContainerHighest.withValues(alpha: .55);
    final dividerOpacity = isDark ? .24 : .35;
    final selectedRecipient = widget.pickMode
        ? _visible.where((summary) => _summaryIdentity(summary) == _forwardSelection).firstOrNull
        : null;


    return Scaffold(
      appBar: AppBar(
        centerTitle: true,
        title: Text(widget.pickMode ? 'Переслать в чат' : 'Сообщения'),
        leading: widget.pickMode
            ? IconButton(
                tooltip: 'Отмена',
                icon: const Icon(Icons.close_rounded),
                onPressed: () => Navigator.of(context).pop(),
              )
            : null,
        actions: [
          if (!_cacheOnly && !widget.pickMode)
            PopupMenuButton<String>(
              tooltip: 'Ещё',
              padding: EdgeInsets.zero,
              icon: const Icon(Icons.more_vert),
              onSelected: (value) async {
                if (value == 'archive') {
                  final team = context.read<TeamCubit>();
                  await Navigator.of(context).push<void>(
                    MaterialPageRoute(
                      builder: (_) => BlocProvider.value(
                        value: team,
                        child: const ArchiveScreen(),
                      ),
                    ),
                  );
                  if (mounted) await _refreshAfterReturningFromChat();
                }
              },
              itemBuilder: (ctx) => const [
                PopupMenuItem<String>(
                  value: 'archive',
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.archive_outlined),
                    title: Text('Архив'),
                    dense: true,
                  ),
                ),
              ],
            ),
        ],
      ),
      body: Column(
        children: [
          // компактный поиск
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 2),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: TextField(
                controller: _searchController,
                onChanged: _onSearchChanged,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  hintText: 'Поиск по чатам',
                  prefixIcon: const Icon(Icons.search, size: 20),
                  suffixIcon: _query.isEmpty
                      ? null
                      : IconButton(
                          tooltip: 'Очистить поиск',
                          icon: const Icon(Icons.close_rounded, size: 20),
                          onPressed: () {
                            _searchController.clear();
                            _onSearchChanged('');
                          },
                        ),
                  isDense: true,
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                  filled: true,
                  fillColor: searchFill,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                    borderSide: BorderSide.none,
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                    borderSide: BorderSide.none,
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                    borderSide: BorderSide(
                        color: theme.colorScheme.primary, width: 1.5),
                  ),
                ),
              ),
            ),
          ),

          // список — только «между» разделители (без верхнего)
          Expanded(
            child: (_loading && !_hydrated)
                ? const _SkeletonList()
                : _cacheOnly && _cachedUnavailable
                    ? const Center(child: Text('Сохранённые чаты недоступны.'))
                    : RefreshIndicator(
                        onRefresh: _load,
                        child: ListView.separated(
                          key: const PageStorageKey('chats_list'),
                          physics: const AlwaysScrollableScrollPhysics(),
                          padding: EdgeInsets.only(
                            left: 6,
                            right: 6,
                            top: 4,
                            bottom: MediaQuery.of(context).padding.bottom + 12,
                          ),
                          itemCount: _visible.isEmpty && _hydrated
                              ? 1
                              : _visible.length,
                          separatorBuilder: (ctx, i) =>
                              _ThinDivider(opacity: dividerOpacity),
                          itemBuilder: (ctx, i) {
                            if (_visible.isEmpty) {
                              return Padding(
                                padding: const EdgeInsets.all(24),
                                child: Text(
                                  _query.isEmpty
                                      ? 'Пока нет чатов'
                                      : 'Чаты не найдены',
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                  textAlign: TextAlign.center,
                                ),
                              );
                            }
                            final c = _visible[i];
                            if (widget.pickMode) {
                              final key = _summaryIdentity(c);
                              final selected = key == _forwardSelection;
                              return ListTile(
                                key: ValueKey(key),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(14),
                                ),
                                selected: selected,
                                selectedTileColor:
                                    theme.colorScheme.primaryContainer.withValues(alpha: .55),
                                selectedColor: theme.colorScheme.onPrimaryContainer,
                                leading: Icon(c.isDm
                                    ? Icons.person_outline_rounded
                                    : Icons.groups_outlined),
                                title: Text(c.title, maxLines: 2, overflow: TextOverflow.ellipsis),
                                subtitle: Text(c.isDm ? 'Личный чат' : 'Команда'),
                                trailing: selected ? const Icon(Icons.check_rounded) : null,
                                onTap: _resolvingForwardRecipient
                                    ? null
                                    : () {
                                        FocusScope.of(context).unfocus();
                                        setState(() => _forwardSelection = key);
                                      },
                              );
                            }
                            return KeyedSubtree(
                              key: ValueKey(c.chatId ?? c.title),
                              child: _ChatRow(
                                data: c,
                                allowNetworkAvatar: !_cacheOnly,
                                onTap: () async {
                                  if (_cacheOnly) {
                                    await _openCachedChat(c);
                                    return;
                                  }
                                  debugPrint(
                                      '[MyChatsScreen] onTap -> \'${c.title}\'');
                                  if (c.isDm &&
                                      (c.peerId?.isNotEmpty ?? false)) {
                                    await Navigator.of(context).push(
                                      MaterialPageRoute(
                                        builder: (_) => BlocProvider.value(
                                          value: context.read<TeamCubit>(),
                                          child: DirectChatScreen(
                                            peerId: c.peerId!,
                                            peerName: c.title,
                                            peerAvatarUrl: c.avatarUrl,
                                            initialChatId: c.chatId,
                                          ),
                                        ),
                                      ),
                                    );
                                    await _refreshAfterReturningFromChat();
                                    return;
                                  }

                                  await Navigator.of(context).push(
                                    MaterialPageRoute(
                                      builder: (_) => TeamDetailsScreen(
                                        team: c.team,
                                        initialTabIndex: 1,
                                      ),
                                    ),
                                  );
                                  await _refreshAfterReturningFromChat();
                                },
                                onLongPressStart: _cacheOnly
                                    ? null
                                    : (details) {
                                        safeDebugLog(
                                            '[MyChatsScreen] onLongPress chat=${maskDebugId(c.chatId)}');
                                        HapticFeedback.mediumImpact();
                                        _showPeek(c,
                                            pressPosition:
                                                details.globalPosition);
                                      },
                              ),
                            );
                          },
                        ),
                      ),
          ),
          if (widget.pickMode)
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (selectedRecipient != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Text(
                          'Кому: ${selectedRecipient.title}',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyMedium,
                        ),
                      ),
                    FilledButton(
                      onPressed: selectedRecipient == null || _resolvingForwardRecipient
                          ? null
                          : () => unawaited(_confirmForwardRecipient(selectedRecipient)),
                      child: Text(_resolvingForwardRecipient ? 'Открываем чат…' : 'Продолжить'),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  bool _peekOwnerCurrent(AuthOperationScope owner) =>
      mounted &&
      !_boundaryInvalidated &&
      !_cacheOnly &&
      _visibleOwner == owner &&
      _observedScope?.matchesSession(
          owner, Supabase.instance.client.auth.currentSession) == true;

  Future<T?> _pushPeekDialog<T>(PopupRoute<T> route) async {
    _peekDialog = route;
    try {
      return await Navigator.of(context, rootNavigator: true).push(route);
    } finally {
      // A confirmation may already have replaced its originating preview.
      if (identical(_peekDialog, route)) _peekDialog = null;
    }
  }

  void _removePeekDialog() {
    final route = _peekDialog;
    if (route == null) return;
    _peekDialog = null;
    void remove() {
      // Another dialog may be above the preview on the root navigator.
      if (route.isActive) route.navigator?.removeRoute(route);
    }
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) => remove());
    } else {
      remove();
    }
  }

  void _showPeek(_ChatSummary c, {Offset? pressPosition}) {
    final owner = _visibleOwner;
    if (owner == null || !_peekOwnerCurrent(owner) || !_visible.contains(c) ||
        _peekDialog != null) return;

    late final RawDialogRoute<void> route;
    bool current() => identical(_peekDialog, route) &&
        route.isActive && _peekOwnerCurrent(owner);
    void act(Future<void> Function(_ChatSummary, AuthOperationScope) action) {
      if (!current() || !route.isCurrent) return;
      route.navigator!.pop();
      if (_peekOwnerCurrent(owner)) unawaited(action(c, owner));
    }

    route = RawDialogRoute<void>(
      barrierDismissible: true,
      barrierLabel: 'peek',
      barrierColor: Colors.black.withValues(alpha: 0.24),
      transitionDuration: const Duration(milliseconds: 160),
      pageBuilder: (_, __, ___) => const SizedBox.shrink(),
      transitionBuilder: (_, anim, __, ___) {
        if (!_peekOwnerCurrent(owner)) return const SizedBox.shrink();
        final curved =
            CurvedAnimation(parent: anim, curve: Curves.easeOutCubic);
        return Opacity(
          opacity: curved.value,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final maxW = constraints.maxWidth;
              final maxH = constraints.maxHeight;
              final previewW = maxW > 560 ? 520.0 : maxW * 0.94; // как и было
              final mq = MediaQuery.of(context);
              final safeTop = mq.padding.top;
              final safeBottom = mq.padding.bottom;
              // одинаковый зазор сверху и по бокам
              final sideGap = (maxW - previewW) / 2.0;
              final topOffset = safeTop + sideGap;

              final menuItems = c.isDm ? 6 : 4;
              final double kMenuEst = _peekMenuItemHeight * menuItems;
              const double kGapPreviewToMenu = 10.0;

              // итог: оставляем место под меню + нижнюю безопасную зону
              final double previewH = math.max(
                220.0,
                math.min(
                  maxH * 0.58,
                  maxH -
                      topOffset -
                      (kMenuEst + kGapPreviewToMenu + safeBottom + 8),
                ),
              );

              return Stack(
                children: [
                  // карточка предпросмотра
                  Positioned(
                    top: topOffset,
                    left: sideGap,
                    width: previewW,
                    height: previewH,
                    child: Transform.scale(
                      scale: 0.95 + 0.05 * curved.value,
                      child: _ChatPeekSheet(
                        width: previewW,
                        height: previewH,
                        team: c.team,
                        chatId: c.chatId, // DM: реальный chatId
                        isDm: c.isDm,
                        ownerId: owner.userId,
                        isCurrent: current,
                        onOpenChat: () => act(_openChat),
                      ),
                    ),
                  ),

                  Positioned(
                    top: topOffset + previewH + kGapPreviewToMenu,
                    right: sideGap,
                    child: _PeekContextMenu(
                      pinned: c.pinned,
                      muted: c.muted,
                      hasUnread: c.unread > 0,
                      isDm: c.isDm,
                      onOpen: () => act(_openChat),
                      onTogglePin: () => act(_togglePinChat),
                      onToggleMute: () => act(_toggleMuteChat),
                      onMarkRead: () => act(_markChatRead),
                      onArchive: c.isDm ? () => act(_archivePersonalChat) : null,
                      onHideForMe: c.isDm ? () => act(_hidePersonalChat) : null,
                    ),
                  ),
                ],
              );
            },
          ),
        );
      },
    );
    unawaited(_pushPeekDialog(route));
  }

  // билдер превью по ряду messages / RPC summary
  String _buildPreviewFromRow(Map row) {
    String? fgPreviewFromText(String s) => summaryForwardPreview(s);

    // 0) карточка (topic_selection / collection / assignment) — никогда не
    // показываем сырой JSON, только человекочитаемый превью.
    final dynamic rawContent = row['content'];
    final cardEnvelope = ChatCardEnvelope.tryParse(rawContent) ??
        ChatCardEnvelope.tryParse((row['body'] ?? '').toString());
    if (cardEnvelope != null) {
      return summaryCardPreview(cardEnvelope);
    }

    // 1) сначала пробуем body (явный текст)
    final body = (row['body'] ?? '').toString().trim();
    if (body.isNotEmpty && !ChatCardPreview.looksLikeCardJson(body)) {
      final fg = fgPreviewFromText(body);
      return fg ?? body;
    }

    // 2) если нет body — пробуем content (вдруг там JSON или строка)
    if (rawContent is String && rawContent.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawContent);
        if (decoded is Map && decoded['text'] != null) {
          final txt = decoded['text'].toString().trim();
          if (txt.isNotEmpty) {
            final fg = fgPreviewFromText(txt);
            return fg ?? txt;
          }
        }
      } catch (_) {
        // не JSON → вернуть строку как есть (но без FG-маркера)
        final s = rawContent.trim();
        if (s.isNotEmpty && !ChatCardPreview.looksLikeCardJson(s)) {
          final fg = fgPreviewFromText(s);
          return fg ?? s;
        }
      }
    } else if (rawContent is Map) {
      final txt = (rawContent['text'] ?? '').toString().trim();
      if (txt.isNotEmpty) {
        final fg = fgPreviewFromText(txt);
        return fg ?? txt;
      }
    }

    // 3) вложения по типу сообщения
    final msgType = (row['msg_type'] ?? '').toString();
    if (msgType == 'file' || msgType == 'image') {
      return '📎 Вложение';
    }

    // 4) fallback
    return 'Сообщение';
  }

  void _saveConfirmedSummaries(ProjectChatServerCache? cache,
      ProjectChatPageTicket? ticket, Object? raw) {
    if (cache == null || ticket == null || raw is! List) return;
    try {
      final rows = <Map<String, dynamic>>[];
      for (final value in raw) {
        if (value is! Map || value.keys.any((key) => key is! String)) return;
        final row = Map<String, dynamic>.from(value);
        if (row['chat_id'] is! String ||
            (row['chat_id'] as String).isEmpty ||
            row['chat_type'] is! String ||
            row['unread_count'] is! int ||
            row['is_pinned'] is! bool ||
            row['is_muted'] is! bool) return;
        final summary = _summaryFromRpcRow(row);
        if (summary.isDm && (summary.peerId == null || summary.peerId!.isEmpty))
          return;
        final mapped = _summaryToMap(summary);
        final kind = row['team_kind'];
        if (!summary.isDm && (kind == 'subject' || kind == 'group_space')) {
          (mapped['team'] as Map<String, dynamic>)['kind'] = kind;
        }
        rows.add(mapped);
      }
      unawaited(
          cache.saveSummaries(ticket, rows).catchError((Object _) => false));
    } catch (_) {/* Keep existing v2 on malformed server responses. */}
  }

  void _onCachedAccessChanged() {
    if (!mounted ||
        widget.cachedCapabilities?.mode == SessionCapabilityMode.cacheOnly)
      return;
    _summaryRevision++;
    setState(() {
      _resetSearchForSession();
      _all = [];
      _visible = [];
      _hydrated = false;
      _loading = false;
      _cachedUnavailable = true;
    });
  }

  Future<void> _loadScopedSummaries() async {
    final cache = widget.cachedStore, caps = widget.cachedCapabilities;
    if (cache == null || caps == null) {
      if (mounted)
        setState(() {
          _loading = false;
          _cachedUnavailable = true;
        });
      return;
    }
    final permit = caps.capture(SessionCapability.cachedRead);
    if (permit == null) {
      if (mounted)
        setState(() {
          _loading = false;
          _cachedUnavailable = true;
        });
      return;
    }
    List<Map<String, dynamic>>? rows;
    try {
      rows = await cache.readSummaries(caps);
    } catch (_) {
      rows = null;
    }
    if (!mounted ||
        !_cacheOnly ||
        !identical(widget.cachedStore, cache) ||
        !identical(widget.cachedCapabilities, caps) ||
        caps.mode != SessionCapabilityMode.cacheOnly ||
        !caps.permits(permit, SessionCapability.cachedRead)) return;
    if (rows == null) {
      setState(() {
        _all = [];
        _visible = [];
        _loading = false;
        _hydrated = false;
        _cachedUnavailable = true;
      });
      return;
    }
    try {
      final list = rows.map((row) {
        final item = _summaryFromMap(row);
        // The cache contains no live availability proof for action cards.
        if (row['lastActionCard'] == true) item.verifiedPreview = '';
        return item;
      }).toList()..sort(_compareChats);
      setState(() {
        _all = list;
        _applyFilter();
        _loading = false;
        _hydrated = true;
        _cachedUnavailable = false;
      });
    } catch (_) {
      setState(() {
        _all = [];
        _visible = [];
        _loading = false;
        _hydrated = false;
        _cachedUnavailable = true;
      });
    }
  }

  Future<void> _openCachedChat(_ChatSummary c) async {
    if (!mounted) return;
    final cache = widget.cachedStore;
    final caps = widget.cachedCapabilities;
    final permit = caps?.capture(SessionCapability.cachedRead);
    final chatId = c.chatId;
    final peerId = c.peerId;
    if (!_boundaryInvalidated &&
        cache != null &&
        caps != null &&
        caps.mode == SessionCapabilityMode.cacheOnly &&
        permit != null &&
        caps.permits(permit, SessionCapability.cachedRead) &&
        c.isDm &&
        chatId != null &&
        chatId.isNotEmpty &&
        peerId != null &&
        peerId.isNotEmpty) {
      final route = MaterialPageRoute<void>(
        builder: (_) => DirectChatScreen(
          peerId: peerId,
          peerName: c.title,
          initialChatId: chatId,
          cachedStore: cache,
          cachedCapabilities: caps,
        ),
      );
      final marker = ReconnectChatIntent.instance.register(scope: cache.scope,
          route: route, chatId: chatId, targetId: peerId, dm: true);
      try { await Navigator.of(context).push(route); }
      finally { ReconnectChatIntent.instance.closed(marker); }
      return;
    }
    if (!_boundaryInvalidated &&
        cache != null &&
        caps != null &&
        caps.mode == SessionCapabilityMode.cacheOnly &&
        permit != null &&
        caps.permits(permit, SessionCapability.cachedRead) &&
        !c.isDm &&
        chatId != null &&
        chatId.isNotEmpty &&
        c.team.id.isNotEmpty) {
      final route = MaterialPageRoute<void>(
        builder: (_) => TeamDetailsScreen(
            team: c.team,
            initialTabIndex: 1,
            cachedStore: cache,
            cachedCapabilities: caps,
            cachedChatId: chatId),
      );
      final marker = ReconnectChatIntent.instance.register(scope: cache.scope,
          route: route, chatId: chatId, targetId: c.team.id, dm: false);
      try { await Navigator.of(context).push(route); }
      finally { ReconnectChatIntent.instance.closed(marker); }
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Сохранённый чат пока недоступен.')));
  }

  Future<void> _hydrateFromCache() async {
    try {
      final revision = _summaryRevision;
      bool valid() => mounted && !_boundaryInvalidated && !_cacheOnly &&
          revision == _summaryRevision && !_hydrated;
      if (!valid()) return;
      final scope = AuthSessionScopeHost.maybeRead(context);
      if (scope == null) return;
      await scope.ready;
      if (!valid()) return;
      final owner = scope.capture();
      if (owner == null || owner.userId != _currentUserId) return;
      final s = await (widget.readSummaryCache ?? ChatSummariesCache.read)(owner.userId);
      if (s == null || s.isEmpty) return;
      if (!valid() || !scope.isCurrent(owner) || owner.userId != _currentUserId) return;
      _applyCachedRaw(s, notify: true);
      unawaited(_hydrateUnresolvedDmTitles());
    } catch (_) {}
  }

  void _applyCachedRaw(String rawJson, {required bool notify}) {
    final raw = (jsonDecode(rawJson) as List).cast<Map<String, dynamic>>();
    final list = raw.map((row) => _summaryFromMap(row, legacy: true)).toList()
      ..sort(_compareChats);
    void apply() {
      _all = list;
      _applyFilter();
      _hydrated = true;
      _loading = false;
    }

    if (notify) {
      _safeSetState(apply);
    } else {
      apply();
    }
  }

  Future<void> _saveCache(List<_ChatSummary> list, {String? owner}) async {
    try {
      final data = jsonEncode(list.map(_summaryToMap).toList());
      await ChatSummariesCache.write(owner ?? _currentUserId, data);
    } catch (_) {}
  }

  Map<String, dynamic> _summaryToMap(_ChatSummary c) => {
        'team': {
          'id': c.team.id,
          'name': c.team.name,
          'teacher': c.team.teacher,
          'groupCode': c.team.groupCode,
          'icon': c.team.icon,
          if (c.team.kind == 'subject' || c.team.kind == 'group_space')
            'kind': c.team.kind,
        },
        'title': c.title,
        'subtitle': c.subtitle,
        'lastAuthor': c.lastAuthor,
        'lastMsgPreview': c.lastMsgPreview,
        if (c.hasActionCard) 'lastActionCard': true,
        'lastTime': c.lastTime?.toIso8601String(),
        'unread': c.unread,
        'pinned': c.pinned,
        'muted': c.muted,
        'chatId': c.chatId,
        'lastMessageId': c.lastMessageId,
        'isDm': c.isDm,
        'peerId': c.peerId,
        'avatarUrl': c.avatarUrl,
      };

  _ChatSummary _summaryFromMap(Map<String, dynamic> m, {bool legacy = false}) {
    final tm = (m['team'] as Map<String, dynamic>);
    final t = Team(
      id: tm['id'] as String,
      name: tm['name'] as String,
      icon: (tm['icon'] ?? '') as String,
      teacher: (tm['teacher'] ?? '') as String,
      groupCode: (tm['groupCode'] ?? '') as String,
      kind: tm['kind'] == 'group_space' || tm['kind'] == 'subject'
          ? tm['kind'] as String
          : 'unknown',
    );
    final isDm = (m['isDm'] ?? false) as bool;
    final titleRaw = (m['title'] ?? '') as String;
    final ambiguousLegacy = legacy && !isDm && t.kind == 'unknown';
    final summary = _ChatSummary(
      team: t,
      title: ambiguousLegacy ? 'Чат' : isDm ? normalizeDmTitle(titleRaw) :
          t.kind == 'group_space' ? 'Чат группы' : titleRaw,
      subtitle: m['subtitle'] as String?,
      lastAuthor: m['lastAuthor'] as String?,
      lastMsgPreview: summaryForwardPreview(m['lastMsgPreview']) ??
          m['lastMsgPreview'] as String?,
      lastTime: m['lastTime'] != null
          ? DateTime.tryParse(m['lastTime'] as String)
          : null,
      unread: (m['unread'] ?? 0) as int,
      pinned: (m['pinned'] ?? false) as bool,
      muted: (m['muted'] ?? false) as bool,
      chatId: m['chatId'] as String?,
      lastMessageId: m['lastMessageId'] as String?,
      isDm: isDm,
      peerId: m['peerId'] as String?,
      avatarUrl: m['avatarUrl'] as String?,
      hasActionCard: m['lastActionCard'] == true,
    );
    if (ambiguousLegacy || m['lastActionCard'] == true) {
      summary.verifiedPreview = '';
    }
    return summary;
  }

  // ➜ NEW: обновить unread для одного чата по RPC и переложить в список + кэш
  Future<void> _refreshUnreadFor(String chatId, bool Function() current) async {
    if (!current()) return;
    try {
      final res = await Supabase.instance.client
          .rpc('get_unread_in_chat', params: {'p_chat_id': chatId});

      int unread = 0;
      if (res is List && res.isNotEmpty) {
        final m = Map<String, dynamic>.from(res.first as Map);
        unread = (m['unread_count'] ?? 0) as int;
      } else if (res is Map) {
        final m = Map<String, dynamic>.from(res);
        unread = (m['unread_count'] ?? 0) as int;
      }

      if (!current()) return;
      setState(() {
        final idx = _all.indexWhere((e) => e.chatId == chatId);
        if (idx != -1) {
          _all[idx].unread = unread;
          _all.sort(_compareChats);
          _applyFilter();
        }
      });
      _saveCache(_all);
    } catch (_) {/* тихо */}
  }
}

class _ChatSummary {
  final Team team;
  String title;
  final String? subtitle;
  String? lastAuthor; // ← отдельная строка «кто написал»
  String? lastMsgPreview; // ← отдельная строка «сообщение»
  DateTime? lastTime;
  int unread;
  bool pinned;
  bool muted;
  String? chatId;
  // ➜ NEW: последний message id для точного обновления превью
  String? lastMessageId;
  // ➜ NEW: DM meta
  final bool isDm;
  final String? peerId;
  String? avatarUrl;
  final SummaryActionCard? actionCard;
  final bool hasActionCard;
  String? verifiedPreview;

  _ChatSummary({
    required this.team,
    required this.title,
    this.subtitle,
    this.lastAuthor,
    this.lastMsgPreview,
    this.lastTime,
    this.unread = 0,
    this.pinned = false,
    this.muted = false,
    this.chatId,
    this.lastMessageId,
    this.isDm = false,
    this.peerId,
    this.avatarUrl,
    this.actionCard,
    this.hasActionCard = false,
  });
}

class _ChatRow extends StatelessWidget {
  final _ChatSummary data;
  final bool allowNetworkAvatar;
  final VoidCallback onTap;
  final GestureLongPressStartCallback? onLongPressStart;

  const _ChatRow({
    required this.data,
    this.allowNetworkAvatar = true,
    required this.onTap,
    this.onLongPressStart,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final t = theme.textTheme;
    final onSurface = theme.colorScheme.onSurface;
    final onSurfaceVar =
        (t.bodyMedium?.color ?? Colors.black).withValues(alpha: 0.72);
    final unread = data.unread > 0;
    final muted = data.muted;
    final accent = Theme.of(context).colorScheme.primary;
    final author = data.verifiedPreview == ''
        ? (data.subtitle ?? '')
        : (data.lastAuthor?.isNotEmpty ?? false)
        ? data.lastAuthor!
        : (data.subtitle ?? '');
    final preview = data.verifiedPreview ?? data.lastMsgPreview ?? '';

    final time = localChatSummaryTime(data.lastTime);

    return Material(
      color: Colors.transparent,
      child: GestureDetector(
        onLongPressStart: onLongPressStart,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            child: Row(
              children: [
                _BubbleAvatar(
                    label: data.title,
                    muted: data.muted,
                    avatarUrl: allowNetworkAvatar ? data.avatarUrl : null),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              data.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: t.titleSmall?.copyWith(
                                color: onSurface,
                                fontWeight:
                                    unread ? FontWeight.w800 : FontWeight.w700,
                              ),
                            ),
                          ),
                          if (time.isNotEmpty) ...[
                            const SizedBox(width: 8),
                            Text(time,
                                style: t.labelSmall?.copyWith(
                                  color:
                                      unread && !muted ? accent : onSurfaceVar,
                                  fontWeight: unread && !muted
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                )),
                          ],
                        ],
                      ),
                      const SizedBox(height: 5),
                      Row(
                        children: [
                          Expanded(
                            child: Row(
                              children: [
                                if (author.isNotEmpty)
                                  Flexible(
                                    flex: 2,
                                    child: Text(
                                      author,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: t.bodyMedium?.copyWith(
                                        color: onSurfaceVar,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                if (author.isNotEmpty && preview.isNotEmpty)
                                  Text(
                                      data.lastAuthor?.isNotEmpty == true
                                          ? ': '
                                          : ' · ',
                                      style: t.bodyMedium
                                          ?.copyWith(color: onSurfaceVar)),
                                if (preview.isNotEmpty)
                                  Expanded(
                                    flex: 3,
                                    child: Text(
                                      preview,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: t.bodyMedium?.copyWith(
                                        color: unread && !muted
                                            ? onSurface
                                            : onSurfaceVar,
                                        fontWeight: unread && !muted
                                            ? FontWeight.w600
                                            : FontWeight.w400,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          if (data.unread > 0) ...[
                            const SizedBox(width: 8),
                            _UnreadBadge(count: data.unread, muted: data.muted),
                          ] else if (data.pinned) ...[
                            const SizedBox(width: 8),
                            Icon(Icons.push_pin_outlined,
                                size: 16, color: onSurfaceVar),
                          ],
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ThinDivider extends StatelessWidget {
  final double opacity;
  const _ThinDivider({this.opacity = .35});

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).dividerColor.withValues(alpha: opacity);
    return Padding(
      padding: const EdgeInsets.only(left: 72, right: 14), // отступ под аватар
      child: Divider(height: 0, thickness: 0.6, color: c),
    );
  }
}

class _BubbleAvatar extends StatelessWidget {
  final String label;
  final bool muted;
  final String? avatarUrl;
  const _BubbleAvatar(
      {required this.label, required this.muted, this.avatarUrl});

  @override
  Widget build(BuildContext context) {
    if (avatarUrl != null && avatarUrl!.isNotEmpty) {
      return Stack(
        clipBehavior: Clip.none,
        children: [
          CircleAvatar(
            radius: 26,
            backgroundImage: NetworkImage(avatarUrl!),
            backgroundColor: Colors.transparent,
          ),
          if (muted)
            Positioned(
              right: -3,
              bottom: -3,
              child: Container(
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.surface,
                    shape: BoxShape.circle),
                child: const Icon(Icons.volume_off_rounded, size: 16),
              ),
            ),
        ],
      );
    }

    final ch = (label.trim().isNotEmpty ? label.trim().characters.first : '•')
        .toUpperCase();
    final colors = _gradientFromString(label);
    final surface = Theme.of(context).colorScheme.surface;

    return Stack(
      clipBehavior: Clip.none,
      children: [
        Container(
          width: 52,
          height: 52,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(26),
            gradient: LinearGradient(
              colors: colors,
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
          ),
          alignment: Alignment.center,
          child: Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: surface,
              borderRadius: BorderRadius.circular(22),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: .06),
                  blurRadius: 6,
                  offset: const Offset(0, 2),
                ),
              ],
            ),
            alignment: Alignment.center,
            child: Text(
              ch,
              style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 18),
            ),
          ),
        ),
        if (muted)
          Positioned(
            right: -3,
            bottom: -3,
            child: Container(
              padding: const EdgeInsets.all(2),
              decoration: BoxDecoration(color: surface, shape: BoxShape.circle),
              child: const Icon(Icons.volume_off_rounded, size: 16),
            ),
          ),
      ],
    );
  }

  List<Color> _gradientFromString(String s) {
    final h = s.codeUnits.fold<int>(0, (p, e) => (p * 31 + e) & 0xFFFFFFFF);
    final c1 = HSVColor.fromAHSV(1, (h % 360).toDouble(), .62, .92).toColor();
    final c2 =
        HSVColor.fromAHSV(1, ((h >> 4) % 360).toDouble(), .62, .78).toColor();
    return [c1, c2];
  }
}

class _UnreadBadge extends StatelessWidget {
  final int count;
  final bool muted;
  const _UnreadBadge({required this.count, required this.muted});

  @override
  Widget build(BuildContext context) {
    final txt = count > 999 ? '999+' : '$count';
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
      decoration: BoxDecoration(
        color: muted ? colors.surfaceContainerHighest : colors.primary,
        borderRadius: BorderRadius.circular(11),
      ),
      child: Text(
        txt,
        style: TextStyle(
          color: muted ? colors.onSurface : colors.onPrimary,
          fontSize: 11.5,
          fontWeight: FontWeight.w800,
          height: 1.0,
        ),
      ),
    );
  }
}

class _SkeletonList extends StatelessWidget {
  const _SkeletonList();
  @override
  Widget build(BuildContext context) {
    return ListView.separated(
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: 10,
      separatorBuilder: (_, __) => const _ThinDivider(),
      itemBuilder: (_, __) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Row(
          children: [
            Container(
              width: 52,
              height: 52,
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: .06),
                borderRadius: BorderRadius.circular(26),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(height: 12, color: Colors.black.withValues(alpha: .05)),
                  const SizedBox(height: 6),
                  Container(height: 12, color: Colors.black.withValues(alpha: .04)),
                  const SizedBox(height: 6),
                  Container(height: 12, color: Colors.black.withValues(alpha: .04)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

const double _peekMenuItemHeight = 42.0;

class _PeekMenuAction {
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool danger;

  const _PeekMenuAction({
    required this.icon,
    required this.label,
    required this.onTap,
    this.danger = false,
  });
}

/// Всплывающее контекстное меню превью чата — тем же стилем, что меню сообщений.
class _PeekContextMenu extends StatefulWidget {
  final bool pinned;
  final bool muted;
  final bool hasUnread;
  final bool isDm;
  final VoidCallback onOpen;
  final VoidCallback onTogglePin;
  final VoidCallback onToggleMute;
  final VoidCallback onMarkRead;
  final VoidCallback? onArchive;
  final VoidCallback? onHideForMe;

  const _PeekContextMenu({
    required this.pinned,
    required this.muted,
    required this.hasUnread,
    this.isDm = false,
    required this.onOpen,
    required this.onTogglePin,
    required this.onToggleMute,
    required this.onMarkRead,
    this.onArchive,
    this.onHideForMe,
  });

  @override
  State<_PeekContextMenu> createState() => _PeekContextMenuState();
}

class _PeekContextMenuState extends State<_PeekContextMenu> {
  late List<GlobalKey> _itemKeys;
  int? _selectedIndex;
  bool _pointerActive = false;

  List<_PeekMenuAction> get _actions {
    final items = <_PeekMenuAction>[
      _PeekMenuAction(
        icon: Icons.open_in_new_rounded,
        label: 'Открыть чат',
        onTap: widget.onOpen,
      ),
      _PeekMenuAction(
        icon: widget.pinned ? Icons.push_pin : Icons.push_pin_outlined,
        label: widget.pinned ? 'Открепить' : 'Закрепить',
        onTap: widget.onTogglePin,
      ),
      _PeekMenuAction(
        icon: widget.muted ? Icons.volume_up_rounded : Icons.volume_off_rounded,
        label: widget.muted ? 'Со звуком' : 'Без звука',
        onTap: widget.onToggleMute,
      ),
      _PeekMenuAction(
        icon: Icons.mark_chat_read_outlined,
        label: widget.hasUnread ? 'Прочитано' : 'Обновить прочитано',
        onTap: widget.onMarkRead,
      ),
    ];
    if (widget.isDm && widget.onArchive != null) {
      items.add(
        _PeekMenuAction(
          icon: Icons.archive_outlined,
          label: 'В архив',
          onTap: widget.onArchive!,
        ),
      );
    }
    if (widget.isDm && widget.onHideForMe != null) {
      items.add(
        _PeekMenuAction(
          icon: Icons.delete_outline,
          label: 'Удалить у себя',
          onTap: widget.onHideForMe!,
          danger: true,
        ),
      );
    }
    return items;
  }

  @override
  void initState() {
    super.initState();
    _itemKeys = List.generate(_actions.length, (_) => GlobalKey());
  }

  @override
  void didUpdateWidget(covariant _PeekContextMenu oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pinned != widget.pinned ||
        oldWidget.muted != widget.muted ||
        oldWidget.hasUnread != widget.hasUnread ||
        oldWidget.isDm != widget.isDm) {
      _itemKeys = List.generate(_actions.length, (_) => GlobalKey());
      _selectedIndex = null;
    }
  }

  void _selectIndex(int? nextIndex, {bool haptic = true}) {
    if (nextIndex == _selectedIndex) return;
    setState(() => _selectedIndex = nextIndex);
    if (haptic && nextIndex != null) {
      HapticFeedback.selectionClick();
    }
  }

  void _selectAtPosition(Offset globalPosition, {bool haptic = true}) {
    _selectIndex(_hitTest(globalPosition), haptic: haptic);
  }

  void _activateSelected([int? explicitIndex]) {
    final index = explicitIndex ?? _selectedIndex;
    final actions = _actions;
    if (index == null || index < 0 || index >= actions.length) return;
    actions[index].onTap();
  }

  int? _hitTest(Offset globalPosition) {
    Rect? menuBounds;
    final rowRects = <Rect>[];

    for (final key in _itemKeys) {
      final context = key.currentContext;
      final renderObject = context?.findRenderObject();
      if (renderObject is! RenderBox || !renderObject.hasSize) continue;
      final topLeft = renderObject.localToGlobal(Offset.zero);
      final rect = topLeft & renderObject.size;
      rowRects.add(rect);
      menuBounds = menuBounds == null ? rect : menuBounds.expandToInclude(rect);
    }

    for (var i = 0; i < rowRects.length; i++) {
      if (rowRects[i].contains(globalPosition)) return i;
    }

    final bounds = menuBounds;
    if (bounds == null) return null;

    const horizontalSlop = 140.0;
    if (globalPosition.dx < bounds.left - horizontalSlop ||
        globalPosition.dx > bounds.right + horizontalSlop) {
      return null;
    }

    for (var i = 0; i < rowRects.length; i++) {
      final row = rowRects[i];
      if (globalPosition.dy >= row.top && globalPosition.dy <= row.bottom) {
        return i;
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final actions = _actions;
    final selectedIndex = _selectedIndex;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final background = isDark ? const Color(0xFF1D1D1F) : Colors.white;
    final highlightColor = isDark
        ? Colors.white.withValues(alpha: 0.10)
        : Colors.black.withValues(alpha: 0.07);

    return ConstrainedBox(
      constraints: const BoxConstraints(minWidth: 188, maxWidth: 240),
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (event) {
          _pointerActive = true;
          _selectAtPosition(event.position, haptic: false);
        },
        onPointerMove: (event) {
          if (!_pointerActive) return;
          _selectAtPosition(event.position);
        },
        onPointerUp: (event) {
          if (!_pointerActive) return;
          final index = _hitTest(event.position);
          _selectIndex(index, haptic: false);
          _pointerActive = false;
          _activateSelected(index);
        },
        onPointerCancel: (_) {
          _pointerActive = false;
        },
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: background,
            borderRadius: BorderRadius.circular(14),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.18),
                blurRadius: 18,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: SizedBox(
              height: actions.length * _peekMenuItemHeight,
              child: Stack(
                children: [
                  if (selectedIndex != null)
                    AnimatedPositioned(
                      duration: const Duration(milliseconds: 130),
                      curve: Curves.easeOutCubic,
                      left: 5,
                      right: 5,
                      top: selectedIndex * _peekMenuItemHeight + 4,
                      height: _peekMenuItemHeight - 8,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: highlightColor,
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                    ),
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (var i = 0; i < actions.length; i++)
                        _PeekMenuItemTile(
                          key: _itemKeys[i],
                          action: actions[i],
                          selected: selectedIndex == i,
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PeekMenuItemTile extends StatelessWidget {
  final _PeekMenuAction action;
  final bool selected;

  const _PeekMenuItemTile({
    super.key,
    required this.action,
    required this.selected,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final color = action.danger
        ? Colors.redAccent
        : (isDark ? Colors.white : Colors.black87);
    final fontWeight = selected ? FontWeight.w700 : FontWeight.w500;

    return Material(
      color: Colors.transparent,
      child: SizedBox(
        height: _peekMenuItemHeight,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: Row(
            children: [
              Icon(action.icon, color: color, size: 18),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  action.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: color,
                        fontWeight: fontWeight,
                      ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Содержимое карточки предпросмотра: лента последних сообщений без шапки и без поля ввода.
/// Рисуется теми же «бабблами», что и в чате (ChatMessageList), взаимодействия отключены.
class _ChatPeekSheet extends StatefulWidget {
  final double width;
  final double height;
  final Team team;
  final String? chatId; // DM: реальный chatId
  final bool isDm; // признак ЛС
  final String ownerId;
  final bool Function() isCurrent;
  final VoidCallback onOpenChat;

  const _ChatPeekSheet({
    required this.width,
    required this.height,
    required this.team,
    this.chatId,
    this.isDm = false,
    required this.ownerId,
    required this.isCurrent,
    required this.onOpenChat,
  });

  @override
  State<_ChatPeekSheet> createState() => _ChatPeekSheetState();
}

class _ChatPeekSheetState extends State<_ChatPeekSheet> {
  final _repo = SupabaseLearningRepository(useLegacyTeamCache: false);
  bool get _current => mounted && widget.isCurrent();
  final _scroll = ScrollController();
  final ChatSearchController _search = ChatSearchController();
  List<Message> _messages = const [];
  bool _loading = true;
  // Граница «видел до» и флаг показа чипа «Новые сообщения» — фиксируем на момент открытия превью
  DateTime? _entrySeenAt;
  bool _showEntryNewBadge = false;

  Future<String?> _resolveChatId() async {
    final id = widget.chatId;
    if (id != null && id.isNotEmpty) return id;
    if (widget.isDm || widget.team.id.isEmpty) return null;
    try {
      final res = await Supabase.instance.client
          .from('chats')
          .select('id')
          .eq('team_id', widget.team.id)
          .eq('type', 'team_main')
          .limit(1)
          .maybeSingle();
      if (res != null) {
        final chatId = (res['id'] ?? '').toString();
        if (chatId.isNotEmpty) return chatId;
      }
    } catch (_) {}
    return null;
  }

  Future<void> _hydrateFromSharedCache(String chatId) async {
    final snap = await ChatMessageCacheStore.read(chatId, userId: widget.ownerId);
    if (!snap.found || !_current) return;
    final messages = snap.messages;
    setState(() {
      _messages = messages.length > 30
          ? messages.sublist(messages.length - 30)
          : messages;
      _loading = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Future.delayed(const Duration(milliseconds: 1), _jumpToBottom);
    });
  }

  void _jumpToBottom() {
    if (!_current || !_scroll.hasClients) return;
    final pos = _scroll.position;

    // Для reverse-списка «низ» = minScrollExtent, иначе — maxScrollExtent
    final bool isReversed = pos.axisDirection == AxisDirection.up ||
        pos.axisDirection == AxisDirection.left;

    final double target =
        isReversed ? pos.minScrollExtent : pos.maxScrollExtent;

    _scroll.jumpTo(target);
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      if (!_current) return;
      final chatId = await _resolveChatId();
      if (!_current) return;
      if (chatId == null || chatId.isEmpty) {
        setState(() => _loading = false);
        return;
      }
      await _hydrateFromSharedCache(chatId);
      if (!_current) return;

      List<Message> msgs;
      if (widget.isDm) {
        final result = await DmApi.syncLatest(chatId: chatId, limit: 30);
        if (!_current) return;
        msgs = result.ok
            ? result.messages
            : ChatMessageCacheStore.messagesSync(chatId, userId: widget.ownerId);
      } else {
        // The legacy team loader also persists an ownerless team snapshot.
        final page = await _repo.loadConfirmedChatPage(chatId);
        if (!_current) return;
        msgs = page.messages;
        await ChatMessageCacheStore.applyLatestServerPage(
          chatId: chatId,
          userId: widget.ownerId,
          serverPage: msgs,
          pageLimit: 100,
          hasMoreBefore: page.hasMore,
        );
        if (!_current) return;
      }

      msgs = List<Message>.of(msgs)
        ..sort((a, b) {
          final byTime = a.at.compareTo(b.at);
          return byTime != 0 ? byTime : a.id.compareTo(b.id);
        });
      final last = msgs.length > 30 ? msgs.sublist(msgs.length - 30) : msgs;

      DateTime? boundary;
      bool showBadge = false;

      try {
        final unreadRes = await Supabase.instance.client
            .rpc('get_unread_in_chat', params: {'p_chat_id': chatId});

        int unreadCount = 0;
        String? firstUnreadId;

        if (unreadRes is List && unreadRes.isNotEmpty) {
          final m = Map<String, dynamic>.from(unreadRes.first as Map);
          unreadCount = (m['unread_count'] ?? 0) as int;
          firstUnreadId = (m['first_unread_id'] ?? '')?.toString();
        } else if (unreadRes is Map) {
          final m = Map<String, dynamic>.from(unreadRes);
          unreadCount = (m['unread_count'] ?? 0) as int;
          firstUnreadId = (m['first_unread_id'] ?? '')?.toString();
        }

        showBadge = unreadCount > 0;

        if (showBadge &&
            (firstUnreadId != null && firstUnreadId.isNotEmpty)) {
          final idx = last.indexWhere((m) => m.id == firstUnreadId);
          if (idx != -1) {
            boundary = last[idx]
                .at
                .toUtc()
                .subtract(const Duration(microseconds: 1));
          }
        }
      } catch (_) {}

      if (!_current) return;
      setState(() {
        _messages = last;
        _loading = false;
        _entrySeenAt = boundary;
        _showEntryNewBadge = showBadge;
      });

      WidgetsBinding.instance.addPostFrameCallback((_) {
        Future.delayed(const Duration(milliseconds: 1), _jumpToBottom);
      });
    } catch (_) {
      if (_current) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: Material(
        color: theme.colorScheme.surface,
        elevation: 14,
        shadowColor: Colors.black.withValues(alpha: .3),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {
            HapticFeedback.selectionClick();
            widget.onOpenChat();
          },
          child: SizedBox(
            width: widget.width,
            height: widget.height,
            child: _loading
                ? const _SkeletonList()
                : AbsorbPointer(
                    absorbing:
                        true, // взаимодействия внутри списка по-прежнему отключены
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(8, 8, 8, 6),
                      child: MediaQuery(
                        // В превью карточке считаем ширину бабблов от ширины карточки,
                        // а не всего экрана, чтобы исключить горизонтальный overflow
                        data: MediaQuery.of(context).copyWith(
                          size: Size(widget.width - 40,
                              MediaQuery.of(context).size.height),
                        ),
                        child: ChatMessageList(
                          messages: _messages,
                          controller: _scroll,
                          messageKeys: <String, GlobalKey>{},
                          boundaryKeys: <String, GlobalKey>{},
                          search: _search,
                          currentUserId: widget.ownerId,
                          entrySeenAt: _entrySeenAt,
                          showEntryNewBadge: _showEntryNewBadge,
                          onReply: (_) {},
                          onLongPress: (_, __, ___, ____, _____, ______) {},
                          onReplyTap: (_) {},
                          onReact: (_, __) {},
                          selectingMessages: false,
                          selectedMessageIds: const <String>{},
                          onToggleSelect: (_) {},
                          hideSenderIdentity: widget.isDm,
                        ),
                      ),
                    ),
                  ),
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }
}
