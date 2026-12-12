import 'package:flutter_test/flutter_test.dart';
import 'package:student_platform/src/services/push/push_payload.dart';

void main() {
  for (final length in [3, 4000]) {
    test('local tap keeps recipient and exact DM route, body length $length',
        () {
      final payload = PushPayload.tryParse({
        'type': 'dm_message',
        'notification_id': 'notice-1',
        'recipient_id': 'student-a',
        'chat_id': 'conversation',
        'message_id': 'reply',
        'body': 'я' * length,
      })!;
      final encoded = payload.toLocalPayload();
      expect(encoded.length, inInclusiveRange(1, 3500));
      final tap = PushPayload.tryParseLocalPayload(encoded)!;
      expect(tap.isForUser('student-a'), isTrue);
      expect(tap.isForUser('student-b'), isFalse);
      expect(tap.isForUser(null), isFalse);
      expect(tap.notificationId, 'notice-1');
      expect(tap.chatId, 'conversation');
      expect(tap.messageId, 'reply');
      expect(tap.raw.containsKey('body'), length == 3);
    });
  }

  test('malformed or ambiguous addresses never become unaddressed taps', () {
    for (final suffix in [
      'recipient_id=a&recipient_id=b',
      'recipient_id=%',
      'recipient_id=%ff',
    ]) {
      expect(
          PushPayload.tryParseLocalPayload('type=dm_message&$suffix'), isNull);
    }
    final tooLong = PushPayload.tryParse({
      'type': 'dm_message',
      'recipient_id': 'a',
      'chat_id': 'x' * 4000,
    })!;
    expect(PushPayload.tryParseLocalPayload(tooLong.toLocalPayload()), isNull);
    expect(
        PushPayload.tryParseLocalPayload('type=dm_message&recipient_id=')!
            .isForUser('a'),
        isFalse);
  });

  test('legacy unaddressed deliveries still require a signed-in student', () {
    final old =
        PushPayload.tryParseLocalPayload('type=team_message&chat_id=x')!;
    expect(old.isForUser(null), isFalse);
    expect(old.isForUser(''), isFalse);
    expect(old.isForUser('current'), isTrue);
  });
}
