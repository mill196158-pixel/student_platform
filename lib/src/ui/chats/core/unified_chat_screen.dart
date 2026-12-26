import 'package:student_platform/src/ui/learning/tabs/chat/models/chat_card_envelope.dart';
import 'package:student_ui/student_ui.dart' show ProductLoadingIndicator;
import 'package:student_platform/src/services/chat_file_access.dart';
import 'package:student_platform/src/core/online_side_effect_barrier.dart';
import 'package:student_platform/src/core/app_connection_status.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/composer/chat_composer_gate.dart';
import 'package:student_platform/src/core/auth_session_scope_host.dart';
import 'package:student_platform/src/core/session_capabilities_host.dart';
import 'package:student_platform/src/core/qa_rotation_navigation_guard.dart';
import 'cached_chat_message_bubble.dart';
import 'cached_chat_composer.dart';
import 'immutable_message_snapshot.dart';
import 'project_chat_server_cache.dart' show historyEvictionInProgress;
import 'scoped_forward_author_resolver.dart';
// FILE: lib/src/ui/chats/core/unified_chat_screen.dart
// ignore_for_file: unnecessary_import, unused_import, unused_field, unused_element, dead_null_aware_expression, invalid_null_aware_operator, deprecated_member_use

import 'dart:async';
import 'package:student_platform/src/core/qa_no_automatic_writes.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:image_picker/image_picker.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/services.dart' as services;

import 'package:student_platform/src/ui/learning/models/message.dart';
import 'package:student_platform/src/ui/learning/models/chat_file.dart';
import 'package:student_platform/src/ui/learning/models/local_attach.dart';
import 'package:student_platform/src/ui/learning/state/team_cubit.dart';

import 'package:student_platform/src/ui/learning/tabs/chat/actions/chat_actions.dart'
    as ca;
import 'package:student_platform/src/ui/learning/tabs/chat/edit_message_dialog.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/widgets.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/search/chat_search_controller.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/search/inline_search_bar.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/chat_dialog_guard.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/current_reply.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/selection_bars.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/composer.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/photo_send_choice.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/topics/create_topic_selection_screen.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/collections/create_collection_screen.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/data/chat_composer_capabilities_repository.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/models/chat_composer_capabilities.dart';
import 'package:student_platform/src/ui/learning/data/supabase_learning_repository.dart';

import 'package:student_platform/src/services/file_service.dart';
import 'package:student_platform/src/services/push/active_chat_tracker.dart';
import 'package:student_platform/src/services/push/app_notifications_api.dart';
import 'package:student_platform/src/services/push/chat_read_progress.dart';
import 'package:student_platform/src/ui/learning/global_cache.dart';
import 'package:student_platform/src/ui/learning/account_draft_store.dart';
import 'package:student_platform/src/ui/learning/draft_session_owner.dart';
import 'package:student_platform/src/ui/learning/draft_recovery_journal.dart';

import '../media/chat_media_sheet.dart';
import '../forward/forward_picker.dart';
import '../forward/forward_pick_nav.dart';
import 'forward_payload.dart';
import '../forward/forward_outbox.dart';
import '../forward/forward_send_gate.dart';
import '../forward/durable_forward_outbox.dart';
import '../forward/durable_forward_pending_notice.dart';
import '../forward/confirm_ready_forward.dart';
import '../forward/sent_forward_sentinel.dart';
import '../forward/forward_outbox_host.dart';
import '../data/dm_api.dart';
import '../data/blocks_api.dart';
import '../dm_title.dart';

import 'i_chat_service.dart';
import 'chat_message_cache_store.dart';
import 'dm_chat_service.dart';
import 'chat_messages_load_state.dart';

// ⤵️ DM-композер (новый файл ниже)
import 'dm_composer_bar.dart';

class UnifiedChatScreen extends StatefulWidget {
  const UnifiedChatScreen({
    super.key,
    required this.service,
    this.title,
    this.hideAvatars = false,
    this.peerAvatarUrl,
    this.onOpenPeer,
    this.debugPickForwardTarget,
    this.debugCopyForwardFile,
    this.debugAfterDurableCancel,
    this.onlineBarrier,
    this.sessionIsCurrent,
    this.cachedAuthorResolver,
    this.debugCanComposeDm,
  });

  final IChatService service;
  @visibleForTesting
  final bool Function()? debugCanComposeDm;
  final String? title;
  final bool hideAvatars;

  // для ЛС
  final String? peerAvatarUrl;
  final VoidCallback? onOpenPeer;
  /// Optional guard for automatic work started by a scoped push route.
  final OnlineSideEffectBarrier? onlineBarrier;
  final bool Function()? sessionIsCurrent;
  final ScopedForwardAuthorResolver? cachedAuthorResolver;
  @visibleForTesting
  final Future<ForwardTarget?> Function(BuildContext, bool Function())? debugPickForwardTarget;
  @visibleForTesting
  final Future<ForwardFileRef> Function(ForwardFileRef source, String chat)? debugCopyForwardFile;
  @visibleForTesting
  final Future<void> Function()? debugAfterDurableCancel;

  @override
  State<UnifiedChatScreen> createState() => _UnifiedChatScreenState();
}

class _UnifiedChatScreenState extends State<UnifiedChatScreen> {
  bool get _dmSessionChanged =>
      _isDm && _draftSeedDm?.matchesCurrentIdentity == false;

  bool get _autoWorkCurrent {
    if (!mounted || _dmSessionChanged) return false;
    final barrier = widget.onlineBarrier, guard = widget.sessionIsCurrent;
    if (barrier == null && guard == null) return true;
    try { return mounted && barrier != null && guard != null && barrier.isOpen && guard(); }
    catch (_) { return false; }
  }

  Future<void> _runAutoWork(Future<void> Function(bool Function()) operation) async {
    if (!mounted || _dmSessionChanged) return;
    final barrier = widget.onlineBarrier, guard = widget.sessionIsCurrent;
    final service = widget.service;
    if (barrier == null && guard == null) {
      await operation(() => mounted && !_dmSessionChanged &&
          identical(widget.service, service));
      return;
    }
    bool current() {
      try {
        return mounted && !_dmSessionChanged && barrier != null && guard != null && barrier.isOpen &&
            identical(widget.onlineBarrier, barrier) &&
            identical(widget.sessionIsCurrent, guard) &&
            identical(widget.service, service) && guard();
      } catch (_) { return false; }
    }
    if (barrier == null || !current()) return;
    await barrier.run(() async { if (current()) await operation(current); });
  }
  static const bool enableTypingIndicator = false;
  // The host keeps the experimental mode disabled until both consumers and
  // migration are reviewed together.
  bool get _durableForwards => ForwardOutboxHost.usesDurable(context);

  final _scroll = ScrollController();
  final _ctrl = TextEditingController();
  final _composerFocus = FocusNode();

  late final ChatScrollController _chatScroll;
  late final ChatSearchController _search;
  List<Message> _visibleHistory = const [];
  late final PinController _pinsCtl;
  late final ChatAttachmentsController _att;
  late final Stream<ChatMessagesViewState> _messagesStream;
  late final IChatService _screenService;
  late final bool _initialCachedOnly;
  ScopedImmutableMessageSnapshot? _cachedHistoryFallback;

  late final FileService _fileService = FileService();
  final GlobalCache _globalCache = GlobalCache();

  final Map<String, GlobalKey> _messageKeys = {};
  final Map<String, GlobalKey> _bubbleBoundaryKeys = {};
  void _pruneMessageKeys(Set<String> aliveIds) =>
      _messageKeys.removeWhere((id, _) => !aliveIds.contains(id));
  String? _hoveredMessageId;
  String? _quotedMessageId;
  Timer? _quoteHighlightTimer;
  int _quoteRequest = 0;

  bool _showJump = false;
  bool _loadingOlderMessages = false;
  bool _hasMoreOlderMessages = true;
  Message? _replyTo;
  Message? _editingMessage;
  // Editing borrows the text field. Keep the unsent reply and cursor separate
  // from the correction, even while a file finishes uploading in the draft.
  ({TextEditingValue input, Message? reply})? _draftBeforeEdit;

  final Set<String> _typingUsers = {};
  Timer? _myTypingOff;
  List<String> get _visibleTypingUsers =>
      _typingUsers.where((name) => name != 'Вы').toList();
  bool get _someoneTyping =>
      enableTypingIndicator && _visibleTypingUsers.isNotEmpty;

  // DM-only: track if typing hook is attached
  bool _typingHookAttached = false;
  bool get _isDm => widget.service.mode == ChatMode.dm;

  // ===== DM Draft state =====
  String? _currentChatIdDm;
  VoidCallback? _leaveActiveChat;
  final _accountDraftStore = AccountDraftStore();
  DraftSessionOwner? _draftOwnerDm;
  DraftSessionSeed? _draftSeedDm;
  AccountDraftWriter? _draftWriterDm;
  int _draftRevisionDm = 0;
  bool _draftHydratingDm = false;
  bool _legacyDraftAvailableDm = false;
  final _recoveryJournalDm = DraftRecoveryJournal();
  List<Map<String, dynamic>> _recoveryDraftsDm = const [];
  Timer? _draftSaveTimerDm;
  bool _dmTextHookAttached = false;
  static const services.MethodChannel _keyboardChannel =
      services.MethodChannel('keyboard_image_channel');

  final _readProgress = ChatReadProgress();
  AppLifecycleListener? _readLifecycle;
  Timer? _seenDebounce;
  String? _lastRenderedLastId;

  DateTime? _entrySeenAt;
  bool _showEntryNewBadge = false;

  // DM-only: peer read cursor for delivery/read ticks
  DateTime? _peerLastReadAt;
  RealtimeChannel? _dmPeerReadsChannel;

  bool _selecting = false;
  final Set<String> _selectedIds = {};

  bool _forwardPackageAttached = false;
  bool _preparingForward = false;
  bool _forwardPreparationFailed = false;
  int _forwardPreparationGeneration = 0;
  final List<String> _forwardSelectedIds = [];
  final List<String> _stagedForwardFileIds = [];
  final Set<String> _requiredForwardFileIds = {};
  ForwardPayload? _stagedForward;
  DurableForwardOutbox? _durableOutbox;
  DurableForwardReceipt? _durableReceipt;
  bool _durableBlocked = true;
  (String, int, String, String)? _legacyTextScope;
  ForwardOutboxSession? _legacyTextOutbox;

  // Блокировка повторных отправок и индикатор фоновых загрузок
  bool _isSending = false;
  final _retryingDmKeys = <String>{};
  final _sendingAttachmentIds = <String>{};
  bool get _isUploadingAttachments => _preparingForward || _att.hasActiveUploads;
  bool get _hasFailedAttachments => _forwardPreparationFailed || _att.hasFailedUploads;

  // DM block relationship (one RPC on open; no realtime on user_blocks)
  bool _dmComposerReady = false;
  bool _chatInitializing = false;
  bool _chatInitializationFailed = false;
  bool _draftRestored = false;
  bool _dmBlockLoaded = false;
  bool _iBlockedPeer = false;
  bool _dmAvailable = true;
  bool _blockActionBusy = false;

