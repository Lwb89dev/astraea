import 'dart:developer' as developer;

import 'package:uuid/uuid.dart';

import '../models/app_settings.dart';
import '../models/event_attendee.dart';
import '../models/event_model.dart';
import '../models/user_model.dart';
import '../utils/constants.dart';
import '../utils/event_timestamp.dart';
import '../utils/formstr_calendar_codec.dart';
import 'local_storage_service.dart';
import 'nostr_service.dart';

/// Encrypted, offline-first sync of calendar events to Nostr relays
/// (including the optional personal/home relay as an extra backup target).
///
/// Orchestrates the local store and [NostrService]; the actual NIP-44
/// encryption + signing (local key, Amber, or NIP-46 bunker) live in
/// [NostrService], so this layer is identity-agnostic — it just passes the
/// signed-in [User] through.
///
/// Two interoperable encrypted layers:
///  1. **Native Echoes Calendar (`kind: 30078`, `d: epochs:<id>`)**:
///     Authoritative Echoes format (preserves reminders, IANA timezone,
///     resolved places, tombstones, and Echoes Tasks mirroring).
///  2. **Formstr Calendar (`calendar.formstr.app`) compatibility**:
///     End-to-end encrypted private calendar lists (`kind: 32123`) and
///     per-event-key encrypted private calendar events (`kind: 32678`), plus
///     read-only pull of standard NIP-52 public events (`31922`/`31923`).
class CalendarSyncService {
  CalendarSyncService({
    required LocalStorageService localStorageService,
    required NostrService nostrService,
    Uuid? uuid,
  }) : _localStorage = localStorageService,
       _nostr = nostrService,
       _uuid = uuid ?? const Uuid();

  final LocalStorageService _localStorage;
  final NostrService _nostr;
  final Uuid _uuid;

  /// Per-account cache of the user's Formstr `kind: 32123` calendar lists so
  /// single-event publish/delete calls do not lose existing calendars or refs.
  final Map<String, List<FormstrCalendarList>> _formstrCalendarsByPubkey = {};

  /// Encrypts and publishes a single event, then persists it as synced.
  Future<void> publishEvent(
    Event event, {
    required AppSettings settings,
    required User author,
  }) async {
    developer.log(
      'CalendarSyncService.publishEvent called: ${event.id}',
      name: 'CalendarSyncService',
    );
    final relays = settings.allSyncRelays;
    final eventId = await _nostr.publishEvent(
      author: author,
      event: event,
      relayUrls: relays,
    );
    var saved = event.copyWith(
      synced: true,
      nostrEventId: eventId,
      syncOwnerPubkey: author.publicKeyHex,
    );

    // Best-effort encrypted mirror to Formstr Calendar (kind 32678 + 32123).
    // Never fails native kind-30078 sync if relays reject Formstr kinds.
    try {
      final calendars = await _ensureFormstrCalendars(
        author: author,
        relayUrls: relays,
      );
      final mirrored = await _mirrorSingleEventToFormstr(
        event: saved,
        author: author,
        relayUrls: relays,
        calendars: calendars,
      );
      if (mirrored != null) {
        saved = mirrored.event;
        final updatedCalendars = await _applyFormstrListUpdates(
          author: author,
          relayUrls: relays,
          calendars: calendars,
          upsertsByCalendarId: {
            mirrored.calendarId: [mirrored.ref],
          },
          removedCoordinates: const {},
        );
        _formstrCalendarsByPubkey[author.publicKeyHex] = updatedCalendars;
      }
    } catch (e) {
      developer.log(
        'Formstr mirror publish skipped for ${event.id}: $e',
        name: 'CalendarSyncService',
      );
    }

    // Best-effort encrypted ADR-007 invites for newly added attendees.
    saved = await _sendPendingInvites(
      event: saved,
      author: author,
      relayUrls: relays,
    );

    await _localStorage.saveEvent(saved);
  }

