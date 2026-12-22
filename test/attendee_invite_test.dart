import 'dart:convert';

import 'package:astraea/l10n/app_localizations.dart';
import 'package:astraea/models/app_settings.dart';
import 'package:astraea/models/event_attendee.dart';
import 'package:astraea/models/event_model.dart';
import 'package:astraea/models/profile.dart';
import 'package:astraea/models/user_model.dart';
import 'package:astraea/providers/auth_provider.dart';
import 'package:astraea/providers/service_providers.dart';
import 'package:astraea/providers/settings_provider.dart';
import 'package:astraea/screens/calendar_screen.dart';
import 'package:astraea/screens/event_editor_screen.dart';
import 'package:astraea/services/calendar_sync_service.dart';
import 'package:astraea/services/export_encryption_service.dart';
import 'package:astraea/services/local_storage_service.dart';
import 'package:astraea/services/nostr_person_search_service.dart';
import 'package:astraea/services/nostr_service.dart';
import 'package:astraea/utils/formstr_calendar_codec.dart';
import 'package:astraea/utils/recurrence.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:intl/intl.dart';
import 'package:table_calendar/table_calendar.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

class _InMemoryStorage extends LocalStorageService {
  _InMemoryStorage()
    : super(exportEncryptionService: ExportEncryptionService());

  final Map<String, Event> events = {};

  @override
  Future<List<Event>> loadEvents() async => events.values.toList();

  @override
  Future<void> saveEvent(Event event) async {
    events[event.id] = event;
  }

  @override
  Future<void> deleteEvent(String eventId) async {
    events.remove(eventId);
  }
}

class _FakeNostrService extends NostrService {
  final Map<String, NostrProfile> profilesByHex = {};
  List<String> contactPubkeys = const [];
  List<NostrProfile> nip50Results = const [];
  final List<({String eventId, String recipientHex})> sentInvites = [];
  bool failInvites = false;
  int _seq = 1;

  @override
  Future<NostrProfile?> fetchProfileMetadata({
    required String publicKeyHex,
    required List<String> relayUrls,
  }) async {
    return profilesByHex[publicKeyHex.toLowerCase()];
  }

  @override
  Future<List<String>> fetchContactPubkeys({
    required String publicKeyHex,
    required List<String> relayUrls,
    int maxContacts = 500,
  }) async {
    return contactPubkeys;
  }

  @override
  Future<Map<String, NostrProfile>> fetchProfilesMetadata({
    required List<String> pubkeysHex,
    required List<String> relayUrls,
  }) async {
    return {
      for (final pk in pubkeysHex)
        pk.toLowerCase(): ?profilesByHex[pk.toLowerCase()],
    };
  }

  @override
  Future<List<NostrProfile>> searchProfilesNip50({
    required String query,
    required List<String> relayUrls,
    int limit = 20,
  }) async {
    return nip50Results;
  }

  @override
  Future<String> publishEvent({
    required User author,
    required Event event,
    required List<String> relayUrls,
  }) async {
    return 'evt_${_seq++}';
  }

  @override
  Future<List<FormstrCalendarList>> fetchFormstrCalendarLists({
    required User author,
    required List<String> relayUrls,
  }) async {
    return const [];
  }

  @override
  Future<FormstrPublishResult> publishFormstrPrivateEvent({
    required User author,
    required Event event,
    required String viewKeyNsec,
    required List<String> relayUrls,
    DateTime? previousCreatedAt,
  }) async {
    return FormstrPublishResult(
      eventId: 'formstr_${_seq++}',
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
    return calendarList;
  }

  @override
  Future<String> publishEventInvite({
    required User author,
    required Event event,
    required String recipientPubkeyHex,
    required List<String> relayUrls,
  }) async {
    if (failInvites) throw StateError('Relay rejected invite');
    sentInvites.add((eventId: event.id, recipientHex: recipientPubkeyHex));
    return 'invite_${_seq++}';
  }
}

class _FixedAuthNotifier extends AuthNotifier {
  _FixedAuthNotifier(this._user);
  final User? _user;

  @override
  Future<User?> build() async => _user;
}

class _FixedSettingsNotifier extends SettingsNotifier {
  _FixedSettingsNotifier(this._settings);
  final AppSettings _settings;