  AppConnectionStatus? _connection;
  bool _serverUnavailable = false;
  bool _chatRouteCurrent = true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final wasCurrent = _chatRouteCurrent;
    _chatRouteCurrent = ModalRoute.isCurrentOf(context) ?? true;
    if (!_initialCachedOnly && !wasCurrent && _chatRouteCurrent) {
      _scheduleSeenCheck();
    }
    final next = _initialCachedOnly ? null : AppConnectionStatusHost.maybeOf(context);
    if (identical(next, _connection)) return;
    _connection?.removeListener(_onConnectionChanged);
    _connection = next;
    _serverUnavailable = next?.value == false;
    next?.addListener(_onConnectionChanged);
  }

  void _onConnectionChanged() {
    if (!mounted) return;
    final reachable = _connection?.value;
    if (_serverUnavailable && reachable == true && _chatRouteCurrent) {
      _scheduleSeenCheck();
    }
    if (reachable != null) _serverUnavailable = !reachable;
    if (reachable == true) _draftWriterDm?.resumePersistence();
    if (_serverUnavailable) {
      _draftSaveTimerDm?.cancel();
      _composerFocus.unfocus();
    }
    setState(() {});
  }

  bool get _canComposeDm {
    var allowed = !_isDm ||
        (_dmComposerReady && _dmBlockLoaded && _dmAvailable && !_blockActionBusy &&
            (_draftOwnerDm?.canRead ?? false));
    assert(() {
      allowed = widget.debugCanComposeDm?.call() ?? allowed;
      return true;
    }());
    return allowed && !_serverUnavailable;
  }

  bool Function() _captureAttachmentTarget() {
    final target = _captureSendTarget();
    return () => target() && !_dmSessionChanged && _canComposeDm &&
        _editingMessage == null && !_selecting;
  }

  Future<void> _pickFileForChat({String? keyboardImagePath}) async {
    if (!_canComposeDm || _finishEditFirst()) return;
    final current = _captureAttachmentTarget();
    try {
      final picked = keyboardImagePath == null
          ? await _fileService.pickFile()
          : File(keyboardImagePath);
      if (picked == null || !current()) return;
      final size = await picked.length();
      if (!current()) return;
      final cid = await widget.service.ensureChatId();
      if (!current() || cid.isEmpty || (_isDm && cid != _currentChatIdDm)) return;
      final file = LocalAttach(
        path: picked.path,
        name: picked.path.split(RegExp(r'[\\/]')).last,
        mimeType: keyboardImagePath == null ? _guessMime(picked.path) : 'image/jpeg',
        size: size,
        isImage: keyboardImagePath != null || _isImagePath(picked.path),
      );
      if (_att.add(file)) {
        unawaited(_att.upload(file, teamId: null, chatId: cid));
        if (_isDm) _saveDraftDmDebounced();
      }
    } catch (_) {
      if (current()) _showSnack('Не удалось прикрепить файл. Выберите его ещё раз.');
    }
  }

  Future<void> _pickPhotoForChat() async {
    if (!_canComposeDm || _finishEditFirst()) return;
    final current = _captureAttachmentTarget();
    final service = widget.service;
    final compress = await choosePhotoSendMode(context);
    if (compress == null || !current()) return;
    final picked = await ImagePicker().pickImage(source: ImageSource.gallery);
    if (picked == null || !current()) return;
    final size = await File(picked.path).length();
    if (!current()) return;
    final chatId = await service.ensureChatId();
    if (!current()) return;
    final file = LocalAttach(
      path: picked.path,
      name: picked.name,
      mimeType: _guessMime(picked.path),
      size: size,
      isImage: true,
      preserveOriginal: !compress,
    );
    if (_att.add(file)) {
      unawaited(_att.upload(file, teamId: null, chatId: chatId));
      if (_isDm) _saveDraftDmDebounced();
    }
  }

  Future<void> _retryAttachment(LocalAttach file) async {
    if (!_canComposeDm || _finishEditFirst()) return;
    final current = _captureAttachmentTarget();
    if (!current()) return;
    if (const bool.fromEnvironment('CHAT_ATTACHMENT_SESSION_FENCE_QA') &&
        _att.sessionInterrupted) {
      final target = _att.ownedTargetForRetry(file);
      if (target != null) {
        await _att.retry(file, chatId: target, canDispatch: current);
      }
    } else {
      final cid = await widget.service.ensureChatId();
      if (!current() || cid.isEmpty || (_isDm && cid != _currentChatIdDm)) return;
      await _att.retry(file, chatId: cid, canDispatch: current);
      if (_isDm && current()) _saveDraftDmDebounced();
    }
    if (current() && _att.sessionInterrupted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Не удалось подтвердить сессию. Выбранный файл не удалён.')));
    }
  }

  // якорь для «⋯»
  final GlobalKey _kebabKey = GlobalKey();

  late final _capsRepo = ChatComposerCapabilitiesRepository();
  ChatComposerCapabilities? _composerCaps;
  bool _capsLoading = true;

  @override
  void initState() {
    super.initState();
    _draftSeedDm = DraftSessionSeed.capture(AuthSessionScopeHost.maybeRead(context));
    DraftRecoveryJournal.changes.addListener(_onDraftJournalChangedDm);
    _screenService = widget.service;
    _initialCachedOnly = _screenService is DmChatService &&
        _screenService.isCachedOnly;
    _messagesStream = widget.service.watchMessagesState();
    _chatScroll = ChatScrollController(_scroll, _messageKeys);
    _search = ChatSearchController();
    _search.field.addListener(() {
      if (mounted && _search.isActive && identical(widget.service, _screenService)) {
        _search.recompute(_visibleHistory, ChatSearchController.matchesMessage);
      }
    });
    _search.bindScroll(
      _chatScroll,
      active: () => mounted && !_selecting &&
          identical(widget.service, _screenService) &&
          (ModalRoute.of(context)?.isCurrent ?? true),
      messages: () => _visibleHistory,
    );
    _pinsCtl = PinController();
    // Do not initialize network, presence, draft, file or keyboard handlers
    // for a local-only service. This path is an experimental QA boundary.
    if (_initialCachedOnly) return;
    _readLifecycle = AppLifecycleListener(onResume: _scheduleSeenCheck);
    _att = ChatAttachmentsController(
        _fileService, _globalCache, Supabase.instance.client,
        authScope: AuthSessionScopeHost.maybeRead(context),
        capabilities: SessionCapabilitiesHost.maybeRead(context),
        rotationReceipt: QaRotationNavigationGuard.maybeRead(context))
      ..addListener(() {
        if (!mounted) return;
        setState(() {});
        if (_isDm && !_draftHydratingDm && !_att.sessionInterrupted) {
          _draftRevisionDm++;
          _saveDraftDmDebounced();
        }
      });

    // ignore: discarded_futures
    _loadComposerCapabilities();
    _scroll.addListener(_onScroll);
    // Attach typing listener only for non-DM (group) chats
    if (!_isDm) {
      _ctrl.addListener(_onTyping);
      _typingHookAttached = true;
    } else {
      // DM: track text changes for draft saving only
      _ctrl.addListener(_onTextChangedDm);
      _dmTextHookAttached = true;
    }

    // Force-save draft on composer blur
    _composerFocus.addListener(() {
      if (!_composerFocus.hasFocus) _forceSaveDraftDm();
    });

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_initializeChat());
    });

    // Optional: handle keyboard image paste like ChatTab
    _keyboardChannel.setMethodCallHandler((call) async {
      if (call.method == 'onKeyboardImagePicked' || call.method == 'onPicked') {
        final path = (call.arguments ?? '') as String;
        if (path.isNotEmpty && mounted) {
          await _pickFileForChat(keyboardImagePath: path);
        }
      }
      return null;
    });
  }

  Future<void> _initializeChat() async {
    if (_chatInitializing || !mounted || _dmSessionChanged) return;
    final outbox = ForwardOutbox.capture(context);
    setState(() {
      _chatInitializing = true;
      _chatInitializationFailed = false;
    });
    String cid;
    try {
      final owner = widget.service.currentUserId;
      if (_isDm) await _loadDmBlockRelationship();
      if (!mounted || _dmSessionChanged) return;
      cid = await widget.service.ensureChatId();
      if (!mounted || _dmSessionChanged) return;
      _currentChatIdDm = cid;
      final route = ModalRoute.of(context);
      _leaveActiveChat?.call();
      _leaveActiveChat = ActiveChatTracker.instance.enter(
        cid,
        isCurrentRoute: () =>
            mounted &&
            route?.isCurrent == true &&
            identical(_screenService, widget.service) &&
            owner.isNotEmpty &&
            owner == widget.service.currentUserId &&
            _autoWorkCurrent,
      );
      if (!_draftRestored) {
        await _restoreDraftDm();
        if (!mounted || _dmSessionChanged) return;
        _draftRestored = true;
      }
      await _consumeForwardOutboxIfAny(cid, outbox, fromInitialization: true);
      if (!mounted || _dmSessionChanged) return;
      setState(() => _dmComposerReady = true);
    } catch (e) {
      if (!mounted) return;
      if (_isDm && BlocksApi.isDmBlockedError(e)) {
        setState(() {
          _dmAvailable = false;
          _dmBlockLoaded = true;
        });
        _showDmBlockedSnack();
      } else {
        setState(() => _chatInitializationFailed = true);
        debugPrint('[UnifiedChat] initialization failed: $e');
      }
      return;
    } finally {
      if (mounted) setState(() => _chatInitializing = false);
    }
    // History and receipt failures must not disable an initialized composer.
    try {
      await _initEntryBoundary();
      if (!mounted || _dmSessionChanged) return;
      if (_isDm) await _initDmPeerReadReceipts(cid);
      if (!mounted || _dmSessionChanged) return;
      unawaited(_prefetchOldFilesForDm());
      await _jumpToBottom();
      if (!mounted) return;
      final list = widget.service.currentMessages;
      if (list.isNotEmpty && _chatScroll.atBottom()) {
        unawaited(_markReadSafely(list.last.id));
      }
    } catch (e) {
      debugPrint('[UnifiedChat] optional initialization failed: $e');
    }
  }

  @override
  void dispose() {
    _connection?.removeListener(_onConnectionChanged);
    _quoteHighlightTimer?.cancel();
    _readLifecycle?.dispose();
    _search.dispose();
    DraftRecoveryJournal.changes.removeListener(_onDraftJournalChangedDm);
    if (_initialCachedOnly) {
      _scroll.dispose();
      _ctrl.dispose();
      _composerFocus.dispose();
      super.dispose();
      return;
    }
    _leaveActiveChat?.call();
    try {
      final list = widget.service.currentMessages;
      if (list.isNotEmpty && _autoWorkCurrent && _chatScroll.atBottom()) _markReadSafely(list.last.id);
    } catch (_) {}
    _forceSaveDraftDm();
    _draftOwnerDm?.changes.removeListener(_onDraftOwnerChangedDm);
    _draftWriterDm?.close();
    _seenDebounce?.cancel();
    _unsubscribeDmPeerReadReceipts();
    _scroll.removeListener(_onScroll);
    if (_typingHookAttached) {
      _ctrl.removeListener(_onTyping);
    }
    if (_dmTextHookAttached) {
      _ctrl.removeListener(_onTextChangedDm);
    }
    unawaited(_keyboardChannel.invokeMethod('dispose').catchError((_) {}));
    _keyboardChannel.setMethodCallHandler(null);
    _scroll.dispose();
    _ctrl.dispose();
    _composerFocus.dispose();
    _myTypingOff?.cancel();
    if (const bool.fromEnvironment('CHAT_ATTACHMENT_SESSION_FENCE_QA')) _att.dispose();
    super.dispose();
  }

  String? get _dmPeerId {
    final s = widget.service;
    if (s is DmChatService) return s.peerId;
    return null;
  }

  Future<void> _loadDmBlockRelationship({bool Function()? current}) async {
    final peerId = _dmPeerId;
    if (!_isDm || peerId == null || peerId.isEmpty) {
      if (mounted) {
        setState(() {
          _dmBlockLoaded = true;
          _dmAvailable = true;
          _iBlockedPeer = false;
        });
      }
      return;
    }
    try {
      final rel = await BlocksApi.getBlockRelationship(peerId);
      if (!mounted || current?.call() == false) return;
      setState(() {
        _iBlockedPeer = rel.iBlocked;
        _dmAvailable = rel.dmAvailable;
        _dmBlockLoaded = true;
      });
    } catch (e) {
      debugPrint('[UnifiedChat] get_block_relationship error: $e');
      if (!mounted || current?.call() == false) return;
      setState(() {
        // Fail-open for reading; send path still has server checks.
        _dmBlockLoaded = true;
        _dmAvailable = true;
        _iBlockedPeer = false;
      });
    }
  }

  void _showDmBlockedSnack() {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Личные сообщения недоступны')),
    );
  }

  Future<void> _unblockPeerFromDm() async {
    final peerId = _dmPeerId;
    if (!_isDm ||
        peerId == null ||
        peerId.isEmpty ||
        _blockActionBusy ||
        _chatInitializing) return;
    setState(() => _blockActionBusy = true);
    try {
      await BlocksApi.unblockUser(peerId);
      if (!mounted) return;
      setState(() {
        _iBlockedPeer = false;
        _dmAvailable = true;
        _dmBlockLoaded = true;
      });
      if (!_dmComposerReady) await _initializeChat();
    } catch (e) {
      debugPrint('[UnifiedChat] unblock error: $e');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            BlocksApi.shortErrorMessage(e,
                fallback: 'Не удалось разблокировать'),
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _blockActionBusy = false);
    }
  }

  Future<void> _applyDmBlockedFromServer(bool Function() current) async {
    if (!current()) return;
    await _loadDmBlockRelationship(current: current);
    if (!current()) return;
    if (!_dmAvailable) {
      _att.clear();
      _ctrl.clear();
      setState(() => _replyTo = null);
      _showDmBlockedSnack();
    }
  }

  Future<void> _initDmPeerReadReceipts(String chatId) async {
    final peerId = _dmPeerId;
    if (!_isDm || chatId.isEmpty || peerId == null || peerId.isEmpty) return;

    try {
      final at = await DmApi.getPeerLastReadAt(chatId: chatId, peerId: peerId);
      if (mounted) setState(() => _peerLastReadAt = at);
    } catch (e) {
      if (kDebugMode) {
        debugPrint('[UnifiedChat] peer last_read_at load error: $e');
      }
    }

    _subscribeDmPeerReadReceipts(chatId: chatId, peerId: peerId);
  }

  void _subscribeDmPeerReadReceipts({
    required String chatId,
    required String peerId,
  }) {
    _unsubscribeDmPeerReadReceipts();

    void onPeerReadChange(PostgresChangePayload payload) {
      final row = payload.newRecord;
      final uid = (row['user_id'] ?? '').toString();
      if (uid != peerId) return;
      final raw = row['last_read_at'];
      DateTime? at;
      if (raw is DateTime) {
        at = raw.toUtc();
      } else if (raw is String && raw.isNotEmpty) {
        at = DateTime.tryParse(raw)?.toUtc();
      }
      if (!mounted) return;
      if (_peerLastReadAt == at) return;
      setState(() => _peerLastReadAt = at);
    }

    final filter = PostgresChangeFilter(
      type: PostgresChangeFilterType.eq,
      column: 'chat_id',
      value: chatId,
    );

    _dmPeerReadsChannel = Supabase.instance.client
        .channel('dm:chat_reads:$chatId')
        .onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'chat_reads',
          filter: filter,
          callback: onPeerReadChange,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'chat_reads',
          filter: filter,
          callback: onPeerReadChange,
        )
        .subscribe();
  }

  void _unsubscribeDmPeerReadReceipts() {
    final ch = _dmPeerReadsChannel;
    _dmPeerReadsChannel = null;
    if (ch == null) return;
    try {
      ch.unsubscribe();
    } catch (_) {}
  }

  // ===== DM Draft helpers =====
  void _onTextChangedDm() {
    if (_draftHydratingDm) return;
    if (_editingMessage != null) return;
    if (_isDm) {
      _draftRevisionDm++;
      _saveDraftDmDebounced();
    }
  }

  void _setDraftReply(Message? message) {
    if (_serverUnavailable || _finishEditFirst()) return;
    setState(() => _replyTo = message);
    if (_isDm) {
      _draftRevisionDm++;
      _saveDraftDmDebounced();
    }
  }

  void _saveDraftDmDebounced() {
    _draftSaveTimerDm?.cancel();
    _draftSaveTimerDm = Timer(const Duration(milliseconds: 300), _saveDraftDm);
  }

  Message? _currentReplyDm(Message? saved) {
    if (saved == null || saved.chatId != _currentChatIdDm) return saved;
    return currentChatReply(saved, _visibleHistory.reversed);
  }

  Future<void> _saveDraftDm() async {
    if (_serverUnavailable || (_isDm && !_dmComposerReady)) return;
    if (_currentChatIdDm == null) return;
    final filesData = _att.pending
        .map((f) => {
              'localId': f.localId,
              'path': f.path,
              'name': f.name,
              'mimeType': f.mimeType,
              'size': f.size,
              'isImage': f.isImage,
              'preserveOriginal': f.preserveOriginal,
              'uploadStatus': f.uploadStatus.name,
              'progress': f.progress,
              'uploadedFileId': f.uploadedFileId,
            })
        .toList();
    final held = _draftBeforeEdit;
    _draftWriterDm?.save({
      'text': held?.input.text ?? _ctrl.text,
      'files': filesData,
      'reply': _currentReplyDm(held == null ? _replyTo : held.reply)?.toJson(),
    });
  }

  void _forceSaveDraftDm() {
    _draftSaveTimerDm?.cancel();
    // ignore: discarded_futures
    _saveDraftDm();
  }

  Future<void> _restoreDraftDm() async {
    if (_currentChatIdDm == null) return;
    final seed = _draftSeedDm;
    if (seed == null) throw StateError('Draft owner unavailable');
    await seed.ready.timeout(const Duration(seconds: 3));
    if (!mounted) return;
    final owner = _draftOwnerDm ?? seed.confirm();
    if (owner == null || !owner.canRead) throw StateError('Draft owner unavailable');
    if (!_draftRestored && _draftRevisionDm != 0) {
      throw StateError('Composer changed before draft hydration');
    }
    if (_draftOwnerDm == null) owner.changes.addListener(_onDraftOwnerChangedDm);
    _draftOwnerDm = owner;
    _draftWriterDm ??= AccountDraftWriter(_accountDraftStore, owner, _currentChatIdDm!,
        persistenceAllowed: () => !_serverUnavailable,
        onFailure: () {
          if (mounted) _showSnack('Не удалось сохранить черновик. Попробуйте ещё раз.');
        }, onJournalFailure: () {
          if (mounted) _showSnack('Не удалось сохранить резервный черновик: хранилище заполнено или недоступно.');
        }, onRecoveryChange: () {
          if (mounted && owner.canRead && _currentChatIdDm != null) {
            unawaited(_loadRecoveryDraftsDm(owner, _currentChatIdDm!));
          }
        });
    unawaited(_loadRecoveryDraftsDm(owner, _currentChatIdDm!));
    final beforeRevision = _draftRevisionDm;
    final beforeText = _ctrl.text;
    final beforeFiles = _att.pending.map((f) => f.localId).toList();
    final beforeReply = _replyTo?.id;
    final draft = await _accountDraftStore.read(owner.project, owner.userId,
        _currentChatIdDm!, () => owner.canRead);
    if (!mounted || !owner.canRead) return;
    if (_draftRevisionDm != beforeRevision) throw StateError('Composer changed during draft hydration');
    if (_ctrl.text != beforeText || _replyTo?.id != beforeReply ||
        !listEquals(_att.pending.map((f) => f.localId).toList(), beforeFiles)) return;
    if (draft == null) {
      final hasLegacy = _globalCache.getDraft(_currentChatIdDm!) != null;
      _legacyDraftAvailableDm = hasLegacy && await _accountDraftStore.mayOfferLegacy(
          owner.project, owner.userId, _currentChatIdDm!, () => owner.canRead);
      if (!mounted || !owner.canRead) return;
      if (_draftRevisionDm != beforeRevision) throw StateError('Composer changed during draft hydration');
      return;
    }
    // A crash can occur between saving the outgoing row and retiring its
    // draft. An upload id belongs to one message, never two sends. Keep
    // unrelated edits, even a different file with the very same name.
    final draftFiles = (draft['files'] as List?)?.whereType<Map>().toList();
    if (draftFiles != null && draftFiles.isNotEmpty) {
      final history = ChatMessageCacheStore.messagesSync(
          _currentChatIdDm!, userId: owner.userId);
      for (final message in history.where((m) => m.authorId == owner.userId)) {
        final ids = {
          ...message.outboundFileIds,
          ...?message.attachments?.map((f) => f.id),
        };
        if (ids.isEmpty) continue;
        final removed = draftFiles.where((f) => ids.contains(f['uploadedFileId'])).length;
        if (removed == 0) continue;
        draftFiles.removeWhere((f) => ids.contains(f['uploadedFileId']));
        draft['files'] = draftFiles;
        if (draftFiles.isEmpty && (draft['text'] as String?)?.trim() == message.text.trim() &&
            (draft['reply'] as Map?)?['id'] == message.replyToId) {
          draft['text'] = '';
          draft['reply'] = null;
        }
      }
    }
    _applyAccountDraftDm(draft);
    if (mounted) setState(() {});
  }

  void _applyAccountDraftDm(Map<String, dynamic> draft) {
    final text = draft['text'] is String ? draft['text'] as String : '';
    final filesData = (draft['files'] as List? ?? const [])
        .whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
    _draftHydratingDm = true;
    try {
    final reply = draft['reply'];
    if (reply is Map) {
      try { _replyTo = Message.fromJson(Map<String, dynamic>.from(reply)); } catch (_) {}
    }
    _ctrl.text = text;
    _att.pending
      ..clear()
      ..addAll(filesData.map((m) => LocalAttach(
            localId: m['localId'] as String?,
            path: m['path'] as String? ?? '',
            name: m['name'] as String? ?? '',
            mimeType: m['mimeType'] as String? ?? '',
            size: m['size'] as int? ?? 0,
            isImage: m['isImage'] as bool? ?? false,
            preserveOriginal: m['preserveOriginal'] as bool? ?? true,
            uploadStatus:
                ((m['uploadedFileId'] as String?)?.isNotEmpty ?? false)
                    ? LocalAttachUploadStatus.uploaded
                    : LocalAttachUploadStatus.failed,
            progress:
                ((m['uploadedFileId'] as String?)?.isNotEmpty ?? false) ? 1 : 0,
            errorMessage:
                ((m['uploadedFileId'] as String?)?.isNotEmpty ?? false)
                    ? null
                    : 'Не удалось загрузить',
            uploadedFileId: m['uploadedFileId'] as String?,
          )));
    } finally { _draftHydratingDm = false; }
  }

  Future<void> _importLegacyDraftDm() async {
    final owner = _draftOwnerDm, conversation = _currentChatIdDm;
    if (owner == null || conversation == null || !owner.canRead) return;
    final initialRevision = _draftRevisionDm;
    if (!await _accountDraftStore.mayOfferLegacy(owner.project, owner.userId, conversation,
        () => owner.canRead) || !mounted || !owner.canRead ||
        initialRevision != _draftRevisionDm) return;
    if (_ctrl.text.isNotEmpty || _att.pending.isNotEmpty || _replyTo != null) {
      _showSnack('Сначала сохраните или очистите текущий черновик.');
      return;
    }
    final revision = _draftRevisionDm;
    final prior = await _accountDraftStore.read(owner.project, owner.userId,
        conversation, () => owner.canRead);
    if (!mounted || !owner.canRead || prior != null || revision != _draftRevisionDm ||
        _ctrl.text.isNotEmpty || _att.pending.isNotEmpty || _replyTo != null) return;
    final legacy = _globalCache.getDraft(conversation);
    if (legacy == null) return;
    _applyAccountDraftDm({'text': legacy.$1, 'files': legacy.$2, 'reply': null});
    setState(() => _legacyDraftAvailableDm = false);
    await _saveDraftDm();
  }

  Future<void> _loadRecoveryDraftsDm(DraftSessionOwner owner, String chat) async {
    try {
      final entries = await _recoveryJournalDm.pending(project: owner.project,
          owner: owner.userId, conversation: chat, permitted: () => owner.canRead);
      if (mounted && owner.canRead && _currentChatIdDm == chat) {
        setState(() => _recoveryDraftsDm = entries);
      }
    } catch (_) {}
  }

  void _onDraftOwnerChangedDm() {
    final owner = _draftOwnerDm, chat = _currentChatIdDm;
    if (mounted && owner != null && chat != null && owner.canRead) {
      unawaited(_loadRecoveryDraftsDm(owner, chat));
    }
    if (mounted) setState(() {});
  }

  void _onDraftJournalChangedDm() {
    final owner = _draftOwnerDm, chat = _currentChatIdDm;
    if (mounted && owner != null && chat != null && owner.canRead) {
      unawaited(_loadRecoveryDraftsDm(owner, chat));
    }
  }

  Future<void> _restoreRecoveryDraftDm() async {
    final owner = _draftOwnerDm, chat = _currentChatIdDm;
    if (owner == null || chat == null || !owner.canRead || _recoveryDraftsDm.isEmpty) return;
    if (_ctrl.text.isNotEmpty || _att.pending.isNotEmpty || _replyTo != null) {
      _showSnack('Сначала сохраните или очистите текущий черновик.');
      return;
    }
    final item = _recoveryDraftsDm.first;
    final raw = item['draft'];
    final id = item['operation_id'];
    if (raw is! Map || id is! String) return;
    final revision = _draftRevisionDm;
    final snapshot = Map<String, dynamic>.from(raw);
    final saved = await _accountDraftStore.write(owner.project, owner.userId,
        chat, snapshot, () => owner.canSave);
    if (!saved || !mounted || !owner.canRead || revision != _draftRevisionDm ||
        _ctrl.text.isNotEmpty || _att.pending.isNotEmpty || _replyTo != null) return;
    _applyAccountDraftDm(snapshot);
    setState(() {});
    await _recoveryJournalDm.markResolved(project: owner.project, owner: owner.userId,
        conversation: chat, operationId: id, permitted: () => owner.canSave);
    if (mounted && owner.canRead) await _loadRecoveryDraftsDm(owner, chat);
  }

  Future<void> _clearDraftDm() async {
    if (_ctrl.text.isNotEmpty || _att.pending.isNotEmpty || _replyTo != null) {
      await _saveDraftDm();
      return;
    }
    _draftWriterDm?.save({'text': '', 'files': [], 'reply': null});
  }

  Future<void> _prefetchOldFilesForDm() async {
    await _runAutoWork((current) async { try {
      final chatId = await widget.service.ensureChatId();
      if (!current()) return;
      final rows = await Supabase.instance.client
          .from('messages')
          .select('id, file_id')
          .eq('chat_id', chatId)
          .eq('msg_type', 'file')
          .not('file_id', 'is', null);

      if (!current()) return;

      for (final row in rows) {
        if (!current()) return;
        final fileId = row['file_id'] as String;
        final cached = _globalCache.getFile(fileId);
        if (cached != null) continue;

        final fileRow = await Supabase.instance.client
            .from('chat_files')
            .select('*')
            .eq('id', fileId)
            .eq('is_deleted', false)
            .maybeSingle();

        if (!current()) return;
        if (fileRow == null) continue;
        final chatFile = ChatFile.fromJson(fileRow);
        await _globalCache.cacheFile(fileId, chatFile);
        if (!current()) return;
      }
    } catch (_) {} });
  }

  Future<void> _initEntryBoundary() async {
    try {
      final unread = await widget.service.getUnreadMeta();
      DateTime? entry; // граница "видел до"
      bool showBadge = false; // показывать ли чип

      final count = (unread['unread_count'] ?? unread['count'] ?? 0) as int;
      final firstId = (unread['first_unread_id'] ?? '') as String?;
      final raw = unread['last_read_at'];

      DateTime? lastReadAt;
      if (raw is DateTime) {
        lastReadAt = raw.toUtc();
      } else if (raw is String && raw.isNotEmpty) {
        lastReadAt = DateTime.tryParse(raw)?.toUtc();
      }

      if (count > 0) {
        showBadge = true;
        if (lastReadAt != null) {
          entry = lastReadAt;
        } else if (firstId != null && firstId.isNotEmpty) {
          final list = widget.service.currentMessages;
          final idx = list.indexWhere((m) => m.id == firstId);
          if (idx >= 0) {
            entry =
                list[idx].at.toUtc().subtract(const Duration(microseconds: 1));
          } else if (list.isNotEmpty) {
            entry =
                list.first.at.toUtc().subtract(const Duration(microseconds: 1));
          }
        }
      }

      if (!mounted) return;
      setState(() {
        _entrySeenAt = entry;
        _showEntryNewBadge = showBadge;
      });
    } catch (_) {}
  }

  // ---------- Forward Outbox ----------
  Future<void> _consumeForwardOutboxIfAny(String chatId, ForwardOutboxSession? outbox, {String? expectedExistingDraft, bool fromInitialization = false}) async {
    final uid=ChatFileAccess.userId, epoch=ChatFileAccess.generation;
    if (outbox == null || !outbox.isCurrent) return;
    if (_durableForwards) {
      bool currentTarget() => mounted && outbox.isCurrent && uid != null &&
          uid == ChatFileAccess.userId && epoch == ChatFileAccess.generation &&
          _currentChatIdDm == chatId;
      // Block sends until the durable slot has been inspected. Unknown results
      // must never be re-sent automatically after a restart.
      _durableBlocked = true;
      _legacyTextScope = null;
      _legacyTextOutbox = null;
      try {
        final durable = await ForwardOutboxHost.durable(context);
        if (!currentTarget()) return;
        final sentOperations = await outbox.terminalOperationsForChat(durable, chatId);
        if (!currentTarget()) return;
        if (_att.pending.any((file) => isTerminalForwardSentinel(file, sentOperations))) {
          _att.forgetConfirmedSent((file) => isTerminalForwardSentinel(file, sentOperations));
        }
        var receipt = await outbox.claimDurableForChat(chatId, durable);
        if (!currentTarget()) return;
        if (receipt == null) { _durableBlocked = false; return; }
        _durableOutbox = durable;
        _durableReceipt = receipt;
        if (receipt.state == DurableForwardState.sent) {
          await durable.acknowledgeSent(receipt);
          if (currentTarget() && identical(_durableReceipt, receipt)) {
            _att.forgetConfirmedSent((file) => isTerminalForwardSentinel(file, {receipt!.operation}));
            _durableReceipt = null;
            _durableBlocked = false;
          }
          return;
        }
        if (receipt.state == DurableForwardState.sendingUnknown || receipt.state == DurableForwardState.preparingUnknown) {
          final sending = receipt.state == DurableForwardState.sendingUnknown;
          final action = await showDialog<String>(context: context, builder: (dialogContext) => AlertDialog(
            title: Text(sending ? 'Отправка не подтверждена' : 'Подготовка прервана'),
            content: Column(mainAxisSize: MainAxisSize.min, children: [
              DurableForwardPendingNotice(upload: !sending),
              const SizedBox(height: 12),
              Text(sending ? 'Проверьте чат. При повторной отправке сообщение может появиться дважды.' : 'Ранее загруженные файлы могли остаться на сервере.'),
            ]),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dialogContext, 'check'), child: const Text('Проверить чат')),
              TextButton(onPressed: () => Navigator.pop(dialogContext, 'cancel'), child: const Text('Удалить пересылку')),
              if (!sending) TextButton(onPressed: () => Navigator.pop(dialogContext, 'retry'), child: const Text('Повторить')),
            ],
          ));
          if (!currentTarget()) return;
          if (action == 'cancel') {
            final confirmed = await showDialog<bool>(context: context, builder: (dialogContext) => AlertDialog(
              title: const Text('Удалить сохранённую пересылку?'),
              content: Text(sending ? 'Сообщение уже могло быть отправлено. Запись о пересылке будет удалена с устройства.' : 'Загруженные ранее файлы могут остаться на сервере.'),
              actions: [TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Назад')),
                TextButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('Удалить'))],
            ));
            if (confirmed != true || !currentTarget()) return;
            if (!identical(_durableReceipt, receipt)) return;
            final generation = _forwardPreparationGeneration;
            final staged = _stagedForward, attached = _forwardPackageAttached;
            final selected = List<String>.of(_forwardSelectedIds);
            final stagedIds = List<String>.of(_stagedForwardFileIds);
            final requiredIds = Set<String>.of(_requiredForwardFileIds);
            await durable.cancelByUser(receipt);
            await widget.debugAfterDurableCancel?.call();
            if (!currentTarget()) return;
            _att.forgetConfirmedSent((file) => isTerminalForwardSentinel(file, {receipt!.operation}));
            if (identical(_durableReceipt, receipt)) {
              _durableReceipt = null;
              _durableBlocked = false;
            }
            if (_forwardPreparationGeneration == generation && identical(_stagedForward, staged) &&
                _forwardPackageAttached == attached && listEquals(_forwardSelectedIds, selected) &&
                listEquals(_stagedForwardFileIds, stagedIds) && setEquals(_requiredForwardFileIds, requiredIds)) {
              setState(() {
                _forwardPackageAttached = false;
                _stagedForward = null;
                _forwardSelectedIds.clear();
                _stagedForwardFileIds.clear();
                _requiredForwardFileIds.clear();
              });
            }
          } else if (action == 'retry' && !sending) {
            await durable.retryPreparationByUser(receipt);
            if (currentTarget()) await _consumeForwardOutboxIfAny(chatId, outbox);
          }
          return;
        }
        bool composerAvailable() => (_ctrl.text.isEmpty ||
            (expectedExistingDraft != null && _ctrl.text == expectedExistingDraft &&
             expectedExistingDraft == (ForwardPayload.tryParse(receipt!.source)?.caption ?? ''))) &&
            _att.pending.isEmpty && _replyTo == null && !_forwardPackageAttached;
        if (!composerAvailable()) {
          _showSnack('Сохранённая пересылка ожидает: сначала завершите текущий черновик.');
          return;
        }
        bool Function()? sourceTicket;
        if (receipt.state == DurableForwardState.reservedUnverified || receipt.state == DurableForwardState.queued) {
          sourceTicket = receipt.state == DurableForwardState.queued
              ? outbox.consumeAutoApproval(durable, receipt) : null;
          if (sourceTicket == null) {
            final source = ForwardPayload.tryParse(receipt.source);
            if (source == null) throw const FormatException('Invalid forward');
            final approved = await confirmReadyForward(context, source, actionLabel: 'Подготовить');
            if (!approved || !currentTarget()) return;
          }
          if (receipt.state == DurableForwardState.reservedUnverified) {
            receipt = await durable.confirmReservation(receipt);
            if (!currentTarget()) return;
            _durableReceipt = receipt;
          }
        }
        if (receipt.state == DurableForwardState.ready) {
          final payload = ForwardPayload.tryParse(receipt.prepared ?? '');
          final preparedIds = receipt.preparedIds;
          if (payload == null || preparedIds == null) throw const FormatException('Invalid forward');
          final approved = await confirmReadyForward(context, payload);
          if (!approved || !currentTarget() || !identical(_durableReceipt, receipt)) return;
          if (!composerAvailable()) {
            _showSnack('Черновик изменился. Сохранённая пересылка ожидает проверки.');
            return;
          }
          if (!_att.pending.any((x) => x.path == '__FG__')) {
            _att.pending.add(LocalAttach(localId: 'durable-forward:${receipt.operation}', path: '__FG__', name: 'forward.json', mimeType: 'application/x-forward-group', size: 0, isImage: false));
          }
          setState(() {
            _stagedForward = payload;
            _forwardPackageAttached = true;
            _requiredForwardFileIds..clear()..addAll(preparedIds);
            _stagedForwardFileIds..clear()..addAll(preparedIds);
            _durableBlocked = false;
          });
          return;
        }
        final payload = ForwardPayload.tryParse(receipt.source);
        if (payload == null) throw const FormatException('Invalid forward');
        final preparing = await durable.markPreparing(receipt);
        if (!currentTarget()) return;
        _durableReceipt = preparing;
        if ((sourceTicket != null && !sourceTicket()) || _currentChatIdDm != chatId || !composerAvailable()) {
          _showSnack('Черновик изменился. Сохранённая пересылка ожидает проверки.');
          return;
        }
        await _stageForwardPayload(payload, receipt.sourceUrls, receipt.sourceIds, chatId, durablePreparation: true, sourceTicket: sourceTicket);
      } on LegacyForwardProvenanceUnknown {
        final binding = ChatFileAccess.currentSessionBinding;
        if (currentTarget() && binding != null) {
          _legacyTextScope = (uid!, epoch, chatId, binding);
          _legacyTextOutbox = outbox;
          _showSnack('Старая пересылка сохранена. Её происхождение не подтверждено.');
        }
      } catch (_) {
        if (currentTarget()) _showSnack('Пересылка сохранена, но пока недоступна.');
      }
      return;
    }
    ForwardOutboxData? data;
    try {
      data = await outbox.tryTakeForChat(chatId,
          requireQaHandoff: qaNoAutomaticWrites && fromInitialization);
    } catch (_) {
      if (outbox.isCurrent) _showSnack('Не удалось открыть сохранённую пересылку.');
      return;
    }
    if (data == null || !mounted || !outbox.isCurrent || uid!=ChatFileAccess.userId || epoch!=ChatFileAccess.generation) return;
    final raw = data.text ?? '';
    if (!ForwardPayload.isForwardText(raw)) return;
    final payload = ForwardPayload.tryParse(raw);
    if (payload == null) return;
    await _stageForwardPayload(payload, data.fileUrls, data.fileIds, chatId);
  }

  Future<void> _stageForwardPayload(ForwardPayload payload,
      List<String> fileUrls, List<String> fileIds, String chatId, {bool durablePreparation = false, bool Function()? sourceTicket}) async {
    final uid=ChatFileAccess.userId, epoch=ChatFileAccess.generation;
    bool sameSession() {
      try {
        return uid!=null && uid==ChatFileAccess.userId && epoch==ChatFileAccess.generation &&
            (!durablePreparation || _currentChatIdDm == chatId) && (sourceTicket?.call() ?? true);
      } catch (_) { return false; }
    }
    if (!mounted || !sameSession()) return;
    if (!forwardSourceReferencesComplete(payload, fileIds)) {
      throw const FormatException('Не все вложения готовы к пересылке.');
    }
    _requiredForwardFileIds.clear();

    // Existing file rows belong to the original message; even in this chat
    // the send RPC only accepts newly uploaded, unattached rows.
    final sameChat = !durablePreparation && payload.fromChatId == chatId;

    if (!_att.pending.any((x) => x.path == '__FG__')) {
      _att.pending.add(LocalAttach(
        localId: durablePreparation && _durableReceipt != null
            ? 'durable-forward:${_durableReceipt!.operation}' : null,
        path: '__FG__',
        name: 'forward.json',
        mimeType: 'application/x-forward-group',
        size: 0,
        isImage: false,
      ));
    }

    if ((payload.caption ?? '').isNotEmpty) {
      _ctrl.text = payload.caption!;
      _ctrl.selection = TextSelection.fromPosition(
        TextPosition(offset: _ctrl.text.length),
      );
    } else {
      _ctrl.clear();
    }

    if (sameChat) {
      setState(() {
        _forwardPackageAttached = true;
        _stagedForward = null;
        _forwardSelectedIds
          ..clear()
          ..addAll(payload.items.map((e) => e.messageId));
        _stagedForwardFileIds.clear();
      });
      return;
    }

    final preparation = ++_forwardPreparationGeneration;
    setState(() {
      _forwardPackageAttached = true;
      _stagedForward = payload;
      _forwardSelectedIds.clear();
      _stagedForwardFileIds.clear();
      _preparingForward = true;
      _forwardPreparationFailed = false;
    });
    try {
      final refs = {for (final ref in payload.allFiles()) ref.url:ref};
      final urls = {...fileUrls.where((u)=>u.isNotEmpty), ...refs.keys};
      final copies = <String,ForwardFileRef>{};
      for (final url in urls) {
        if (!mounted || !sameSession() || preparation != _forwardPreparationGeneration) return;
        final copyOverride = widget.debugCopyForwardFile;
        if (copyOverride != null) {
          final source = refs[url];
          if (source == null) throw StateError('Missing source file');
          final copied = await copyOverride(source, chatId);
          if (!mounted || !sameSession() || preparation != _forwardPreparationGeneration) return;
          copies[url] = copied;
          continue;
        }
        final tmp = await _downloadToTemp(url);
        if (!mounted || !sameSession() || preparation != _forwardPreparationGeneration) { await ChatFileAccess.releaseForwardTemp(tmp.path); return; }
        final size=await tmp.length();
        if (!mounted || !sameSession() || preparation != _forwardPreparationGeneration) { await ChatFileAccess.releaseForwardTemp(tmp.path); return; }
        final source = refs[url];
        final attach = LocalAttach(path:tmp.path,
          name:source?.name ?? tmp.path.split(RegExp(r'[\\/]')).last,
          mimeType:source?.type ?? _guessMime(tmp.path),size:size,
          isImage:source?.type.startsWith('image/') ?? _isImagePath(tmp.path),
          preserveOriginal:true);
        if (!_att.add(attach)) { await ChatFileAccess.releaseForwardTemp(tmp.path); throw StateError('Слишком много вложений для одной пересылки.'); }
        await _att.upload(attach,chatId:chatId);
        if (!mounted || !sameSession() || preparation != _forwardPreparationGeneration) return;
        final ready = _att.pending.where((f)=>f.localId==attach.localId).firstOrNull;
        if (ready?.uploadedFileId == null) throw StateError('Не удалось подготовить вложение.');
        final row = await Supabase.instance.client.from('chat_files').select().eq('id',ready!.uploadedFileId!).single();
        if (!mounted || !sameSession() || preparation != _forwardPreparationGeneration) return;
        final copied = ChatFile.fromJson(row);
        copies[url] = ForwardFileRef(id:copied.id,url:copied.fileUrl,
            name:copied.fileName,type:copied.fileType,size:copied.fileSize);
      }
      if (mounted && sameSession() && preparation == _forwardPreparationGeneration) {
        final preparedIds = copies.values.map((file) => file.id).toList();
        if (preparedIds.any((id) => id == null || id.trim().isEmpty)) {
          throw StateError('Не все вложения готовы к пересылке.');
        }
        final preparedPayload = payload.withCopiedFiles(copies);
        if (durablePreparation) {
          final durable = _durableOutbox, receipt = _durableReceipt;
          if (durable == null || receipt == null) throw StateError('Forward unavailable');
          final confirmed = await durable.markReady(receipt, prepared: preparedPayload.encodeForText(), preparedIds: preparedIds.cast<String>(), uploadedIdsBySource: copies.map((key, value) => MapEntry(key, value.id!)));
          if (!mounted || !sameSession() || preparation != _forwardPreparationGeneration) return;
          _durableReceipt = confirmed;
          _durableBlocked = false;
        }
        setState(() {
          _requiredForwardFileIds
            ..clear()
            ..addAll(preparedIds.cast<String>());
          _stagedForwardFileIds
            ..clear()
            ..addAll(preparedIds.cast<String>());
          _stagedForward = preparedPayload;
        });
      }
    } catch (_) {
      if (mounted && sameSession() && preparation == _forwardPreparationGeneration) {
        setState(() => _forwardPreparationFailed = true);
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content:Text('Не удалось подготовить все вложения. Отмените пересылку и повторите.')));
      }
    } finally {
      if (mounted && sameSession() && preparation == _forwardPreparationGeneration) setState(() => _preparingForward=false);
    }
  }

  Future<File> _downloadToTemp(String url) => ChatFileAccess.forwardTemp(url);

  // ---------- Forward helpers ----------
  Future<List<String>> _waitUploads(List<String> paths,
      {int tries = 40}) async {
    var left = tries;
    while (left-- > 0) {
      final ready = <String>[];
      for (final p in paths) {
        final f = _att.pending.firstWhere(
          (x) => x.path == p,
          orElse: () => LocalAttach(
              path: '', name: '', mimeType: '', size: 0, isImage: false),
        );
        if ((f.path?.isNotEmpty ?? false) && f.uploadedFileId != null) {
          ready.add(f.uploadedFileId!);
        }
      }
      if (ready.length == paths.length) return ready;
      await Future.delayed(const Duration(milliseconds: 200));
    }
    return const [];
  }

  Future<void> _sendForwardHere(ForwardPayload payload, List<String> _) async {
    if (!mounted || _serverUnavailable) return;
    final replyId = _replyTo?.id;

    await widget.service.sendText(
      payload.encodeForText(),
      replyToId: replyId,
    );

    _att.clear();
    _ctrl.clear();
    setState(() {
      _replyTo = null;
      _forwardPackageAttached = false;
      _forwardPreparationGeneration++;
      _preparingForward = false;
      _forwardPreparationFailed = false;
      _stagedForward = null;
    });
    FocusScope.of(context).unfocus();
    await _clearDraftDm();
  }

  Future<void> _startForwardSelection(List<Message> selected, {VoidCallback? onPrepared}) async {
    if (selected.isEmpty || _finishEditFirst()) return;
    if (completeForwardSelection(
            selected.map((message) => message.id).toList(), selected) ==
        null) {
      if (mounted) {
        _showSnack('Часть сообщений или вложений ещё недоступна. Дождитесь загрузки и попробуйте снова.');
      }
      return;
    }
    final outbox = ForwardOutbox.capture(context);
    if (outbox == null) return;
    final selectionSnapshot = ForwardSelectionSnapshot(selected);
    final sourceChat = _currentChatIdDm;
    final initialCaption = _ctrl.text;
    bool selectionCurrent() => mounted && outbox.isCurrent && (!_isDm || _currentChatIdDm == sourceChat) && selectionSnapshot.matches(widget.service.currentMessages);
    if (!selectionCurrent()) return;
    final initialSelection = Set<String>.of(_selectedIds);
    void preserveNewSelection() {
      if (selectionCurrent() && _selectedIds.length == initialSelection.length && _selectedIds.containsAll(initialSelection)) onPrepared?.call();
    }

    final items = <ForwardItem>[];
    final fileUrls = <String>[];
    final fileIds = <String>[];
    for (final m in selected..sort((a, b) => a.at.compareTo(b.at))) {
      final files = <ForwardFileRef>[];
      for (final f in (m.attachments ?? const <ChatFile>[])) {
        final url = (f.fileUrl ?? '');
        if (url.isNotEmpty) {
          files.add(ForwardFileRef(
              id: f.id,
              url: url,
              name: f.fileName,
              type: f.fileType,
              size: f.fileSize));
          fileUrls.add(url);
        }
        if (f.id.isNotEmpty) {
          fileIds.add(f.id);
        }
      }
      items.add(ForwardItem(
        messageId: m.id,
        authorId: m.authorId,
        authorName: m.authorName,
        authorAvatarUrl: m.authorAvatarUrl,
        at: m.at,
        text: m.text.trim(),
        files: files,
      ));
    }

    final fromChatId = await widget.service.ensureChatId();
    if (!selectionCurrent() || (_isDm && fromChatId != sourceChat)) return;
    final caption = initialCaption.trim().isEmpty ? null : initialCaption.trim();
    final payload =
        ForwardPayload(fromChatId: fromChatId, caption: caption, items: items);

    final uniqueFileUrls = fileUrls.where((u) => u.isNotEmpty).toSet().toList();
    final uniqueFileIds = fileIds.where((id) => id.isNotEmpty).toSet().toList();

    if (!selectionCurrent()) return;
    final target = await (widget.debugPickForwardTarget?.call(context, () => outbox.isCurrent) ??
        pickForwardTarget(context, isCurrent: () => outbox.isCurrent));
    if (target == null || !selectionCurrent()) return;

    final targetChatId = await _resolveForwardTargetChatId(target);
    if (!selectionCurrent()) return;
    if (_durableForwards && targetChatId == fromChatId) {
      try {
        final durable = await ForwardOutboxHost.durable(context);
        if (!selectionCurrent()) return;
        final saved = await completeForwardHandoff(
            prepare: () => outbox.putDurableForChat(durable, chatId: targetChatId,
                text: payload.encodeForText(), fileUrls: uniqueFileUrls,
                fileIds: uniqueFileIds, isSourceCurrent: selectionCurrent),
            isCurrent: selectionCurrent, onPrepared: preserveNewSelection);
        if (!saved || !selectionCurrent()) return;
        await _consumeForwardOutboxIfAny(targetChatId, outbox, expectedExistingDraft: initialCaption);
      } catch (_) {
        if (mounted && outbox.isCurrent) _showSnack('Не удалось сохранить пересылку. Выбор сохранён.');
      }
      return;
    }
    if (targetChatId == fromChatId) {
      // Всегда staged-чип, не вставляем сырой FG-текст
      await completeForwardHandoff(
          prepare: () => _stageForwardPayload(payload, uniqueFileUrls, uniqueFileIds, targetChatId),
          isCurrent: selectionCurrent, onPrepared: preserveNewSelection);
    } else {
      try {
        final ready = await completeForwardHandoff(
          prepare: () async {
            if (_durableForwards) {
              final durable = await ForwardOutboxHost.durable(context);
              if (!selectionCurrent()) throw StateError('Forward selection changed');
              await outbox.putDurableForChat(durable, chatId: targetChatId,
                  text: payload.encodeForText(), fileUrls: uniqueFileUrls, fileIds: uniqueFileIds,
                  isSourceCurrent: selectionCurrent);
            } else {
              await outbox.putForChat(chatId: targetChatId, text: payload.encodeForText(),
                  fileUrls: uniqueFileUrls, fileIds: uniqueFileIds, isSourceCurrent: selectionCurrent);
            }
          },
          isCurrent: selectionCurrent, onPrepared: preserveNewSelection);
        if (!ready) return;
      } catch (_) {
        if (outbox.isCurrent) _showSnack('Не удалось сохранить пересылку. Попробуйте ещё раз.');
        return;
      }
      if (!selectionCurrent()) return;
      await target.open(context);
    }
  }

  String _guessMime(String path) {
    final p = path.toLowerCase();
    if (p.endsWith('.jpg') || p.endsWith('.jpeg')) return 'image/jpeg';
    if (p.endsWith('.png')) return 'image/png';
    if (p.endsWith('.gif')) return 'image/gif';
    if (p.endsWith('.pdf')) return 'application/pdf';
    return 'application/octet-stream';
  }

  bool _isImagePath(String path) {
    final p = path.toLowerCase();
    return p.endsWith('.jpg') ||
        p.endsWith('.jpeg') ||
        p.endsWith('.png') ||
        p.endsWith('.gif') ||
        p.endsWith('.webp');
  }

  String? _forwardComposerPreview() => _stagedForward?.composerPreview();

  Future<void> _cancelDurableForward() async {
    if (_isSending) return;
    final durable = _durableOutbox, receipt = _durableReceipt;
    if (durable == null || receipt == null) return;
    final uid = ChatFileAccess.userId, epoch = ChatFileAccess.generation, chatId = _currentChatIdDm;
    bool sameTarget() => mounted && uid != null && chatId != null &&
        uid == ChatFileAccess.userId && epoch == ChatFileAccess.generation &&
        _currentChatIdDm == chatId;
    bool current() => sameTarget() && identical(receipt, _durableReceipt);
    final confirmed = await showDialog<bool>(context: context, builder: (dialogContext) => AlertDialog(
      title: const Text('Удалить сохранённую пересылку?'),
      content: const Text('Загруженные файлы могут остаться на сервере.'),
      actions: [TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Назад')),
        TextButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('Удалить'))],
    ));
    if (confirmed != true || !current()) return;
    _forwardPreparationGeneration++;
    final cancellationGeneration = _forwardPreparationGeneration;
    final staged = _stagedForward;
    final attached = _forwardPackageAttached;
    final selected = List<String>.of(_forwardSelectedIds);
    final stagedIds = List<String>.of(_stagedForwardFileIds);
    final requiredIds = Set<String>.of(_requiredForwardFileIds);
    _durableBlocked = true;
    try {
      await durable.cancelByUser(receipt);
      await widget.debugAfterDurableCancel?.call();
      if (!sameTarget()) return;
      setState(() {
        if (identical(receipt, _durableReceipt)) {
          _durableReceipt = null;
          _durableBlocked = false;
        }
        _att.pending.removeWhere((file) => isTerminalForwardSentinel(file, {receipt.operation}));
        if (_forwardPreparationGeneration == cancellationGeneration &&
            identical(_stagedForward, staged) && _forwardPackageAttached == attached &&
            listEquals(_forwardSelectedIds, selected) && listEquals(_stagedForwardFileIds, stagedIds) &&
            setEquals(_requiredForwardFileIds, requiredIds)) {
          _forwardPackageAttached = false;
          _preparingForward = false;
          _forwardPreparationFailed = false;
          _stagedForward = null;
          _forwardSelectedIds.clear();
          _stagedForwardFileIds.clear();
          _requiredForwardFileIds.clear();
        }
      });
    } catch (_) {
      if (current()) _showSnack('Не удалось удалить пересылку. Данные сохранены.');
    }
  }

  Future<String> _resolveForwardTargetChatId(ForwardTarget target) async {
    final id = target.chatId.trim();
    if (id.startsWith('dm_') && id.length > 3) {
      return DmApi.getOrCreateChatId(peerId: id.substring(3));
    }
    if (id.startsWith('team_') && id.length > 5) {
      final row = await Supabase.instance.client
          .from('chats')
          .select('id')
          .eq('team_id', id.substring(5))
          .eq('type', 'team_main')
          .limit(1)
          .maybeSingle();
      return (row?['id'] ?? '').toString();
    }
    return id;
  }

  Future<void> _sendForwardPayloadToTarget(
    ForwardTarget target,
    ForwardPayload payload,
  ) async {
    final chatId = await _resolveForwardTargetChatId(target);
    if (chatId.isEmpty) {
      throw StateError('Не удалось определить чат для пересылки');
    }
    await DmApi.sendText(
      chatId: chatId,
      text: payload.encodeForText(),
    );
  }

  // ---------- Scroll / Read ----------
  void _onScroll() {
    final show = !_chatScroll.atBottom();
    if (show != _showJump) {
      _showJump = show;
      if (mounted) setState(() {});
    }
    if (!_search.isSearching && _isNearHistoryTop()) {
      _loadOlderMessages();
    }
    if (_chatScroll.atBottom()) {
      final list = widget.service.currentMessages;
      if (list.isNotEmpty) {
        final last = list.last;
        _markReadSafely(last.id);
      }
    }
  }

  bool _isNearHistoryTop() {
    if (!_scroll.hasClients ||
        !_hasMoreOlderMessages ||
        _loadingOlderMessages) {
      return false;
    }
    final position = _scroll.position;
    return position.pixels >= position.maxScrollExtent - 240;
  }

  Future<bool> _loadOlderMessages({bool fromSearch = false}) async {
    if (_loadingOlderMessages || !_hasMoreOlderMessages) return true;
    final service = widget.service;
    final list = service.currentMessages.where((m) => !m.isLocal);
    if (list.isEmpty) return true;
    final oldest = list.reduce((a, b) {
      final byTime = a.at.compareTo(b.at);
      return byTime < 0 || (byTime == 0 && a.id.compareTo(b.id) < 0) ? a : b;
    });
    final anchor = fromSearch ? null : _chatScroll.capturePrependAnchor();
    _loadingOlderMessages = true;
    if (mounted) setState(() {});

    try {
      await service.loadOlderMessages(before: oldest, limit: 50);
      if (!mounted || !identical(widget.service, service)) return false;
      _hasMoreOlderMessages = service.messagesViewState.hasMoreBefore;
      if (!_search.isSearching) await _chatScroll.restorePrependAnchor(anchor);
      return true;
    } catch (_) {
      // Network/RPC failure: keep hasMore so scroll can retry.
      return false;
    } finally {
      _loadingOlderMessages = false;
      if (mounted) setState(() {});
    }
  }

  Future<void> _showQuotedMessage(String id) async {
    final request = ++_quoteRequest;
    final chat = _currentChatIdDm;
    final owner = widget.service.currentUserId;
    bool current() => mounted && request == _quoteRequest &&
        chat == _currentChatIdDm && owner == widget.service.currentUserId;
    await _chatScroll.scrollToMessage(id,
        orderedIds: widget.service.currentMessages.map((m) => m.id).toList(),
        isCurrent: current);
    if (!current() ||
        _messageKeys[id]?.currentContext == null) return;
    _quoteHighlightTimer?.cancel();
    setState(() => _quotedMessageId = id);
    _quoteHighlightTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _quotedMessageId = null);
    });
  }

  void _onTyping() {
    _typingUsers.add('Вы');
    _myTypingOff?.cancel();
    _myTypingOff = Timer(const Duration(seconds: 2), () {
      if (!mounted) return;
      _typingUsers.remove('Вы');
    });
  }

  void _scheduleSeenCheck() {
    _seenDebounce?.cancel();
    _seenDebounce =
        Timer(const Duration(milliseconds: 150), _markLastSeenIfNeeded);
  }

  Future<void> _markLastSeenIfNeeded() async {
    if (!mounted || !_chatRouteCurrent || _serverUnavailable ||
        !identical(_screenService, widget.service) ||
        _draftSeedDm?.matchesCurrentIdentity == false) return;
    final list = widget.service.currentMessages;
    if (list.isEmpty) return;
    final last = list.last;
    if (_lastRenderedLastId != last.id || !_chatScroll.showsLatest(last.id)) return;
    await _markReadSafely(last.id);
  }

  Future<void> _markReadSafely(String lastId) async {
    if (qaNoAutomaticWrites || _serverUnavailable) return;
    if (lastId.isEmpty || lastId.startsWith('local_')) return;
    await _runAutoWork((allowed) async {
      try {
        final chat = _currentChatIdDm;
        final owner = captureChatReadOwner(context);
        final service = widget.service;
        final message = service.currentMessages.lastOrNull;
        if (chat == null || chat.isEmpty || owner == null ||
            message == null || message.id != lastId) return;
        final route = ModalRoute.of(context);
        bool current() => mounted && !_serverUnavailable && allowed() && owner.current() &&
            identical(widget.service, service) && _currentChatIdDm == chat &&
            (route?.isCurrent ?? true);
        await _readProgress.mark(scope: (owner.session, chat), messageId: lastId,
            current: current, markCursor: () => service.markRead(lastId),
            syncNotifications: () => AppNotificationsApi().markReadForChat(chat,
                through: (messageId: lastId, at: message.at), isCurrent: current));
      } catch (_) {
        if (kDebugMode) debugPrint('[UnifiedChat] read sync pending');
      }
    });
  }

  Future<void> _jumpToBottom() async {
    await _chatScroll.jumpToBottom();
  }

  bool _canDelete(Message m) {
    final uid = widget.service.currentUserId;
    if (uid.isEmpty || m.authorId != uid) return false;
    return DateTime.now().difference(m.at) <= const Duration(hours: 12);
  }

  void _setSelecting(bool value) {
    if (_selecting == value) return;
    _chatScroll.keepVisibleMessage(() {
      setState(() => _selecting = value);
    });
  }

  void _exitSelection() {
    _selectedIds.clear();
    _setSelecting(false);
  }

  List<Message> _selectedMessagesFrom(List<Message> list) {
    final selected = list.where((m) => _selectedIds.contains(m.id)).toList()
      ..sort((a, b) => a.at.compareTo(b.at));
    return selected;
  }

  Future<void> _copySelectedMessages(List<Message> selected) async {
    if (selected.isEmpty) {
      _showSnack('Нечего копировать');
      return;
    }
    if (selected.length == 1) {
      try {
        await ca.ChatActions.copyMessageToClipboard(selected.first);
        _showSnack('Скопировано');
      } catch (_) {
        _showSnack('Не удалось скопировать');
      }
      return;
    }
    final text = selected
        .map(ca.ChatActions.copyTextForMessage)
        .where((t) => t.isNotEmpty)
        .join('\n\n');
    if (text.isEmpty) {
      _showSnack('Нечего копировать');
      return;
    }
    await services.Clipboard.setData(services.ClipboardData(text: text));
    _showSnack('Скопировано');
  }

  Future<void> _deleteSelectedMessages(List<Message> selected) async {
    final deletable = selected.where(_canDelete).toList();
    if (deletable.isEmpty) {
      _showSnack(
        'Удалить можно только свои сообщения не старше 12 часов',
      );
      return;
    }

    final count = deletable.length;
    final skipped = selected.length - count;
    final guard = ChatDialogGuard.capture(context);
    if (!guard.isCurrent) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        return guard.wrap(AlertDialog(
          title: Text(count == 1 ? 'Удалить сообщение?' : 'Удалить сообщения?'),
          content: Text(
            skipped > 0
                ? 'Будет удалено $count из ${selected.length}. Остальные нельзя удалить.'
                : (count == 1
                    ? 'Сообщение будет удалено для всех.'
                    : 'Будет удалено сообщений: $count.'),
          ),
          actions: [
            TextButton(
              onPressed: () => guard.close(ctx, false),
              child: const Text('Отмена'),
            ),
            TextButton(
              onPressed: () => guard.close(ctx, true),
              style: TextButton.styleFrom(foregroundColor: cs.error),
              child: const Text('Удалить'),
            ),
          ],
        ));
      },
    );
    if (!guard.isCurrent || confirmed != true || !mounted || _serverUnavailable) return;

    for (final m in deletable) {
      if (!mounted || !guard.isCurrent || _serverUnavailable) return;
      try {
        await widget.service.deleteMessage(m.id);
      } catch (_) {
        if (!mounted || !guard.isCurrent) return;
        _showSnack('Не удалось удалить сообщение');
        return;
      }
    }
    if (!mounted || !guard.isCurrent) return;
    _exitSelection();
  }

  Future<void> _forwardSelectedMessages(List<Message> selected) async {
    if (selected.isEmpty) return;
    await _startForwardSelection(selected, onPrepared: _exitSelection);
  }

  bool _canCopySelected(List<Message> selected) {
    if (selected.isEmpty) return false;
    if (selected.any((m) => ca.ChatActions.copyTextForMessage(m).isNotEmpty)) {
      return true;
    }
    if (selected.length == 1 &&
        (selected.first.attachments?.isNotEmpty ?? false)) {
      return true;
    }
    return false;
  }

  bool _canEdit(Message m) =>
      canEditOwnTextMessage(m, widget.service.currentUserId);

  void _editMessage(Message m) {
    _beginInlineEdit(m);
  }

  bool _finishEditFirst() {
    if (_editingMessage == null) return false;
    _showSnack('Сначала сохраните или отмените правку.');
    return true;
  }

  void _beginInlineEdit(Message m) {
    if (!_canComposeDm || _isSending || _finishEditFirst()) return;
    if (_forwardPackageAttached || _preparingForward) {
      _showSnack('Сначала отправьте или отмените пересылку.');
      return;
    }
    if (_isDm) _forceSaveDraftDm();
    setState(() {
      _draftBeforeEdit = (
        input: _ctrl.value.copyWith(composing: TextRange.empty),
        reply: _replyTo,
      );
      _editingMessage = m;
      _replyTo = null;
      _ctrl.text = m.text;
      _ctrl.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _ctrl.text.length,
      );
    });
    _composerFocus.requestFocus();
    services.SystemChannels.textInput.invokeMethod('TextInput.show');
  }

  void _endInlineEdit() {
    final draft = _draftBeforeEdit;
    if (draft == null) return;
    setState(() {
      _ctrl.value = draft.input;
      _replyTo = draft.reply;
      _editingMessage = null;
      _draftBeforeEdit = null;
    });
  }

  Future<bool> _submitInlineEdit() async {
    final editing = _editingMessage;
    if (editing == null) return false;
    final submitted = _ctrl.text;
    final nextText = submitted.trim();
    if (nextText.isEmpty) {
      _showSnack('Текст не может быть пустым');
      return true;
    }
    if (nextText.length > kChatMessageMaxLength) {
      _showSnack('Слишком длинный текст');
      return true;
    }
    if (nextText == editing.text.trim()) {
      _endInlineEdit();
      return true;
    }

    _isSending = true;
    if (mounted) setState(() {});
    try {
      final saved = await widget.service.editOwnMessage(editing.id, nextText);
      if (!mounted || !identical(_editingMessage, editing) ||
          !identical(widget.service, _screenService) ||
          _draftOwnerDm?.canRead == false) return true;
      if (_ctrl.text == submitted) {
        _endInlineEdit();
      } else {
        // Further typing belongs to a new correction of the saved version.
        setState(() => _editingMessage = saved);
      }
    } catch (e) {
      _showSnack(friendlyEditMessageError(e));
    } finally {
      _isSending = false;
      if (mounted) setState(() {});
    }
    return true;
  }

  void _showSnack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text)),
    );
  }

  // ---------- Отправка ----------
  bool Function() _captureSendTarget() {
    final service = widget.service;
    final chat = _currentChatIdDm;
    final owner = ChatFileAccess.userId;
    final epoch = ChatFileAccess.generation;
    final binding = ChatFileAccess.currentSessionBinding;
    final route = ModalRoute.of(context);
    return () => mounted && !_serverUnavailable &&
        identical(widget.service, service) &&
        chat == _currentChatIdDm && owner != null && owner == ChatFileAccess.userId &&
        epoch == ChatFileAccess.generation && binding == ChatFileAccess.currentSessionBinding &&
        (route?.isCurrent ?? true);
  }

  Future<void> _send(String text) async {
    if (!_canComposeDm || _isSending) return;
    if (_editingMessage != null) {
      await _submitInlineEdit();
      return;
    }
    if (_isUploadingAttachments || _hasFailedAttachments) return;
    final legacy = _legacyTextScope;
    bool plainText(String value) {
      if (value.contains('__FG__')) return false;
      final trimmed = value.trimLeft();
      if (!trimmed.startsWith('{')) return true;
      try {
        final decoded = jsonDecode(trimmed);
        return decoded is! Map ||
            (decoded['forward'] == null && decoded['from_chat_id'] == null);
      } on FormatException {
        return true;
      }
    }
    final plainLegacyText = legacy != null && (_legacyTextOutbox?.isCurrent ?? false) &&
        legacy.$1 == ChatFileAccess.userId && legacy.$2 == ChatFileAccess.generation &&
        legacy.$3 == _currentChatIdDm && legacy.$4 == ChatFileAccess.currentSessionBinding &&
        text.trim().isNotEmpty &&
        plainText(text) && _stagedForward == null &&
        !_forwardPackageAttached && _forwardSelectedIds.isEmpty &&
        _att.pending.isEmpty && _replyTo == null;
    final durableForwards = _durableForwards;
    if (durableForwards && _durableBlocked && !plainLegacyText) {
      final chat = _currentChatIdDm;
      if (chat != null) {
        await _consumeForwardOutboxIfAny(chat, ForwardOutbox.capture(context));
      } else {
        _showSnack('Состояние пересылки ещё не подтверждено.');
      }
      return;
    }

    _isSending = true;
    final personalChat = _isDm;
    String? localSendKey;
    final currentSendTarget = _captureSendTarget();
    setState(() {});
    try {
      _forceSaveDraftDm();
      // 0) если висит staged forward — отправляем в этот чат
      if (_stagedForward != null && _forwardPackageAttached) {
        final forwardPayload = _stagedForward!;
        final owner = ChatFileAccess.userId;
        final session = ChatFileAccess.currentSessionBinding;
        final epoch = ChatFileAccess.generation;
        final preparation = _forwardPreparationGeneration;
        final composerText = _ctrl.text;
        final capturedReplyId = _replyTo?.id;
        final initialAttachments = ForwardAttachmentSnapshot(_att.pending);
        ForwardAttachmentSnapshot? sentAttachments;
        final target = _currentChatIdDm;
        bool sameForwardOperation() => mounted && owner != null && session != null && target != null &&
            owner == ChatFileAccess.userId && session == ChatFileAccess.currentSessionBinding &&
            epoch == ChatFileAccess.generation && _forwardPreparationGeneration == preparation &&
            _forwardPackageAttached && identical(_stagedForward, forwardPayload) &&
            _currentChatIdDm == target;
        bool currentForward() => sameForwardOperation() &&
            _ctrl.text == composerText && _replyTo?.id == capturedReplyId &&
            initialAttachments.sameFiles(_att.pending) &&
            (sentAttachments?.sameState(_att.pending) ?? true);
        if (!currentForward()) return;
        final forwardText = forwardPayload.encodeForText();
        final replyId = _replyTo?.id;

        // ждём загрузки всех реальных файлов (кроме чипа '__FG__')
        final pending = _att.pending.where((x) => x.path != '__FG__').toList();
        final collectedIds = <String>{};
        collectedIds.addAll(_stagedForwardFileIds);

        if (pending.isNotEmpty) {
          final paths = pending.map((f) => f.path).toList();
          const maxTries = 40;
          var tries = 0;
          while (tries < maxTries) {
            final ready = <String>[];
            for (final p in paths) {
              final f = _att.pending.firstWhere(
                (x) => x.path == p,
                orElse: () => LocalAttach(
                    path: '', name: '', mimeType: '', size: 0, isImage: false),
              );
              if (f.path.isNotEmpty && f.uploadedFileId != null) {
                ready.add(f.uploadedFileId!);
              }
            }
            if (ready.length == paths.length) {
              collectedIds.addAll(ready);
              break;
            }
            tries++;
            await Future.delayed(const Duration(milliseconds: 200));
            if (!currentForward()) return;
          }
        }

        final sent = await sendPreparedForwardIfComplete(
          requiredFiles: pending,
          currentFiles: _att.pending,
          stagedFileIds: _stagedForwardFileIds,
          expectedForwardFileIds: _requiredForwardFileIds,
          isCurrent: currentForward,
          send: (ids) async {
            sentAttachments = ForwardAttachmentSnapshot(_att.pending);
            final durable = _durableOutbox, receipt = _durableReceipt;
            if (_durableForwards) {
              if (receipt == null || durable == null) throw StateError('Forward unavailable');
              _durableBlocked = true;
              final confirmed = await durable.sendOnce(receipt,
                  text: forwardText, replyId: replyId, fileIds: ids,
                  send: (snapshot) {
                    if (!sameForwardOperation() || snapshot.chat != target) {
                      throw StateError('Chat changed');
                    }
                    return widget.service.sendText(snapshot.text,
                        replyToId: snapshot.replyId,
                        fileIds: snapshot.fileIds.isEmpty ? null : snapshot.fileIds);
                  });
              if (!sameForwardOperation()) return;
              _durableReceipt = confirmed;
              await durable.acknowledgeSent(confirmed);
              if (!sameForwardOperation() || !identical(_durableReceipt, confirmed)) return;
              _durableReceipt = null;
              _durableBlocked = false;
            } else {
              await widget.service.sendText(
                  forwardText, replyToId: replyId, fileIds: ids.isEmpty ? null : ids);
            }
          },
        );
        if (!sent) {
          if (currentForward()) _showSnack('Не все вложения готовы. Дождитесь загрузки или повторите её.');
          return;
        }
        if (!sameForwardOperation()) return;
        final sentSnapshot = sentAttachments!;
        _att.forgetConfirmedSent(sentSnapshot.containsUnchanged);
        setState(() {
          if (_replyTo?.id == capturedReplyId) _replyTo = null;
          _forwardPackageAttached = false;
          _forwardPreparationGeneration++;
          _preparingForward = false;
          _forwardPreparationFailed = false;
          _stagedForward = null;
          _forwardSelectedIds.clear();
          _stagedForwardFileIds.clear();
          _requiredForwardFileIds.clear();
          if (_ctrl.text == composerText) _ctrl.clear();
        });
        FocusScope.of(context).unfocus();
        // Keep any newer typed text or added files in the draft.
        if (_ctrl.text.isEmpty && _att.pending.isEmpty) await _clearDraftDm();
        else _forceSaveDraftDm();
        return;
      }

      // ---------- SAME-CHAT FORWARD (DM) ----------
      if (_forwardPackageAttached && _stagedForward == null) {
        final requestedIds = List<String>.of(_forwardSelectedIds);
        final selected = completeForwardSelection(requestedIds, widget.service.currentMessages);
        if (selected == null) {
          if (mounted) _showSnack('Часть сообщений или вложений недоступна. Выберите их снова.');
          return;
        }
        final selectionSnapshot = ForwardSelectionSnapshot(selected);
        final owner = ChatFileAccess.userId, session = ChatFileAccess.currentSessionBinding;
        final epoch = ChatFileAccess.generation, preparation = _forwardPreparationGeneration;
        final target = _currentChatIdDm, composerText = _ctrl.text, replyId = _replyTo?.id;
        bool sameSelectionOperation() => mounted && owner != null && session != null && target != null &&
            owner == ChatFileAccess.userId && session == ChatFileAccess.currentSessionBinding &&
            epoch == ChatFileAccess.generation && preparation == _forwardPreparationGeneration &&
            _forwardPackageAttached && _stagedForward == null && _currentChatIdDm == target &&
            _forwardSelectedIds.length == requestedIds.length &&
            _forwardSelectedIds.toSet().containsAll(requestedIds);
        bool currentSelection() => sameSelectionOperation() && _ctrl.text == composerText &&
            _replyTo?.id == replyId &&
            selectionSnapshot.matches(widget.service.currentMessages);
        if (!currentSelection()) return;

        // собираем мета для FG и оригинальные file_id
        final items = <ForwardItem>[];
        final fileIds = <String>[];
        for (final m in selected) {
          final files = <ForwardFileRef>[];
          for (final f in (m.attachments ?? const <ChatFile>[])) {
            final url = (f.fileUrl ?? '');
            if (url.isNotEmpty) {
              files.add(ForwardFileRef(
                  id: f.id,
                  url: url,
                  name: f.fileName,
                  type: f.fileType,
                  size: f.fileSize));
            }
            if (f.id.isNotEmpty) fileIds.add(f.id);
          }
          items.add(ForwardItem(
            messageId: m.id,
            authorId: m.authorId,
            authorName: m.authorName,
            authorAvatarUrl: m.authorAvatarUrl,
            at: m.at,
            text: m.text.trim(),
            files: files,
          ));
        }

        final fromChatId = await widget.service.ensureChatId();
        if (!currentSelection() || fromChatId != target) return;
        final caption = _ctrl.text.trim().isEmpty ? null : _ctrl.text.trim();
        final payload = ForwardPayload(
            fromChatId: fromChatId, caption: caption, items: items);

        final uniqueFileIds = fileIds.toSet().toList();
        await widget.service.sendText(
          payload.encodeForText(),
          replyToId: _replyTo?.id,
          fileIds: uniqueFileIds.isEmpty ? null : uniqueFileIds,
        );
        if (!sameSelectionOperation()) return;
        final cleanup = confirmedForwardCleanup(sentText: composerText,
            currentText: _ctrl.text, sentReplyId: replyId, currentReplyId: _replyTo?.id);

        _att.pending.removeWhere((x) => x.path == '__FG__');
        if (cleanup.clearText) _ctrl.clear();
        setState(() {
          if (cleanup.clearReply) _replyTo = null;
          _forwardPackageAttached = false;
          _forwardPreparationGeneration++;
          _preparingForward = false;
          _forwardPreparationFailed = false;
          _forwardSelectedIds.clear();
        });
        FocusScope.of(context).unfocus();
        if (_ctrl.text.isEmpty && _att.pending.isEmpty) await _clearDraftDm();
        else _forceSaveDraftDm();
        return;
      }

      // 1) если есть пакет без staged (из текущего чата) — запустим выбор чата
      final trimmed = text.trim();
      if (_forwardPackageAttached) {
        await _handleForwardFlow();
        return;
      }

      if (trimmed.isEmpty && _att.pending.isEmpty) return;

      final replyId = _replyTo?.id;
      final files = _att.getPendingFiles();

      if (files.isNotEmpty) {
        if (files.any((file) => !file.isUploaded || (file.uploadedFileId ?? '').isEmpty)) {
          _showSnack('Не все файлы готовы. Дождитесь загрузки или повторите её.');
          return;
        }
        _sendingAttachmentIds.addAll(files.map((f) => f.localId));
        final snapshot = ForwardAttachmentSnapshot(files);
        final fileIds = files.map((f) => f.uploadedFileId!).toList(growable: false);
        final service = widget.service;
        final chat = _currentChatIdDm;
        final owner = _draftOwnerDm;
        final input = _ctrl.text;
        Future<void> retireDraft() async {
          if (!mounted || !identical(widget.service, service) ||
              _currentChatIdDm != chat || (owner != null && !owner.canRead)) return;
          // The persisted row owns the files (including any explicit retry).
          // An acknowledgement must never cancel someone’s next upload.
          _att.forgetConfirmedSent(snapshot.containsUnchanged);
          if (_ctrl.text == input) _ctrl.clear();
          if (_replyTo?.id == replyId) setState(() => _replyTo = null);
          if (_ctrl.text.isEmpty) FocusScope.of(context).unfocus();
          await _clearDraftDm();
          try {
            await _draftWriterDm?.settleCurrentWrite().timeout(const Duration(seconds: 2));
          } on TimeoutException {
            // The persisted outgoing row also filters a stale draft at startup.
          }
        }

        if (service is DmChatService) {
          await service.sendText(trimmed, replyToId: replyId, fileIds: fileIds,
              canStart: (id) => currentSendTarget() && id == chat &&
                  !_dmSessionChanged && _canComposeDm && snapshot.sameState(_att.pending),
              onOptimistic: (key) => localSendKey = key,
              onAttachmentQueued: retireDraft);
        } else {
          await service.sendText(trimmed, replyToId: replyId, fileIds: fileIds);
          if (currentSendTarget()) await retireDraft();
        }
      } else {
        _ctrl.clear();
        setState(() => _replyTo = null);
        FocusScope.of(context).unfocus();
        unawaited(_clearDraftDm());
        final service = widget.service;
        if (service is DmChatService) {
          await service.sendText(trimmed, replyToId: replyId,
              onOptimistic: (key) => localSendKey = key);
        } else {
          await service.sendText(trimmed, replyToId: replyId);
        }
      }
    } on DmAttachmentSaveException {
      if (currentSendTarget()) {
        _showSnack('Не удалось сохранить отправку. Проверьте свободное место и повторите.');
      }
    } catch (e) {
      if (durableForwards && _durableBlocked && !plainLegacyText) {
        if (currentSendTarget()) {
          _showSnack('Отправка пересылки не подтверждена. Проверьте чат перед повтором.');
        }
        return;
      }
      if (personalChat && BlocksApi.isDmBlockedError(e)) {
        await _applyDmBlockedFromServer(currentSendTarget);
        return;
      }
      if (personalChat && (ChatFileAccess.isOfflineFailure(e) || e is PostgrestException)) {
        if (currentSendTarget() && (localSendKey == null ||
            widget.service.currentMessages.any((m) => m.isLocal &&
                (m.clientId ?? m.id) == localSendKey))) {
          _showSnack('Отправка не подтверждена. Проверьте сообщение в чате.');
        }
        return;
      }
      rethrow;
    } finally {
      _sendingAttachmentIds.clear();
      _isSending = false;
      if (mounted) setState(() {});
    }
  }

  Future<void> _retryFailedDm(Message message) async {
    if (_durableForwards && _durableBlocked) {
      _showSnack('Сначала проверьте состояние сохранённой пересылки.');
      return;
    }
    final svc = widget.service;
    if (svc is! DmChatService) return;
    final currentSendTarget = _captureSendTarget();
    bool canRetry() => currentSendTarget() && !_dmSessionChanged &&
        _canComposeDm && message.chatId == _currentChatIdDm &&
        message.authorId == svc.currentUserId && message.isFailed;
    if (!canRetry()) return;
    // A second tap can reach the failed row before its sending state paints.
    // Keep other failed messages independently retryable.
    final key = message.clientId ?? message.id;
    if (!_retryingDmKeys.add(key)) return;
    try {
      await svc.retryFailedText(message, canStart: canRetry);
    } catch (e) {
      if (BlocksApi.isDmBlockedError(e)) {
        await _applyDmBlockedFromServer(currentSendTarget);
        return;
      }
      if (!currentSendTarget()) return;
      if (ChatFileAccess.isOfflineFailure(e)) {
        // Realtime may already have reconciled this retry before the HTTP
        // response was lost. Only warn for a still-pending local message.
        final pending = svc.currentMessages.any(
            (m) => m.isLocal && (m.clientId ?? m.id) == key);
        if (pending) {
          _showSnack('Отправка не подтверждена. Проверьте сообщение в чате.');
        }
        return;
      }
      _showSnack('Не удалось отправить');
    } finally {
      _retryingDmKeys.remove(key);
    }
  }

  // ---------- Пересылка ----------
  Future<void> _handleForwardFlow() async {
    final outbox = ForwardOutbox.capture(context);
    if (outbox == null) return;
    final originalText = _ctrl.text;
    final originalSelection = Set<String>.of(_selectedIds);
    final originalForwardGeneration = _forwardPreparationGeneration;
    final originalForwardIds = List<String>.of(_forwardSelectedIds);
    final originalStagedForward = _stagedForward;
    final list = widget.service.currentMessages;
    final selected = completeForwardSelection(List.of(_forwardSelectedIds), list);
    if (selected == null) {
      if (mounted) {
        _showSnack('Часть сообщений или вложений ещё недоступна. Дождитесь загрузки и попробуйте снова.');
      }
      return;
    }
    final selectionSnapshot = ForwardSelectionSnapshot(selected);
    final sourceChat = _currentChatIdDm;
    bool selectionCurrent() => mounted && outbox.isCurrent && (!_isDm || _currentChatIdDm == sourceChat) && selectionSnapshot.matches(widget.service.currentMessages);
    if (!selectionCurrent()) return;

    final items = <ForwardItem>[];
    final fileUrls = <String>[];
    final fileIds = <String>[];
    for (final m in selected) {
      final files = <ForwardFileRef>[];
      for (final f in (m.attachments ?? const <ChatFile>[])) {
        final url = (f.fileUrl ?? '');
        if (url.isNotEmpty) {
          files.add(ForwardFileRef(
              id: f.id,
              url: url,
              name: f.fileName,
              type: f.fileType,
              size: f.fileSize));
          fileUrls.add(url);
        }
        if (f.id.isNotEmpty) {
          fileIds.add(f.id);
        }
      }
      items.add(ForwardItem(
        messageId: m.id,
        authorId: m.authorId,
        authorName: m.authorName,
        authorAvatarUrl: m.authorAvatarUrl,
        at: m.at,
        text: m.text.trim(),
        files: files,
      ));
    }
    final fromChatId = await widget.service.ensureChatId();
    if (!selectionCurrent() || (_isDm && fromChatId != sourceChat)) return;
    final caption = _ctrl.text.trim().isEmpty ? null : _ctrl.text.trim();
    final payload =
        ForwardPayload(fromChatId: fromChatId, caption: caption, items: items);

    final uniqueFileUrls = fileUrls.where((u) => u.isNotEmpty).toSet().toList();
    final uniqueFileIds = fileIds.where((id) => id.isNotEmpty).toSet().toList();

    if (!selectionCurrent()) return;
    final target = await (widget.debugPickForwardTarget?.call(context, () => outbox.isCurrent) ??
        pickForwardTarget(context, isCurrent: () => outbox.isCurrent));
    if (target == null || !selectionCurrent()) return;

    final targetChatId = await _resolveForwardTargetChatId(target);
    if (!selectionCurrent()) return;
    if (targetChatId == fromChatId) {
      if (_durableForwards) {
        final oldMarkers = _att.pending.where((file) => file.path == '__FG__').map((file) => file.localId).toSet();
        bool originalComposer() => selectionCurrent() && _ctrl.text == originalText &&
            originalText == (payload.caption ?? '') && _replyTo == null &&
            _forwardPreparationGeneration == originalForwardGeneration && _forwardPackageAttached &&
            listEquals(_forwardSelectedIds, originalForwardIds) && identical(_stagedForward, originalStagedForward) &&
            _durableReceipt == null && _att.pending.length == oldMarkers.length &&
            oldMarkers.isNotEmpty && _att.pending.every((file) => file.path == '__FG__' && oldMarkers.contains(file.localId));
        if (!originalComposer()) {
          _showSnack('Завершите текущий черновик перед пересылкой.');
          return;
        }
        try {
          final durable = await ForwardOutboxHost.durable(context);
          if (!originalComposer()) return;
          await outbox.putDurableForChat(durable, chatId: targetChatId,
              text: payload.encodeForText(), fileUrls: uniqueFileUrls,
              fileIds: uniqueFileIds, isSourceCurrent: originalComposer);
          if (!originalComposer()) return;
          setState(() {
            _att.pending.removeWhere((file) => file.path == '__FG__' && oldMarkers.contains(file.localId));
            _forwardPackageAttached = false;
            _forwardPreparationGeneration++;
            _forwardSelectedIds.clear();
            _stagedForwardFileIds.clear();
            _requiredForwardFileIds.clear();
          });
          await _consumeForwardOutboxIfAny(targetChatId, outbox, expectedExistingDraft: originalText);
        } catch (_) {
          if (mounted && outbox.isCurrent) _showSnack('Не удалось сохранить пересылку. Черновик сохранён.');
        }
        return;
      }
      await _stageForwardPayload(
        payload,
        uniqueFileUrls,
        uniqueFileIds,
        targetChatId,
      );
      return;
    }

    try {
      if (_durableForwards) {
        final durable = await ForwardOutboxHost.durable(context);
        if (!selectionCurrent()) throw StateError('Forward selection changed');
        await outbox.putDurableForChat(durable, chatId: targetChatId,
            text: payload.encodeForText(), fileUrls: uniqueFileUrls, fileIds: uniqueFileIds,
            isSourceCurrent: selectionCurrent);
      } else {
        await outbox.putForChat(chatId: targetChatId, text: payload.encodeForText(),
            fileUrls: uniqueFileUrls, fileIds: uniqueFileIds, isSourceCurrent: selectionCurrent);
      }
    } catch (_) {
      if (outbox.isCurrent) _showSnack('Не удалось сохранить пересылку. Попробуйте ещё раз.');
      return;
    }
    if (!selectionCurrent() || (_isDm && _currentChatIdDm != fromChatId)) return;

    // Очищаем выбор после подготовки FG-пакета, если он ещё актуален.
    if (_selectedIds.length == originalSelection.length &&
        _selectedIds.containsAll(originalSelection)) {
      _exitSelection();
    }
    setState(() {
      if (_forwardPreparationGeneration == originalForwardGeneration) {
        _forwardPackageAttached = false;
        _forwardPreparationGeneration++;
        _preparingForward = false;
        _forwardPreparationFailed = false;
        _stagedForward = null;
        _forwardSelectedIds.clear();
        _stagedForwardFileIds.clear();
      }
      if (_ctrl.text == originalText) _ctrl.clear();
    });

    await target.open(context);
  }

  // ---------- Kebab («⋯») меню ----------
  Future<void> _openKebabMenu() async {
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final btnBox = _kebabKey.currentContext!.findRenderObject() as RenderBox;
    final target = RelativeRect.fromRect(
      Rect.fromPoints(
        btnBox.localToGlobal(Offset.zero, ancestor: overlay),
        btnBox.localToGlobal(btnBox.size.bottomRight(Offset.zero),
            ancestor: overlay),
      ),
      Offset.zero & overlay.size,
    );

    final selected = await showMenu<String>(
      context: context,
      position: target,
      items: const <PopupMenuEntry<String>>[
        PopupMenuItem<String>(
          value: 'search',
          padding: EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.search_rounded, size: 20),
              SizedBox(width: 10),
              Flexible(child: Text('Поиск сообщений')),
            ],
          ),
        ),
      ],
    );

    if (mounted && selected == 'search' && identical(widget.service, _screenService)) {
      setState(() => _search.setActive(true));
    }
  }

  // ---------- UI ----------
  @override
  Widget build(BuildContext context) {
    if (!identical(widget.service, _screenService)) {
      return const Scaffold(body: Center(child: Text('Чат недоступен.')));
    }
    if (_initialCachedOnly) return _buildCachedDm(context);
    if (_isDm && _draftSeedDm != null) {
      // Observe the route's original owner even before ensureChatId resolves
      // and before a draft writer starts listening for session changes.
      AuthSessionScopeHost.maybeOf(context);
      if (_dmSessionChanged) {
        return Scaffold(
          appBar: AppBar(),
          body: const Center(
            child: Padding(
              padding: EdgeInsets.all(24),
              child: Text('Сессия изменилась. Откройте чат снова.',
                  textAlign: TextAlign.center),
            ),
          ),
        );
      }
    }
    final titleText = widget.title == null || widget.title!.trim().isEmpty
        ? (widget.service.mode == ChatMode.dm ? kDmTitleFallback : 'Чат')
        : (widget.service.mode == ChatMode.dm
            ? normalizeDmTitle(widget.title)
            : widget.title!.trim());
    final safeBottom = MediaQuery.of(context).padding.bottom;
    final theme = Theme.of(context);

    final isDm = widget.service.mode == ChatMode.dm;
    final caps = _composerCaps ??
        ChatComposerCapabilities.structuralLoading(
          teamKind: _teamKind(context),
          isDm: isDm,
        );
    final showPropose = !isDm &&
        widget.service.supportsAssignments &&
        caps.showProposeAssignment;
    final canProposeAssignments = showPropose && caps.canProposeAssignment;
    final showTopicSelection = !isDm && caps.showTopicSelection;
    final showCollection = !isDm && caps.showCollection;
    final topicEnabled = caps.canCreateTopicSelection;
    final collectionEnabled = caps.canCreateCollection;

    return Scaffold(
      appBar: _selecting
          ? TopSelectionBar(
              count: _selectedIds.length,
              onClose: _exitSelection,
            )
          : AppBar(
              title: (isDm)
                  ? _DmTitle(
                      title: titleText,
                      avatarUrl: widget.peerAvatarUrl,
                      onTap: widget.onOpenPeer ??
                          () async {
                            final messages = widget.service.watchMessages();
                            await showModalBottomSheet(
                              context: context,
                              isScrollControlled: true,
                              useSafeArea: true,
                              backgroundColor: theme.colorScheme.surface,
                              builder: (_) =>
                                  ChatMediaSheet(messagesStream: messages),
                            );
                          },
                    )
                  : Text(titleText),
              centerTitle: false,
              titleSpacing: isDm ? 6 : null,
              toolbarHeight: isDm ? 60 : null,
              iconTheme: IconThemeData(color: theme.colorScheme.onSurface),
              actions: [
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: Material(
                    type: MaterialType.transparency,
                    child: InkResponse(
                      key: _kebabKey,
                      radius: 22,
                      onTap: _openKebabMenu,
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Icon(Icons.more_horiz,
                            size: 24, color: theme.colorScheme.onSurface),
                      ),
                    ),
                  ),
                ),
              ],
            ),
      body: StreamBuilder<ChatMessagesViewState>(
        stream: _messagesStream,
        initialData: widget.service.messagesViewState.hasSnapshot ||
                widget.service.messagesViewState.messages.isNotEmpty
            ? widget.service.messagesViewState
            : null,
        builder: (ctx, snap) {
          final view = snap.data ?? widget.service.messagesViewState;
          final list = view.messages;
          // A known empty snapshot is still a snapshot: retain it while the
          // latest messages load. A cold miss must not pretend to be empty.
          final initialLoading = view.showInitialPlaceholder;
          final loadError = view.showError;

          _visibleHistory = list;
          // A quote may be visible or temporarily held behind the editor.
          // Capture its latest known revision before the page rolls out.
          if (_isDm) {
            final previousReply = _replyTo;
            final held = _draftBeforeEdit;
            _replyTo = _currentReplyDm(_replyTo);
            if (held?.reply != null) {
              final latest = _currentReplyDm(held!.reply);
              if (!identical(held.reply, latest)) {
                _draftBeforeEdit = (input: held.input, reply: latest);
              }
            }
            if (!identical(previousReply, _replyTo) ||
                !identical(held?.reply, _draftBeforeEdit?.reply)) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted && _draftRestored) _forceSaveDraftDm();
              });
            }
          }
          if (_search.isSearching) {
            _search.recompute(list, ChatSearchController.matchesMessage);
          }

          if (list.isNotEmpty) {
            final newLastId = list.last.id;
            final changed = (newLastId != _lastRenderedLastId);
            _lastRenderedLastId = newLastId;
            final sendingHere = list.last.isSending &&
                list.last.isMine(widget.service.currentUserId);
            if (changed && !_search.isSearching && !_selecting &&
                (sendingHere || _chatScroll.nearBottom())) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (!mounted || _search.isSearching || _selecting) return;
                _jumpToBottom();
                _scheduleSeenCheck();
              });
            }
          }

          final pins = list
              .where((m) => m.isPinned)
              .map((m) {
                final preview = ChatCardPreview.forPreview(m).trim();
                return PinEntry.message(
                  id: m.id,
                  title: 'Сообщение',
                  subtitle: preview.isEmpty ? null : preview,
                  messageId: m.id,
                );
              })
              .toList();

          return Column(
            children: [
              if (_search.isActive && !_selecting)
                InlineSearchBar(
                  controller: _search,
                  onClose: () => setState(() => _search.setActive(false)),
                  loadingEarlier: _loadingOlderMessages,
                  searchEarlier: view.hasMoreBefore && _hasMoreOlderMessages
                      ? () => _loadOlderMessages(fromSearch: true)
                      : null,
                )
              else if (!_selecting && pins.isNotEmpty)
                PinnedStripContainer(
                  pins: pins,
                  controller: _pinsCtl,
                  onOpen: (p) {
                    if (p.refId != null) _chatScroll.scrollToMessage(p.refId!);
                  },
                  onUnpin: (p) async {
                    if (_serverUnavailable) return;
                    if (p.type == PinType.message && p.refId != null) {
                      try {
                        await widget.service.pinMessage(p.refId!, false);
                      } catch (_) {
                        _showSnack('Не удалось открепить');
                      }
                    }
                  },
                ),

              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.deferToChild,
                  onTap: () {
                    FocusScope.of(context).unfocus();
                    if (_selecting) _exitSelection();
                  },
                  child: Stack(
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8.0),
                        child: ChatMessageList(
                          messages: list,
                          controller: _scroll,
                          messageKeys: _messageKeys,
                          boundaryKeys: _bubbleBoundaryKeys,
                          search: _search,
                          currentUserId: widget.service.currentUserId,
                          entrySeenAt: _entrySeenAt,
                          showEntryNewBadge: _showEntryNewBadge,
                          hoveredMessageId: _hoveredMessageId ?? _quotedMessageId,
                          noAvatarSpacing: isDm,
                          hideAuthorLine: isDm,
                          enableDmReceipts: isDm,
                          peerLastReadAt: isDm ? _peerLastReadAt : null,
                          onReply: _setDraftReply,
                          onLongPress:
                              (ctx, m, rect, bytes, replyPreview, fallback) =>
                                  _showMessageActions(ctx, m,
                                      targetRect: rect,
                                      bubbleBytes: bytes,
                                      replyPreview: replyPreview,
                                      fallbackPosition: fallback),
                          onReplyTap: _showQuotedMessage,
                          onReact: (ctx, id) =>
                              ca.ChatActions.showReactionPicker(
                                  ctx,
                                  (emoji) =>
                                      _reactWhileOnline(id, emoji)),
                          onReactionSelected: _reactWhileOnline,
                          canDeleteMessage: _canDelete,
                          canEditMessage: _canEdit,
                          onMenuAction: _handlePackageMenuAction,
                          selectingMessages: _selecting,
                          selectedMessageIds: _selectedIds,
                          onToggleSelect: (id) {
                            setState(() {
                              if (!_selectedIds.remove(id)) {
                                _selectedIds.add(id);
                              }
                            });
                            if (_selectedIds.isEmpty) _exitSelection();
                          },
                          // В ЛС аватары не показываем принципиально
                          forceHideAvatars: widget.hideAvatars || isDm,
                          isDirectChat: isDm,
                          canModerateTopicSelection:
                              _composerCaps?.canModerateTopicSelection,
                          canModerateCollection:
                              _composerCaps?.canModerateCollection,
                          canDeleteGroupAction:
                              _composerCaps?.canDeleteGroupAction,
                          canEditOwnBeforeActivity:
                              _composerCaps?.canEditOwnBeforeActivity,
                          onRetryFailedText:
                              isDm ? (m) => unawaited(_retryFailedDm(m)) : null,
                          onAttachFile: _pickFileForChat,
                          initialLoading: initialLoading,
                          loadError: loadError,
                          onRetryLoad: () {
                            unawaited(widget.service.retryLoadMessages());
                          },
                        ),
                      ),
                      if (_loadingOlderMessages && !_search.isSearching)
                        const Positioned(
                          top: 8,
                          left: 0,
                          right: 0,
                          child: Center(
                            child: SizedBox(
                              width: 22,
                              height: 22,
                              child: ProductLoadingIndicator(),
                            ),
                          ),
                        ),
                      if (_showJump && !_search.isActive)
                        Positioned(
                          right: 12,
                          bottom: _selecting ? 20 : (safeBottom + 82.0),
                          child: ScrollToBottomButton(onTap: _jumpToBottom),
                        ),
                    ],
                  ),
                ),
              ),

              // Тонкая полоска статуса нужна только для реальной загрузки файлов.
              if (!_selecting && _editingMessage != null &&
                  (!isDm || (_dmAvailable && _draftOwnerDm?.canRead == true)))
                _InlineEditBar(
                  message: _editingMessage!,
                  onCancel: _isSending ? null : _endInlineEdit,
                ),

              if (isDm && !_selecting && _editingMessage == null && _dmComposerReady &&
                  (_draftOwnerDm?.canRead ?? false) && _legacyDraftAvailableDm)
                TextButton(onPressed: () => unawaited(_importLegacyDraftDm()),
                    child: const Text('Восстановить прежний черновик')),
              if (isDm && !_selecting && _editingMessage == null && _dmComposerReady &&
                  (_draftOwnerDm?.canRead ?? false) && _recoveryDraftsDm.isNotEmpty)
                TextButton(onPressed: () => unawaited(_restoreRecoveryDraftDm()),
                    child: const Text('Восстановить несохранённый черновик')),
              if (_selecting)
                Builder(
                  builder: (_) {
                    final selected = _selectedMessagesFrom(list);
                    final canDeleteAny = selected.any(_canDelete);
                    return BottomSelectionBar(
                      onCopy: _canCopySelected(selected)
                          ? () => unawaited(_copySelectedMessages(selected))
                          : null,
                      onForward: selected.isEmpty
                          ? null
                          : () => unawaited(
                                _forwardSelectedMessages(selected),
                              ),
                      onDelete: selected.isEmpty
                          ? null
                          : (canDeleteAny
                              ? () => unawaited(
                                    _deleteSelectedMessages(selected),
                                  )
                              : null),
                      deleteUnavailableHint:
                          'Удалить можно только свои сообщения не старше 12 часов',
                      onUnavailable: _showSnack,
                    );
                  },
                )
              else
                // ⚠️ ЛС и группы используют разные композеры
                (isDm && _dmBlockLoaded && !_dmAvailable)
                    ? _DmBlockedComposerBar(
                        iBlocked: _iBlockedPeer,
                        busy: _blockActionBusy || _chatInitializing,
                        onUnblock: _iBlockedPeer ? _unblockPeerFromDm : null,
                      )
                    : (isDm && _draftOwnerDm?.canRead == false)
                        ? const SafeArea(
                            child: Padding(
                              padding: EdgeInsets.all(12),
                              child: Text('Сессия изменилась. Откройте чат снова.'),
                            ),
                          )
                        : isDm
                            ? DmComposerBar(
                                unavailableLabel: _serverUnavailable
                                    ? ChatComposerGate.offlineStatus
                                    : _canComposeDm
                                        ? null
                                        : _chatInitializationFailed
                                        ? 'Не удалось открыть чат. Повторить'
                                        : 'Подключение к чату…',
                                onRetryAvailability: !_serverUnavailable && _chatInitializationFailed
                                    ? _initializeChat
                                    : null,
                                controller: _ctrl,
                                focusNode: _composerFocus,
                                replyTo: _replyTo,
                                onCloseReply: () => _setDraftReply(null),
                                forwardCount: _forwardPackageAttached
                                    ? (_stagedForward?.items.length ??
                                        _forwardSelectedIds.length)
                                    : 0,
                                forwardPreview: _forwardComposerPreview(),
                                onCancelForward: () {
                                  if (_durableForwards && _durableReceipt != null) { unawaited(_cancelDurableForward()); return; }
                                  setState(() {
                                    _forwardPackageAttached = false;
      _forwardPreparationGeneration++;
      _preparingForward = false;
      _forwardPreparationFailed = false;
                                    _stagedForward = null;
                                    _forwardSelectedIds.clear();
                                    _stagedForwardFileIds.clear();
                                    _att.pending
                                        .removeWhere((x) => x.path == '__FG__');
                                  });
                                },
                                // DM: typing UI is intentionally hidden until the feature is ready.
                                someoneTyping: false,
                                typingNames: const [],
                                attachedFiles: _editingMessage != null ? const [] : _att.pending
                                    .map((f) => AttachedFile(
                                          localId: f.localId,
                                          path: f.path,
                                          name: f.name,
                                          isImage: f.isImage,
                                          size: f.size,
                                          uploadStatus: f.uploadStatus,
                                          progress: f.progress,
                                          errorMessage: f.errorMessage,
                                          uploadedFileId: f.uploadedFileId,
                                        ))
                                    .toList(),
                                isUploading: _editingMessage == null && _isUploadingAttachments,
                                hasFailedUploads: _editingMessage == null && _hasFailedAttachments,
                                isSending: _isSending,
                                onAddFile: (ui) {
                                  if (!_canComposeDm || _finishEditFirst()) return;
                                  _att.add(LocalAttach(
                                    path: ui.path,
                                    name: ui.name,
                                    mimeType: ui.isImage
                                        ? 'image/jpeg'
                                        : 'application/octet-stream',
                                    size: ui.size,
                                    isImage: ui.isImage,
                                  ));
                                  _saveDraftDmDebounced();
                                },
                                onRemoveFile: (ui) {
                                  if (ui.path == '__FG__') {
                                    if (_durableForwards && _durableReceipt != null) { unawaited(_cancelDurableForward()); return; }
                                    setState(() {
                                      _forwardPackageAttached = false;
      _forwardPreparationGeneration++;
      _preparingForward = false;
      _forwardPreparationFailed = false;
                                      _stagedForward = null;
                                      _forwardSelectedIds.clear();
                                      _stagedForwardFileIds.clear();
                                      _att.pending.removeWhere(
                                          (x) => x.path == '__FG__');
                                    });
                                  } else {
                                    if (_sendingAttachmentIds.contains(ui.localId)) return;
                                    final local = _att.pending.where(
                                        (f) => f.localId == ui.localId).firstOrNull;
                                    if (local == null) return;
                                    if (local.canCancel) {
                                      _att.cancel(local);
                                    } else {
                                      _att.remove(local);
                                    }
                                  }
                                  _saveDraftDmDebounced();
                                },
                                onRetryFile: (ui) async {
                                  final local = _att.pending.where(
                                      (file) => file.localId == ui.localId).firstOrNull;
                                  if (local != null) await _retryAttachment(local);
                                },
                                onSend: () => _send(_ctrl.text),
                                onPickImage: _pickPhotoForChat,
                                onOpenEmoji: () {
                                  if (!_canComposeDm) return;
                                  _composerFocus.requestFocus();
                                  services.SystemChannels.textInput
                                      .invokeMethod('TextInput.show');
                                },
                                onAttachFile: _pickFileForChat,
                                onPinText: (text) => _pinsCtl.pinText(text),
                              )
                            : ChatComposerBar(
                                controller: _ctrl,
                                focusNode: _composerFocus,
                                replyTo: _replyTo,
                                onCloseReply: () => _setDraftReply(null),
                                forwardCount: _forwardPackageAttached
                                    ? (_stagedForward?.items.length ??
                                        _forwardSelectedIds.length)
                                    : 0,
                                forwardPreview: _forwardComposerPreview(),
                                onCancelForward: () {
                                  if (_durableForwards && _durableReceipt != null) { unawaited(_cancelDurableForward()); return; }
                                  setState(() {
                                    _forwardPackageAttached = false;
      _forwardPreparationGeneration++;
      _preparingForward = false;
      _forwardPreparationFailed = false;
                                    _stagedForward = null;
                                    _forwardSelectedIds.clear();
                                    _stagedForwardFileIds.clear();
                                    _att.pending
                                        .removeWhere((x) => x.path == '__FG__');
                                  });
                                },
                                someoneTyping: _someoneTyping,
                                typingNames: _visibleTypingUsers,
                                attachedFiles: _att.pending
                                    .map((f) => AttachedFile(
                                          localId: f.localId,
                                          path: f.path,
                                          name: f.name,
                                          isImage: f.isImage,
                                          size: f.size,
                                          uploadStatus: f.uploadStatus,
                                          progress: f.progress,
                                          errorMessage: f.errorMessage,
                                          uploadedFileId: f.uploadedFileId,
                                        ))
                                    .toList(),
                                isUploading: _isUploadingAttachments,
                                hasFailedUploads: _hasFailedAttachments,
                                isSending: _isSending,
                                onAddFile: (ui) {
                                  _att.add(LocalAttach(
                                    path: ui.path,
                                    name: ui.name,
                                    mimeType: ui.isImage
                                        ? 'image/jpeg'
                                        : 'application/octet-stream',
                                    size: ui.size,
                                    isImage: ui.isImage,
                                  ));
                                },
                                onRemoveFile: (ui) {
                                  if (ui.path == '__FG__') {
                                    if (_durableForwards && _durableReceipt != null) { unawaited(_cancelDurableForward()); return; }
                                    setState(() {
                                      _forwardPackageAttached = false;
      _forwardPreparationGeneration++;
      _preparingForward = false;
      _forwardPreparationFailed = false;
                                      _stagedForward = null;
                                      _forwardSelectedIds.clear();
                                      _stagedForwardFileIds.clear();
                                      _att.pending.removeWhere(
                                          (x) => x.path == '__FG__');
                                    });
                                  } else {
                                    if (_sendingAttachmentIds.contains(ui.localId)) return;
                                    final local = _att.pending.where(
                                        (f) => f.localId == ui.localId).firstOrNull;
                                    if (local == null) return;
                                    if (local.canCancel) {
                                      _att.cancel(local);
                                    } else {
                                      _att.remove(local);
                                    }
                                  }
                                },
                                onRetryFile: (ui) async {
                                  final local = _att.pending.where(
                                      (file) => file.localId == ui.localId).firstOrNull;
                                  if (local != null) await _retryAttachment(local);
                                },
                                onSend: () => _send(_ctrl.text),
                                onPickImage: _pickPhotoForChat,
                                onOpenEmoji: () =>
                                    _composerFocus.requestFocus(),
                                onAttachFile: _pickFileForChat,
                                onPinText: (text) => _pinsCtl.pinText(text),
                                onFind: () async {
                                  FocusScope.of(context).unfocus();
                                  setState(() => _search.setActive(true));
                                },
                                showProposeInPlus: showPropose,
                                showTopicSelectionInPlus: showTopicSelection,
                                showCollectionInPlus: showCollection,
                                capabilitiesLoading: _capsLoading,
                                proposeEnabled: canProposeAssignments,
                                topicSelectionEnabled: topicEnabled,
                                collectionEnabled: collectionEnabled,
                                proposeDisabledReason:
                                    caps.reasonLabel('propose_assignment'),
                                topicSelectionDisabledReason:
                                    caps.reasonLabel('topic_selection'),
                                collectionDisabledReason:
                                    caps.reasonLabel('collection'),
                                onOpenTopicSelection: () =>
                                    unawaited(_openTopicSelection(context)),
                                onOpenCollection: () =>
                                    unawaited(_openCollection(context)),
                                onPropose: (title, description, link, due,
                                    attachments) async {
                                  if (!canProposeAssignments) return;
                                  await context
                                      .read<TeamCubit>()
                                      .proposeAssignment(
                                        title: title,
                                        description: description,
                                        link: link,
                                        due: due,
                                        attachments: attachments,
                                      );
                                },
                              ),
            ],
          );
        },
      ),
    );
  }

  /// QA-only safe fallback while existing bubble/media widgets do not yet
  /// support a strictly local-only access path.
  Widget _buildCachedDm(BuildContext context) {
    final service = _screenService as DmChatService;
    return ListenableBuilder(
      listenable: service.cachedAccessChanges!,
      builder: (context, _) {
        if (!service.canReadCached) {
          _cachedHistoryFallback = null;
          return const Scaffold(body: Center(child: Text('Сохранённый чат недоступен.')));
        }
        return Scaffold(
          appBar: AppBar(title: Text(normalizeDmTitle(widget.title ?? ''))),
          body: Column(children: [Expanded(child: StreamBuilder<ChatMessagesViewState>(
            stream: _messagesStream,
            initialData: service.messagesViewState,
            builder: (context, snapshot) {
              if (!service.canReadCached) return const SizedBox.shrink();
              final view = snapshot.data ?? service.messagesViewState;
              if (const bool.fromEnvironment('CHAT_HISTORY_SNAPSHOT_FALLBACK_QA')) {
                final capabilities = service.cachedCapabilities;
                if (!historyEvictionInProgress && view.hasSnapshot && capabilities != null) {
                  final capturedChat = service.chatId;
                  final capturedOwner = service.currentUserId;
                  _cachedHistoryFallback = ScopedImmutableMessageSnapshot.capture(
                      capabilities: capabilities,
                      sourceCurrent: () => mounted && identical(widget.service, service) &&
                          service.canReadCached && service.chatId == capturedChat &&
                          service.currentUserId == capturedOwner &&
                          (widget.sessionIsCurrent?.call() ?? true),
                      alreadyLoaded: view.messages);
                }
                if (historyEvictionInProgress) {
                  final cached = _cachedHistoryFallback?.readable;
                  if (cached == null) {
                    return const Center(child: Text('Сохранённые сообщения временно недоступны.'));
                  }
                  return _buildCachedDmMessages(service, cached);
                }
              }
              if (!view.hasSnapshot) {
                return Center(child: Text(view.showError
                    ? 'Сохранённые сообщения недоступны.' : 'Открываем сохранённые сообщения…'));
              }
              return _buildCachedDmMessages(service, view.messages);
            },
          )), const CachedChatComposer()]),
        );
      },
    );
  }

  Widget _buildCachedDmMessages(DmChatService service, List<Message> source) {
              final messages = source.where((m) =>
                  (m.cardKind?.trim().isEmpty ?? true) &&
                  !ChatCardPreview.looksLikeCardJson(m.text) &&
                  m.type != MessageType.assignmentDraft &&
                  m.type != MessageType.assignmentPublished).toList();
              if (messages.isEmpty) return Center(child: Text(source.isEmpty
                  ? 'Сообщений пока нет' : 'Часть сообщений пока недоступна офлайн.'));
              return ChatMessageList(
                messages: messages,
                controller: _scroll,
                messageKeys: _messageKeys,
                search: _search,
                currentUserId: service.currentUserId,
                forceHideAvatars: true,
                noAvatarSpacing: true,
                hideAuthorLine: true,
                isDirectChat: true,
                showEntryNewBadge: false,
                selectingMessages: false,
                selectedMessageIds: const <String>{},
                onToggleSelect: null,
                onReply: (_) {},
                onLongPress: (_, __, ___, ____, _____, ______) {},
                onReplyTap: (_) {},
                onReact: (_, __) {},
                localOnlyBubbleBuilder: (message) => CachedChatMessageBubble(
                    message: message, service: service, showAuthor: false,
                    authorResolver: widget.cachedAuthorResolver),
              );
  }

  bool _canManageAssignments(BuildContext context) {
    try {
      return context.select((TeamCubit cubit) => cubit.state.isStarosta);
    } catch (_) {
      return false;
    }
  }

  String _teamKind(BuildContext context) {
    try {
      return context.select((TeamCubit cubit) => cubit.state.team.kind);
    } catch (_) {
      return 'subject';
    }
  }

  Future<void> _loadComposerCapabilities() async {
    if (!mounted) return;
    final isDm = widget.service.mode == ChatMode.dm;
    String teamKind = 'subject';
    bool isOrganizer = false;
    try {
      final st = context.read<TeamCubit>().state;
      teamKind = st.team.kind;
      isOrganizer = st.isStarosta;
    } catch (_) {}
    if (_composerCaps == null) {
      try {
        final chatId = await widget.service.ensureChatId();
        final cached = await _capsRepo.peekCache(chatId);
        if (!mounted) return;
        setState(() {
          _composerCaps = cached ??
              ChatComposerCapabilities.structuralLoading(
                teamKind: teamKind,
                isDm: isDm,
              );
          _capsLoading = cached == null;
        });
      } catch (_) {
        if (!mounted) return;
        setState(() {
          _composerCaps = ChatComposerCapabilities.structuralLoading(
            teamKind: teamKind,
            isDm: isDm,
          );
          _capsLoading = true;
        });
      }
    } else {
      setState(() => _capsLoading = false);
    }
    try {
      final chatId = await widget.service.ensureChatId();
      final caps = await _capsRepo.load(
        chatId,
        fallbackTeamKind: teamKind,
        isDm: isDm,
        localIsOrganizer: isOrganizer,
      );
      if (!mounted) return;
      setState(() {
        _composerCaps = caps;
        _capsLoading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _capsLoading = false);
    }
  }

  Future<void> _openTopicSelection(BuildContext context) async {
    if (_composerCaps?.canCreateTopicSelection != true) return;
    try {
      final teamId = context.read<TeamCubit>().state.team.id;
      final chatId = await SupabaseLearningRepository().getMainChatId(teamId);
      if (chatId.isEmpty || !context.mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => CreateTopicSelectionScreen(chatId: chatId),
        ),
      );
      unawaited(_loadComposerCapabilities());
    } catch (_) {}
  }

  Future<void> _openCollection(BuildContext context) async {
    if (_composerCaps?.canCreateCollection != true) return;
    if (!context.mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const CreateCollectionScreen()),
    );
    unawaited(_loadComposerCapabilities());
  }

  Future<void> _reactWhileOnline(String id, String emoji) async {
    if (mounted && !_serverUnavailable) {
      await widget.service.toggleReaction(id, emoji);
    }
  }

  void _showMessageActions(BuildContext ctx, Message m,
      {Rect? targetRect,
      Uint8List? bubbleBytes,
      String? replyPreview,
      Offset? fallbackPosition}) async {
    Rect? finalRect = targetRect;
    if (finalRect == null) {
      final bubbleKey = _bubbleBoundaryKeys[m.id];
      if (bubbleKey?.currentContext != null) {
        final renderObject = bubbleKey!.currentContext!.findRenderObject();
        if (renderObject is RenderBox && renderObject.hasSize) {
          final overlayBox = Overlay.of(ctx, rootOverlay: true)
              .context
              .findRenderObject() as RenderBox;
          final topLeft = renderObject.localToGlobal(
            Offset.zero,
            ancestor: overlayBox,
          );
          finalRect = topLeft & renderObject.size;
        }
      }
    }

    setState(() => _hoveredMessageId = m.id);
    try {
      await ca.ChatActions.showMessageActions(
        ctx,
        m,
        targetRect: finalRect,
        bubbleBytes: bubbleBytes,
        replyPreview: replyPreview,
        fallbackPosition: fallbackPosition,
        onReply: () => _setDraftReply(m),
        onForward: () async {
          await _startForwardSelection([m]);
        },
        onTogglePin: () async {
          if (!mounted || _serverUnavailable) return;
          try {
            await widget.service.pinMessage(m.id, !m.isPinned);
          } catch (_) {
            _showSnack(
                m.isPinned ? 'Не удалось открепить' : 'Не удалось закрепить');
          }
        },
        onDeleteIfAllowed: () async {
          if (mounted && !_serverUnavailable) {
            await widget.service.deleteMessage(m.id);
          }
        },
        onEditIfAllowed: _canEdit(m)
            ? () async {
                _editMessage(m);
              }
            : null,
        onReact: (emoji) => _reactWhileOnline(m.id, emoji),
        onSelect: () {
          _selectedIds.add(m.id);
          _setSelecting(true);
        },
      );
    } finally {
      if (mounted) setState(() => _hoveredMessageId = null);
    }
  }

  Future<void> _handlePackageMenuAction(Message m, String action) async {
    if (!mounted || _dmSessionChanged) return;
    if (_serverUnavailable && action != 'Скопировать' && action != 'Выбрать') return;
    switch (action) {
      case 'Ответить':
        _setDraftReply(m);
        break;
      case 'Скопировать':
        await ca.ChatActions.copyMessageToClipboard(m);
        break;
      case 'Изменить':
        if (_canEdit(m)) {
          _editMessage(m);
        }
        break;
      case 'Закрепить':
      case 'Открепить':
        try {
          await widget.service.pinMessage(m.id, !m.isPinned);
        } catch (_) {
          _showSnack(
              m.isPinned ? 'Не удалось открепить' : 'Не удалось закрепить');
        }
        break;
      case 'Переслать':
        await _startForwardSelection([m]);
        break;
      case 'Удалить':
        if (_canDelete(m)) {
          await widget.service.deleteMessage(m.id);
        }
        break;
      case 'Выбрать':
        _selectedIds.add(m.id);
        _setSelecting(true);
        break;
    }
  }

}

