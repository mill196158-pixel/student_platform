import 'package:student_platform/src/ui/chats/core/project_chat_server_cache.dart';
import 'package:student_platform/src/ui/chats/core/confirmed_chat_row.dart';
// FILE: lib/src/ui/chats/data/dm_api.dart
import 'dart:async';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:student_platform/src/ui/learning/models/message.dart';
import 'package:student_platform/src/ui/learning/models/chat_file.dart';
import 'package:student_platform/src/ui/learning/models/local_attach.dart';
import 'package:student_platform/src/ui/chats/core/chat_message_cache_store.dart';
import 'package:student_platform/src/ui/chats/core/chat_message_memory_cache.dart';
import 'package:student_platform/src/ui/chats/core/chat_messages_load_state.dart';
import 'package:student_platform/src/utils/safe_debug_log.dart';
import 'chat_sync_realtime_gate.dart';

class DmAttachmentSaveException implements Exception {}

enum ConfirmedDmSource { serverRpc }

class ConfirmedDmPage {
  const ConfirmedDmPage(this.messages, this.hasMore, this.source);
  final List<Message> messages;
  final bool hasMore;
  final ConfirmedDmSource source;
}

class ChatSyncResult {
  const ChatSyncResult._({
    required this.ok,
    this.messages = const <Message>[],
    this.hasMoreBefore = false,
    this.error,
  });

  final bool ok;
  final List<Message> messages;
  final bool hasMoreBefore;
  final Object? error;

  factory ChatSyncResult.success(
    List<Message> messages, {
    bool hasMoreBefore = false,
  }) =>
      ChatSyncResult._(
        ok: true,
        messages: messages,
        hasMoreBefore: hasMoreBefore,
      );

  factory ChatSyncResult.failure(Object error) =>
      ChatSyncResult._(ok: false, error: error);
}

class _LatestDmSync {
  late final Future<ChatSyncResult> result;
  bool pageRequested = false;
}

class DmApi {
  static int _sessionGeneration = 0;
  static final SupabaseClient _sb = Supabase.instance.client;
  static final Map<String, List<Message>> _streamMessages = {};
  static final Map<String, StreamController<List<Message>>> _streamControllers =
      {};
  static final Map<String, StreamController<ChatMessagesViewState>>
      _viewControllers = {};
  static final Map<String, ChatMessagesViewState> _viewStates = {};
  static final Map<String, _LatestDmSync> _syncInFlight = {};
  static final Map<String, RealtimeChannel> _channels = {};
  static final Map<String, Timer> _channelRetries = {};
  static final Map<String, ChatSyncRealtimeGate> _syncGates = {};

  /// Per-chat clear boundary for the current user (one settings fetch).
  static final Map<(int, String, String), DateTime?> _clearedAtByChat = {};
  static final Map<(int, String, String), int> _clearBoundaryRevisions = {};

  static (int, String, String)? _clearBoundaryKey(String chatId,
      {bool testFallback = false}) {
    if (chatId.isEmpty) return null;
    final owner = _currentSessionUserId;
    if (owner == null || owner.isEmpty) {
      return testFallback ? (_sessionGeneration, '<test-no-owner>', chatId) : null;
    }
    return (_sessionGeneration, owner, chatId);
  }

  static int _clearBoundaryRevision(String chatId) {
    final key = _clearBoundaryKey(chatId);
    return key == null ? 0 : (_clearBoundaryRevisions[key] ?? 0);
  }

  /// Test counters: number of initial/page message fetches per chat.
  static final Map<String, int> debugLoadMessagesCounts = {};

  /// Test hook: replace page fetch inside [syncLatest] (delayed pages, etc.).
  static Future<({List<Message> messages, bool hasMore})> Function({
    required String chatId,
    required int limit,
    DateTime? clearedAt,
  })? debugSyncPageLoader;

  @visibleForTesting
  static Future<ConfirmedDmPage> Function({
    required String chatId,
    required int limit,
    DateTime? clearedAt,
  })? debugConfirmedPageLoader;

  /// Test hook for an in-flight older-page fetch.
  static Future<({List<Message> messages, bool hasMore})> Function({
    required String chatId,
    required Message before,
    required int limit,
    DateTime? clearedAt,
  })? debugOlderPageLoader;

  /// Test hook: replace targeted single-message load used by Realtime flush.
  static Future<Message?> Function({
    required String chatId,
    required String messageId,
  })? debugLoadMessageById;

  static void debugResetLoadCounts() => debugLoadMessagesCounts.clear();

  static int debugLoadCount(String chatId) =>
      debugLoadMessagesCounts[chatId] ?? 0;

  // A background operation always belongs to the account that started it.
  // The debug override lets the cache/realtime tests exercise account changes
  // without a live Supabase session.
  static String? get _currentSessionUserId {
    final override = ChatMessageCacheStore.debugUserIdOverride;
    if (override != null) return override;
    try {
      return _sb.auth.currentUser?.id;
    } catch (_) {
      return null;
    }
  }

  static bool _isCurrentSession(String? userId, int generation) =>
      userId != null &&
      userId.isNotEmpty &&
      generation == _sessionGeneration &&
      _currentSessionUserId == userId;

  static ChatSyncRealtimeGate _gateFor(String chatId) {
    final owner = _currentSessionUserId;
    final generation = _sessionGeneration;
    final gateKey = '$generation:$owner:$chatId';
    return _syncGates.putIfAbsent(
      gateKey,
      () => ChatSyncRealtimeGate(
        applyUpsert: (messageId) => _applyRealtimeUpsert(
          chatId,
          messageId,
          owner,
          generation,
        ),
        applyDelete: (messageId) => _applyRealtimeDelete(
          chatId,
          messageId,
          owner,
          generation,
        ),
      ),
    );
  }

  /// Test helper: enqueue/apply an upsert through the same gate as Realtime.
  static Future<void> debugHandleRealtimeUpsert({
    required String chatId,
    required String messageId,
  }) =>
      _gateFor(chatId).handleUpsert(messageId);

  /// Test helper: enqueue/apply a delete through the same gate as Realtime.
  static Future<void> debugHandleRealtimeDelete({
    required String chatId,
    required String messageId,
  }) =>
      _gateFor(chatId).handleDelete(messageId);

  static ChatSyncRealtimeGate? debugGateFor(String chatId) =>
      _syncGates['$_sessionGeneration:$_currentSessionUserId:$chatId'];

  static Future<void> _applyRealtimeUpsert(
    String chatId,
    String messageId,
    String? owner,
    int generation,
  ) async {
    if (!_isCurrentSession(owner, generation)) return;
    final boundaryRevision = _clearBoundaryRevision(chatId);
    final clearedAt = await loadClearedAt(chatId);
    if (!_isCurrentSession(owner, generation) ||
        _clearBoundaryRevision(chatId) != boundaryRevision) return;
    final message = debugLoadMessageById != null
        ? await debugLoadMessageById!(chatId: chatId, messageId: messageId)
        : await loadMessageById(chatId: chatId, messageId: messageId);
    if (!_isCurrentSession(owner, generation) || message == null ||
        _clearBoundaryRevision(chatId) != boundaryRevision) return;
    if (clearedAt != null && !message.at.isAfter(clearedAt)) return;
    final snap = await ChatMessageCacheStore.reconcileUpsert(chatId, message,
        userId: owner);
    if (!_isCurrentSession(owner, generation) ||
        _clearBoundaryRevision(chatId) != boundaryRevision) return;
    await ChatMessageCacheStore.pruneAtOrBefore(chatId, clearedAt,
        userId: owner);
    if (!_isCurrentSession(owner, generation) ||
        _clearBoundaryRevision(chatId) != boundaryRevision) return;
    _emitView(
      chatId,
      ChatMessagesViewState(
        phase: ChatMessagesLoadPhase.ready,
        messages: ChatMessageCacheStore.messagesSync(chatId, userId: owner),
        hasSnapshot: true,
        hasMoreBefore: snap.hasMoreBefore,
      ),
    );
  }

