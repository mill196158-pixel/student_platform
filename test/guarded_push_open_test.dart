import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:student_platform/src/core/online_side_effect_barrier.dart';
import 'package:student_platform/src/services/push/guarded_push_open.dart';
import 'package:student_platform/src/services/push/active_chat_tracker.dart';
import 'package:student_platform/src/services/push/push_payload.dart';
import 'package:student_platform/src/services/push/push_navigation.dart';

void main() {
  for (final type in ['team_message', 'team_reply', 'dm_message']) {
    test('tap on visible $type reads just its verified notification', () async {
      final team = type == 'dm_message' ? null : 'team-a';
      final data = {
        'type': type,
        'chat_id': 'chat-a',
        'message_id': 'message-a',
        if (team != null) 'team_id': team else 'peer_id': 'peer',
      };
      final row = <String, dynamic>{
        'id': 'notification-a',
        'recipient_id': 'owner',
        'event_type': type,
        'data': data,
      };
      final payload = PushPayload.tryParse({
        ...data,
        'notification_id': row['id'],
        'recipient_id': row['recipient_id'],
      })!;
      var visible = true;
      final leave = ActiveChatTracker.instance.enter(
        'chat-a',
        teamId: team,
        isCurrentRoute: () => visible,
      );
      addTearDown(leave);
      final writes = <String>[];
      Future<bool> tap({
        Map<String, dynamic>? record,
        bool current = true,
        bool fail = false,
      }) =>
          consumeVisibleChatTap(
            payload: payload,
            row: record ?? row,
            owner: 'owner',
            isCurrent: () => current,
            markRead: (id) async {
              if (fail) throw StateError('connection lost');
              writes.add(id);
            },
          );
      expect(await tap(), isTrue);
      expect(await tap(fail: true), isTrue);
      expect(await tap(current: false), isTrue);
      for (final invalid in [
        {...row, 'id': 'neighbor'},
        {...row, 'recipient_id': 'other'},
        {...row, 'deleted_at': 'yesterday'},
        {...row, 'read_at': 'earlier'},
        {...row, 'data': {...data, 'chat_id': 'chat-b'}},
        {...row, 'data': {...data, 'message_id': 'message-b'}},
        {...row, 'data': {...data, 'team_id': 'team-b'}},
      ]) {
        expect(await tap(record: invalid), isTrue);
      }
      final pop = ActiveChatTracker.instance.enter(
        'chat-b',
        teamId: team,
        isCurrentRoute: () => true,
      );
      expect(await tap(), isFalse);
      pop();
      visible = false;
      expect(await tap(), isFalse);
      expect(writes, ['notification-a']);
    });
  }

  test('verified owner opens, unverified payload does not', () async {
    final barrier = OnlineSideEffectBarrier(ownerIsCurrent: () => true);
    var opened = 0;
    Future<void> attempt(bool verified) => openVerifiedPush(
        barrier: barrier,
        isCurrent: () => true,
        verify: () async => verified,
        open: () async {
          opened++;
        });
    await attempt(false);
    await attempt(true);
    expect(opened, 1);
  });
  test('late verification from owner A cannot open in B', () async {
    var current = true;
    final barrier = OnlineSideEffectBarrier(ownerIsCurrent: () => current);
    final verify = Completer<bool>();
    var opened = 0;
    final work = openVerifiedPush(
        barrier: barrier,
        isCurrent: () => current,
        verify: () => verify.future,
        open: () async {
          opened++;
        });
    current = false;
    barrier.close();
    verify.complete(true);
    await work;
    expect(opened, 0);
    expect(await barrier.closeAndDrain(timeout: const Duration(seconds: 1)),
        isTrue);
  });
  testWidgets('navigation dispatch settles while pushed page remains open',
      (tester) async {
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
        MaterialApp(navigatorKey: navigator, home: const Text('home')));
    final barrier = OnlineSideEffectBarrier(ownerIsCurrent: () => true);
    final work = openVerifiedPush(
        barrier: barrier,
        isCurrent: () => true,
        verify: () async => true,
        open: () => PushNavigation.debugPushGuarded(
            navigator.currentState!,
            MaterialPageRoute<void>(
                builder: (_) => const Scaffold(body: Text('opened'))),
            barrier));
    await tester.pumpAndSettle();
    await work;
    expect(find.text('opened'), findsOneWidget);
    expect(await barrier.closeAndDrain(timeout: const Duration(seconds: 1)),
        isTrue);
    await tester.pumpAndSettle();
    expect(find.text('opened'), findsNothing);
    expect(find.text('home'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
