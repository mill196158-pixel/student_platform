import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:student_platform/src/services/push/active_chat_tracker.dart';
import 'package:student_platform/src/ui/notifications/in_app_toast_host.dart';
import 'package:student_platform/src/ui/notifications/push_session_host.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

void main() {
  final tracker = ActiveChatTracker.instance;

  testWidgets('a team message is visible over Files but quiet inside Chat',
      (tester) async {
    late void Function(PostgresChangePayload) deliver;
    final chatVisible = ValueNotifier(true);
    addTearDown(tracker.enter('chat',
        teamId: 'team', isCurrentRoute: () => chatVisible.value));
    addTearDown(chatVisible.dispose);
    await tester.pumpWidget(MaterialApp(
      home: PushSessionHost(
        debugCurrentUser: () => 'owner',
        debugAuthenticated: () async {},
        debugFlush: () async {},
        debugReconcile: () async {},
        debugSubscribe: (callback) => deliver = callback,
        child: InAppToastHost(
          child: Scaffold(
            body: ValueListenableBuilder(
              valueListenable: chatVisible,
              builder: (context, visible, child) => TextButton(
                onPressed: () => chatVisible.value = !visible,
                child: Text(visible ? 'К файлам' : 'К чату'),
              ),
            ),
          ),
        ),
      ),
    ));

    Future<void> receive(String id) async {
      deliver(PostgresChangePayload(
        schema: 'public',
        table: 'app_notifications',
        commitTimestamp: DateTime(2026),
        eventType: PostgresChangeEvent.insert,
        newRecord: {
          'id': id,
          'recipient_id': 'owner',
          'event_type': 'team_message',
          'title': id,
          'body': 'Сообщение',
          'data': {'chat_id': 'chat', 'team_id': 'team'},
        },
        oldRecord: const {},
        errors: null,
      ));
      await tester.pump();
      await tester.pumpAndSettle();
    }

    await receive('visible-chat');
    expect(find.text('visible-chat'), findsNothing);
    await tester.tap(find.text('К файлам'));
    await tester.pumpAndSettle();
    await receive('hidden-chat');
    expect(find.text('hidden-chat'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tester.tap(find.text('К чату'));
    await tester.pumpAndSettle();
    await receive('returned-chat');
    expect(find.text('returned-chat'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('a nested chat leaves the original registration intact on return', () {
    var nested = false;
    addTearDown(tracker.enter('first',
        teamId: 'team', isCurrentRoute: () => !nested));
    nested = true;
    final leave = tracker.enter('second', isCurrentRoute: () => nested);
    addTearDown(leave);
    expect(tracker.isActive('second'), isTrue);
    expect(tracker.isActive('first'), isFalse);
    nested = false;
    leave();
    expect(tracker.isActive('first'), isTrue);
    expect(tracker.isCurrentTeamChat('team', 'first'), isTrue);
  });

  test('disposing a previous route cannot clear a newer copy of that chat', () {
    final first = tracker.enter('same', isCurrentRoute: () => false);
    final second = tracker.enter('same', isCurrentRoute: () => true);
    addTearDown(first);
    addTearDown(second);
    first();
    expect(tracker.isActive('same'), isTrue);
    second();
    expect(tracker.isActive('same'), isFalse);
  });
}