  static Future<void> _applyRealtimeDelete(
    String chatId,
    String messageId,
    String? owner,
    int generation,
  ) async {
    if (!_isCurrentSession(owner, generation)) return;
    final snap =
        await ChatMessageCacheStore.remove(chatId, messageId, userId: owner);
    if (!_isCurrentSession(owner, generation)) return;
    _emitView(
      chatId,
      ChatMessagesViewState(
        phase: ChatMessagesLoadPhase.ready,
        messages: snap.found ? snap.messages : const <Message>[],
        hasSnapshot: snap.found ||
            ChatMessageCacheStore.hasSnapshot(chatId, userId: owner),
        hasMoreBefore: snap.hasMoreBefore,
      ),
    );
  }

  // 1) Создать/вернуть chat_id ЛС
  static Future<String> getOrCreateChatId({required String peerId}) async {
    final res = await _sb.rpc('ensure_dm_chat', params: {'p_partner': peerId});
    return (res ?? '').toString();
  }

  /// One settings row for auth.uid() + chat. Null = never cleared.
  static Future<DateTime?> loadClearedAt(String chatId) async {
    final key = _clearBoundaryKey(chatId);
    if (key != null && _clearedAtByChat.containsKey(key)) {
      return _clearedAtByChat[key];
    }
    final me = _sb.auth.currentUser?.id;
    if (me == null || me.isEmpty || chatId.isEmpty) {
      return null;
    }
    final generation = _sessionGeneration;
    final revision = key == null ? 0 : (_clearBoundaryRevisions[key] ?? 0);
    bool invalidated() => key != null &&
        (_clearBoundaryRevisions[key] ?? 0) != revision;
    try {
      final row = await _sb
          .from('chat_user_settings')
          .select('cleared_at')
          .eq('user_id', me)
          .eq('chat_id', chatId)
          .maybeSingle();
      final cleared = row == null
          ? null
          : DateTime.tryParse((row['cleared_at'] ?? '').toString());
      if (_sb.auth.currentUser?.id != me || _sessionGeneration != generation) {
        throw StateError('Session changed while reading chat settings');
      }
      if (_clearBoundaryKey(chatId) != key) {
        throw StateError('Session changed while reading chat settings');
      }
      if (invalidated()) throw StateError('Chat settings changed during read');
      if (key != null) _clearedAtByChat[key] = cleared;
      return cleared;
    } catch (_) {
      if (invalidated()) rethrow;
      if (_sb.auth.currentUser?.id != me || _sessionGeneration != generation)
        rethrow;
      // A failed fetch is not evidence that history has never been cleared.
      // Keep the persisted floor and retry the server on the next request.
      return ChatMessageCacheStore.peek(chatId, userId: me).clearedAt;
    }
  }

  static void invalidateClearedAt(String chatId) {
    final key = _clearBoundaryKey(chatId);
    if (key != null) {
      _clearedAtByChat.remove(key);
      _clearBoundaryRevisions[key] = (_clearBoundaryRevisions[key] ?? 0) + 1;
    }
  }

  /// Test hook: seed clearedAt cache so sync can run without Supabase.
  static void debugPrimeClearedAt(String chatId, DateTime? value) {
    final key = _clearBoundaryKey(chatId, testFallback: true);
    if (key != null) _clearedAtByChat[key] = value;
  }

  @visibleForTesting
  static DateTime? debugCachedClearedAt(String chatId) =>
      _clearedAtByChat[_clearBoundaryKey(chatId, testFallback: true)];

  @visibleForTesting
  static Future<void> Function()? debugAfterSessionDetach;

  static ChatMessagesViewState viewStateFor(String chatId) {
    return _viewStates[chatId] ??
        ChatMessagesViewState(
          phase: ChatMessageCacheStore.hasSnapshot(chatId)
              ? ChatMessagesLoadPhase.ready
              : ChatMessagesLoadPhase.noSnapshot,
          messages: ChatMessageCacheStore.messagesSync(chatId),
          hasSnapshot: ChatMessageCacheStore.hasSnapshot(chatId),
          hasMoreBefore: ChatMessageCacheStore.peek(chatId).hasMoreBefore,
        );
  }

  static void _emitView(String chatId, ChatMessagesViewState state) {
    _viewStates[chatId] = state;
    final list = List<Message>.unmodifiable(state.messages);
    final current = _streamMessages.putIfAbsent(chatId, () => <Message>[]);
    current
      ..clear()
      ..addAll(list);
    final listCtrl = _streamControllers[chatId];
    if (listCtrl != null && !listCtrl.isClosed) {
      listCtrl.add(list);
    }
    final viewCtrl = _viewControllers[chatId];
    if (viewCtrl != null && !viewCtrl.isClosed) {
      viewCtrl.add(state);
    }
  }

  // 2) Загрузить сообщения (bulk RPC; no per-message profile N+1)
  static Future<List<Message>> loadMessages({
    required String chatId,
    int limit = 50,
    DateTime? since,
    DateTime? clearedAt,
  }) async {
    final page = await loadMessagesPage(
      chatId: chatId,
      limit: limit,
      clearedAt: clearedAt,
    );
    return page.messages;
  }

  static Future<({List<Message> messages, bool hasMore})> loadMessagesPage({
    required String chatId,
    int limit = 50,
    DateTime? beforeAt,
    String? beforeId,
    DateTime? clearedAt,
    int? boundaryRevision,
    VoidCallback? onPageRequest,
  }) async {
    debugLoadMessagesCounts[chatId] =
        (debugLoadMessagesCounts[chatId] ?? 0) + 1;

    final owner = _currentSessionUserId;
    final generation = _sessionGeneration;
    final revision = boundaryRevision ?? _clearBoundaryRevision(chatId);
    bool current() => _isCurrentSession(owner, generation) &&
        _clearBoundaryRevision(chatId) == revision;
    if (!current())
      throw StateError('Session changed');
    final clearFloor = clearedAt ?? await loadClearedAt(chatId);
    if (!current())
      throw StateError('Session changed');
    await ChatMessageCacheStore.pruneAtOrBefore(chatId, clearFloor,
        userId: owner);
    if (!current())
      throw StateError('Session changed');

    try {
      onPageRequest?.call();
      final rows = await _sb.rpc('get_chat_messages_page', params: {
        'p_chat_id': chatId,
        'p_limit': limit.clamp(1, 100),
        if (beforeAt != null) 'p_before_at': beforeAt.toUtc().toIso8601String(),
        if (beforeId != null && beforeId.isNotEmpty) 'p_before_id': beforeId,
      });

      if (!current())
        throw StateError('Session changed');
      final list = <Message>[];
      var hasMore = false;
      for (final row in (rows as List? ?? const [])) {
        final data = Map<String, dynamic>.from(row as Map);
        hasMore = data['has_more'] == true || hasMore;
        final message = _messageFromRow(data, chatId: chatId);
        if (clearFloor != null && !message.at.isAfter(clearFloor)) continue;
        list.add(message);
      }
      list.sort((a, b) {
        final byTime = a.at.compareTo(b.at);
        return byTime != 0 ? byTime : a.id.compareTo(b.id);
      });
      if (kDebugMode) {
        debugPrint(
          '[DM] loadMessagesPage rpc chat=${maskDebugId(chatId)} '
          'rows=${list.length} hasMore=$hasMore',
        );
      }
      return (messages: list, hasMore: hasMore);
    } catch (e) {
      if (!current()) rethrow;
      if (kDebugMode) {
        debugPrint(
          '[DM] get_chat_messages_page fallback chat=${maskDebugId(chatId)}: $e',
        );
      }
      final result = await _loadMessagesLegacyPage(
        chatId: chatId,
        limit: limit,
        beforeAt: beforeAt,
        beforeId: beforeId,
        clearedAt: clearFloor,
      );
      if (!current()) {
        throw StateError('Session changed');
      }
      return result;
    }
  }