  /// Propagates a deletion. [event] must already be the local tombstone
  /// (`deleted: true`).
  ///
  /// Publishes the Echoes encrypted tombstone + NIP-09 deletion on the
  /// previous concrete kind-30078 id, and best-effort removes the event from
  /// Formstr's kind-32123 calendar list + sends a NIP-09 deletion for the
  /// kind-32678 mirror.
  Future<void> deleteEvent(
    Event event, {
    required AppSettings settings,
    required User author,
  }) async {
    developer.log(
      'CalendarSyncService.deleteEvent called: ${event.id}',
      name: 'CalendarSyncService',
    );
    final relays = settings.allSyncRelays;
    final previousEventId = event.nostrEventId;
    final eventId = await _nostr.publishEvent(
      author: author,
      event: event,
      relayUrls: relays,
    );
    if (previousEventId != null) {
      await _nostr.publishDeletion(
        author: author,
        nostrEventId: previousEventId,
        relayUrls: relays,
      );
    }

    // Best-effort Formstr deletion: remove "a" ref from kind 32123 + kind 5.
    try {
      final calendars = await _ensureFormstrCalendars(
        author: author,
        relayUrls: relays,
      );
      final coordsToRemove = _formstrCoordinatesFor(author, event.id);
      if (calendars.isNotEmpty) {
        final updatedCalendars = await _applyFormstrListUpdates(
          author: author,
          relayUrls: relays,
          calendars: calendars,
          upsertsByCalendarId: const {},
          removedCoordinates: coordsToRemove,
        );
        _formstrCalendarsByPubkey[author.publicKeyHex] = updatedCalendars;
      }
      if (event.formstrViewKey != null || event.formstrEventId != null) {
        await _nostr.publishFormstrDeletion(
          author: author,
          eventDTag: event.id,
          formstrEventId: event.formstrEventId,
          relayUrls: relays,
        );
      }
    } catch (e) {
      developer.log(
        'Formstr mirror deletion skipped for ${event.id}: $e',
        name: 'CalendarSyncService',
      );
    }

    await _localStorage.saveEvent(
      event.copyWith(
        synced: true,
        nostrEventId: eventId,
        syncOwnerPubkey: author.publicKeyHex,
      ),
    );
  }