class _InlineEditBar extends StatelessWidget {
  const _InlineEditBar({
    required this.message,
    required this.onCancel,
  });

  final Message message;
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final preview = message.text.trim();
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 0),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: theme.colorScheme.primary.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: theme.colorScheme.primary.withValues(alpha: 0.24),
        ),
      ),
      child: Row(
        children: [
          Icon(
            Icons.edit_outlined,
            size: 18,
            color: theme.colorScheme.primary,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  onCancel == null ? 'Сохраняем…' : 'Редактирование',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.primary,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                if (preview.isNotEmpty)
                  Text(
                    preview,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ),
          IconButton(
            tooltip: 'Отменить редактирование',
            icon: const Icon(Icons.close_rounded),
            onPressed: onCancel,
          ),
        ],
      ),
    );
  }
}

class _DmBlockedComposerBar extends StatelessWidget {
  const _DmBlockedComposerBar({
    required this.iBlocked,
    required this.busy,
    this.onUnblock,
  });

  final bool iBlocked;
  final bool busy;
  final Future<void> Function()? onUnblock;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final label = iBlocked
        ? 'Вы заблокировали пользователя'
        : 'Личные сообщения недоступны';

    final safeBottom = MediaQuery.paddingOf(context).bottom;
    final bottomPad =
        safeBottom > 0 ? (safeBottom - 12).clamp(18.0, safeBottom) : 6.0;

