import 'dart:convert';

import 'package:astraea/models/app_settings.dart';
import 'package:astraea/models/event_model.dart';
import 'package:astraea/models/reminder_model.dart';
import 'package:astraea/models/user_model.dart';
import 'package:astraea/services/calendar_sync_service.dart';
import 'package:astraea/services/export_encryption_service.dart';
import 'package:astraea/services/local_storage_service.dart';
import 'package:astraea/services/nostr_service.dart';
import 'package:astraea/utils/constants.dart';
import 'package:astraea/utils/formstr_calendar_codec.dart';
import 'package:dart_nostr/dart_nostr.dart';
import 'package:flutter_test/flutter_test.dart';

class _InMemoryLocalStorage extends LocalStorageService {
  _InMemoryLocalStorage()
    : super(exportEncryptionService: ExportEncryptionService());

  final Map<String, Event> _events = {};

  @override
  Future<List<Event>> loadEvents() async => _events.values.toList();

  @override
  Future<void> saveEvent(Event event) async {
    _events[event.id] = event;
  }

  @override
  Future<void> deleteEvent(String eventId) async {
    _events.remove(eventId);
  }
}

class _FakeNostrService extends NostrService {
  NostrSyncSnapshot nextSnapshot = const NostrSyncSnapshot(echoesEvents: []);
  List<FormstrCalendarList> remoteCalendars = [];

  final List<Event> publishedEchoes = [];
  final List<({Event event, String viewKey})> publishedFormstrEvents = [];
  final List<FormstrCalendarList> publishedFormstrCalendars = [];
  final List<String> deletedEchoesIds = [];
  final List<({String dTag, String? formstrEventId})> deletedFormstrTargets =
      [];

  int _seq = 1;

  @override
  Future<NostrSyncSnapshot> fetchSyncSnapshot({
    required User author,
    required List<String> relayUrls,
    String defaultTimezone = 'UTC',
    DateTime? since,
  }) async {
    return nextSnapshot;
  }

  @override
  Future<List<FormstrCalendarList>> fetchFormstrCalendarLists({
    required User author,
    required List<String> relayUrls,
  }) async {
    return List<FormstrCalendarList>.from(remoteCalendars);
  }

  @override
  Future<String> publishEvent({
    required User author,
    required Event event,
    required List<String> relayUrls,
  }) async {
    publishedEchoes.add(event);
    return 'echoes_evt_${_seq++}';
  }

  @override
  Future<void> publishDeletion({
    required User author,
    required String nostrEventId,
    required List<String> relayUrls,
  }) async {
    deletedEchoesIds.add(nostrEventId);
  }

  @override
  Future<FormstrPublishResult> publishFormstrPrivateEvent({
    required User author,
    required Event event,
    required String viewKeyNsec,
    required List<String> relayUrls,
    DateTime? previousCreatedAt,
  }) async {
    publishedFormstrEvents.add((event: event, viewKey: viewKeyNsec));
    return FormstrPublishResult(
      eventId: 'formstr_evt_${_seq++}',
      relayHint: relayUrls.first,
      createdAt: event.updatedAt,
    );
  }

  @override
  Future<FormstrCalendarList> publishFormstrCalendarList({
    required User author,
    required FormstrCalendarList calendarList,
    required List<String> relayUrls,
  }) async {
    final published = FormstrCalendarList(
      id: calendarList.id,
      title: calendarList.title,
      description: calendarList.description,
      color: calendarList.color,
      eventRefs: calendarList.eventRefs,
      extraTags: calendarList.extraTags,
      eventId: 'formstr_cal_${_seq++}',
      createdAt: DateTime.now().toUtc(),
    );
    publishedFormstrCalendars.add(published);
    remoteCalendars = [
      ...remoteCalendars.where((c) => c.id != published.id),
      published,
    ];
    return published;
  }

  @override
  Future<void> publishFormstrDeletion({
    required User author,
    required String eventDTag,
    String? formstrEventId,
    required List<String> relayUrls,
  }) async {
    deletedFormstrTargets.add((
      dTag: eventDTag,
      formstrEventId: formstrEventId,
    ));
  }
}