  /// Full bidirectional sync cycle:
  /// 1. Pull native `kind: 30078` + Formstr `kind: 32123` / `32678` / NIP-52
  ///    `31922` / `31923` + NIP-09 `kind: 5` deletions.
  /// 2. Merge last-write-wins by `updatedAt` (preserving Echoes-rich fields on
  ///    ties or when overlaying Formstr edits).
  /// 3. Propagate Formstr-side deletions into local tombstones.
  /// 4. Push unsynced local events/tombstones (native + Formstr mirror) and
  ///    backfill any existing synced Echoes events missing from Formstr's
  ///    `kind: 32123` calendar list — batching the `kind: 32123` update into
  ///    one publish per modified calendar.
  Future<int> runSyncCycle({
    required AppSettings settings,
    required User author,
  }) async {
    developer.log(
      'CalendarSyncService.runSyncCycle called',
      name: 'CalendarSyncService',
    );
    final relays = settings.allSyncRelays;

    final snapshot = await _nostr.fetchSyncSnapshot(
      author: author,
      relayUrls: relays,
      defaultTimezone: settings.timezone ?? 'UTC',
    );

    final formstrCalendars = List<FormstrCalendarList>.from(
      snapshot.formstrCalendars,
    );
    _formstrCalendarsByPubkey[author.publicKeyHex] =
        List<FormstrCalendarList>.from(snapshot.formstrCalendars);

    final existingById = {
      for (final e in await _localStorage.loadEvents()) e.id: e,
    };

    // Index incoming native Echoes events and Formstr/NIP-52 events.
    final echoesById = <String, Event>{};
    for (final e in snapshot.echoesEvents) {
      final prev = echoesById[e.id];
      if (prev == null || e.updatedAt.isAfter(prev.updatedAt)) {
        echoesById[e.id] = e;
      }
    }
    final formstrById = <String, Event>{};
    for (final e in snapshot.formstrEvents) {
      final prev = formstrById[e.id];
      if (prev == null || e.updatedAt.isAfter(prev.updatedAt)) {
        formstrById[e.id] = e;
      }
    }

    // Active coordinates currently listed in the user's Formstr calendars.
    final activeFormstrCoords = <String>{
      for (final cal in formstrCalendars)
        for (final ref in cal.eventRefs) ref.coordinate,
    };
    DateTime? newestFormstrListTime;
    for (final cal in formstrCalendars) {
      if (newestFormstrListTime == null ||
          cal.createdAt.isAfter(newestFormstrListTime)) {
        newestFormstrListTime = cal.createdAt;
      }
    }

    var changed = 0;

    // 1. Merge incoming events from both protocols.
    final allIncomingIds = {...echoesById.keys, ...formstrById.keys};
    for (final id in allIncomingIds) {
      final echoes = echoesById[id];
      final formstr = formstrById[id];
      final existing = existingById[id];

      final mergedIncoming = _combineProtocolVersions(
        echoes: echoes,
        formstr: formstr,
        existing: existing,
      );

      if (await mergeIncoming(mergedIncoming, existingById: existingById)) {
        existingById[id] = mergedIncoming;
        changed++;
      }
    }

    // 2. Detect deletions made in Formstr Calendar:
    //    Only applies to events previously mirrored with Formstr (non-null
    //    formstrViewKey, owned by this account, currently synced & alive).
    for (final local in existingById.values.toList()) {
      if (local.deleted || !local.synced) continue;
      if (local.syncOwnerPubkey != author.publicKeyHex) continue;
      if (local.formstrViewKey == null) continue;

      final privateCoord =
          '${AppConstants.formstrPrivateEventKind}:${author.publicKeyHex}:${local.id}';
      final nip09CoordTime = snapshot.deletedCoordinates[privateCoord];
      final nip09IdTime = local.formstrEventId == null
          ? null
          : snapshot.deletedEventIds[local.formstrEventId!];

      DateTime? deletedAt;
      if (nip09CoordTime != null &&
          _isStrictlyNewerSecond(nip09CoordTime, local.updatedAt)) {
        deletedAt = nip09CoordTime;
      }
      if (nip09IdTime != null &&
          _isStrictlyNewerSecond(nip09IdTime, local.updatedAt)) {
        if (deletedAt == null || nip09IdTime.isAfter(deletedAt)) {
          deletedAt = nip09IdTime;
        }
      }
      if (deletedAt == null &&
          formstrCalendars.isNotEmpty &&
          newestFormstrListTime != null &&
          !activeFormstrCoords.contains(privateCoord) &&
          _isStrictlyNewerSecond(newestFormstrListTime, local.updatedAt)) {
        deletedAt = newestFormstrListTime;
      }

      if (deletedAt != null) {
        final tombstone = local.copyWith(
          deleted: true,
          synced: false,
          updatedAt: nextEventTimestamp(
            deletedAt.isAfter(local.updatedAt) ? deletedAt : local.updatedAt,
          ),
        );
        await _localStorage.saveEvent(tombstone);
        existingById[local.id] = tombstone;
        changed++;
      }
    }

    // 3. Push unsynced local events/tombstones and batch Formstr mirror writes.
    var pushFailures = 0;
    Object? lastPushError;

    final pendingFormstrUpserts = <String, List<FormstrEventRef>>{};
    final pendingFormstrRemovals = <String>{};
    final pushedToFormstrIds = <String>{};

    for (final local in existingById.values.toList()) {
      final owner = local.syncOwnerPubkey;
      if (owner != null && owner != author.publicKeyHex) {
        if (!local.synced) {
          developer.log(
            'Skipped event ${local.id}: it belongs to a different sync account',
            name: 'CalendarSyncService',
          );
        }
        continue;
      }

      if (!local.synced) {
        try {
          if (local.deleted) {
            final previousEventId = local.nostrEventId;
            final eventId = await _nostr.publishEvent(
              author: author,
              event: local,
              relayUrls: relays,
            );
            if (previousEventId != null) {
              await _nostr.publishDeletion(
                author: author,
                nostrEventId: previousEventId,
                relayUrls: relays,
              );
            }
            pendingFormstrRemovals.addAll(
              _formstrCoordinatesFor(author, local.id),
            );
            if (local.formstrViewKey != null || local.formstrEventId != null) {
              try {
                await _nostr.publishFormstrDeletion(
                  author: author,
                  eventDTag: local.id,
                  formstrEventId: local.formstrEventId,
                  relayUrls: relays,
                );
              } catch (e) {
                developer.log(
                  'Formstr deletion skipped for ${local.id}: $e',
                  name: 'CalendarSyncService',
                );
              }
            }
            final saved = local.copyWith(
              synced: true,
              nostrEventId: eventId,
              syncOwnerPubkey: author.publicKeyHex,
            );
            await _localStorage.saveEvent(saved);
            existingById[local.id] = saved;
          } else {
            final eventId = await _nostr.publishEvent(
              author: author,
              event: local,
              relayUrls: relays,
            );
            var saved = local.copyWith(
              synced: true,
              nostrEventId: eventId,
              syncOwnerPubkey: author.publicKeyHex,
            );
            try {
              final mirrored = await _mirrorSingleEventToFormstr(
                event: saved,
                author: author,
                relayUrls: relays,
                calendars: formstrCalendars,
              );
              if (mirrored != null) {
                saved = mirrored.event;
                pendingFormstrUpserts
                    .putIfAbsent(mirrored.calendarId, () => [])
                    .add(mirrored.ref);
                pushedToFormstrIds.add(saved.id);
              }
            } catch (e) {
              developer.log(
                'Formstr mirror publish skipped for ${local.id}: $e',
                name: 'CalendarSyncService',
              );
            }
            saved = await _sendPendingInvites(
              event: saved,
              author: author,
              relayUrls: relays,
            );
            await _localStorage.saveEvent(saved);
            existingById[local.id] = saved;
          }
        } catch (e) {
          pushFailures++;
          lastPushError = e;
          developer.log(
            'Failed to push event ${local.id}: $e',
            name: 'CalendarSyncService',
          );
        }
      }
    }

    // 4. Backfill already-synced local Echoes events that do not exist yet in
    //    Formstr Calendar so calendar.formstr.app immediately shows the user's
    //    existing schedule.
    for (final local in existingById.values.toList()) {
      if (local.deleted || !local.synced) continue;
      if (pushedToFormstrIds.contains(local.id)) continue;
      final owner = local.syncOwnerPubkey;
      if (owner != null && owner != author.publicKeyHex) continue;

      final coords = _formstrCoordinatesFor(author, local.id);
      final alreadyListed = coords.any(activeFormstrCoords.contains);
      if (alreadyListed) continue;

      try {
        final mirrored = await _mirrorSingleEventToFormstr(
          event: local,
          author: author,
          relayUrls: relays,
          calendars: formstrCalendars,
        );
        if (mirrored != null) {
          await _localStorage.saveEvent(mirrored.event);
          existingById[local.id] = mirrored.event;
          pendingFormstrUpserts
              .putIfAbsent(mirrored.calendarId, () => [])
              .add(mirrored.ref);
        }
      } catch (e) {
        developer.log(
          'Formstr backfill skipped for ${local.id}: $e',
          name: 'CalendarSyncService',
        );
      }
    }

    // 4b. Retry any pending attendee invites on already-synced local events
    //     (e.g. if an invite failed earlier while offline).
    for (final local in existingById.values.toList()) {
      if (local.deleted || !local.synced) continue;
      final owner = local.syncOwnerPubkey;
      if (owner != null && owner != author.publicKeyHex) continue;
      final hasUnsent = local.attendees.any(
        (a) => a.inviteSentAt == null && a.pubkeyHex != author.publicKeyHex,
      );
      if (!hasUnsent) continue;
      final updated = await _sendPendingInvites(
        event: local,
        author: author,
        relayUrls: relays,
      );
      if (!identical(updated, local)) {
        await _localStorage.saveEvent(updated);
        existingById[local.id] = updated;
      }
    }

    // 5. Commit all batched Formstr kind-32123 calendar list updates once.
    if (pendingFormstrUpserts.isNotEmpty || pendingFormstrRemovals.isNotEmpty) {
      try {
        final updatedCalendars = await _applyFormstrListUpdates(
          author: author,
          relayUrls: relays,
          calendars: formstrCalendars,
          upsertsByCalendarId: pendingFormstrUpserts,
          removedCoordinates: pendingFormstrRemovals,
        );
        _formstrCalendarsByPubkey[author.publicKeyHex] = updatedCalendars;
      } catch (e) {
        developer.log(
          'Formstr calendar list batch update skipped: $e',
          name: 'CalendarSyncService',
        );
      }
    }

    if (pushFailures > 0) {
      throw StateError(
        'Could not publish $pushFailures event(s). Last error: $lastPushError',
      );
    }
    return changed;
  }

