import '../../core/online_side_effect_barrier.dart';
import 'active_chat_tracker.dart';
import 'push_payload.dart';

/// A delayed system tap can return to a conversation that is already on top.
/// No new route means there is no new chat-load event to acknowledge the tap.
/// Only the tapped server record may be read, never the conversation cursor.
Future<bool> consumeVisibleChatTap({
  required PushPayload payload,
  required Map<String, dynamic> row,
  required String owner,
  required bool Function() isCurrent,
  required Future<void> Function(String) markRead,
}) async {
  final chat = payload.chatId;
  final id = payload.notificationId;
  if (chat == null || chat.isEmpty || id == null || id.isEmpty) return false;
  final active = ActiveChatTracker.instance;
  final visible = switch (payload.type) {
    'team_message' || 'team_reply' =>
      active.isCurrentTeamChat(payload.teamId, chat),
    'dm_message' => payload.teamId == null &&
        active.isActive(chat) &&
        !active.isCurrentTeamChat(null, chat),
    _ => false,
  };
  if (!visible) return false;

  // Never stack another copy of the visible route, even if the receipt
  // is stale, inconsistent or failed. The inbox can retry on a later read.
  final data = row['data'];
  if (!payload.isForUser(owner) ||
      row['id'] != id ||
      row['recipient_id'] != owner ||
      row['deleted_at'] != null ||
      row['read_at'] != null ||
      row['event_type'] != payload.type ||
      data is! Map ||
      data['chat_id'] != chat ||
      data['team_id'] != payload.teamId ||
      (payload.peerId != null && data['peer_id'] != payload.peerId) ||
      (payload.messageId != null && data['message_id'] != payload.messageId) ||
      !isCurrent()) {
    return true;
  }
  try {
    await markRead(id);
  } catch (_) {
    // The server remains authoritative. Do not clear anything on failure.
  }
  return true;
}

/// Tracks owner verification and navigation as one online operation.
Future<void> openVerifiedPush(
    {required OnlineSideEffectBarrier barrier,
    required bool Function() isCurrent,
    required Future<bool> Function() verify,
    required Future<void> Function() open}) async {
  bool allowed() {
    try {
      return barrier.isOpen && isCurrent();
    } catch (_) {
      return false;
    }
  }

  if (!allowed()) return;
  await barrier.run(() async {
    if (!allowed() || !await verify() || !allowed()) return;
    await open();
  });
}
