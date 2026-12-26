import 'package:student_platform/src/ui/chats/core/project_chat_server_cache.dart';
// lib/src/ui/learning/state/team_cubit.dart
import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'package:student_platform/src/ui/learning/data/learning_repository.dart';
import 'package:student_platform/src/ui/learning/data/supabase_learning_repository.dart';
import 'package:student_platform/src/ui/learning/models/assignment.dart';
import 'package:student_platform/src/ui/learning/models/file_item.dart';
import 'package:student_platform/src/ui/learning/models/message.dart';
import 'package:student_platform/src/ui/learning/models/team.dart';
import 'package:student_platform/src/ui/chats/core/chat_message_cache_store.dart';
import 'package:student_platform/src/ui/chats/core/chat_message_memory_cache.dart';
import 'package:student_platform/src/utils/safe_debug_log.dart';
import 'package:student_platform/src/services/chat_file_access.dart';
import 'package:student_platform/src/core/legacy_user_cache.dart';
import 'team_initial_load.dart';
import 'team_cache_owner.dart';
import 'offline_assignment_store.dart';
import 'verified_empty_team_chat.dart';
import 'package:student_platform/src/core/auth_session_scope.dart';
import 'package:student_platform/src/core/transport_failure.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/data/chat_repository.dart'
    show UnconfirmedMessageSend;

/// Shares one follow-up page among requests that arrive while a read is active.
/// Each caller completes with its own scheduled read, even during a busy chat.
class TeamChatRefreshQueue {
  bool _running = false;
  Completer<void>? _pending;
  Future<void> Function()? _next;

  Future<void> schedule(Future<void> Function() read) {
    if (_running) {
      _next = read;
      return (_pending ??= Completer<void>()).future;
    }
    _running = true;
    return Future.sync(read).whenComplete(() {
      _running = false;
      final pending = _pending, next = _next;
      _pending = null;
      _next = null;
      if (pending != null && next != null) pending.complete(schedule(next));
    });
  }
}

class TeamState {
  final Team team;
  final List<Message> chat;
  final List<FileItem> files;
  final List<Assignment> assignments;
  final bool loading;
  final bool chatHasSnapshot;
  final bool chatRefreshing;
  final bool chatError;
  final bool filesLoading;
  final bool assignmentsLoading;
  final bool roleLoading;
  final int votes;
  final bool isStarosta;
  final Set<String> doneAssignmentIds;

  List<Assignment> get published =>
      assignments.where((a) => a.published).toList();

  Assignment? get pending {
    for (int i = assignments.length - 1; i >= 0; i--) {
      if (!assignments[i].published) return assignments[i];
    }
    return null;
  }

  bool get hasPending => pending != null;

  /// Backward-compatible: true only while chat has no snapshot yet.
  bool get chatInitialLoading => !chatHasSnapshot && chatRefreshing;

  const TeamState({
    required this.team,
    this.chat = const [],
    this.files = const [],
    this.assignments = const [],
    this.loading = false,
    this.chatHasSnapshot = false,
    this.chatRefreshing = false,
    this.chatError = false,
    this.filesLoading = false,
    this.assignmentsLoading = false,
    this.roleLoading = false,
    this.votes = 0,
    this.isStarosta = false,
    this.doneAssignmentIds = const {},
  });

  TeamState copyWith({
    Team? team,
    List<Message>? chat,
    List<FileItem>? files,
    List<Assignment>? assignments,
    bool? loading,
    bool? chatHasSnapshot,
    bool? chatRefreshing,
    bool? chatError,
    bool? filesLoading,
    bool? assignmentsLoading,
    bool? roleLoading,
    int? votes,
    bool? isStarosta,
    Set<String>? doneAssignmentIds,
  }) =>
      TeamState(
        team: team ?? this.team,
        chat: chat ?? this.chat,
        files: files ?? this.files,
        assignments: assignments ?? this.assignments,
        loading: loading ?? this.loading,
        chatHasSnapshot: chatHasSnapshot ?? this.chatHasSnapshot,
        chatRefreshing: chatRefreshing ?? this.chatRefreshing,
        chatError: chatError ?? this.chatError,
        filesLoading: filesLoading ?? this.filesLoading,
        assignmentsLoading: assignmentsLoading ?? this.assignmentsLoading,
        roleLoading: roleLoading ?? this.roleLoading,
        votes: votes ?? this.votes,
        isStarosta: isStarosta ?? this.isStarosta,
        doneAssignmentIds: doneAssignmentIds ?? this.doneAssignmentIds,
      );
}

class TeamCubit extends Cubit<TeamState> {
  final LearningRepository repo;
  bool _closing = false;
  final AuthSessionScope? _authScope;
  final TeamCacheOwner? _cacheOwner;
  String? _verifiedEmptyChatId;
  static final Map<String, List<Message>> _messagesByTeamId = {};
  static final Map<String, List<Assignment>> _assignmentsByTeamId = {};

  TeamCubit(Team team,
      {LearningRepository? repository, AuthSessionScope? authScope})
      : repo = repository ?? SupabaseLearningRepository(),
        _authScope = authScope,
        _cacheOwner =
            authScope == null ? null : TeamCacheOwner.bind(authScope, team.id),
        super(TeamState(
          team: team,
          chat: List<Message>.unmodifiable(
              _messagesByTeamId[team.id] ?? const <Message>[]),
          chatHasSnapshot: _messagesByTeamId.containsKey(team.id),
          assignments: List<Assignment>.unmodifiable(
              _assignmentsByTeamId[team.id] ?? const <Assignment>[]),
          doneAssignmentIds: (_assignmentsByTeamId[team.id] ?? const [])
              .where((a) => a.completedByMe)
              .map((a) => a.id)
              .toSet(),
        )) {
    final scope = _authScope, owner = _cacheOwner;
    if (scope != null && owner != null && state.chat.isEmpty) {
      final chatId = VerifiedEmptyTeamChats.instance.lookup(scope, owner);
      if (chatId != null) {
        final cached = ChatMessageCacheStore.peek(chatId, userId: owner.userId);
        if (cached.found && cached.messages.isNotEmpty) {
          VerifiedEmptyTeamChats.instance.invalidate(scope, owner);
          emit(state.copyWith(chatHasSnapshot: false, chatRefreshing: true));
          return;
        }
        _verifiedEmptyChatId = chatId;
        emit(state.copyWith(chatHasSnapshot: true, chatRefreshing: true));
      }
    }
  }

  final _acknowledgingSends = <String, Message>{};

  @override
  void emit(TeamState next) {
    if (_acknowledgingSends.isNotEmpty) {
      // Keep the one optimistic bubble until the confirmed page is durable.
      // Another refresh may see the same server ID while the write is pending.
      final visible = <String, Message>{};
      for (final message in next.chat) {
        final row = _acknowledgingSends[message.id] ?? message;
        visible[row.id] = row;
      }
      next = next.copyWith(chat: visible.values.toList());
    }
    final scope = _authScope, owner = _cacheOwner;
    if (next.chat.isNotEmpty && scope != null && owner != null) {
      VerifiedEmptyTeamChats.instance.invalidate(scope, owner);
      _verifiedEmptyChatId = null;
    }
    super.emit(next);
  }

  String? _myDisplayName;
  String? _myAvatarUrl;
  (String, String, String?)? _profileOwner;

  (String, String, String?)? _currentProfileOwner() {
    final session = Supabase.instance.client.auth.currentSession;
    if (session == null) return null;
    return (session.user.id, session.accessToken, session.refreshToken);
  }

  void _setProfileOwner((String, String, String?)? owner) {
    if (_profileOwner == owner) return;
    _profileOwner = owner;
    _myDisplayName = null;
    _myAvatarUrl = null;
  }

  String? _mainChatId;

  // realtime
  int _chatSubscriptionGeneration = 0;
  RealtimeChannel? _rtChat;
  RealtimeChannel? _rtAssignments;
  RealtimeChannel? _rtReactions;
  RealtimeChannel? _rtVotes;
  RealtimeChannel? _rtDone;

