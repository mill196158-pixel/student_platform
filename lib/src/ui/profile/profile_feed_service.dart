import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:student_platform/src/config/supabase_config.dart';
import 'package:student_ui/student_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class ProfileFeedLoadResult {
  const ProfileFeedLoadResult({
    this.cards = const [],
    this.isDemoFallback = false,
    this.rpcUnavailable = false,
    this.intentionallyEmpty = false,
    this.loadError = false,
  });

  final List<ManagedProfileFeedCard> cards;
  final bool isDemoFallback;
  final bool rpcUnavailable;
  final bool intentionallyEmpty;
  final bool loadError;

  /// Successful empty response only — never hide on hard error.
  bool get hideFeed => intentionallyEmpty && !isDemoFallback && !loadError;

  bool get showLoadError => loadError && cards.isEmpty && !isDemoFallback;

  List<ManagedProfileFeedCard> get displayCards {
    if (hideFeed || showLoadError) return const [];
    if (isDemoFallback || cards.isEmpty) {
      return [
        for (var i = 0; i < ProfileFeedPayload.demoFeed.length; i++)
          ManagedProfileFeedCard(
            id: 'demo-profile-feed-$i',
            origin: ContentOrigin.demo,
            sortOrder: i,
            priority: 0,
            payload: ProfileFeedPayload.demoFeed[i],
            showDemoBadge: true,
          ),
      ];
    }
    return cards;
  }
}

abstract class ProfileFeedRpcClient {
  Future<dynamic> rpc(String function, {Map<String, dynamic>? params});
}

class SupabaseProfileFeedRpcClient implements ProfileFeedRpcClient {
  SupabaseProfileFeedRpcClient([SupabaseClient? client])
    : _client = client ?? Supabase.instance.client;

  final SupabaseClient _client;

  @override
  Future<dynamic> rpc(String function, {Map<String, dynamic>? params}) {
    return _client.rpc(function, params: params);
  }
}

class ProfileFeedService {
  ProfileFeedService({
    ProfileFeedRpcClient? rpcClient,
    Future<SharedPreferences> Function()? prefs,
    String? Function()? currentUserId,
  }) : _rpc = rpcClient ?? SupabaseProfileFeedRpcClient(),
       _prefs = prefs ?? SharedPreferences.getInstance,
       _currentUserId =
           currentUserId ??
           (() => Supabase.instance.client.auth.currentUser?.id);

  final ProfileFeedRpcClient _rpc;
  final Future<SharedPreferences> Function() _prefs;
  final String? Function() _currentUserId;

  static const String keyPrefix = 'profile_feed_placement_v1';

  String get _owner => (_currentUserId() ?? '').trim();

  static bool isAccessDenied(Object error) =>
      error is PostgrestException &&
      const {
        '401',
        '403',
        '42501',
        '28000',
        'PGRST301',
        'PGRST303',
      }.contains(error.code);

  Future<ProfileFeedLoadResult> loadCached({bool Function()? isCurrent}) async {
    final owner = _owner;
    const missing = ProfileFeedLoadResult(isDemoFallback: true);
    if (owner.isEmpty || isCurrent?.call() == false) return missing;
    try {
      final prefs = await _prefs();
      if (_owner != owner || isCurrent?.call() == false) return missing;
      final raw = prefs.getString('${keyPrefix}__$owner');
      if (raw == null || raw.isEmpty) return missing;
      final decoded = jsonDecode(raw);
      // Earlier writers selected the key after awaiting the RPC, so legacy
      // arrays cannot prove which account received their rows.
      if (decoded is! Map ||
          decoded['owner'] != owner ||
          decoded['project'] != SupabaseConfig.url ||
          decoded['rows'] is! List)
        return missing;
      final cards = <ManagedProfileFeedCard>[];
      for (final row in (decoded['rows'] as List).whereType<Map>()) {
        final card = _parseVisibleCard(Map<String, dynamic>.from(row));
        if (card != null) cards.add(card);
      }
      if (cards.isEmpty) return missing;
      return ProfileFeedLoadResult(cards: cards);
    } catch (e) {
      debugPrint('[profile] feed cache read failed: $e');
      return missing;
    }
  }