  /// Never falls back to tables or local cache; validates raw data before
  /// constructing Message objects that otherwise normalize malformed fields.
  static Future<ConfirmedDmPage> loadConfirmedMessagesPage(String chatId,
      {required int limit, DateTime? clearedAt}) async {
    final rows = await _sb.rpc('get_chat_messages_page', params: {
      'p_chat_id': chatId,
      'p_limit': limit.clamp(1, 100),
    });
    return parseConfirmedMessagesPage(rows, chatId,
        limit: limit, clearedAt: clearedAt);
  }

  static ConfirmedDmPage parseConfirmedMessagesPage(Object? rows, String chatId,
      {required int limit, DateTime? clearedAt}) {
    if (chatId.isEmpty || rows is! List)
      throw const FormatException('Invalid chat page');
    final seen = <String>{};
    final messages = <Message>[];
    var hasMore = false;
    var sawMoreFlag = false;
    for (final row in rows) {
      if (row is! Map || row.keys.any((key) => key is! String))
        throw const FormatException('Invalid chat row');
      final data = Map<String, dynamic>.from(row);
      validateConfirmedChatRow(data, chatId);
      final id = data['id'],
          actualChat = data['chat_id'],
          date = data['at'] ?? data['created_at'],
          more = data['has_more'];
      if (id is! String ||
          id.isEmpty ||
          !seen.add(id) ||
          actualChat != chatId ||
          DateTime.tryParse(date?.toString() ?? '') == null ||
          (more != null && more is! bool)) {
        throw const FormatException('Invalid chat row');
      }
      if (more is bool) sawMoreFlag = true;
      hasMore = hasMore || more == true;
      final content = data['content'];
      if (content != null && content is! String) {
        throw const FormatException('Invalid confirmed chat content');
      }
      final attachments = (data['attachments'] as List).map((raw) {
        final attachment = Map<String, dynamic>.from(raw as Map);
        final deleted = attachment['is_deleted'];
        if (deleted != null && deleted is! bool) {
          throw const FormatException('Invalid confirmed file deletion status');
        }
        // Only an explicit RPC boolean establishes deletion provenance. Never
        // accept a caller-provided verification marker from the raw payload.
        attachment.remove('deletion_verified');
        if (deleted is bool) attachment['deletion_verified'] = true;
        return attachment;
      }).toList();
      final message = Message.fromJson(
          {...data, 'content': content ?? data['text'], 'msg_type': data['type'],
            'attachments': attachments});
      if (clearedAt == null || message.at.isAfter(clearedAt))
        messages.add(message);
    }
    if (!sawMoreFlag) hasMore = rows.length >= limit.clamp(1, 100);
    return ConfirmedDmPage(
        List.unmodifiable(messages), hasMore, ConfirmedDmSource.serverRpc);
  }

  /// Legacy table select used only when RPC is unavailable. Authors are left
  /// as provided by the row (no per-message get_user_profile loop).
  static Future<({List<Message> messages, bool hasMore})>
      _loadMessagesLegacyPage({
    required String chatId,
    int limit = 50,
    DateTime? beforeAt,
    String? beforeId,
    DateTime? clearedAt,
  }) async {
    var query = _sb.from('messages').select('*').eq('chat_id', chatId);

    if (clearedAt != null) {
      query = query.gt('created_at', clearedAt.toUtc().toIso8601String());
    }
    if (beforeAt != null) {
      query = query.lte('created_at', beforeAt.toUtc().toIso8601String());
    }

    final rows =
        await query.order('created_at', ascending: false).limit(limit + 1);

    final msgs = <Message>[];
    for (final row in (rows as List)) {
      final data = Map<String, dynamic>.from(row as Map);
      final id = (data['id'] ?? '').toString();
      if (beforeId != null && id == beforeId) continue;
      final message = _messageFromRow(data, chatId: chatId);
      if (clearedAt != null && !message.at.isAfter(clearedAt)) continue;
      msgs.add(message);
    }

    final hasMore = msgs.length > limit;
    final page = msgs.take(limit).toList().reversed.toList();

    final ids = page.map((m) => m.id).toList();
    if (ids.isNotEmpty) {
      final byMsg = await _loadFilesByMessage(ids);
      for (var i = 0; i < page.length; i++) {
        final m = page[i];
        page[i] = m.copyWith(attachments: byMsg[m.id] ?? const []);
      }
    }

    return (messages: page, hasMore: hasMore);
  }

  static Message _messageFromRow(Map<String, dynamic> m,
      {required String chatId}) {
    final authorName = (m['author_name'] ?? '').toString().trim();
    final authorLogin = (m['author_login'] ?? '').toString().trim();
    final attachments = _parseAttachments(m['attachments']);
    return Message(
      id: (m['id'] ?? '').toString(),
      chatId: (m['chat_id'] ?? chatId).toString(),
      authorId: (m['author_id'] ?? '').toString(),
      authorLogin: authorLogin,
      authorName: authorName.isNotEmpty
          ? authorName
          : (authorLogin.isNotEmpty ? authorLogin : 'Студент'),
      authorNameVerified: authorName.isNotEmpty || authorLogin.isNotEmpty,
      authorAvatarUrl: (m['author_avatar_url'] ?? '').toString(),
      text: (m['text'] ?? m['content'] ?? m['body'] ?? '').toString(),
      type: _typeFromServer((m['type'] ?? m['msg_type'] ?? 'text').toString()),
      at: DateTime.tryParse((m['at'] ?? m['created_at'] ?? '').toString()) ??
          DateTime.now(),
      editedAt:
          DateTime.tryParse((m['edited_at'] ?? m['editedAt'] ?? '').toString()),
      replyToId: (m['reply_to_id']?.toString().isNotEmpty ?? false)
          ? m['reply_to_id'].toString()
          : null,
      attachments: attachments,
      reactions: (m['reactions'] is Map)
          ? Map<String, int>.from(m['reactions'])
          : null,
      userReactions: m['user_reactions'] is List
          ? (m['user_reactions'] as List)
              .map((e) => e.toString())
              .where((s) => s.isNotEmpty)
              .toList()
          : null,
      isPinned: m['is_pinned'] == true,
    );
  }

  static List<ChatFile>? _parseAttachments(dynamic raw) {
    if (raw == null) return null;
    if (raw is List) {
      return raw
          .whereType<Map>()
          .map((item) => ChatFile.fromJson(Map<String, dynamic>.from(item)))
          .toList();
    }
    return null;
  }

  static Future<Map<String, List<ChatFile>>> _loadFilesByMessage(
      List<String> messageIds) async {
    final filesRows = await _sb
        .from('chat_files')
        .select('*')
        .inFilter('message_id', messageIds);
    final byMsg = <String, List<ChatFile>>{};
    for (final r in (filesRows as List)) {
      final m = Map<String, dynamic>.from(r as Map);
      final f = ChatFile.fromJson(m);
      final mid = (m['message_id'] ?? '').toString();
      byMsg.putIfAbsent(mid, () => []).add(f);
    }
    return byMsg;
  }

