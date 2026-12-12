import 'dart:async';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:student_ui/student_ui.dart';
import 'package:student_platform/src/core/app_connection_status.dart';
import 'package:student_platform/src/core/auth_session_scope.dart';
import 'package:student_platform/src/core/auth_session_scope_host.dart';
import 'package:student_platform/src/core/session_capabilities_host.dart';
import 'package:student_platform/src/ui/profile/profile_write_access.dart';

import 'package:student_platform/src/services/push/notification_preferences_api.dart';
import 'package:student_platform/src/services/push/push_notification_service.dart';
import 'package:student_platform/src/ui/common/friendly_empty_state.dart';

class NotificationSettingsScreen extends StatelessWidget {
  const NotificationSettingsScreen({super.key, this.readAuthorizationStatus});

  @visibleForTesting
  final Future<AuthorizationStatus> Function()? readAuthorizationStatus;

  @override
  Widget build(BuildContext context) {
    final scope = AuthSessionScopeHost.maybeOf(context);
    final owner = scope?.capture()?.userId;
    // A retained settings route must discard the previous student's controls
    // synchronously on logout, even if their request is still in flight.
    return _SessionSettings(
      key: ValueKey((scope, scope?.generation, owner)),
      scope: scope,
      generation: scope?.generation,
      owner: owner,
      readAuthorizationStatus: readAuthorizationStatus ??
          PushNotificationService.instance.currentAuthorizationStatus,
    );
  }
}

class _SessionSettings extends StatefulWidget {
  const _SessionSettings({
    super.key,
    required this.scope,
    required this.generation,
    required this.owner,
    required this.readAuthorizationStatus,
  });

  final AuthSessionScope? scope;
  final int? generation;
  final String? owner;
  final Future<AuthorizationStatus> Function() readAuthorizationStatus;

  @override
  State<_SessionSettings> createState() => _SessionSettingsState();
}

class _SessionSettingsState extends State<_SessionSettings> {
  final _api = NotificationPreferencesApi();
  late final AppLifecycleListener _lifecycle;
  int _permissionRevision = 0;
  late NotificationPreferences _prefs;
  AuthorizationStatus? _osStatus;
  bool _loading = true;
  bool _loadFailed = false;
  bool _saving = false;

