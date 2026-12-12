import 'dart:typed_data';
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import 'package:student_platform/src/services/chat_file_access.dart';
import 'package:student_platform/src/ui/learning/models/chat_file.dart';
import 'package:student_platform/src/ui/learning/widgets/file_card.dart';
import 'package:student_platform/src/core/pinned_media_switch.dart';
import 'package:student_platform/src/ui/chats/core/project_chat_server_cache.dart';
import 'package:student_platform/src/ui/chats/core/source_bound_document_bridge.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'dm_chat_service.dart';

/// A network-free attachment preview for the experimental cached-only chat.
class CachedChatAttachment extends StatefulWidget {
  const CachedChatAttachment({super.key, required this.file, required this.service,
    this.sourceIsCurrent, this.sourceChanges, this.debugBeforeRead, this.debugOpen, this.debugRead,
    this.inlineMaxWidth, this.inlineTime, this.inlineIsMine = false, this.inlineHasCaption = false});
  final ChatFile file;
  final DmChatService service;
  final bool Function()? sourceIsCurrent;
  final Listenable? sourceChanges;
  final double? inlineMaxWidth;
  final String? inlineTime;
  final bool inlineIsMine;
  final bool inlineHasCaption;
  @visibleForTesting
  final Future<void> Function()? debugBeforeRead;
  @visibleForTesting
  final Future<bool> Function(String path)? debugOpen;
  @visibleForTesting
  final Future<Uint8List?> Function(ChatFile file)? debugRead;

  @override
  State<CachedChatAttachment> createState() => _CachedChatAttachmentState();
}

class _CachedChatAttachmentState extends State<CachedChatAttachment> {
  String? _owner;
  String? _session;
  int _generation = 0;
  int _mediaEpoch = 0;
  int _revision = 0;
  bool _expanded = false;
  final OverlayPortalController _viewer = OverlayPortalController();
  LocalHistoryEntry? _history;
  Listenable? _changes;
  late Future<Uint8List?> _bytes;
  bool _requiresConnection = false;
  static const _connectionHint =
      'Для проверки доступа подключитесь к сети и снова откройте чат.';
  Future<SourceBoundDocumentBridge?>? _sourceBridge;
  bool _sourceDispatchInFlight = false;
  bool get _sourceEnabled => sourceDocumentFenceEnabled() &&
      supportsSourceBoundDocument(widget.file) && widget.debugRead == null && widget.debugOpen == null;

  @override
  void initState() {
    super.initState();
    _bind();
  }