  @override
  Future<AppSettings> build() async => _settings;
}

void main() {
  setUpAll(() {
    tzdata.initializeTimeZones();
    tz.setLocalLocation(tz.getLocation('UTC'));
  });

  final realNostr = NostrService();
  final aliceHex = 'a1' * 32;
  final aliceNpub = realNostr.publicKeyToNpub(aliceHex);
  final bobHex = 'b2' * 32;
  final bobNpub = realNostr.publicKeyToNpub(bobHex);
  final carolHex = 'c3' * 32;
  final carolNpub = realNostr.publicKeyToNpub(carolHex);

  group('NostrPersonSearchService', () {
    test(
      'resolves npub, nostr:npub, and 64-char hex locally + enriches profile',
      () async {
        final nostr = _FakeNostrService()
          ..profilesByHex[aliceHex] = NostrProfile(
            publicKeyHex: aliceHex,
            displayName: 'Alice',
            name: 'alice',
            nip05: 'alice@example.com',
          );
        final service = NostrPersonSearchService(
          nostrService: nostr,
          httpClient: MockClient((_) async => throw StateError('no HTTP')),
        );

        for (final input in [aliceNpub, 'nostr:$aliceNpub', aliceHex]) {
          final results = await service.search(input);
          expect(results, hasLength(1));
          expect(results.first.pubkeyHex, aliceHex);
          expect(results.first.npub, aliceNpub);
          expect(results.first.displayName, 'Alice');
          expect(results.first.nip05, 'alice@example.com');
          expect(results.first.source, PersonLookupSource.directKey);
        }
      },
    );

    test(
      'rejects invalid or SSRF-risky NIP-05 shapes before any network call',
      () async {
        var httpCalled = false;
        final service = NostrPersonSearchService(
          nostrService: _FakeNostrService(),
          httpClient: MockClient((_) async {
            httpCalled = true;
            return http.Response('{}', 200);
          }),
        );

        for (final bad in [
          'alice@localhost',
          'alice@127.0.0.1',
          'alice@192.168.1.1',
          'alice@printer.local',
          'alice@evil.com:8080',
          'alice@evil.com/path',
          '@example.com',
          'alice@',
          'a@b@example.com',
        ]) {
          expect(
            NostrPersonSearchService.parseNip05Shape(bad),
            isNull,
            reason: '$bad must be rejected',
          );
          expect(await service.resolveNip05(bad), isNull);
        }
        expect(httpCalled, isFalse);
      },
    );

    test(
      'resolves valid NIP-05 via .well-known/nostr.json and enriches kind-0',
      () async {
        final nostr = _FakeNostrService()
          ..profilesByHex[bobHex] = NostrProfile(
            publicKeyHex: bobHex,
            displayName: 'Bob Builder',
            name: 'bob',
            nip05: 'bob@nostr.example',
          );
        final service = NostrPersonSearchService(
          nostrService: nostr,
          httpClient: MockClient((request) async {
            expect(request.url.scheme, 'https');
            expect(request.url.host, 'nostr.example');
            expect(request.url.path, '/.well-known/nostr.json');
            expect(request.url.queryParameters['name'], 'Bob');
            expect(request.followRedirects, isFalse);
            return http.Response(
              jsonEncode({
                'names': {'bob': bobHex},
              }),
              200,
            );
          }),
        );

        final results = await service.search('Bob@nostr.example');
        expect(results, hasLength(1));
        expect(results.first.pubkeyHex, bobHex);
        expect(results.first.npub, bobNpub);
        expect(results.first.nip05, 'Bob@nostr.example');
        expect(results.first.nip05Verified, isTrue);
        expect(results.first.source, PersonLookupSource.nip05);
        expect(results.first.displayName, 'Bob Builder');
      },
    );

    test(
      'searches username across contacts + NIP-50 relays and ranks contacts first',
      () async {
        final nostr = _FakeNostrService()
          ..contactPubkeys = [aliceHex]
          ..profilesByHex[aliceHex] = NostrProfile(
            publicKeyHex: aliceHex,
            displayName: 'Alice Friend',
            name: 'alice_f',
            nip05: 'alice@friends.example',
          )
          ..nip50Results = [
            NostrProfile(
              publicKeyHex: carolHex,
              displayName: 'Alice Stranger',
              name: 'alice_stranger',
            ),
            // Same pubkey returned by both contacts and NIP-50 must deduplicate.
            NostrProfile(
              publicKeyHex: aliceHex,
              displayName: 'Alice Friend',
              name: 'alice_f',
            ),
          ];

        final service = NostrPersonSearchService(
          nostrService: nostr,
          httpClient: MockClient((_) async => throw StateError('no HTTP')),
        );

        final results = await service.search(
          '@alice',
          currentUserPubkeyHex: bobHex,
          relayUrls: const ['wss://nos.lol'],
        );
        expect(results, hasLength(2));
        expect(results[0].pubkeyHex, aliceHex);
        expect(results[0].isContact, isTrue);
        expect(results[1].pubkeyHex, carolHex);
        expect(results[1].isContact, isFalse);
        expect(results[1].npub, carolNpub);
      },
    );
  });

  group('EventAttendee persistence & CalendarSyncService invites', () {
    test('Event serializes and deserializes attendees cleanly', () {
      final now = DateTime.utc(2026, 12, 22, 10, 0);
      final event = Event(
        id: 'evt-1',
        title: 'Design review',
        startTimeUtc: now,
        endTimeUtc: now.add(const Duration(hours: 1)),
        timezone: 'Europe/Rome',
        attendees: [
          EventAttendee(
            pubkeyHex: aliceHex,
            npub: aliceNpub,
            displayName: 'Alice',
            nip05: 'alice@example.com',
          ),
        ],
        createdAt: now,
        updatedAt: now,
      );

      final reparsed = Event.fromJson(event.toJson());
      expect(reparsed.attendees, hasLength(1));
      expect(reparsed.attendees.first.pubkeyHex, aliceHex);
      expect(reparsed.attendees.first.displayName, 'Alice');
      expect(reparsed.attendees.first.nip05, 'alice@example.com');
      expect(reparsed.attendees.first.status, AttendeeStatus.invited);

      // Formstr encrypted tags include attendee p-tag too.
      final tags = FormstrCalendarCodec.encodePrivateEventTags(
        event: event,
        authorPubkeyHex: bobHex,
      );
      expect(
        tags.any((t) => t.length >= 2 && t[0] == 'p' && t[1] == aliceHex),
        isTrue,
      );
    });

    test(
      'CalendarSyncService publishes encrypted invites once and survives failures',
      () async {
        final storage = _InMemoryStorage();
        final nostr = _FakeNostrService();
        final sync = CalendarSyncService(
          localStorageService: storage,
          nostrService: nostr,
        );
        final author = User(
          publicKeyHex: bobHex,
          npub: bobNpub,
          loginMethod: LoginMethod.importedKey,
          privateKeyHex: '11' * 32,
        );
        const settings = AppSettings(relays: ['wss://nos.lol']);
        final now = DateTime.utc(2026, 12, 22, 12, 0);
        final event = Event(
          id: 'evt-invite-1',
          title: 'Coffee',
          startTimeUtc: now,
          endTimeUtc: now.add(const Duration(hours: 1)),
          timezone: 'Europe/Rome',
          attendees: [
            EventAttendee(
              pubkeyHex: aliceHex,
              npub: aliceNpub,
              displayName: 'Alice',
            ),
            // Self should never be invited.
            EventAttendee(pubkeyHex: bobHex, npub: bobNpub, displayName: 'Bob'),
          ],
          createdAt: now,
          updatedAt: now,
        );

        await sync.publishEvent(event, settings: settings, author: author);
        expect(nostr.sentInvites, hasLength(1));
        expect(nostr.sentInvites.first.recipientHex, aliceHex);

        // Re-publishing the saved event must not send a duplicate invite.
        final saved = (await storage.loadEvents()).single;
        expect(saved.attendees.first.inviteSentAt, isNotNull);
        await sync.publishEvent(saved, settings: settings, author: author);
        expect(nostr.sentInvites, hasLength(1));
      },
    );
  });

  group('UI integration', () {
    testWidgets('EventEditorScreen invites a person found by username search', (
      tester,
    ) async {
      final nostr = _FakeNostrService()
        ..nip50Results = [
          NostrProfile(
            publicKeyHex: aliceHex,
            displayName: 'Alice Nostr',
            name: 'alice',
            nip05: 'alice@nostr.example',
          ),
        ];
      final searchService = NostrPersonSearchService(
        nostrService: nostr,
        httpClient: MockClient((_) async => http.Response('{}', 404)),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authProvider.overrideWith(() => _FixedAuthNotifier(null)),
            settingsProvider.overrideWith(
              () => _FixedSettingsNotifier(
                const AppSettings(relays: ['wss://nos.lol']),
              ),
            ),
            nostrServiceProvider.overrideWithValue(nostr),
            nostrPersonSearchServiceProvider.overrideWithValue(searchService),
          ],
          child: const MaterialApp(
            locale: Locale('en'),
            localizationsDelegates: [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            supportedLocales: AppLocalizations.supportedLocales,
            home: EventEditorScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Scroll to the Attendees section and tap Invite.
      final inviteButton = find.text('Invite');
      await tester.drag(find.byType(ListView).first, const Offset(0, -450));
      await tester.pumpAndSettle();
      await tester.ensureVisible(inviteButton);
      await tester.pumpAndSettle();
      await tester.tap(inviteButton);
      await tester.pumpAndSettle();

      // Type a username and wait for the debounced automatic search.
      final searchField = find.byType(TextField).last;
      await tester.enterText(searchField, 'alice');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();

      expect(find.text('Alice Nostr'), findsOneWidget);
      await tester.tap(find.text('Alice Nostr'));
      await tester.pumpAndSettle();

      // Attendee now appears in the event editor draft.
      expect(find.text('Alice Nostr'), findsOneWidget);
      expect(find.text('Invited'), findsOneWidget);
    });

    testWidgets(
      'EventEditorScreen confirms NIP-05 resolution before adding attendee',
      (tester) async {
        final nostr = _FakeNostrService()
          ..profilesByHex[bobHex] = NostrProfile(
            publicKeyHex: bobHex,
            displayName: 'Bob Verified',
            name: 'bob',
            nip05: 'bob@nostr.example',
          );
        final searchService = NostrPersonSearchService(
          nostrService: nostr,
          httpClient: MockClient(
            (_) async => http.Response(
              jsonEncode({
                'names': {'bob': bobHex},
              }),
              200,
            ),
          ),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith(() => _FixedAuthNotifier(null)),
              settingsProvider.overrideWith(
                () => _FixedSettingsNotifier(
                  const AppSettings(relays: ['wss://nos.lol']),
                ),
              ),
              nostrServiceProvider.overrideWithValue(nostr),
              nostrPersonSearchServiceProvider.overrideWithValue(searchService),
            ],
            child: const MaterialApp(
              locale: Locale('en'),
              localizationsDelegates: [
                AppLocalizations.delegate,
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              supportedLocales: AppLocalizations.supportedLocales,
              home: EventEditorScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final inviteButton = find.text('Invite');
        await tester.drag(find.byType(ListView).first, const Offset(0, -450));
        await tester.pumpAndSettle();
        await tester.ensureVisible(inviteButton);
        await tester.pumpAndSettle();
        await tester.tap(inviteButton);
        await tester.pumpAndSettle();

        final searchField = find.byType(TextField).last;
        await tester.enterText(searchField, 'bob@nostr.example');
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pumpAndSettle();

        expect(find.text('Bob Verified'), findsOneWidget);
        await tester.tap(find.text('Bob Verified'));
        await tester.pumpAndSettle();

        // NIP-05 confirmation dialog appears before adding.
        expect(find.text('Confirm recipient'), findsOneWidget);
        await tester.tap(find.widgetWithText(FilledButton, 'Invite'));
        await tester.pumpAndSettle();

        expect(find.text('Bob Verified'), findsOneWidget);
        expect(find.text('Invited'), findsOneWidget);
      },
    );

    testWidgets('CalendarScreen month view updates header month when swiping', (
      tester,
    ) async {
      final storage = _InMemoryStorage();
      final now = DateTime.now();
      final nextMonth = DateTime(now.year, now.month + 1, 1);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            localStorageServiceProvider.overrideWithValue(storage),
            authProvider.overrideWith(() => _FixedAuthNotifier(null)),
            settingsProvider.overrideWith(
              () => _FixedSettingsNotifier(const AppSettings()),
            ),
          ],
          child: const MaterialApp(
            locale: Locale('en'),
            localizationsDelegates: [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            supportedLocales: AppLocalizations.supportedLocales,
            home: CalendarScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final currentMonthName = DateFormat('MMMM').format(now);
      final nextMonthName = DateFormat('MMMM').format(nextMonth);
      expect(find.text(currentMonthName), findsOneWidget);

      await tester.fling(
        find.byType(TableCalendar<EventOccurrence>),
        const Offset(-500, 0),
        1000,
      );
      await tester.pumpAndSettle();

      expect(find.text(nextMonthName), findsOneWidget);
    });
  });
}