  /// Merges one decrypted incoming event into local storage using
  /// last-write-wins on [Event.updatedAt]. Returns whether local changed.
  Future<bool> mergeIncoming(
    Event incoming, {
    required Map<String, Event> existingById,
  }) async {
    final existing = existingById[incoming.id];
    if (existing == null || incoming.updatedAt.isAfter(existing.updatedAt)) {
      await _localStorage.saveEvent(incoming);
      return true;
    }
    // Preserve newly discovered Formstr metadata even on equal timestamps.
    final needsFormstrMeta =
        (existing.formstrViewKey == null && incoming.formstrViewKey != null) ||
        (existing.formstrEventId == null && incoming.formstrEventId != null) ||
        (existing.formstrCalendarId == null &&
            incoming.formstrCalendarId != null);
    if (needsFormstrMeta) {
      final enriched = existing.copyWith(
        formstrViewKey: incoming.formstrViewKey,
        formstrEventId: incoming.formstrEventId,
        formstrCalendarId: incoming.formstrCalendarId,
      );
      await _localStorage.saveEvent(enriched);
      existingById[incoming.id] = enriched;
    }
    return false;
  }

  // -------------------------------------------------------------------
  // Formstr helpers
  // -------------------------------------------------------------------

  Event _combineProtocolVersions({
    required Event? echoes,
    required Event? formstr,
    required Event? existing,
  }) {
    if (echoes != null && formstr == null) return echoes;
    if (echoes == null && formstr != null) {
      if (existing != null &&
          !existing.deleted &&
          _isStrictlyNewerSecond(formstr.updatedAt, existing.updatedAt)) {
        return _overlayFormstrOntoBase(base: existing, formstr: formstr);
      }
      return formstr;
    }
    // Both protocols returned an event with the same id.
    final e = echoes!;
    final f = formstr!;
    if (!e.deleted && _isStrictlyNewerSecond(f.updatedAt, e.updatedAt)) {
      return _overlayFormstrOntoBase(base: e, formstr: f);
    }
    return e.copyWith(
      formstrViewKey: e.formstrViewKey ?? f.formstrViewKey,
      formstrEventId: e.formstrEventId ?? f.formstrEventId,
      formstrCalendarId: e.formstrCalendarId ?? f.formstrCalendarId,
    );
  }

