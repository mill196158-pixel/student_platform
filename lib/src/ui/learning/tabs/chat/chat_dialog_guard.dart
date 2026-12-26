import 'package:flutter/widgets.dart';

import '../../../../core/auth_session_scope.dart';
import '../../../../core/auth_session_scope_host.dart';
import '../../draft_session_owner.dart';

/// A root dialog can outlive the chat that opened it. Capture the owner at the
/// call site, above any nested navigator, and keep ordinary token refreshes.
class ChatDialogGuard {
  ChatDialogGuard._(this._scope, this._owner);

  factory ChatDialogGuard.capture(BuildContext context) {
    final scope = AuthSessionScopeHost.maybeRead(context);
    return ChatDialogGuard._(scope, DraftSessionSeed.capture(scope));
  }

  final AuthSessionScope? _scope;
  final DraftSessionSeed? _owner;

  bool get isCurrent =>
      _scope == null || _owner?.matchesCurrentIdentity == true;

  /// Check this again in callbacks. Auth can change before the next frame.
  Widget wrap(Widget child) {
    final scope = _scope;
    if (scope == null) return child;
    return ListenableBuilder(
      listenable: scope,
      child: child,
      builder: (context, child) {
        if (isCurrent) return child!;
        final route = ModalRoute.of(context);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (route != null && route.isActive) {
            route.navigator?.removeRoute(route);
          }
        });
        return const SizedBox.shrink();
      },
    );
  }

  /// A delayed result must never pop the page that covered this dialog.
  void close<T extends Object?>(BuildContext dialogContext, [T? result]) {
    if (!dialogContext.mounted || !isCurrent) return;
    final route = ModalRoute.of(dialogContext);
    if (route == null || !route.isActive) return;
    if (route.isCurrent) {
      Navigator.of(dialogContext).pop<T>(result);
    } else {
      route.navigator?.removeRoute(route, result);
    }
  }
}
