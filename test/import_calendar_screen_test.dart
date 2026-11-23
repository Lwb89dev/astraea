import 'package:astraea/l10n/app_localizations.dart';
import 'package:astraea/models/event_model.dart';
import 'package:astraea/models/import_summary.dart';
import 'package:astraea/providers/events_provider.dart';
import 'package:astraea/providers/service_providers.dart';
import 'package:astraea/screens/import_calendar_screen.dart';
import 'package:astraea/services/device_calendar_service.dart';
import 'package:astraea/utils/ics.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

DeviceCalendar _calendar(
  String id,
  String name, {
  int events = 3,
  bool visible = true,
  String account = 'me@example.org',
}) => DeviceCalendar(
  id: id,
  name: name,
  account: account,
  color: 0xFF2196F3,
  eventCount: events,
  visible: visible,
);

Map<Object?, Object?> _row(int id, {Map<Object?, Object?> extra = const {}}) =>
    {
      'id': id,
      'calendarId': 1,
      'accountName': 'me@example.org',
      'accountType': 'com.google',
      'syncId': 'srv-$id',
      'title': 'Event $id',
      'start': DateTime.utc(2026, 7, 15, 8).millisecondsSinceEpoch,
      'end': DateTime.utc(2026, 7, 15, 9).millisecondsSinceEpoch,
      'allDay': 0,
      'timezone': 'Europe/Rome',
      ...extra,
    };

class _FakeDevice extends DeviceCalendarService {
  _FakeDevice({
    this.supported = true,
    this.permission = true,
    this.calendarList = const [],
    this.rows = const [],
    this.failWith,
  });

  final bool supported;
  final bool permission;
  final List<DeviceCalendar> calendarList;
  final List<Map<Object?, Object?>> rows;
  final Object? failWith;

  bool permissionAsked = false;
  List<String>? requestedIds;

  @override
  bool get isSupported => supported;

  @override
  Future<bool> hasPermission() async => false;

  @override
  Future<bool> requestPermission() async {
    permissionAsked = true;
    return permission;
  }

  @override
  Future<List<DeviceCalendar>> calendars() async => calendarList;

  @override
  Future<DeviceEvents> events(List<String> calendarIds) async {
    requestedIds = calendarIds;
    if (failWith != null) throw failWith!;
    return DeviceCalendarIcs.build(rows);
  }
}

class _FakeEvents extends EventsNotifier {
  _FakeEvents([this.existing = const []]);

  final List<Event> existing;
  final imports = <String>[];

  @override
  Future<List<Event>> build() async => existing;

  @override
  Future<ImportSummary> importSummaryFromIcs(
    String raw, {
    String? password,
    required String defaultTimezone,
  }) async {
    imports.add(raw);
    final decoded = IcsCodec.decodeWithOrigin(
      raw,
      defaultTimezone: defaultTimezone,
    );
    return ImportSummary(
      added: decoded.length,
      recurrencesSimplified: decoded
          .where((d) => d.recurrenceSimplified)
          .length,
    );
  }
}

