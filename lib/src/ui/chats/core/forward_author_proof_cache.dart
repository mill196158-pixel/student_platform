import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../../../core/auth_session_scope.dart';
import 'forward_payload.dart';

/// Bounded local evidence for names read from exact authorized originals.
/// The caller still needs a current read permit every time a name is shown.
class ForwardAuthorProofCache extends ChangeNotifier {
  ForwardAuthorProofCache({
    File? storageFile,
    DateTime Function()? now,
  })  : _storageFile = storageFile,
        _now = now ?? DateTime.now;

  static final instance = ForwardAuthorProofCache();
  static const _fileName = 'forward-author-source-proofs-v1.json';
  static const _maxEntries = 256;
  static const _maxPendingChats = 256;
  static const _freshness = Duration(hours: 12);
  final File? _storageFile;
  final DateTime Function() _now;
  final _entries = <String, (String? name, int expires, int durableExpires)>{};
  final _checks = <String, Set<Object>>{};
  final _pendingChats = <String>{};
  final _hideEpochs = <String, Object>{};
  File? _file;
  bool _unreadable = false;
  Future<void>? _loading;
  Future<void> _writes = Future.value();
  Timer? _expiry;

  static String? sourceKey({
    required AuthSessionScope scope,
    required AuthOperationScope owner,
    required String project,
    required String chatId,
    required String messageId,
    required String authorId,
  }) {
    if ([chatId, messageId, authorId]
        .any((id) => id.isEmpty || id.length > 256)) return null;
    final chat = _chatDigest(scope, owner, project, chatId);
    return chat == null ? null : '$chat.${_digest([messageId, authorId])}';
  }

  static String _digest(List<String> value) =>
      sha256.convert(utf8.encode(jsonEncode(value))).toString();

  static String? _chatDigest(AuthSessionScope scope, AuthOperationScope owner,
      String project, String chatId) {
    final origin = project.replaceFirst(RegExp(r'/+$'), '');
    final binding = scope.bindingFor(owner, '$origin/auth/v1');
    if (binding == null) return null;
    return _digest([binding.issuer, binding.userId, binding.sessionId, chatId]);
  }

  Future<void> initialize() => _loading ??= _load();

