import 'package:flutter/material.dart';

class SearchHighlight extends StatelessWidget {
  final bool active;
  final bool isCurrent;
  final Widget child;
  final VoidCallback? onTap;

  const SearchHighlight({
    super.key,
    required this.active,
    required this.isCurrent,
    required this.child,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    if (!active) return child;

    // Paint the marker behind the row. Container would reserve border width
    // and reflow the text each time the current result changes.
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: isCurrent ? onTap : null,
      child: DecoratedBox(
        decoration: isCurrent
            ? BoxDecoration(
                color: Colors.amber.withValues(alpha: .15),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.amber.withValues(alpha: .6)),
              )
            : const BoxDecoration(),
        child: child,
      ),
    );
  }
}