  // ----------- INIT -----------
  Future<void> init() async {
    // Avoid empty-chat flash before hydrate/network: show loading immediately.
    if (!state.chatHasSnapshot) {
      emit(state.copyWith(chatRefreshing: true, chatError: false));
    }

    await runTeamInitialLoad(
      isClosed: () => isClosed,
      restoreAssignments: _restoreInitialAssignments,
      resolveChat: _resolveMainChatId,
      hydrateChat: _hydrateChatSnapshot,
      startChat: (chatId) => unawaited(_loadChatInBackground(chatId)),
      startRole: () => unawaited(_loadRoleInBackground()),
      subscribeChat: _subscribeToChat,
      startAssignments: () => unawaited(_loadAssignmentsInBackground()),
      subscribeAssignments: _subscribeToAssignments,
    );
  }

  Future<void> _restoreInitialAssignments() async {
    if (state.assignments.isNotEmpty) return;
    final persistedAssignments = await _loadPersistedAssignmentsSnapshot();
    if (isClosed ||
        state.assignments.isNotEmpty ||
        persistedAssignments.isEmpty) return;
    _rememberAssignments(persistedAssignments);
    emit(state.copyWith(
      assignments: persistedAssignments,
      doneAssignmentIds: persistedAssignments
          .where((a) => a.completedByMe)
          .map((a) => a.id)
          .toSet(),
    ));
  }

  Future<void> _hydrateChatSnapshot(String? chatId) async {
    if (chatId != null) {
      final storeSnap = await ChatMessageCacheStore.read(chatId);
      if (isClosed) return;
      if (storeSnap.found) {
        _rememberTeamChat(storeSnap.messages, allowEmpty: true);
        emit(state.copyWith(
          loading: false,
          chat: storeSnap.messages,
          chatHasSnapshot: true,
          chatRefreshing: true,
          chatError: false,
        ));
        return;
      }
    }

    final persistedByTeam = await _loadPersistedTeamChatSnapshot();
    if (isClosed) return;
    // Legacy team prefs may be a bare list without found flag; non-empty only.
    if (persistedByTeam.isNotEmpty) {
      if (chatId != null) {
        await ChatMessageCacheStore.replace(
          chatId: chatId,
          messages: persistedByTeam,
          markSynced: false,
        );
        if (isClosed) return;
      }
      _rememberTeamChat(persistedByTeam, allowEmpty: true);
      emit(state.copyWith(
        loading: false,
        chat: persistedByTeam,
        chatHasSnapshot: true,
        chatRefreshing: true,
        chatError: false,
      ));
      return;
    }

    final scope = _authScope, owner = _cacheOwner;
    final seed = scope != null && owner != null
        ? VerifiedEmptyTeamChats.instance.lookup(scope, owner)
        : null;
    if (_verifiedEmptyChatId != null &&
        seed == _verifiedEmptyChatId &&
        state.chat.isEmpty) {
      emit(state.copyWith(
          loading: false,
          chatHasSnapshot: true,
          chatRefreshing: true,
          chatError: false));
      return;
    }
    emit(state.copyWith(
      loading: true,
      chatHasSnapshot: false,
      chatRefreshing: true,
      chatError: false,
    ));
  }

  final _durableChatRefresh = TeamChatRefreshQueue();

  Future<void> _refreshDurableChat(String chatId) {
    final cache = ProjectChatServerCache.qaInstance, repository = repo;
    final owner = cache?.scope.capture();
    if (cache == null || owner == null || repository is! SupabaseLearningRepository ||
        owner.userId != _currentProfileOwner()?.$1) return Future.value();
    bool current() => identical(cache, ProjectChatServerCache.qaInstance) && cache.scope.isCurrent(owner);
    return _durableChatRefresh.schedule(() async {
      try {
        final ticket = await cache.begin(chatId, isCurrent: current);
        if (ticket == null) return;
        final page = await repository.loadConfirmedChatPage(chatId);
        if (current() && page.source == TeamPageSource.serverRpc) {
          // The ticket fences a page which was superseded by a Realtime event.
          await cache.saveServerPage(ticket, page.messages, hasMore: page.hasMore);
        }
      } catch (_) {
        // A confirmed send remains valid if the optional offline cache fails.
      }
    });
  }

  Future<List<Message>> _loadOpeningChatPage(String? chatId) async {
    final teamId = state.team.id;
    final store = ProjectChatServerCache.qaInstance, repository = repo;
    final scope = _authScope ?? store?.scope;
    final session = scope?.capture();
    final owner = store?.scope.capture();
    bool current() => !isClosed && state.team.id == teamId && _mainChatId == chatId &&
        (scope == null || session != null && scope.isCurrent(session));
    void checkCurrent() {
      if (!current()) throw StateError('Chat session changed');
    }
    Future<List<Message>> loadLegacy() async {
      checkCurrent();
      final messages = await repository.loadChat(teamId);
      checkCurrent();
      return messages;
    }
    if (chatId == null || store == null || owner == null ||
        repository is! SupabaseLearningRepository ||
        owner.userId != _currentProfileOwner()?.$1) {
      return loadLegacy();
    }
    bool cacheCurrent() => current() && store.scope.isCurrent(owner) &&
        identical(store, ProjectChatServerCache.qaInstance);
    ProjectChatPageTicket? ticket;
    try {
      ticket = await store.begin(chatId, isCurrent: cacheCurrent);
    } catch (error) {
      safeDebugLog('[TeamCubit] chat cache ticket failed: ${error.runtimeType}');
    }
    checkCurrent();
    final ConfirmedTeamChatPage page;
    try {
      page = await repository.loadConfirmedChatPage(chatId);
    } on PostgrestException catch (error) {
      if (error.code != 'PGRST202') rethrow;
      return loadLegacy();
    }
    checkCurrent();
    if (ticket != null && cacheCurrent()) {
      try {
        await store.saveServerPage(ticket, page.messages, hasMore: page.hasMore);
      } catch (error) {
        safeDebugLog('[TeamCubit] chat cache write failed: ${error.runtimeType}');
      }
    }
    checkCurrent();
    return page.messages;
  }

  Future<void> _loadChatInBackground(String? chatId) async {
    try {
      final chat = await _loadOpeningChatPage(chatId);
      if (isClosed) return;
      final reconciled = chatId == null
          ? _dedupeAndSort(chat)
          : ChatMessageCacheStore.reconcileLatestPage(
              existing: state.chat,
              serverPage: chat,
              pageLimit: 200,
            );
      if (chatId != null) {
        await ChatMessageCacheStore.applyLatestServerPage(
          chatId: chatId,
          serverPage: chat,
          pageLimit: 200,
        );
        unawaited(_persistLegacyTeamChatSnapshot(reconciled));
      }
      _rememberTeamChat(reconciled, allowEmpty: true);
      emit(state.copyWith(
        loading: false,
        chat: reconciled,
        chatHasSnapshot: true,
        chatRefreshing: false,
        chatError: false,
      ));
      if (reconciled.isEmpty && chatId != null) {
        unawaited(_verifyEmptyChat(chatId));
      }
      unawaited(_hydrateAssignmentIdsInChat());
    } catch (e) {
      safeDebugLog('[TeamCubit] loadChat failed: ${e.runtimeType}');
      if (isClosed) return;
      emit(state.copyWith(
        loading: false,
        chatRefreshing: false,
        chatError: !state.chatHasSnapshot,
      ));
    }
  }

  Future<void> _loadAssignmentsInBackground() async {
    emit(state.copyWith(assignmentsLoading: true));
    try {
      final ass = await _loadAssignmentsWithOfflineSnapshot();
      if (isClosed) return;
      _rememberAssignments(ass);
      unawaited(_persistAssignmentsSnapshot(ass));
      emit(state.copyWith(
        assignments: ass,
        doneAssignmentIds:
            ass.where((a) => a.completedByMe).map((a) => a.id).toSet(),
        assignmentsLoading: false,
      ));
    } catch (_) {
      if (!isClosed) emit(state.copyWith(assignmentsLoading: false));
    }
  }