  /// Targeted single-message hydrate for Realtime / edit paths (one RPC ok).
  static Future<void> _hydrateAuthor(Map<String, dynamic> data) async {
    final authorId = (data['author_id'] ?? '').toString();
    if (authorId.isEmpty) return;
    if ((data['author_name'] ?? '').toString().trim().isNotEmpty &&
        (data['author_avatar_url'] ?? '').toString().trim().isNotEmpty) {
      return;
    }

    try {
      final user = await _sb
          .from('users')
          .select('login,name,surname,avatar_url')
          .eq('id', authorId)
          .maybeSingle();
      if (user != null) {
        final u = Map<String, dynamic>.from(user as Map);
        final fullName = [
          (u['name'] ?? '').toString(),
          (u['surname'] ?? '').toString(),
        ].where((s) => s.isNotEmpty).join(' ').trim();
        data['author_login'] = (u['login'] ?? '').toString();
        data['author_name'] =
            fullName.isNotEmpty ? fullName : (u['login'] ?? '').toString();
        data['author_avatar_url'] = (u['avatar_url'] ?? '').toString();
        return;
      }
    } catch (_) {}

    try {
      final res = await _sb.rpc('get_user_profile', params: {'p_id': authorId});
      Map<String, dynamic>? u;
      if (res is List && res.isNotEmpty) {
        u = Map<String, dynamic>.from(res.first as Map);
      } else if (res is Map) {
        u = Map<String, dynamic>.from(res);
      }
      if (u == null) return;
      final fullName = [
        (u['name'] ?? '').toString(),
        (u['surname'] ?? '').toString(),
      ].where((s) => s.trim().isNotEmpty).join(' ').trim();
      if (fullName.isNotEmpty) data['author_name'] = fullName;
      final avatar = (u['avatar_url'] ?? '').toString();
      if (avatar.isNotEmpty) data['author_avatar_url'] = avatar;
    } catch (_) {}
  }

  static bool _isForwardSourceDenial(Object error) =>
      error is PostgrestException &&
      (const {'401', '403', '404', '42501', 'PGRST301'}.contains(error.code) ||
          (error.code == 'P0001' &&
              const {'not_authenticated', 'chat_not_found',
                'academic_chat_expired', 'forbidden'}.contains(error.message)));

  /// The exact row is looked up only to establish an upper history cursor.
  /// The author's identity comes exclusively from the normal authorized page,
  /// which enforces membership, personal clears and academic expiry.
  static Future<Message?> loadForwardAuthorSource({
    required String chatId,
    required String messageId,
    required String authorId,
    required bool Function() isCurrent,
  }) async {
    if (!isCurrent()) return null;
    try {
      final source = await _sb
          .from('messages')
          .select('id,chat_id,author_id,created_at')
          .eq('chat_id', chatId)
          .eq('id', messageId)
          .maybeSingle();
      if (!isCurrent() || source == null) return null;
      final at = DateTime.tryParse((source['created_at'] ?? '').toString());
      if (at == null || source['chat_id'] != chatId ||
          source['id'] != messageId || source['author_id'] != authorId) {
        throw const FormatException('Invalid original message identity');
      }
      final response = await _sb.rpc('get_chat_messages_page', params: {
        'p_chat_id': chatId,
        'p_limit': 1,
        'p_before_at': at.toUtc().add(const Duration(microseconds: 1))
            .toIso8601String(),
      });
      if (!isCurrent()) return null;
      if (response is! List || response.length > 1) {
        throw const FormatException('Ambiguous original message page');
      }
      if (response.isEmpty) return null;
      final value = response.single;
      if (value is! Map<String, dynamic>) {
        throw const FormatException('Invalid original message page');
      }
      validateConfirmedChatRow(value, chatId);
      final visibleAt = DateTime.parse((value['at'] ?? value['created_at']).toString());
      if (visibleAt.isBefore(at)) return null;
      if (!visibleAt.isAtSameMomentAs(at) || value['id'] != messageId ||
          value['author_id'] != authorId ||
          ['author_name', 'author_login'].any(
              (key) => value[key] != null && value[key] is! String)) {
        // Multiple messages at the same timestamp cannot establish denial
        // or a new positive identity from this bounded page.
        throw const FormatException('Ambiguous original message identity');
      }
      return _messageFromRow(value, chatId: chatId);
    } catch (error) {
      if (_isForwardSourceDenial(error)) return null;
      rethrow;
    }
  }

  static Future<Message?> loadMessageById({
    required String chatId,
    required String messageId,
  }) async {
    try {
      // Prefer bulk RPC page filtered by fetching single row via table + one hydrate.
      final row = await _sb
          .from('messages')
          .select('*')
          .eq('chat_id', chatId)
          .eq('id', messageId)
          .maybeSingle();
      if (row == null) return null;

      final data = Map<String, dynamic>.from(row as Map);
      await _hydrateAuthor(data);

      final files = await _loadFilesByMessage([messageId]);
      return _messageFromRow(data, chatId: chatId).copyWith(
        attachments: files[messageId] ?? const [],
      );
    } catch (e) {
      if (kDebugMode) {
        debugPrint('[DM] loadMessageById failed: $e');
      }
      return null;
    }
  }

  /// Older page load. Throws on network/RPC failure so UI does not treat
  /// errors as "end of history".
  static Future<({List<Message> messages, bool hasMore})> loadOlderMessages({
    required String chatId,
    required Message before,
    int limit = 50,
  }) async {
    final owner = _currentSessionUserId;
    final generation = _sessionGeneration;
    final boundaryRevision = _clearBoundaryRevision(chatId);
    bool boundaryCurrent() => _isCurrentSession(owner, generation) &&
        _clearBoundaryRevision(chatId) == boundaryRevision;
    if (!boundaryCurrent())
      throw StateError('Session changed');
    final clearedAt = await loadClearedAt(chatId);
    if (!boundaryCurrent())
      throw StateError('Session changed');
    final page = debugOlderPageLoader != null
        ? await debugOlderPageLoader!(
            chatId: chatId, before: before, limit: limit, clearedAt: clearedAt)
        : await loadMessagesPage(
            chatId: chatId,
            limit: limit,
            beforeAt: before.at,
            beforeId: before.id,
            clearedAt: clearedAt,
            boundaryRevision: boundaryRevision,
          );
    if (!boundaryCurrent())
      throw StateError('Session changed');

    final older = page.messages.where((m) => m.id != before.id).toList()
      ..sort((a, b) => a.at.compareTo(b.at));

    await ChatMessageCacheStore.merge(
      chatId: chatId,
      userId: owner,
      messages: older,
      clearedAt: clearedAt,
      hasMoreBefore: page.hasMore,
    );
    if (!boundaryCurrent())
      throw StateError('Session changed');
    await ChatMessageCacheStore.pruneAtOrBefore(chatId, clearedAt,
        userId: owner);
    if (!boundaryCurrent())
      throw StateError('Session changed');

    final current = _streamMessages[chatId];
    final ctrl = _streamControllers[chatId];
    if (current != null && ctrl != null) {
      final existingIds = current.map((m) => m.id).toSet();
      final unique = older.where((m) => existingIds.add(m.id)).toList();
      if (unique.isNotEmpty) {
        current.insertAll(0, unique);
        final visible =
            ChatMessageCacheStore.messagesSync(chatId, userId: owner);
        current
          ..clear()
          ..addAll(visible);
        _emitView(
          chatId,
          viewStateFor(chatId).copyWith(
            phase: ChatMessagesLoadPhase.ready,
            messages: visible,
            hasSnapshot: true,
            hasMoreBefore: page.hasMore,
            clearError: true,
          ),
        );
        return (messages: unique, hasMore: page.hasMore);
      }
      _emitView(
        chatId,
        viewStateFor(chatId).copyWith(hasMoreBefore: page.hasMore),
      );
      return (messages: unique, hasMore: page.hasMore);
    }
    return (messages: older, hasMore: page.hasMore);
  }

