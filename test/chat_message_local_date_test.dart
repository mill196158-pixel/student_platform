import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:student_platform/src/ui/learning/models/message.dart';
import 'package:student_platform/src/ui/learning/models/team.dart';
import 'package:student_platform/src/ui/learning/state/team_cubit.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/date_separator.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/message_bubble.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/message_receipt.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/messages/chat_message_list.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/pins/pin_controller.dart';
import 'package:student_platform/src/ui/learning/tabs/chat/search/chat_search_controller.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

Message _message(String id, DateTime at) => Message(
      id: id,
      chatId: 'chat',
      authorId: 'me',
      authorName: 'Student',
      authorLogin: 'student',
      text: 'Message $id',
      at: at,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await initializeDateFormatting('ru');
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'https://clock.example.invalid',
      publishableKey: 'fixture',
      authOptions: const FlutterAuthClientOptions(
        autoRefreshToken: false,
        detectSessionInUri: false,
        localStorage: EmptyLocalStorage(),
      ),
    );
  });
  tearDownAll(() => Supabase.instance.dispose());

  test('list and archive switch to a date only after local midnight', () {
    final now = DateTime(2024, 12, 1, 1);
    final yesterday = DateTime(2024, 11, 30, 23, 59).toUtc();
    final today = DateTime(2024, 12, 1, 0, 1).toUtc();
    expect(localChatSummaryTime(yesterday, now: now), '30.11');
    expect(localChatSummaryTime(today, now: now), '00:01');
    expect(localChatSummaryTime(today.toLocal(), now: now), '00:01');
    expect(localChatSummaryTime(null, now: now), isEmpty);
  });

  test('chat search and pins use the displayed time after local midnight', () {
    final at = DateTime(2024, 12, 1, 0, 1).toUtc();
    final pinned = _message('id', at).copyWith(isPinned: true);
    final search = ChatSearchController();
    final pins = PinController();
    addTearDown(search.dispose);
    addTearDown(pins.dispose);
    search.field.text = '00:01';
    search.recompute([pinned], ChatSearchController.matchesTime);
    expect(search.currentTargetId, pinned.id);
    if (at.hour != 0) {
      search.field.text = '${at.hour.toString().padLeft(2, '0')}:01';
      search.recompute([pinned], ChatSearchController.matchesTime);
      expect(search.matches, isEmpty);
    }
    final entries = pins.buildFromState(TeamState(
      team: const Team(
          id: 'team', name: 'Team', teacher: '', groupCode: '', icon: ''),
      chat: [pinned],
    ));
    expect(entries.single.subtitle, startsWith('01.12 00:01'));
  });

  for (final direct in [true, false]) {
    testWidgets(
        '${direct ? 'DM' : 'Group'} uses the same local day and time '
        'for server messages and a local echo', (tester) async {
      final messages = [
        _message('a', DateTime(2024, 11, 30, 23, 59).toUtc()),
        _message('b', DateTime(2024, 12, 1, 0, 1).toUtc()),
        _message('local_c', DateTime(2024, 12, 1, 0, 2)),
      ];
      final search = ChatSearchController();
      final scroll = ScrollController();
      addTearDown(search.dispose);
      addTearDown(scroll.dispose);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: ChatMessageList(
            messages: messages,
            controller: scroll,
            messageKeys: {},
            search: search,
            isDirectChat: direct,
            currentUserId: 'me',
            onReply: (_) {},
            onLongPress: (_, __, ___, ____, _____, ______) {},
            onReplyTap: (_) {},
            onReact: (_, __) {},
            selectingMessages: false,
            selectedMessageIds: const {},
            onToggleSelect: (_) {},
          ),
        ),
      ));
      await tester.pump();
      final bubbles =
          tester.widgetList<MessageBubble>(find.byType(MessageBubble));
      expect({for (final b in bubbles) b.message.id: b.time},
          {'a': '23:59', 'b': '00:01', 'local_c': '00:02'});
      expect(find.byType(DateSeparator), findsNWidgets(2));
      expect(find.byKey(const ValueKey('date-2024-11-30')), findsOneWidget);
      expect(find.byKey(const ValueKey('date-2024-12-1')), findsOneWidget);
      expect(find.text('30 ноября 2024'), findsOneWidget);
      expect(find.text('1 декабря 2024'), findsOneWidget);
      final firstOfMonth = find
          .byWidgetPredicate((w) => w is MessageBubble && w.message.id == 'b');
      expect(tester.getTopLeft(find.text('1 декабря 2024')).dy,
          lessThan(tester.getTopLeft(firstOfMonth).dy));
      expect(messages[1].at.isUtc, isTrue);
    });
  }
}
