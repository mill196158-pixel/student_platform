typedef _ChatRoute = ({
  String chatId,
  String? teamId,
  bool Function() isCurrentRoute,
});

/// Chat tabs can stay mounted behind Files, a profile or another chat.
/// Suppress foreground pushes only for the conversation currently visible.
class ActiveChatTracker {
  ActiveChatTracker._();
  static final ActiveChatTracker instance = ActiveChatTracker._();

  final _routes = <Object, _ChatRoute>{};
  int _messageListDepth = 0;

  _ChatRoute? get _visible =>
      _routes.values.where((route) => route.isCurrentRoute()).lastOrNull;

  String? get chatId => _visible?.chatId;
  bool get isViewingMessages => _routes.isNotEmpty || _messageListDepth > 0;

  void enterMessageList() {
    _messageListDepth += 1;
  }

  void leaveMessageList() {
    if (_messageListDepth > 0) _messageListDepth -= 1;
  }

  /// Each screen owns its registration, even when two routes open the same ID.
  void Function() enter(
    String chatId, {
    String? teamId,
    required bool Function() isCurrentRoute,
  }) {
    final id = chatId.trim();
    if (id.isEmpty) return () {};
    final token = Object();
    _routes[token] = (chatId: id, teamId: teamId, isCurrentRoute: isCurrentRoute);
    return () => _routes.remove(token);
  }

  bool isCurrentTeamChat(String? teamId, String? chatId) {
    final route = _visible;
    return route != null &&
        route.teamId != null &&
        (teamId == null || teamId == route.teamId) &&
        (chatId == null || chatId == route.chatId) &&
        (teamId != null || chatId != null);
  }

  bool isActive(String? chatId) {
    final id = chatId?.trim();
    if (id == null || id.isEmpty) return false;
    return _visible?.chatId == id;
  }
}