  static String _publishOptimisticMessage({
    required String chatId,
    required String userId,
    required String text,
    String? replyToId,
    String? existingClientId,
    List<String> fileIds = const [],
  }) {
    final clientId = existingClientId ??
        'local_${DateTime.now().microsecondsSinceEpoch}_${Random().nextInt(999)}';
    final local = Message(
      id: clientId,
      chatId: chatId,
      authorId: userId,
      authorLogin: '',
      authorName: 'Вы',
      text: text,
      at: DateTime.now(),
      replyToId: replyToId,
      type: fileIds.isEmpty ? MessageType.text : MessageType.file,
      outboundFileIds: List.unmodifiable(fileIds),
      clientId: clientId,
      deliveryStatus: MessageDeliveryStatus.sending,
    );
    ChatMessageMemoryCache.upsert(chatId, local);
    final merged = ChatMessageCacheStore.messagesSync(chatId);
    _emitView(
      chatId,
      ChatMessagesViewState(
        phase: ChatMessagesLoadPhase.ready,
        messages: merged,
        hasSnapshot: true,
        hasMoreBefore: ChatMessageCacheStore.peek(chatId).hasMoreBefore,
      ),
    );
    return clientId;
  }

  static void _markOptimisticFailed({
    required String chatId,
    required String clientId,
  }) {
    final current = ChatMessageCacheStore.messagesSync(chatId);
    if (current.isEmpty) return;
    final next = current.map((message) {
      if (message.clientId == clientId || message.id == clientId) {
        return message.copyWith(deliveryStatus: MessageDeliveryStatus.failed);
      }
      return message;
    }).toList();
    ChatMessageMemoryCache.replace(chatId, next);
    final merged = ChatMessageCacheStore.messagesSync(chatId);
    _emitView(
      chatId,
      ChatMessagesViewState(
        phase: ChatMessagesLoadPhase.ready,
        messages: merged,
        hasSnapshot: true,
        hasMoreBefore: ChatMessageCacheStore.peek(chatId).hasMoreBefore,
      ),
    );
  }

  /// Single-flight latest sync. On error does NOT write [] over existing cache.
  static Future<ChatSyncResult> syncLatest({
    required String chatId,
    int limit = 50,
    bool invalidateClearBoundary = true,
  }) {
    if (chatId.isEmpty) {
      return Future.value(ChatSyncResult.success(const <Message>[]));
    }
    final owner = _currentSessionUserId;
    final generation = _sessionGeneration;
    if (!_isCurrentSession(owner, generation)) {
      return Future.value(
          ChatSyncResult.failure(StateError('No active session')));
    }
    final syncKey = '$generation:$owner:$chatId';
    final existing = _syncInFlight[syncKey];
    if (existing != null) return existing.result;

    final sync = _LatestDmSync();
    sync.result = _syncLatestImpl(
      chatId: chatId,
      limit: limit,
      invalidateClearBoundary: invalidateClearBoundary,
      owner: owner!,
      generation: generation,
      onPageRequest: () => sync.pageRequested = true,
    );
    _syncInFlight[syncKey] = sync;
    sync.result.whenComplete(() {
      if (identical(_syncInFlight[syncKey], sync)) {
        _syncInFlight.remove(syncKey);
      }
    });
    return sync.result;
  }

  static Future<ChatSyncResult> _syncLatestImpl({
    required String chatId,
    required int limit,
    required bool invalidateClearBoundary,
    required String owner,
    required int generation,
    required VoidCallback onPageRequest,
  }) async {
    final gate = _gateFor(chatId);
    return gate.runExclusiveSync(() async {
      try {
        if (!_isCurrentSession(owner, generation)) {
          return ChatSyncResult.failure(StateError('Session changed'));
        }
        if (invalidateClearBoundary) invalidateClearedAt(chatId);
        final boundaryRevision = _clearBoundaryRevision(chatId);
        bool currentBoundary() => _isCurrentSession(owner, generation) &&
            _clearBoundaryRevision(chatId) == boundaryRevision;
        final clearedAt = await loadClearedAt(chatId);
        if (!currentBoundary()) {
          return ChatSyncResult.failure(StateError('Session changed'));
        }
        final projectCache = ProjectChatServerCache.qaInstance;
        if (projectCache != null &&
            (debugSyncPageLoader == null || debugConfirmedPageLoader != null)) {
          final projectOwner = projectCache.scope.capture();
          bool currentProjectOwner() => projectOwner != null &&
              projectOwner.userId == owner &&
              currentBoundary() &&
              projectCache.scope.isCurrent(projectOwner);
          unawaited(() async {
            try {
              if (!currentProjectOwner()) return;
              final ticket = await projectCache.begin(chatId,
                  isCurrent: currentProjectOwner);
              if (ticket == null || !currentProjectOwner()) return;
              final confirmed = debugConfirmedPageLoader != null
                  ? await debugConfirmedPageLoader!(
                      chatId: chatId, limit: limit, clearedAt: clearedAt)
                  : await loadConfirmedMessagesPage(chatId,
                      limit: limit, clearedAt: clearedAt);
              if (!currentProjectOwner() ||
                  confirmed.source != ConfirmedDmSource.serverRpc) return;
              final tombs = gate.pendingDeleteTombstones;
              final safe = confirmed.messages
                  .where((m) => !tombs.contains(m.id))
                  .toList();
              await projectCache.saveServerPage(ticket, safe,
                  hasMore: confirmed.hasMore, clearedAt: clearedAt);
            } catch (_) {/* Keep the last confirmed page on any failure. */}
          }());
        }
        if (debugSyncPageLoader != null) onPageRequest();
        final page = debugSyncPageLoader != null
            ? await debugSyncPageLoader!(
                chatId: chatId,
                limit: limit,
                clearedAt: clearedAt,
              )
            : await loadMessagesPage(
                chatId: chatId,
                limit: limit,
                clearedAt: clearedAt,
                boundaryRevision: boundaryRevision,
                onPageRequest: onPageRequest,
              );
        if (!currentBoundary()) {
          return ChatSyncResult.failure(StateError('Session changed'));
        }
        // DELETE tombstones win over a page fetched before the delete.
        final tombs = gate.pendingDeleteTombstones;
        final serverPage = tombs.isEmpty
            ? page.messages
            : page.messages
                .where((m) => !tombs.contains(m.id))
                .toList(growable: false);
        final snap = await ChatMessageCacheStore.applyLatestServerPage(
          chatId: chatId,
          userId: owner,
          serverPage: serverPage,
          pageLimit: limit,
          clearedAt: clearedAt,
          hasMoreBefore: page.hasMore,
        );
        if (!currentBoundary()) {
          return ChatSyncResult.failure(StateError('Session changed'));
        }
        _emitView(
          chatId,
          ChatMessagesViewState(
            phase: ChatMessagesLoadPhase.ready,
            messages: snap.messages,
            hasSnapshot: true,
            hasMoreBefore: snap.hasMoreBefore,
          ),
        );
        return ChatSyncResult.success(
          snap.messages,
          hasMoreBefore: snap.hasMoreBefore,
        );
      } catch (e) {
        if (!_isCurrentSession(owner, generation)) {
          return ChatSyncResult.failure(StateError('Session changed'));
        }
        if (kDebugMode) {
          debugPrint('[DM] syncLatest failed chat=${maskDebugId(chatId)}: $e');
        }
        final cached = ChatMessageCacheStore.peek(chatId, userId: owner);
        _emitView(
          chatId,
          ChatMessagesViewState(
            phase: ChatMessagesLoadPhase.error,
            messages: cached.found ? cached.messages : const <Message>[],
            hasSnapshot: cached.found,
            hasMoreBefore: cached.hasMoreBefore,
            error: e,
          ),
        );
        return ChatSyncResult.failure(e);
      }
      // Buffered Realtime ops flush in runExclusiveSync finally — even on error.
    });
  }