Widget _app({
  required Widget home,
  required _FakeDevice device,
  required _FakeEvents events,
}) => ProviderScope(
  overrides: [
    deviceCalendarServiceProvider.overrideWithValue(device),
    eventsProvider.overrideWith(() => events),
  ],
  child: MaterialApp(
    localizationsDelegates: const [
      AppLocalizations.delegate,
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    supportedLocales: AppLocalizations.supportedLocales,
    home: home,
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // main() does this at startup; the screen falls back to tz.local.
  setUpAll(() {
    tzdata.initializeTimeZones();
    tz.setLocalLocation(tz.getLocation('Europe/Rome'));
  });

  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('ImportCalendarScreen', () {
    Future<void> open(
      WidgetTester tester,
      _FakeDevice device, [
      _FakeEvents? events,
    ]) async {
      await tester.pumpWidget(
        _app(
          home: const ImportCalendarScreen(),
          device: device,
          events: events ?? _FakeEvents(),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets(
      'offers the phone calendars and a file where the phone has them',
      (tester) async {
        await open(tester, _FakeDevice());
        expect(find.text('Import from another calendar'), findsOneWidget);
        expect(find.byKey(const Key('import-source-device')), findsOneWidget);
        expect(find.byKey(const Key('import-source-file')), findsOneWidget);
        expect(find.textContaining('never creates duplicates'), findsOneWidget);
      },
    );

    testWidgets('offers only the file where there is no phone calendar', (
      tester,
    ) async {
      await open(tester, _FakeDevice(supported: false));
      expect(find.byKey(const Key('import-source-device')), findsNothing);
      expect(find.byKey(const Key('import-source-file')), findsOneWidget);
    });

    testWidgets('a refused permission explains itself and goes nowhere', (
      tester,
    ) async {
      final device = _FakeDevice(permission: false);
      await open(tester, device);
      await tester.tap(find.byKey(const Key('import-source-device')));
      await tester.pumpAndSettle();

      expect(device.permissionAsked, isTrue);
      expect(
        find.textContaining('Calendar access was not allowed'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('import-source-device')), findsOneWidget);
    });

    testWidgets('says so when the phone has no calendars', (tester) async {
      await open(tester, _FakeDevice());
      await tester.tap(find.byKey(const Key('import-source-device')));
      await tester.pumpAndSettle();
      expect(
        find.text('No calendars were found on this phone.'),
        findsOneWidget,
      );
    });

    testWidgets('preselects visible calendars and keeps the count honest', (
      tester,
    ) async {
      final device = _FakeDevice(
        calendarList: [
          _calendar('1', 'Personal', events: 3),
          _calendar('2', 'Holidays', events: 5, visible: false),
          _calendar('3', 'Empty', events: 0),
        ],
      );
      await open(tester, device);
      await tester.tap(find.byKey(const Key('import-source-device')));
      await tester.pumpAndSettle();

      FilledButton button() =>
          tester.widget<FilledButton>(find.byKey(const Key('import-selected')));
      Checkbox box(String id) => tester.widget<Checkbox>(
        find.descendant(
          of: find.byKey(Key('import-calendar-$id')),
          matching: find.byType(Checkbox),
        ),
      );

      // Only what the user can see in their calendar app, and not empty ones.
      expect(box('1').value, isTrue);
      expect(box('2').value, isFalse);
      expect(box('3').value, isFalse);
      expect(find.text('Import 3 events'), findsOneWidget);

      await tester.tap(find.byKey(const Key('import-calendar-2')));
      await tester.pump();
      expect(find.text('Import 8 events'), findsOneWidget);

      await tester.tap(find.byKey(const Key('import-calendar-1')));
      await tester.pump();
      expect(find.text('Import 5 events'), findsOneWidget);

      await tester.tap(find.byKey(const Key('import-calendar-2')));
      await tester.pump();
      expect(button().onPressed, isNull, reason: 'nothing selected');
    });

    testWidgets('a calendar named after its account is not shown twice', (
      tester,
    ) async {
      final device = _FakeDevice(
        calendarList: [
          _calendar('1', 'me@example.org', account: 'me@example.org'),
        ],
      );
      await open(tester, device);
      await tester.tap(find.byKey(const Key('import-source-device')));
      await tester.pumpAndSettle();
      expect(find.text('3 events'), findsOneWidget);
    });

    testWidgets('imports the chosen calendars and reports what happened', (
      tester,
    ) async {
      final events = _FakeEvents();
      final device = _FakeDevice(
        calendarList: [
          _calendar('1', 'Personal'),
          _calendar('2', 'Work', events: 2),
        ],
        rows: [
          _row(1),
          _row(
            2,
            extra: {'rrule': 'FREQ=WEEKLY', 'exdate': '20260722T080000Z'},
          ),
        ],
      );
      ImportSummary? result;
      await tester.pumpWidget(
        _app(
          device: device,
          events: events,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async =>
                    result = await Navigator.of(context).push<ImportSummary>(
                      MaterialPageRoute(
                        builder: (_) => const ImportCalendarScreen(),
                      ),
                    ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('import-source-device')));
      await tester.pumpAndSettle();
      // Both calendars are visible, so both start selected.
      await tester.tap(find.byKey(const Key('import-selected')));
      await tester.pumpAndSettle();

      expect(device.requestedIds, ['1', '2']);
      expect(events.imports, hasLength(1));
      expect(find.text('Import finished'), findsOneWidget);
      expect(find.text('2 events added'), findsOneWidget);
      expect(find.textContaining('1 repeating event'), findsOneWidget);

      await tester.tap(find.byKey(const Key('import-done')));
      await tester.pumpAndSettle();
      expect(result, const ImportSummary(added: 2, recurrencesSimplified: 1));
    });

    testWidgets('a failed read shows its code, never the calendar content', (
      tester,
    ) async {
      final device = _FakeDevice(
        calendarList: [_calendar('1', 'Personal')],
        failWith: PlatformException(
          code: 'read_failed',
          message: 'Dentist appointment, Via Roma 1',
        ),
      );
      await open(tester, device);
      await tester.tap(find.byKey(const Key('import-source-device')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('import-selected')));
      await tester.pumpAndSettle();

      expect(find.text('Import failed: read_failed'), findsOneWidget);
      expect(find.textContaining('Dentist'), findsNothing);
      // Back on the calendar list, so the user can try again.
      expect(find.byKey(const Key('import-selected')), findsOneWidget);
    });
  });

  group('offerImportOnFirstRun', () {
    /// Drives the offer and returns a reader for its result: the offer only
    /// completes once the import screen it opens is closed again.
    Future<bool? Function()> run(
      WidgetTester tester, {
      List<Event> existing = const [],
      String? tap,
    }) async {
      bool? offered;
      await tester.pumpWidget(
        _app(
          device: _FakeDevice(),
          events: _FakeEvents(existing),
          home: Consumer(
            builder: (context, ref, _) => Scaffold(
              body: TextButton(
                onPressed: () async =>
                    offered = await offerImportOnFirstRun(context, ref),
                child: const Text('go'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      if (tap != null) {
        await tester.tap(find.text(tap));
        await tester.pumpAndSettle();
      }
      return () => offered;
    }

    testWidgets('asks once on an empty calendar and opens the import', (
      tester,
    ) async {
      final offered = await run(tester, tap: 'Import');
      expect(find.text('Import from another calendar'), findsOneWidget);
      expect(find.byKey(const Key('import-source-file')), findsOneWidget);

      Navigator.of(tester.element(find.byType(ImportCalendarScreen))).pop();
      await tester.pumpAndSettle();
      expect(offered(), isTrue);

      // It is never asked a second time.
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      expect(find.text('Coming from another calendar?'), findsNothing);
    });

    testWidgets('"Not now" is respected for good', (tester) async {
      final offered = await run(tester, tap: 'Not now');
      expect(offered(), isFalse);
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      expect(find.text('Coming from another calendar?'), findsNothing);
    });

    testWidgets('never nags someone who already has events', (tester) async {
      final event = Event(
        id: 'e1',
        title: 'Existing',
        startTimeUtc: DateTime.utc(2026, 7, 15, 8),
        endTimeUtc: DateTime.utc(2026, 7, 15, 9),
        timezone: 'UTC',
        createdAt: DateTime.utc(2026, 7, 1),
        updatedAt: DateTime.utc(2026, 7, 1),
      );
      final offered = await run(tester, existing: [event]);
      expect(offered(), isFalse);
      expect(find.text('Coming from another calendar?'), findsNothing);

      // ...and it is remembered as handled, so deleting those events later
      // does not suddenly trigger the offer.
      expect(
        (await SharedPreferences.getInstance()).getBool(
          'astraea.import_offer_seen',
        ),
        isTrue,
      );
    });
  });
}
