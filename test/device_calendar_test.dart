import 'package:astraea/models/event_model.dart';
import 'package:astraea/services/device_calendar_service.dart';
import 'package:astraea/utils/ics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;

/// 2026-07-15 08:00 UTC, as Android stores an instant.
final _start = DateTime.utc(2026, 7, 15, 8).millisecondsSinceEpoch;
final _end = DateTime.utc(2026, 7, 15, 9).millisecondsSinceEpoch;

Map<Object?, Object?> _row({
  Object id = 1,
  Object? syncId = 'srv-1',
  Object? start,
  Object? end,
  bool noEnd = false,
  String? title = 'Dentist',
  Map<Object?, Object?> extra = const {},
}) => {
  'id': id,
  'calendarId': 7,
  'accountName': 'me@example.org',
  'accountType': 'com.google',
  'syncId': syncId,
  'title': title,
  'start': start ?? _start,
  'end': noEnd ? null : (end ?? _end),
  'allDay': 0,
  'timezone': 'Europe/Rome',
  ...extra,
};

List<Event> _decode(DeviceEvents events, {String zone = 'Europe/Rome'}) =>
    IcsCodec.decode(events.ics, defaultTimezone: zone);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(tzdata.initializeTimeZones);

  group('DeviceCalendarIcs', () {
    test(
      'a timed event keeps its instant, zone, text, colour and reminders',
      () {
        final result = DeviceCalendarIcs.build([
          _row(
            extra: {
              'description': 'Bring the x-rays; and the form,\nthanks',
              'location': 'Via Roma 1, Torino',
              'color': 0xFF2196F3,
              'reminders': [30, 10, 30],
            },
          ),
        ]);
        expect(result.eventCount, 1);
        final event = _decode(result).single;
        expect(event.title, 'Dentist');
        expect(event.startTimeUtc, DateTime.utc(2026, 7, 15, 8));
        expect(event.endTimeUtc, DateTime.utc(2026, 7, 15, 9));
        expect(event.timezone, 'Europe/Rome');
        expect(event.description, 'Bring the x-rays; and the form,\nthanks');
        expect(event.location, 'Via Roma 1, Torino');
        expect(event.color, '0xFF2196F3');
        expect(event.reminders.map((r) => r.minutesBefore), [10, 30]);
      },
    );

    test('an all-day event is a date range, not a UTC instant', () {
      final result = DeviceCalendarIcs.build([
        _row(
          start: DateTime.utc(2026, 8, 3).millisecondsSinceEpoch,
          end: DateTime.utc(2026, 8, 5).millisecondsSinceEpoch,
          extra: {'allDay': 1, 'timezone': 'UTC'},
        ),
      ]);
      // Whatever zone the phone is in, the days must not shift.
      final event = _decode(result, zone: 'Pacific/Auckland').single;
      expect(event.isAllDay, isTrue);
      expect(event.startTimeUtc, DateTime.utc(2026, 8, 3));
      expect(event.endTimeUtc, DateTime.utc(2026, 8, 4)); // last day, inclusive
    });

    test('a recurring event uses its duration, since it has no end', () {
      final result = DeviceCalendarIcs.build([
        _row(
          noEnd: true,
          extra: {'duration': 'P5400S', 'rrule': 'FREQ=WEEKLY'},
        ),
      ]);
      final event = _decode(result).single;
      expect(event.recurrence, RecurrenceType.weekly);
      expect(event.endTimeUtc, DateTime.utc(2026, 7, 15, 9, 30));
    });

    test('with neither end nor duration an event lasts an hour', () {
      final event = _decode(
        DeviceCalendarIcs.build([_row(noEnd: true)]),
      ).single;
      expect(event.endTimeUtc, DateTime.utc(2026, 7, 15, 9));
    });

    test('a repeat with skipped dates is imported once and counted', () {
      final result = DeviceCalendarIcs.build([
        _row(extra: {'rrule': 'FREQ=WEEKLY', 'exdate': '20260722T080000Z'}),
        _row(id: 2, syncId: 'srv-2', extra: {'rrule': 'FREQ=WEEKLY'}),
      ]);
      expect(result.recurrencesSimplified, 1);
      // The importer must be able to see it too, to count only what it adds.
      final flags = IcsCodec.decodeWithOrigin(
        result.ics,
        defaultTimezone: 'Europe/Rome',
      ).map((d) => d.recurrenceSimplified).toList();
      expect(flags, [true, false]);
      final events = _decode(result);
      expect(events[0].recurrence, RecurrenceType.none);
      expect(events[1].recurrence, RecurrenceType.weekly);
    });

    test('a cancelled exception is not an event', () {
      final result = DeviceCalendarIcs.build([
        _row(extra: {'status': 2}),
        _row(id: 2, syncId: 'srv-2', extra: {'status': 1}),
      ]);
      expect(result.eventCount, 1);
    });

    test('a row with no start is skipped instead of failing the import', () {
      final bad = _row()..remove('start');
      final result = DeviceCalendarIcs.build([bad, _row(id: 2)]);
      expect(result.eventCount, 1);
    });

    test('the same device event always maps to the same Astraea id', () {
      String idOf(Map<Object?, Object?> row) =>
          _decode(DeviceCalendarIcs.build([row])).single.id;
      expect(idOf(_row()), idOf(_row(title: 'Renamed')));
      // The row id is reassigned when an account re-syncs; the server id is not.
      expect(idOf(_row(id: 1)), idOf(_row(id: 99)));
      expect(idOf(_row()), isNot(idOf(_row(syncId: 'srv-2'))));
    });

    test(
      'a local event with no server id is told apart by calendar and row',
      () {
        String idOf(Object id) => _decode(
          DeviceCalendarIcs.build([_row(id: id, syncId: null)]),
        ).single.id;
        expect(idOf(1), idOf(1));
        expect(idOf(1), isNot(idOf(2)));
      },
    );

    test('an edited occurrence is not mistaken for its series', () {
      final series = _row(extra: {'rrule': 'FREQ=WEEKLY'});
      final moved = _row(
        id: 2,
        syncId: 'srv-1',
        extra: {
          'originalSyncId': 'srv-1',
          'originalInstanceTime': _start + 7 * 86400000,
        },
      );
      final ids = _decode(
        DeviceCalendarIcs.build([series, moved]),
      ).map((e) => e.id).toSet();
      expect(ids, hasLength(2));
    });

    test('ignores reminders that are negative, huge or not numbers', () {
      final event = _decode(
        DeviceCalendarIcs.build([
          _row(
            extra: {
              'reminders': [-1, 15, 99999999, 'x', null],
            },
          ),
        ]),
      ).single;
      expect(event.reminders.map((r) => r.minutesBefore), [15]);
    });

    test('carries the truncated flag through', () {
      expect(
        DeviceCalendarIcs.build(const [], truncated: true).truncated,
        isTrue,
      );
      expect(DeviceCalendarIcs.build(const []).truncated, isFalse);
    });
  });

  group('DeviceCalendarService over the channel', () {
    late MethodChannel channel;
    final calls = <MethodCall>[];

    setUp(() {
      calls.clear();
      channel = const MethodChannel(DeviceCalendarService.channelName);
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    void mock(Future<Object?> Function(MethodCall) handler) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) {
            calls.add(call);
            return handler(call);
          });
    }

    test('lists calendars, naming an unnamed one after its account', () async {
      mock(
        (_) async => [
          {
            'id': 3,
            'name': 'Work',
            'account': 'me@example.org',
            'color': 0xFFE91E63,
            'eventCount': 120,
            'visible': true,
          },
          {'id': 4, 'name': '  ', 'account': 'Calendula', 'visible': false},
        ],
      );
      final list = await DeviceCalendarService().calendars();
      expect(list, hasLength(2));
      expect(list[0].id, '3');
      expect(list[0].eventCount, 120);
      expect(list[1].name, 'Calendula');
      expect(list[1].visible, isFalse);
    });

    test('asks for events of the chosen calendars with a limit', () async {
      mock(
        (call) async => {
          'rows': [_row()],
          'truncated': true,
        },
      );
      final events = await DeviceCalendarService().events(['7', '8']);
      expect(calls.single.method, 'events');
      expect(calls.single.arguments['calendarIds'], ['7', '8']);
      expect(calls.single.arguments['limit'], DeviceCalendarService.maxEvents);
      expect(events.eventCount, 1);
      expect(events.truncated, isTrue);
    });

    test(
      'permission calls default to "no" when the bridge says nothing',
      () async {
        mock((_) async => null);
        final service = DeviceCalendarService();
        expect(await service.hasPermission(), isFalse);
        expect(await service.requestPermission(), isFalse);
      },
    );
  });
}