  /// Backward-compatible refresh. Never pretends a network error is an empty chat.
  static Future<List<Message>> refreshStream({required String chatId}) async {
    if (chatId.isEmpty) return const <Message>[];
    final result = await syncLatest(chatId: chatId);
    if (!result.ok) {
      return ChatMessageCacheStore.messagesSync(chatId);
    }
    return List<Message>.unmodifiable(result.messages);
  }

  static Future<void> _ensureSynced(String chatId) async {
    final current = _viewStates[chatId];
    if (current != null) _ensureRealtime(chatId);
    if (current == null ||
        current.phase == ChatMessagesLoadPhase.noSnapshot ||
        current.phase == ChatMessagesLoadPhase.ready ||
        current.phase == ChatMessagesLoadPhase.error) {
      if (current != null && current.hasSnapshot) {
        _emitView(
          chatId,
          current.copyWith(phase: ChatMessagesLoadPhase.refreshing),
        );
      }
      await syncLatest(chatId: chatId);
    }
  }

  /// Rich state stream: snapshot-first, one sync, realtime patches.
  static Stream<ChatMessagesViewState> watchMessagesState({
    required String chatId,
  }) {
    if (_viewControllers.containsKey(chatId)) {
      final ctrl = _viewControllers[chatId]!;
      unawaited(_ensureSynced(chatId));
      return Stream<ChatMessagesViewState>.multi((controller) {
        final current = _viewStates[chatId];
        if (current != null) {
          controller.add(current);
        }
        final sub = ctrl.stream.listen(
          controller.add,
          onError: controller.addError,
          onDone: controller.close,
        );
        controller.onCancel = sub.cancel;
      });
    }

    final viewCtrl = StreamController<ChatMessagesViewState>.broadcast();
    final listCtrl = StreamController<List<Message>>.broadcast();
    _viewControllers[chatId] = viewCtrl;
    _streamControllers[chatId] = listCtrl;
    _streamMessages.putIfAbsent(chatId, () => <Message>[]);

    unawaited(_bootstrapWatch(chatId));

    return viewCtrl.stream;
  }

  static Future<void> _bootstrapWatch(String chatId) async {
    final owner = _currentSessionUserId;
    final generation = _sessionGeneration;
    if (!_isCurrentSession(owner, generation)) return;
    // 1) Snapshot first (empty found snapshot is valid).
    final snap = await ChatMessageCacheStore.read(chatId, userId: owner);
    if (!_isCurrentSession(owner, generation)) return;
    if (snap.found) {
      _emitView(
        chatId,
        ChatMessagesViewState(
          phase: ChatMessagesLoadPhase.refreshing,
          messages: snap.messages,
          hasSnapshot: true,
          hasMoreBefore: snap.hasMoreBefore,
        ),
      );
    } else {
      _emitView(
        chatId,
        const ChatMessagesViewState(
          phase: ChatMessagesLoadPhase.noSnapshot,
          messages: <Message>[],
          hasSnapshot: false,
        ),
      );
    }

    // 2) One realtime subscription.
    _ensureRealtime(chatId);

    // 3) Exactly one background sync (deduped).
    await syncLatest(chatId: chatId);
  }

  // Bind callbacks to the owner and epoch at subscription creation. A late
  // event from an old channel must never be applied to a new account.
  static Future<void> Function(String) _boundRealtimeUpsert(String chatId,
      {required bool dedupe}) {
    final owner = _currentSessionUserId;
    final generation = _sessionGeneration;
    final gate = _gateFor(chatId);
    final projectCache = ProjectChatServerCache.qaInstance;
    final projectOwner = projectCache?.scope.capture();
    return (id) async {
      if (id.isEmpty || !_isCurrentSession(owner, generation)) return;
      if (projectCache != null &&
          projectOwner != null &&
          projectCache.scope.isCurrent(projectOwner)) {
        try {
          await projectCache.invalidate(chatId);
        } catch (_) {}
      }
      if (!_isCurrentSession(owner, generation)) return;
      if (dedupe && !gate.isBusy) {
        final current = _streamMessages[chatId] ?? const <Message>[];
        if (current.any((message) => message.id == id)) return;
      }
      await gate.handleUpsert(id);
    };
  }

  @visibleForTesting
  static Future<void> Function(String) debugCaptureRealtimeUpsert(
          String chatId) =>
      _boundRealtimeUpsert(chatId, dedupe: false);

  static void _ensureRealtime(String chatId, {bool retryOnClose = true}) {
    if (_channels.containsKey(chatId)) return;
    final owner = _currentSessionUserId;
    final generation = _sessionGeneration;
    if (!_isCurrentSession(owner, generation)) return;
    _channelRetries.remove(chatId)?.cancel();
    final gate = _gateFor(chatId);
    final projectCache = ProjectChatServerCache.qaInstance;
    final projectOwner = projectCache?.scope.capture();
    final insert = _boundRealtimeUpsert(chatId, dedupe: true);
    final update = _boundRealtimeUpsert(chatId, dedupe: false);

    String idFromPayload(PostgresChangePayload payload, {bool old = false}) {
      final record = old ? payload.oldRecord : payload.newRecord;
      return (record['id'] ?? '').toString();
    }

    Future<void> insertOne(PostgresChangePayload payload) =>
        insert(idFromPayload(payload));
    Future<void> updateOne(PostgresChangePayload payload) =>
        update(idFromPayload(payload));
    Future<void> deleteOne(PostgresChangePayload payload) async {
      final id = idFromPayload(payload, old: true);
      if (id.isEmpty || !_isCurrentSession(owner, generation)) return;
      if (projectCache != null &&
          projectOwner != null &&
          projectCache.scope.isCurrent(projectOwner)) {
        try {
          await projectCache.invalidate(chatId);
        } catch (_) {}
      }
      if (!_isCurrentSession(owner, generation)) return;
      await gate.handleDelete(id);
    }

    final ch = _sb.channel('dm:messages:$chatId');
    _channels[chatId] = ch;
    var feedReady = false;
    var feedEpoch = 0;
    var canRetry = retryOnClose;
    bool hasViewer() =>
        _isCurrentSession(owner, generation) &&
        (_viewControllers[chatId]?.hasListener ?? false);
    bool watching(int epoch) =>
        feedReady &&
        feedEpoch == epoch &&
        hasViewer() &&
        identical(_channels[chatId], ch);

    Future<void> reconcile(int epoch) async {
      if (!watching(epoch)) return;
      final pending = _syncInFlight['$generation:$owner:$chatId'];
      if (pending != null) {
        // A request that starts after the feed is ready already covers the gap.
        if (!pending.pageRequested) return;
        await pending.result;
      }
      if (watching(epoch)) await syncLatest(chatId: chatId);
    }

    ch
      ..onPostgresChanges(
        event: PostgresChangeEvent.insert,
        schema: 'public',
        table: 'messages',
        filter: PostgresChangeFilter(
          type: PostgresChangeFilterType.eq,
          column: 'chat_id',
          value: chatId,
        ),
        callback: (payload) => insertOne(payload),
      )
      ..onPostgresChanges(
        event: PostgresChangeEvent.update,
        schema: 'public',
        table: 'messages',
        filter: PostgresChangeFilter(
          type: PostgresChangeFilterType.eq,
          column: 'chat_id',
          value: chatId,
        ),
        callback: (payload) => updateOne(payload),
      )
      ..onPostgresChanges(
        event: PostgresChangeEvent.delete,
        schema: 'public',
        table: 'messages',
        filter: PostgresChangeFilter(
          type: PostgresChangeFilterType.eq,
          column: 'chat_id',
          value: chatId,
        ),
        callback: (payload) => deleteOne(payload),
      )
      ..onSystemEvents((payload) {
        // Joining the socket topic can precede the Postgres subscription.
        if (feedReady ||
            payload is! Map ||
            payload['extension'] != 'postgres_changes' ||
            payload['status'] != 'ok') {
          return;
        }
        feedReady = true;
        canRetry = true;
        unawaited(reconcile(++feedEpoch));
      })
      ..subscribe((status, _) {
        if (status != RealtimeSubscribeStatus.subscribed) {
          feedReady = false;
          feedEpoch++;
        }
        if (status == RealtimeSubscribeStatus.closed &&
            identical(_channels[chatId], ch)) {
          _channels.remove(chatId);
          if (canRetry && hasViewer()) {
            // Unlike a transport error, terminal close removes the SDK channel.
            // Retry once until the replacement actually joins Postgres.
            _channelRetries[chatId] = Timer(const Duration(seconds: 1), () {
              _channelRetries.remove(chatId);
              if (hasViewer() && !_channels.containsKey(chatId)) {
                _ensureRealtime(chatId, retryOnClose: false);
              }
            });
          }
        }
      });

    final listCtrl = _streamControllers[chatId];
    listCtrl?.onCancel = () async {
      // Keep channel alive while view controller has listeners; tear down on logout.
    };
  }