  Future<void> _load() async {
    if (kIsWeb) return;
    try {
      final file = _storageFile ??
          File('${(await getApplicationSupportDirectory()).path}/$_fileName');
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        _file = file;
        return;
      }
      if (type != FileSystemEntityType.file ||
          await file.length() > _maxEntries * 1024 + _maxPendingChats * 80) {
        throw const FormatException('Invalid forward author store');
      }
      final decoded = jsonDecode(await file.readAsString());
      final entries = decoded is Map ? decoded['entries'] : null;
      final pending = decoded is Map ? decoded['pending'] : null;
      if (entries is! Map ||
          entries.length > _maxEntries ||
          pending is! List ||
          pending.length > _maxPendingChats ||
          pending.any((key) =>
              key is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(key))) {
        throw const FormatException('Invalid forward author store');
      }
      _pendingChats.addAll(pending.cast<String>());
      for (final entry in entries.entries) {
        final key = entry.key;
        final value = entry.value;
        if (key is! String ||
            !RegExp(r'^[0-9a-f]{64}\.[0-9a-f]{64}$').hasMatch(key) ||
            value is! List ||
            value.length != 2 ||
            (value[0] != null && value[0] is! String) ||
            value[1] is! int) continue;
        final name = value[0] as String?;
        final expires = value[1] as int;
        if ((name == null && expires == 0) ||
            (name != null && _validName(name) && _isFresh(expires))) {
          _entries[key] = (name, expires, expires);
        }
      }
      _file = file;
      _scheduleExpiry();
    } catch (_) {
      // A damaged or unavailable store might contain an unknown denial.
      _unreadable = true;
    }
  }

  String? peek(String? key, {bool allowVolatile = false}) {
    if (isLookupBlocked(key)) return null;
    final entry = _entries[key];
    return entry != null && _isFresh(allowVolatile ? entry.$2 : entry.$3)
        ? entry.$1
        : null;
  }

  bool isLookupBlocked(String? key) =>
      key != null &&
      key.length > 64 &&
      _pendingChats.contains(key.substring(0, 64));

  bool isDenied(String? key) =>
      (key != null && _unreadable) ||
      isLookupBlocked(key) ||
      _entries[key]?.$2 == 0;

  bool _isFresh(int expires) {
    final remaining = expires - _now().millisecondsSinceEpoch;
    return remaining > 0 && remaining <= _freshness.inMilliseconds;
  }

  static bool _validName(String name) =>
      name.isNotEmpty &&
      name.length <= 128 &&
      !ForwardPayload.hasLegacyAuthorFallback(name);

  Object beginCheck(String key) {
    final token = Object();
    if (!isLookupBlocked(key)) (_checks[key] ??= {}).add(token);
    return token;
  }

  void endCheck(String key, Object token) {
    final checks = _checks[key];
    if (checks == null) return;
    checks.remove(token);
    if (checks.isEmpty) _checks.remove(key);
  }

  Future<void> remember(String key, String name, Object token) async {
    if (isLookupBlocked(key) || _checks[key]?.contains(token) != true) return;
    final value = name.trim();
    if (!_validName(value)) return;
    final previous = peek(key, allowVolatile: true);
    final durableExpiry = peek(key) == value ? _entries[key]!.$3 : 0;
    _entries.removeWhere((_, entry) => entry.$1 != null && !_isFresh(entry.$2));
    _entries.remove(key);
    final expires = _now().add(_freshness).millisecondsSinceEpoch;
    final entry = (value, expires, durableExpiry);
    _entries[key] = entry;
    _trim(key);
    _scheduleExpiry();
    if (previous != value) notifyListeners();
    if (await _persist() && identical(_entries[key], entry)) {
      _entries[key] = (value, expires, expires);
      if (!_isFresh(durableExpiry)) notifyListeners();
    }
  }

  Future<void> deny(String key, Object token) async {
    if (_checks[key]?.contains(token) != true) return;
    _checks.remove(key);
    if (_entries[key]?.$2 == 0) {
      await _persist();
      return;
    }
    _entries.remove(key);
    _entries[key] = (null, 0, 0);
    _trim(key);
    _scheduleExpiry();
    notifyListeners();
    await _persist();
  }

  /// Called only by the owner's explicit source-history hide/clear operation.
  Future<Object?> beginChatHistoryHide({
    required AuthSessionScope scope,
    required AuthOperationScope owner,
    required String project,
    required String chatId,
  }) async {
    await initialize();
    final chat = _chatDigest(scope, owner, project, chatId);
    if (_file == null ||
        chat == null ||
        (!_pendingChats.contains(chat) &&
            _pendingChats.length >= _maxPendingChats)) return null;
    final token = Object();
    _pendingChats.add(chat);
    _hideEpochs[chat] = token;
    final sources = {..._entries.keys, ..._checks.keys}
        .where((key) => key.startsWith('$chat.'));
    for (final key in sources) {
      _checks.remove(key);
      if (_entries[key]?.$2 == 0) continue;
      _entries.remove(key);
      _entries[key] = (null, 0, 0);
      _trim(key);
    }
    _scheduleExpiry();
    notifyListeners();
    return await _persist() &&
            scope.isCurrent(owner) &&
            identical(_hideEpochs[chat], token)
        ? token
        : null;
  }

  bool isChatHistoryHideCurrent({
    required AuthSessionScope scope,
    required AuthOperationScope owner,
    required String project,
    required String chatId,
    required Object token,
  }) {
    final chat = _chatDigest(scope, owner, project, chatId);
    return chat != null &&
        _pendingChats.contains(chat) &&
        identical(_hideEpochs[chat], token);
  }

  /// The caller has finished both confirmed SQLite hide holds.
  Future<void> finishChatHistoryHide({
    required AuthSessionScope scope,
    required AuthOperationScope owner,
    required String project,
    required String chatId,
    required Object token,
  }) async {
    final chat = _chatDigest(scope, owner, project, chatId);
    if (chat != null) await _persist(release: (chat, token));
  }

  void _trim(String retained) {
    if (_entries.length <= _maxEntries) return;
    for (final entry in _entries.entries) {
      if (entry.key != retained && entry.value.$1 != null) {
        _entries.remove(entry.key);
        return;
      }
    }
    _entries.remove(_entries.keys.first);
  }

  void _scheduleExpiry() {
    _expiry?.cancel();
    final deadlines = _entries.values
        .where((value) => value.$1 != null)
        .expand((value) => [value.$2, value.$3])
        .where(_isFresh);
    if (deadlines.isEmpty) return;
    final earliest =
        deadlines.reduce((first, second) => first < second ? first : second);
    _expiry = Timer(
        Duration(milliseconds: earliest - _now().millisecondsSinceEpoch), () {
      _entries
          .removeWhere((_, entry) => entry.$1 != null && !_isFresh(entry.$2));
      notifyListeners();
      _scheduleExpiry();
    });
  }

  @override
  void dispose() {
    _expiry?.cancel();
    super.dispose();
  }

  Future<bool> _persist({(String, Object)? release}) {
    final file = _file;
    if (file == null) return Future.value(false);
    final operation = _writes.then<bool>((_) async {
      final releasedChat = release?.$1;
      bool currentRelease() =>
          release != null &&
          _pendingChats.contains(release.$1) &&
          identical(_hideEpochs[release.$1], release.$2);
      if (release != null && !currentRelease()) return false;
      final raw = jsonEncode({
        'entries':
            _entries.map((key, value) => MapEntry(key, [value.$1, value.$2])),
        'pending': _pendingChats.where((chat) => chat != releasedChat).toList(),
      });
      final next = File('${file.path}.next');
      try {
        await next.writeAsString(raw, flush: true);
        await next.rename(file.path);
      } on FileSystemException {
        return false;
      }
      if (releasedChat != null && currentRelease()) {
        _pendingChats.remove(releasedChat);
        _hideEpochs.remove(releasedChat);
        notifyListeners();
      }
      return true;
    });
    _writes = operation.then<void>((_) {});
    return operation;
  }
}