  /// Applies edits made in Formstr Calendar onto an existing Echoes event so
  /// Echoes-only metadata (reminders, IANA timezone, color, native event id)
  /// is preserved while adopting Formstr's updated schedule & details.
  Event _overlayFormstrOntoBase({required Event base, required Event formstr}) {
    final locationChanged = (formstr.location ?? '') != (base.location ?? '');
    return base.copyWith(
      title: formstr.title,
      description: formstr.description,
      startTimeUtc: formstr.startTimeUtc,
      endTimeUtc: formstr.endTimeUtc,
      isAllDay: formstr.isAllDay,
      recurrence: formstr.recurrence,
      recurrenceEnd: formstr.recurrenceEnd,
      clearRecurrenceEnd: formstr.recurrenceEnd == null,
      location: formstr.location,
      clearLocation: formstr.location == null,
      clearPlace: locationChanged,
      synced: true,
      deleted: false,
      formstrViewKey: formstr.formstrViewKey ?? base.formstrViewKey,
      formstrEventId: formstr.formstrEventId ?? base.formstrEventId,
      formstrCalendarId: formstr.formstrCalendarId ?? base.formstrCalendarId,
      updatedAt: formstr.updatedAt,
    );
  }

  Future<List<FormstrCalendarList>> _ensureFormstrCalendars({
    required User author,
    required List<String> relayUrls,
  }) async {
    final cached = _formstrCalendarsByPubkey[author.publicKeyHex];
    if (cached != null) return List<FormstrCalendarList>.from(cached);
    final fetched = await _nostr.fetchFormstrCalendarLists(
      author: author,
      relayUrls: relayUrls,
    );
    _formstrCalendarsByPubkey[author.publicKeyHex] = fetched;
    return List<FormstrCalendarList>.from(fetched);
  }

  String _pickTargetCalendarId(
    Event event,
    List<FormstrCalendarList> calendars,
  ) {
    final preferred = event.formstrCalendarId;
    if (preferred != null &&
        preferred.isNotEmpty &&
        calendars.any((c) => c.id == preferred)) {
      return preferred;
    }
    if (calendars.isEmpty) {
      calendars.add(
        FormstrCalendarList(
          id: _uuid.v4(),
          title: FormstrCalendarList.defaultTitle,
          color: FormstrCalendarList.defaultColor,
          eventRefs: const [],
          createdAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        ),
      );
    }
    return calendars.first.id;
  }

  Future<({Event event, FormstrEventRef ref, String calendarId})?>
  _mirrorSingleEventToFormstr({
    required Event event,
    required User author,
    required List<String> relayUrls,
    required List<FormstrCalendarList> calendars,
  }) async {
    if (relayUrls.isEmpty) return null;
    final viewKey =
        event.formstrViewKey ??
        _findExistingViewKey(calendars, author.publicKeyHex, event.id) ??
        FormstrCalendarCodec.generateViewKeyNsec();

    final result = await _nostr.publishFormstrPrivateEvent(
      author: author,
      event: event,
      viewKeyNsec: viewKey,
      relayUrls: relayUrls,
    );
    final calendarId = _pickTargetCalendarId(event, calendars);
    final ref = FormstrEventRef(
      kind: AppConstants.formstrPrivateEventKind,
      authorPubkey: author.publicKeyHex,
      eventDTag: event.id,
      relayUrl: result.relayHint,
      viewKey: viewKey,
    );
    final updatedEvent = event.copyWith(
      formstrViewKey: viewKey,
      formstrEventId: result.eventId,
      formstrCalendarId: calendarId,
    );
    return (event: updatedEvent, ref: ref, calendarId: calendarId);
  }