  // 3) Realtime подписка по chat_id (list stream)
  static Stream<List<Message>> watchMessages({required String chatId}) {
    return watchMessagesState(chatId: chatId).map((s) => s.messages);
  }

  /// Stop realtime, clear in-memory streams/maps, clear clearedAt cache.
  static Future<void> clearSessionState() async {
    _sessionGeneration++;
    // Detach the old generation synchronously. Awaiting unsubscribe before
    // clearing the shared maps could otherwise erase a new session's entries.
    final channels = _channels.values.toList();
    final streams = _streamControllers.values.toList();
    final views = _viewControllers.values.toList();
    for (final retry in _channelRetries.values) {
      retry.cancel();
    }
    _channelRetries.clear();
    _channels.clear();
    _streamControllers.clear();
    _viewControllers.clear();
    _streamMessages.clear();
    _viewStates.clear();
    _syncInFlight.clear();
    _syncGates.clear();
    _clearedAtByChat.clear();
    _clearBoundaryRevisions.clear();
    debugLoadMessagesCounts.clear();
    debugSyncPageLoader = null;
    debugOlderPageLoader = null;
    debugLoadMessageById = null;

    await debugAfterSessionDetach?.call();

    for (final ch in channels) {
      try {
        await ch.unsubscribe();
      } catch (_) {}
    }
    for (final ctrl in streams) {
      try {
        await ctrl.close();
      } catch (_) {}
    }
    for (final ctrl in views) {
      try {
        await ctrl.close();
      } catch (_) {}
    }
  }

  // 4) Отправка текста + привязка файлов
  static Future<String> sendText({
    required String chatId,
    required String text,
    String? replyToId,
    List<String>? fileIds,
    String? clientKey,
    void Function(String)? onOptimistic,
    Future<void> Function()? onAttachmentQueued,
  }) async {
    final uid = _sb.auth.currentUser?.id;
    if (uid == null) throw Exception('Not authenticated');
    final generation = _sessionGeneration;
    bool isCurrentSession() =>
        generation == _sessionGeneration && _sb.auth.currentUser?.id == uid;
    final ids = List<String>.unmodifiable(fileIds ?? const []);
    final optimisticId = _publishOptimisticMessage(
      chatId: chatId,
      userId: uid,
      text: text,
      replyToId: replyToId,
      existingClientId: clientKey,
      fileIds: ids,
    );
    onOptimistic?.call(optimisticId);
    final optimistic = ChatMessageCacheStore.messagesSync(chatId, userId: uid)
        .firstWhere((m) => m.id == optimisticId);
    // Persist the original key and payload before the request can commit remotely.
    if (onAttachmentQueued != null && ids.isNotEmpty) {
      try {
        await ChatMessageCacheStore.persistPendingSend(uid, chatId, optimisticId);
      } catch (_) {
        if (isCurrentSession()) {
          final restored = await ChatMessageCacheStore.remove(
              chatId, optimisticId, userId: uid);
          if (isCurrentSession()) {
            _emitView(chatId, ChatMessagesViewState(
              phase: ChatMessagesLoadPhase.ready,
              messages: restored.messages,
              hasSnapshot: restored.found,
              hasMoreBefore: restored.hasMoreBefore,
            ));
          }
        }
        throw DmAttachmentSaveException();
      }
      if (isCurrentSession()) await onAttachmentQueued();
    } else {
      await ChatMessageCacheStore.upsert(chatId, optimistic, userId: uid);
    }
    if (!isCurrentSession()) throw StateError('Session changed before send');
    late final String mid;
    try {
      final result = await _sb.rpc('send_dm_message_once', params: {
        'p_chat_id': chatId,
        'p_client_key': optimisticId,
        'p_text': text,
        'p_reply_to': replyToId,
        'p_file_ids': ids,
      });
      if (result is! String || result.isEmpty) {
        throw StateError('Invalid send acknowledgement');
      }
      mid = result;
    } catch (_) {
      if (isCurrentSession())
        _markOptimisticFailed(chatId: chatId, clientId: optimisticId);
      rethrow;
    }
    if (!isCurrentSession()) return mid;
    // The write is acknowledged. Hydration must never trigger another send.
    Message? hydrated;
    try {
      hydrated = debugLoadMessageById != null
          ? await debugLoadMessageById!(chatId: chatId, messageId: mid)
          : await loadMessageById(chatId: chatId, messageId: mid);
    } catch (_) {}
    if (!isCurrentSession()) return mid;
    // Realtime can deliver the acknowledged row before the targeted read
    // finishes. Keep its attachment metadata when that read fails.
    hydrated ??= ChatMessageCacheStore.messagesSync(chatId, userId: uid)
        .where((m) =>
            !m.isLocal && m.id == mid && m.chatId == chatId && m.authorId == uid)
        .firstOrNull;
    final confirmed = hydrated ??
        optimistic.copyWith(
          id: mid,
          clearClientId: true,
          deliveryStatus: MessageDeliveryStatus.sent,
        );
    try {
      await ChatMessageCacheStore.reconcileUpsert(chatId, confirmed,
          clientId: optimisticId, userId: uid);
      if (!isCurrentSession()) return mid;
      _emitView(
          chatId,
          ChatMessagesViewState(
            phase: ChatMessagesLoadPhase.ready,
            messages: ChatMessageCacheStore.messagesSync(chatId, userId: uid),
            hasSnapshot: true,
            hasMoreBefore: ChatMessageCacheStore.peek(chatId).hasMoreBefore,
          ));
    } catch (e) {
      safeDebugLog(
          '[DM] acknowledged message cache update failed: ${e.runtimeType}');
    }
    return mid;
  }

