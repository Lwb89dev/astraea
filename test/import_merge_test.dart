import 'dart:io';

import 'package:astraea/models/import_summary.dart';
import 'package:astraea/services/export_encryption_service.dart';
import 'package:astraea/services/local_storage_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;

/// The merge rule for events that come from another app, on a real Hive box.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(tzdata.initializeTimeZones);

  late Directory dir;
  late LocalStorageService storage;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('astraea_import_test_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => dir.path,
        );
    storage = LocalStorageService(
      exportEncryptionService: ExportEncryptionService(),
    );
    await storage.init();
  });

  tearDown(() async {
    await Hive.close();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    await dir.delete(recursive: true);
  });

  String calendar(List<String> events) =>
      'BEGIN:VCALENDAR\nVERSION:2.0\n${events.join('\n')}\nEND:VCALENDAR\n';

  String vevent(String uid, String title, {String extra = ''}) =>
      'BEGIN:VEVENT\nUID:$uid\nDTSTART;TZID=Europe/Rome:20260715T100000\n'
      'DTEND;TZID=Europe/Rome:20260715T110000\nSUMMARY:$title\n$extra\n'
      'END:VEVENT';

  Future<ImportSummary> import(String ics) =>
      storage.importEvents(ics, defaultTimezone: 'Europe/Rome');

  test('a first import adds everything and counts lost recurrences', () async {
    final summary = await import(
      calendar([
        vevent('a@x', 'A'),
        vevent('b@x', 'B', extra: 'RRULE:FREQ=WEEKLY;BYDAY=MO,WE'),
        vevent('c@x', 'C', extra: 'RRULE:FREQ=WEEKLY'),
      ]),
    );
    expect(summary.added, 3);
    expect(summary.alreadyPresent, 0);
    expect(summary.recurrencesSimplified, 1);
    expect(await storage.loadEvents(), hasLength(3));
  });

  test('importing the same calendar again adds nothing', () async {
    final ics = calendar([vevent('a@x', 'A'), vevent('b@x', 'B')]);
    await import(ics);
    final again = await import(ics);
    expect(again.added, 0);
    expect(again.alreadyPresent, 2);
    expect(await storage.loadEvents(), hasLength(2));
  });

  test('a re-import keeps the edits made after the first one', () async {
    await import(calendar([vevent('a@x', 'Original')]));
    final imported = (await storage.loadEvents()).single;
    await storage.saveEvent(imported.copyWith(title: 'My own title'));

    await import(calendar([vevent('a@x', 'Original')]));
    expect((await storage.loadEvents()).single.title, 'My own title');
  });

  test('a re-import does not bring back an event deleted since', () async {
    await import(calendar([vevent('a@x', 'A'), vevent('b@x', 'B')]));
    final first = (await storage.loadEvents()).first;
    await storage.saveEvent(first.copyWith(deleted: true));

    final again = await import(
      calendar([vevent('a@x', 'A'), vevent('b@x', 'B')]),
    );
    expect(again.added, 0);
    final live = (await storage.loadEvents()).where((e) => !e.deleted);
    expect(live, hasLength(1));
  });

  test('new events in a later export are added next to the old ones', () async {
    await import(calendar([vevent('a@x', 'A')]));
    final later = await import(
      calendar([vevent('a@x', 'A'), vevent('b@x', 'B')]),
    );
    expect(later.added, 1);
    expect(later.alreadyPresent, 1);
    expect(await storage.loadEvents(), hasLength(2));
  });

  test('the same UID twice in one file is written once', () async {
    final summary = await import(
      calendar([vevent('a@x', 'A'), vevent('a@x', 'A again')]),
    );
    expect(summary.added, 1);
    expect(summary.alreadyPresent, 1);
    expect(await storage.loadEvents(), hasLength(1));
  });

  test('imported times land at the right instant', () async {
    await import(calendar([vevent('a@x', 'A')]));
    final event = (await storage.loadEvents()).single;
    expect(event.startTimeUtc, DateTime.utc(2026, 7, 15, 8));
    expect(event.timezone, 'Europe/Rome');
  });

  test(
    'an Astraea export still merges last-write-wins, keeping its ids',
    () async {
      await import(calendar([vevent('a@x', 'A')]));
      final export = await storage.exportEventsAsIcs();
      final summary = await import(export);
      // Same ids, and not newer than what is stored: nothing to write.
      expect(summary.added, 0);
      expect(summary.alreadyPresent, 1);
      expect(await storage.loadEvents(), hasLength(1));
    },
  );

  test(
    'restoring an old Astraea backup cannot overwrite newer edits',
    () async {
      await import(calendar([vevent('a@x', 'Before')]));
      final backup = await storage.exportEventsAsIcs();

      // Edited after the backup was taken.
      final event = (await storage.loadEvents()).single;
      await storage.saveEvent(
        event.copyWith(
          title: 'Edited after the backup',
          updatedAt: DateTime.now().toUtc().add(const Duration(minutes: 5)),
        ),
      );

      final summary = await import(backup);
      expect(summary.added, 0);
      expect(
        (await storage.loadEvents()).single.title,
        'Edited after the backup',
      );
    },
  );

  test('a backup restores over an older copy of the same event', () async {
    await import(calendar([vevent('a@x', 'Newer title')]));
    final backup = await storage.exportEventsAsIcs();

    final event = (await storage.loadEvents()).single;
    await storage.saveEvent(
      event.copyWith(
        title: 'Stale local copy',
        updatedAt: DateTime.now().toUtc().subtract(const Duration(days: 1)),
      ),
    );

    expect((await import(backup)).added, 1);
    expect((await storage.loadEvents()).single.title, 'Newer title');
  });

  test('the legacy count API reports only what was written', () async {
    final ics = calendar([vevent('a@x', 'A')]);
    expect(
      await storage.importEventsFromIcs(ics, defaultTimezone: 'Europe/Rome'),
      1,
    );
    expect(
      await storage.importEventsFromIcs(ics, defaultTimezone: 'Europe/Rome'),
      0,
    );
  });

  test('ImportSummary adds up several imports', () {
    const a = ImportSummary(
      added: 2,
      alreadyPresent: 1,
      recurrencesSimplified: 1,
    );
    const b = ImportSummary(added: 3, recurrencesSimplified: 2);
    expect(
      a + b,
      const ImportSummary(
        added: 5,
        alreadyPresent: 1,
        recurrencesSimplified: 3,
      ),
    );
    expect((a + b).total, 6);
  });
}
