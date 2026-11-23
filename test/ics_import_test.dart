import 'package:astraea/models/event_model.dart';
import 'package:astraea/utils/ics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;

/// What matters when a calendar comes from another app: times land at the
/// right instant, importing twice does not duplicate, and the importer is told
/// what could not be carried over.
void main() {
  setUpAll(tzdata.initializeTimeZones);

  group('time zones', () {
    String ics(String dtstart, {String dtend = '', String extra = ''}) => [
      'BEGIN:VCALENDAR',
      'BEGIN:VEVENT',
      'UID:tz-test@example.com',
      dtstart,
      if (dtend.isNotEmpty) dtend,
      'SUMMARY:Zoned',
      if (extra.isNotEmpty) extra,
      'END:VEVENT',
      'END:VCALENDAR',
    ].join('\n');

    Event decode(String text, {String zone = 'UTC'}) =>
        IcsCodec.decode(text, defaultTimezone: zone).single;

    test('reads a TZID start in that zone and keeps the zone on the event', () {
      final event = decode(
        ics(
          'DTSTART;TZID=Europe/Rome:20260715T100000',
          dtend: 'DTEND;TZID=Europe/Rome:20260715T110000',
        ),
      );
      // Rome is UTC+2 in July.
      expect(event.startTimeUtc, DateTime.utc(2026, 7, 15, 8));
      expect(event.endTimeUtc, DateTime.utc(2026, 7, 15, 9));
      expect(event.timezone, 'Europe/Rome');
    });

    test('follows daylight saving time', () {
      final winter = decode(ics('DTSTART;TZID=Europe/Rome:20260115T100000'));
      // Rome is UTC+1 in January.
      expect(winter.startTimeUtc, DateTime.utc(2026, 1, 15, 9));
    });

    test('a DTEND with no TZID of its own uses the start zone', () {
      final event = decode(
        ics(
          'DTSTART;TZID=America/New_York:20260715T090000',
          dtend: 'DTEND:20260715T100000',
        ),
      );
      expect(event.startTimeUtc, DateTime.utc(2026, 7, 15, 13));
      expect(event.endTimeUtc, DateTime.utc(2026, 7, 15, 14));
    });

    test('accepts a quoted TZID', () {
      final event = decode(ics('DTSTART;TZID="Europe/Rome":20260715T100000'));
      expect(event.startTimeUtc, DateTime.utc(2026, 7, 15, 8));
    });

    test('understands Windows zone names', () {
      final event = decode(
        ics('DTSTART;TZID=W. Europe Standard Time:20260715T100000'),
      );
      expect(event.startTimeUtc, DateTime.utc(2026, 7, 15, 8));
      expect(event.timezone, 'Europe/Berlin');
    });

    test('understands a path-prefixed TZID', () {
      final event = decode(
        ics('DTSTART;TZID=/mozilla.org/20050126_1/Europe/Rome:20260715T100000'),
      );
      expect(event.startTimeUtc, DateTime.utc(2026, 7, 15, 8));
      expect(event.timezone, 'Europe/Rome');
    });

    test('an unknown TZID falls back to the importing user zone', () {
      final event = decode(
        ics('DTSTART;TZID=Made/Up:20260715T100000'),
        zone: 'America/New_York',
      );
      expect(event.startTimeUtc, DateTime.utc(2026, 7, 15, 14));
      expect(event.timezone, 'America/New_York');
    });

    test('floating time means the importing user zone, not UTC', () {
      final event = decode(ics('DTSTART:20260715T100000'), zone: 'Europe/Rome');
      expect(event.startTimeUtc, DateTime.utc(2026, 7, 15, 8));
    });

    test('UTC times and all-day dates are left exactly as written', () {
      final utc = decode(ics('DTSTART:20260715T100000Z'), zone: 'Asia/Tokyo');
      expect(utc.startTimeUtc, DateTime.utc(2026, 7, 15, 10));
      final allDay = decode(
        ics('DTSTART;VALUE=DATE:20260715'),
        zone: 'Asia/Tokyo',
      );
      expect(allDay.isAllDay, isTrue);
      expect(allDay.startTimeUtc, DateTime.utc(2026, 7, 15));
    });

    test('an Astraea timezone property still sets the event zone', () {
      final event = decode(
        ics('DTSTART:20260715T080000Z', extra: 'X-ASTRAEA-TZ:Asia/Tokyo'),
      );
      expect(event.timezone, 'Asia/Tokyo');
    });
  });

  group('decodeWithOrigin', () {
    String vevent(String body) => [
      'BEGIN:VCALENDAR',
      'BEGIN:VEVENT',
      'DTSTART:20260715T130000Z',
      body,
      'END:VEVENT',
      'END:VCALENDAR',
    ].join('\n');

    DecodedEvent one(String body) =>
        IcsCodec.decodeWithOrigin(vevent(body), defaultTimezone: 'UTC').single;

    test('gives a foreign event the same id every time it is imported', () {
      final first = one('UID:abc@google.com\nSUMMARY:A');
      final again = one('UID:abc@google.com\nSUMMARY:A edited');
      final other = one('UID:def@google.com\nSUMMARY:A');
      expect(first.event.id, again.event.id);
      expect(first.event.id, isNot(other.event.id));
      expect(first.fromOtherApp, isTrue);
    });

    test('an event without a UID still gets a fresh id each time', () {
      expect(one('SUMMARY:A').event.id, isNot(one('SUMMARY:A').event.id));
    });

    test('a moved occurrence does not share the id of its series', () {
      final series = one('UID:abc@x.com\nRRULE:FREQ=WEEKLY');
      final moved = one(
        'UID:abc@x.com\nRECURRENCE-ID:20260722T130000Z\nSUMMARY:Moved',
      );
      expect(moved.event.id, isNot(series.event.id));
    });

    test('an Astraea export keeps its id and is not "from another app"', () {
      final decoded = one('UID:evt-9@astraea\nSUMMARY:Mine');
      expect(decoded.event.id, 'evt-9');
      expect(decoded.fromOtherApp, isFalse);
    });

    test('reports a recurrence it had to give up', () {
      expect(
        one('UID:a@x\nRRULE:FREQ=WEEKLY;BYDAY=MO,WE').recurrenceSimplified,
        isTrue,
      );
      expect(
        one('UID:a@x\nRRULE:FREQ=WEEKLY;INTERVAL=2').recurrenceSimplified,
        isTrue,
      );
      expect(one('UID:a@x\nRRULE:FREQ=WEEKLY').recurrenceSimplified, isFalse);
      expect(one('UID:a@x\nSUMMARY:Once').recurrenceSimplified, isFalse);
    });
  });
}