  bool get _current {
    if (!mounted) return false;
    final scope = widget.scope;
    return scope == null ||
        (widget.owner != null &&
            scope.generation == widget.generation &&
            scope.capture()?.userId == widget.owner);
  }

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: _refreshPermission);
    unawaited(_refreshPermission());
    unawaited(_load());
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  Future<void> _refreshPermission() async {
    final revision = ++_permissionRevision;
    try {
      final status = await widget.readAuthorizationStatus();
      if (!_current || revision != _permissionRevision) return;
      if (_osStatus != status) setState(() => _osStatus = status);
    } catch (_) {
      // An unavailable OS permission query does not invalidate saved settings.
    }
  }

  Future<void> _load() async {
    if (!_current) return;
    setState(() {
      _loading = true;
      _loadFailed = false;
    });
    try {
      final prefs = await _api.getMine();
      if (!_current) return;
      setState(() {
        _prefs = prefs;
        _loading = false;
      });
    } catch (_) {
      if (!_current) return;
      setState(() {
        _loading = false;
        _loadFailed = true;
      });
    }
  }

  bool get _osEnabled =>
      _osStatus == AuthorizationStatus.authorized ||
      _osStatus == AuthorizationStatus.provisional;

  Future<void> _patch(Map<String, dynamic> patch) async {
    if (!_current || _saving || !hasProfileWriteAccess(context)) return;
    setState(() => _saving = true);
    try {
      final next = await _api.updateMine(patch);
      if (!_current) return;
      setState(() => _prefs = next);
    } catch (e) {
      if (!_current) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Не удалось сохранить настройки')),
      );
    } finally {
      if (_current) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final connection = AppConnectionStatusHost.maybeOf(context);
    SessionCapabilitiesHost.maybeOf(context);
    return connection == null ? _buildSettings(context) : ListenableBuilder(
      listenable: connection,
      builder: (context, _) => _buildSettings(context),
    );
  }

  Widget _buildSettings(BuildContext context) {
    final canWrite = _current && hasProfileWriteAccess(context);
    final colors = Theme.of(context).colorScheme;
    final background = Theme.of(context).scaffoldBackgroundColor;
    return Scaffold(
      appBar: AppBar(
        backgroundColor: background,
        foregroundColor: colors.onSurface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20),
          onPressed: () => Navigator.of(context).maybePop(),
        ),
        title: Text(
          'Уведомления',
          style: TextStyle(
            fontWeight: FontWeight.w800,
            color: colors.onSurface,
            fontSize: 18,
          ),
        ),
        centerTitle: true,
      ),
      body: _loading
          ? Center(child: ProductLoadingIndicator.page(color: colors.primary))
          : _loadFailed
              ? FriendlyEmptyState(
                  title: 'Не удалось загрузить настройки уведомлений',
                  fallbackIcon: Icons.cloud_off_outlined,
                  animationHeight: 64,
                  action: FilledButton(
                    onPressed: _load,
                    child: const Text('Повторить'),
                  ),
                )
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 36),
              children: [
                if (_osStatus != null) ...[
                  _OsStatusCard(
                    enabled: _osEnabled,
                    onOpenSettings: () => PushNotificationService.instance
                        .openSystemNotificationSettings(),
                  ),
                  const SizedBox(height: 22),
                ],
                const _SectionLabel('Сообщения и друзья'),
                _PrefGroup(
                  children: [
                    _PrefRow(
                      icon: Icons.chat_bubble_outline_rounded,
                      title: 'Личные сообщения',
                      subtitle: 'Новые диалоги и ответы',
                      value: _prefs.dmMessages,
                      enabled: !_saving && canWrite,
                      onChanged: (v) => _patch({'dm_messages': v}),
                      showDivider: true,
                    ),
                    _PrefRow(
                      icon: Icons.people_outline_rounded,
                      title: 'Друзья',
                      subtitle: 'Заявки и принятие',
                      value: _prefs.friendRequests && _prefs.friendAccepts,
                      enabled: !_saving && canWrite,
                      onChanged: (v) => _patch({
                        'friend_requests': v,
                        'friend_accepts': v,
                      }),
                    ),
                  ],
                ),
                const SizedBox(height: 18),
                const _SectionLabel('Учёба'),
                _PrefGroup(
                  children: [
                    _PrefRow(
                      icon: Icons.assignment_outlined,
                      title: 'Задания и учёба',
                      subtitle: 'Новые работы и дедлайны',
                      value: _prefs.studyAssignments,
                      enabled: !_saving && canWrite,
                      onChanged: (v) => _patch({'study_assignments': v}),
                      showDivider: true,
                    ),
                    _PrefRow(
                      icon: Icons.calendar_today_outlined,
                      title: 'Изменения расписания',
                      subtitle: 'Переносы и отмены пар',
                      value: _prefs.scheduleChanges,
                      enabled: !_saving && canWrite,
                      onChanged: (v) => _patch({'schedule_changes': v}),
                    ),
                  ],
                ),
                const SizedBox(height: 18),
                const _SectionLabel('Группы'),
                _PrefGroup(
                  children: [
                    _PrefRow(
                      icon: Icons.reply_rounded,
                      title: 'Ответы в группах',
                      subtitle: 'Когда отвечают вам',
                      value: _prefs.groupReplies,
                      enabled: !_saving && canWrite,
                      onChanged: (v) => _patch({'group_replies': v}),
                      showDivider: true,
                    ),
                    _PrefRow(
                      icon: Icons.forum_outlined,
                      title: 'Все сообщения групп',
                      subtitle: 'Каждое сообщение команды',
                      value: _prefs.groupAllMessages,
                      enabled: !_saving && canWrite,
                      onChanged: (v) => _patch({'group_all_messages': v}),
                      showDivider: true,
                    ),
                    _PrefRow(
                      icon: Icons.how_to_vote_outlined,
                      title: 'Темы и сборы',
                      subtitle: 'Выбор тем, дедлайны, подтверждения',
                      value: _prefs.groupActions,
                      enabled: !_saving && canWrite,
                      onChanged: (v) => _patch({'group_actions': v}),
                    ),
                  ],
                ),
                const SizedBox(height: 18),
                const _SectionLabel('Конфиденциальность'),
                _PrefGroup(
                  children: [
                    _PrefRow(
                      icon: Icons.visibility_outlined,
                      title: 'Текст в уведомлении',
                      subtitle: 'Показывать превью сообщения',
                      value: _prefs.showMessagePreview,
                      enabled: !_saving && canWrite,
                      onChanged: (v) => _patch({'show_message_preview': v}),
                    ),
                  ],
                ),
                if (kDebugMode) ...[
                  const SizedBox(height: 20),
                  Text(
                    'OS status: $_osStatus',
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
    );
  }
}

