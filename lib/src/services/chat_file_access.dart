import 'dart:async';
import 'dart:isolate';
import '../ui/learning/widgets/qa_reentry_timing.dart';
import 'qa_receipt_probe.dart';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';
import 'dart:math';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'dart:convert';
import 'package:path_provider/path_provider.dart';
import 'package:flutter/foundation.dart';
import 'inflight_only.dart';
import '../core/offline_auth_error_receipt.dart';
import '../core/media_cache_protection.dart';
import '../core/pinned_media_store.dart';
import '../core/support_storage_space.dart';
import '../core/pinned_access_fence.dart';
import '../core/pinned_media_availability.dart';
import '../core/pinned_media_switch.dart';

/// A captured private-file operation no longer belongs to the current session.
class ChatFileSessionChanged extends StateError {
  ChatFileSessionChanged() : super('Сессия изменилась.');
}

/// Resolves only the application's private object namespace. Signed URLs are
/// ephemeral and never become message metadata or persistent cache keys.
class ChatFileAccess {
  // This compile-time gate applies independently to every Dart engine in an
  // enabled build. An engine that has not installed its durable guard must
  // not send access checks that could later revoke an archived object.
  static bool get _pinnedRuntime => pinnedMediaRuntimeEnabled();
  static bool get _accessFenceRequired => _pinnedRuntime || sourceDocumentFenceEnabled();
  /// Optional until the protected media protocol is initialized. Eviction
  /// must never be enabled while any reader can operate without this store.
  static MediaCacheProtection? _mediaProtection;
  static int mediaProtectionEpoch = 0;
  static MediaCacheProtection? get mediaProtection => _mediaProtection;
  static set mediaProtection(MediaCacheProtection? value) {
    if (value != null && !identical(value, _mediaProtection) && _liveChecks.isNotEmpty) {
      throw StateError('Cannot enable media protection while checks are in flight');
    }
    if (identical(_mediaProtection, value)) return;
    _mediaProtection = value;
    if (value != null) PinnedMediaAvailability.ready();
    mediaProtectionEpoch++;
    accessChanges.value++;
  }
  static final Map<(String, String, String, int, String), Future<void>> _pinning = {};

  static Future<T> _withLegacyMutation<T>(Future<T> Function() action,
      {String? uid, String? key}) async {
    if (!_pinnedRuntime) return action();
    final protection = mediaProtection;
    if (protection == null || !_mediaProjectCurrent(protection)) {
      throw const MediaProtectionUnavailable();
    }
    final fence = PinnedAccessFence(protection.db, databaseToken: protection.databaseToken);
    final pending = uid != null && key != null ? await fence.begin(protection.project, uid, key) : null;
    try {
    final result = await protection.db.transaction((txn) async {
      if (!identical(mediaProtection, protection) || !_mediaProjectCurrent(protection)) {
        throw ChatFileSessionChanged();
      }
      if (uid != null && key != null) await fence.markChanged(txn, protection.project, uid, key);
      return action();
    });
    if (pending != null) await fence.finish(pending, allowed: null);
    return result;
    } catch (_) {
      if (pending != null) {
        try { await fence.failMutation(pending); }
        catch (_) { unawaited(_retryFailedMutation(fence, pending, protection)); }
      }
      rethrow;
    }
  }

