import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:flutter/foundation.dart';

import 'package:student_platform/src/config/supabase_config.dart';
import 'package:student_platform/src/core/auth_session_scope.dart';
import 'package:student_platform/src/ui/chats/core/chat_message_memory_cache.dart';
import 'package:student_platform/src/ui/chats/core/forward_author_proof_cache.dart';
import 'package:student_platform/src/ui/chats/core/project_chat_server_cache.dart';
import 'package:student_platform/src/ui/chats/data/dm_api.dart';

/// Thin RPC wrappers for personal DM archive / hide-for-me.
class ChatArchiveApi {
  ChatArchiveApi._();

  static SupabaseClient get _sb => Supabase.instance.client;

  static Future<void> setPersonalChatArchived({
    required String chatId,
    required bool archived,
  }) async {
    await _sb.rpc(
      'set_personal_chat_archived',
      params: {
        'p_chat_id': chatId,
        'p_archived': archived,
      },
    );
  }

  static Future<void> hidePersonalChatForMe({
    required String chatId,
    required AuthSessionScope scope,
    required AuthOperationScope owner,
  }) async {
    final cache = ProjectChatServerCache.qaInstance;
    if (!scope.isCurrent(owner) ||
        (cache != null && !identical(cache.scope, scope))) {
      throw StateError('Chat owner changed before hiding history');
    }
    final project = cache?.project ?? SupabaseConfig.url;
    final proofs = ForwardAuthorProofCache.instance;
    final hideToken = await proofs.beginChatHistoryHide(
      scope: scope,
      owner: owner,
      project: project,
      chatId: chatId,
    );
    if (hideToken == null) {
      throw StateError('Unable to secure forwarded authors before hiding');
    }
    await hidePersonalChatWith(
      chatId: chatId,
      cache: cache,
      remoteHide: () async {
        if (!proofs.isChatHistoryHideCurrent(
            scope: scope,
            owner: owner,
            project: project,
            chatId: chatId,
            token: hideToken)) {
          throw StateError('Unable to secure forwarded authors before hiding');
        }
        await _sb
            .rpc('hide_personal_chat_for_me', params: {'p_chat_id': chatId});
      },
      clearLocal: () {
        if (!scope.isCurrent(owner)) return;
        DmApi.invalidateClearedAt(chatId);
        ChatMessageMemoryCache.clearChat(chatId);
      },
    );
    await proofs.finishChatHistoryHide(
      scope: scope,
      owner: owner,
      project: project,
      chatId: chatId,
      token: hideToken,
    );
  }

  @visibleForTesting
  static Future<void> hidePersonalChatWith(
      {required String chatId,
      required ProjectChatServerCache? cache,
      required Future<void> Function() remoteHide,
      required void Function() clearLocal}) async {
    final hold = cache == null ? null : await cache.beginHide(chatId);
    if (cache != null && (hold == null || !cache.isHoldCurrent(hold))) {
      throw StateError('Unable to secure cached chat before hiding');
    }
    final summariesHold = cache == null
        ? null
        : await cache.beginHide(ProjectChatServerCache.summaryChatKey);
    if (cache != null &&
        (summariesHold == null ||
            !cache.isHoldCurrent(hold!) ||
            !cache.isHoldCurrent(summariesHold))) {
      throw StateError('Unable to secure cached chat list before hiding');
    }
    // A failed/ambiguous RPC deliberately leaves both durable holds in place.
    await remoteHide();
    if (cache != null &&
        (!cache.isHoldCurrent(hold!) ||
            !cache.isHoldCurrent(summariesHold!) ||
            !await cache.finishHide(hold) ||
            !await cache.finishHide(summariesHold))) {
      throw StateError('Unable to finish cached chat hide');
    }
    clearLocal();
  }

  static Future<List<Map<String, dynamic>>> getMyArchivedChatSummaries() async {
    final res = await _sb.rpc('get_my_archived_chat_summaries');
    return (res as List? ?? const [])
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();
  }
}
