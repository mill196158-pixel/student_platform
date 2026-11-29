import 'package:flutter/material.dart';

import '../../learning/tabs/chat/composer/chat_composer_gate.dart';

/// Offline read-only footer with an optional authorized draft preview.
class CachedChatComposer extends StatelessWidget {
  const CachedChatComposer({super.key, this.draftText, this.readOnly = false});

  final String? draftText;
  final bool readOnly;

  @override
  Widget build(BuildContext context) => ChatComposerGate.placeholder(
        status: readOnly
            ? ChatComposerGate.offlineReadOnlyStatus
            : ChatComposerGate.offlineStatus,
        draftPreview: draftText,
      );
}
