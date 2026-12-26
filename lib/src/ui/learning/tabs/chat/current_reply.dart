import 'package:student_platform/src/ui/learning/models/message.dart';

/// A draft can outlive an edit to the quoted message. Keep its own snapshot
/// until the history contains a newer revision of that exact message.
Message? currentChatReply(Message? saved, Iterable<Message> history) {
  if (saved == null || saved.isLocal) return saved;
  for (final row in history) {
    if (row.id != saved.id ||
        row.chatId != saved.chatId ||
        row.authorId != saved.authorId ||
        row.isLocal) {
      continue;
    }
    final edited = row.editedAt;
    if (edited != null &&
        (saved.editedAt == null || edited.isAfter(saved.editedAt!))) {
      return row;
    }
  }
  return saved;
}