void main() {
  final nostr = Nostr.instance;
  final testKeys = nostr.services.keys.generateKeyPair();
  final testAuthor = User(
    publicKeyHex: testKeys.public,
    npub: nostr.services.bech32.encodePublicKeyToNpub(testKeys.public),
    loginMethod: LoginMethod.generatedKey,
    privateKeyHex: testKeys.private,
  );
  const testSettings = AppSettings(
    relays: ['wss://nos.lol', 'wss://relay.formstr.app'],
    timezone: 'Europe/Rome',
  );

  group('FormstrCalendarCodec', () {
    test(
      'round-trips kind 32123 calendar list while preserving extra tags',
      () {
        const originalJson = '''
[
  ["title", "Work"],
  ["content", "Team schedule"],
  ["color", "#e91e63"],
  ["notifications", "disabled"],
  ["a", "32678:abcdef0123456789:evt-1", "wss://relay.formstr.app", "nsec1testviewkey"]
]
''';
        final parsed = FormstrCalendarList.tryParseDecrypted(
          id: 'cal-work',
          decryptedJson: originalJson,
          createdAt: DateTime.utc(2026, 12, 13, 10, 0),
          eventId: 'list-id-1',
        );
        expect(parsed, isNotNull);
        expect(parsed!.title, 'Work');
        expect(parsed.description, 'Team schedule');
        expect(parsed.color, '#e91e63');
        expect(parsed.extraTags, [
          ['notifications', 'disabled'],
        ]);
        expect(parsed.eventRefs.length, 1);
        expect(parsed.eventRefs.first.kind, 32678);
        expect(parsed.eventRefs.first.authorPubkey, 'abcdef0123456789');
        expect(parsed.eventRefs.first.eventDTag, 'evt-1');
        expect(parsed.eventRefs.first.relayUrl, 'wss://relay.formstr.app');
        expect(parsed.eventRefs.first.viewKey, 'nsec1testviewkey');

        final updated = parsed.withUpsertedRefs([
          const FormstrEventRef(
            kind: 32678,
            authorPubkey: 'abcdef0123456789',
            eventDTag: 'evt-2',
            relayUrl: 'wss://nos.lol',
            viewKey: 'nsec1second',
          ),
        ]);
        final encoded = jsonEncode(updated.toContentTags());
        final reparsed = FormstrCalendarList.tryParseDecrypted(
          id: 'cal-work',
          decryptedJson: encoded,
          createdAt: DateTime.utc(2026, 12, 13, 10, 5),
        );
        expect(reparsed!.extraTags, [
          ['notifications', 'disabled'],
        ]);
        expect(reparsed.eventRefs.map((r) => r.eventDTag).toList(), [
          'evt-1',
          'evt-2',
        ]);
      },
    );

    test('encrypts and decrypts kind 32678 private event with viewKey', () {
      final viewKey = FormstrCalendarCodec.generateViewKeyNsec();
      final original = Event(
        id: 'evt-formstr-1',
        title: 'Design review',
        description: 'Review Echoes Calendar sync',
        startTimeUtc: DateTime.utc(2026, 12, 20, 14, 0),
        endTimeUtc: DateTime.utc(2026, 12, 20, 15, 30),
        timezone: 'Europe/Rome',
        recurrence: RecurrenceType.weekly,
        recurrenceEnd: DateTime.utc(2027, 3, 1, 0, 0),
        location: 'Studio 4',
        createdAt: DateTime.utc(2026, 12, 13, 12, 0),
        updatedAt: DateTime.utc(2026, 12, 13, 12, 0),
      );

      final ciphertext = FormstrCalendarCodec.encryptPrivateEvent(
        event: original,
        authorPubkeyHex: testAuthor.publicKeyHex,
        viewKeyNsec: viewKey,
      );
      expect(ciphertext, isNot(contains('Design review')));
      expect(ciphertext, isNot(contains('Studio 4')));

      final signed = NostrEvent.fromPartialData(
        kind: AppConstants.formstrPrivateEventKind,
        content: ciphertext,
        keyPairs: testKeys,
        tags: [
          ['d', original.id],
        ],
        createdAt: original.updatedAt,
      );

      final decoded = FormstrCalendarCodec.tryDecodePrivateEvent(
        raw: signed,
        dTag: original.id,
        viewKeyNsec: viewKey,
        syncOwnerPubkey: testAuthor.publicKeyHex,
        defaultTimezone: 'Europe/Rome',
        calendarId: 'cal-1',
        calendarColorHex: '#4285f4',
      );
      expect(decoded, isNotNull);
      expect(decoded!.id, original.id);
      expect(decoded.title, 'Design review');
      expect(decoded.description, 'Review Echoes Calendar sync');
      expect(decoded.startTimeUtc, original.startTimeUtc);
      expect(decoded.endTimeUtc, original.endTimeUtc);
      expect(decoded.isAllDay, isFalse);
      expect(decoded.recurrence, RecurrenceType.weekly);
      expect(decoded.recurrenceEnd, DateTime.utc(2027, 3, 1, 0, 0));
      expect(decoded.location, 'Studio 4');
      expect(decoded.color, '0xFF4285F4');
      expect(decoded.formstrViewKey, viewKey);
      expect(decoded.formstrCalendarId, 'cal-1');
    });

    test('decodes all-day Formstr private event and public NIP-52 events', () {
      final dateEvent = NostrEvent.fromPartialData(
        kind: AppConstants.nip52DateEventKind,
        content: 'Annual meetup',
        keyPairs: testKeys,
        tags: const [
          ['d', 'nip52-day-1'],
          ['title', 'Nostr Conference'],
          ['start', '2026-12-25'],
          ['end', '2026-12-26'],
          ['location', 'Milan'],
        ],
        createdAt: DateTime.utc(2026, 12, 13, 11, 0),
      );
      final decodedDate = FormstrCalendarCodec.tryDecodePublicNip52Event(
        raw: dateEvent,
        dTag: 'nip52-day-1',
        syncOwnerPubkey: testAuthor.publicKeyHex,
        defaultTimezone: 'Europe/Rome',
      );
      expect(decodedDate, isNotNull);
      expect(decodedDate!.isAllDay, isTrue);
      expect(decodedDate.title, 'Nostr Conference');
      expect(decodedDate.description, 'Annual meetup');
      expect(decodedDate.location, 'Milan');
      expect(decodedDate.startTimeUtc, DateTime.utc(2026, 12, 25));

      final timeEvent = NostrEvent.fromPartialData(
        kind: AppConstants.nip52TimeEventKind,
        content: 'Public call',
        keyPairs: testKeys,
        tags: const [
          ['d', 'nip52-time-1'],
          ['title', 'Community Call'],
          ['start', '1797256800'],
          ['end', '1797260400'],
        ],
        createdAt: DateTime.utc(2026, 12, 13, 11, 30),
      );
      final decodedTime = FormstrCalendarCodec.tryDecodePublicNip52Event(
        raw: timeEvent,
        dTag: 'nip52-time-1',
        syncOwnerPubkey: testAuthor.publicKeyHex,
        defaultTimezone: 'UTC',
      );
      expect(decodedTime, isNotNull);
      expect(decodedTime!.isAllDay, isFalse);
      expect(decodedTime.title, 'Community Call');
      expect(decodedTime.description, 'Public call');
    });
  });

  group('CalendarSyncService bidirectional Formstr sync', () {
    test(
      'pulls Formstr events, overlays newer Formstr edits preserving reminders, '
      'and backfills existing Echoes events in one batched calendar list update',
      () async {
        final storage = _InMemoryLocalStorage();
        final nostrFake = _FakeNostrService();
        final sync = CalendarSyncService(
          localStorageService: storage,
          nostrService: nostrFake,
        );

        final existingEchoesOnly = Event(
          id: 'echoes-local-1',
          title: 'Already in Echoes',
          startTimeUtc: DateTime.utc(2026, 12, 18, 9, 0),
          endTimeUtc: DateTime.utc(2026, 12, 18, 10, 0),
          timezone: 'Europe/Rome',
          synced: true,
          nostrEventId: 'native-1',
          syncOwnerPubkey: testAuthor.publicKeyHex,
          createdAt: DateTime.utc(2026, 12, 10, 9, 0),
          updatedAt: DateTime.utc(2026, 12, 10, 9, 0),
        );
        final sharedLocal = Event(
          id: 'shared-1',
          title: 'Old title',
          startTimeUtc: DateTime.utc(2026, 12, 19, 10, 0),
          endTimeUtc: DateTime.utc(2026, 12, 19, 11, 0),
          timezone: 'Europe/Rome',
          reminders: const [Reminder(minutesBefore: 15)],
          synced: true,
          nostrEventId: 'native-shared',
          syncOwnerPubkey: testAuthor.publicKeyHex,
          formstrViewKey: 'nsec1sharedkey',
          formstrCalendarId: 'cal-main',
          createdAt: DateTime.utc(2026, 12, 10, 10, 0),
          updatedAt: DateTime.utc(2026, 12, 10, 10, 0),
        );
        await storage.saveEvent(existingEchoesOnly);
        await storage.saveEvent(sharedLocal);

        final formstrOnly = Event(
          id: 'formstr-only-1',
          title: 'Created in Formstr',
          description: 'From calendar.formstr.app',
          startTimeUtc: DateTime.utc(2026, 12, 21, 16, 0),
          endTimeUtc: DateTime.utc(2026, 12, 21, 17, 0),
          timezone: 'Europe/Rome',
          synced: true,
          syncOwnerPubkey: testAuthor.publicKeyHex,
          formstrViewKey: 'nsec1fromformstr',
          formstrEventId: 'f-evt-1',
          formstrCalendarId: 'cal-main',
          createdAt: DateTime.utc(2026, 12, 13, 12, 0),
          updatedAt: DateTime.utc(2026, 12, 13, 12, 0),
        );
        final formstrEditedShared = Event(
          id: 'shared-1',
          title: 'Updated in Formstr',
          description: 'New agenda',
          startTimeUtc: DateTime.utc(2026, 12, 19, 11, 0),
          endTimeUtc: DateTime.utc(2026, 12, 19, 12, 0),
          timezone: 'UTC',
          synced: true,
          syncOwnerPubkey: testAuthor.publicKeyHex,
          formstrViewKey: 'nsec1sharedkey',
          formstrEventId: 'f-evt-shared-2',
          formstrCalendarId: 'cal-main',
          createdAt: DateTime.utc(2026, 12, 13, 13, 0),
          updatedAt: DateTime.utc(2026, 12, 13, 13, 0),
        );

        nostrFake.nextSnapshot = NostrSyncSnapshot(
          echoesEvents: [existingEchoesOnly, sharedLocal],
          formstrEvents: [formstrOnly, formstrEditedShared],
          formstrCalendars: [
            FormstrCalendarList(
              id: 'cal-main',
              title: 'My Calendar',
              color: '#4285f4',
              eventRefs: [
                FormstrEventRef(
                  kind: AppConstants.formstrPrivateEventKind,
                  authorPubkey: testAuthor.publicKeyHex,
                  eventDTag: 'formstr-only-1',
                  relayUrl: 'wss://relay.formstr.app',
                  viewKey: 'nsec1fromformstr',
                ),
                FormstrEventRef(
                  kind: AppConstants.formstrPrivateEventKind,
                  authorPubkey: testAuthor.publicKeyHex,
                  eventDTag: 'shared-1',
                  relayUrl: 'wss://relay.formstr.app',
                  viewKey: 'nsec1sharedkey',
                ),
              ],
              createdAt: DateTime.utc(2026, 12, 13, 13, 0),
            ),
          ],
        );

        final changed = await sync.runSyncCycle(
          settings: testSettings,
          author: testAuthor,
        );
        expect(changed, 2);

        final stored = {for (final e in await storage.loadEvents()) e.id: e};
        expect(stored['formstr-only-1']?.title, 'Created in Formstr');
        expect(stored['shared-1']?.title, 'Updated in Formstr');
        // Echoes-only reminders & timezone are preserved across Formstr edits.
        expect(stored['shared-1']?.reminders.single.minutesBefore, 15);
        expect(stored['shared-1']?.timezone, 'Europe/Rome');

        // Existing Echoes event was backfilled to Formstr kind 32678 + 32123.
        expect(nostrFake.publishedFormstrEvents.map((p) => p.event.id), [
          'echoes-local-1',
        ]);
        expect(nostrFake.publishedFormstrCalendars.length, 1);
        final updatedList = nostrFake.publishedFormstrCalendars.single;
        expect(updatedList.id, 'cal-main');
        expect(updatedList.eventRefs.map((r) => r.eventDTag).toSet(), {
          'formstr-only-1',
          'shared-1',
          'echoes-local-1',
        });
      },
    );

    test(
      'propagates deletions from Echoes to Formstr and from Formstr to Echoes',
      () async {
        final storage = _InMemoryLocalStorage();
        final nostrFake = _FakeNostrService();
        final sync = CalendarSyncService(
          localStorageService: storage,
          nostrService: nostrFake,
        );

        final deletedInFormstr = Event(
          id: 'removed-remotely',
          title: 'Deleted in Formstr',
          startTimeUtc: DateTime.utc(2026, 12, 22, 9, 0),
          endTimeUtc: DateTime.utc(2026, 12, 22, 10, 0),
          timezone: 'UTC',
          synced: true,
          nostrEventId: 'native-rem',
          syncOwnerPubkey: testAuthor.publicKeyHex,
          formstrViewKey: 'nsec1rem',
          formstrEventId: 'f-rem-1',
          formstrCalendarId: 'cal-1',
          createdAt: DateTime.utc(2026, 12, 10, 9, 0),
          updatedAt: DateTime.utc(2026, 12, 10, 9, 0),
        );
        await storage.saveEvent(deletedInFormstr);

        nostrFake.nextSnapshot = NostrSyncSnapshot(
          echoesEvents: [deletedInFormstr],
          formstrEvents: const [],
          formstrCalendars: [
            FormstrCalendarList(
              id: 'cal-1',
              title: 'My Calendar',
              eventRefs: const [],
              createdAt: DateTime.utc(2026, 12, 13, 14, 0),
            ),
          ],
        );

        final changed = await sync.runSyncCycle(
          settings: testSettings,
          author: testAuthor,
        );
        expect(changed, 1);

        final afterRemoteDelete = (await storage.loadEvents()).single;
        expect(afterRemoteDelete.deleted, isTrue);
        expect(afterRemoteDelete.synced, isTrue);

        // Now test deleting an event from Echoes -> removes from 32123 + kind 5.
        final localToDelete = Event(
          id: 'del-from-echoes',
          title: 'Delete me',
          startTimeUtc: DateTime.utc(2026, 12, 23, 9, 0),
          endTimeUtc: DateTime.utc(2026, 12, 23, 10, 0),
          timezone: 'UTC',
          deleted: true,
          synced: false,
          nostrEventId: 'native-del-1',
          syncOwnerPubkey: testAuthor.publicKeyHex,
          formstrViewKey: 'nsec1del',
          formstrEventId: 'f-del-1',
          formstrCalendarId: 'cal-1',
          createdAt: DateTime.utc(2026, 12, 11, 9, 0),
          updatedAt: DateTime.utc(2026, 12, 13, 15, 0),
        );
        nostrFake.remoteCalendars = [
          FormstrCalendarList(
            id: 'cal-1',
            title: 'My Calendar',
            eventRefs: [
              FormstrEventRef(
                kind: AppConstants.formstrPrivateEventKind,
                authorPubkey: testAuthor.publicKeyHex,
                eventDTag: 'del-from-echoes',
                relayUrl: 'wss://nos.lol',
                viewKey: 'nsec1del',
              ),
            ],
            createdAt: DateTime.utc(2026, 12, 13, 14, 0),
          ),
        ];
        // Clear cache by instantiating a fresh CalendarSyncService.
        final sync2 = CalendarSyncService(
          localStorageService: storage,
          nostrService: nostrFake,
        );
        await sync2.deleteEvent(
          localToDelete,
          settings: testSettings,
          author: testAuthor,
        );

        expect(nostrFake.deletedFormstrTargets.last.dTag, 'del-from-echoes');
        expect(nostrFake.publishedFormstrCalendars.last.eventRefs, isEmpty);
      },
    );
  });
}
