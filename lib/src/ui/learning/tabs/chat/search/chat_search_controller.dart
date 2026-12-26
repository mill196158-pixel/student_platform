import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:student_platform/src/ui/chats/core/forward_payload.dart';
import '../../../models/message.dart';
import '../message_receipt.dart';
import '../models/chat_card_envelope.dart';
import '../scroll_controller.dart';

class ChatSearchController extends ChangeNotifier {
  final TextEditingController field = TextEditingController();
  final ValueNotifier<int> total = ValueNotifier(0);
  final ValueNotifier<int> index = ValueNotifier(0);

  String currentTargetId = '';
  List<String> matches = [];
  String _lastQuery = '';
  bool _isActive = false;

  static bool matchesTime(Message message, String query) =>
      query.isNotEmpty && localMessageTime(message.at).contains(query);

  static final _spaces = RegExp(r'\s+');

  // Index what the recipient sees, never the source IDs or URLs in a
  // serialized forward. A one-line preview alone would drop later items.
  static String _displayText(Message message) {
    final marker = message.text.indexOf('__FG__:');
    if (marker < 0) return ChatCardPreview.forPreview(message);
    final forward = ForwardPayload.tryParse(message.text.substring(marker));
    if (forward == null) return ChatCardPreview.forPreview(message);
    return [
      ForwardPayload.displayText(forward.caption ?? ''),
      for (final item in forward.items) ...[
        item.authorName,
        ForwardPayload.displayText(item.text),
        for (final file in item.files) file.name,
      ],
    ].join(' ');
  }

  static bool matchesMessage(Message message, String query) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return false;
    if ((message.type == MessageType.assignmentDraft ||
            message.type == MessageType.assignmentPublished) &&
        (message.assignmentId ?? '').isEmpty) return false;
    final text = _displayText(message).toLowerCase();
    final author = message.authorName.toLowerCase();
    final login = message.authorLogin.toLowerCase();
    bool contains(String word) =>
        text.contains(word) ||
        author.contains(word) ||
        login.contains(word) ||
        (message.attachments
                ?.any((f) => f.fileName.toLowerCase().contains(word)) ??
            false);
    if (contains(q) || matchesTime(message, q)) return true;
    // Short tokens are significant in course codes and group numbers.
    final words = q.split(_spaces);
    return words.length > 1 && words.every(contains);
  }

  bool get isActive => _isActive;
  bool get isSearching => _isActive && field.text.trim().isNotEmpty;

  void setActive(bool active) {
    _isActive = active;
    if (active) {
      notifyListeners();
    } else {
      clear();
    }
  }

  // Bind once per chat. Only the last live search may move the history,
  // including when a user clears and retypes the same query in one frame.
  void bindScroll(
    ChatScrollController scroll, {
    required bool Function() active,
    required List<Message> Function() messages,
  }) {
    var revision = 0;
    var lastTarget = '';
    addListener(() {
      final id = isSearching ? currentTargetId : '';
      if (id == lastTarget) return;
      lastTarget = id;
      final request = ++revision;
      if (id.isEmpty) return;
      bool current() =>
          request == revision &&
          active() &&
          isSearching &&
          currentTargetId == id;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!current()) return;
        scroll.scrollToMessage(id,
            alignment: .5,
            orderedIds: messages().map((m) => m.id).toList(growable: false),
            isCurrent: current);
      });
    });
  }

  void recompute(List<Message> list, bool Function(Message, String) isMatch) {
    final q = field.text.trim().toLowerCase();
    final results = <int>[];
    if (q.isNotEmpty) {
      for (var i = 0; i < list.length; i++) {
        if (isMatch(list[i], q)) results.add(i);
      }
      results.sort((a, b) {
        final time = list[b].at.compareTo(list[a].at);
        return time != 0 ? time : b.compareTo(a);
      });
    }
    final ids = results.map((i) => list[i].id).toList();
    final sameQuery = _lastQuery == q;
    if (sameQuery && listEquals(matches, ids)) return;

    // Anchor the result by message, since new matches can arrive ahead of it.
    final kept = sameQuery ? ids.indexOf(currentTargetId) : -1;
    final position = kept >= 0
        ? kept + 1
        : sameQuery
            ? index.value
            : 1;
    _lastQuery = q;
    matches = ids;
    final selected = ids.isEmpty ? 0 : position.clamp(1, ids.length);
    currentTargetId = selected == 0 ? '' : ids[selected - 1];
    index.value = selected;
    total.value = ids.length;
    notifyListeners();
  }

  void next() {
    if (matches.isEmpty) return;
    index.value = (index.value % matches.length) + 1;
    currentTargetId = matches[index.value - 1];
    notifyListeners();
  }

  void prev() {
    if (matches.isEmpty) return;
    index.value = (index.value - 2 + matches.length) % matches.length + 1;
    currentTargetId = matches[index.value - 1];
    notifyListeners();
  }

  void clear() {
    _lastQuery = '';
    matches.clear();
    total.value = 0;
    index.value = 0;
    currentTargetId = '';
    field.clear();
    notifyListeners();
  }

  @override
  void dispose() {
    field.dispose();
    total.dispose();
    index.dispose();
    super.dispose();
  }
}