  /// Only a successful live RPC may populate the session-bound offline copy.
  /// Keep the repository's existing fallback for the ordinary online UI.
  Future<List<Assignment>> _loadAssignmentsWithOfflineSnapshot() async {
    final repository = repo, cache = ProjectChatServerCache.qaInstance;
    final owner = _cacheOwner, ticket = owner?.capture();
    if (repository is! SupabaseLearningRepository || cache == null ||
        owner == null || ticket == null || _authScope == null ||
        !identical(cache.scope, _authScope)) {
      return repo.loadAssignments(state.team.id);
    }
    bool current() => !isClosed && owner.isCurrent(ticket);
    final store = OfflineAssignmentStore(cache);
    final attempt = await store.begin(state.team.id, isCurrent: current);
    try {
      final assignments = await repository.loadAssignments(state.team.id, strict: true);
      if (!current()) throw StateError('Assignment session changed');
      if (attempt != null && current()) {
        await store.commit(attempt, assignments);
      }
      return assignments;
    } catch (error) {
      final confirmedDenial = error is AuthException &&
              (error.statusCode == '401' || error.statusCode == '403') ||
          error is PostgrestException &&
              const {'401', '403', '42501', 'PGRST301', 'PGRST302', 'PGRST303'}
                  .contains(error.code);
      if (confirmedDenial && attempt != null) await store.deny(attempt);
      if (!current() || confirmedDenial) rethrow;
      return repository.loadAssignments(state.team.id);
    }
  }

  Future<void> _loadRoleInBackground() async {
    emit(state.copyWith(roleLoading: true));
    try {
      final star = await _fetchIsStarosta(state.team.id);
      if (isClosed) return;
      emit(state.copyWith(isStarosta: star, roleLoading: false));
    } catch (_) {
      if (!isClosed) emit(state.copyWith(roleLoading: false));
    }
  }

  Future<void> retryLoadChat() async {
    final chatId = await _resolveMainChatId();
    emit(state.copyWith(
      chatRefreshing: true,
      chatError: false,
      loading: !state.chatHasSnapshot,
    ));
    await _loadChatInBackground(chatId);
  }

  void _rememberAssignments(Iterable<Assignment> assignments) {
    final stable = assignments.where((a) => a.id.isNotEmpty).toList()
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    if (stable.isEmpty) return;
    _assignmentsByTeamId[state.team.id] = List<Assignment>.unmodifiable(stable);
  }

  void _rememberTeamChat(
    Iterable<Message> messages, {
    bool allowEmpty = false,
  }) {
    final stable = _dedupeAndSort(messages).where((m) => !m.isLocal).toList();
    if (stable.isEmpty && !allowEmpty) return;
    final tail =
        stable.length > 120 ? stable.sublist(stable.length - 120) : stable;
    _messagesByTeamId[state.team.id] = List<Message>.unmodifiable(tail);
  }

  static Future<void> clearSessionCaches() async {
    _messagesByTeamId.clear();
    _assignmentsByTeamId.clear();
    VerifiedEmptyTeamChats.instance.clear();
  }

  @visibleForTesting
  static void debugRememberEmptyTeamChat(String teamId) {
    _messagesByTeamId[teamId] = const [];
  }

  Future<String?> _resolveMainChatId() async {
    if (_mainChatId != null && _mainChatId!.isNotEmpty) return _mainChatId;
    final scope = _authScope, owner = _cacheOwner;
    if (scope != null &&
        owner != null &&
        _verifiedEmptyChatId != null &&
        VerifiedEmptyTeamChats.instance.lookup(scope, owner) ==
            _verifiedEmptyChatId) {
      _mainChatId = _verifiedEmptyChatId;
      return _mainChatId;
    }
    try {
      final rows = await Supabase.instance.client
          .from('chats')
          .select('id')
          .eq('team_id', state.team.id)
          .eq('type', 'team_main')
          .limit(1);
      if (rows.isEmpty) return null;

      final chatId = (rows.first['id'] ?? '').toString();
      if (chatId.isEmpty) return null;

      _mainChatId = chatId;
      return chatId;
    } catch (_) {
      return null;
    }
  }

  Future<void> _verifyEmptyChat(String expectedChatId) async {
    final scope = _authScope, owner = _cacheOwner;
    if (scope == null || owner == null || owner.capture() == null) return;
    final sb = Supabase.instance.client;
    await verifyEmptyTeamChat(
      registry: VerifiedEmptyTeamChats.instance,
      scope: scope,
      owner: owner,
      isOpenAndEmpty: () => !isClosed && state.chat.isEmpty,
      fetchMapping: () async {
        final rows = await sb
            .from('chats')
            .select('id,team_id,type')
            .eq('team_id', owner.teamId)
            .eq('type', 'team_main')
            .limit(2);
        if (rows.length != 1 || rows.first['id'] != expectedChatId) return null;
        return rows;
      },
      fetchPage: (id) => sb.rpc('get_chat_messages_page', params: {
        'p_chat_id': id,
        'p_limit': 1,
      }),
    );
  }

  List<Message> _mergeCachedChat(List<Message> messages) {
    final chatId = _mainChatId;
    if (chatId == null || chatId.isEmpty) {
      final sorted = _dedupeAndSort(messages);
      _rememberTeamChat(sorted, allowEmpty: true);
      return sorted;
    }
    // Legacy group sends are optimistic in this route only. A different route
    // or a restarted process cannot know whether the server committed them.
    final merged = ChatMessageMemoryCache.merge(
      chatId,
      messages.where((message) =>
          !message.isSending || !message.requiresExplicitAcknowledgement),
    );
    _rememberTeamChat(merged, allowEmpty: true);
    unawaited(ChatMessageCacheStore.merge(
      chatId: chatId,
      messages: merged,
    ));
    // The persisted preview is intentionally bounded. An open conversation can
    // contain older pages the student has already fetched.
    return _dedupeAndSort([...merged, ...messages]);
  }

  String get _teamChatSnapshotKey => 'team_chat_snapshot_v1_${state.team.id}';
  String get _assignmentsSnapshotKey =>
      'team_assignment_snapshot_v1_${state.team.id}';