  @override
  void didUpdateWidget(covariant CachedChatAttachment oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.file.id != widget.file.id ||
        oldWidget.file.fileUrl != widget.file.fileUrl ||
        oldWidget.file.isDeleted != widget.file.isDeleted ||
        !identical(oldWidget.sourceIsCurrent, widget.sourceIsCurrent) ||
        !identical(oldWidget.sourceChanges, widget.sourceChanges) ||
        !identical(oldWidget.service, widget.service)) _bind();
  }

  void _bind() {
    _changes?.removeListener(_onAccessChanged);
    final revision = ++_revision;
    _requiresConnection = false;
    _expanded = false;
    final oldHistory = _history;
    _history = null;
    if (oldHistory != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => oldHistory.remove());
    }
    final url = widget.file.fileUrl;
    final file = widget.file;
    _owner = ChatFileAccess.userId;
    _session = ChatFileAccess.currentSessionBinding;
    _generation = ChatFileAccess.generation;
    _mediaEpoch = ChatFileAccess.mediaProtectionEpoch;
    _changes = Listenable.merge([
      widget.service.cachedAccessChanges!, ChatFileAccess.accessChanges,
      if (widget.sourceChanges != null) widget.sourceChanges!,
    ]);
    _changes!.addListener(_onAccessChanged);
    bool current() => mounted && revision == _revision &&
        widget.file.fileUrl == url && _allowed();
    final debugRead = widget.debugRead, debugBeforeRead = widget.debugBeforeRead;
    _sourceBridge = null;
    if (_sourceEnabled) {
      final protection = ChatFileAccess.mediaProtection;
      final cache = ProjectChatServerCache.qaInstance;
      if (protection != null && cache != null) {
        _sourceBridge = SourceBoundDocumentBridge.open(file: file, protection: protection,
            chatCache: cache, client: Supabase.instance.client,
            ownerCurrent: () => current() && identical(ChatFileAccess.mediaProtection, protection) &&
                identical(ProjectChatServerCache.qaInstance, cache), online: () => false);
      }
      _bytes = () async { return (await _sourceBridge)?.read(); }();
    } else if (debugRead == null && debugBeforeRead == null) {
      _bytes = ChatFileAccess.readCachedOnly(url, permit: current,
          onPendingRevalidation: () {
            if (current()) _requiresConnection = true;
          });
    } else {
      _bytes = () async {
        await debugBeforeRead?.call();
        if (!current()) return null;
        final bytes = debugRead == null
            ? await ChatFileAccess.readCachedOnly(url, permit: current)
            : await debugRead(file);
        return current() ? bytes : null;
      }();
    }
  }

  @override
  void dispose() {
    _revision++;
    _changes?.removeListener(_onAccessChanged);
    final oldHistory = _history;
    _history = null;
    if (oldHistory != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => oldHistory.remove());
    }
    super.dispose();
  }

  bool _allowed() {
    try {
      return (widget.sourceIsCurrent?.call() ?? true) &&
          !widget.file.isDeleted && widget.service.canReadCached &&
          ChatFileAccess.isViewerCurrent(widget.file.fileUrl, user: _owner,
              epoch: _generation, sessionBinding: _session);
    } catch (_) { return false; }
  }

  void _onAccessChanged() {
    if (mounted && _allowed() && _mediaEpoch != ChatFileAccess.mediaProtectionEpoch) {
      setState(_bind);
      return;
    }
    if (_allowed()) return;
    _expanded = false;
    final history = _history;
    if (history == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (identical(_history, history)) {
        _history = null;
        history.remove();
      }
    });
  }

  Future<void> _openDocument(int revision) async {
    bool current() => mounted && revision == _revision && _allowed();
    void notify(String message) {
      if (current()) ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(content: Text(message)));
    }
    try {
      if (!current()) return;
      if (_sourceEnabled) {
        if (_sourceDispatchInFlight) return;
        _sourceDispatchInFlight = true;
        var platformStarted = false;
        try {
        final bridge = await _sourceBridge;
        final exported = await bridge?.export(ChatFile.externalFileName(
            widget.file.fileName, widget.file.fileType));
        if (exported == null || !current() || await bridge?.read() == null || !current()) {
          notify('Локальная копия недоступна.');
          return;
        }
        final started = await bridge?.dispatch(exported,
            (path) => OpenFilex.open(path, type: ChatFile.externalOpenMime(
                widget.file.fileName, fallback: widget.file.fileType)));
        if (started == null) { notify('Локальная копия недоступна.'); return; }
        platformStarted = true;
        unawaited(started.result.then<void>((_) { _sourceDispatchInFlight = false; },
            onError: (Object _, StackTrace __) { _sourceDispatchInFlight = false; }));
        final result = await started.result.timeout(const Duration(seconds: 15));
        if (!current()) return;
        if (result.type == ResultType.noAppToOpen) notify('Нет приложения для открытия файла.');
        else if (result.type != ResultType.done) notify('Не удалось открыть сохранённый файл.');
        return;
        } finally { if (!platformStarted) _sourceDispatchInFlight = false; }
      }
      final result = await ChatFileAccess.dispatchCachedPath<Object>(widget.file.fileUrl,
          permit: current, dispatch: (path) {
        final debugOpen = widget.debugOpen;
        if (debugOpen != null) return debugOpen(path);
        return OpenFilex.open(path, type: ChatFile.externalOpenMime(
                widget.file.fileName, fallback: widget.file.fileType));
      });
      if (!current()) return;
      if (result == null) {
        notify('Локальная копия недоступна.');
        return;
      }
      if (result is bool) {
        if (!result) notify('Не удалось открыть сохранённый файл.');
      } else if (result is OpenResult) {
        if (result.type == ResultType.noAppToOpen) {
          notify('Нет приложения для открытия файла.');
        } else if (result.type != ResultType.done) {
          notify('Не удалось открыть сохранённый файл.');
        }
      }
    } on TimeoutException {
      notify('Запрос отправлен, приложение ещё отвечает.');
    } catch (_) {
      notify('Не удалось открыть сохранённый файл.');
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _changes!,
    builder: (context, _) {
      if (!_allowed()) return const SizedBox.shrink();
      return FutureBuilder<Uint8List?>(key: ValueKey(_revision), future: _bytes, builder: (context, snapshot) {
        if (!_allowed()) return const SizedBox.shrink();
        final bytes = snapshot.data;
        final revision = _revision;
        if (!widget.file.isImage) {
          final colors = Theme.of(context).colorScheme;
          return AppFileCard(
            fileName: widget.file.fileName,
            fileSize: widget.file.fileSize,
            mimeType: widget.file.fileType,
            compact: true,
            maxNameLines: widget.inlineMaxWidth == null ? 2 : 1,
            statusLabel: widget.inlineTime,
            statusColor: widget.inlineIsMine ? colors.onPrimaryContainer : colors.onSurface,
            backgroundColor: widget.inlineMaxWidth == null ? null : widget.inlineHasCaption
                ? Colors.transparent : widget.inlineIsMine ? colors.primaryContainer : colors.surface,
            borderColor: widget.inlineMaxWidth == null ? null : widget.inlineHasCaption
                ? Colors.transparent : colors.outlineVariant.withValues(alpha: .18),
            onTap: () {
              if (revision != _revision || !_allowed()) return;
              if (snapshot.connectionState != ConnectionState.done) {
                ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                  const SnackBar(content: Text('Файл ещё читается.')));
              } else if (bytes == null) {
                if (_sourceEnabled) setState(_bind);
                ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                  SnackBar(content: Text(_requiresConnection
                      ? _connectionHint : 'Локальная копия недоступна.')));
              } else {
                _openDocument(revision);
              }
            });
        }
        if (bytes == null) {
          final pending = _requiresConnection &&
              snapshot.connectionState == ConnectionState.done;
          return Text(pending
              ? '${widget.file.fileName}\n$_connectionHint'
              : 'Вложение: ${widget.file.fileName}');
        }
        void closeViewer() {
          _expanded = false;
          final history = _history;
          _history = null;
          history?.remove();
          _viewer.hide();
        }
        return OverlayPortal.targetsRootOverlay(
          controller: _viewer,
          overlayChildBuilder: (context) => ListenableBuilder(
            listenable: _changes!,
            builder: (context, _) {
              if (!_expanded || revision != _revision || !_allowed()) {
                return const SizedBox.shrink();
              }
              return Material(
                  color: Colors.white,
                  child: SafeArea(child: Stack(children: [
                    Positioned.fill(child: InteractiveViewer(
                      minScale: 1, maxScale: 5,
                      child: Center(child: Image.memory(bytes, fit: BoxFit.contain,
                        errorBuilder: (_, __, ___) => const Text('Не удалось открыть изображение'))))),
                    Positioned(top: 4, left: 4, child: IconButton(
                      tooltip: 'Назад', onPressed: closeViewer,
                      icon: const Icon(Icons.arrow_back, color: Colors.black87))),
                  ])),
              );
            },
          ),
          child: GestureDetector(
            onTap: () {
              if (_expanded || !_allowed() || revision != _revision) return;
              _expanded = true;
              final route = ModalRoute.of(context);
              if (route != null) {
                late final LocalHistoryEntry history;
                history = LocalHistoryEntry(onRemove: () {
                  if (!identical(_history, history)) return;
                  _history = null;
                  _expanded = false;
                  _viewer.hide();
                });
                _history = history;
                route.addLocalHistoryEntry(history);
              }
              _viewer.show();
            },
            child: ClipRRect(borderRadius: BorderRadius.circular(widget.inlineMaxWidth == null ? 12 : 18),
              child: Stack(alignment: Alignment.bottomRight, children: [
                ConstrainedBox(constraints: const BoxConstraints(maxHeight: 270),
                  child: Image.memory(bytes,
                    width: widget.inlineMaxWidth == null ? 220 : math.min(widget.inlineMaxWidth!, 245),
                    fit: BoxFit.contain,
                    errorBuilder: (_, __, ___) => Text('Вложение: ${widget.file.fileName}'))),
                if (widget.inlineTime != null && !widget.inlineHasCaption)
                  Positioned(bottom: 8, right: 8, child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                    decoration: BoxDecoration(color: Colors.black.withValues(alpha: .58),
                      borderRadius: BorderRadius.circular(10)),
                    child: Text(widget.inlineTime!, style: const TextStyle(color: Colors.white, fontSize: 10)))),
              ])),
          ),
        );
      });
    },
  );
}
