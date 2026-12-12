import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:student_platform/src/services/push/in_app_notification_bus.dart';
import 'package:student_platform/src/services/push/push_payload.dart';
import 'package:student_platform/src/ui/notifications/in_app_toast_host.dart';
import 'package:student_platform/src/ui/notifications/notification_center_sheet.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'chat_file_durable_receipt_test.dart' show signInWithFileSession;

void main() {
  testWidgets(
      'a delayed read-all response keeps a later toast and refreshes the open inbox',
      (tester) async {
    const owner = 'aaaabbbb-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
    final bus = InAppNotificationBus.instance;
    bus.resetSession();
    final accepted = Completer<void>();
    final reply = Completer<void>();
    Completer<void>? nextList;
    var lists = 0;
    Map<String, dynamic> row(String id) => {
          'id': id,
          'title': 'Row $id',
          'body': '',
          'created_at': '2026-11-25T10:00:00Z',
          'event_type': 'announcement',
        };
    final items = [row('first')];
    await initializeDateFormatting('ru_RU');
    SharedPreferences.setMockInitialValues({});
    const channel = MethodChannel('com.llfbandit.app_links/events');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => null);
    await tester.runAsync(() async {
      await Supabase.initialize(
          url: 'https://example.invalid',
          publishableKey: 'test',
          authOptions: const FlutterAuthClientOptions(
              autoRefreshToken: false,
              detectSessionInUri: false,
              localStorage: EmptyLocalStorage()),
          httpClient: MockClient((request) async {
            Object? response;
            switch (request.url.pathSegments.last) {
              case 'get_my_app_notifications':
                lists++;
                response = items.map((row) => Map.of(row)).toList();
                final delayed = nextList;
                nextList = null;
                if (delayed != null) await delayed.future;
              case 'mark_all_notifications_read':
                items.single['read_at'] = '2026-11-25T10:01:00Z';
                accepted.complete();
                await reply.future;
              case 'hide_notification_for_me':
                final id = jsonDecode(request.body)['p_notification_id'];
                items.removeWhere((item) => item['id'] == id);
              default:
                fail('Unexpected call ${request.url.path}');
            }
            return http.Response(jsonEncode(response), 200,
                headers: {'content-type': 'application/json'},
                request: request);
          }));
      await signInWithFileSession(Supabase.instance.client, owner, owner);
    });
    try {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(MaterialApp(
        builder: (_, child) => InAppToastHost(child: child!),
        home: Scaffold(
            body: Builder(
                builder: (context) => TextButton(
                    onPressed: () => showNotificationCenterSheet(context),
                    child: const Text('Inbox')))),
      ));
      await tester.tap(find.text('Inbox'));
      await tester.pumpAndSettle();
      expect(find.text('Row first'), findsOneWidget);
      await tester.tap(find.text('Прочитать все'));
      await tester.pump();
      expect(accepted.isCompleted, isTrue);
      items.insert(0, row('new'));
      bus.emit(const InAppNotificationEvent(
          type: 'announcement',
          title: 'Fresh arrival',
          body: 'Later than the write',
          payload: PushPayload(
              version: 1, type: 'announcement', notificationId: 'new')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('Fresh arrival'), findsOneWidget);
      final beforeRead = lists;
      final readRefresh = nextList = Completer<void>();
      reply.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(lists, beforeRead + 1,
          reason: 'The local read receipt must not start a second slow fetch');
      readRefresh.complete();
      await tester.pumpAndSettle();
      expect(find.text('Row new'), findsOneWidget);
      expect(find.text('Fresh arrival'), findsOneWidget);
      expect(bus.wasDismissed('new'), isFalse);
      expect(bus.wasDismissed('first'), isTrue);

      // Several cross-device read events in a burst must trigger one fetch.
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      final before = lists;
      items.first['read_at'] = '2026-11-25T10:02:00Z';
      bus.dismissNotifications({'new'});
      bus.requestBadgeRefresh();
      bus.requestBadgeRefresh();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(lists, before + 1);
      expect(find.text('Fresh arrival'), findsNothing);
      final all = find.widgetWithText(TextButton, 'Прочитать все');
      expect(tester.widget<TextButton>(all).enabled, isFalse);

      final hideRefresh = nextList = Completer<void>();
      await tester.longPress(find.text('Row new'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(lists, before + 2,
          reason: 'The local hide receipt must not duplicate its own fetch');
      // A real event after that fetch began must still supersede the stale page.
      items.insert(0, row('later'));
      bus.requestBadgeRefresh();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(lists, before + 3);
      expect(find.text('Row later'), findsOneWidget);
      hideRefresh.complete();
      await tester.pumpAndSettle();
      expect(find.text('Row later'), findsOneWidget);
      expect(find.text('Row new'), findsNothing);
      expect(tester.widget<TextButton>(all).enabled, isTrue);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      bus.requestBadgeRefresh();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(lists, before + 3);
    } finally {
      if (!reply.isCompleted) reply.complete();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => Supabase.instance.dispose());
      messenger.setMockMethodCallHandler(channel, null);
      bus.resetSession();
    }
  });
}