  Future<List<Message>> _loadPersistedTeamChatSnapshot() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_teamChatSnapshotKey);
      if (raw == null || raw.isEmpty) return const [];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded
          .whereType<Map>()
          .map((item) => Message.fromJson(Map<String, dynamic>.from(item)))
          .where((message) => message.id.isNotEmpty)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  Future<List<Assignment>> _loadPersistedAssignmentsSnapshot() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_assignmentsSnapshotKey);
      if (raw == null || raw.isEmpty) return const [];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded
          .whereType<Map>()
          .map((item) => Assignment.fromJson(Map<String, dynamic>.from(item)))
          .where((assignment) => assignment.id.isNotEmpty)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  Future<void> _persistLegacyTeamChatSnapshot(
      Iterable<Message> messages) async {
    try {
      final stable = messages
          .where((message) => !message.isLocal && message.id.isNotEmpty)
          .toList()
        ..sort((a, b) => a.at.compareTo(b.at));
      // The shared cache was already updated by applyLatestServerPage.  Do not
      // replace it here with server-only rows: a local send may be pending.
      // Keep the legacy team-scoped key for older app builds reading it.
      final tail =
          stable.length > 120 ? stable.sublist(stable.length - 120) : stable;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _teamChatSnapshotKey,
        jsonEncode(tail.map((message) => message.toJson()).toList()),
      );
    } catch (_) {}
  }

  Future<void> _persistAssignmentsSnapshot(
    Iterable<Assignment> assignments,
  ) async {
    try {
      final stable = assignments.where((a) => a.id.isNotEmpty).toList()
        ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _assignmentsSnapshotKey,
        jsonEncode(stable.map((assignment) => assignment.toJson()).toList()),
      );
    } catch (_) {}
  }

  List<Message> _reconcileCachedMessage(
    Message serverMessage, {
    String? clientId,
  }) {
    final chatId = _mainChatId;
    if (chatId == null || chatId.isEmpty) {
      final updated = List<Message>.from(state.chat)
        ..removeWhere((message) {
          if (!message.isLocal) return false;
          if (clientId != null && clientId.isNotEmpty) {
            return message.clientId == clientId || message.id == clientId;
          }
          return _isLikelySameLocalMessage(message, serverMessage);
        })
        ..add(
            serverMessage.copyWith(deliveryStatus: MessageDeliveryStatus.sent));
      return _dedupeAndSort(updated);
    }
    final cached = ChatMessageMemoryCache.reconcileUpsert(
      chatId, serverMessage, clientId: clientId,
    );
    return _dedupeAndSort([
      ...state.chat.where((message) => !message.isLocal ||
          (message.isSending && message.requiresExplicitAcknowledgement &&
              message.clientId != clientId)),
      ...cached,
      serverMessage.copyWith(deliveryStatus: MessageDeliveryStatus.sent),
    ]);
  }

  List<Message> _removeCachedMessage(String messageId) {
    final chatId = _mainChatId;
    if (chatId == null || chatId.isEmpty) {
      return state.chat.where((m) => m.id != messageId).toList();
    }
    final cached = ChatMessageMemoryCache.remove(chatId, messageId);
    return _dedupeAndSort([
      ...state.chat.where((message) => message.id != messageId),
      ...cached.where((message) => message.id != messageId),
    ]);
  }

  List<Message> _dedupeAndSort(Iterable<Message> messages) {
    final byId = <String, Message>{};
    for (final message in messages) {
      if (message.id.isEmpty) continue;
      byId[message.id] = message;
    }
    final list = byId.values.toList()
      ..sort((a, b) {
        final byTime = a.at.compareTo(b.at);
        return byTime != 0 ? byTime : a.id.compareTo(b.id);
      });
    return list;
  }

  bool _isLikelySameLocalMessage(Message local, Message server) {
    if (!local.isLocal || local.requiresExplicitAcknowledgement || server.isLocal) return false;
    if (local.authorId.isNotEmpty &&
        server.authorId.isNotEmpty &&
        local.authorId != server.authorId) {
      return false;
    }
    if (local.text.trim() != server.text.trim()) return false;
    if ((local.replyToId ?? '') != (server.replyToId ?? '')) return false;
    if (local.type != server.type) return false;
    if ((local.fileId ?? '') != (server.fileId ?? '')) return false;
    return local.at.difference(server.at).abs() <= const Duration(seconds: 30);
  }

  void _markLocalMessage(
    String clientId,
    MessageDeliveryStatus status,
  ) {
    if (_closing || isClosed) return;
    final updated = state.chat.map((message) {
      if (message.clientId == clientId || message.id == clientId) {
        return message.copyWith(deliveryStatus: status);
      }
      return message;
    }).toList();
    emit(state.copyWith(chat: _mergeCachedChat(updated)));
  }

  Future<void> refreshMessageById(String messageId,
      {bool Function()? isCurrent}) async {
    if (messageId.isEmpty || (isCurrent != null && !isCurrent())) return;
    final teamId = state.team.id;
    final owner = _currentProfileOwner();
    if (owner == null) return;
    final message = await repo.loadMessageById(teamId, messageId);
    if (message == null ||
        isClosed ||
        state.team.id != teamId ||
        _currentProfileOwner() != owner ||
        (isCurrent != null && !isCurrent())) return;

    emit(state.copyWith(chat: _reconcileCachedMessage(message)));
    await _hydrateAssignmentIdsInChat();
  }

  // ----- роль старосты / организатора -----
  Future<bool> _fetchIsStarosta(String teamId) async {
    final sb = Supabase.instance.client;
    final uid = sb.auth.currentUser?.id;
    if (uid == null || uid.isEmpty) return false;
    try {
      // Server SoT: group-wide organizer on any subject/group-space team.
      try {
        final res = await sb.rpc(
          'get_my_team_organizer_state',
          params: {'p_team_id': teamId},
        );
        if (res is Map && res['is_organizer'] == true) return true;
        if (res is Map && res['is_organizer'] == false) return false;
      } on PostgrestException catch (e) {
        final msg = '${e.message} ${e.code} ${e.details}'.toLowerCase();
        final missing = msg.contains('could not find the function') ||
            msg.contains('pgrst202') ||
            msg.contains('404');
        if (!missing) rethrow;
      }

      // Legacy fallback when RPC is not deployed yet.
      final row = await sb
          .from('team_members')
          .select('role')
          .eq('team_id', teamId)
          .eq('user_id', uid)
          .maybeSingle();
      if (row != null) {
        final role = (row['role'] ?? '').toString();
        if (['starosta', 'teacher', 'admin', 'owner'].contains(role)) {
          return true;
        }
      }
      return false;
    } catch (_) {
      // Keep last-known role on transient network errors.
      return state.isStarosta;
    }
  }

  // ----------------------------- Профиль (имя/аватар) -----------------------------
  Future<String> _getMyDisplayName() async {
    final owner = _currentProfileOwner();
    _setProfileOwner(owner);
    if (owner == null) return 'Я';
    if (_myDisplayName != null && _myDisplayName!.isNotEmpty) {
      return _myDisplayName!;
    }
    try {
      final m = await LegacyUserCache.read(
          currentSession: () => Supabase.instance.client.auth.currentSession);
      if (_currentProfileOwner() != owner) return 'Я';
      if (m != null) {
        final first = (m['name'] ?? '').toString();
        final last = (m['surname'] ?? '').toString();
        final full = [first, last].where((s) => s.isNotEmpty).join(' ').trim();
        if (full.isNotEmpty) return _myDisplayName = full;
      }
    } catch (_) {}
    try {
      final uid = Supabase.instance.client.auth.currentUser?.id;
      if (uid != null && uid.isNotEmpty) {
        final row = await Supabase.instance.client
            .from('users')
            .select('name, surname')
            .eq('id', uid)
            .maybeSingle();
        if (_currentProfileOwner() != owner) return 'Я';
        if (row != null) {
          final mm = Map<String, dynamic>.from(row as Map);
          final full = [
            (mm['name'] ?? '').toString(),
            (mm['surname'] ?? '').toString()
          ].where((s) => s.isNotEmpty).join(' ').trim();
          if (full.isNotEmpty) return _myDisplayName = full;
        }
      }
    } catch (_) {}
    return _currentProfileOwner() == owner ? (_myDisplayName = 'Я') : 'Я';
  }

  Future<String?> _getMyAvatarUrl() async {
    final owner = _currentProfileOwner();
    _setProfileOwner(owner);
    if (owner == null) return null;
    if (_myAvatarUrl != null && _myAvatarUrl!.isNotEmpty) {
      return _myAvatarUrl;
    }
    try {
      final m = await LegacyUserCache.read(
          currentSession: () => Supabase.instance.client.auth.currentSession);
      if (_currentProfileOwner() != owner) return null;
      if (m != null) {
        final url = (m['avatar_url'] ?? m['avatarUrl'] ?? '').toString();
        if (url.isNotEmpty) return _myAvatarUrl = url;
      }
    } catch (_) {}
    try {
      final uid = Supabase.instance.client.auth.currentUser?.id;
      if (uid != null && uid.isNotEmpty) {
        final row = await Supabase.instance.client
            .from('users')
            .select('avatar_url')
            .eq('id', uid)
            .maybeSingle();
        if (_currentProfileOwner() != owner) return null;
        if (row != null) {
          final mm = Map<String, dynamic>.from(row as Map);
          final url = (mm['avatar_url'] ?? '').toString();
          if (url.isNotEmpty) return _myAvatarUrl = url;
        }
      }
    } catch (_) {}
    return _currentProfileOwner() == owner ? _myAvatarUrl : null;
  }

  // ----------------------------- ЧАТ -----------------------------
  Future<String?> sendMessage(
    String author,
    String text, {
    String? authorName,
    String? imagePath,
    String? replyToId,
    MessageType type = MessageType.text,
    String? assignmentId,
    String? fileId,
    Future<bool> Function(String clientId)? prepareTextSend,
  }) async {
    final t = text.trim();
    if (t.isEmpty && imagePath == null && type == MessageType.text) return null;

    final sessionOwner = _currentProfileOwner();
    if (sessionOwner == null) return null;
    final currentUid = sessionOwner.$1;
    final scope = _authScope;
    final owner = scope?.capture();
    final scopeGeneration = scope?.generation;
    final binding = ChatFileAccess.currentSessionBinding;
    final generation = ChatFileAccess.generation;
    bool sameOwner() => _currentProfileOwner() == sessionOwner &&
        (scope == null || (owner != null && scope.isCurrent(owner)));
    bool sameSession() => scope?.logoutFenced != true &&
        ChatFileAccess.userId == currentUid && generation == ChatFileAccess.generation &&
        (binding == null ? sameOwner() : ChatFileAccess.currentSessionBinding == binding);
    bool ownsSend() => sameSession() &&
        (scope == null || (owner != null && scope.generation == scopeGeneration));
    bool canSettleSend() => !_closing && !isClosed && ownsSend();
    bool canUpdate() => !_closing && !isClosed && sameOwner();
    if (!canUpdate()) return null;

    // оптимистично
    final clientId = '${Message.teamSendClientIdPrefix}'
        '${DateTime.now().microsecondsSinceEpoch}_${Random().nextInt(999)}';
    if (prepareTextSend != null &&
        (!await prepareTextSend(clientId) || !canUpdate() || !ownsSend())) {
      return null;
    }
    final targetChatId = _mainChatId;
    final local = Message(
      id: clientId,
      chatId: targetChatId ?? '',
      authorId: currentUid,
      authorLogin: '',
      authorName: authorName ?? await _getMyDisplayName(),
      text: t,
      at: DateTime.now(),
      authorAvatarUrl: await _getMyAvatarUrl(),
      imagePath: imagePath,
      replyToId: replyToId,
      type: type,
      assignmentId: assignmentId,
      fileId: fileId,
      clientId: clientId,
      deliveryStatus: MessageDeliveryStatus.sending,
    );
    if (!canUpdate()) return null;
    final optimistic = _mergeCachedChat([...state.chat, local]);
    emit(state.copyWith(chat: optimistic));

    final String? messageId;
    try {
      messageId = await repo.saveChat(state.team.id, [local]);
    } catch (e) {
      if (!ownsSend()) return null;
      final code = e is PostgrestException ? e.code : null;
      final status = int.tryParse(code ?? '');
      final unconfirmed = e is UnconfirmedMessageSend ||
          isTemporaryTransportFailure(e) ||
          (status != null &&
              ((status >= 200 && status < 300) || status == 408 ||
                  (status >= 500 && status < 600)));
      if (unconfirmed) {
        if (!canSettleSend()) {
          if (targetChatId != null) {
            await ChatMessageCacheStore.upsert(
              targetChatId,
              local.copyWith(deliveryStatus: MessageDeliveryStatus.unconfirmed),
              userId: currentUid,
            );
          }
          return null;
        }
        _markLocalMessage(clientId, MessageDeliveryStatus.unconfirmed);
        final chatId = _mainChatId;
        if (chatId != null) {
          unawaited(_refreshUnconfirmedSend(chatId,
              isCurrent: () => canSettleSend() && _mainChatId == chatId));
        }
        throw const UnconfirmedMessageSend();
      }
      if (canSettleSend()) _markLocalMessage(clientId, MessageDeliveryStatus.failed);
      safeDebugLog('[TeamCubit] sendMessage failed: ${e.runtimeType}');
      return null;
    }
    if (!ownsSend()) return null;
    if (messageId == null || messageId.isEmpty) {
      if (canSettleSend()) _markLocalMessage(clientId, MessageDeliveryStatus.failed);
      return null;
    }
    if (!canSettleSend()) {
      if (targetChatId != null) {
        final cached = ChatMessageCacheStore.peek(targetChatId, userId: currentUid);
        final server = cached.messages.where((row) => row.id == messageId).firstOrNull;
        await ChatMessageCacheStore.reconcileUpsert(
          targetChatId,
          server ?? local.copyWith(
            id: messageId,
            deliveryStatus: MessageDeliveryStatus.sent,
            clearClientId: true,
          ),
          clientId: clientId,
          userId: currentUid,
        );
      }
      return messageId;
    }

    // Reconcile the exact acknowledged ID before the durable history refresh.
    // Keep the original bubble sending until that refresh settles.
    final chatId = _mainChatId;
    final cached = chatId == null
        ? state.chat
        : ChatMessageMemoryCache.snapshot(chatId);
    final serverRow = cached.where((row) => row.id == messageId).firstOrNull ??
        state.chat.where((row) => row.id == messageId).firstOrNull;
    final confirmed = serverRow ??
        local.copyWith(
          id: messageId,
          chatId: chatId,
          deliveryStatus: MessageDeliveryStatus.sent,
          clearClientId: true,
        );
    _acknowledgingSends[messageId] = local;
    var removedWhileConfirming = false;
    try {
      emit(state.copyWith(
        chat: _reconcileCachedMessage(confirmed, clientId: clientId),
      ));
      if (chatId != null) await _refreshDurableChat(chatId);
    } finally {
      removedWhileConfirming = _acknowledgingSends.remove(messageId) == null;
    }
    if (!canSettleSend()) return sameSession() ? messageId : null;
    if (removedWhileConfirming) return messageId;
    final refreshed = chatId == null
        ? state.chat
        : ChatMessageMemoryCache.snapshot(chatId);
    final latest = refreshed.where((row) => row.id == messageId).firstOrNull;
    emit(state.copyWith(
      chat: _reconcileCachedMessage(latest ?? confirmed, clientId: clientId),
    ));
    try {
      final serverMessage =
          await repo.loadMessageById(state.team.id, messageId);
      if (!sameSession()) return null;
      if (!canSettleSend()) return messageId;
      if (serverMessage != null && state.chat.any((row) => row.id == messageId)) {
        emit(state.copyWith(
          chat: _reconcileCachedMessage(serverMessage, clientId: clientId),
        ));
      }
      await _hydrateAssignmentIdsInChat();
    } catch (e) {
      safeDebugLog('[TeamCubit] acknowledged message refresh failed: ${e.runtimeType}');
    }
    return sameSession() ? messageId : null;
  }

  Future<void> _refreshUnconfirmedSend(
    String chatId, {
    required bool Function() isCurrent,
  }) async {
    final repository = repo;
    if (repository is! SupabaseLearningRepository || !isCurrent()) return;
    try {
      final page = await repository.loadConfirmedChatPage(chatId);
      if (!isCurrent() || page.source != TeamPageSource.serverRpc) return;
      emit(state.copyWith(chat: _mergeCachedChat([...state.chat, ...page.messages])));
    } catch (_) {
      // Keep the local message and its delivery state until history is available.
    }
  }

  Future<void> retryFailedTextMessage(Message message) async {
    if (!message.isFailed ||
        !state.chat.any((entry) => entry.id == message.id && entry.isFailed)) {
      return;
    }
    final text = message.text.trim();
    final fileId = message.fileId;
    if (text.isEmpty && (fileId == null || fileId.isEmpty)) return;

    // Drop the stale local bubble before retrying so a successful retry cannot
    // leave both the failed local row and the server row in the list.
    emit(state.copyWith(chat: _removeCachedMessage(message.id)));
    try {
      await sendMessage(
        'me',
        text,
        replyToId: message.replyToId,
        type: message.type,
        fileId: fileId,
      );
    } on UnconfirmedMessageSend {
      // The replacement bubble keeps the text and shows the unknown status.
    }
  }

  Future<void> removeMessage(String id) async {
    final idx = state.chat.indexWhere((m) => m.id == id);
    if (idx == -1) return;
    final previous = state.chat;

    // Оптимистично удаляем локально
    final updated = _removeCachedMessage(id);
    emit(state.copyWith(chat: updated));
    if (previous[idx].isUnconfirmed) return;

    // Удаляем с сервера
    final success = await repo.deleteMessage(id);
    if (!success) {
      // Если не удалось удалить с сервера, возвращаем сообщение обратно
      emit(state.copyWith(chat: _mergeCachedChat(previous)));
      safeDebugLog(
          '[TeamCubit] delete message failed message=${maskDebugId(id)}');
      return;
    }
    // Перечитываем чат, чтобы зафиксировать удаление сервером (устойчиво к рейсам/RT)
    try {
      final chatId = await _resolveMainChatId();
      final fresh = await repo.loadChat(state.team.id);
      final reconciled = chatId == null
          ? _dedupeAndSort(fresh)
          : ChatMessageCacheStore.reconcileLatestPage(
              existing: state.chat,
              serverPage: fresh,
              pageLimit: 200,
            );
      if (chatId != null) {
        await ChatMessageCacheStore.applyLatestServerPage(
          chatId: chatId,
          serverPage: fresh,
          pageLimit: 200,
        );
      }
      _rememberTeamChat(reconciled, allowEmpty: true);
      emit(state.copyWith(
        chat: reconciled,
        chatHasSnapshot: true,
        chatError: false,
      ));
    } catch (_) {}
  }

  Future<List<Message>> loadOlderMessages({int limit = 50}) async {
    if (state.chat.isEmpty) return [];
    final owner = _cacheOwner, ticket = owner?.capture();
    // ChatTab interprets a short page as the end of history. A session
    // change cancels this request and must leave pagination retryable.
    if (_authScope != null && ticket == null) {
      throw StateError('session_changed');
    }
    final oldest = state.chat.reduce((a, b) {
      final byDate = a.at.compareTo(b.at);
      return byDate < 0 || (byDate == 0 && a.id.compareTo(b.id) < 0) ? a : b;
    });
    final older =
        await repo.loadOlderMessages(state.team.id, oldest, limit: limit);
    if (_closing || isClosed) return [];
    if (ticket != null && !owner!.isCurrent(ticket)) {
      throw StateError('session_changed');
    }
    if (older.isEmpty) return [];

    final existingIds = state.chat.map((m) => m.id).toSet();
    final uniqueOlder = older.where((m) => existingIds.add(m.id)).toList();
    if (uniqueOlder.isEmpty) return [];

    final merged = _mergeCachedChat([...uniqueOlder, ...state.chat]);
    emit(state.copyWith(chat: merged));
    return uniqueOlder;
  }

  // A file can outlive its source. An earlier page may still show the source
  // if the deletion happened while Realtime was disconnected.
  Future<void> _forgetFileSource(String id, bool Function() current) async {
    if (!current()) return;
    final owner = _cacheOwner;
    final chatId = _mainChatId;
    bool keep(Message row) => row.id != id || row.isLocal;
    if (state.chat.any((row) => !keep(row))) {
      emit(state.copyWith(chat: state.chat.where(keep).toList()));
    }
    if (owner == null || chatId == null || !current()) return;
    final remembered = _messagesByTeamId[owner.teamId];
    if (remembered != null) {
      _rememberTeamChat(remembered.where(keep), allowEmpty: true);
    }
    // Remove exactly this row, without replacing other pages or pending sends.
    final saved = ChatMessageCacheStore.remove(chatId, id, userId: owner.userId);
    final store = ProjectChatServerCache.qaInstance;
    if (store != null && owner.belongsTo(store.scope)) {
      try {
        // A verified SQLite page is indivisible. Only the server can replace it.
        if (await store.invalidate(chatId) && current()) {
          unawaited(_refreshDurableChat(chatId));
        }
      } catch (_) {}
    }
    await saved;
    if (!current()) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!current()) return;
      final raw = prefs.getString(_teamChatSnapshotKey);
      if (raw == null) return;
      final rows = jsonDecode(raw);
      if (rows is! List) return;
      final count = rows.length;
      rows.removeWhere((row) =>
          row is Map && row['chat_id'] == chatId && row['id'] == id);
      if (count != rows.length) {
        await prefs.setString(_teamChatSnapshotKey, jsonEncode(rows));
      }
    } catch (_) {}
  }

  /// Loads chat history until [messageId] is present (bounded). Uses authorized APIs only.
  Future<bool> ensureMessageVisible(
    String messageId, {
    int maxOlderPages = 5,
    bool verifyFileOrigin = false,
  }) async {
    final target = messageId.trim();
    if (target.isEmpty) return false;

    bool contains(List<Message> chat) =>
        chat.any((message) => message.id == target);

    if (!verifyFileOrigin && contains(state.chat)) return true;

    final owner = _cacheOwner, ticket = owner?.capture();
    final teamId = state.team.id;
    bool current() => !_closing && !isClosed && teamId == state.team.id &&
        (_authScope == null ||
            (owner != null && ticket != null && owner.isCurrent(ticket)));
    if (!current()) return false;
    final direct = verifyFileOrigin
        ? await repo.loadFileSourceMessage(teamId, target)
        : await repo.loadMessageById(teamId, target);
    if (!current()) return false;
    // Only a completed source check can invalidate a cached message.
    // Transport failures propagate to the retry UI without evicting anything.
    if (verifyFileOrigin && direct == null) {
      await _forgetFileSource(target, current);
      return false;
    }
    if (direct != null) {
      if (verifyFileOrigin) {
        for (var page = 0; page < maxOlderPages && state.chat.isNotEmpty &&
            direct.at.isBefore(state.chat.first.at); page++) {
          final older = await loadOlderMessages();
          if (!current()) return false;
          if (older.isEmpty) break;
        }
      }
      emit(state.copyWith(chat: _mergeCachedChat([...state.chat, direct])));
      return true;
    }

    for (var page = 0; page < maxOlderPages; page++) {
      if (state.chat.isEmpty) break;
      final older = await loadOlderMessages(limit: 50);
      if (!current()) return false;
      if (older.isEmpty) break;
      if (contains(state.chat)) return true;
      final loaded = await repo.loadMessageById(teamId, target);
      if (!current()) return false;
      if (loaded != null) {
        emit(state.copyWith(chat: _mergeCachedChat([...state.chat, loaded])));
        return true;
      }
    }

    return contains(state.chat);
  }

  /// Edit own text message via RPC and patch local cache from the response.
  Future<Message?> editOwnMessage(String messageId, String text) async {
    final updated = await repo.editOwnMessage(messageId, text);
    if (updated == null) return null;

    final idx = state.chat.indexWhere((m) => m.id == messageId);
    if (idx == -1) {
      emit(state.copyWith(chat: _reconcileCachedMessage(updated)));
      return updated;
    }

    final next = List<Message>.from(state.chat);
    final prev = next[idx];
    next[idx] = updated.copyWith(
      authorLogin:
          prev.authorLogin.isNotEmpty ? prev.authorLogin : updated.authorLogin,
      authorName:
          prev.authorName.isNotEmpty ? prev.authorName : updated.authorName,
      authorAvatarUrl: prev.authorAvatarUrl ?? updated.authorAvatarUrl,
      attachments: prev.attachments ?? updated.attachments,
      reactions: prev.reactions ?? updated.reactions,
      userReactions: prev.userReactions ?? updated.userReactions,
      replyToId: prev.replyToId ?? updated.replyToId,
    );
    emit(state.copyWith(chat: _mergeCachedChat(next)));
    return next[idx];
  }

  // Toggle server-side pin for a message with optimistic UI
  Future<void> pinMessage(String id, bool pinned) async {
    final idx = state.chat.indexWhere((m) => m.id == id);
    if (idx == -1) return;

    // optimistic
    final updated = List<Message>.from(state.chat);
    updated[idx] = updated[idx].copyWith(isPinned: pinned);
    emit(state.copyWith(chat: _mergeCachedChat(updated)));

    final ok = await repo.pinMessage(id, pinned);
    if (!ok) {
      // revert if failed
      final reverted = List<Message>.from(updated);
      reverted[idx] = reverted[idx].copyWith(isPinned: !pinned);
      emit(state.copyWith(chat: _mergeCachedChat(reverted)));
    }
    // realtime UPDATE will also refresh list shortly
  }

  String _messageIdFromPayload(PostgresChangePayload payload,
      {bool old = false}) {
    final record = old ? payload.oldRecord : payload.newRecord;
    return (record['id'] ?? '').toString();
  }

  Future<void> _onRealtimeMessageInsert(
      PostgresChangePayload payload, bool Function() current) async {
    final id = _messageIdFromPayload(payload);
    if (id.isEmpty || state.chat.any((m) => m.id == id)) return;

    final message = await repo.loadMessageById(state.team.id, id);
    if (message == null || !current()) return;

    emit(state.copyWith(chat: _reconcileCachedMessage(
      message, clientId: _acknowledgingSends[id]?.id,
    )));
    await _hydrateAssignmentIdsInChat(current: current);
  }

  Future<void> _onRealtimeMessageUpdate(
      PostgresChangePayload payload, bool Function() current) async {
    final id = _messageIdFromPayload(payload);
    if (id.isEmpty) return;

    if (!_acknowledgingSends.containsKey(id) &&
        !state.chat.any((m) => m.id == id)) return;

    final message = await repo.loadMessageById(state.team.id, id);
    if (message == null || !current()) return;

    final pending = _acknowledgingSends[id];
    if (pending != null) {
      emit(state.copyWith(
        chat: _reconcileCachedMessage(message, clientId: pending.id),
      ));
      return;
    }
    final updated = List<Message>.from(state.chat);
    final idx = updated.indexWhere((m) => m.id == id);
    if (idx == -1) return;
    updated[idx] = message;
    emit(state.copyWith(chat: _mergeCachedChat(updated)));
    await _hydrateAssignmentIdsInChat(current: current);
  }

  Future<void> _onRealtimeMessageDelete(
      PostgresChangePayload payload, bool Function() current) async {
    final id = _messageIdFromPayload(payload, old: true);
    if (id.isEmpty) return;

    final pending = _acknowledgingSends.remove(id);
    final updated = _removeCachedMessage(id)
        .where((message) => message.id != pending?.id)
        .toList();
    if (updated.length == state.chat.length && pending == null) return;

    emit(state.copyWith(chat: updated));
    await _hydrateAssignmentIdsInChat(current: current);
  }

  Future<void> _subscribeToChat() async {
    final sb = Supabase.instance.client;
    final ownerId = sb.auth.currentUser?.id;
    final cacheOwner = _cacheOwner;
    final scope = _authScope;
    if (ownerId == null || _closing || isClosed) return;
    if (scope != null &&
        (cacheOwner == null ||
            cacheOwner.userId != ownerId ||
            cacheOwner.capture() == null)) return;
    final subscription = ++_chatSubscriptionGeneration;
    final ownerGeneration = scope?.generation;
    bool current() =>
        !_closing &&
        !isClosed &&
        subscription == _chatSubscriptionGeneration &&
        sb.auth.currentUser?.id == ownerId &&
        (scope == null ||
            (!scope.logoutFenced && scope.generation == ownerGeneration));
    try {
      final chatId = await _resolveMainChatId();
      if (!current() || chatId == null || chatId.isEmpty) return;

      try {
        await _rtChat?.unsubscribe();
      } catch (_) {}
      if (!current()) return;
      _rtChat = sb.channel('public:messages');

      final filter = PostgresChangeFilter(
        column: 'chat_id',
        type: PostgresChangeFilterType.eq,
        value: chatId,
      );

      safeDebugLog('[TeamCubit] RT subscribe chat=${maskDebugId(chatId)}');
      final projectCache = ProjectChatServerCache.qaInstance;
      Future<void> invalidateSnapshot() async {
        if (!current()) return;
        final eventTicket = cacheOwner?.capture();
        if (projectCache == null ||
            cacheOwner == null ||
            eventTicket == null ||
            !cacheOwner.belongsTo(projectCache.scope) ||
            !cacheOwner.isCurrent(eventTicket)) return;
        try {
          if (await projectCache.invalidate(chatId) && current()) {
            await _refreshDurableChat(chatId);
          }
        } catch (_) {}
      }

      _rtChat!
          .onPostgresChanges(
            event: PostgresChangeEvent.insert,
            schema: 'public',
            table: 'messages',
            filter: filter,
            callback: (payload) async {
              safeDebugLog('[TeamCubit] RT messages INSERT');
              await invalidateSnapshot();
              if (current()) await _onRealtimeMessageInsert(payload, current);
            },
          )
          .onPostgresChanges(
            event: PostgresChangeEvent.update,
            schema: 'public',
            table: 'messages',
            filter: filter,
            callback: (payload) async {
              safeDebugLog('[TeamCubit] RT messages UPDATE');
              if (current() && _acknowledgingSends.containsKey(_messageIdFromPayload(payload))) {
                await _onRealtimeMessageUpdate(payload, current);
                await invalidateSnapshot();
                return;
              }
              await invalidateSnapshot();
              if (current()) await _onRealtimeMessageUpdate(payload, current);
            },
          )
          .onPostgresChanges(
            event: PostgresChangeEvent.delete,
            schema: 'public',
            table: 'messages',
            filter: filter,
            callback: (payload) async {
              safeDebugLog('[TeamCubit] RT messages DELETE');
              if (current() && _acknowledgingSends.containsKey(_messageIdFromPayload(payload, old: true))) {
                await _onRealtimeMessageDelete(payload, current);
                await invalidateSnapshot();
                return;
              }
              await invalidateSnapshot();
              if (current()) await _onRealtimeMessageDelete(payload, current);
            },
          );

      _rtChat!.subscribe();
      // subscribe to reactions table for lightweight updates
      try {
        await _rtReactions?.unsubscribe();
      } catch (_) {}
      if (!current()) return;
      _rtReactions = sb.channel('public:message_reactions');
      Future<void> updateReactions(String? messageId) async {
        if (!current() || messageId == null || messageId.isEmpty) return;
        try {
          final res = await repo.loadReactionsForMessage(messageId);
          if (!current() || !state.chat.any((m) => m.id == messageId)) return;
          await invalidateSnapshot();
          if (!current()) return;
          final chat = [...state.chat];
          final idx = chat.indexWhere((m) => m.id == messageId);
          if (idx == -1) return;
          chat[idx] = chat[idx].copyWith(
            reactions: Map<String, int>.from(res['counts'] ?? {}),
            userReactions: (res['userReactions'] as List? ?? const [])
                .map((emoji) => emoji.toString()).toList(),
          );
          emit(state.copyWith(chat: _mergeCachedChat(chat)));
        } catch (_) {}
      }
      _rtReactions!
          .onPostgresChanges(
            event: PostgresChangeEvent.insert,
            schema: 'public',
            table: 'message_reactions',
            callback: (payload) => updateReactions(payload.newRecord['message_id']?.toString()),
          )
          .onPostgresChanges(
            event: PostgresChangeEvent.delete,
            schema: 'public',
            table: 'message_reactions',
            callback: (payload) => updateReactions(payload.oldRecord['message_id']?.toString()),
          );

      _rtReactions!.subscribe();
    } catch (_) {
      // тихо
    }
  }

  // --------------------------- ЗАДАНИЯ ---------------------------
  Future<void> proposeAssignment({
    required String title,
    required String description,
    String? link,
    String? due,
    List<Map<String, String>> attachments = const [],
  }) async {
    // RPC creates the assignment and its message-row card atomically.
    final res =
        await Supabase.instance.client.rpc('propose_assignment', params: {
      'p_team_id': state.team.id,
      'p_title': title.trim(),
      'p_description': description.trim(),
      'p_link': (link ?? '').trim(),
      'p_due': (due ?? '').trim(),
      'p_attachments': attachments,
    });

    final creation = _parseAssignmentCreationResult(res);
    if (creation.assignmentId.isEmpty || creation.messageId.isEmpty) {
      throw StateError('assignment_creation_missing_server_ids');
    }
    safeDebugLog(
        '[TeamCubit] proposeAssignment created assignment=${maskDebugId(creation.assignmentId)} message=${maskDebugId(creation.messageId)} type=${creation.msgType}');

    // Re-read both slices so the assignment bubble appears even if realtime is slow.
    await _reloadAssignments();
    await _reloadChatFromServer(preferMessageId: creation.messageId);
  }

  ({String assignmentId, String messageId, String msgType, String status})
      _parseAssignmentCreationResult(dynamic res) {
    if (res is Map) {
      final data = Map<String, dynamic>.from(res);
      return (
        assignmentId:
            (data['assignment_id'] ?? data['assignmentId'] ?? '').toString(),
        messageId: (data['message_id'] ?? data['messageId'] ?? '').toString(),
        msgType: (data['msg_type'] ?? data['msgType'] ?? '').toString(),
        status: (data['status'] ?? '').toString(),
      );
    }

    // Legacy RPC returned only assignment id. Treat it as incomplete for chat
    // persistence so UI does not show a fake assignment bubble.
    return (
      assignmentId: (res ?? '').toString(),
      messageId: '',
      msgType: '',
      status: '',
    );
  }

  Future<void> voteForPending() async {
    final a = state.pending;
    if (a == null) return;
    await _voteAssignment(a.id);
  }

  // 👇 новая публичная прокладка
  Future<void> voteFor(String assignmentId,
      {bool propagateError = false}) async {
    await _voteAssignment(assignmentId, propagateError: propagateError);
  }

  Future<void> _voteAssignment(String assignmentId,
      {bool propagateError = false}) async {
    final sb = Supabase.instance.client;
    final uid = sb.auth.currentUser?.id;
    if (uid == null || uid.isEmpty) return;

    try {
      final res = await sb.rpc('vote_assignment', params: {
        'p_assignment_id': assignmentId,
      });
      await _reloadAssignments();
      await _reloadChatFromServer();
      safeDebugLog(
          '[TeamCubit] vote RPC OK assignment=${maskDebugId(assignmentId)} user=${maskDebugId(uid)} resultType=${res.runtimeType}');
    } catch (e) {
      safeDebugLog(
          '[TeamCubit] vote failed assignment=${maskDebugId(assignmentId)} error=${e.runtimeType}');
      if (propagateError) rethrow;
    }
  }

  Future<void> publishPendingManually() async {
    final a = state.pending;
    if (a == null) return;
    await publishAssignment(a.id);
  }

  Future<void> publishAssignment(String assignmentId) async {
    await Supabase.instance.client.rpc('publish_assignment', params: {
      'p_assignment_id': assignmentId,
    });

    await _markDraftBubblePublished(assignmentId);
    await _reloadAssignments();
    await _reloadChatFromServer();
  }

  Future<void> markAssignmentDone({
    required String assignmentId,
    required bool done,
  }) async {
    await Supabase.instance.client.rpc('set_assignment_done', params: {
      'p_assignment_id': assignmentId,
      'p_done': done,
    });
    await _reloadAssignments();
  }

  bool isAssignmentDone(String id) => state.doneAssignmentIds.contains(id);

  Future<void> toggleCompleted(String id) async {
    final nowDone = !isAssignmentDone(id);
    await Supabase.instance.client.rpc('set_assignment_done', params: {
      'p_assignment_id': id,
      'p_done': nowDone,
    });
    await _reloadAssignments();
  }

  Future<void> updateAssignment(
    String id, {
    String? title,
    String? description,
    String? link,
    String? due,
    List<Map<String, String>>? attachments,
  }) async {
    await Supabase.instance.client.rpc('update_assignment', params: {
      'p_assignment_id': id,
      'p_title': (title ?? ''),
      'p_description': (description ?? ''),
      'p_link': (link ?? ''),
      'p_due': (due ?? ''),
      'p_attachments': attachments ?? const [],
    });
    await _reloadAssignments();
  }

  Future<void> removeAssignment(String id) async {
    await Supabase.instance.client.rpc('remove_assignment', params: {
      'p_assignment_id': id,
    });
    await _reloadAssignments();
  }

  // ---------------------- ВНУТРЕННЕЕ ----------------------
  Future<void> _reloadAssignments() async {
    if (isClosed) return;
    final ass = await _loadAssignmentsWithOfflineSnapshot();
    if (isClosed) return;
    _rememberAssignments(ass);
    unawaited(_persistAssignmentsSnapshot(ass));
    emit(state.copyWith(
      assignments: ass,
      doneAssignmentIds:
          ass.where((a) => a.completedByMe).map((a) => a.id).toSet(),
    ));
    await _hydrateAssignmentIdsInChat();
    safeDebugLog('[TeamCubit] assignments reloaded count=${ass.length}');
  }

  Future<void> _reloadChatFromServer({String? preferMessageId}) async {
    if (isClosed) return;
    try {
      final chatId = await _resolveMainChatId();
      final fresh = await repo.loadChat(state.team.id);
      if (isClosed) return;
      var reconciled = chatId == null
          ? _dedupeAndSort(fresh)
          : ChatMessageCacheStore.reconcileLatestPage(
              existing: state.chat,
              serverPage: fresh,
              pageLimit: 200,
            );
      if (chatId != null) {
        await ChatMessageCacheStore.applyLatestServerPage(
          chatId: chatId,
          serverPage: fresh,
          pageLimit: 200,
        );
      }
      if (preferMessageId != null &&
          preferMessageId.isNotEmpty &&
          !reconciled.any((message) => message.id == preferMessageId)) {
        final message =
            await repo.loadMessageById(state.team.id, preferMessageId);
        if (message != null) {
          reconciled = _mergeCachedChat([...reconciled, message]);
        }
      }
      if (isClosed) return;
      _rememberTeamChat(reconciled, allowEmpty: true);
      emit(state.copyWith(
        chat: reconciled,
        chatHasSnapshot: true,
        chatRefreshing: false,
        chatError: false,
      ));
      await _hydrateAssignmentIdsInChat();
    } catch (e) {
      safeDebugLog('[TeamCubit] chat reload failed: ${e.runtimeType}');
    }
  }

  Future<void> _markDraftBubblePublished(String assignmentId) async {
    final chat = [...state.chat];
    for (int i = chat.length - 1; i >= 0; i--) {
      final m = chat[i];
      if (m.assignmentId == assignmentId &&
          m.type == MessageType.assignmentDraft) {
        chat[i] = m.copyWith(type: MessageType.assignmentPublished);
        break;
      }
    }
    emit(state.copyWith(chat: _mergeCachedChat(chat)));
  }

  // Only reconcile assignment message type from server-backed assignment state.
  // Never invent assignmentId by title; new assignment bubbles must come from
  // messages.assignment_id returned by Supabase.
  Future<void> _hydrateAssignmentIdsInChat({bool Function()? current}) async {
    if (_closing || isClosed || current?.call() == false || state.chat.isEmpty) return;

    bool changed = false;
    final chat = [...state.chat];

    for (int i = 0; i < chat.length; i++) {
      final m = chat[i];
      final isAssType = m.type == MessageType.assignmentDraft ||
          m.type == MessageType.assignmentPublished;
      if ((m.assignmentId ?? '').isNotEmpty && isAssType) {
        final byId = state.assignments.where((x) => x.id == m.assignmentId);
        if (byId.isNotEmpty &&
            byId.first.published &&
            m.type == MessageType.assignmentDraft) {
          chat[i] = m.copyWith(type: MessageType.assignmentPublished);
          changed = true;
          continue;
        }
      }
    }

    if (changed) {
      emit(state.copyWith(chat: _mergeCachedChat(chat)));
      final prefs = await SharedPreferences.getInstance();
      if (_closing || isClosed || current?.call() == false) return;
      await prefs.setString(
        'learning_chat_${state.team.id}',
        jsonEncode(chat.map((e) => e.toJson()).toList()),
      );
    }
  }

  void _subscribeToAssignments() {
    final sb = Supabase.instance.client;

    // assignments (insert/update/delete)
    try {
      _rtAssignments?.unsubscribe();
    } catch (_) {}
    _rtAssignments = sb.channel('public:assignments');
    _rtAssignments!
        .onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'assignments',
          filter: PostgresChangeFilter(
            column: 'team_id',
            type: PostgresChangeFilterType.eq,
            value: state.team.id,
          ),
          callback: (_) => _reloadAssignments(),
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'assignments',
          filter: PostgresChangeFilter(
            column: 'team_id',
            type: PostgresChangeFilterType.eq,
            value: state.team.id,
          ),
          callback: (_) => _reloadAssignments(),
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.delete,
          schema: 'public',
          table: 'assignments',
          filter: PostgresChangeFilter(
            column: 'team_id',
            type: PostgresChangeFilterType.eq,
            value: state.team.id,
          ),
          callback: (_) => _reloadAssignments(),
        );

    // assignment_votes
    try {
      _rtVotes?.unsubscribe();
    } catch (_) {}
    _rtVotes = sb.channel('public:assignment_votes');
    _rtVotes!
        .onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'assignment_votes',
          callback: (_) => _reloadAssignments(),
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.delete,
          schema: 'public',
          table: 'assignment_votes',
          callback: (_) => _reloadAssignments(),
        );

    // assignment_done
    try {
      _rtDone?.unsubscribe();
    } catch (_) {}
    _rtDone = sb.channel('public:assignment_done');
    _rtDone!.onPostgresChanges(
      event: PostgresChangeEvent.all,
      schema: 'public',
      table: 'assignment_done',
      callback: (_) => _reloadAssignments(),
    );

    _rtAssignments!.subscribe();
    _rtVotes!.subscribe();
    _rtDone!.subscribe();
  }

  // --------------------------- ФАЙЛЫ ---------------------------
  Future<void> setFiles(List<FileItem> files) async {
    await repo.saveFiles(state.team.id, files);
    emit(state.copyWith(files: files));
  }

  @override
  Future<void> close() async {
    _closing = true;
    _cacheOwner?.dispose();
    try {
      await _rtChat?.unsubscribe();
      await _rtReactions?.unsubscribe();
      await _rtAssignments?.unsubscribe();
      await _rtVotes?.unsubscribe();
      await _rtDone?.unsubscribe();
    } catch (_) {}
    return super.close();
  }
}
