import 'package:flutter/material.dart';
import 'chat_search_controller.dart';

class InlineSearchBar extends StatefulWidget {
  final ChatSearchController controller;
  final VoidCallback onClose;
  final Future<bool> Function()? searchEarlier;
  final bool loadingEarlier;

  const InlineSearchBar({
    super.key,
    required this.controller,
    required this.onClose,
    this.searchEarlier,
    this.loadingEarlier = false,
  });

  @override
  State<InlineSearchBar> createState() => _InlineSearchBarState();
}

class _InlineSearchBarState extends State<InlineSearchBar> {
  final _focus = FocusNode();
  String? _failedQuery;
  bool _requesting = false;

  Future<void> _loadEarlier() async {
    final load = widget.searchEarlier;
    if (load == null || widget.loadingEarlier || _requesting) return;
    final query = widget.controller.field.text;
    _requesting = true;
    _focus.unfocus();
    try {
      final success = await load();
      if (mounted) setState(() => _failedQuery = success ? null : query);
    } finally {
      _requesting = false;
    }
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  void _close() {
    _focus.unfocus();
    widget.onClose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final controller = widget.controller;
    final label = Theme.of(context).textTheme.labelMedium?.copyWith(
      color: cs.onSurfaceVariant,
      fontWeight: FontWeight.w600,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _close();
      },
      child: Container(
        margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
        padding: const EdgeInsets.symmetric(horizontal: 2),
        decoration: BoxDecoration(
          color: cs.surfaceContainerLow,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
              color: cs.outlineVariant.withValues(alpha: .75), width: .8),
        ),
        child: ListenableBuilder(
          listenable: controller,
          builder: (context, _) {
            final total = controller.total.value;
            final index = controller.index.value;
            Widget action(
                    IconData icon, String tooltip, VoidCallback? onPressed) =>
                SizedBox.square(
                  dimension: 44,
                  child: IconButton(
                    tooltip: tooltip,
                    icon: Icon(icon),
                    iconSize: 21,
                    onPressed: onPressed,
                  ),
                );
            final controls = Row(
              children: [
                if (controller.isSearching)
                  action(Icons.cancel_rounded, 'Очистить поиск', () {
                    controller.clear();
                    _focus.requestFocus();
                  })
                else
                  SizedBox.square(
                    dimension: 44,
                    child: Icon(Icons.search,
                        size: 20, color: cs.onSurfaceVariant),
                  ),
                Expanded(
                  child: TextField(
                    controller: controller.field,
                    focusNode: _focus,
                    autofocus: true,
                    textInputAction: TextInputAction.search,
                    style: TextStyle(color: cs.onSurface),
                    decoration: InputDecoration(
                      isCollapsed: true,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      hintText: 'Текст, автор, файл, время',
                      hintStyle: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ),
                ),
                if (controller.isSearching) const SizedBox(width: 8),
                if (controller.isSearching)
                  Semantics(
                    liveRegion: true,
                    child: ConstrainedBox(
                      constraints:
                          BoxConstraints(maxWidth: total == 0 ? 112 : 62),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          total == 0 ? 'Не найдено' : '$index/$total',
                          semanticsLabel: total == 0
                              ? 'Не найдено'
                              : 'Результат $index из $total',
                          style: label,
                        ),
                      ),
                    ),
                  ),
                if (total > 0) ...[
                  action(Icons.keyboard_arrow_up, 'Вперёд',
                      total > 1 ? controller.next : null),
                  action(Icons.keyboard_arrow_down, 'Назад',
                      total > 1 ? controller.prev : null),
                ],
                action(Icons.close, 'Закрыть', _close),
              ],
            );
            final showEarlier = widget.searchEarlier != null &&
                controller.isSearching &&
                index == total;
            return Column(mainAxisSize: MainAxisSize.min, children: [
              controls,
              if (showEarlier)
                TextButton(
                  onPressed: widget.loadingEarlier ? null : _loadEarlier,
                  child: Text(
                    widget.loadingEarlier
                        ? 'Ищем в истории…'
                        : _failedQuery == controller.field.text
                            ? 'Не удалось загрузить. Повторить'
                            : 'Искать в более ранних сообщениях',
                    textAlign: TextAlign.center,
                  ),
                ),
            ]);
          },
        ),
      ),
    );
  }
}
