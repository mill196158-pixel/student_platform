import 'package:flutter/material.dart';
import '../composer.dart';

/// Leaves the regular composer visible while authorization is pending or
/// unavailable. Read-only surfaces contain no editable field or mutation path.
class ChatComposerGate extends StatelessWidget {
  static const offlineStatus = 'Нет сети. Отправка недоступна.';
  static const offlineReadOnlyStatus = 'Нет сети. Только чтение.';

  const ChatComposerGate({
    super.key,
    required Widget this.child,
    this.status,
    this.onRetry,
  }) : draftPreview = null;

  const ChatComposerGate.placeholder({
    super.key,
    required String this.status,
    this.onRetry,
    this.draftPreview,
  }) : child = null;

  final Widget? child;
  final String? status;
  final VoidCallback? onRetry;
  final String? draftPreview;

  @override
  Widget build(BuildContext context) {
    final label = status;
    final composer = child ?? Composer.preview(previewText: draftPreview);
    if (label == null) return composer;

    return Stack(
      children: [
        Tooltip(
          message: label,
          excludeFromSemantics: true,
          child: Semantics(
            liveRegion: true,
            label: label,
            child: ExcludeFocus(
              child: IgnorePointer(child: composer),
            ),
          ),
        ),
        if (onRetry != null)
          PositionedDirectional(
            start: 12,
            bottom: Composer.bottomPaddingOf(context) + 6,
            child: SizedBox.square(
              dimension: Composer.controlSize,
              child: IconButton.filledTonal(
                onPressed: onRetry,
                icon: const Icon(Icons.refresh),
                tooltip: 'Повторить проверку отправки',
              ),
            ),
          ),
      ],
    );
  }
}