  String? _findExistingViewKey(
    List<FormstrCalendarList> calendars,
    String authorPubkey,
    String eventId,
  ) {
    final coord =
        '${AppConstants.formstrPrivateEventKind}:$authorPubkey:$eventId';
    for (final cal in calendars) {
      for (final ref in cal.eventRefs) {
        if (ref.coordinate == coord && ref.viewKey.isNotEmpty) {
          return ref.viewKey;
        }
      }
    }
    return null;
  }

  Future<List<FormstrCalendarList>> _applyFormstrListUpdates({
    required User author,
    required List<String> relayUrls,
    required List<FormstrCalendarList> calendars,
    required Map<String, List<FormstrEventRef>> upsertsByCalendarId,
    required Set<String> removedCoordinates,
  }) async {
    final byId = <String, FormstrCalendarList>{
      for (final cal in calendars) cal.id: cal,
    };
    final dirtyIds = <String>{};

    // Apply removals across all calendars.
    if (removedCoordinates.isNotEmpty) {
      for (final cal in calendars) {
        final filtered = cal.withoutCoordinates(removedCoordinates);
        if (filtered.eventRefs.length != cal.eventRefs.length) {
          byId[cal.id] = filtered;
          dirtyIds.add(cal.id);
        }
      }
    }

    // Apply upserts (creating the default "My Calendar" if user had none).
    for (final entry in upsertsByCalendarId.entries) {
      final calId = entry.key;
      final refs = entry.value;
      if (refs.isEmpty) continue;
      final existing =
          byId[calId] ??
          FormstrCalendarList(
            id: calId,
            title: FormstrCalendarList.defaultTitle,
            color: FormstrCalendarList.defaultColor,
            eventRefs: const [],
            createdAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
          );
      final updated = existing.withUpsertedRefs(refs);
      byId[calId] = updated;
      dirtyIds.add(calId);
    }

    for (final calId in dirtyIds) {
      final published = await _nostr.publishFormstrCalendarList(
        author: author,
        calendarList: byId[calId]!,
        relayUrls: relayUrls,
      );
      byId[calId] = published;
    }

    return byId.values.toList();
  }

  Set<String> _formstrCoordinatesFor(User author, String eventId) => {
    '${AppConstants.formstrPrivateEventKind}:${author.publicKeyHex}:$eventId',
    '${AppConstants.nip52TimeEventKind}:${author.publicKeyHex}:$eventId',
    '${AppConstants.nip52DateEventKind}:${author.publicKeyHex}:$eventId',
  };

  bool _isStrictlyNewerSecond(DateTime a, DateTime b) =>
      a.toUtc().millisecondsSinceEpoch ~/ 1000 >
      b.toUtc().millisecondsSinceEpoch ~/ 1000;

  /// Best-effort publishes ADR-007 encrypted event invites for attendees whose
  /// invite has not yet been delivered (`inviteSentAt == null`). Never throws
  /// so an invite error cannot block calendar event sync.
  Future<Event> _sendPendingInvites({
    required Event event,
    required User author,
    required List<String> relayUrls,
  }) async {
    if (event.attendees.isEmpty || relayUrls.isEmpty) return event;
    var anySent = false;
    final updated = <EventAttendee>[];
    for (final attendee in event.attendees) {
      if (attendee.inviteSentAt != null ||
          attendee.pubkeyHex == author.publicKeyHex) {
        updated.add(attendee);
        continue;
      }
      try {
        await _nostr.publishEventInvite(
          author: author,
          event: event,
          recipientPubkeyHex: attendee.pubkeyHex,
          relayUrls: relayUrls,
        );
        updated.add(attendee.copyWith(inviteSentAt: DateTime.now().toUtc()));
        anySent = true;
      } catch (e) {
        developer.log(
          'Event invite skipped for ${event.id}: $e',
          name: 'CalendarSyncService',
        );
        updated.add(attendee);
      }
    }
    return anySent ? event.copyWith(attendees: updated) : event;
  }
}