  static Future<void> _retryFailedMutation(PinnedAccessFence fence, String token,
      MediaCacheProtection protection) async {
    while (protection.db.isOpen) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      try { await fence.failMutation(token); return; } catch (_) {}
    }
  }

  @visibleForTesting
  static Future<T> debugWithLegacyMutation<T>(Future<T> Function() action,
      {String? uid, String? key}) => _withLegacyMutation(action, uid: uid, key: key);

  static bool _mediaProjectCurrent(MediaCacheProtection protection) {
    try {
      final project = Uri.parse(protection.project).toString().replaceFirst(RegExp(r'/+$'), '');
      final rest = Uri.parse(Supabase.instance.client.rest.url).toString().replaceFirst(RegExp(r'/+$'), '');
      return project.isNotEmpty && rest == '$project/rest/v1';
    } catch (_) { return false; }
  }

  static bool _mediaOwnerCurrent(MediaCacheProtection protection) {
    try {
      final uid = userId;
      return uid != null && _mediaProjectCurrent(protection) && protection.currentOwner() == uid;
    } catch (_) { return false; }
  }

  static Future<Uint8List?> _readPinnedCopy(String url, String uid, String sid,
      String key, bool Function() current, {int? maxBytes, bool checkMarkers = true}) async {
    final protection = mediaProtection;
    if (!_pinnedRuntime || protection == null || !current()) return null;
    bool allowed() => identical(mediaProtection, protection) && _mediaOwnerCurrent(protection) && current() &&
        !isAccessRevoked(url) && !_unsupportedProtocol.contains('$uid:$key');
    try {
      final legacy = await _cachedFile(url, uid);
      if (legacy == null || !allowed() || (checkMarkers && (await _hasDenyMarker(legacy) ||
          await FileSystemEntity.type(_pendingFile(legacy).path, followLinks: false) != FileSystemEntityType.notFound)) || !allowed()) return null;
      if (checkMarkers && (!await PinnedAccessFence(protection.db).canRead(protection.project, uid, key) || !allowed())) return null;
      final support = await getApplicationSupportDirectory();
      if (!allowed()) return null;
      final archive = PinnedMediaStore(db: protection.db, supportRoot: support,
        legacy: protection, project: protection.project, uid: uid, sessionId: sid,
        permit: allowed, freeBytes: SupportStorageSpace.availableBytes,
        verifyLegacyProvenance: (_, __, ___, ____, _____) async => false);
      final bytes = await archive.readPinned(key);
      if (!allowed() || bytes == null || (maxBytes != null && bytes.length > maxBytes) ||
          (checkMarkers && (!await PinnedAccessFence(protection.db).canRead(protection.project, uid, key,
              checksum: crypto.sha256.convert(bytes).toString()) || await _hasDenyMarker(legacy) ||
          await FileSystemEntity.type(_pendingFile(legacy).path, followLinks: false) != FileSystemEntityType.notFound)) || !allowed()) return null;
      return bytes;
    } catch (_) { return null; }
  }

  // Runs after returning the cached bytes. A server response for this exact
  // object must match the cached bytes before the private durable copy is made.
  static void _pinCachedInBackground(String url, String uid, String sid,
      String key, int epoch, bool Function() current, Uint8List localBytes,
      {bool freshlyDownloaded = false}) {
    final protection = mediaProtection;
    if (!_pinnedRuntime || protection == null || !current() || localBytes.isEmpty ||
        localBytes.length > 8 * 1024 * 1024) return;
    final id = (protection.project, uid, sid, epoch, key);
    if (_pinning.containsKey(id) || _pinning.length >= 2) return;
    late final Future<void> job;
    job = () async {
      bool allowed() => identical(mediaProtection, protection) && _mediaOwnerCurrent(protection) && current() &&
          _sessionId(Supabase.instance.client.auth.currentSession) == sid &&
          !isAccessRevoked(url) && !_unsupportedProtocol.contains('$uid:$key');
      http.Client? client;
      String? fenceToken;
      final fence = PinnedAccessFence(protection.db, databaseToken: protection.databaseToken);
      try {
        if (!allowed()) return;
        // Only compare bytes here; unlike a viewer, this does not expose the
        // copy while an access revalidation marker is pending.
        final pinned = await _readPinnedCopy(url, uid, sid, key, allowed, checkMarkers: false);
        if (!allowed()) return;
        if (pinned != null && crypto.sha256.convert(pinned) == crypto.sha256.convert(localBytes) &&
            await fence.isContentClean(protection.project, uid, key) && allowed()) return;
        final resolved = freshlyDownloaded ? null : await resolve(url);
        if (!allowed()) return;
        fenceToken = await fence.begin(protection.project, uid, key);
        if (!allowed()) return;
        var digest = crypto.sha256.convert(localBytes).toString();
        if (!freshlyDownloaded) {
          client = debugHttpClientFactory?.call() ?? http.Client();
          final response = await client.send(http.Request('GET', Uri.parse(resolved!)))
              .timeout(const Duration(seconds: 30));
          if (!allowed() || response.statusCode != 200) return;
          final fresh = BytesBuilder(copy: false);
          await for (final chunk in response.stream.timeout(const Duration(seconds: 30))) {
            if (!allowed() || fresh.length + chunk.length > 8 * 1024 * 1024) return;
            fresh.add(chunk);
          }
          if (!allowed() || fresh.length == 0) return;
          digest = crypto.sha256.convert(fresh.takeBytes()).toString();
        }
        final support = await getApplicationSupportDirectory();
        if (!allowed()) return;
        final archive = PinnedMediaStore(db: protection.db, supportRoot: support,
          legacy: protection, project: protection.project, uid: uid,
          sessionId: sid, permit: allowed, freeBytes: SupportStorageSpace.availableBytes,
          verifyLegacyProvenance: (source, project, owner, session, object) async {
            if (!allowed() || owner != uid || session != sid || object != key) return false;
            final actual = await crypto.sha256.bind(source.openRead()).first;
            return allowed() && actual.toString() == digest;
          });
        // Existing legacy file writers use this owner queue too. Keep the
        // source stable until the version pointer is published.
        final saved = await _withOwnerFiles(uid, () async =>
            allowed() && await archive.pinFromLegacy(key));
        if (saved && allowed()) {
          await fence.finish(fenceToken, allowed: true);
          fenceToken = null;
        }
      } catch (_) {
        // Offline reads never wait for, or depend on, background migration.
      } finally {
        if (fenceToken != null) {
          try { await fence.finish(fenceToken, allowed: null); } catch (_) {}
        }
        client?.close();
        if (identical(_pinning[id], job)) _pinning.remove(id);
      }
    }();
    _pinning[id] = job;
  }


  static Future<T> _withMediaRead<T>(String uid, String key,
      bool Function() current, Future<T> Function() read) async {
    final protection = mediaProtection;
    if (protection == null) return read();
    if (protection.hasOwnerReadWindow(uid, current)) {
      return protection.readInOwnerWindow(uid, current, read);
    }
    String? lease;
    try {
      if (await protection.registerPinned(uid, key, current)) {
        lease = await protection.acquireRead(uid, key, current);
      }
    } catch (_) {
      // Auto-eviction remains disabled until failed registrations can be
      // fenced across every engine. Existing offline reads must still work.
    }
    try {
      return await read();
    } finally {
      if (lease != null) {
        try { await protection.releaseRead(uid, key, lease); } catch (_) {}
      }
    }
  }

  static Future<Uint8List> _readFileWithMediaLease(File file, String? uid,
      String? key, bool Function() current) {
    if (uid == null || key == null) return file.readAsBytes();
    return _withMediaRead(uid, key, current, file.readAsBytes);
  }
  static const storageHost = 'studentsplatform.storage.yandexcloud.net';
  static int generation = 0;
  static bool _logoutFenced = false;
  static bool _logoutFenceInProgress = false;
  static Object? _logoutFenceOwner;
  static final _resolving = InflightOnly<
      (String, String, int, String, SupabaseClient, int), String>();
  static final _contactChecks = InflightOnly<(SupabaseClient, int), bool>();
  static (SupabaseClient, Future<bool> Function())? _contact;

  /// The probe can delay dispatch while offline. It never authorizes a file.
  static void bindServerContact(SupabaseClient client, Future<bool> Function() probe) {
    _contactChecks.clear();
    _contact = (client, probe);
  }
  static final _leaseClock = Stopwatch()..start();
  static final _leases = LinkedHashMap<
      (String, String, int, String, SupabaseClient), (String, int)>();
  static final _revisions =
      <(String, String, int, String, SupabaseClient), int>{};
  static SupabaseClient? _observedClient;
  static StreamSubscription<AuthState>? _authSubscription;
  static (String?, String?)? _observedIdentity;
  static bool _acceptedAuthReceipt = false;
  static bool _receiptListenerAttached = false;

  static void _fenceAuthError() {
    _acceptedAuthReceipt = false;
    _logoutFenced = true;
    generation++;
    _resolving.clear();
    _leases.clear();
    _revisions.clear();
    _pendingTickets.clear();
    _decodedImageTickets.clear();
    accessChanges.value++;
  }

  static void _receiptChanged() {
    if (_acceptedAuthReceipt) _fenceAuthError();
  }

  static void _observeAuth(SupabaseClient client) {
    if (identical(_observedClient, client)) return;
    final old = _authSubscription;
    if (old != null) unawaited(old.cancel());
    _observedClient = client;
    final session = client.auth.currentSession;
    _observedIdentity = (session?.user.id, _sessionId(session));
    _authSubscription = client.auth.onAuthStateChange.listen((event) {
      if (!identical(_observedClient, client)) return;
      final identity = (event.session?.user.id, _sessionId(event.session));
      final newSignIn = !_logoutFenceInProgress &&
          _logoutFenced &&
          event.event == AuthChangeEvent.signedIn &&
          identity.$1 != null;
      if (identity != _observedIdentity || newSignIn) {
        _observedIdentity = identity;
        if (!_logoutFenceInProgress &&
            event.event == AuthChangeEvent.signedIn &&
            identity.$1 != null) {
          _logoutFenced = false;
        }
        generation++;
        _resolving.clear();
        _leases.clear();
        _revisions.clear();
        _noOffline.clear();
        _pendingTickets.clear();
        _decodedImageTickets.clear();
        _unsupportedProtocol.clear();
        accessChanges.value++;
      }
    }, onError: (Object error, StackTrace stack) {
      if (!identical(_observedClient, client)) return;
      // The SDK wraps security and transport failures alike. A stream error
      // alone cannot establish an offline permit, even if it is retryable.
      // Preserve the original stream-listener semantics outside the explicit
      // QA admission path: without an onError, Dart reports to this zone.
      if (!OfflineAuthErrorReceipt.instance.strict) {
        Zone.current.handleUncaughtError(error, stack);
        return;
      }
      if (OfflineAuthErrorReceipt.instance.accepts(error)) {
        if (!_receiptListenerAttached) {
          OfflineAuthErrorReceipt.instance.addListener(_receiptChanged);
          _receiptListenerAttached = true;
        }
        _acceptedAuthReceipt = true;
      } else {
        _fenceAuthError();
      }
    });
  }

  static String? get currentSessionBinding {
    try {
      final client = Supabase.instance.client;
      _observeAuth(client);
      return _sessionId(client.auth.currentSession);
    } catch (_) {
      return null;
    }
  }

  /// Notifies mounted attachment viewers when a previously shown file is
  /// explicitly denied, so they can remove decoded pixels immediately.
  static final ValueNotifier<int> accessChanges = ValueNotifier<int>(0);
  static bool isAccessRevoked(String url) {
    final uid = userId, key = keyFor(url);
    return key != null &&
        (_logoutFenced || uid == null || _noOffline.contains('$uid:$key'));
  }

  /// Invalidates active and new private-file operations without deleting data.
  /// The fence remains if durable logout cannot finish.
  static Object fenceForLogout() {
    // Bind the auth listener before the first await of the logout barrier.
    currentSessionBinding;
    _logoutFenced = true;
    _logoutFenceInProgress = true;
    final owner = Object();
    _logoutFenceOwner = owner;
    generation++;
    _resolving.clear();
    _leases.clear();
    _revisions.clear();
    _pendingTickets.clear();
    _decodedImageTickets.clear();
    accessChanges.value++;
    return owner;
  }

  /// Called only after sign-out is confirmed and no old session remains.
  static void completeLogoutFence(Object owner) {
    if (identical(_logoutFenceOwner, owner) && userId == null) {
      _logoutFenceInProgress = false;
      _logoutFenceOwner = null;
    }
  }

  /// The caller must capture both values when opening a viewer. A later logout
  /// or account switch must not keep showing that viewer's earlier pixels.
  static bool isViewerCurrent(String url,
      {required String? user,
      required int epoch,
      required String? sessionBinding}) {
    if (keyFor(url) == null) return true;
    return user != null &&
        user == userId &&
        epoch == generation &&
        sessionBinding != null &&
        sessionBinding == currentSessionBinding &&
        !isAccessRevoked(url);
  }

  static final Map<String, Future<void>> _ownerFileQueues = {};
  static int _temporaryFileSequence = 0;

  // Experimental same-isolate file-content fence; it is not an IPC lock.
  static const bool _qaContentEpochEnabled = bool.fromEnvironment('QA_LOCAL_IMAGE_PREWARM');
  static final Map<String, int> _qaContentEpochs = {};
  static final Map<String, int> _qaAccessEpochs = {};
  static final Set<String> _qaContentMutations = {};
  static String? _qaContentId(String url, String? uid) {
    final key = keyFor(url);
    return uid == null || key == null ? null : '$uid:$key';
  }
  static int qaContentEpoch(String url, String? uid) =>
      _qaContentEpochs[_qaContentId(url, uid)] ?? 0;
  static int qaAccessEpoch(String url, String? uid) =>
      _qaAccessEpochs[_qaContentId(url, uid)] ?? 0;
  static void _qaBumpAccessEpoch(String url, String uid) {
    if (!_qaContentEpochEnabled) return;
    final id = _qaContentId(url, uid);
    if (id != null) _qaAccessEpochs[id] = (_qaAccessEpochs[id] ?? 0) + 1;
  }
  static bool qaContentStable(String url, String? uid, int epoch) {
    final id = _qaContentId(url, uid);
    return id != null && !_qaContentMutations.contains(id) &&
        qaContentEpoch(url, uid) == epoch;
  }
  static void _qaBeginContentMutation(String url, String uid) {
    if (!_qaContentEpochEnabled) return;
    final id = _qaContentId(url, uid);
    if (id == null) return;
    _qaContentEpochs[id] = (_qaContentEpochs[id] ?? 0) + 1;
    _qaContentMutations.add(id);
    accessChanges.value++;
  }
  static void _qaEndContentMutation(String url, String uid) {
    if (!_qaContentEpochEnabled) return;
    final id = _qaContentId(url, uid);
    if (id == null) return;
    _qaContentEpochs[id] = (_qaContentEpochs[id] ?? 0) + 1;
    _qaContentMutations.remove(id);
    accessChanges.value++;
  }

  /// Serializes filesystem writes, revoke and logout for one local owner.
  /// A newer session for the same account is queued behind the old logout.
  static Future<T> _withOwnerFiles<T>(String uid, Future<T> Function() run) {
    final before = _ownerFileQueues[uid] ?? Future<void>.value();
    final result = before.then<T>((_) => run());
    final barrier =
        result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    _ownerFileQueues[uid] = barrier;
    unawaited(barrier.then((_) {
      if (identical(_ownerFileQueues[uid], barrier))
        _ownerFileQueues.remove(uid);
    }));
    return result;
  }

  /// Exports confirmed source bytes under the same owner queue as logout.
  /// Callers must revalidate the source-fence immediately before dispatch.
  static Future<File?> exportVerifiedSource({required String url,
      required String fileName, required Uint8List bytes,
      required Future<bool> Function() stillVerified}) async {
    final uid = userId, sid = currentSessionBinding, epoch = generation;
    if (uid == null || sid == null || bytes.isEmpty || bytes.length > 8 * 1024 * 1024 ||
        !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(uid)) return null;
    bool current() => isViewerCurrent(url, user: uid, epoch: epoch, sessionBinding: sid);
    return _withOwnerFiles(uid, () async {
      File? temp;
      try {
        if (!current() || !await stillVerified() || !current()) return null;
        final root = await getApplicationCacheDirectory();
        final parent = Directory('${root.path}/authorized_chat_files/$uid');
        await parent.create(recursive: true);
        for (final dir in [root, Directory('${root.path}/authorized_chat_files'), parent]) {
          if (await FileSystemEntity.type(dir.path, followLinks: false) != FileSystemEntityType.directory) return null;
        }
        final extension = RegExp(r'\.([A-Za-z0-9]{1,12})$').firstMatch(fileName)?.group(1)?.toLowerCase();
        final digest = crypto.sha256.convert(bytes).toString();
        final id = crypto.sha256.convert(utf8.encode(jsonEncode([uid, sid, url, digest]))).toString();
        final target = File('${parent.path}/source_$id${extension == null ? '' : '.$extension'}');
        final existing = await FileSystemEntity.type(target.path, followLinks: false);
        if (existing != FileSystemEntityType.notFound && existing != FileSystemEntityType.file) return null;
        if (existing == FileSystemEntityType.file) {
          if (await target.length() != bytes.length || crypto.sha256.convert(await target.readAsBytes()).toString() != digest) return null;
        } else {
          final random = Random.secure();
          final nonce = base64UrlEncode(List<int>.generate(18, (_) => random.nextInt(256)));
          temp = File('${parent.path}/.source_$nonce.tmp');
          await temp.create(exclusive: true);
          await temp.writeAsBytes(bytes, flush: true);
          if (!current() || !await stillVerified() || !current()) return null;
          await temp.rename(target.path);
          temp = null;
        }
        if (!current() || !await stillVerified() || !current()) return null;
        return target;
      } catch (_) { return null; }
      finally { if (temp != null) { try { await temp.delete(); } catch (_) {} } }
    });
  }

  /// JWT claims are used only to bind a local receipt to the current session;
  /// this does not verify the token or grant server access.
  static String? _sessionId(Session? session) {
    if (session == null) return null;
    try {
      final parts = session.accessToken.split('.');
      if (parts.length != 3) return null;
      final claims = jsonDecode(
          utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))));
      if (claims is! Map || claims['sub'] != session.user.id) return null;
      final sid = claims['session_id'];
      if (sid is! String || !RegExp(r'^[0-9a-fA-F-]{36}$').hasMatch(sid))
        return null;
      return sid.toLowerCase();
    } catch (_) {
      return null;
    }
  }

  static File _receiptFile(File file) => File('${file.path}.grant');
  static File _deniedFile(File file) => File('${file.path}.denied');
  static File _pendingFile(File file) => File('${file.path}.pending');
  static final _pendingTickets = <String, String>{};
  // Proof is process-local and only issued after reading a durable receipt.
  // It is never reconstructed from a pending write after process restart.
  static final _decodedImageTickets = LinkedHashSet<
      (SupabaseClient, String, String, int, String, String)>();
  @visibleForTesting
  static bool debugDecodedImageExperiment = false;
  static bool get decodedImageExperimentEnabled =>
      const bool.fromEnvironment('CHAT_IMAGE_HOT_EXPERIMENT') ||
      (kDebugMode && debugDecodedImageExperiment);
  static final _unsupportedProtocol = <String>{};
  static final _liveChecks = <String, int>{};

  static Object? get currentClientIdentity {
    try { return Supabase.instance.client; } catch (_) { return null; }
  }

  static bool canShowDecodedImage(String url,
      {required String? user, required int epoch,
      required String? sessionBinding, required Object? clientIdentity}) {
    final key = keyFor(url), token = _currentAccessToken();
    final client = currentClientIdentity;
    return decodedImageExperimentEnabled && key != null && token != null && user != null && sessionBinding != null &&
        client is SupabaseClient && identical(client, clientIdentity) &&
        !_unsupportedProtocol.contains('$user:$key') &&
        isViewerCurrent(url, user: user, epoch: epoch, sessionBinding: sessionBinding) &&
        _decodedImageTickets.contains((client, user, sessionBinding, epoch, token, key));
  }

  /// Revalidation remains single-flight and failures are observed by resolve.
  static void revalidateDecodedImage(String url) => _revalidateInBackground(url);
  @visibleForTesting
  static bool debugFailDenialPersistence = false;
  @visibleForTesting
  static http.Client Function()? debugHttpClientFactory;
  @visibleForTesting
  static Future<void> Function()? debugBeforeForwardReturn;
  @visibleForTesting
  static Future<void> Function(QaReceiptProbeResult)? debugAfterQaReceiptProbe;

  static Future<bool> _hasDenyMarker(File file) async {
    try {
      return await FileSystemEntity.type(_deniedFile(file).path,
              followLinks: false) !=
          FileSystemEntityType.notFound;
    } catch (_) {
      // Inaccessible marker state is not evidence that access is permitted.
      return true;
    }
  }

  static Future<bool> _hasReceipt(File file, String sid,
      {void Function()? onPendingRevalidation}) async {
    try {
      if (kDebugMode && !kIsWeb && const bool.fromEnvironment('QA_RECEIPT_ISOLATE')) {
        final path = file.path;
        qaReentryTiming('isolate_probe_start');
        final result = await Isolate.run(() => qaReceiptProbeSync(path, sid));
        qaReentryTiming('isolate_probe_done');
        if (debugAfterQaReceiptProbe != null) await debugAfterQaReceiptProbe!(result);
        if (result != QaReceiptProbeResult.pending) return result == QaReceiptProbeResult.allowed;
      }
      qaReentryTiming('legacy_probe_start');
      final receipt = _receiptFile(file);
      final pending = _pendingFile(file);
      final hasPending =
          await FileSystemEntity.type(pending.path, followLinks: false) !=
              FileSystemEntityType.notFound;
      final proof = hasPending
          ? (_pendingTickets[pending.path] == sid ? pending : null)
          : receipt;
      final denied = await _hasDenyMarker(file);
      if (onPendingRevalidation != null && !denied && hasPending && proof == null &&
          await FileSystemEntity.type(pending.path, followLinks: false) == FileSystemEntityType.file &&
          await FileSystemEntity.type(file.path, followLinks: false) == FileSystemEntityType.file &&
          await file.length() > 0 &&
          await pending.readAsString() == 'chat-file-grant-v2:$sid') {
        // A crashed revalidation and an unpersisted denial can look identical.
        // This marker can explain the missing preview but never grant access.
        onPendingRevalidation();
      }
      final allowed = !denied &&
          proof != null &&
          await proof.readAsString() == 'chat-file-grant-v2:$sid' &&
          await file.length() > 0;
      qaReentryTiming('legacy_probe_done');
      return allowed;
    } catch (_) {
      // Missing, corrupted or unreadable receipts never authorize local reads.
      return false;
    }
  }

  static Future<void> _beginRevalidation(
          String url, String uid, String? sid, bool Function() current) =>
      _withOwnerFiles(uid, () async {
        if (!current()) throw ChatFileSessionChanged();
        final file = await _cachedFile(url, uid);
        if (file == null || !current()) throw ChatFileSessionChanged();
        final grant = _receiptFile(file);
        final pending = _pendingFile(file);
        await file.parent.create(recursive: true);
        if (!current()) throw ChatFileSessionChanged();
        if (!await grant.exists()) {
          if (await FileSystemEntity.type(pending.path, followLinks: false) ==
              FileSystemEntityType.notFound) {
            final tmp = File('${pending.path}.tmp.${_temporaryFileSequence++}');
            try {
              await tmp.writeAsString('chat-file-pending-v1', flush: true);
              if (!current()) throw ChatFileSessionChanged();
              await tmp.rename(pending.path);
            } finally {
              if (await tmp.exists()) await tmp.delete();
            }
          }
          if (!current()) throw ChatFileSessionChanged();
          return;
        }
        final mayRead = sid != null && await _hasReceipt(file, sid);
        if (await FileSystemEntity.type(pending.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          await grant.rename('${grant.path}.stale.${_temporaryFileSequence++}');
        } else {
          await grant.rename(pending.path);
          if (mayRead && current()) _pendingTickets[pending.path] = sid;
        }
        if (!current()) throw ChatFileSessionChanged();
      });

  // A completed transport failure carries no denial. Restore only the
  // exact pre-existing grant, and only when no earlier request is still live.
  static Future<void> _restoreAfterTransportFailure(
      String url, String uid, String? sid, bool Function() current) async {
    if (sid == null || !current()) return;
    await _withOwnerFiles(uid, () async {
      if (!current() ||
          isAccessRevoked(url) ||
          _unsupportedProtocol.contains('$uid:${keyFor(url)}') ||
          (_liveChecks['$uid:${keyFor(url)}'] ?? 0) != 0) return;
      final file = await _cachedFile(url, uid);
      if (file == null || !current()) return;
      final pending = _pendingFile(file);
      try {
        if (_pendingTickets[pending.path] != sid ||
            await _hasDenyMarker(file) ||
            await pending.readAsString() != 'chat-file-grant-v2:$sid' ||
            !current() ||
            isAccessRevoked(url) ||
            (_liveChecks['$uid:${keyFor(url)}'] ?? 0) != 0) return;
        await pending.rename(_receiptFile(file).path);
        _pendingTickets.remove(pending.path);
      } on FileSystemException {
        // A failure to persist the transition leaves pending fail-closed.
      }
    });
  }

  static Future<void> _writeReceipt(File file, String sid) async {
    final receipt = _receiptFile(file);
    final tmp = File('${receipt.path}.tmp.${_temporaryFileSequence++}');
    try {
      await tmp.writeAsString('chat-file-grant-v2:$sid', flush: true);
      await tmp.rename(receipt.path);
    } finally {
      if (await tmp.exists()) await tmp.delete();
    }
  }

  static void _invalidateLease(
      (String, String, int, String, SupabaseClient) id) {
    _leases.remove(id);
    _revisions[id] = (_revisions[id] ?? 0) + 1;
  }

  static String? get userId {
    try {
      return Supabase.instance.client.auth.currentUser?.id;
    } catch (_) {
      return null;
    }
  }

  static String? keyFor(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.host != storageHost ||
        !(uri.path.startsWith('/chats/') || uri.path.startsWith('/diaries/')))
      return null;
    return Uri.decodeComponent(uri.path.substring(1));
  }

  static final _forwardTemps = <String, (Directory, String, String?, int)>{};
  static Future<File> forwardTemp(String url) async {
    final uid = userId, epoch = generation, sid = currentSessionBinding;
    if (uid == null) throw StateError('Authentication required');
    bool current() =>
        isViewerCurrent(url, user: uid, epoch: epoch, sessionBinding: sid);
    final bytes = await readBytes(url);
    if (!current()) throw ChatFileSessionChanged();
    // Never nest this queue around readBytes: it also uses _withOwnerFiles.
    // Creation and publication must be serialized behind a pending logout for
    // the same owner, so an old cleanup cannot erase a new session's temp.
    return _withOwnerFiles(uid, () async {
      if (!current()) throw ChatFileSessionChanged();
      final root = await getApplicationCacheDirectory();
      if (!current()) throw ChatFileSessionChanged();
      final parent = Directory('${root.path}/authorized_chat_files/$uid');
      await parent.create(recursive: true);
      if (!current()) throw ChatFileSessionChanged();
      final dir = await parent.createTemp('forward_');
      final name = Uri.parse(url)
          .pathSegments
          .last
          .replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
      final file = File('${dir.path}/${name.isEmpty ? 'file' : name}');
      try {
        if (!current()) throw ChatFileSessionChanged();
        await file.writeAsBytes(bytes, flush: true);
        await debugBeforeForwardReturn?.call();
        if (!current()) throw ChatFileSessionChanged();
        _forwardTemps[file.path] = (dir, uid, sid, epoch);
        return file;
      } catch (_) {
        if (await dir.exists()) await dir.delete(recursive: true);
        rethrow;
      }
    });
  }

  static Future<void> releaseForwardTemp(String path) async {
    final entry = _forwardTemps[path];
    if (entry == null) return;
    await _withOwnerFiles(entry.$2, () async {
      if (_forwardTemps[path] != entry) return;
      _forwardTemps.remove(path);
      if (await entry.$1.exists()) await entry.$1.delete(recursive: true);
    });
  }

  static final _noOffline = <String>{};
  static Future<void> clear() async {
    final uid = userId;
    generation++;
    _resolving.clear();
    _leases.clear();
    _revisions.clear();
    _noOffline.clear();
    _pendingTickets.clear();
    _decodedImageTickets.clear();
    _unsupportedProtocol.clear();
    accessChanges.value++;
    // Enqueue before the first await so a fresh session for the same user
    // cannot be erased by delayed cleanup from the previous session.
    final cleanup = uid == null
        ? Future<void>.value()
        : _withOwnerFiles(uid, () async {
            final root = await getApplicationCacheDirectory();
            final directory =
                Directory('${root.path}/authorized_chat_files/$uid');
            await _withLegacyMutation(() async {
              if (await directory.exists()) await directory.delete(recursive: true);
            });
            _forwardTemps.removeWhere((_, entry) => entry.$2 == uid);
          });
    await cleanup;
  }

  /// Simulates a new process without clearing persisted files or receipts.
  @visibleForTesting
  static void debugResetProcessMemory() {
    _logoutFenced = false;
    _logoutFenceInProgress = false;
    _logoutFenceOwner = null;
    generation++;
    _resolving.clear();
    _leases.clear();
    _revisions.clear();
    _noOffline.clear();
    _pendingTickets.clear();
    _decodedImageTickets.clear();
    _unsupportedProtocol.clear();
    accessChanges.value++;
  }

  static Future<void> discardUnreadableImage(
    String url, {
    required String? user,
    required int epoch,
    required String? sessionBinding,
    required Uint8List expectedBytes,
  }) async {
    _decodedImageTickets.clear();
    if (user == null ||
        !isViewerCurrent(url,
            user: user, epoch: epoch, sessionBinding: sessionBinding)) return;
    final expected = crypto.sha256.convert(expectedBytes);
    await _withOwnerFiles(user, () async {
      try {
        if (!isViewerCurrent(url,
            user: user, epoch: epoch, sessionBinding: sessionBinding)) return;
        final file = await _cachedFile(url, user);
        if (file == null || !await file.exists()) return;
        final current = await file.readAsBytes();
        if (crypto.sha256.convert(current) != expected ||
            !isViewerCurrent(url,
                user: user,
                epoch: epoch,
                sessionBinding: sessionBinding)) return;
        // Do not delete data from a stale decoder: preserve the exact corrupt
        // copy and only quarantine it if its bytes still match this decoder.
        _qaBeginContentMutation(url, user);
        try {
          await _withLegacyMutation(() async {
            if (!isViewerCurrent(url, user: user, epoch: epoch, sessionBinding: sessionBinding) ||
                !await file.exists() || crypto.sha256.convert(await file.readAsBytes()) != expected) return;
            await file.rename('${file.path}.unreadable.${_temporaryFileSequence++}');
            final receipt = _receiptFile(file);
            if (await receipt.exists()) await receipt.delete();
          }, uid: user, key: keyFor(url));
        } finally {
          _qaEndContentMutation(url, user);
        }
      } on FileSystemException {
        // Preserve the original decoder error.
      }
    });
  }

  static Future<File?> _cachedFile(String url, String? uid) async {
    if (keyFor(url) == null || uid == null) return null;
    final root = await getApplicationCacheDirectory();
    final digest =
        crypto.sha256.convert(utf8.encode('$uid:${keyFor(url) ?? url}'));
    return File('${root.path}/authorized_chat_files/$uid/$digest');
  }

  /// Reads an already authorized copy without initiating any network request.
  /// [permit] must remain true for the entire read; callers must also hide
  /// decoded content when that permit or the attachment access is revoked.
  static Future<Uint8List?> readCachedOnly(String url,
      {required bool Function() permit, int? maxBytes,
      void Function()? onPendingRevalidation}) async {
    final uid = userId;
    final sid = currentSessionBinding;
    final epoch = generation;
    bool current() => uid != null && !_unsupportedProtocol.contains('$uid:${keyFor(url)}') &&
        permit() && isViewerCurrent(url,
        user: uid, epoch: epoch, sessionBinding: sid);
    if (uid == null || sid == null || keyFor(url) == null || !current() ||
        (maxBytes != null && maxBytes <= 0)) {
      return null;
    }
    final local = await _withOwnerFiles(uid, () async {
      try {
        if (!current()) return null;
        final file = await _cachedFile(url, uid);
        if (file == null || !current()) return null;
        final granted = await _hasReceipt(file, sid,
            onPendingRevalidation: onPendingRevalidation == null ? null : () {
              if (current()) onPendingRevalidation();
            });
        if (!granted || !current()) return null;
        return await _withMediaRead<Uint8List?>(uid, keyFor(url)!, current, () async {
          Uint8List bytes;
          if (maxBytes == null) {
            bytes = await file.readAsBytes();
          } else {
            if (await file.length() > maxBytes || !current()) return null;
            final buffer = BytesBuilder(copy: false);
            await for (final chunk in file.openRead()) {
              if (!current() || buffer.length + chunk.length > maxBytes) return null;
              buffer.add(chunk);
            }
            bytes = buffer.takeBytes();
          }
          return current() && await _hasReceipt(file, sid) && current() ? bytes : null;
        });
      } on FileSystemException {
        return null;
      }
    });
    if (local != null || !current()) return local;
    return _readPinnedCopy(url, uid, sid, keyFor(url)!, current, maxBytes: maxBytes);
  }

  /// Returns only a previously granted cache path; never contacts the server.
  /// The caller must recheck its access ticket immediately before handing the
  /// path to an external viewer, which may retain the bytes after export.
  static Future<String?> cachedPathForOpen(String url,
      {required bool Function() permit}) async {
    final uid = userId;
    final sid = currentSessionBinding;
    final epoch = generation;
    bool current() => uid != null && !_unsupportedProtocol.contains('$uid:${keyFor(url)}') &&
        permit() && isViewerCurrent(url, user: uid, epoch: epoch, sessionBinding: sid);
    if (uid == null || sid == null || keyFor(url) == null || !current()) return null;
    final local = await _withOwnerFiles(uid, () async {
      try {
        if (!current()) return null;
        final file = await _cachedFile(url, uid);
        if (file == null || !current() || !await _hasReceipt(file, sid) || !current()) return null;
        final protection = mediaProtection;
        if (protection != null) {
          try {
            if (!await protection.registerPinned(uid, keyFor(url)!, current)) return null;
          } catch (_) {
            return null;
          }
        }
        if (!current()) return null;
        return file.path;
      } on FileSystemException {
        return null;
      }
    });
    if (local != null || !current()) return local;
    final key = keyFor(url)!;
    final protection = mediaProtection;
    if (!_pinnedRuntime || protection == null || !_mediaOwnerCurrent(protection)) return null;
    final bytes = await _readPinnedCopy(url, uid, sid, key, current);
    if (bytes == null || !current() || !identical(mediaProtection, protection)) return null;
    try {
      final support = await getApplicationSupportDirectory();
      if (!current() || !identical(mediaProtection, protection)) return null;
      final archive = PinnedMediaStore(db: protection.db, supportRoot: support,
          legacy: protection, project: protection.project, uid: uid, sessionId: sid,
          permit: current, freeBytes: SupportStorageSpace.availableBytes,
          verifyLegacyProvenance: (_, __, ___, ____, _____) async => false);
      final path = await archive.verifiedPathForBytes(key, bytes);
      if (path == null || !current() || !identical(mediaProtection, protection) ||
          !await PinnedAccessFence(protection.db).canRead(protection.project, uid, key,
              checksum: crypto.sha256.convert(bytes).toString()) || !current()) return null;
      final legacy = await _cachedFile(url, uid);
      if (legacy == null || isAccessRevoked(url) || !_mediaOwnerCurrent(protection) || await _hasDenyMarker(legacy) ||
          await FileSystemEntity.type(_pendingFile(legacy).path, followLinks: false) != FileSystemEntityType.notFound || !current()) return null;
      return path;
    } catch (_) { return null; }
  }

  @visibleForTesting
  static Future<void> Function()? debugBeforeViewerAdmission;

  /// [dispatch] must start handing the path to the platform synchronously,
  /// before its first await. The platform may retain it after this returns.
  static Future<T?> dispatchCachedPath<T>(String url, {required bool Function() permit,
      required Future<T> Function(String path) dispatch}) async {
    final uid = userId, sid = currentSessionBinding, epoch = generation;
    bool current() => uid != null && sid != null && permit() &&
        isViewerCurrent(url, user: uid, epoch: epoch, sessionBinding: sid);
    if (!current()) return null;
    final path = await cachedPathForOpen(url, permit: current);
    if (path == null || !current()) return null;
    await debugBeforeViewerAdmission?.call();
    if (!current()) return null;
    final legacy = await _cachedFile(url, uid);
    final isLegacy = legacy != null && legacy.path == path;
    if (!_pinnedRuntime) return current() ? dispatch(path) : null;
    final protection = mediaProtection, key = keyFor(url);
    if (!_pinnedRuntime || protection == null || uid == null || key == null ||
        !_mediaOwnerCurrent(protection) || !current()) return null;
    try {
      final bytes = isLegacy ? null : await File(path).readAsBytes();
      if (!current() || !identical(mediaProtection, protection)) return null;
      Future<T>? dispatched;
      final admitted = await protection.db.transaction((txn) async {
        if (!current() || !identical(mediaProtection, protection) || !_mediaOwnerCurrent(protection) ||
            isAccessRevoked(url) || legacy == null || await _hasDenyMarker(legacy) ||
            await FileSystemEntity.type(_pendingFile(legacy).path, followLinks: false) != FileSystemEntityType.notFound ||
            !(isLegacy
                ? await _hasReceipt(legacy, sid!) && await PinnedAccessFence(protection.db)
                    .canReadLegacyInTransaction(txn, protection.project, uid, key)
                : await PinnedAccessFence(protection.db).canReadInTransaction(txn, protection.project, uid, key,
                    checksum: crypto.sha256.convert(bytes!).toString())) || !current()) return false;
        dispatched = dispatch(path);
        return true;
      });
      if (!admitted || dispatched == null) return null;
      return await dispatched;
    } catch (_) { return null; }
  }

  static Future<bool> _receiptAvailable(
      String url, String? uid, String? sid, bool Function() current, {int? debugTrace}) async {
    if (uid == null ||
        sid == null ||
        keyFor(url) == null ||
        _unsupportedProtocol.contains('$uid:${keyFor(url)}') ||
        !current()) return false;
    qaReentryTiming('receipt_queue_wait', debugTrace);
    return _withOwnerFiles(uid, () async {
      qaReentryTiming('receipt_queue_entered', debugTrace);
      if (!current() || isAccessRevoked(url)) return false;
      final file = await _cachedFile(url, uid);
      qaReentryTiming('receipt_path_done', debugTrace);
      if (file == null || !current() || isAccessRevoked(url)) return false;
      final allowed = await _hasReceipt(file, sid);
      qaReentryTiming('receipt_marker_done', debugTrace);
      return allowed && current() && !isAccessRevoked(url);
    });
  }

  static Future<void> _recordAuthorizedCopy(
      String url, String uid, String? sid, bool Function() current) async {
    if (!current()) return;
    await _withOwnerFiles(uid, () async {
      if (!current()) return;
      final file = await _cachedFile(url, uid);
      if (file == null || !current()) return;
      try {
        if (await file.exists() &&
            await file.length() > 0 &&
            current() &&
            sid != null &&
            (_liveChecks['$uid:${keyFor(url)}'] ?? 0) == 0) {
          final pending = _pendingFile(file);
          final grant = _receiptFile(file);
          // A fresh v1 confirmation of this process's exact prior receipt
          // needs a single atomic rename. Avoid a crash window with both
          // a new grant and an ambiguous pending marker on disk.
          if (_pendingTickets[pending.path] == sid &&
              !isAccessRevoked(url) &&
              await FileSystemEntity.type(pending.path, followLinks: false) ==
                  FileSystemEntityType.file &&
              await FileSystemEntity.type(grant.path, followLinks: false) ==
                  FileSystemEntityType.notFound &&
              await _hasReceipt(file, sid) &&
              _pendingTickets[pending.path] == sid &&
              current() && !isAccessRevoked(url) &&
              (_liveChecks['$uid:${keyFor(url)}'] ?? 0) == 0) {
            await pending.rename(grant.path);
            _pendingTickets.remove(pending.path);
            return;
          }
          if (!current() || (_liveChecks['$uid:${keyFor(url)}'] ?? 0) != 0) return;
          await _writeReceipt(file, sid);
          if (!current()) return;
          // A timed-out older request may still return a denial. Keep the
          // write-ahead fence until every earlier request has completed.
          if ((_liveChecks['$uid:${keyFor(url)}'] ?? 0) == 0) {
            if (await pending.exists()) await pending.delete();
            _pendingTickets.remove(pending.path);
          }
        }
        final denied = _deniedFile(file);
        if (current() && await denied.exists() && current())
          await denied.delete();
      } catch (_) {
        // Disk persistence is best effort; the successful network response
        // may still be used, but it will not authorize a later local read.
      }
    });
  }

  static Future<void> _denyLocalCopy(String url, String uid, String key,
      (String, String, int, String, SupabaseClient) id) {
    _decodedImageTickets.clear();
    _invalidateLease(id);
    _noOffline.add('$uid:$key');
    _qaBumpAccessEpoch(url, uid);
    accessChanges.value++;
    return _withOwnerFiles(uid, () async {
      final file = await _cachedFile(url, uid);
      if (file == null) return;
      try {
        await file.parent.create(recursive: true);
        if (debugFailDenialPersistence)
          throw const FileSystemException('injected marker failure');
        final denied = _deniedFile(file);
        final tmp = File('${denied.path}.tmp.${_temporaryFileSequence++}');
        try {
          await tmp.writeAsString('revoked', flush: true);
          await tmp.rename(denied.path);
        } finally {
          if (await tmp.exists()) await tmp.delete();
        }
      } on FileSystemException {
        // Retain bytes and attempt to quarantine the whole owner directory if
        // an individual deny marker cannot be persisted.
        final dir = file.parent;
        try {
          if (debugFailDenialPersistence)
            throw const FileSystemException('injected quarantine failure');
          await _withLegacyMutation(() async {
            if (await dir.exists()) {
              await dir.rename(
                  '${dir.path}.quarantined.${DateTime.now().microsecondsSinceEpoch}');
            }
          });
        } catch (_) {}
      }
    });
  }

  static Future<bool> _offlineCopy(
      Object error, String url, File? file, String? uid, int epoch) async {
    if (!isOfflineFailure(error) ||
        file == null ||
        uid == null ||
        _unsupportedProtocol.contains('$uid:${keyFor(url)}')) return false;
    try {
      final session = Supabase.instance.client.auth.currentSession;
      final sid = _sessionId(session);
      if (sid == null || session?.user.id != uid) return false;
      return await _withOwnerFiles(
          uid,
          () async =>
              isViewerCurrent(url,
                  user: uid, epoch: epoch, sessionBinding: sid) &&
              await _hasReceipt(file, sid) &&
              isViewerCurrent(url,
                  user: uid, epoch: epoch, sessionBinding: sid));
    } catch (_) {
      return false;
    }
  }

  static bool _explicitDenial(Object error) =>
      error is FunctionException &&
      (error.status == 401 ||
          (error.status == 403 &&
              error.details is Map &&
              (error.details as Map)['error'] == 'file_unavailable' &&
              (error.details as Map)['reason'] == 'access_denied_v1'));

  static bool isOfflineFailure(Object error) =>
      error is SocketException ||
      error is http.ClientException ||
      error is TimeoutException ||
      (error is FunctionException &&
          error.status == 503 &&
          error.details is Map &&
          (error.details as Map)['error'] == 'service_unavailable' &&
          (error.details as Map)['accessPolicyVersion'] == 1);

  static String? _currentAccessToken() {
    try {
      return Supabase.instance.client.auth.currentSession?.accessToken;
    } catch (_) {
      return null;
    }
  }

  static bool _offlineOwnerCurrent(
      String url, String? uid, int epoch, String? token) {
    try {
      final session = Supabase.instance.client.auth.currentSession;
      final key = keyFor(url);
      return !_logoutFenced &&
          uid != null &&
          uid.isNotEmpty &&
          key != null &&
          token != null &&
          uid == userId &&
          session?.user.id == uid &&
          generation == epoch &&
          session?.accessToken == token &&
          _sessionId(session) != null &&
          !_noOffline.contains('$uid:$key');
    } catch (_) {
      return false;
    }
  }

  static void _revalidateInBackground(String url) {
    unawaited(
        resolve(url).then<void>((_) {}, onError: (Object _, StackTrace __) {}));
  }

  static Future<void> authorize(String url, {int? debugTrace}) async {
    if (keyFor(url) != null && _logoutFenced) {
      throw StateError('Выход из аккаунта не завершён.');
    }
    final uid = userId, epoch = generation;
    final token = _currentAccessToken();
    final key = keyFor(url);
    final authClient = key == null ? null : Supabase.instance.client;
    if (authClient != null) _observeAuth(authClient);
    final id = uid != null && token != null && key != null && authClient != null
        ? (uid, token, epoch, key, authClient)
        : null;
    final revision = id == null ? 0 : (_revisions[id] ?? 0);
    bool current() =>
        key == null ||
        (id != null &&
            identical(authClient, Supabase.instance.client) &&
            uid == userId &&
            epoch == generation &&
            token == _currentAccessToken() &&
            (_revisions[id] ?? 0) == revision);
    try {
      final sid = _sessionId(authClient?.auth.currentSession);
      if (await _receiptAvailable(url, uid, sid, current, debugTrace: debugTrace)) {
        qaReentryTiming('authorize_receipt', debugTrace);
        if (!current()) throw ChatFileSessionChanged();
        if (decodedImageExperimentEnabled && uid != null && sid != null && token != null && key != null && authClient != null) {
          _decodedImageTickets.add((authClient, uid, sid, epoch, token, key));
          while (_decodedImageTickets.length > 128) {
            _decodedImageTickets.remove(_decodedImageTickets.first);
          }
        }
        _revalidateInBackground(url);
        return;
      }
      qaReentryTiming('authorize_resolve', debugTrace);
      await resolve(url);
      if (!current()) throw ChatFileSessionChanged();
    } catch (error) {
      if (!current()) rethrow;
      final cached = await _cachedFile(url, uid);
      if (!current() ||
          !await _offlineCopy(error, url, cached, uid, epoch) ||
          !current() ||
          !_offlineOwnerCurrent(url, uid, epoch, token)) rethrow;
    }
  }

  static Future<String> resolve(String url) async {
    final key = keyFor(url);
    if (key == null) return url;
    if (_logoutFenced) throw StateError('Выход из аккаунта не завершён.');
    if (_accessFenceRequired && (mediaProtection == null || !_mediaOwnerCurrent(mediaProtection!))) {
      throw const MediaProtectionUnavailable();
    }
    final uid = userId, epoch = generation;
    if (uid == null) throw StateError('Войдите, чтобы открыть вложение.');
    final token = _currentAccessToken();
    if (token == null) throw StateError('Войдите, чтобы открыть вложение.');
    final client = Supabase.instance.client;
    _observeAuth(client);
    final id = (uid, token, epoch, key, client);
    final revision = _revisions[id] ?? 0;
    final sessionExpiry = client.auth.currentSession?.expiresAt;
    final lease = _leases[id];
    if (lease != null &&
        sessionExpiry != null &&
        sessionExpiry * 1000 > DateTime.now().millisecondsSinceEpoch &&
        _leaseClock.elapsedMilliseconds < lease.$2) {
      qaReentryTiming('resolve_lease');
      return lease.$1;
    }
    _leases.remove(id);
    final started = _leaseClock.elapsedMilliseconds;
    final resolved = await _resolving.run(
        (uid, token, epoch, key, client, revision),
        () => _resolveOnce(
            url, key, uid, epoch, token, client, id, revision, started));
    if (!identical(client, Supabase.instance.client) ||
        uid != userId ||
        epoch != generation ||
        token != _currentAccessToken() ||
        (_revisions[id] ?? 0) != revision) {
      throw ChatFileSessionChanged();
    }
    return resolved;
  }

  static Future<String> _resolveOnce(
      String url,
      String key,
      String uid,
      int epoch,
      String token,
      SupabaseClient client,
      (String, String, int, String, SupabaseClient) id,
      int revision,
      int started) async {
    late final FunctionResponse response;
    var timedOut = false;
    bool stillCurrent() =>
        identical(client, Supabase.instance.client) &&
        uid == userId &&
        epoch == generation &&
        token == _currentAccessToken() &&
        (_revisions[id] ?? 0) == revision;
    final sid = _sessionId(client.auth.currentSession);
    final contact = _contact;
    // Keep an existing receipt intact while the transport is unreachable.
    // This probe carries no file identifier and cannot return a file denial.
    // Never promote an ambiguous pending marker, even when the probe fails.
    if (contact != null && identical(contact.$1, client) &&
        await _receiptAvailable(url, uid, sid, stillCurrent)) {
      final online = await _contactChecks.run((client, epoch), contact.$2);
      if (!stillCurrent()) throw ChatFileSessionChanged();
      if (!online) throw const SocketException('Нет связи с сервером.');
    }
    try {
      final protection = mediaProtection;
      if (_accessFenceRequired && (protection == null || !_mediaOwnerCurrent(protection))) {
        throw const MediaProtectionUnavailable();
      }
      if (_accessFenceRequired) {
        final recovery = protection!.accessRecovery;
        if (recovery == null || !await recovery.timeout(const Duration(seconds: 2), onTimeout: () => false) ||
            !identical(mediaProtection, protection) || !_mediaOwnerCurrent(protection)) {
          throw const MediaProtectionUnavailable();
        }
      }
      // Only cross the write-ahead barrier after local recovery and contact.
      // A request that can deny access must always be preceded by this write.
      await _beginRevalidation(url, uid, sid, stillCurrent);
      if (!stillCurrent()) throw ChatFileSessionChanged();
      if (!identical(mediaProtection, protection)) {
        throw const MediaProtectionUnavailable();
      }
      PinnedAccessFence? archiveFence;
      String? archiveToken;
      if (protection != null && _mediaProjectCurrent(protection)) {
        archiveFence = PinnedAccessFence(protection.db, databaseToken: protection.databaseToken);
        // This commit must complete before a request capable of denying
        // access starts. An unresolved request remains fenced after crash.
        archiveToken = await archiveFence.begin(protection.project, uid, key);
        if (!identical(mediaProtection, protection) || !_mediaOwnerCurrent(protection) ||
            !identical(client, Supabase.instance.client) || uid != userId ||
            epoch != generation || token != _currentAccessToken()) {
          await archiveFence.finish(archiveToken, allowed: null);
          throw ChatFileSessionChanged();
        }
      }
      final checkKey = '$uid:$key';
      _liveChecks[checkKey] = (_liveChecks[checkKey] ?? 0) + 1;
      qaReentryTiming('resolve_http_start');
      final request = client.functions
          .invoke('chat-file-access', body: {'action': 'resolve', 'key': key});
      if (archiveFence != null && archiveToken != null) {
        final fence = archiveFence, fenceToken = archiveToken;
        unawaited(request.then<void>((value) async {
          final data = value.data;
          final resolved = data is Map ? data['url'] : null;
          final uri = resolved is String ? Uri.tryParse(resolved) : null;
          if (data is Map && data['accessPolicyVersion'] == 1 && uri != null &&
              uri.scheme == 'https' && uri.host == storageHost && keyFor(uri.toString()) == key) {
            try { await fence.finish(fenceToken, allowed: true); } catch (_) {}
          }
        }, onError: (Object error, StackTrace _) async {
          try {
            if (_explicitDenial(error)) {
              await fence.finish(fenceToken, allowed: false);
            } else if (isOfflineFailure(error)) {
              await fence.finish(fenceToken, allowed: null);
            }
          } catch (_) {}
        }));
      }
      void finished() {
        final remaining = (_liveChecks[checkKey] ?? 1) - 1;
        if (remaining <= 0) {
          _liveChecks.remove(checkKey);
        } else {
          _liveChecks[checkKey] = remaining;
        }
      }

      unawaited(request.then<void>((_) => finished(),
          onError: (Object _, StackTrace __) => finished()));
      if (kDebugMode && const bool.fromEnvironment('QA_REENTRY_TIMING')) {
        unawaited(request.then<void>((_) => qaReentryTiming('resolve_http_done'),
            onError: (Object _, StackTrace __) => qaReentryTiming('resolve_http_error')));
      }
      // Observe denials even if the waiting caller has already timed out.
      // The observer never downloads or returns data and only acts on the
      // exact session that initiated this request.
      bool current() {
        try {
          return identical(client, Supabase.instance.client) &&
              uid == userId &&
              epoch == generation &&
              client.auth.currentSession?.accessToken == token;
        } catch (_) {
          return false;
        }
      }

      Future<void> revoke() async {
        if (!current()) return;
        try {
          await _denyLocalCopy(url, uid, key, id);
        } catch (_) {}
      }

      unawaited(request.then<void>((lateResponse) async {
        if (!timedOut || !current() || (_revisions[id] ?? 0) != revision)
          return;
        final data = lateResponse.data;
        final value = data is Map ? data['url'] : null;
        final uri = value is String ? Uri.tryParse(value) : null;
        if (data is! Map ||
            data['accessPolicyVersion'] != 1 ||
            uri == null ||
            uri.scheme != 'https' ||
            uri.host != storageHost ||
            keyFor(uri.toString()) != key) return;
        await _restoreAfterTransportFailure(
            url,
            uid,
            _sessionId(client.auth.currentSession),
            () => current() && (_revisions[id] ?? 0) == revision);
      }, onError: (Object error, StackTrace _) async {
        if (timedOut && _explicitDenial(error)) {
          await revoke();
        } else if (timedOut && isOfflineFailure(error) && current()) {
          await _restoreAfterTransportFailure(
              url, uid, _sessionId(client.auth.currentSession), current);
        } else if (timedOut &&
            error is FunctionException &&
            error.status == 403 &&
            current()) {
          _unsupportedProtocol.add('$uid:$key');
          _qaBumpAccessEpoch(url, uid);
          accessChanges.value++;
        }
      }));
      response = await request.timeout(
        const Duration(seconds: 15),
        onTimeout: () {
          timedOut = true;
          throw TimeoutException(
              'Проверка доступа заняла слишком много времени.');
        },
      );
    } on FunctionException catch (error) {
      if (!_explicitDenial(error) &&
          error.status == 403 &&
          identical(client, Supabase.instance.client) &&
          uid == userId &&
          epoch == generation &&
          token == _currentAccessToken()) {
        _unsupportedProtocol.add('$uid:$key');
        _qaBumpAccessEpoch(url, uid);
        accessChanges.value++;
      }
      if (_explicitDenial(error) &&
          identical(client, Supabase.instance.client) &&
          uid == userId &&
          epoch == generation &&
          token == _currentAccessToken()) {
        try {
          await _denyLocalCopy(url, uid, key, id);
        } catch (_) {}
      }
      if (isOfflineFailure(error)) {
        await _restoreAfterTransportFailure(
            url,
            uid,
            _sessionId(client.auth.currentSession),
            () =>
                identical(client, Supabase.instance.client) &&
                uid == userId &&
                epoch == generation &&
                token == _currentAccessToken() &&
                (_revisions[id] ?? 0) == revision);
      }
      rethrow;
    } catch (error) {
      if (isOfflineFailure(error)) {
        await _restoreAfterTransportFailure(
            url,
            uid,
            _sessionId(client.auth.currentSession),
            () =>
                identical(client, Supabase.instance.client) &&
                uid == userId &&
                epoch == generation &&
                token == _currentAccessToken() &&
                (_revisions[id] ?? 0) == revision);
      }
      rethrow;
    }
    if (!identical(client, Supabase.instance.client) ||
        userId != uid ||
        generation != epoch ||
        token != _currentAccessToken() ||
        (_revisions[id] ?? 0) != revision)
      throw ChatFileSessionChanged();
    final resolved = response.data is Map ? response.data['url'] : null;
    final uri = resolved is String ? Uri.tryParse(resolved) : null;
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host != storageHost ||
        keyFor(uri.toString()) != key) throw StateError('Файл недоступен.');
    final result = uri.toString();
    if (response.data is! Map || response.data['accessPolicyVersion'] != 1) {
      _unsupportedProtocol.add('$uid:$key');
      _qaBumpAccessEpoch(url, uid);
      if (_qaContentEpochEnabled) accessChanges.value++;
      final stale = await _cachedFile(url, uid);
      if (stale != null) _pendingTickets.remove(_pendingFile(stale).path);
      if (!_qaContentEpochEnabled) accessChanges.value++;
      return result;
    }
    // A fresh successful check may restore a previously denied local copy.
    try {
      await _recordAuthorizedCopy(
          url, uid, _sessionId(client.auth.currentSession), stillCurrent);
    } catch (_) {
      // Local receipt persistence failure never invalidates a server grant.
    }
    if (!stillCurrent()) throw ChatFileSessionChanged();
    final changed = _noOffline.remove('$uid:$key') |
        _unsupportedProtocol.remove('$uid:$key');
    if (changed) {
      _qaBumpAccessEpoch(url, uid);
      accessChanges.value++;
    }
    final expiresIn = response.data is Map ? response.data['expiresIn'] : null;
    final sessionExpiry = client.auth.currentSession?.expiresAt;
    if (response.data is Map &&
        response.data['cacheable'] == true &&
        expiresIn is int &&
        expiresIn > 0 &&
        sessionExpiry != null &&
        (_revisions[id] ?? 0) == revision) {
      final remainingSession =
          sessionExpiry * 1000 - DateTime.now().millisecondsSinceEpoch;
      final ttl = [20000, expiresIn * 1000, remainingSession]
          .reduce((a, b) => a < b ? a : b);
      final until = started + ttl;
      if (ttl > 0 && until > _leaseClock.elapsedMilliseconds) {
        _leases.remove(id);
        _leases[id] = (result, until);
        while (_leases.length > 64) {
          _leases.remove(_leases.keys.first);
        }
      }
    }
    return result;
  }

  static Future<Uint8List> readBytes(String url, {int? debugTrace, int? maxDownloadBytes}) async {
    if (keyFor(url) != null && _logoutFenced) {
      throw StateError('Выход из аккаунта не завершён.');
    }
    final uid = userId, epoch = generation;
    final token = _currentAccessToken();
    final key = keyFor(url);
    final authClient = key == null ? null : Supabase.instance.client;
    if (authClient != null) _observeAuth(authClient);
    final id = uid != null && token != null && key != null && authClient != null
        ? (uid, token, epoch, key, authClient)
        : null;
    final revision = id == null ? 0 : (_revisions[id] ?? 0);
    bool current() =>
        key == null ||
        (id != null &&
            identical(authClient, Supabase.instance.client) &&
            uid == userId &&
            epoch == generation &&
            token == _currentAccessToken() &&
            (_revisions[id] ?? 0) == revision);
    final cached = await _cachedFile(url, uid);
    final client = debugHttpClientFactory?.call() ?? http.Client();
    try {
      if (!current()) throw ChatFileSessionChanged();
      final sid = _sessionId(authClient?.auth.currentSession);
      if (uid != null &&
          sid != null &&
          cached != null &&
          await _receiptAvailable(url, uid, sid, current, debugTrace: debugTrace)) {
        final local = await _withOwnerFiles<Uint8List?>(uid, () async {
          if (!current() ||
              isAccessRevoked(url) ||
              _unsupportedProtocol.contains('$uid:$key') ||
              !await _hasReceipt(cached, sid)) return null;
          try {
            final bytes = await _readFileWithMediaLease(cached, uid, key, current);
            return current() &&
                    !isAccessRevoked(url) &&
                    !_unsupportedProtocol.contains('$uid:$key') &&
                    bytes.isNotEmpty
                ? bytes
                : null;
          } on FileSystemException {
            return null;
          }
        });
        if (local != null &&
            current() &&
            !isAccessRevoked(url) &&
            !_unsupportedProtocol.contains('$uid:$key')) {
          qaReentryTiming('read_receipt_disk', debugTrace);
          if (key != null) _pinCachedInBackground(url, uid, sid, key, epoch, current, local);
          _revalidateInBackground(url);
          return local;
        }
      }
      if (uid != null && sid != null && key != null && current()) {
        final pinned = await _readPinnedCopy(url, uid, sid, key, current);
        if (pinned != null && current()) {
          _revalidateInBackground(url);
          return pinned;
        }
      }
      final resolved = await resolve(url);
      if (!current()) throw ChatFileSessionChanged();
      if (cached != null &&
          !_unsupportedProtocol.contains('$uid:$key') &&
          await cached.exists()) {
        final bytes = await _readFileWithMediaLease(cached, uid, key, current);
        qaReentryTiming('read_authorized_disk', debugTrace);
        if (!current()) throw ChatFileSessionChanged();
        return bytes;
      }
      qaReentryTiming('read_http_start', debugTrace);
      final response = await client
          .send(http.Request('GET', Uri.parse(resolved)))
          .timeout(const Duration(seconds: 30));
      if (response.statusCode != 200) {
        if (id != null && current() && _leases[id]?.$1 == resolved)
          _invalidateLease(id);
        throw HttpException('Файл недоступен (${response.statusCode}).');
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk
          in response.stream.timeout(const Duration(seconds: 30))) {
        if (bytes.length + chunk.length > (maxDownloadBytes ?? 100 * 1024 * 1024))
          throw StateError('Файл слишком большой.');
        bytes.add(chunk);
      }
      if (!current()) throw ChatFileSessionChanged();
      final result = bytes.takeBytes();
      qaReentryTiming('read_http_done', debugTrace);
      var stored = false;
      if (cached != null &&
          uid != null &&
          !_unsupportedProtocol.contains('$uid:$key') &&
          !isAccessRevoked(url)) {
        try {
        await _withOwnerFiles(uid, () async {
          if (!current() || isAccessRevoked(url))
            throw ChatFileSessionChanged();
          await cached.parent.create(recursive: true);
          final tmp = File('${cached.path}.tmp.${_temporaryFileSequence++}');
          try {
            await tmp.writeAsBytes(result, flush: true);
            if (!current() || isAccessRevoked(url))
              throw ChatFileSessionChanged();
            _qaBeginContentMutation(url, uid);
            try {
              await _withLegacyMutation(() async {
                if (!current() || isAccessRevoked(url)) throw ChatFileSessionChanged();
                await tmp.rename(cached.path);
                stored = true;
              }, uid: uid, key: key);
            } finally {
              _qaEndContentMutation(url, uid);
            }
            if (!current() || isAccessRevoked(url))
              throw ChatFileSessionChanged();
            if (sid != null && (_liveChecks['$uid:$key'] ?? 0) == 0) {
              try {
                await _writeReceipt(cached, sid);
                if (!current() || isAccessRevoked(url))
                  throw ChatFileSessionChanged();
                final pending = _pendingFile(cached);
                if (await pending.exists()) await pending.delete();
                _pendingTickets.remove(pending.path);
              } catch (_) {
                // Do not lose a successful download if disk receipt fails.
              }
            }
          } finally {
            if (await tmp.exists()) await tmp.delete();
          }
        });
        } catch (_) {
          // A cache write failure must not discard downloaded bytes. A stale
          // session or a denial still prevents returning those bytes.
          if (!current() || isAccessRevoked(url)) rethrow;
        }
      }
      if (!current()) throw ChatFileSessionChanged();
      if (stored && uid != null && sid != null && key != null && result.length <= 8 * 1024 * 1024) {
        _pinCachedInBackground(url, uid, sid, key, epoch, current, result, freshlyDownloaded: true);
      }
      return result;
    } catch (error) {
      if (!current() ||
          !await _offlineCopy(error, url, cached, uid, epoch) ||
          !current()) rethrow;
      final bytes = await _readFileWithMediaLease(cached!, uid, key, current);
      if (!current() ||
          !await _offlineCopy(error, url, cached, uid, epoch) ||
          !current() ||
          !_offlineOwnerCurrent(url, uid, epoch, token))
        throw ChatFileSessionChanged();
      return bytes;
    } finally {
      client.close();
    }
  }

  /// User-initiated document open: bounded background download, never blocks
  /// launching the online viewer and never preloads other chat attachments.
  static Future<void> prepareDocumentForOffline(String url) async {
    if (!_pinnedRuntime) return;
    try { await readBytes(url, maxDownloadBytes: 8 * 1024 * 1024); } catch (_) {}
  }
}