    return Padding(
      padding: EdgeInsets.only(bottom: bottomPad),
      child: Container(
        width: double.infinity,
        margin: const EdgeInsets.fromLTRB(12, 6, 12, 6),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest.withValues(alpha: 0.7),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: scheme.outline.withValues(alpha: 0.22)),
        ),
        child: Row(
          children: [
            Icon(Icons.block, size: 18, color: scheme.onSurfaceVariant),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                label,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: scheme.onSurface,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            if (iBlocked && onUnblock != null)
              TextButton(
                onPressed: busy ? null : () => onUnblock!.call(),
                child: busy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: ProductLoadingIndicator(),
                      )
                    : const Text('Разблокировать'),
              ),
          ],
        ),
      ),
    );
  }
}

class _DmTitle extends StatelessWidget {
  const _DmTitle({required this.title, this.avatarUrl, required this.onTap});
  final String title;
  final String? avatarUrl;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final avatar = avatarUrl ?? '';
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircleAvatar(
              radius: 20,
              backgroundColor: colors.primaryContainer,
              backgroundImage:
                  avatar.isEmpty ? null : CachedNetworkImageProvider(avatar),
              child: avatar.isEmpty
                  ? Icon(Icons.person_outline_rounded,
                      size: 22, color: colors.onPrimaryContainer)
                  : null,
            ),
            const SizedBox(width: 10),
            Flexible(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleMedium?.copyWith(
                  color: colors.onSurface,
                  fontSize: 19,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
