import 'package:student_ui/student_ui.dart' show ProductLoadingIndicator;
import 'package:student_platform/src/ui/learning/widgets/authorized_file_image.dart';
import 'package:student_platform/src/ui/learning/widgets/reentry_image_gate.dart';
import 'package:student_platform/src/services/chat_file_access.dart';
import 'package:student_platform/src/core/auth_session_scope_host.dart';
import 'package:student_platform/src/core/app_connection_status.dart';
import 'package:student_platform/src/core/session_capabilities_host.dart';
import 'package:student_platform/src/core/qa_rotation_navigation_guard.dart';
// ignore_for_file: unnecessary_import, unused_import, unused_field, unused_element, dead_null_aware_expression, invalid_null_aware_operator, unused_local_variable, deprecated_member_use, unnecessary_null_comparison

import 'dart:async';
import 'package:student_platform/src/core/qa_no_automatic_writes.dart';
import 'package:student_platform/src/services/push/chat_read_progress.dart';
import 'package:flutter/foundation.dart';
import 'dart:io';
import 'package:flutter/material.dart';
import 'dart:typed_data';
import 'package:flutter/services.dart' as services;
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:image_picker/image_picker.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'dart:convert';

import '../state/team_cubit.dart';
import '../models/message.dart';
import '../models/assignment.dart';
import '../models/chat_file.dart';
import '../models/local_attach.dart';
import '../assignment_details_screen.dart';
import '../../../services/file_service.dart';
import 'chat/data/chat_repository.dart';
import 'chat/data/send_then_refresh.dart';
import 'chat/actions/chat_actions.dart' as ca;
import 'chat/edit_message_dialog.dart';
import 'chat/photo_send_choice.dart';
// ChatActions приходит через реэкспорт из widgets.dart
import '../global_cache.dart';
import '../account_draft_store.dart';
import '../draft_session_owner.dart';
import '../draft_recovery_journal.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:path_provider/path_provider.dart';
import 'package:super_clipboard/super_clipboard.dart';
// Рефакторенные виджеты и контроллеры
import 'chat/widgets.dart';
import 'chat/search/inline_search_bar.dart';
import 'chat/assignments/assignment_form_dialog.dart';
import 'chat/assignments/edit_assignment_dialog.dart';
import 'chat/chat_dialog_guard.dart';
import 'chat/current_reply.dart';
import 'chat/selection_bars.dart';
import 'chat/topics/create_topic_selection_screen.dart';
import 'chat/collections/create_collection_screen.dart';
import 'chat/data/chat_action_cards_cache.dart';
import 'chat/data/chat_composer_capabilities_repository.dart';
import 'chat/data/team_chat_send_access.dart';
import 'chat/composer/chat_composer_gate.dart';
import 'chat/models/chat_composer_capabilities.dart';
import 'chat/models/chat_card_envelope.dart';
import '../../chats/core/forward_payload.dart';
import '../../chats/data/blocks_api.dart';
import '../../chats/forward/forward_outbox.dart';
import '../../chats/forward/forward_outbox_host.dart';
import '../../chats/forward/durable_forward_outbox.dart';
import '../../chats/forward/confirm_ready_forward.dart';
import '../../chats/forward/sent_forward_sentinel.dart';
import '../../chats/forward/forward_send_gate.dart';
import '../../chats/forward/forward_picker.dart';
import '../../chats/forward/forward_pick_nav.dart';
import '../../../services/push/active_chat_tracker.dart';
import '../../../services/push/app_notifications_api.dart';
import '../../../utils/safe_debug_log.dart';
import '../utils/clipboard_paste_router.dart';

class _ClipboardFileKind {
  final FileFormat format;
  final String extension;
  final String mimeType;
  final bool isImage;

  const _ClipboardFileKind(
    this.format,
    this.extension,
    this.mimeType,
    this.isImage,
  );
}

class _ClipboardFilePayload {
  final Uint8List bytes;
  final String? fileName;
  final _ClipboardFileKind kind;

  const _ClipboardFilePayload({
    required this.bytes,
    required this.fileName,
    required this.kind,
  });
}

class ChatTab extends StatefulWidget {
  final bool isActive;
  final ValueChanged<bool>? onSelectingChanged;

  /// Completed-semester academic chat: view history/files only.
  final bool readOnly;

  /// Deeplink: scroll to and briefly highlight this message in chat history.
  final String? highlightMessageId;
  final int fileMessageRequest;
  final int searchRequest;

  const ChatTab({
    super.key,
    this.onSelectingChanged,
    this.readOnly = false,
    this.isActive = true,
    this.highlightMessageId,
    this.fileMessageRequest = 0,
    this.searchRequest = 0,
    this.forwardTargetOverride,
    this.copyForwardFileOverride,
    this.debugAfterDurableCancel,
  });
  @visibleForTesting
  final Future<ForwardTarget?> Function()? forwardTargetOverride;
  @visibleForTesting
  final Future<ForwardFileRef> Function(ForwardFileRef source, String targetChat)?
      copyForwardFileOverride;
  @visibleForTesting
  final Future<void> Function()? debugAfterDurableCancel;
  @override
  State<ChatTab> createState() => _ChatTabState();
}

