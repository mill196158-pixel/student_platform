import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../../config/supabase_config.dart';
import '../../../../core/auth_session_scope.dart';
import '../../../../core/auth_session_scope_host.dart';
import '../../../../core/session_capabilities.dart';
import '../../../../core/session_capabilities_host.dart';
import '../../../chats/core/forward_payload.dart';
import '../../../chats/core/forward_author_proof_cache.dart';
import '../../../chats/data/dm_api.dart';
import '../../models/message.dart';

/// Resolves a legacy generic author only if the current user can still read
/// the exact original message. No profile is fetched by a payload-supplied ID.
typedef ForwardOriginalLoader = Future<Message?> Function(
    {required String chatId, required String messageId});

class ForwardAuthorLabel extends StatefulWidget {
  const ForwardAuthorLabel(
      {super.key,
      required this.originalChatId,
      required this.messageId,
      required this.authorId,
      required this.storedName,
      required this.builder,
      this.debugLoader,
      this.debugCache});
  final String originalChatId;
  final String messageId;
  final String authorId;
  final String storedName;
  final Widget Function(BuildContext, String) builder;
  @visibleForTesting
  final ForwardOriginalLoader? debugLoader;
  @visibleForTesting
  final ForwardAuthorProofCache? debugCache;

  @override
  State<ForwardAuthorLabel> createState() => _ForwardAuthorLabelState();
}

class _ForwardAuthorLabelState extends State<ForwardAuthorLabel> {
  static int _active = 0;
  static final _waiting = <Completer<void>>[];
  AuthSessionScope? _scope;
  AuthOperationScope? _owner;
  SessionCapabilities? _capabilities;
  int? _capabilityRevision;
  int _revision = 0;
  String? _resolved;
  String? _proofKey;
  ForwardAuthorProofCache get _proofs =>
      widget.debugCache ?? ForwardAuthorProofCache.instance;

  @override
  void initState() {
    super.initState();
    _proofs.addListener(_onProofChanged);
  }

  void _onProofChanged() {
    if (mounted && _proofKey != null) setState(() {});
  }

  static Future<bool> _acquire() {
    if (_active < 4) {
      _active++;
      return Future.value(true);
    }
    if (_waiting.length >= 64) return Future.value(false);
    final waiter = Completer<void>();
    _waiting.add(waiter);
    return waiter.future.then((_) => true);
  }