  /// Retry with the persisted key and payload; the server acknowledges once.
  static Future<String> retryFailedText({
    required String chatId,
    required Message message,
  }) async {
    final uid = _sb.auth.currentUser?.id;
    if (uid == null || message.authorId != uid || message.chatId != chatId ||
        !message.isFailed || message.requiresExplicitAcknowledgement) return '';
    final retryKey = message.clientId ?? message.id;
    if (retryKey.isEmpty) return '';
    // A stale bubble is not authority to send. Re-read the failed payload
    // from this user's current conversation after any async route lookup.
    final pending = ChatMessageCacheStore.messagesSync(chatId, userId: uid)
        .where((m) => m.authorId == uid && m.chatId == chatId && m.isFailed &&
            !m.requiresExplicitAcknowledgement && (m.clientId ?? m.id) == retryKey)
        .firstOrNull;
    if (pending == null) return '';
    message = pending;
    final text = message.text;
    final replyToId = message.replyToId;
    final fileIds = message.outboundFileIds.isNotEmpty
        ? message.outboundFileIds
        : (message.attachments ?? const <ChatFile>[])
            .map((f) => f.id)
            .where((id) => id.isNotEmpty)
            .toList();
    if (text.isEmpty && fileIds.isEmpty) return '';

    final clientKey = message.clientId ?? message.id;
    return sendText(
      chatId: chatId,
      text: text,
      replyToId: replyToId,
      fileIds: fileIds.isEmpty ? null : fileIds,
      clientKey: clientKey,
    );
  }

  // 5) Прочитано до сообщения
  static Future<void> markRead(
      {required String chatId, required String messageId}) async {
    final uid = _sb.auth.currentUser?.id;
    if (uid == null) return;
    await _sb.from('chat_reads').upsert({
      'chat_id': chatId,
      'user_id': uid,
      'last_message_id': messageId,
      'seen_at': DateTime.now().toIso8601String(),
    }, onConflict: 'chat_id,user_id');
  }

  /// Peer read cursor for DM receipts (`peer.last_read_at >= message.created_at`).
  static Future<DateTime?> getPeerLastReadAt({
    required String chatId,
    required String peerId,
  }) async {
    if (chatId.isEmpty || peerId.isEmpty) return null;
    final row = await _sb
        .from('chat_reads')
        .select('last_read_at')
        .eq('chat_id', chatId)
        .eq('user_id', peerId)
        .maybeSingle();
    final raw = row?['last_read_at'];
    if (raw is DateTime) return raw.toUtc();
    if (raw is String && raw.isNotEmpty) {
      return DateTime.tryParse(raw)?.toUtc();
    }
    return null;
  }

  // 6) Метаданные непрочитанного
  static Future<Map<String, dynamic>> getUnreadMeta(String chatId) async {
    final res =
        await _sb.rpc('get_unread_in_chat', params: {'p_chat_id': chatId});
    if (res == null) return {'unread_count': 0, 'first_unread_id': null};
    if (res is List && res.isNotEmpty) {
      final m = Map<String, dynamic>.from(res.first as Map);
      return {
        'unread_count': (m['unread_count'] ?? 0) as int,
        'first_unread_id': (m['first_unread_id'] as String?)
      };
    }
    if (res is Map) {
      final m = Map<String, dynamic>.from(res);
      return {
        'unread_count': (m['unread_count'] ?? 0) as int,
        'first_unread_id': (m['first_unread_id'] as String?)
      };
    }
    return {'unread_count': 0, 'first_unread_id': null};
  }

  // 7) Реакции
  static Future<void> toggleReaction(String messageId, String emoji) async {
    await _sb.rpc('toggle_message_reaction', params: {
      'p_message_id': messageId,
      'p_emoji': emoji,
    });
  }

  // 8) Пин/удаление (SECURITY DEFINER RPC — оба участника ЛС могут откреплять)
  static Future<void> pinMessage(
    String messageId,
    bool pin, {
    String? chatId,
  }) async {
    final cid = (chatId ?? '').trim();
    List<Message>? previous;
    if (cid.isNotEmpty) {
      previous = ChatMessageCacheStore.messagesSync(cid);
      final next = previous
          .map((m) => m.id == messageId ? m.copyWith(isPinned: pin) : m)
          .toList();
      ChatMessageMemoryCache.replace(cid, next);
      _emitView(
        cid,
        ChatMessagesViewState(
          phase: ChatMessagesLoadPhase.ready,
          messages: ChatMessageCacheStore.messagesSync(cid),
          hasSnapshot: true,
          hasMoreBefore: ChatMessageCacheStore.peek(cid).hasMoreBefore,
        ),
      );
    }

    try {
      await _sb.rpc('pin_message', params: {
        'p_message_id': messageId,
        'p_pinned': pin,
      });
    } catch (_) {
      if (cid.isNotEmpty && previous != null) {
        ChatMessageMemoryCache.replace(cid, previous);
        _emitView(
          cid,
          ChatMessagesViewState(
            phase: ChatMessagesLoadPhase.ready,
            messages: ChatMessageCacheStore.messagesSync(cid),
            hasSnapshot: true,
            hasMoreBefore: ChatMessageCacheStore.peek(cid).hasMoreBefore,
          ),
        );
      }
      rethrow;
    }
  }

  static Future<void> deleteMessage(String messageId) async {
    await _sb.from('messages').delete().eq('id', messageId);
  }

  /// Edit own plain-text message via SECURITY DEFINER RPC.
  static Future<Message> editOwnMessage({
    required String messageId,
    required String text,
  }) async {
    final res = await _sb.rpc('edit_own_message', params: {
      'p_message_id': messageId,
      'p_text': text,
    });

    Map<String, dynamic>? row;
    if (res is Map) {
      row = Map<String, dynamic>.from(res);
    } else if (res is List && res.isNotEmpty) {
      row = Map<String, dynamic>.from(res.first as Map);
    }
    if (row == null) {
      throw Exception('empty_edit_response');
    }

    final chatId = (row['chat_id'] ?? '').toString();
    await _hydrateAuthor(row);
    final files = chatId.isEmpty
        ? <String, List<ChatFile>>{}
        : await _loadFilesByMessage([messageId]);
    final message = _messageFromRow(row, chatId: chatId).copyWith(
      attachments: files[messageId] ?? const [],
    );

    if (chatId.isNotEmpty) {
      final snap = await ChatMessageCacheStore.reconcileUpsert(chatId, message);
      _emitView(
        chatId,
        ChatMessagesViewState(
          phase: ChatMessagesLoadPhase.ready,
          messages: snap.messages,
          hasSnapshot: true,
          hasMoreBefore: snap.hasMoreBefore,
        ),
      );
    }

    return message;
  }

  // 9) Upload
  static Future<String> upload(LocalAttach local, String chatId) async {
    throw UnimplementedError('Use ChatAttachmentsController.upload instead');
  }

  static MessageType _typeFromServer(String? s) {
    switch (s) {
      case 'assignmentDraft':
        return MessageType.assignmentDraft;
      case 'assignmentPublished':
        return MessageType.assignmentPublished;
      case 'file':
        return MessageType.file;
      default:
        return MessageType.text;
    }
  }

  static Future<ChatFile?> getFile(String fileId) async {
    try {
      final row = await _sb
          .from('chat_files')
          .select('*')
          .eq('id', fileId)
          .maybeSingle();
      if (row == null) return null;
      return ChatFile.fromJson(Map<String, dynamic>.from(row as Map));
    } catch (_) {
      return null;
    }
  }
}