class _OsStatusCard extends StatelessWidget {
  const _OsStatusCard({
    required this.enabled,
    required this.onOpenSettings,
  });

  final bool enabled;
  final VoidCallback onOpenSettings;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(18, 18, 18, 16),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        color: colors.surface,
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color:
                      enabled ? colors.primaryContainer : colors.errorContainer,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Icon(
                  enabled
                      ? Icons.notifications_active_rounded
                      : Icons.notifications_off_outlined,
                  color: enabled
                      ? colors.onPrimaryContainer
                      : colors.onErrorContainer,
                  size: 22,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      enabled
                          ? 'Уведомления включены'
                          : 'Отключены на устройстве',
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w800,
                            color: colors.onSurface,
                          ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      enabled
                          ? 'Пуши приходят, пока разрешены в системе'
                          : 'Разрешите уведомления в настройках устройства',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: colors.onSurfaceVariant,
                            height: 1.25,
                          ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: onOpenSettings,
              style: FilledButton.styleFrom(
                backgroundColor:
                    enabled ? colors.primaryContainer : colors.primary,
                foregroundColor:
                    enabled ? colors.onPrimaryContainer : colors.onPrimary,
                elevation: 0,
                padding: const EdgeInsets.symmetric(vertical: 13),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
                textStyle: const TextStyle(
                  fontWeight: FontWeight.w700,
                  fontSize: 15,
                ),
              ),
              child: Text(
                enabled ? 'Настройки устройства' : 'Открыть настройки',
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(left: 6, bottom: 8),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 12,
          letterSpacing: 0,
          fontWeight: FontWeight.w700,
          color: colors.onSurfaceVariant,
        ),
      ),
    );
  }
}

class _PrefGroup extends StatelessWidget {
  const _PrefGroup({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Column(children: children),
    );
  }
}

class _PrefRow extends StatelessWidget {
  const _PrefRow({
    required this.icon,
    required this.title,
    required this.value,
    required this.onChanged,
    this.subtitle,
    this.enabled = true,
    this.showDivider = false,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final bool value;
  final bool enabled;
  final bool showDivider;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
          child: Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: colors.primary.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(icon, color: colors.primary, size: 20),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 16,
                        color: colors.onSurface,
                      ),
                    ),
                    if (subtitle != null) ...[
                      const SizedBox(height: 2),
                      Text(
                        subtitle!,
                        style: TextStyle(
                          fontSize: 13,
                          color: colors.onSurfaceVariant,
                          height: 1.2,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              Switch.adaptive(
                value: value,
                onChanged: enabled ? onChanged : null,
                activeThumbColor: colors.primary,
                activeTrackColor: colors.primary.withValues(alpha: 0.38),
              ),
            ],
          ),
        ),
        if (showDivider)
          Divider(
            height: 1,
            thickness: 1,
            indent: 64,
            endIndent: 14,
            color: Color(0xFFEDEAF4),
          ),
      ],
    );
  }
}