  static void _release() {
    if (_waiting.isNotEmpty) {
      _waiting.removeAt(0).complete();
    } else {
      _active--;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scope = AuthSessionScopeHost.maybeOf(context);
    final owner = scope?.capture();
    final capabilities = SessionCapabilitiesHost.maybeOf(context);
    if (identical(scope, _scope) &&
        owner == _owner &&
        identical(capabilities, _capabilities) &&
        capabilities?.revision == _capabilityRevision &&
        _revision != 0) return;
    // A transport change revokes in-flight reads, not an already verified
    // label held by this exact mounted source and still-current owner.
    if (!identical(scope, _scope) || owner != _owner) _resolved = null;
    _scope = scope;
    _owner = owner;
    _capabilities = capabilities;
    _capabilityRevision = capabilities?.revision;
    _start();
  }

  @override
  void didUpdateWidget(covariant ForwardAuthorLabel old) {
    super.didUpdateWidget(old);
    if (!identical(old.debugCache, widget.debugCache)) {
      (old.debugCache ?? ForwardAuthorProofCache.instance)
          .removeListener(_onProofChanged);
      _proofs.addListener(_onProofChanged);
    }
    if (old.originalChatId != widget.originalChatId ||
        old.messageId != widget.messageId ||
        old.authorId != widget.authorId ||
        old.storedName != widget.storedName ||
        !identical(old.debugCache, widget.debugCache)) {
      _resolved = null;
      _start();
    }
  }

  void _start() {
    final revision = ++_revision;
    final scope = _scope;
    final chatId = widget.originalChatId.trim();
    final messageId = widget.messageId.trim();
    final authorId = widget.authorId.trim();
    final capabilities = _capabilities;
    String? bindProof(AuthOperationScope? owner) =>
        scope != null && owner != null && capabilities != null
            ? ForwardAuthorProofCache.sourceKey(
                scope: scope,
                owner: owner,
                project: SupabaseConfig.url,
                chatId: chatId,
                messageId: messageId,
                authorId: authorId)
            : null;
    final ownerAtMount = _owner;
    _proofKey = bindProof(ownerAtMount);
    if ((_resolved != null && _proofKey == null) ||
        !ForwardPayload.hasLegacyAuthorFallback(widget.storedName) ||
        (capabilities != null &&
            capabilities.mode != SessionCapabilityMode.online) ||
        scope == null ||
        [chatId, messageId, authorId]
            .any((id) => id.isEmpty || id.length > 256)) return;
    bool sameWidget() =>
        mounted &&
        _revision == revision &&
        identical(_scope, scope) &&
        widget.originalChatId.trim() == chatId &&
        widget.messageId.trim() == messageId &&
        widget.authorId.trim() == authorId;
    unawaited(() async {
      try {
        await scope.ready.timeout(const Duration(seconds: 8));
      } catch (_) {
        return;
      }
      if (!sameWidget()) return;
      final owner = scope.capture();
      if (owner == null) return;
      final permit = capabilities?.capture(SessionCapability.networkRead);
      if (capabilities != null && permit == null) return;
      _owner = owner;
      final reboundProof = bindProof(owner);
      if (_proofKey != reboundProof) setState(() => _proofKey = reboundProof);
      bool current() =>
          sameWidget() &&
          !_proofs.isLookupBlocked(_proofKey) &&
          scope.isCurrent(owner) &&
          (capabilities == null ||
              capabilities.ownsFor(
                  permit!, owner, SessionCapability.networkRead));
      if (!await _acquire()) return;
      final proofs = _proofs;
      final proofKey = _proofKey;
      final proofCheck = proofKey == null ? null : proofs.beginCheck(proofKey);
      try {
        if (!current() || proofs.isLookupBlocked(proofKey)) return;
        final loader = widget.debugLoader;
        final message = await (loader != null
                ? loader(chatId: chatId, messageId: messageId)
                : DmApi.loadForwardAuthorSource(
                    chatId: chatId,
                    messageId: messageId,
                    authorId: authorId,
                    isCurrent: current))
            .timeout(const Duration(seconds: 8));
        if (!current()) return;
        if (message == null) {
          if (proofKey != null) await proofs.deny(proofKey, proofCheck!);
          return;
        }
        if (message.chatId != chatId ||
            message.id != messageId ||
            message.authorId != authorId) return;
        final name = message.authorName.trim();
        if (message.authorNameVerified != true ||
            name.isEmpty ||
            ForwardPayload.hasLegacyAuthorFallback(name)) {
          if (proofKey != null) await proofs.deny(proofKey, proofCheck!);
          return;
        }
        if (proofKey != null) {
          await proofs.remember(proofKey, name, proofCheck!);
        } else {
          setState(() => _resolved = name);
        }
      } catch (_) {
        // No display name is available if the exact source cannot be read.
      } finally {
        if (proofKey != null) proofs.endCheck(proofKey, proofCheck!);
        _release();
      }
    }());
  }

  @override
  void dispose() {
    _proofs.removeListener(_onProofChanged);
    _revision++;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final current =
        _scope != null && _owner != null && _scope!.isCurrent(_owner!);
    final fallback = (widget.storedName.trim().isEmpty ||
            ForwardPayload.hasLegacyAuthorFallback(widget.storedName))
        ? ''
        : widget.storedName;
    if (!current || fallback.isNotEmpty)
      return widget.builder(context, fallback);
    final proofKey = _proofKey;
    if (proofKey == null) return widget.builder(context, _resolved ?? fallback);
    final permit = _capabilities?.capture(SessionCapability.cachedRead);
    final verified = permit != null && _capabilities!.owns(permit, _owner!)
        ? _proofs.peek(proofKey,
            allowVolatile: _capabilities!.mode == SessionCapabilityMode.online)
        : null;
    return widget.builder(context, verified ?? fallback);
  }
}
