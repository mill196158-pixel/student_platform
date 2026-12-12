class PushPayload {
  const PushPayload({
    required this.version,
    required this.type,
    this.notificationId,
    this.chatId,
    this.peerId,
    this.teamId,
    this.assignmentId,
    this.lessonId,
    this.friendUserId,
    this.selectionId,
    this.collectionId,
    this.cardMessageId,
    this.messageId,
    this.raw = const {},
  });

  /// Server-issued push types the client knows how to route.
  static const knownTypes = {
    'dm_message',
    'team_message',
    'team_reply',
    'friend_request',
    'friend_accepted',
    'assignment',
    'schedule_change',
    'announcement',
    'material',
    'topic_selection_created',
    'topic_deadline_soon',
    'topic_reassigned',
    'topic_pick_changed',
    'collection_created',
    'collection_deadline_soon',
    'collection_contribution_private',
  };

  final int version;
  final String type;
  final String? notificationId;
  final String? chatId;
  final String? peerId;
  final String? teamId;
  final String? assignmentId;
  final String? lessonId;
  final String? friendUserId;
  final String? selectionId;
  final String? collectionId;
  final String? cardMessageId;
  final String? messageId;
  final Map<String, String> raw;

  bool get isKnownType => knownTypes.contains(type);

  /// Older deliveries did not carry a recipient. They still use the existing
  /// server-side ownership checks. A named recipient must match at tap time.
  bool isForUser(String? userId) =>
      userId != null &&
      userId.isNotEmpty &&
      (!raw.containsKey('recipient_id') || raw['recipient_id'] == userId);

  static PushPayload? tryParse(Map<String, dynamic>? data) {
    if (data == null || data.isEmpty) return null;

    final normalized = <String, String>{};
    for (final entry in data.entries) {
      final value = entry.value;
      if (value == null) continue;
      normalized[entry.key] = value.toString();
    }

    final type = (normalized['type'] ?? '').trim();
    if (type.isEmpty) return null;

    final version = int.tryParse(normalized['version'] ?? '1') ?? 1;

    return PushPayload(
      version: version,
      type: type,
      notificationId: _nonEmpty(normalized['notification_id']),
      chatId: _nonEmpty(normalized['chat_id']),
      peerId: _nonEmpty(normalized['peer_id']),
      teamId: _nonEmpty(normalized['team_id']),
      assignmentId: _nonEmpty(normalized['assignment_id']),
      lessonId: _nonEmpty(normalized['lesson_id']),
      friendUserId: _nonEmpty(normalized['friend_user_id']),
      selectionId: _nonEmpty(normalized['selection_id']),
      collectionId: _nonEmpty(normalized['collection_id']),
      cardMessageId: _nonEmpty(normalized['card_message_id']),
      messageId: _nonEmpty(normalized['message_id']),
      raw: normalized,
    );
  }

  String get dedupeKey {
    final id = notificationId;
    if (id != null && id.isNotEmpty) return 'n:$id';
    return 't:$type|c:${chatId ?? ''}|a:${assignmentId ?? ''}|l:${lessonId ?? ''}|f:${friendUserId ?? ''}|s:${selectionId ?? ''}|col:${collectionId ?? ''}';
  }

  /// Query-string payload for local notification taps (kept small for OS limits).
  String toLocalPayload() {
    final map = <String, String>{
      'version': '$version',
      'type': type,
      if (notificationId != null) 'notification_id': notificationId!,
      if (chatId != null) 'chat_id': chatId!,
      if (peerId != null) 'peer_id': peerId!,
      if (teamId != null) 'team_id': teamId!,
      if (assignmentId != null) 'assignment_id': assignmentId!,
      if (lessonId != null) 'lesson_id': lessonId!,
      if (friendUserId != null) 'friend_user_id': friendUserId!,
      if (selectionId != null) 'selection_id': selectionId!,
      if (collectionId != null) 'collection_id': collectionId!,
      if (cardMessageId != null) 'card_message_id': cardMessageId!,
      if (messageId != null) 'message_id': messageId!,
      if (raw['recipient_id'] != null) 'recipient_id': raw['recipient_id']!,
      if (raw['title'] != null) 'title': raw['title']!,
      if (raw['body'] != null) 'body': raw['body']!,
    };
    String encode() => map.entries
        .map((e) =>
            '${Uri.encodeComponent(e.key)}=${Uri.encodeComponent(e.value)}')
        .join('&');
    final encoded = encode();
    if (encoded.length <= 3500) return encoded;
    // Drop presentation only. An oversized preview must never turn a guarded
    // tap into an unaddressed one or lose its notification and message IDs.
    map.remove('title');
    map.remove('body');
    final route = encode();
    return route.length <= 3500 ? route : '';
  }

  static PushPayload? tryParseLocalPayload(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final trimmed = raw.trim();
    if (!trimmed.contains('=')) return null;
    final map = <String, dynamic>{};
    for (final part in trimmed.split('&')) {
      final idx = part.indexOf('=');
      if (idx <= 0) continue;
      try {
        final k = Uri.decodeComponent(part.substring(0, idx));
        final v = Uri.decodeComponent(part.substring(idx + 1));
        if (k == 'recipient_id' && map.containsKey(k)) return null;
        if (k.isNotEmpty) map[k] = v;
      } on ArgumentError {
        return null;
      } on FormatException {
        return null;
      }
    }
    return tryParse(map);
  }

  static String? _nonEmpty(String? value) {
    final v = value?.trim();
    if (v == null || v.isEmpty) return null;
    return v;
  }
}
