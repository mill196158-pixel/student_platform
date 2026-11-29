import 'package:flutter/widgets.dart';

import '../../core/app_connection_status.dart';
import '../../core/auth_session_scope_host.dart';
import '../../core/session_capabilities.dart';
import '../../core/session_capabilities_host.dart';

/// Read-only settings cannot start writes even when an already-open editor
/// outlives the connection or changes of the admitted session.
// The capability host also wraps builds which do not use capability admission.
bool hasProfileWriteAccess(BuildContext context) {
  final connection = AppConnectionStatusHost.maybeRead(context);
  final capabilities = SessionCapabilitiesHost.maybeRead(context);
  final scope = AuthSessionScopeHost.maybeRead(context);
  return (connection == null || connection.value == true) &&
      (scope == null || scope.capture() != null) &&
      (capabilities == null ||
          (capabilities.mode == SessionCapabilityMode.blocked &&
              capabilities.lastBlockReason == null) ||
          capabilities.capture(SessionCapability.mutation) != null);
}