class _ChatTabState extends State<ChatTab>
    with AutomaticKeepAliveClientMixin<ChatTab> {
  @override
  bool get wantKeepAlive => true;

  static const bool enableTypingIndicator = false;
  static const List<_ClipboardFileKind> _clipboardFileKinds = [
    _ClipboardFileKind(Formats.png, 'png', 'image/png', true),
    _ClipboardFileKind(Formats.jpeg, 'jpg', 'image/jpeg', true),
    _ClipboardFileKind(Formats.gif, 'gif', 'image/gif', true),
    _ClipboardFileKind(Formats.webp, 'webp', 'image/webp', true),
    _ClipboardFileKind(Formats.bmp, 'bmp', 'image/bmp', true),
    _ClipboardFileKind(Formats.svg, 'svg', 'image/svg+xml', true),
    _ClipboardFileKind(Formats.pdf, 'pdf', 'application/pdf', false),
    _ClipboardFileKind(Formats.doc, 'doc', 'application/msword', false),
    _ClipboardFileKind(
      Formats.docx,
      'docx',
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
      false,
    ),
    _ClipboardFileKind(Formats.xls, 'xls', 'application/vnd.ms-excel', false),
    _ClipboardFileKind(
      Formats.xlsx,
      'xlsx',
      'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      false,
    ),
    _ClipboardFileKind(
      Formats.ppt,
      'ppt',
      'application/vnd.ms-powerpoint',
      false,
    ),
    _ClipboardFileKind(
      Formats.pptx,
      'pptx',
      'application/vnd.openxmlformats-officedocument.presentationml.presentation',
      false,
    ),
    _ClipboardFileKind(Formats.csv, 'csv', 'text/csv', false),
    _ClipboardFileKind(Formats.md, 'md', 'text/markdown', false),
    _ClipboardFileKind(Formats.plainTextFile, 'txt', 'text/plain', false),
    _ClipboardFileKind(Formats.zip, 'zip', 'application/zip', false),
    _ClipboardFileKind(
        Formats.rar, 'rar', 'application/x-rar-compressed', false),
    _ClipboardFileKind(
      Formats.sevenZip,
      '7z',
      'application/x-7z-compressed',
      false,
    ),
  ];
  static final _ClipboardFileKind _genericClipboardImageKind =
      _ClipboardFileKind(
    SimpleFileFormat(mimeTypes: const ['image/*']),
    'png',
    'image/png',
    true,
  );

  final _ctrl = TextEditingController();
  late final ScrollController _scroll;
  final Map<String, Map<String, int>> _localReactions = {};
  final Map<String, GlobalKey> _messageKeys = {};
  final Map<String, GlobalKey> _bubbleBoundaryKeys = {};
  void _pruneBoundaryKeys(Set<String> aliveIds) {
    _bubbleBoundaryKeys.removeWhere((id, _) => !aliveIds.contains(id));
  }

  void _pruneMessageKeys(Set<String> aliveIds) {
    _messageKeys.removeWhere((id, _) => !aliveIds.contains(id));
  }

  // Контроллеры
  late final ChatScrollController _chatScroll;
  late final ChatSearchController _search;
  late final PinController _pinsCtl;
  late final ChatAttachmentsController _att;
  // Selection of messages
  bool _selectingMessages = false;
  final Set<String> _selectedMessageIds = {};
  // Authors I blocked — one RPC per screen open (no N+1).
  Set<String> _blockedUserIds = <String>{};
  final Set<String> _revealedBlockedMessageIds = <String>{};
  bool _loadingOlderMessages = false;
  bool _hasMoreOlderMessages = true;
  String? _trackedChatId;
  VoidCallback? _leaveActiveChat;
  Widget _reentryGate(TeamState state, Widget child) {
    final cachedImage = state.chatHasSnapshot && state.chat.any((message) =>
        (message.attachments ?? const <ChatFile>[])
            .any((file) => file.isImage && file.fileUrl.isNotEmpty));
    return ReentryImageGate(
      key: ValueKey('${context.read<TeamCubit>().state.team.id}:${ChatFileAccess.userId}:${ChatFileAccess.generation}'),
      // QA retains its broader behaviour. In an ordinary build the cover is
      // armed only when the first frame already has a snapshot with an image.
      // ReentryImageGate decides once and never hides a visible list later.
      initiallyArmed: const bool.fromEnvironment('CHAT_REENTRY_GATE_QA') || cachedImage,
      readyForReveal: state.chatHasSnapshot || state.chatError,
      child: child,
    );
  }
  // флаг и чип превью «пакет сообщений» в композере
  bool _forwardPackageAttached = false;
  bool _preparingForward = false;
  bool _forwardPreparationFailed = false;
  int _forwardPreparationGeneration = 0;
  final List<String> _forwardSelectedIds = [];
  final List<String> _stagedForwardFileIds = [];
  DurableForwardOutbox? _durableForwardStore;
  DurableForwardReceipt? _durableForward;
  String? _displayedForwardOperation;
  final Set<String> _requiredForwardFileIds = {};
  final _capsRepo = ChatComposerCapabilitiesRepository();
  ChatComposerCapabilities? _composerCaps;

  TeamChatSendAccess? _sendAccess;
  int _sendAccessRequest = 0;
  bool _sendAccessLoading = false;
  AppConnectionStatus? _connection;
  bool _recheckSendOnReconnect = false;
  bool _chatRouteCurrent = true;

  bool _serverUnavailable = false;
  bool get _hasComposerAccess => !widget.readOnly &&
      _sendAccess == TeamChatSendAccess.allowed && _draftCanEdit;
  bool get _canSend => _hasComposerAccess &&
      !_serverUnavailable && !_recheckSendOnReconnect;

  String? get _connectionComposerStatus {
    if (_serverUnavailable) return ChatComposerGate.offlineStatus;
    if (!_recheckSendOnReconnect) return null;
    return _sendAccessLoading
        ? 'Проверяем право отправки…'
        : 'Не удалось проверить отправку. Повторить';
  }

  bool _capsLoading = true;
  bool _canDeleteMessage(Message m) {
    final uid = Supabase.instance.client.auth.currentUser?.id;
    if (uid == null || uid.isEmpty || m.authorId != uid) return false;
    return DateTime.now().difference(m.at) <= const Duration(hours: 12);
  }

  void _exitSelection() {
    _selectedMessageIds.clear();
    _setSelecting(false);
  }

  void _showSelectionSnack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  List<Message> _selectedMessagesFrom(List<Message> list) {
    return list.where((m) => _selectedMessageIds.contains(m.id)).toList()
      ..sort((a, b) => a.at.compareTo(b.at));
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

  Future<void> _copySelectedMessages(List<Message> selected) async {
    if (selected.isEmpty) {
      _showSelectionSnack('Нечего копировать');
      return;
    }
    if (selected.length == 1) {
      try {
        await ca.ChatActions.copyMessageToClipboard(selected.first);
        _showSelectionSnack('Скопировано');
      } catch (_) {
        _showSelectionSnack('Не удалось скопировать');
      }
      return;
    }
    final text = selected
        .map(ca.ChatActions.copyTextForMessage)
        .where((t) => t.isNotEmpty)
        .join('\n\n');
    if (text.isEmpty) {
      _showSelectionSnack('Нечего копировать');
      return;
    }
    await services.Clipboard.setData(services.ClipboardData(text: text));
    _showSelectionSnack('Скопировано');
  }

  Future<void> _deleteSelectedMessages(List<Message> selected) async {
    final deletable = selected.where(_canDeleteMessage).toList();
    if (deletable.isEmpty) {
      _showSelectionSnack(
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
    if (!guard.isCurrent || confirmed != true || !mounted || !_canSend) return;

    for (final m in deletable) {
      if (!mounted || !guard.isCurrent || !_canSend) return;
      try {
        await context.read<TeamCubit>().removeMessage(m.id);
      } catch (_) {
        if (!mounted || !guard.isCurrent) return;
        _showSelectionSnack('Не удалось удалить сообщение');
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

  bool _canEditMessage(Message m) => canEditOwnTextMessage(
        m,
        Supabase.instance.client.auth.currentUser?.id,
      );

  Future<void> _editMessage(Message m) async {
    await showEditMessageDialog(
      context,
      initialText: m.text,
      onSave: (text) async {
        if (!mounted || !_canSend) throw StateError('Chat is read-only');
        final updated =
            await context.read<TeamCubit>().editOwnMessage(m.id, text);
        if (updated == null) {
          throw Exception('edit_failed');
        }
      },
    );
  }

  void _setSelecting(bool value) {
    if (_selectingMessages == value) {
      widget.onSelectingChanged?.call(value);
      return;
    }
    _chatScroll.keepVisibleMessage(() {
      setState(() => _selectingMessages = value);
      widget.onSelectingChanged?.call(value);
    });
  }

  bool _showJump = false;
  Message? _replyTo;
  // Временная подсветка активного сообщения при открытом меню действий
  String? _actionsHoverId;
  String? _deeplinkHighlightId;
  bool _deeplinkHighlightStarted = false;

  final Set<String> _typingUsers = {};
  Timer? _myTypingOff;
  List<String> get _visibleTypingUsers =>
      _typingUsers.where((name) => name != 'Вы').toList();
  bool get _someoneTyping =>
      enableTypingIndicator && _visibleTypingUsers.isNotEmpty;

  // Блокировка повторных отправок и индикатор фоновых загрузок
  bool _isSending = false;
  bool get _isUploadingAttachments => _preparingForward || _att.hasActiveUploads;
  bool get _hasFailedAttachments => _forwardPreparationFailed || _att.hasFailedUploads;

  // Файлы в чате
  final FileService _fileService = FileService();
  late final ChatRepository _repo;
  // «граница на входе»: момент времени, до которого было прочитано при открытии
  DateTime? _entrySeenAt;
  // Показывать ли «Новые сообщения» в эту сессию (замораживаем на входе)
  bool _showEntryNewBadge = false;
  String _lastPrecachedImageSignature = '';
  String _lastHydratedActionCardsSignature = '';
  String? _boundActionCardsChatId;

  // Глобальный кэш
  final GlobalCache _globalCache = GlobalCache();
  final _accountDraftStore = AccountDraftStore();
  DraftSessionOwner? _draftOwner;
  DraftSessionSeed? _draftSeed;
  late final bool _scopedRoute;
  bool get _sessionUnavailable =>
      _scopedRoute && _draftSeed?.matchesCurrentIdentity != true;
  AccountDraftWriter? _draftWriter;
  int _draftRevision = 0;
  bool _draftHydrating = false;
  bool _disposingDraft = false;
  bool _draftReady = false;
  bool _draftPreparing = false;
  bool _draftError = false;
  bool _commitHydratedPending = false;
  bool _legacyDraftAvailable = false;
  Map<String, dynamic>? _recoveredScopedDraft;
  // send_chat_message has no server-side idempotency key. An interrupted
  // request may have committed even when this process never saw a response.
  ({String clientId, String text, String? replyId})? _pendingTextSend;
  bool get _matchesPendingText {
    final attempt = _pendingTextSend;
    return attempt != null && _att.pending.isEmpty &&
        attempt.text == _ctrl.text.trim() && attempt.replyId == _replyTo?.id;
  }
  bool get _draftCanEdit =>
      (_draftOwner?.canRead ?? _draftSeed?.confirm()?.canRead ?? false);
  final _recoveryJournal = DraftRecoveryJournal();
  List<Map<String, dynamic>> _recoveryDrafts = const [];
  final _readProgress = ChatReadProgress();
  late final AppLifecycleListener _readLifecycle;
  Timer? _seenDebounce; // ➜ NEW: debounce для автопрочтения
  String? _lastRenderedLastId; // ➜ NEW: отслеживаем последний id в ленте
  ForwardPayload? _stagedForward; // пакет для пересылки из других чатов

  bool _isMessageMatched(Message m, String query) {
    if (_blockedUserIds.contains(m.authorId.trim()) &&
        !_revealedBlockedMessageIds.contains(m.id) &&
        !m.isSystem &&
        m.type != MessageType.assignmentDraft &&
        m.type != MessageType.assignmentPublished &&
        (m.assignmentId ?? '').isEmpty) {
      return false;
    }
    return ChatSearchController.matchesMessage(m, query);
  }
  // removed: legacy file cache fetch; composer picked image not used

  final FocusNode _composerFocus = FocusNode();

  // ID текущего чата для черновиков
  String? _currentChatId;

  // removed: assignment scale/text boost constants

  static const services.MethodChannel _keyboardChannel =
      services.MethodChannel('keyboard_image_channel');

  // Инициализация границы «видел до» на входе
  Future<void> _initEntryBoundary() async {
    try {
      final teamId = context.read<TeamCubit>().state.team.id;
      final chatId = await _getChatIdForTeam(teamId);
      final seenAtRaw = await _repo.getLastSeenAt(chatId: chatId);
      DateTime? entry = seenAtRaw?.toUtc();

      if (entry == null) {
        try {
          final unread = await _repo.getUnreadInChat(chatId);
          final firstId = unread['first_unread_id'] as String?;
          if (firstId != null && firstId.isNotEmpty) {
            final listNow = context.read<TeamCubit>().state.chat;
            final idx = listNow.indexWhere((m) => m.id == firstId);
            if (idx != -1) {
              final t = listNow[idx].at.toUtc();
              entry = t.subtract(const Duration(microseconds: 1));
            }
          }
        } catch (_) {}
      }

      // ВАЖНО: границу всегда сохраняем, а флаг показываемости фиксируем отдельно
      bool showBadge = false;
      if (entry != null) {
        try {
          final unread = await _repo.getUnreadInChat(chatId);
          final String? firstId = unread['first_unread_id'] as String?;
          final int unreadCount =
              (unread['unread_count'] ?? unread['count'] ?? 0) as int;
          showBadge =
              (firstId != null && firstId.isNotEmpty) || unreadCount > 0;
        } catch (_) {
          final listNow = context.read<TeamCubit>().state.chat;
          showBadge = listNow.any((m) => m.at.toUtc().isAfter(entry!));
        }
      }
      if (!mounted) return;
      setState(() {
        _entrySeenAt = entry; // freeze boundary на всю сессию
        _showEntryNewBadge = showBadge; // freeze показываемость на момент входа
      });
    } catch (_) {}
  }

  Future<void> _loadBlockedUserIds() async {
    try {
      final ids = await BlocksApi.getMyBlockedUserIds();
      if (!mounted) return;
      setState(() => _blockedUserIds = ids);
    } catch (e) {
      debugPrint('[ChatTab] getMyBlockedUserIds error: $e');
    }
  }

  @override
  void initState() {
    super.initState();
    _readLifecycle = AppLifecycleListener(onResume: () {
      unawaited(_connection?.refresh());
      _scheduleSeenCheck();
      if (widget.isActive) unawaited(_refreshSendAccess());
    });
    final scope = AuthSessionScopeHost.maybeRead(context);
    _scopedRoute = scope != null;
    _draftSeed = DraftSessionSeed.capture(scope);
    _currentChatId = context.read<TeamCubit>().state.team.id;
    DraftRecoveryJournal.changes.addListener(_onDraftJournalChanged);
    _scroll = ScrollController();
    _scroll.addListener(_onScroll);
    _ctrl.addListener(_onMyTyping);

    // Инициализируем контроллеры
    _chatScroll = ChatScrollController(_scroll, _messageKeys);
    _search = ChatSearchController();
    _pinsCtl = PinController();
    _att = ChatAttachmentsController(
        _fileService, _globalCache, Supabase.instance.client,
        authScope: AuthSessionScopeHost.maybeRead(context),
        capabilities: SessionCapabilitiesHost.maybeRead(context),
        rotationReceipt: QaRotationNavigationGuard.maybeRead(context))
      ..addListener(() {
        if (mounted) {
          setState(() {});
          if (!_draftHydrating) {
            _draftRevision++;
            if (_draftReady) _saveDraftDebounced();
            else unawaited(_saveDraft());
          }
        }
      });
    _repo = ChatRepository(
        supabase: Supabase.instance.client, fileService: _fileService);

    _search.field.addListener(() {
      if (mounted && _search.isActive) {
        _search.recompute(
            context.read<TeamCubit>().state.chat, _isMessageMatched);
      }
    });
    _search.bindScroll(_chatScroll,
        active: () => mounted && widget.isActive && _chatRouteCurrent && !_selectingMessages,
        messages: () => context.read<TeamCubit>().state.chat);

    // Добавляем слушатель потери фокуса для сохранения черновика
    _composerFocus.addListener(() {
      if (!_composerFocus.hasFocus) {
        _forceSaveDraft();
      }
    });

    // Загружаем файлы для старых сообщений
    _loadOldFiles();

    // One blocked-authors snapshot for this group/team screen.
    // ignore: discarded_futures
    _loadBlockedUserIds();

    // Composer + capabilities (stable menu; independent of message list).
    unawaited(_refreshSendAccess());
    // ignore: discarded_futures
    _loadComposerCapabilities();

    // Показываем статистику кэша
    _globalCache.showCacheStats();

    // Подписываемся на изменения чата
    // context.read<TeamCubit>().stream.listen((state) {
    //   if (mounted) {
    //     setState(() {
    //       _messages = state.chat;
    //     });
    //   }
    // });

    _keyboardChannel.setMethodCallHandler((call) async {
      if (call.method == 'onKeyboardImagePicked' || call.method == 'onPicked') {
        if (!mounted || !widget.isActive || !_canSend) return null;
        final path = (call.arguments ?? '') as String;
        if (path.isNotEmpty) {
          final current = _captureAttachmentTarget();
          final size = await File(path).length();
          if (!current()) return null;
          await _queueAndUploadAttachment(LocalAttach(
            path: path,
            name: path.split(RegExp(r'[\\/]')).last,
            mimeType: 'image/jpeg',
            size: size,
            isImage: true,
          ), guard: current);
        }
      }
      return null;
    });

    // Устанавливаем ID чата и восстанавливаем черновик
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _sessionUnavailable) return;
      // Получаем ID чата из TeamCubit
      final teamId = context.read<TeamCubit>().state.team.id;
      _currentChatId = teamId;
      unawaited(_initDraftAndForward());

      // Асинхронно фиксируем «границу на входе» по last_read_at / first_unread_id
      _initEntryBoundary();

      // Плавно скроллим вниз после инициализации
      _jumpToBottom();
      // ➜ NEW: если сразу внизу — отметить прочитанным
      final list = context.read<TeamCubit>().state.chat;
      if (list.isNotEmpty && _chatScroll.atBottom()) {
        _markReadSafely(list.last.id);
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The owner may change before the draft writer starts observing auth.
    if (_scopedRoute) AuthSessionScopeHost.maybeOf(context);
    if (_sessionUnavailable && _selectingMessages) {
      _selectingMessages = false;
      _selectedMessageIds.clear();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_selectingMessages) widget.onSelectingChanged?.call(false);
      });
    }
    final wasCurrent = _chatRouteCurrent;
    _chatRouteCurrent = ModalRoute.isCurrentOf(context) ?? true;
    final connection = AppConnectionStatusHost.maybeOf(context);
    if (!identical(connection, _connection)) {
      _connection?.removeListener(_onConnectionChanged);
      _connection = connection;
      _serverUnavailable = connection?.value == false;
      _connection?.addListener(_onConnectionChanged);
      if (_serverUnavailable) _pauseSendAccess();
    }
    if (!wasCurrent && _chatRouteCurrent) {
      if (widget.isActive) _scheduleSeenCheck();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _recheckAfterReconnect();
      });
    }
  }

  void _pauseSendAccess() {
    _sendAccessRequest++;
    _sendAccessLoading = false;
    _recheckSendOnReconnect = true;
    _draftSaveTimer?.cancel();
    _composerFocus.unfocus();
  }

  void _onConnectionChanged() {
    if (!mounted) return;
    final reachable = _connection?.value;
    if (_serverUnavailable && reachable == true && _chatRouteCurrent && widget.isActive) {
      _scheduleSeenCheck();
    }
    if (reachable != null) _serverUnavailable = !reachable;
    if (_serverUnavailable) _pauseSendAccess();
    if (reachable == true) _draftWriter?.resumePersistence();
    setState(() {});
    _recheckAfterReconnect();
  }

  void _recheckAfterReconnect() {
    if (_connection?.value == true &&
        _recheckSendOnReconnect && _chatRouteCurrent && widget.isActive) {
      unawaited(_refreshSendAccess());
    }
  }

  @override
  void didUpdateWidget(covariant ChatTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isActive && oldWidget.searchRequest != widget.searchRequest) {
      _search.setActive(true);
    }
    if (oldWidget.fileMessageRequest != widget.fileMessageRequest ||
        oldWidget.highlightMessageId != widget.highlightMessageId) {
      if (_search.isActive) _search.setActive(false);
      _deeplinkHighlightStarted = false;
      _deeplinkHighlightId = null;
    }
    if (oldWidget.readOnly != widget.readOnly) {
      _sendAccessRequest++;
      _sendAccess = null;
      _sendAccessLoading = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_refreshSendAccess());
      });
    }
    if (!oldWidget.isActive && widget.isActive) {
      _scheduleSeenCheck();
      unawaited(_refreshSendAccess());
    }
  }

  @override
  void dispose() {
    _connection?.removeListener(_onConnectionChanged);
    _readLifecycle.dispose();
    _disposingDraft = true;
    DraftRecoveryJournal.changes.removeListener(_onDraftJournalChanged);
    final boundCardsChat = _boundActionCardsChatId;
    if (boundCardsChat != null && boundCardsChat.isNotEmpty) {
      unawaited(ChatActionCardsCache.instance.unbindRealtime(boundCardsChat));
      _boundActionCardsChatId = null;
    }
    _leaveActiveChat?.call();
    // ➜ NEW: финальная подстраховка
    try {
      final list = context.read<TeamCubit>().state.chat;
      if (list.isNotEmpty && _chatScroll.atBottom()) _markReadSafely(list.last.id);
    } catch (_) {}
    // Принудительно сохраняем черновик перед уничтожением
    _forceSaveDraft();
    _draftOwner?.changes.removeListener(_onDraftOwnerChanged);
    _draftWriter?.close();

    // Попробуем гарантированно скрыть системную клавиатуру
    try {
      FocusManager.instance.primaryFocus?.unfocus();
      services.SystemChannels.textInput.invokeMethod('TextInput.hide');
    } catch (_) {}
    // И попросим нативный слой убрать captureView, если он использовался
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      unawaited(_keyboardChannel.invokeMethod<void>('dispose')
          .onError<services.MissingPluginException>((_, __) {}));
    }

    _seenDebounce?.cancel();
    _scroll.removeListener(_onScroll);
    _ctrl.removeListener(_onMyTyping);
    _scroll.dispose();
    _ctrl.dispose();
    _composerFocus.dispose();
    _myTypingOff?.cancel();
    _draftSaveTimer?.cancel();

    // Уничтожаем контроллеры
    _keyboardChannel.setMethodCallHandler(null);
    _search.dispose();
    if (const bool.fromEnvironment('CHAT_ATTACHMENT_SESSION_FENCE_QA')) _att.dispose();
    super.dispose();
  }

  void _onScroll() {
    final show = !_chatScroll.atBottom();
    if (show != _showJump) {
      _showJump = show;
      if (mounted) setState(() {});
    }

    if (!_search.isSearching && _isNearHistoryTop()) {
      _loadOlderMessages();
    }

    // ➜ NEW: если внизу ленты — помечаем чат прочитанным до последнего сообщения
    if (_chatScroll.atBottom()) {
      final list = context.read<TeamCubit>().state.chat;
      if (list.isNotEmpty) {
        final last = list.last;
        _markReadSafely(last.id);
      }
    }
  }

  void _precacheRecentChatImages(List<Message> messages) {
    final urls = <String>[];
    for (final message in messages.reversed) {
      for (final file in message.attachments ?? const <ChatFile>[]) {
        if (file.isImage && file.fileUrl.isNotEmpty) {
          urls.add(file.fileUrl);
          if (urls.length >= 6) break;
        }
      }
      if (urls.length >= 6) break;
    }

    if (urls.isEmpty) return;
    final signature = urls.join('|');
    if (signature == _lastPrecachedImageSignature) return;
    _lastPrecachedImageSignature = signature;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      for (final url in urls) {
        // The visible image has its own error state. A stale or denied
        // background prefetch must not report an uncaught framework error.
        precacheImage(AuthorizedFileImageProvider(url), context,
            onError: (_, __) {});
      }
    });
  }

  /// Stage 13.12: single batch RPC per page load for every visible
  /// topic_selection/collection card, instead of each [TopicSelectionCard]/
  /// [CollectionCard] independently listing the whole chat's actions.
  void _hydrateActionCards(List<Message> messages) {
    String? chatId;
    final ids = <String>[];
    for (final m in messages) {
      final kind = m.cardKind;
      final entityId = m.cardEntityId;
      if (kind == null || kind.isEmpty || entityId == null || entityId.isEmpty) {
        continue;
      }
      chatId ??= m.chatId.isNotEmpty ? m.chatId : null;
      ids.add('$kind:$entityId');
    }
    if (chatId == null || ids.isEmpty) return;

    final signature = '$chatId::${ids.join(',')}';
    if (signature == _lastHydratedActionCardsSignature) return;
    _lastHydratedActionCardsSignature = signature;

    unawaited(
      ChatActionCardsCache.instance.hydrateForMessages(chatId, messages),
    );
    // Bind Realtime once per ChatTab/chatId — not on every hydrate signature.
    if (_boundActionCardsChatId != chatId) {
      final prev = _boundActionCardsChatId;
      if (prev != null && prev.isNotEmpty) {
        unawaited(ChatActionCardsCache.instance.unbindRealtime(prev));
      }
      _boundActionCardsChatId = chatId;
      unawaited(ChatActionCardsCache.instance.bindRealtime(chatId));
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
    final anchor = fromSearch ? null : _chatScroll.capturePrependAnchor();
    final cubit = context.read<TeamCubit>();
    _loadingOlderMessages = true;
    if (mounted) setState(() {});

    try {
      final loaded = await cubit.loadOlderMessages(limit: 50);
      if (!mounted || !identical(cubit, context.read<TeamCubit>())) return false;
      if (loaded.length < 50) {
        _hasMoreOlderMessages = false;
      }
      if (!_search.isSearching) await _chatScroll.restorePrependAnchor(anchor);
      return true;
    } catch (_) {
      // Keep hasMore so a failed page load can be retried.
      return false;
    } finally {
      _loadingOlderMessages = false;
      if (mounted) setState(() {});
    }
  }

  // ➜ NEW: помощник для вызова RPC mark_read
  Future<void> _markReadSafely(String lastMsgId) async {
    if (qaNoAutomaticWrites || !widget.isActive || _serverUnavailable ||
        _sessionUnavailable) return;
    try {
      final cubit = context.read<TeamCubit>();
      final teamId = cubit.state.team.id;
      final message = cubit.state.chat.lastOrNull;
      final owner = captureChatReadOwner(context);
      if (owner == null || message == null || message.id != lastMsgId) return;
      final route = ModalRoute.of(context);
      bool current() => mounted && widget.isActive && !_serverUnavailable &&
          !_sessionUnavailable && owner.current() &&
          !cubit.isClosed && cubit.state.team.id == teamId && (route?.isCurrent ?? true);
      Future<String>? chat;
      Future<String> resolveChat() => chat ??= _getChatIdForTeam(teamId);
      await _readProgress.mark(scope: (owner.session, teamId), messageId: lastMsgId,
          current: current, markCursor: () async {
            final id = await resolveChat();
            if (id.isEmpty || !current()) throw StateError('Chat unavailable');
            await _repo.markRead(chatId: id, messageId: lastMsgId);
          }, syncNotifications: () async {
            final id = await resolveChat();
            if (id.isEmpty || !current()) throw StateError('Chat unavailable');
            await AppNotificationsApi().markReadForChat(id,
                through: (messageId: lastMsgId, at: message.at), isCurrent: current);
          });
    } catch (_) {
      if (kDebugMode) debugPrint('[ChatTab] read sync pending');
    }
  }

  bool Function() _captureAttachmentTarget() {
    final owner = ChatFileAccess.userId;
    final session = ChatFileAccess.currentSessionBinding;
    final epoch = ChatFileAccess.generation;
    final cubit = context.read<TeamCubit>();
    final teamId = cubit.state.team.id;
    // The photo choice completes before didChangeDependencies reflects the pop.
    final route = ModalRoute.of(context);
    return () => mounted && widget.isActive && (route?.isCurrent ?? true) && _canSend &&
        !_selectingMessages && !_sessionUnavailable &&
        owner != null && session != null &&
        owner == ChatFileAccess.userId && session == ChatFileAccess.currentSessionBinding &&
        epoch == ChatFileAccess.generation && identical(cubit, context.read<TeamCubit>()) &&
        cubit.state.team.id == teamId;
  }

  Future<void> _pickAndUploadFileForComposer() async {
    final current = _captureAttachmentTarget();
    final file = await _fileService.pickFile();
    if (file == null || !current()) return;

    final path = file.path;
    final lower = path.toLowerCase();
    final isImage = lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.png') ||
        lower.endsWith('.gif') ||
        lower.endsWith('.webp');
    final attached = LocalAttach(
      path: path,
      name: path.split(RegExp(r'[\\/]')).last,
      mimeType: isImage
          ? (lower.endsWith('.png')
              ? 'image/png'
              : lower.endsWith('.gif')
                  ? 'image/gif'
                  : lower.endsWith('.webp')
                      ? 'image/webp'
                      : 'image/jpeg')
          : 'application/octet-stream',
      size: await file.length(),
      isImage: isImage,
    );
    await _queueAndUploadAttachment(attached, guard: current);
  }

  Future<void> _queueAndUploadAttachments(List<LocalAttach> files,
      {bool Function()? guard}) async {
    if (files.isEmpty || !mounted || !(guard?.call() ?? true)) return;

    final teamId = context.read<TeamCubit>().state.team.id;
    final chatId = await _getChatIdForTeam(teamId);
    if (!mounted || !(guard?.call() ?? true) ||
        context.read<TeamCubit>().state.team.id != teamId) return;
    var added = 0;
    var skipped = 0;

    for (final file in files) {
      if (_att.add(file)) {
        added++;
        unawaited(_att.upload(file, teamId: teamId, chatId: chatId));
      } else {
        skipped++;
      }
    }

    if (skipped > 0 && mounted) {
      final message = added > 0
          ? 'Добавлено $added. Остальное: лимит ${ChatAttachmentsController.maxFiles} файла или дубль.'
          : 'Можно добавить не больше ${ChatAttachmentsController.maxFiles} файлов, дубли не добавляются';
      _showSnack(message);
    }
  }

  Future<void> _queueAndUploadAttachment(LocalAttach file,
      {bool Function()? guard}) async {
    await _queueAndUploadAttachments([file], guard: guard);
  }

  Future<void> _pasteFileFromClipboard() async {
    final current = _captureAttachmentTarget();
    if (!current()) return;
    try {
      await routeClipboardPaste<_ClipboardFilePayload>(
        isCurrent: current,
        readFile: () async {
          final clipboard = SystemClipboard.instance;
          if (clipboard == null) return null;
          final reader = await clipboard.read();
          if (!current()) return null;
          return _readClipboardFile(reader);
        },
        readText: () async => (await services.Clipboard.getData(services.Clipboard.kTextPlain))?.text,
        insertText: _insertPlainText,
        onEmpty: () => _showSnack('В буфере нет файла, изображения или текста'),
        attachFile: (pasted) async {
          if (!current()) return;
          final dir = await getTemporaryDirectory();
          if (!current()) return;
          final pasteDir = Directory('${dir.path}${Platform.pathSeparator}chat_clipboard');
          final exists = await pasteDir.exists();
          if (!current()) return;
          if (!exists) {
            await pasteDir.create(recursive: true);
            if (!current()) return;
          }
          final name = _safeClipboardFileName(pasted.fileName, pasted.kind.extension);
          final file = File('${pasteDir.path}${Platform.pathSeparator}${DateTime.now().microsecondsSinceEpoch}_$name');
          if (!current()) return;
          await file.writeAsBytes(pasted.bytes, flush: true);
          if (!current()) {
            if (await file.exists()) await file.delete();
            return;
          }
          await _attachClipboardFile(file:file, name:name, mimeType:pasted.kind.mimeType,
              isImage:pasted.kind.isImage, guard:current);
        },
      );
    } catch (e) {
      safeDebugLog('[ChatTab] paste file failed: ${e.runtimeType}');
      if (current()) _showSnack('Не удалось вставить файл из буфера');
    }
  }

  void _insertPlainText(String text) {
    final selection = _ctrl.selection;
    final value = _ctrl.text;
    final start = selection.isValid
        ? selection.start.clamp(0, value.length)
        : value.length;
    final end =
        selection.isValid ? selection.end.clamp(0, value.length) : value.length;
    final nextText = value.replaceRange(start, end, text);
    final cursor = start + text.length;
    _ctrl.value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: cursor),
    );
  }

  Future<void> _attachClipboardFile({
    required File file,
    required String name,
    required String mimeType,
    required bool isImage,
    required bool Function() guard,
  }) async {
    if (!guard()) return;
    final size = await file.length();
    if (!guard()) return;
    final attached = LocalAttach(
      path: file.path, name: name, mimeType: mimeType, size: size, isImage: isImage,
      uploadStatus: LocalAttachUploadStatus.queued,
    );
    // Never reuse a file ID belonging to an existing message or another chat.
    await _queueAndUploadAttachment(attached, guard: guard);
  }

  Future<_ClipboardFilePayload?> _readClipboardFile(
    ClipboardReader reader,
  ) async {
    final suggestedName = await reader.getSuggestedName();

    for (final kind in _clipboardFileKinds) {
      // Plain text is not a file merely because Android exposes text/plain.
      if (kind.mimeType.startsWith('text/') &&
          (suggestedName == null || suggestedName.trim().isEmpty)) continue;
      final bytes = await _readClipboardBytes(reader, kind.format);
      if (bytes != null && bytes.isNotEmpty) {
        return _ClipboardFilePayload(
          bytes: bytes,
          fileName: suggestedName,
          kind: kind,
        );
      }
    }
    final genericImageBytes =
        await _readClipboardBytes(reader, _genericClipboardImageKind.format);
    if (genericImageBytes != null && genericImageBytes.isNotEmpty) {
      return _ClipboardFilePayload(
        bytes: genericImageBytes,
        fileName: suggestedName,
        kind: _genericClipboardImageKind,
      );
    }

    final fileUri = await reader.readValue(Formats.fileUri);
    if (fileUri != null && fileUri.isScheme('file')) {
      final file = File(fileUri.toFilePath());
      if (await file.exists()) {
        final name = file.uri.pathSegments.isNotEmpty
            ? file.uri.pathSegments.last
            : suggestedName;
        final kind = _kindFromName(name ?? file.path);
        return _ClipboardFilePayload(
          bytes: await file.readAsBytes(),
          fileName: name,
          kind: kind,
        );
      }
    }

    return null;
  }

  Future<Uint8List?> _readClipboardBytes(
    ClipboardReader reader,
    FileFormat format,
  ) {
    final completer = Completer<Uint8List?>();
    final progress = reader.getFile(
      format,
      (file) async {
        try {
          completer.complete(await file.readAll());
        } catch (e) {
          completer.completeError(e);
        }
      },
      onError: (error) => completer.completeError(error),
    );
    if (progress == null) {
      completer.complete(null);
    }
    return completer.future;
  }

  _ClipboardFileKind _kindFromName(String name) {
    final lower = name.toLowerCase();
    for (final kind in _clipboardFileKinds) {
      if (lower.endsWith('.${kind.extension}')) return kind;
    }
    return _ClipboardFileKind(
      SimpleFileFormat(mimeTypes: const ['application/octet-stream']),
      'bin',
      'application/octet-stream',
      false,
    );
  }

  String _safeClipboardFileName(String? rawName, String extension) {
    final fallback = 'clipboard_${DateTime.now().millisecondsSinceEpoch}';
    var name = (rawName ?? fallback).trim();
    if (name.isEmpty) name = fallback;
    name = name.split('?').first.split(RegExp(r'[\\/]')).last.trim();
    name = name.replaceAll(RegExp(r'[<>:"|?*\x00-\x1F]'), '_');
    if (!name.toLowerCase().endsWith('.$extension')) {
      name = '$name.$extension';
    }
    return name;
  }

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  Future<void> _createAssignmentFromComposerAction() async {
    if (!_canSend || _composerCaps?.canProposeAssignment != true) return;
    final res = await showAssignmentFormDialog(context);
    if (res == null || !mounted || !_canSend) return;

    try {
      await context.read<TeamCubit>().proposeAssignment(
            title: res.$1,
            description: res.$2,
            link: res.$3,
            due: res.$4,
            attachments: res.$5,
          );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Не удалось создать задание в чате. Попробуйте ещё раз.',
          ),
        ),
      );
    }
  }

  void _onMyTyping() {
    if (_draftHydrating) return;
    _draftRevision++;
    // Обновляем typing без setState для избежания лишних обновлений
    _typingUsers.add('Вы');
    _myTypingOff?.cancel();
    _myTypingOff = Timer(const Duration(seconds: 2), () {
      if (!mounted) return;
      _typingUsers.remove('Вы');
    });

    // Сохраняем черновик при изменении текста (с задержкой для избежания частых сохранений)
    if (_draftReady) _saveDraftDebounced();
    else unawaited(_saveDraft());
  }

  Timer? _draftSaveTimer;
  void _saveDraftDebounced() {
    _draftSaveTimer?.cancel();
    _draftSaveTimer = Timer(const Duration(milliseconds: 300), () {
      _saveDraft();
    });
  }

  // Принудительно сохраняем черновик перед выходом
  void _forceSaveDraft() {
    _draftSaveTimer?.cancel();
    _saveDraft();
  }

  // removed: time helpers and key helpers moved to extracted widgets

  Future<void> _jumpToBottom() async {
    await _chatScroll.jumpToBottom();
  }

  Future<void> _jumpToBottomAfterSend() async {
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    await _jumpToBottom();
    await Future<void>.delayed(const Duration(milliseconds: 180));
    if (!mounted) return;
    await _jumpToBottom();
    await Future<void>.delayed(const Duration(milliseconds: 420));
    if (!mounted) return;
    await _jumpToBottom();
  }

  // ➜ NEW: debounce + проверка «видим ли нижний край», затем отметить прочитанным
  void _scheduleSeenCheck() {
    _seenDebounce?.cancel();
    _seenDebounce =
        Timer(const Duration(milliseconds: 150), _markLastSeenIfNeeded);
  }

  Future<void> _markLastSeenIfNeeded() async {
    if (!mounted || !widget.isActive || !_chatRouteCurrent || _serverUnavailable ||
        _draftSeed?.matchesCurrentIdentity == false) return;
    final list = context.read<TeamCubit>().state.chat;
    if (list.isEmpty) return;
    final last = list.last;
    if (_lastRenderedLastId != last.id || !_chatScroll.showsLatest(last.id)) return;
    await _markReadSafely(last.id);
  }

  Future<void> _scrollToMessage(String id) async {
    await _chatScroll.scrollToMessage(id);
  }

  Future<void> _runDeeplinkHighlight(String messageId) async {
    if (!mounted || messageId.trim().isEmpty) return;
    final cubit = context.read<TeamCubit>();
    final request = widget.fileMessageRequest;
    bool current() => mounted && widget.fileMessageRequest == request &&
        widget.highlightMessageId == messageId;
    void feedback(String message) {
      if (!current()) return;
      ScaffoldMessenger.of(context)
        ..removeCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(message)));
    }
    final bool found;
    try {
      found = await cubit.ensureMessageVisible(messageId, verifyFileOrigin: request != 0);
    } catch (_) {
      feedback('Не удалось загрузить сообщение. Попробуйте ещё раз.');
      return;
    }
    if (!current()) return;
    if (!found) {
      feedback('Сообщение не найдено или недоступно.');
      return;
    }
    await WidgetsBinding.instance.endOfFrame;
    if (!current()) return;
    await _scrollToMessage(messageId);
    if (!current()) return;
    setState(() => _deeplinkHighlightId = messageId);
    Future<void>.delayed(const Duration(seconds: 2), () {
      if (!mounted) return;
      if (current() && _deeplinkHighlightId == messageId) {
        setState(() => _deeplinkHighlightId = null);
      }
    });
  }

  // Функция добавления реакции - используется в ChatActions
  Future<void> _addReaction(String msgId, String emoji) async {
    if (!mounted || !_canSend) return;
    // call RPC to toggle reaction; repository will update DB and realtime will sync
    try {
      safeDebugLog(
          '[ChatTab] toggleReaction calling message=${maskDebugId(msgId)}');
      final res = await _repo.toggleReaction(msgId, emoji);
      safeDebugLog(
          '[ChatTab] toggleReaction completed message=${maskDebugId(msgId)} resultType=${res.runtimeType}');
    } catch (e, st) {
      safeDebugLog(
          '[ChatTab] toggleReaction failed message=${maskDebugId(msgId)} error=${e.runtimeType}');
      safeDebugLog('[ChatTab] toggleReaction stack=$st');
    }
  }

  // Сохраняем черновик в глобальный кэш
  Future<void> _saveDraft() async {
    if (_serverUnavailable || widget.readOnly) return;
    if (_currentChatId != null) {
      final owner = _draftOwner ?? _draftSeed?.confirm();
      if (owner == null) {
        if (mounted && !_disposingDraft) setState(() => _draftError = true);
        return;
      }
      _bindDraftOwner(owner);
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

      final snapshot = <String, dynamic>{
        'text': _ctrl.text,
        'files': filesData,
        'reply': _replyTo?.toJson(),
        if (_matchesPendingText) 'pendingTextClientId': _pendingTextSend!.clientId,
        if (_recoveredScopedDraft != null) 'previous': _recoveredScopedDraft,
      };
      if (!_draftReady) {
        _draftWriter?.stageBeforeHydration(snapshot);
      } else if (_commitHydratedPending) {
        _commitHydratedPending = false;
        _draftWriter?.saveAfterHydration(snapshot);
      } else {
        _draftWriter?.save(snapshot);
      }
      safeDebugLog(
          '[ChatTab] draft saved chat=${maskDebugId(_currentChatId)} files=${filesData.length} hasText=${_ctrl.text.trim().isNotEmpty}');
    }
  }

  // Восстанавливаем черновик из глобального кэша
  void _onDraftOwnerChanged() {
    final owner = _draftOwner, chat = _currentChatId;
    if (mounted && !_disposingDraft && owner != null && chat != null && owner.canRead) {
      unawaited(_loadRecoveryDrafts(owner, chat));
    }
    if (mounted && !_disposingDraft) setState(() {});
  }

  void _onDraftJournalChanged() {
    final owner = _draftOwner, chat = _currentChatId;
    if (mounted && !_disposingDraft && owner != null && chat != null && owner.canRead) {
      unawaited(_loadRecoveryDrafts(owner, chat));
    }
  }

  void _bindDraftOwner(DraftSessionOwner owner) {
    if (_draftOwner == null) owner.changes.addListener(_onDraftOwnerChanged);
    _draftOwner ??= owner;
    _draftWriter ??= AccountDraftWriter(_accountDraftStore, owner, _currentChatId!,
        persistenceAllowed: () => !_serverUnavailable,
        onFailure: () {
          if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            const SnackBar(content: Text('Не удалось сохранить черновик. Попробуйте ещё раз.')));
        }, onJournalFailure: () {
          if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            const SnackBar(content: Text('Не удалось сохранить резервный черновик: хранилище заполнено или недоступно.')));
        }, onRecoveryChange: () {
          if (mounted && owner.canRead && _currentChatId != null) {
            unawaited(_loadRecoveryDrafts(owner, _currentChatId!));
          }
        });
  }

  Future<void> _initDraftAndForward() async {
    if (!mounted || _currentChatId == null || _sessionUnavailable) return;
    final teamId = _currentChatId!;
    final outbox = ForwardOutbox.capture(context);
    final restore = _restoreDraft();
    final owner = Supabase.instance.client.auth.currentUser?.id;
    final route = ModalRoute.of(context);
    final chatId = await _getChatIdForTeam(teamId);
    if (!mounted || _currentChatId != teamId || _sessionUnavailable) return;
    if (chatId.isNotEmpty) {
      _trackedChatId = chatId;
      _leaveActiveChat?.call();
      _leaveActiveChat = ActiveChatTracker.instance.enter(chatId, teamId: teamId, isCurrentRoute: () =>
          mounted && !_sessionUnavailable && widget.isActive && route?.isCurrent == true &&
          owner != null && Supabase.instance.client.auth.currentUser?.id == owner);
    }
    if (!await restore || !mounted || _currentChatId != teamId || _sessionUnavailable) return;
    await _consumeForwardOutboxIfAny(chatId, outbox, fromInitialization: true);
  }

  bool _draftUnavailable() {
    if (mounted) setState(() => _draftError = true);
    return false;
  }

  Future<bool> _restoreDraft() async {
    if (_draftPreparing) return false;
    _draftPreparing = true;
    try {
    if (_currentChatId != null) {
      final revision = _draftRevision;
      final seed = _draftSeed;
      if (seed == null) return _draftUnavailable();
      try {
        await seed.ready.timeout(const Duration(seconds: 3));
      } catch (_) { return _draftUnavailable(); }
      if (!mounted) return false;
      if (_draftOwner != null && !_draftOwner!.canRead) return _draftUnavailable();
      final owner = _draftOwner ?? seed.confirm();
      if (owner == null || !owner.canRead) return _draftUnavailable();
      setState(() => _bindDraftOwner(owner));
      unawaited(_loadRecoveryDrafts(owner, _currentChatId!));
      final Map<String, dynamic>? draft;
      try {
        draft = await _accountDraftStore.read(owner.project, owner.userId,
            _currentChatId!, () => owner.canRead);
      } catch (_) { return _draftUnavailable(); }
      if (!mounted) return false;
      if (!owner.canRead) return _draftUnavailable();
      if (_draftRevision != 0 || _draftRevision != revision) {
        // The user started typing before I/O completed. Keep their new input
        // and retain the earlier snapshot for explicit recovery.
        _recoveredScopedDraft = draft;
        _commitHydratedPending = true;
        if (mounted) setState(() { _draftReady = true; _draftError = false; });
        await _saveDraft();
        return true;
      }
      if (draft != null) {
        _applyAccountDraft(draft);
        final previous = draft['previous'];
        if (previous is Map) _recoveredScopedDraft = Map<String, dynamic>.from(previous);
      } else {
        final hasLegacy = _globalCache.getDraft(_currentChatId!) != null;
        _legacyDraftAvailable = hasLegacy && await _accountDraftStore.mayOfferLegacy(
            owner.project, owner.userId, _currentChatId!, () => owner.canRead);
        if (!mounted || !owner.canRead) return false;
        if (_draftRevision != revision) {
          _legacyDraftAvailable = false;
          _commitHydratedPending = true;
          setState(() { _draftReady = true; _draftError = false; });
          await _saveDraft();
          return true;
        }
      }
      if (mounted) setState(() { _draftReady = true; _draftError = false; });
      return true;
    }
    return false;
    } finally { _draftPreparing = false; }
  }

  void _applyAccountDraft(Map<String, dynamic> draft) {
    final text = draft['text'] is String ? draft['text'] as String : '';
    final files = (draft['files'] as List? ?? const []).whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e)).toList();
    _draftHydrating = true;
    try {
      final reply = draft['reply'];
      if (reply is Map) {
        try { _replyTo = Message.fromJson(Map<String, dynamic>.from(reply)); } catch (_) {}
      }
      _ctrl.text = text;
      final pending = draft['pendingTextClientId'];
      _pendingTextSend = pending is String &&
              pending.startsWith(Message.teamSendClientIdPrefix) &&
              text.trim().isNotEmpty && files.isEmpty
          ? (clientId: pending, text: text.trim(), replyId: _replyTo?.id)
          : null;
      _att.pending
        ..clear()
        ..addAll(files.map((file) {
          final uploadedId = file['uploadedFileId'] as String?;
          final uploaded = uploadedId?.isNotEmpty ?? false;
          return LocalAttach(localId: file['localId'] as String?,
              path: file['path'] as String? ?? '', name: file['name'] as String? ?? '',
              mimeType: file['mimeType'] as String? ?? '', size: file['size'] as int? ?? 0,
              isImage: file['isImage'] as bool? ?? false,
              preserveOriginal: file['preserveOriginal'] as bool? ?? true,
              uploadStatus: uploaded ? LocalAttachUploadStatus.uploaded : LocalAttachUploadStatus.failed,
              progress: uploaded ? 1 : 0, errorMessage: uploaded ? null : 'Не удалось загрузить',
              uploadedFileId: uploadedId);
        }));
    } finally { _draftHydrating = false; }
  }

  Future<void> _importLegacyDraft() async {
    final owner = _draftOwner, conversation = _currentChatId;
    if (owner == null || conversation == null || !owner.canRead) return;
    final initialRevision = _draftRevision;
    if (!await _accountDraftStore.mayOfferLegacy(owner.project, owner.userId, conversation,
        () => owner.canRead) || !mounted || !owner.canRead ||
        initialRevision != _draftRevision) return;
    if (_ctrl.text.isNotEmpty || _att.pending.isNotEmpty || _replyTo != null) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(
          content: Text('Сначала сохраните или очистите текущий черновик.')));
      return;
    }
    final revision = _draftRevision;
    final prior = await _accountDraftStore.read(owner.project, owner.userId,
        conversation, () => owner.canRead);
    if (!mounted || !owner.canRead || prior != null || _draftRevision != revision ||
        _ctrl.text.isNotEmpty || _att.pending.isNotEmpty || _replyTo != null) return;
    final legacy = _globalCache.getDraft(conversation);
    if (legacy == null) return;
    _applyAccountDraft({'text': legacy.$1, 'files': legacy.$2, 'reply': null});
    setState(() => _legacyDraftAvailable = false);
    await _saveDraft();
  }

  Future<void> _restorePreviousAccountDraft() async {
    final owner = _draftOwner, conversation = _currentChatId;
    final previous = _recoveredScopedDraft;
    if (owner == null || conversation == null || previous == null || !owner.canRead) return;
    if (_ctrl.text.isNotEmpty || _att.pending.isNotEmpty || _replyTo != null) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(
          content: Text('Сначала сохраните или очистите текущий черновик.')));
      return;
    }
    final revision = _draftRevision;
    final latest = await _accountDraftStore.read(owner.project, owner.userId,
        conversation, () => owner.canRead);
    if (!mounted || !owner.canRead || revision != _draftRevision ||
        _ctrl.text.isNotEmpty || _att.pending.isNotEmpty || _replyTo != null ||
        jsonEncode(latest?['previous']) != jsonEncode(previous)) return;
    _applyAccountDraft(previous);
    setState(() => _recoveredScopedDraft = null);
    await _saveDraft();
  }

  Future<void> _loadRecoveryDrafts(DraftSessionOwner owner, String chat) async {
    try {
      final entries = await _recoveryJournal.pending(project: owner.project,
          owner: owner.userId, conversation: chat, permitted: () => owner.canRead);
      if (mounted && owner.canRead && _currentChatId == chat) {
        setState(() => _recoveryDrafts = entries);
      }
    } catch (_) {}
  }

  Future<void> _restoreRecoveryDraft() async {
    final owner = _draftOwner, chat = _currentChatId;
    if (owner == null || chat == null || !owner.canRead || _recoveryDrafts.isEmpty) return;
    if (_recoveredScopedDraft != null || _ctrl.text.isNotEmpty ||
        _att.pending.isNotEmpty || _replyTo != null) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(
          content: Text('Сначала сохраните или очистите текущий черновик.')));
      return;
    }
    final item = _recoveryDrafts.first;
    final raw = item['draft'];
    final id = item['operation_id'];
    if (raw is! Map || id is! String) return;
    final revision = _draftRevision;
    final snapshot = Map<String, dynamic>.from(raw);
    final saved = await _accountDraftStore.write(owner.project, owner.userId,
        chat, snapshot, () => owner.canSave);
    if (!saved || !mounted || !owner.canRead || revision != _draftRevision ||
        _recoveredScopedDraft != null ||
        _ctrl.text.isNotEmpty || _att.pending.isNotEmpty || _replyTo != null) return;
    _applyAccountDraft(snapshot);
    setState(() {});
    await _recoveryJournal.markResolved(project: owner.project, owner: owner.userId,
        conversation: chat, operationId: id, permitted: () => owner.canSave);
    if (mounted && owner.canRead) await _loadRecoveryDrafts(owner, chat);
  }

  // Очищаем черновик
  Future<void> _clearDraft() async {
    if (_ctrl.text.isNotEmpty || _att.pending.isNotEmpty || _replyTo != null) {
      await _saveDraft();
      return;
    }
    _draftWriter?.save({'text': '', 'files': [], 'reply': null,
      if (_recoveredScopedDraft != null) 'previous': _recoveredScopedDraft});
  }

  void _send(BuildContext context) async {
    // защита от повторных тапов и отправки во время аплоада
    if (!_canSend || _isUploadingAttachments ||
        _hasFailedAttachments || _isSending) return;

    _isSending = true;
    setState(() {});
    var shouldJumpAfterSend = false;
    try {
      // если это пакет из другого чата (есть _stagedForward)
      if (_stagedForward != null && _forwardPackageAttached) {
        final teamId = context.read<TeamCubit>().state.team.id;
        final forwardPayload = _stagedForward!;
        final owner = ChatFileAccess.userId;
        final session = ChatFileAccess.currentSessionBinding;
        final epoch = ChatFileAccess.generation;
        final preparation = _forwardPreparationGeneration;
        final composerText = _ctrl.text;
        final capturedReplyId = _replyTo?.id;
        final initialAttachments = ForwardAttachmentSnapshot(_att.pending);
        ForwardAttachmentSnapshot? sentAttachments;
        bool sameForwardOperation() => mounted && owner != null && session != null &&
            owner == ChatFileAccess.userId && session == ChatFileAccess.currentSessionBinding &&
            epoch == ChatFileAccess.generation && _forwardPreparationGeneration == preparation &&
            _forwardPackageAttached && identical(_stagedForward, forwardPayload) &&
            context.read<TeamCubit>().state.team.id == teamId;
        bool currentForward() => sameForwardOperation() &&
            _ctrl.text == composerText && _replyTo?.id == capturedReplyId &&
            initialAttachments.sameFiles(_att.pending) &&
            (sentAttachments?.sameState(_att.pending) ?? true);
        if (!currentForward()) return;
        final rawComposerText = _ctrl.text.trim();
        final caption = ForwardPayload.isForwardText(rawComposerText)
            ? null
            : rawComposerText;
        final forwardText = ForwardPayload(
          fromChatId: forwardPayload.fromChatId,
          caption: caption ?? forwardPayload.caption,
          items: forwardPayload.items,
        ).encodeForText();

        // ждём загрузки всех реальных pending-файлов (кроме '__FG__')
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
            if (!ForwardOutboxHost.usesDurable(context)) {
              await _sendMessageWithFilesAndRefresh(teamId, forwardText, ids);
              return;
            }
            final durable = _durableForwardStore, receipt = _durableForward;
            if (durable == null || receipt == null ||
                receipt.state != DurableForwardState.ready ||
                receipt.chat != _trackedChatId) throw const UnconfirmedMessageSend();
            try {
              final confirmed = await durable.sendOnce(receipt,
                  text: forwardText, replyId: null, fileIds: ids,
                  send: (snapshot) {
                if (!currentForward() || snapshot.chat != _trackedChatId) {
                  throw const SendScopeInvalidated();
                }
                return _repo.sendMessageWithFiles(teamId, snapshot.text, snapshot.fileIds);
              });
              if (!sameForwardOperation()) return;
              _durableForward = confirmed;
              try { await durable.acknowledgeSent(confirmed); } catch (_) {}
              if (mounted && currentForward()) {
                unawaited(context.read<TeamCubit>().refreshMessageById(confirmed.messageId!).catchError((_) {}));
              }
            } catch (_) {
              throw const UnconfirmedMessageSend();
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
          _forwardPackageAttached = false;
          _forwardPreparationGeneration++;
          _preparingForward = false;
          _forwardPreparationFailed = false;
          _stagedForward = null;
          _forwardSelectedIds.clear();
          _stagedForwardFileIds.clear();
          _requiredForwardFileIds.clear();
          // Do not clear attachments added/changed while the send was pending.
          if (_ctrl.text == composerText) _ctrl.clear();
          if (_replyTo?.id == capturedReplyId) _replyTo = null;
        });
        await _jumpToBottomAfterSend();
        return;
      }
      // same-chat forward: как в ЛС — обычный ForwardPayload + encodeForText()
      if (_forwardPackageAttached && _stagedForward == null) {
        if (ForwardOutboxHost.usesDurable(context)) {
          throw const UnconfirmedMessageSend();
        }
        final teamId = context.read<TeamCubit>().state.team.id;
        final requestedIds = List<String>.of(_forwardSelectedIds);
        final selected = completeForwardSelection(requestedIds, context.read<TeamCubit>().state.chat);
        if (selected == null) {
          if (mounted) _showSnack('Часть сообщений или вложений недоступна. Выберите их снова.');
          return;
        }
        final selectionSnapshot = ForwardSelectionSnapshot(selected);
        final owner = ChatFileAccess.userId, session = ChatFileAccess.currentSessionBinding;
        final epoch = ChatFileAccess.generation, preparation = _forwardPreparationGeneration;
        final composerText = _ctrl.text, replyId = _replyTo?.id;
        bool sameSelectionOperation() => mounted && owner != null && session != null &&
            owner == ChatFileAccess.userId && session == ChatFileAccess.currentSessionBinding &&
            epoch == ChatFileAccess.generation && preparation == _forwardPreparationGeneration &&
            _forwardPackageAttached && _stagedForward == null &&
            context.read<TeamCubit>().state.team.id == teamId &&
            _forwardSelectedIds.length == requestedIds.length &&
            _forwardSelectedIds.toSet().containsAll(requestedIds);
        bool currentSelection() => sameSelectionOperation() && _ctrl.text == composerText &&
            _replyTo?.id == replyId &&
            selectionSnapshot.matches(context.read<TeamCubit>().state.chat);
        if (!currentSelection()) return;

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
            text: (m.text ?? '').trim(),
            files: files,
          ));
        }

        final fromChatId = await _getChatIdForTeam(teamId);
        if (!currentSelection()) return;
        final caption = _ctrl.text.trim().isEmpty ? null : _ctrl.text.trim();
        final payload = ForwardPayload(
            fromChatId: fromChatId, caption: caption, items: items);

        final uniqueFileIds = fileIds.toSet().toList();
        await _sendMessageWithFilesAndRefresh(
          teamId,
          payload.encodeForText(),
          uniqueFileIds,
        );
        if (!sameSelectionOperation()) return;
        final cleanup = confirmedForwardCleanup(sentText: composerText,
            currentText: _ctrl.text, sentReplyId: replyId, currentReplyId: _replyTo?.id);

        setState(() {
          _forwardPackageAttached = false;
          _forwardPreparationGeneration++;
          _preparingForward = false;
          _forwardPreparationFailed = false;
          _forwardSelectedIds.clear();
          _stagedForwardFileIds.clear();
          _att.pending.removeWhere((x) => x.path == '__FG__');
          if (cleanup.clearText) _ctrl.clear();
          if (cleanup.clearReply) _replyTo = null;
        });
        FocusScope.of(context).unfocus();
        if (_ctrl.text.isEmpty && _att.pending.isEmpty) await _clearDraft();
        else _forceSaveDraft();
        await _jumpToBottomAfterSend();
        return;
      }

      final composerText = _ctrl.text;
      final text = composerText.trim();
      if (text.isEmpty && _att.pending.isEmpty) return;

      final teamId = context.read<TeamCubit>().state.team.id;
      final owner = ChatFileAccess.userId;
      final session = ChatFileAccess.currentSessionBinding;
      final epoch = ChatFileAccess.generation;
      bool sameSend() => mounted && owner != null && session != null &&
          owner == ChatFileAccess.userId &&
          session == ChatFileAccess.currentSessionBinding &&
          epoch == ChatFileAccess.generation &&
          context.read<TeamCubit>().state.team.id == teamId;
      if (!sameSend()) return;

      final replyId = _replyTo?.id;
      final filesToSend = _att.getPendingFiles(); // Копируем список файлов

      // Если есть прикрепленные файлы, отправляем их вместе с текстом
      if (filesToSend.isNotEmpty) {
        _forceSaveDraft();
        final ok = await _sendMessageWithFiles(text, replyId, filesToSend,
            isCurrent: sameSend);
        if (!ok) return; // Ждём загрузку файлов, не чистим поля
      } else {
        // Только текст
        final priorAttempt = _matchesPendingText ? _pendingTextSend : null;
        if (_matchesPendingText) {
          final retry = await showDialog<bool>(
            context: context,
            builder: (dialog) => AlertDialog(
              title: const Text('Сообщение могло уйти'),
              content: const Text('Отправка прервалась. Проверьте чат, чтобы не отправить сообщение дважды.'),
              actions: [
                TextButton(onPressed: () => Navigator.pop(dialog, false),
                    child: const Text('Отмена')),
                TextButton(onPressed: () => Navigator.pop(dialog, true),
                    child: const Text('Отправить ещё раз')),
              ],
            ),
          );
          if (retry != true || !sameSend() || !_canSend || !_matchesPendingText) return;
        }
        try {
          final id = await context.read<TeamCubit>().sendMessage(
                'me',
                text,
                replyToId: replyId,
                prepareTextSend: (clientId) async {
                  _pendingTextSend = (clientId: clientId, text: text, replyId: replyId);
                  _forceSaveDraft();
                  final saved = await _draftWriter
                      ?.settleCurrentWrite(pendingTextClientId: clientId)
                      .timeout(const Duration(seconds: 2), onTimeout: () => false);
                  if (!sameSend() || !_canSend) return false;
                  if (saved != true || !_matchesPendingText) {
                    ScaffoldMessenger.maybeOf(context)
                      ?..removeCurrentSnackBar()
                      ..showSnackBar(const SnackBar(content: Text(
                          'Сообщение не отправлено. Не удалось сохранить черновик. Попробуйте ещё раз.')));
                    return false;
                  }
                  return true;
                },
              );
          if (id == null || id.isEmpty) {
            if (sameSend()) {
              _pendingTextSend = priorAttempt;
              _forceSaveDraft();
            }
            return;
          }
        } on UnconfirmedMessageSend {
          // The chat retains the text with its own delivery status.
        }
        _pendingTextSend = null;
      }
      if (!sameSend()) return;
      final cleanup = confirmedForwardCleanup(sentText: composerText,
          currentText: _ctrl.text, sentReplyId: replyId,
          currentReplyId: _replyTo?.id);
      if (cleanup.clearText) _ctrl.clear();
      if (cleanup.clearReply) _replyTo = null;

      if (_ctrl.text.isEmpty && _att.pending.isEmpty) {
        await _clearDraft();
      } else {
        _forceSaveDraft();
      }

      // Скрываем клавиатуру после отправки
      if (!mounted) return;
      FocusScope.of(context).unfocus();
      shouldJumpAfterSend = true;
    } on UnconfirmedMessageSend {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Не удалось подтвердить отправку. Проверьте чат перед повтором.')));
      }
    } on SendScopeInvalidated {
      // The old screen must not start a send for another session.
    } finally {
      _isSending = false;
      if (mounted) setState(() {});
      if (shouldJumpAfterSend) {
        await _jumpToBottomAfterSend();
      }
    }
  }

  Future<bool> _sendMessageWithFiles(
      String text, String? replyId, List<LocalAttach> filesToSend,
      {required bool Function() isCurrent}) async {
    try {
      // Дожидаемся загрузки файлов (uploadedFileId) максимум 8 секунд
      const maxTries = 40; // 40 * 200мс = 8с
      var tries = 0;
      List<String> fileIds = [];
      while (tries < maxTries) {
        final ready = <String>[];
        for (final original in filesToSend) {
          final f = _att.pending.firstWhere(
            (x) => x.localId == original.localId,
            orElse: () => LocalAttach(
                path: '', name: '', mimeType: '', size: 0, isImage: false),
          );

          if ((f.path?.isNotEmpty ?? false) && f.uploadedFileId != null) {
            ready.add(f.uploadedFileId!);
          }
        }
        if (ready.length == filesToSend.length) {
          fileIds = ready;
          break;
        }
        tries++;
        await Future.delayed(const Duration(milliseconds: 200));
        if (!isCurrent()) return false;
      }

      if (fileIds.isEmpty) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('⏳ Файлы загружаются, подождите...')),
        );
        return false;
      }

      // Вызываем новую RPC для отправки сообщения с файлами
      if (!isCurrent()) return false;
      final sentIds = filesToSend.map((f) => f.localId).toSet();
      final sentSnapshot = ForwardAttachmentSnapshot(
          _att.pending.where((f) => sentIds.contains(f.localId)).toList());
      await _sendMessageWithFilesAndRefresh(
        context.read<TeamCubit>().state.team.id,
        text,
        fileIds,
      );

      if (!isCurrent()) return false;
      _att.forgetConfirmedSent(sentSnapshot.containsUnchanged);

      return true;
    } on UnconfirmedMessageSend {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Не удалось подтвердить отправку. Проверьте чат перед повтором.')));
      }
      return false;
    } on SendScopeInvalidated {
      return false;
    } catch (e) {
      safeDebugLog('[ChatTab] sendMessageWithFiles failed: ${e.runtimeType}');
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('❌ Ошибка отправки: $e'),
          backgroundColor: Colors.red,
        ),
      );
      return false;
    }
  }

  // Новая RPC функция для отправки сообщения с файлами
  // removed: _sendMessageWithFilesRPC moved to ChatRepository

  // removed: unused pluralization helper

  Future<void> _uploadFileToChat(File file, [String? messageId]) async {
    try {
      // Получаем текущего пользователя
      final user = Supabase.instance.client.auth.currentUser;
      if (user == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('❌ Не удалось получить пользователя')),
        );
        return;
      }
      final epoch = ChatFileAccess.generation;
      bool sameSession() => mounted && ChatFileAccess.userId == user.id &&
          ChatFileAccess.generation == epoch;

      // Получаем chatId для команды
      final teamId = context.read<TeamCubit>().state.team.id;
      final chatId = await _getChatIdForTeam(teamId);
      if (!sameSession()) return;

      final uploadResult = await _fileService.uploadFileToChat(
        file: file, chatId: chatId, messageId: messageId ?? '', uploadedBy: user.id,
        preserveOriginal: true,
      );
      if (!sameSession()) return;
      final savedChatFile = await _saveChatFileToDatabase(
          uploadResult.copyWith(messageId: messageId), user.id);
      if (!sameSession()) return;

      safeDebugLog(
          '[ChatTab] uploaded file metadata saved id=${maskDebugId(savedChatFile.id)}');

      // Если messageId не передан, создаем сообщение с файлом через репозиторий
      if (messageId == null) {
        final newMessageId = await _sendMessageWithFilesAndRefresh(
          teamId,
          '📎 ${uploadResult.fileName}',
          [savedChatFile.id],
        );
        safeDebugLog(
            '[ChatTab] file message created message=${maskDebugId(newMessageId)}');
      }

      // Файлы теперь загружаются автоматически через attachments в Message
      safeDebugLog(
          '[ChatTab] file upload completed id=${maskDebugId(savedChatFile.id)}');

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('✅ Файл "${uploadResult.fileName}" загружен!'),
          backgroundColor: Colors.green,
        ),
      );
    } catch (e) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('❌ Ошибка загрузки: $e'),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  Future<String> _sendMessageWithFilesAndRefresh(
    String teamId,
    String text,
    List<String> fileIds,
  ) async {
    final session = Supabase.instance.client.auth.currentSession;
    final identity = session == null ? null : (session.user.id, session.accessToken, session.refreshToken);
    final scope = AuthSessionScopeHost.maybeRead(context);
    final owner = scope?.capture();
    bool isCurrent() {
      if (!mounted || identity == null) return false;
      final current = Supabase.instance.client.auth.currentSession;
      return current != null &&
          (current.user.id, current.accessToken, current.refreshToken) == identity &&
          (scope == null || (owner != null && scope.isCurrent(owner))) &&
          context.read<TeamCubit>().state.team.id == teamId;
    }
    return sendThenRefresh(
      send: () => _repo.sendMessageWithFiles(teamId, text, fileIds),
      isCurrent: isCurrent,
      refresh: (id) => context.read<TeamCubit>().refreshMessageById(id, isCurrent: isCurrent),
    );
  }

  String _baseName(String path) {
    return path.split(RegExp(r'[\\/]')).last;
  }

  void _showFileUploadSheet(BuildContext context) {
    // Простое меню выбора файла
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      isDismissible: true,
      enableDrag: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.attach_file),
              title: const Text('Выбрать файл'),
              onTap: () async {
                Navigator.pop(context);
                final file = await _fileService.pickFile();
                if (file != null) {
                  await _uploadFileToChat(file);
                }
              },
            ),
            ListTile(
              leading: const Icon(Icons.image),
              title: const Text('Выбрать изображение'),
              onTap: () async {
                Navigator.pop(context);
                final file = await _fileService.pickImage();
                if (file != null) {
                  await _uploadFileToChat(file);
                }
              },
            ),
          ],
        ),
      ),
    );
  }

  // removed: message list builder moved to ChatMessageList

  @override
  Widget build(BuildContext context) {
    super.build(context);
    if (_sessionUnavailable) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text('Сессия изменилась. Закройте и откройте чат снова.',
              textAlign: TextAlign.center),
        ),
      );
    }
    final mq = MediaQuery.of(context);
    final scale = mq.textScaleFactor.clamp(1.0, 1.2);
    final themed = Theme.of(context);

    const listBottomPad = 96.0;

    return MediaQuery(
      data: mq.copyWith(textScaleFactor: scale),
      child: BlocBuilder<TeamCubit, TeamState>(
        buildWhen: (previous, current) {
          // Обновляем только если изменился чат или команда
          return previous.chat != current.chat ||
              previous.team != current.team ||
              previous.assignments != current.assignments ||
              previous.loading != current.loading ||
              previous.chatRefreshing != current.chatRefreshing ||
              previous.chatHasSnapshot != current.chatHasSnapshot ||
              previous.chatError != current.chatError;
        },
        builder: (context, state) {
          final safeBottom = MediaQuery.of(context).padding.bottom;
          const bottomActionsContent =
              64.0; // кнопки ~44 + вертикальные паддинги
          const listPadBottom = 8.0;
          final jumpBottom = _selectingMessages
              ? (safeBottom + bottomActionsContent + 20)
              : (safeBottom + 82.0);
          final list = state.chat;
          // Keep the latest quoted revision even if a later page omits it.
          // The next draft save must use the same text as the composer.
          final updatedReply = currentChatReply(_replyTo, list.reversed);
          if (!identical(updatedReply, _replyTo)) {
            _replyTo = updatedReply;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && _draftReady) _forceSaveDraft();
            });
          }
          if (list.isNotEmpty) {
            _precacheRecentChatImages(list);
            _hydrateActionCards(list);
          }
          final pins = _pinsCtl.buildFromState(state);
          // prune keys to avoid leaks
          _pruneMessageKeys(list.map((m) => m.id).toSet());
          _pruneBoundaryKeys(list.map((m) => m.id).toSet());

          // Обновляем поиск при изменении чата
          if (_search.isActive) {
            _search.recompute(list, _isMessageMatched);
          }

          // ➜ NEW: если пришёл новый последний id и мы держим низ — отметить прочитанным
          if (!_deeplinkHighlightStarted &&
              widget.highlightMessageId != null &&
              state.chatHasSnapshot) {
            _deeplinkHighlightStarted = true;
            final targetId = widget.highlightMessageId!.trim();
            WidgetsBinding.instance.addPostFrameCallback((_) {
              _runDeeplinkHighlight(targetId);
            });
          }
          if (list.isNotEmpty) {
            final newLastId = list.last.id;
            final changed = (newLastId != _lastRenderedLastId);
            _lastRenderedLastId = newLastId;
            if (changed && !_search.isSearching && _chatScroll.nearBottom()) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (!mounted || _search.isSearching) return;
                _jumpToBottom();
                _scheduleSeenCheck();
              });
            }
          }

          // initialScrollOffset уже сдвигает в конец, доп.скролл не нужен

          final canSend = _canSend;

          return Column(
            children: [
              if (_hasComposerAccess && !_selectingMessages && _draftReady &&
                  (_draftOwner?.canRead ?? false) && _legacyDraftAvailable)
                TextButton(onPressed: canSend ? () => unawaited(_importLegacyDraft()) : null,
                    child: const Text('Восстановить прежний черновик')),
              if (_hasComposerAccess && !_selectingMessages && _draftReady &&
                  (_draftOwner?.canRead ?? false) && _recoveredScopedDraft != null)
                TextButton(onPressed: canSend ? () => unawaited(_restorePreviousAccountDraft()) : null,
                    child: const Text('Восстановить сохранённый черновик')),
              if (_hasComposerAccess && !_selectingMessages && _draftReady &&
                  (_draftOwner?.canRead ?? false) && _recoveryDrafts.isNotEmpty)
                TextButton(onPressed: canSend ? () => unawaited(_restoreRecoveryDraft()) : null,
                    child: const Text('Восстановить несохранённый черновик')),
              if (_hasComposerAccess && !_selectingMessages && _draftError &&
                  (_draftSeed?.sameEpoch ?? false))
                TextButton(onPressed: canSend ? () => unawaited(_initDraftAndForward()) : null,
                    child: const Text('Черновик пока не сохраняется. Повторить')),
              if (_selectingMessages)
                TopSelectionBar(
                  count: _selectedMessageIds.length,
                  onClose: _exitSelection,
                ),
              if (_search.isActive && !_selectingMessages && widget.isActive)
                InlineSearchBar(
                  controller: _search,
                  onClose: () => setState(() => _search.setActive(false)),
                  loadingEarlier: _loadingOlderMessages,
                  // The shortest first page is the 50-row legacy fallback.
                  searchEarlier: _hasMoreOlderMessages && state.chat.length >= 50
                      ? () => _loadOlderMessages(fromSearch: true)
                      : null,
                )
              else if (!_selectingMessages &&
                  !_pinsCtl.hidden &&
                  pins.isNotEmpty)
                PinnedStripContainer(
                  pins: pins,
                  controller: _pinsCtl,
                  onOpen: _onOpen,
                  onUnpin: !canSend
                      ? null
                      : (p) async {
                          if (p.type == PinType.message && p.refId != null) {
                            await context
                                .read<TeamCubit>()
                                .pinMessage(p.refId!, false);
                          }
                        },
                ),

              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTap: () {
                    FocusScope.of(context).unfocus();
                    _forceSaveDraft();
                    if (_search.isActive) {
                      setState(() => _search.setActive(false));
                    }
                    if (_selectingMessages) {
                      _exitSelection();
                    }
                  },
                  child: Stack(
                    children: [
                      Padding(
                        padding: EdgeInsets.only(bottom: listPadBottom),
                        child: _reentryGate(state, ChatMessageList(
                          messages: state.chat,
                          controller: _scroll,
                          messageKeys: _messageKeys,
                          boundaryKeys: _bubbleBoundaryKeys,
                          search: _search,
                          currentUserId:
                              Supabase.instance.client.auth.currentUser?.id,
                          entrySeenAt: _entrySeenAt,
                          showEntryNewBadge: _showEntryNewBadge,
                          hoveredMessageId:
                              _deeplinkHighlightId ?? _actionsHoverId,
                          initialLoading: state.chatInitialLoading,
                          loadError: state.chatError && !state.chatHasSnapshot,
                          onRetryLoad: () {
                            unawaited(
                                context.read<TeamCubit>().retryLoadChat());
                          },
                          blockedUserIds: _blockedUserIds,
                          revealedBlockedMessageIds: _revealedBlockedMessageIds,
                          onRevealBlockedMessage: (id) {
                            setState(() => _revealedBlockedMessageIds.add(id));
                          },
                          onReply: !canSend
                              ? (_) {}
                              : (m) {
                                  setState(() => _replyTo = m);
                                  _draftRevision++;
                                  _saveDraftDebounced();
                                },
                          onLongPress: !canSend
                              ? (_, __, ___, ____, _____, ______) {}
                              : (ctx, m, rect, bytes, replyPreview, fallback) =>
                                  _showMessageActions(ctx, m,
                                      targetRect: rect,
                                      bubbleBytes: bytes,
                                      replyPreview: replyPreview,
                                      fallbackPosition: fallback),
                          onReplyTap: (id) => _scrollToMessage(id),
                          onReact: !canSend
                              ? (_, __) {}
                              : (ctx, id) => ca.ChatActions.showReactionPicker(
                                    ctx,
                                    (emoji) => _addReaction(id, emoji),
                                  ),
                          onReactionSelected: canSend ? _addReaction : null,
                          canDeleteMessage:
                              canSend ? _canDeleteMessage : (_) => false,
                          canEditMessage:
                              canSend ? _canEditMessage : (_) => false,
                          onMenuAction:
                              canSend ? _handlePackageMenuAction : null,
                          onRetryFailedText: canSend
                              ? (m) => context.read<TeamCubit>().retryFailedTextMessage(m)
                              : null,
                          onAttachFile: canSend
                              ? () => unawaited(_pickAndUploadFileForComposer())
                              : null,
                          onCreateAssignment: canSend &&
                                  _composerCaps?.canProposeAssignment == true
                              ? () => unawaited(_createAssignmentFromComposerAction())
                              : null,
                          canModerateTopicSelection:
                              _composerCaps?.canModerateTopicSelection,
                          canModerateCollection:
                              _composerCaps?.canModerateCollection,
                          canDeleteGroupAction:
                              _composerCaps?.canDeleteGroupAction,
                          canEditOwnBeforeActivity:
                              _composerCaps?.canEditOwnBeforeActivity,
                          selectingMessages: _selectingMessages,
                          selectedMessageIds: _selectedMessageIds,
                          onToggleSelect: (id) {
                            setState(() {
                              if (_selectedMessageIds.contains(id)) {
                                _selectedMessageIds.remove(id);
                                if (_selectedMessageIds.isEmpty) {
                                  // defer flag change outside setState to notify
                                }
                              } else {
                                _selectedMessageIds.add(id);
                              }
                            });
                            if (_selectedMessageIds.isEmpty &&
                                _selectingMessages) {
                              _setSelecting(false);
                            }
                          },
                        )),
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
                          bottom: _selectingMessages ? 20 : jumpBottom,
                          child: ScrollToBottomButton(onTap: _jumpToBottom),
                        ),
                    ],
                  ),
                ),
              ),

              // Тонкая полоска статуса: идёт загрузка файлов или выполняется отправка
              if (_selectingMessages)
                Builder(
                  builder: (_) {
                    final selected = _selectedMessagesFrom(state.chat);
                    final canDeleteAny = selected.any(_canDeleteMessage);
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
                      onUnavailable: _showSelectionSnack,
                    );
                  },
                )
              else if (!_hasComposerAccess)
                _buildUnavailableComposer()
              else
                ChatComposerGate(
                  status: _connectionComposerStatus,
                  onRetry: !_serverUnavailable &&
                          _recheckSendOnReconnect && !_sendAccessLoading
                      ? () => unawaited(_refreshSendAccess())
                      : null,
                  child: ChatComposerBar(
                    controller: _ctrl,
                    focusNode: _composerFocus,
                    replyTo: _replyTo,
                    onCloseReply: () {
                      setState(() => _replyTo = null);
                      _draftRevision++;
                      _saveDraftDebounced();
                    },
                    forwardCount: _forwardPackageAttached
                        ? (_stagedForward?.items.length ??
                            _forwardSelectedIds.length)
                        : 0,
                    forwardPreview: _forwardComposerPreview(),
                    onCancelForward: _forwardPackageAttached
                        ? () => unawaited(_cancelForwardByUser())
                        : null,
                    someoneTyping: _someoneTyping,
                    typingNames: _visibleTypingUsers,
                    attachedFiles: _att.pending.map((f) {
                      return AttachedFile(
                        localId: f.localId,
                        path: f.path,
                        name: f.name,
                        isImage: f.isImage,
                        size: f.size,
                        uploadStatus: f.uploadStatus,
                        progress: f.progress,
                        errorMessage: f.errorMessage,
                        uploadedFileId: f.uploadedFileId,
                      );
                    }).toList(),
                    isUploading: _isUploadingAttachments,
                    hasFailedUploads: _hasFailedAttachments,
                    isSending: _isSending,
                    showProposeInPlus:
                        _composerCaps?.showProposeAssignment ?? true,
                    showTopicSelectionInPlus: _composerCaps?.showTopicSelection ??
                        !state.team.isGroupSpaceChat,
                    showCollectionInPlus: _composerCaps?.showCollection ??
                        state.team.isGroupSpaceChat,
                    capabilitiesLoading: _capsLoading,
                    proposeEnabled: _composerCaps?.canProposeAssignment ?? false,
                    topicSelectionEnabled: _composerCaps?.canCreateTopicSelection ?? false,
                    collectionEnabled: _composerCaps?.canCreateCollection ?? false,
                    proposeDisabledReason:
                        _composerCaps?.reasonLabel('propose_assignment'),
                    topicSelectionDisabledReason:
                        _composerCaps?.reasonLabel('topic_selection'),
                    collectionDisabledReason:
                        _composerCaps?.reasonLabel('collection'),
                    onOpenTopicSelection: () =>
                        unawaited(_openTopicSelection(context)),
                    onOpenCollection: () => unawaited(_openCollection(context)),
                    onSend: () => _send(context),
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
                    onRetryFile: (ui) async {
                      final current = _captureAttachmentTarget();
                      if (!current()) return;
                      final local =
                          _att.pending.where((f) => f.localId == ui.localId).firstOrNull;
                      if (local == null) return;
                      final teamId = context.read<TeamCubit>().state.team.id;
                      if (const bool.fromEnvironment('CHAT_ATTACHMENT_SESSION_FENCE_QA') &&
                          _att.sessionInterrupted) {
                        final target = _att.ownedTargetForRetry(local);
                        if (target != null) await _att.retry(local, teamId: teamId,
                            chatId: target, canDispatch: current);
                        if (current() && _att.sessionInterrupted) {
                          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                              content: Text('Не удалось подтвердить сессию. Выбранный файл не удалён.')));
                        }
                        return;
                      }
                      final chatId = await _getChatIdForTeam(teamId);
                      if (!current() || chatId.isEmpty) return;
                      await _att.retry(local, teamId: teamId, chatId: chatId, canDispatch: current);
                    },
                    onRemoveFile: (ui) {
                      if (ui.path == '__FG__') {
                        unawaited(_cancelForwardByUser());
                      } else {
                        final local = _att.pending
                            .firstWhere((f) => f.localId == ui.localId);
                        if (local.canCancel) {
                          _att.cancel(local);
                        } else {
                          _att.remove(local);
                        }
                      }
                    },
                    onPickImage: () async {
                      final current = _captureAttachmentTarget();
                      final compress = await choosePhotoSendMode(context);
                      if (compress == null || !current()) return;
                      final images = await _fileService.pickImages();
                      if (!current()) return;
                      final attachments = <LocalAttach>[];
                      for (final image in images) {
                        final size = await image.length();
                        if (!current()) return;
                        attachments.add(
                          LocalAttach(
                            path: image.path,
                            name: image.path.split(RegExp(r'[\\/]')).last,
                            mimeType: 'image/jpeg',
                            size: size,
                            isImage: true,
                            preserveOriginal: !compress,
                          ),
                        );
                      }
                      await _queueAndUploadAttachments(attachments, guard: current);
                    },
                    onOpenEmoji: () {
                      _composerFocus.requestFocus();
                      services.SystemChannels.textInput
                          .invokeMethod('TextInput.show');
                    },
                    onAttachFile: () async {
                      final current = _captureAttachmentTarget();
                      final files = await _fileService.pickFiles();
                      if (!current()) return;
                      final attachments = <LocalAttach>[];
                      for (final file in files) {
                        final size = await file.length();
                        if (!current()) return;
                        attachments.add(
                          LocalAttach(
                            path: file.path,
                            name: file.path.split(RegExp(r'[\\/]')).last,
                            mimeType: 'application/octet-stream',
                            size: size,
                            isImage: false,
                          ),
                        );
                      }
                      await _queueAndUploadAttachments(attachments, guard: current);
                    },
                    onPasteFile: _pasteFileFromClipboard,
                    onPinText: (text) => _pinsCtl.pinText(text),
                    onFind: () async {
                      // Показать ТОЛЬКО верхнюю строку поиска, без нижнего листа
                      FocusScope.of(context).unfocus();
                      if (mounted) setState(() => _search.setActive(true));
                    },
                    onPropose:
                        (title, description, link, due, attachments) async {
                      try {
                        await context.read<TeamCubit>().proposeAssignment(
                              title: title,
                              description: description,
                              link: link,
                              due: due,
                              attachments: attachments,
                            );
                      } catch (_) {
                        if (!mounted) return;
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text(
                              'Не удалось создать задание в чате. Попробуйте ещё раз.',
                            ),
                          ),
                        );
                      }
                    },
                  ),
                ),
            ],
          );
        },
      ),
    );
  }

  // Функция показа действий с сообщением - используется в ChatActions
  void _showMessageActions(BuildContext context, Message m,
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
          final overlayBox = Overlay.of(context, rootOverlay: true)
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

    // включаем временную подсветку «как будто выделено»
    setState(() => _actionsHoverId = m.id);

    try {
      await ca.ChatActions.showMessageActions(
        context,
        m,
        targetRect: finalRect,
        bubbleBytes: null,
        replyPreview: replyPreview,
        fallbackPosition: fallbackPosition,
        onReply: () {
          if (!mounted || !_canSend) return;
          _replyTo = m;
          setState(() {});
          _draftRevision++;
          _saveDraftDebounced();
        },
        onForward: () async {
          await _startForwardSelection(<Message>[m]);
        },
        onTogglePin: () async {
          if (mounted && _canSend) {
            await context.read<TeamCubit>().pinMessage(m.id, !m.isPinned);
          }
        },
        onDeleteIfAllowed: () async {
          if (mounted && _canSend) {
            await context.read<TeamCubit>().removeMessage(m.id);
          }
        },
        onEditIfAllowed: _canEditMessage(m) ? () => _editMessage(m) : null,
        onReact: (emoji) => _addReaction(m.id, emoji),
        onSelect: () {
          _selectedMessageIds.add(m.id);
          _setSelecting(true);
        },
      );
    } finally {
      if (mounted) setState(() => _actionsHoverId = null);
    }
  }

  Future<void> _handlePackageMenuAction(Message m, String action) async {
    if (!mounted || _sessionUnavailable) return;
    if (!_canSend && action != 'Скопировать' && action != 'Выбрать') return;
    switch (action) {
      case 'Ответить':
        setState(() => _replyTo = m);
        _draftRevision++;
        _saveDraftDebounced();
        break;
      case 'Скопировать':
        final text = ChatCardPreview.forMessage(m).trim();
        if (text.isNotEmpty) {
          await services.Clipboard.setData(services.ClipboardData(text: text));
        }
        break;
      case 'Изменить':
        if (_canEditMessage(m)) {
          await _editMessage(m);
        }
        break;
      case 'Закрепить':
      case 'Открепить':
        await context.read<TeamCubit>().pinMessage(m.id, !m.isPinned);
        break;
      case 'Переслать':
        await _startForwardSelection(<Message>[m]);
        break;
      case 'Удалить':
        if (_canDeleteMessage(m)) {
          await context.read<TeamCubit>().removeMessage(m.id);
        }
        break;
      case 'Выбрать':
        _selectedMessageIds.add(m.id);
        _setSelecting(true);
        break;
    }
  }

  // removed: assignment actions handled in ChatActions and UI components

  // removed: inline edit assignment dialog (moved to showEditAssignmentDialog)

  // Скачиваем файл
  Future<void> _downloadFile(ChatFile file) async {
    final result = await _repo.downloadFile(file);
    if (result.success && result.file != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('✅ Файл "${file.fileName}" скачан'),
          backgroundColor: Colors.green,
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('❌ Ошибка скачивания: ${result.error}'),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  // Получаем chatId для команды
  Future<String> _getChatIdForTeam(String teamId) =>
      _repo.getMainChatId(teamId);

  Future<void> _refreshSendAccess() async {
    if (!mounted || widget.readOnly || _sendAccessLoading ||
        _serverUnavailable) return;
    final seed = _draftSeed;
    if (seed == null) return;
    final teamId = context.read<TeamCubit>().state.team.id;
    final request = ++_sendAccessRequest;
    _sendAccessLoading = true;
    if (_recheckSendOnReconnect) setState(() {});

    bool current() => mounted && request == _sendAccessRequest &&
        !widget.readOnly && !_serverUnavailable &&
        context.read<TeamCubit>().state.team.id == teamId;

    var result = TeamChatSendAccess.unavailable;
    try {
      await seed.ready.timeout(const Duration(seconds: 3));
      if (!current()) return;
      final owner = seed.confirm();
      if (owner?.canRead != true) return;
      result = await loadTeamChatSendAccess(
        Supabase.instance.client,
        userId: owner!.userId,
        teamId: teamId,
        mainChatId: _getChatIdForTeam(teamId),
        isCurrent: () => current() && owner.canRead,
      ).timeout(const Duration(seconds: 8));
    } catch (_) {
      // A slow connection is not evidence that the chat is read-only.
    } finally {
      if (current()) {
        final keepLocked = _recheckSendOnReconnect &&
            result == TeamChatSendAccess.unavailable;
        if (result != TeamChatSendAccess.allowed) _composerFocus.unfocus();
        setState(() {
          _sendAccessLoading = false;
          _recheckSendOnReconnect = keepLocked;
          // Keep the existing composer and draft in place while the live
          // permission is unconfirmed. Interaction remains blocked.
          if (!keepLocked || _sendAccess == null) _sendAccess = result;
        });
      }
    }
  }

  Widget _buildUnavailableComposer() {
    if (widget.readOnly) {
      return ChatComposerGate.placeholder(
        previewText: 'Только чтение',
        status: _serverUnavailable
            ? ChatComposerGate.offlineReadOnlyStatus
            : 'Только чтение. Семестр завершён.',
      );
    }
    if (_sendAccess == TeamChatSendAccess.readOnly) {
      return ChatComposerGate.placeholder(
        previewText: 'Только чтение',
        status: _serverUnavailable
            ? ChatComposerGate.offlineReadOnlyStatus
            : 'Только чтение. Отправка недоступна.',
      );
    }
    if (_serverUnavailable) {
      return const ChatComposerGate.placeholder(
        status: ChatComposerGate.offlineStatus,
      );
    }
    if (_sendAccess == TeamChatSendAccess.unavailable ||
        _recheckSendOnReconnect) {
      return ChatComposerGate.placeholder(
        status: _connectionComposerStatus ??
            'Не удалось проверить отправку. Повторить',
        onRetry: _sendAccessLoading
            ? null
            : () => unawaited(_refreshSendAccess()),
      );
    }
    if (_draftError) {
      return ChatComposerGate.placeholder(
        status: 'Не удалось открыть черновик. Повторить',
        onRetry: () => unawaited(_initDraftAndForward()),
      );
    }
    return const ChatComposerGate.placeholder(status: 'Подключение к чату…');
  }

  Future<void> _loadComposerCapabilities() async {
    if (!mounted) return;
    final scope = AuthSessionScopeHost.maybeRead(context);
    final generation = scope?.generation;
    final owner = Supabase.instance.client.auth.currentUser?.id;
    bool current() =>
        mounted &&
        owner != null &&
        Supabase.instance.client.auth.currentUser?.id == owner &&
        scope?.generation == generation;
    if (!current()) return;
    final teamState = context.read<TeamCubit>().state;
    final team = teamState.team;
    final structural = ChatComposerCapabilities.structuralLoading(
      teamKind: team.kind,
      isDm: false,
    );
    // Keep last successful caps visible; only show silent spinner when unknown.
    if (_composerCaps == null) {
      try {
        final chatId = await _getChatIdForTeam(team.id);
        final cached = await _capsRepo.peekCache(chatId);
        if (!current()) return;
        setState(() {
          _composerCaps = cached ?? structural;
          _capsLoading = cached == null;
        });
      } catch (_) {
        if (!current()) return;
        setState(() {
          _composerCaps = structural;
          _capsLoading = true;
        });
      }
    } else {
      setState(() => _capsLoading =
          _composerCaps?.canCreateTopicSelection != true &&
              _composerCaps?.canProposeAssignment != true &&
              _composerCaps?.canCreateCollection != true);
    }
    try {
      final chatId = await _getChatIdForTeam(team.id);
      final caps = await _capsRepo.load(
        chatId,
        fallbackTeamKind: team.kind,
        localIsOrganizer: teamState.isStarosta,
      );
      if (!current()) return;
      setState(() {
        _composerCaps = caps;
        _capsLoading = false;
      });
    } catch (_) {
      if (!current()) return;
      setState(() => _capsLoading = false);
    }
  }

  Future<void> _openTopicSelection(BuildContext context) async {
    if (_composerCaps?.canCreateTopicSelection != true) {
      _showSelectionSnack(
        _composerCaps?.reasonLabel('topic_selection') ?? 'Недоступно',
      );
      return;
    }
    final teamId = context.read<TeamCubit>().state.team.id;
    final chatId = await _getChatIdForTeam(teamId);
    if (chatId.isEmpty || !context.mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => CreateTopicSelectionScreen(chatId: chatId),
      ),
    );
    // Capabilities must not depend on publish result; refresh auth only.
    unawaited(_loadComposerCapabilities());
  }

  Future<void> _openCollection(BuildContext context) async {
    if (_composerCaps?.canCreateCollection != true) {
      _showSelectionSnack(
        _composerCaps?.reasonLabel('collection') ?? 'Недоступно',
      );
      return;
    }
    if (!context.mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const CreateCollectionScreen()),
    );
    unawaited(_loadComposerCapabilities());
  }

  Future<void> _consumeForwardOutboxIfAny(String chatId, ForwardOutboxSession? outbox,
      {String? expectedExistingDraft, bool fromInitialization = false}) async {
    final uid=ChatFileAccess.userId, epoch=ChatFileAccess.generation;
    if (outbox == null || !outbox.isCurrent) return;
    if (ForwardOutboxHost.usesDurable(context)) {
      final team = context.read<TeamCubit>().state.team.id;
      bool currentTarget() => mounted && outbox.isCurrent &&
          uid != null && uid == ChatFileAccess.userId && epoch == ChatFileAccess.generation &&
          _trackedChatId == chatId && context.read<TeamCubit>().state.team.id == team;
      try {
        final durable = await ForwardOutboxHost.durable(context);
        if (!currentTarget()) return;
        final terminalOperations = await outbox.terminalOperationsForChat(durable, chatId);
        if (!currentTarget()) return;
        _att.forgetConfirmedSent((file) => isTerminalForwardSentinel(file, terminalOperations));
        var receipt = await outbox.claimDurableForChat(chatId, durable);
        if (!currentTarget() || receipt == null) return;
        _durableForwardStore = durable;
        _durableForward = receipt;
        if (receipt.state == DurableForwardState.sent) {
          final displayed = _displayedForwardOperation;
          final generation = _forwardPreparationGeneration;
          final staged = _stagedForward, attached = _forwardPackageAttached;
          final selected = List<String>.of(_forwardSelectedIds);
          final stagedIds = List<String>.of(_stagedForwardFileIds);
          final requiredIds = Set<String>.of(_requiredForwardFileIds);
          await durable.acknowledgeSent(receipt);
          if (!currentTarget() || !identical(_durableForward, receipt)) return;
          final sentOperation = receipt.operation;
          _att.forgetConfirmedSent((file) => isTerminalForwardSentinel(file, {sentOperation}));
          _durableForward = null;
          if (displayed == sentOperation && _displayedForwardOperation == displayed &&
              _forwardPreparationGeneration == generation && identical(_stagedForward, staged) &&
              _forwardPackageAttached == attached && listEquals(_forwardSelectedIds, selected) &&
              listEquals(_stagedForwardFileIds, stagedIds) && setEquals(_requiredForwardFileIds, requiredIds)) {
            setState(() {
              _displayedForwardOperation = null;
              _forwardPackageAttached = false;
              _stagedForward = null;
              _forwardSelectedIds.clear();
              _stagedForwardFileIds.clear();
              _requiredForwardFileIds.clear();
            });
          }
          return;
        }
        if (receipt.state == DurableForwardState.sendingUnknown ||
            receipt.state == DurableForwardState.preparingUnknown) {
          final isSending = receipt.state == DurableForwardState.sendingUnknown;
          final retry = await showDialog<bool>(context: context, builder: (context) => AlertDialog(
            title: Text(isSending ? 'Отправка не подтверждена' : 'Подготовка прервана'),
            content: Text(isSending
                ? 'Проверьте чат. При повторной отправке сообщение может появиться дважды.'
                : 'Вложения могли загрузиться не полностью. Можно подготовить их заново.'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Проверить чат')),
              TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('Повторить')),
            ],
          ));
          if (retry != true || !currentTarget()) return;
          if (isSending) {
            final originalGeneration = _forwardPreparationGeneration;
            final originalStaged = _stagedForward;
            final originalAttached = _forwardPackageAttached;
            final originalSelected = List<String>.of(_forwardSelectedIds);
            final originalStagedIds = List<String>.of(_stagedForwardFileIds);
            final originalRequiredIds = Set<String>.of(_requiredForwardFileIds);
            final confirmed = await durable.retryUnknownByUser(receipt, send: (snapshot) {
              if (!currentTarget() || snapshot.chat != chatId) {
                throw const SendScopeInvalidated();
              }
              return _repo.sendMessageWithFiles(team, snapshot.text, snapshot.fileIds);
            });
            if (!currentTarget() || !identical(_durableForward, receipt)) return;
            _durableForward = confirmed;
            try { await durable.acknowledgeSent(confirmed); } catch (_) {}
            if (!currentTarget() || !identical(_durableForward, confirmed)) return;
            _att.forgetConfirmedSent((file) => isTerminalForwardSentinel(file, {confirmed.operation}));
            setState(() {
              _durableForward = null;
              if (_forwardPreparationGeneration == originalGeneration &&
                  identical(_stagedForward, originalStaged) &&
                  _forwardPackageAttached == originalAttached &&
                  listEquals(_forwardSelectedIds, originalSelected) &&
                  listEquals(_stagedForwardFileIds, originalStagedIds) &&
                  setEquals(_requiredForwardFileIds, originalRequiredIds)) {
                _forwardPackageAttached = false;
                _stagedForward = null;
                _forwardSelectedIds.clear();
                _stagedForwardFileIds.clear();
                _requiredForwardFileIds.clear();
              }
            });
          } else {
            await durable.retryPreparationByUser(receipt);
            if (currentTarget()) await _consumeForwardOutboxIfAny(chatId, outbox);
          }
          return;
        }
        bool Function()? autoApproval;
        if (receipt.state == DurableForwardState.reservedUnverified ||
            receipt.state == DurableForwardState.queued) {
          autoApproval = receipt.state == DurableForwardState.queued
              ? outbox.consumeAutoApproval(durable, receipt) : null;
          if (autoApproval == null) {
            final preview = ForwardPayload.tryParse(receipt.source);
            if (preview == null) throw const FormatException();
            final approved = await confirmReadyForward(context, preview, actionLabel: 'Подготовить');
            if (!approved || !currentTarget()) return;
          }
          if (receipt.state == DurableForwardState.reservedUnverified) {
            receipt = await durable.confirmReservation(receipt);
            if (!currentTarget()) return;
            _durableForward = receipt;
          }
        }
        bool composerEmpty() => (_ctrl.text.isEmpty ||
            (expectedExistingDraft != null && _ctrl.text == expectedExistingDraft &&
             expectedExistingDraft == (ForwardPayload.tryParse(receipt!.source)?.caption ?? ''))) && _replyTo == null &&
            _att.pending.isEmpty && !_forwardPackageAttached && _stagedForward == null;
        if (!composerEmpty()) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text(
              'В чате есть черновик. Сохранённая пересылка будет доступна после его завершения.')));
          return;
        }
        if (receipt.state == DurableForwardState.ready) {
          final prepared = ForwardPayload.tryParse(receipt.prepared ?? '');
          final ids = receipt.preparedIds;
          if (prepared == null || ids == null) throw const FormatException();
          final approved = await confirmReadyForward(context, prepared, actionLabel: 'Открыть');
          if (!approved || !currentTarget() || !composerEmpty()) return;
          if (!_att.pending.any((file) => file.path == '__FG__')) {
            _att.pending.add(LocalAttach(localId: 'durable-forward:${receipt.operation}', path: '__FG__', name: 'forward.json',
                mimeType: 'application/json', size: 0, isImage: false));
          }
          setState(() {
            _displayedForwardOperation = receipt!.operation;
            _stagedForward = prepared;
            _forwardPackageAttached = true;
            _stagedForwardFileIds..clear()..addAll(ids);
            _requiredForwardFileIds..clear()..addAll(ids);
            _ctrl.text = prepared.caption ?? '';
          });
          return;
        }
        final source = ForwardPayload.tryParse(receipt.source);
        if (source == null) throw const FormatException();
        final preparing = await durable.markPreparing(receipt);
        if (!currentTarget() || !composerEmpty() || !(autoApproval?.call() ?? true)) return;
        _durableForward = preparing;
        await _stageForwardPayload(source, receipt.sourceUrls, chatId,
            durableOperation: receipt.operation,
            isTargetCurrent: () => currentTarget() && (autoApproval?.call() ?? true),
            onPrepared: (prepared, ids, uploads) async {
          if (!currentTarget()) throw StateError('Session changed');
          final ready = await durable.markReady(preparing,
              prepared: prepared.encodeForText(), preparedIds: ids,
              uploadedIdsBySource: uploads);
          if (!currentTarget() || !(autoApproval?.call() ?? true)) {
            throw StateError('Forward source changed');
          }
          _durableForward = ready;
          _displayedForwardOperation = ready.operation;
          _stagedForwardFileIds..clear()..addAll(ids);
          _requiredForwardFileIds..clear()..addAll(ids);
        });
      } on LegacyForwardProvenanceUnknown {
        if (currentTarget()) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Сохранённая пересылка требует восстановления: её проект неизвестен.')));
      } catch (_) {
        if (currentTarget()) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Не удалось открыть сохранённую пересылку. Данные сохранены.')));
      }
      return;
    }
    ForwardOutboxData? data;
    try {
      data = await outbox.tryTakeForChat(chatId,
          requireQaHandoff: qaNoAutomaticWrites && fromInitialization);
    } catch (_) {
      if (outbox.isCurrent) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Не удалось открыть сохранённую пересылку.')));
      }
      return;
    }
    if (data == null || !mounted || !outbox.isCurrent || uid!=ChatFileAccess.userId || epoch!=ChatFileAccess.generation) return;
    final raw = data.text ?? '';
    if (!ForwardPayload.isForwardText(raw)) {
      if (raw.isNotEmpty) {
        _ctrl.text = raw;
        _ctrl.selection =
            TextSelection.fromPosition(TextPosition(offset: _ctrl.text.length));
      }
      return;
    }
    final payload = ForwardPayload.tryParse(raw);
    if (payload == null) return;
    await _stageForwardPayload(payload, data.fileUrls, chatId);
  }

  Future<void> _stageForwardPayload(
      ForwardPayload payload, List<String> fileUrls, String chatId,
      {Future<void> Function(ForwardPayload, List<String>, Map<String, String>)? onPrepared,
      bool Function()? isTargetCurrent, String? durableOperation}) async {
    final uid=ChatFileAccess.userId, epoch=ChatFileAccess.generation;
    bool sameSession()=>uid!=null && uid==ChatFileAccess.userId && epoch==ChatFileAccess.generation && (isTargetCurrent?.call() ?? true);
    if (!mounted || !sameSession()) return;
    _requiredForwardFileIds.clear();
    // Durable forwards upload fresh copies even within the same chat; the
    // server does not permit reattaching an existing message's file ID.
    final sameChat = payload.fromChatId == chatId && onPrepared == null;

    if (!_att.pending.any((x) => x.path == '__FG__')) {
      _att.pending.add(LocalAttach(
        localId: durableOperation == null ? null : 'durable-forward:$durableOperation',
        path: '__FG__',
        name: 'forward.json',
        mimeType: 'application/json',
        size: 0,
        isImage: false,
      ));
    }

    if ((payload.caption ?? '').isNotEmpty) {
      _ctrl.text = payload.caption!;
      _ctrl.selection =
          TextSelection.fromPosition(TextPosition(offset: _ctrl.text.length));
    } else {
      _ctrl.clear();
    }

    if (sameChat) {
      if (!mounted || !sameSession()) return;
      setState(() {
        _forwardPackageAttached = true;
        _stagedForward = payload;
        _forwardSelectedIds
          ..clear()
          ..addAll(payload.items.map((e) => e.messageId));
      });
      return;
    }

    setState(() {
      _forwardPackageAttached = true;
      _stagedForward = payload;
      _forwardSelectedIds.clear();
    });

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
        final copyOverride = widget.copyForwardFileOverride;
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
        await onPrepared?.call(preparedPayload, preparedIds.cast<String>(),
            {for (final e in copies.entries) e.key: e.value.id!});
        if (!mounted || !sameSession() || preparation != _forwardPreparationGeneration) return;
        setState(() {
          _requiredForwardFileIds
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

  Future<void> _cancelForwardByUser() async {
    if (_isSending) return;
    if (ForwardOutboxHost.usesDurable(context)) {
      final durable = _durableForwardStore, receipt = _durableForward;
      if (durable == null || receipt == null) return;
      final chat = _trackedChatId, team = context.read<TeamCubit>().state.team.id;
      final uid = ChatFileAccess.userId, epoch = ChatFileAccess.generation;
      bool sameTarget() => mounted && uid != null && uid == ChatFileAccess.userId &&
          epoch == ChatFileAccess.generation && _trackedChatId == chat &&
          context.read<TeamCubit>().state.team.id == team;
      bool current() => sameTarget() && identical(_durableForward, receipt);
      if (!current()) return;
      final staged = _stagedForward, attached = _forwardPackageAttached;
      final selected = List<String>.of(_forwardSelectedIds);
      final stagedIds = List<String>.of(_stagedForwardFileIds);
      final requiredIds = Set<String>.of(_requiredForwardFileIds);
      _forwardPreparationGeneration++;
      final cancelGeneration = _forwardPreparationGeneration;
      try {
        await durable.cancelByUser(receipt);
        await widget.debugAfterDurableCancel?.call();
      } catch (_) {
        if (current()) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Не удалось отменить пересылку. Данные сохранены.')));
        return;
      }
      if (!sameTarget()) return;
      if (identical(_durableForward, receipt)) _durableForward = null;
      _att.forgetConfirmedSent((file) =>
          isTerminalForwardSentinel(file, {receipt.operation}));
      if (_displayedForwardOperation != receipt.operation ||
          _forwardPreparationGeneration != cancelGeneration ||
          !identical(_stagedForward, staged) || _forwardPackageAttached != attached ||
          !listEquals(_forwardSelectedIds, selected) ||
          !listEquals(_stagedForwardFileIds, stagedIds) ||
          !setEquals(_requiredForwardFileIds, requiredIds)) return;
      setState(() {
        _displayedForwardOperation = null;
        _forwardPackageAttached = false;
        _forwardPreparationGeneration++;
        _preparingForward = false;
        _forwardPreparationFailed = false;
        _stagedForward = null;
        _forwardSelectedIds.clear();
        _stagedForwardFileIds.clear();
        _requiredForwardFileIds.clear();
      });
      return;
    }
    if (!mounted) return;
    setState(() {
      _forwardPackageAttached = false;
      _forwardPreparationGeneration++;
      _preparingForward = false;
      _forwardPreparationFailed = false;
      _stagedForward = null;
      _forwardSelectedIds.clear();
      _stagedForwardFileIds.clear();
      _requiredForwardFileIds.clear();
      _att.pending.removeWhere((file) => file.path == '__FG__');
    });
  }

  Future<void> _startForwardSelection(List<Message> selected, {VoidCallback? onPrepared}) async {
    if (selected.isEmpty) return;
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
    final selectedSnapshot = ForwardSelectionSnapshot(selected);
    final selectionAtStart = Set<String>.of(_selectedMessageIds);
    final teamId = context.read<TeamCubit>().state.team.id;
    final sourceChat = _trackedChatId;
    final initialCaption = _ctrl.text;
    bool sourceCurrent() => mounted && outbox.isCurrent && sourceChat != null &&
        _trackedChatId == sourceChat &&
        context.read<TeamCubit>().state.team.id == teamId &&
        selectedSnapshot.matches(context.read<TeamCubit>().state.chat);
    void preserveNewSelection() {
      if (sourceCurrent() && _selectedMessageIds.length == selectionAtStart.length &&
          _selectedMessageIds.containsAll(selectionAtStart)) onPrepared?.call();
    }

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
        text: (m.text ?? '').trim(),
        files: files,
      ));
    }

    final fromChatId = await _getChatIdForTeam(teamId);
    if (!sourceCurrent() || fromChatId != sourceChat) return;
    final caption = initialCaption.trim().isEmpty ? null : initialCaption.trim();
    final payload =
        ForwardPayload(fromChatId: fromChatId, caption: caption, items: items);

    final uniqueFileUrls = fileUrls.where((u) => u.isNotEmpty).toSet().toList();
    final uniqueFileIds = fileIds.where((id) => id.isNotEmpty).toSet().toList();

    if (!sourceCurrent()) return;
    final target = await (widget.forwardTargetOverride?.call() ??
        pickForwardTarget(context, isCurrent: sourceCurrent));
    if (target == null || !sourceCurrent()) return;

    if (ForwardOutboxHost.usesDurable(context)) {
      try {
        final durable = await ForwardOutboxHost.durable(context);
        if (!sourceCurrent()) return;
        final saved = await completeForwardHandoff(
          prepare: () => outbox.putDurableForChat(durable,
              chatId: target.chatId, text: payload.encodeForText(),
              isSourceCurrent: sourceCurrent,
              fileUrls: uniqueFileUrls, fileIds: uniqueFileIds),
          isCurrent: () => outbox.isCurrent, onPrepared: preserveNewSelection);
        if (!saved || !sourceCurrent()) return;
        if (target.chatId == fromChatId) {
          await _consumeForwardOutboxIfAny(target.chatId, outbox,
              expectedExistingDraft: initialCaption);
        } else {
          await target.open(context);
        }
      } catch (_) {
        if (outbox.isCurrent) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
              content: Text('Не удалось сохранить пересылку. Проверьте сохранённую пересылку и повторите.')));
        }
      }
      return;
    }

    if (target.chatId == fromChatId) {
      await completeForwardHandoff(
          prepare: () => _stageForwardPayload(payload, uniqueFileUrls, target.chatId),
          isCurrent: () => outbox.isCurrent, onPrepared: preserveNewSelection);
    } else {
      try {
        final ready = await completeForwardHandoff(
          prepare: () => outbox.putForChat(chatId: target.chatId, text: payload.encodeForText(),
            fileUrls: uniqueFileUrls, fileIds: uniqueFileIds, isSourceCurrent: sourceCurrent),
          isCurrent: () => outbox.isCurrent, onPrepared: preserveNewSelection);
        if (!ready) return;
      } catch (_) {
        if (outbox.isCurrent) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Не удалось сохранить пересылку. Попробуйте ещё раз.')));
        }
        return;
      }
      if (!sourceCurrent()) return;
      await target.open(context); // в целевом чате пакет вставится в композер
    }
  }

  // Загружаем файлы для старых сообщений (type=file)
  Future<void> _loadOldFiles() async {
    try {
      final teamId = context.read<TeamCubit>().state.team.id;
      final chatId = await _getChatIdForTeam(teamId);

      // Получаем все сообщения с type=file
      final response = await Supabase.instance.client
          .from('messages')
          .select('id, file_id')
          .eq('chat_id', chatId)
          .eq('msg_type', 'file')
          .not('file_id', 'is', null);

      safeDebugLog(
          '[ChatTab] legacy file messages found count=${response.length}');

      // Загружаем файлы из chat_files
      for (final msg in response) {
        final fileId = msg['file_id'] as String;

        // Проверяем, есть ли уже в кэше
        final cachedFile = _globalCache.getFile(fileId);
        if (cachedFile != null) {
          safeDebugLog(
              '[ChatTab] legacy file already cached id=${maskDebugId(fileId)}');
          continue;
        }

        try {
          safeDebugLog(
              '[ChatTab] loading legacy file id=${maskDebugId(fileId)}');
          final fileResponse = await Supabase.instance.client
              .from('chat_files')
              .select('*')
              .eq('id', fileId)
              .eq('is_deleted', false)
              .single();

          if (fileResponse != null) {
            final chatFile = ChatFile.fromJson(fileResponse);
            // Кэшируем файл в глобальном кэше
            await _globalCache.cacheFile(fileId, chatFile);
            safeDebugLog(
                '[ChatTab] legacy file cached file=${maskDebugId(fileId)} message=${maskDebugId(msg['id'])}');
          }
        } catch (e) {
          safeDebugLog(
              '[ChatTab] legacy file load failed id=${maskDebugId(fileId)} error=${e.runtimeType}');
        }
      }
    } catch (e) {
      safeDebugLog('[ChatTab] legacy files load failed: ${e.runtimeType}');
    }
  }

  // Удаляем старые методы загрузки файлов - теперь используем attachments из Message

  // Сохраняем файл в chat_files таблицу
  Future<ChatFile> _saveChatFileToDatabase(
      ChatFile chatFile, String userId) async {
    final id = await _repo.saveChatFile(chatFile, userId);
    return chatFile.copyWith(id: id);
  }

  // Удаляем загруженный файл из БД
  Future<void> _deleteUploadedFile(String fileId) async {
    try {
      await Supabase.instance.client
          .from('chat_files')
          .delete()
          .eq('id', fileId);

      safeDebugLog('[ChatTab] uploaded file deleted id=${maskDebugId(fileId)}');
    } catch (e) {
      safeDebugLog(
          '[ChatTab] uploaded file delete failed id=${maskDebugId(fileId)} error=${e.runtimeType}');
    }
  }

  // Определяем, нужно ли показывать аватар для сообщения
  bool _shouldShowAvatar(
      List<Message> messages, int currentIndex, String? currentUserId) {
    if (currentIndex == 0)
      return true; // Первое сообщение всегда показывает аватар

    final currentMessage = messages[currentIndex];
    final previousMessage = messages[currentIndex - 1];

    // Если предыдущее сообщение от другого автора - показываем аватар
    if (currentMessage.authorId != previousMessage.authorId) return true;

    // Если предыдущее сообщение от того же автора, но прошло больше 5 минут - показываем аватар
    final timeDiff = currentMessage.at.difference(previousMessage.at);
    if (timeDiff.inMinutes > 5) return true;

    // Если это системное сообщение - всегда показываем
    if (currentMessage.isSystem) return true;

    // Если это задание - всегда показываем
    if (currentMessage.type == MessageType.assignmentDraft ||
        currentMessage.type == MessageType.assignmentPublished) return true;

    // Если это файл - всегда показываем
    if (currentMessage.type == MessageType.file) return true;

    return false; // Не показываем аватар для группированных сообщений
  }

  // Проверяем, является ли дата тем же днем
  bool _isSameDay(DateTime a, DateTime b) {
    return a.year == b.year && a.month == b.month && a.day == b.day;
  }

  // Закрепляем текст
  void _pinText(String text) {
    _pinsCtl.pinText(text);
  }

  // Закрепляем задание
  void _pinAssignment(Assignment assignment) {
    _pinsCtl.pinAssignment(assignment);
  }

  // Показываем действия для файла
  void _showFileActions(BuildContext context, ChatFile file) {
    ca.ChatActions.showFileActions(
      context,
      file,
      onDownload: () => _downloadFile(file),
      onOpen: () => _openFile(file),
      onShare: () => _shareFile(file),
    );
  }

  // Открываем файл
  void _openFile(ChatFile file) {
    // Реализация открытия файла
    safeDebugLog('[ChatTab] open file action');
  }

  // Делимся файлом
  void _shareFile(ChatFile file) {
    // Реализация шаринга файла
    safeDebugLog('[ChatTab] share file action');
  }

  // Показываем действия для множественных файлов
  void _showMultiFileActions(BuildContext context, List<ChatFile> files) {
    ca.ChatActions.showMultiFileActions(
      context,
      files,
      onDownloadAll: () {
        for (final file in files) {
          _downloadFile(file);
        }
      },
      onOpenAll: () {
        for (final file in files) {
          _openFile(file);
        }
      },
    );
  }

  // Обработка прикрепления файла
  void _onAttachFile(File file) {
    final attachedFile = LocalAttach(
      path: file.path,
      name: file.path.split('/').last,
      mimeType: 'application/octet-stream',
      size: file.lengthSync(),
      isImage: false,
    );
    _att.add(attachedFile);
  }

  // Обработка выбора изображения
  void _onPickImage() async {
    final res = await ImagePicker().pickImage(source: ImageSource.gallery);
    if (res != null) {
      final file = File(res.path);
      final attachedFile = LocalAttach(
        path: res.path,
        name: res.path.split('/').last,
        mimeType: 'image/jpeg',
        size: file.lengthSync(),
        isImage: true,
      );
      _att.add(attachedFile);
      safeDebugLog('[ChatTab] image attached');
    }
  }

  // Обработка удаления файла
  void _onRemoveFile(LocalAttach file) {
    _att.remove(file);
  }

  // Обработка добавления файла
  void _onAddFile(LocalAttach file) {
    _att.add(file);
  }

  // Обработка изображения с клавиатуры
  void _onKeyboardImagePicked(String path) async {
    if (path.isNotEmpty && mounted) {
      final file = LocalAttach(
        path: path,
        name: path.split('/').last,
        mimeType: 'image/jpeg',
        size: await File(path).length(),
        isImage: true,
      );
      _att.add(file);
    }
  }

  // Обработка тапа на ответ
  void _onReplyTap(String replyId) {
    _scrollToMessage(replyId);
  }

  // Обработка долгого нажатия на сообщение
  void _onLongPress(BuildContext context, Message message) {
    _showMessageActions(context, message);
  }

  // Обработка реакции
  void _onReact(BuildContext context, String messageId) {
    ca.ChatActions.showReactionPicker(
        context, (emoji) => _addReaction(messageId, emoji));
  }

  // Обработка закрепления
  void _onPin(BuildContext context, Message message) {
    context.read<TeamCubit>().pinMessage(message.id, true);
  }

  // Обработка открепления
  // removed: duplicate _onUnpin for messages; use unified pin handlers

  // Обработка удаления
  void _onDelete(BuildContext context, Message message) {
    context.read<TeamCubit>().removeMessage(message.id);
  }

  // Обработка ответа
  void _onReply(Message message) {
    _replyTo = message;
    setState(() {});
    _draftRevision++;
    _saveDraftDebounced();
  }

  // Обработка закрытия ответа
  void _onCloseReply() {
    _replyTo = null;
    setState(() {});
    _draftRevision++;
    _saveDraftDebounced();
  }

  // Обработка прыжка вниз
  void _onJumpToBottom() {
    _jumpToBottom();
  }

  // Обработка кнопки "Еще"
  void _onMore(BuildContext context) async {
    await showModalBottomSheet(
      context: context,
      showDragHandle: true,
      isDismissible: true,
      enableDrag: true,
      builder: (_) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              leading: const Icon(Icons.visibility_off_outlined),
              title: const Text('Скрыть ленту'),
              onTap: () {
                Navigator.pop(context);
                setState(() => _pinsCtl.hidden = true);
              },
            ),
            ListTile(
              leading: const Icon(Icons.auto_awesome),
              title: const Text('Автозакрепление заданий'),
              trailing: Switch(
                value: _pinsCtl.autoAssignment,
                onChanged: (value) {
                  setState(() => _pinsCtl.autoAssignment = value);
                  Navigator.pop(context);
                },
              ),
            ),
            if (_pinsCtl.pins.isNotEmpty) const Divider(height: 12),
            ..._pinsCtl.pins.map((p) => ListTile(
                  leading: Icon(p.icon ?? Icons.push_pin),
                  title: Text(p.title ?? '',
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: p.subtitle != null ? Text(p.subtitle!) : null,
                  trailing: IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => setState(
                        () => _pinsCtl.pins.removeWhere((e) => e.id == p.id)),
                  ),
                  onTap: () {
                    Navigator.pop(context);
                    if (p.type == PinType.message && p.refId != null)
                      _scrollToMessage(p.refId!);
                    if (p.type == PinType.assignment && p.refId != null) {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => BlocProvider.value(
                            value: context.read<TeamCubit>(),
                            child:
                                AssignmentDetailsScreen(assignmentId: p.refId!),
                          ),
                        ),
                      );
                    }
                  },
                )),
          ],
        ),
      ),
    );
  }

  // Обработка открытия закрепленного элемента
  void _onOpen(PinEntry pin) async {
    switch (pin.type) {
      case PinType.message:
        if (pin.refId != null) {
          await _scrollToMessage(pin.refId!);
        }
        break;
      case PinType.assignment:
        if (pin.refId != null) {
          Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => BlocProvider.value(
                value: context.read<TeamCubit>(),
                child: AssignmentDetailsScreen(assignmentId: pin.refId!),
              ),
            ),
          );
        }
        break;
      case PinType.text:
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(pin.title ?? '')));
        break;
    }
  }

  // Обработка открепления закрепленного элемента
  void _onUnpin(PinEntry pin) async {
    switch (pin.type) {
      case PinType.message:
        if (pin.refId != null) {
          await context.read<TeamCubit>().pinMessage(pin.refId!, false);
        }
        break;
      case PinType.assignment:
        // Для заданий открепление не поддерживается
        break;
      case PinType.text:
        _pinsCtl.removePin(pin.id);
        break;
    }
  }

  // Обработка предложения задания
  void _onPropose(String title, String description, String? link, String? due,
      List<Map<String, String>> attachments) async {
    await context.read<TeamCubit>().proposeAssignment(
          title: title,
          description: description,
          link: link,
          due: due,
          attachments: attachments,
        );
  }

  // Обработка голосования
  void _onVote() async {
    await context.read<TeamCubit>().voteForPending();
  }

  // Обработка публикации
  void _onPublish() async {
    await context.read<TeamCubit>().publishPendingManually();
  }

  // Обработка открытия задания
  void _onOpenAssignment(String assignmentId) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => BlocProvider.value(
          value: context.read<TeamCubit>(),
          child: AssignmentDetailsScreen(assignmentId: assignmentId),
        ),
      ),
    );
  }

  // Обработка редактирования задания
  void _onEditAssignment(Assignment assignment) async {
    final res = await showEditAssignmentDialog(context, assignment);
    if (res != null) {
      final (title, description, link, due, attachments) = res;
      await context.read<TeamCubit>().updateAssignment(
            assignment.id,
            title: title,
            description: description,
            link: link,
            due: due,
            attachments: attachments,
          );
    }
  }

  // Обработка удаления задания
  void _onDeleteAssignment(Assignment assignment) async {
    await context.read<TeamCubit>().removeAssignment(assignment.id);
  }

  // Обработка закрепления задания
  void _onPinAssignment(Assignment assignment) {
    _pinAssignment(assignment);
  }

  // Обработка открепления задания
  void _onUnpinAssignment(Assignment assignment) {
    // Для заданий открепление не поддерживается
    safeDebugLog('[ChatTab] assignment unpin ignored');
  }

  // Обработка скачивания файла
  void _onDownloadFile(ChatFile file) {
    _downloadFile(file);
  }

  // Обработка открытия файла
  void _onOpenFile(ChatFile file) {
    _openFile(file);
  }

  // Обработка шаринга файла
  void _onShareFile(ChatFile file) {
    _shareFile(file);
  }

  // Обработка скачивания всех файлов
  void _onDownloadAllFiles(List<ChatFile> files) {
    for (final file in files) {
      _downloadFile(file);
    }
  }

  // Обработка открытия всех файлов
  void _onOpenAllFiles(List<ChatFile> files) {
    for (final file in files) {
      _openFile(file);
    }
  }
}