  Future<ProfileFeedLoadResult> load({
    bool writeCache = true,
    bool Function()? isCurrent,
  }) async {
    final owner = _owner;
    bool current() =>
        owner.isNotEmpty && _owner == owner && isCurrent?.call() != false;
    const empty = ProfileFeedLoadResult(intentionallyEmpty: true);
    if (!current()) return empty;
    try {
      final response = await _rpc.rpc(
        'get_my_content_for_placement',
        params: {'p_placement': 'profile_feed'},
      );
      if (!current()) return empty;
      final rows = _asList(response);
      if (rows.isEmpty) {
        if (writeCache) await _store(owner, const [], current);
        return empty;
      }
      final matchedRows = <Map<String, dynamic>>[];
      final cards = <ManagedProfileFeedCard>[];
      var parsed = false;
      for (final row in rows) {
        final card = ManagedProfileFeedCard.tryParse(row);
        if (card == null) continue;
        parsed = true;
        if (!_visibleNow(card, row)) continue;
        cards.add(card);
        matchedRows.add(row);
      }
      if (!parsed) throw const FormatException('Invalid profile feed cards');
      if (writeCache) await _store(owner, matchedRows, current);
      return cards.isEmpty ? empty : ProfileFeedLoadResult(cards: cards);
    } on PostgrestException catch (error) {
      if (isAccessDenied(error)) {
        if (writeCache) await _store(owner, const [], current);
        rethrow;
      }
      if (_isMissingRpc(error)) {
        return const ProfileFeedLoadResult(
          isDemoFallback: true,
          rpcUnavailable: true,
        );
      }
      rethrow;
    } catch (error) {
      if (_isMissingRpcMessage(error.toString())) {
        return const ProfileFeedLoadResult(
          isDemoFallback: true,
          rpcUnavailable: true,
        );
      }
      rethrow;
    }
  }

  Future<void> recordEvent(String contentItemId, String eventType) async {
    try {
      await _rpc.rpc(
        'record_content_event',
        params: {'p_id': contentItemId, 'p_event': eventType},
      );
    } catch (error) {
      debugPrint('[profile] feed event $eventType failed: $error');
    }
  }

  Future<void> clearAll() async {
    try {
      final prefs = await _prefs();
      for (final key in prefs.getKeys().where((k) => k.startsWith(keyPrefix))) {
        await prefs.remove(key);
      }
    } catch (_) {}
  }

  Future<void> _store(
    String owner,
    List<Map<String, dynamic>> rows,
    bool Function() current,
  ) async {
    try {
      final prefs = await _prefs();
      if (!current()) return;
      final key = '${keyPrefix}__$owner';
      if (rows.isEmpty) {
        await prefs.remove(key);
      } else {
        await prefs.setString(
          key,
          jsonEncode({
            'owner': owner,
            'project': SupabaseConfig.url,
            'rows': rows,
          }),
        );
      }
    } catch (e) {
      debugPrint('[profile] feed cache write failed: $e');
    }
  }

  static ManagedProfileFeedCard? _parseVisibleCard(Map<String, dynamic> row) {
    final card = ManagedProfileFeedCard.tryParse(row);
    return card != null && _visibleNow(card, row) ? card : null;
  }

  static bool _visibleNow(ManagedProfileFeedCard card, Map<String, dynamic> row) {
    final startsAt = DateTime.tryParse('${row['starts_at'] ?? ''}');
    final now = DateTime.now();
    return !(startsAt?.isAfter(now) ?? false) &&
        (card.endsAt?.isAfter(now) ?? true);
  }

  bool _isMissingRpc(PostgrestException error) {
    final code = (error.code ?? '').toUpperCase();
    if (code == 'PGRST202' || code == '42883') return true;
    return _isMissingRpcMessage(error.message);
  }

  bool _isMissingRpcMessage(String raw) {
    final message = raw.toLowerCase();
    final namesFunction = message.contains('get_my_content_for_placement');
    final missingPhrase =
        message.contains('could not find the function') ||
        message.contains('does not exist') ||
        message.contains('undefined_function') ||
        message.contains('undefined function');
    return missingPhrase && namesFunction;
  }

  List<Map<String, dynamic>> _asList(dynamic data) {
    final value = data is String ? jsonDecode(data) : data;
    if (value is! List || value.isNotEmpty && value.whereType<Map>().isEmpty) {
      throw const FormatException('Invalid profile feed response');
    }
    return value.whereType<Map>().map(Map<String, dynamic>.from).toList();
  }
}
