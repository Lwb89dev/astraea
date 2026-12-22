import 'dart:convert';

import 'package:dart_nostr/dart_nostr.dart';

import '../models/event_model.dart';
import 'constants.dart';
import 'crypto.dart';

/// One `"a"` reference entry inside a Formstr Calendar `kind: 32123` private
/// calendar list.
///
/// Wire format (inside the NIP-44 encrypted tag array):
/// `["a", "<kind>:<authorPubkey>:<eventDTag>", "<relayUrl>", "<viewKeyNsec>"]`
class FormstrEventRef {
  const FormstrEventRef({
    required this.kind,
    required this.authorPubkey,
    required this.eventDTag,
    this.relayUrl = '',
    this.viewKey = '',
  });

  final int kind;
  final String authorPubkey;
  final String eventDTag;
  final String relayUrl;
  final String viewKey;

  String get coordinate => '$kind:$authorPubkey:$eventDTag';

  List<String> toTag() => ['a', coordinate, relayUrl, viewKey];

  static FormstrEventRef? tryParseTag(List<dynamic> rawTag) {
    if (rawTag.length < 2 || rawTag[0]?.toString() != 'a') return null;
    final coordinate = rawTag[1]?.toString() ?? '';
    final firstColon = coordinate.indexOf(':');
    if (firstColon <= 0) return null;
    final secondColon = coordinate.indexOf(':', firstColon + 1);
    if (secondColon <= firstColon + 1 || secondColon >= coordinate.length - 1) {
      return null;
    }
    final kind = int.tryParse(coordinate.substring(0, firstColon));
    final authorPubkey = coordinate
        .substring(firstColon + 1, secondColon)
        .toLowerCase();
    final eventDTag = coordinate.substring(secondColon + 1);
    if (kind == null || authorPubkey.isEmpty || eventDTag.isEmpty) return null;

    final relayUrl = rawTag.length >= 3 ? (rawTag[2]?.toString() ?? '') : '';
    final viewKey = rawTag.length >= 4 ? (rawTag[3]?.toString() ?? '') : '';
    return FormstrEventRef(
      kind: kind,
      authorPubkey: authorPubkey,
      eventDTag: eventDTag,
      relayUrl: relayUrl,
      viewKey: viewKey,
    );
  }
}

/// Decrypted Formstr Calendar `kind: 32123` private calendar list.
///
/// Preserves any unrecognized tags from Formstr (e.g. `notifications`) so
/// Echoes Calendar never clobbers Formstr-specific metadata when republishing.
class FormstrCalendarList {
  const FormstrCalendarList({
    required this.id,
    required this.title,
    this.description = '',
    this.color = defaultColor,
    required this.eventRefs,
    this.extraTags = const [],
    this.eventId,
    required this.createdAt,
  });

  static const String defaultTitle = 'My Calendar';
  static const String defaultColor = '#4285f4';

  final String id;
  final String title;
  final String description;
  final String color;
  final List<FormstrEventRef> eventRefs;
  final List<List<String>> extraTags;
  final String? eventId;
  final DateTime createdAt;

  /// Encodes the inner tag array expected inside `kind: 32123`'s NIP-44
  /// self-encrypted `content`.
  List<List<String>> toContentTags() => [
    ['title', title],
    ['content', description],
    ['color', color],
    ...extraTags,
    for (final ref in eventRefs) ref.toTag(),
  ];

  FormstrCalendarList withUpsertedRefs(Iterable<FormstrEventRef> refs) {
    final byCoordinate = <String, FormstrEventRef>{
      for (final ref in refs) ref.coordinate: ref,
    };
    final updated = <FormstrEventRef>[];
    final seen = <String>{};
    for (final existing in eventRefs) {
      final replacement = byCoordinate[existing.coordinate];
      if (replacement != null) {
        updated.add(replacement);
        seen.add(existing.coordinate);
      } else {
        updated.add(existing);
        seen.add(existing.coordinate);
      }
    }
    for (final ref in refs) {
      if (seen.add(ref.coordinate)) {
        updated.add(ref);
      }
    }
    return FormstrCalendarList(
      id: id,
      title: title,
      description: description,
      color: color,
      eventRefs: updated,
      extraTags: extraTags,
      eventId: eventId,
      createdAt: createdAt,
    );
  }

  FormstrCalendarList withoutCoordinates(Set<String> coordinates) {
    return FormstrCalendarList(
      id: id,
      title: title,
      description: description,
      color: color,
      eventRefs: eventRefs
          .where((ref) => !coordinates.contains(ref.coordinate))
          .toList(),
      extraTags: extraTags,
      eventId: eventId,
      createdAt: createdAt,
    );
  }

  /// Parses the decrypted JSON string of a `kind: 32123` event.
  static FormstrCalendarList? tryParseDecrypted({
    required String id,
    required String decryptedJson,
    required DateTime createdAt,
    String? eventId,
  }) {
    if (id.isEmpty) return null;
    final dynamic decoded;
    try {
      decoded = jsonDecode(decryptedJson);
    } catch (_) {
      return null;
    }
    if (decoded is! List) return null;

    var title = defaultTitle;
    var description = '';
    var color = defaultColor;
    final refs = <FormstrEventRef>[];
    final extra = <List<String>>[];

    for (final raw in decoded) {
      if (raw is! List || raw.isEmpty) continue;
      final key = raw[0]?.toString() ?? '';
      switch (key) {
        case 'title':
          if (raw.length >= 2 && raw[1] != null) {
            title = raw[1].toString();
          }
          break;
        case 'content':
          if (raw.length >= 2 && raw[1] != null) {
            description = raw[1].toString();
          }
          break;
        case 'color':
          if (raw.length >= 2 &&
              raw[1] != null &&
              raw[1].toString().isNotEmpty) {
            color = raw[1].toString();
          }
          break;
        case 'a':
          final ref = FormstrEventRef.tryParseTag(raw);
          if (ref != null) refs.add(ref);
          break;
        default:
          extra.add(raw.map((e) => e?.toString() ?? '').toList());
          break;
      }
    }

    return FormstrCalendarList(
      id: id,
      title: title,
      description: description,
      color: color,
      eventRefs: refs,
      extraTags: extra,
      eventId: eventId,
      createdAt: createdAt,
    );
  }
}

/// Wire codec for interoperability with **Calendar by Formstr**
/// (`https://calendar.formstr.app`, `formstr-hq/nostr-calendar`) and standard
/// **NIP-52** public calendar events (`kind: 31922` / `31923`).
///
/// Privacy invariant:
/// - Private calendar events (`kind: 32678`) are NIP-44 self-encrypted with
///   their own per-event `viewKey` before publication. Only `["d", <id>]`
///   appears in cleartext outer tags.
/// - Calendar lists (`kind: 32123`) are NIP-44 self-encrypted to the user's
///   own account key.
/// - Public NIP-52 events (`kind: 31922` / `31923`) are decoded on pull only;
///   Echoes Calendar never publishes private events as plaintext NIP-52.
class FormstrCalendarCodec {
  FormstrCalendarCodec._();

  static final Nostr _nostr = Nostr.instance;

  /// Generates a fresh random `nsec1...` view key for a Formstr `kind: 32678`
  /// private calendar event.
  static String generateViewKeyNsec() {
    final pair = _nostr.services.keys.generateKeyPair();
    return _nostr.services.bech32.encodePrivateKeyToNsec(pair.private);
  }

  /// Encrypts [event] into the NIP-44 ciphertext placed in a Formstr
  /// `kind: 32678` event's `content`, using [viewKeyNsec].
  static String encryptPrivateEvent({
    required Event event,
    required String authorPubkeyHex,
    required String viewKeyNsec,
  }) {
    final secretHex = _decodeViewKeyHex(viewKeyNsec);
    final keyPair = _nostr.services.keys.generateKeyPairFromExistingPrivateKey(
      secretHex,
    );
    final payload = encodePrivateEventTags(
      event: event,
      authorPubkeyHex: authorPubkeyHex,
    );
    return CryptoUtils.encryptNip44(
      plaintext: jsonEncode(payload),
      privateKeyHex: secretHex,
      recipientPublicKeyHex: keyPair.public,
    );
  }

  /// Builds the exact tag array Formstr's `preparePrivateCalendarEvent`
  /// encrypts inside `kind: 32678`.
  static List<List<dynamic>> encodePrivateEventTags({
    required Event event,
    required String authorPubkeyHex,
  }) {
    final startSec = _encodeStartSeconds(event);
    final endSec = _encodeEndSeconds(event);
    final tags = <List<dynamic>>[
      ['title', event.title],
      ['description', event.description],
      ['start', startSec],
      ['end', endSec],
      ['image', ''],
      ['d', event.id],
    ];

    final rrule = formatRecurrenceRule(event.recurrence, event.recurrenceEnd);
    if (rrule != null) {
      tags.add(['L', 'rrule']);
      tags.add(['l', rrule]);
    }

    final location = event.location?.trim();
    if (location != null && location.isNotEmpty) {
      tags.add(['location', location]);
    }

    tags.add(['p', authorPubkeyHex]);
    final seenPubkeys = <String>{authorPubkeyHex.toLowerCase()};
    for (final attendee in event.attendees) {
      final pk = attendee.pubkeyHex.toLowerCase();
      if (seenPubkeys.add(pk)) {
        tags.add(['p', pk]);
      }
    }
    return tags;
  }

  /// Decrypts and decodes a Formstr `kind: 32678` private calendar event using
  /// [viewKeyNsec] into an Echoes [Event]. Returns `null` on decryption or
  /// malformed-payload failure (never throws).
  static Event? tryDecodePrivateEvent({
    required NostrEvent raw,
    required String dTag,
    required String viewKeyNsec,
    required String syncOwnerPubkey,
    required String defaultTimezone,
    String? calendarId,
    String? calendarColorHex,
  }) {
    final content = raw.content;
    final eventId = raw.id;
    final createdAt = raw.createdAt;
    if (content == null ||
        content.isEmpty ||
        eventId == null ||
        createdAt == null ||
        dTag.isEmpty ||
        viewKeyNsec.isEmpty) {
      return null;
    }

    try {
      final secretHex = _decodeViewKeyHex(viewKeyNsec);
      final keyPair = _nostr.services.keys
          .generateKeyPairFromExistingPrivateKey(secretHex);
      final plaintext = CryptoUtils.decryptNip44(
        ciphertext: content,
        privateKeyHex: secretHex,
        senderPublicKeyHex: keyPair.public,
      );
      final decoded = jsonDecode(plaintext);
      if (decoded is! List) return null;

      return _eventFromTagList(
        tags: decoded,
        fallbackDTag: dTag,
        fallbackDescription: '',
        createdAt: createdAt.toUtc(),
        syncOwnerPubkey: syncOwnerPubkey,
        defaultTimezone: defaultTimezone,
        isDateBasedNip52: false,
        formstrViewKey: viewKeyNsec,
        formstrEventId: eventId,
        formstrCalendarId: calendarId,
        calendarColorHex: calendarColorHex,
      );
    } catch (_) {
      return null;
    }
  }

  /// Decodes a standard public NIP-52 calendar event (`kind: 31922` date-based
  /// or `kind: 31923` time-based) into an Echoes [Event].
  static Event? tryDecodePublicNip52Event({
    required NostrEvent raw,
    required String dTag,
    required String syncOwnerPubkey,
    required String defaultTimezone,
    String? calendarId,
    String? calendarColorHex,
  }) {
    final eventId = raw.id;
    final createdAt = raw.createdAt;
    final tags = raw.tags;
    if (eventId == null ||
        createdAt == null ||
        tags == null ||
        dTag.isEmpty ||
        (raw.kind != AppConstants.nip52TimeEventKind &&
            raw.kind != AppConstants.nip52DateEventKind)) {
      return null;
    }

    try {
      return _eventFromTagList(
        tags: tags,
        fallbackDTag: dTag,
        fallbackDescription: raw.content ?? '',
        createdAt: createdAt.toUtc(),
        syncOwnerPubkey: syncOwnerPubkey,
        defaultTimezone: defaultTimezone,
        isDateBasedNip52: raw.kind == AppConstants.nip52DateEventKind,
        formstrViewKey: null,
        formstrEventId: eventId,
        formstrCalendarId: calendarId,
        calendarColorHex: calendarColorHex,
      );
    } catch (_) {
      return null;
    }
  }

  /// Converts a CSS hex color (`#4285f4` or `#FF4285F4`) into Echoes's Flutter
  /// ARGB literal (`0xFF4285F4`). Returns [fallback] when invalid.
  static String cssHexToFlutterArgb(
    String? cssHex, {
    String fallback = '0xFF2196F3',
  }) {
    if (cssHex == null) return fallback;
    final trimmed = cssHex.trim();
    final hex = trimmed.startsWith('#') ? trimmed.substring(1) : trimmed;
    if (hex.length == 6 && RegExp(r'^[0-9a-fA-F]{6}$').hasMatch(hex)) {
      return '0xFF${hex.toUpperCase()}';
    }
    if (hex.length == 8 && RegExp(r'^[0-9a-fA-F]{8}$').hasMatch(hex)) {
      return '0x${hex.toUpperCase()}';
    }
    return fallback;
  }

  /// Formats Echoes's preset recurrence as a standard RFC-5545 RRULE string
  /// (`FREQ=DAILY|WEEKLY|MONTHLY|YEARLY[;UNTIL=YYYYMMDDTHHMMSSZ]`).
  static String? formatRecurrenceRule(
    RecurrenceType recurrence,
    DateTime? recurrenceEnd,
  ) {
    final freq = switch (recurrence) {
      RecurrenceType.daily => 'DAILY',
      RecurrenceType.weekly => 'WEEKLY',
      RecurrenceType.monthly => 'MONTHLY',
      RecurrenceType.yearly => 'YEARLY',
      RecurrenceType.none => null,
    };
    if (freq == null) return null;
    if (recurrenceEnd == null) return 'FREQ=$freq';
    final u = recurrenceEnd.toUtc();
    final until =
        '${u.year.toString().padLeft(4, '0')}'
        '${u.month.toString().padLeft(2, '0')}'
        '${u.day.toString().padLeft(2, '0')}'
        'T${u.hour.toString().padLeft(2, '0')}'
        '${u.minute.toString().padLeft(2, '0')}'
        '${u.second.toString().padLeft(2, '0')}Z';
    return 'FREQ=$freq;UNTIL=$until';
  }

  /// Parses an RRULE string (with or without leading `RRULE:`) into Echoes's
  /// preset [RecurrenceType] and optional UTC [recurrenceEnd].
  static ({RecurrenceType recurrence, DateTime? recurrenceEnd})
  parseRecurrenceRule(String raw) {
    final normalized = raw.trim().replaceFirst(
      RegExp(r'^RRULE:', caseSensitive: false),
      '',
    );
    if (normalized.isEmpty) {
      return (recurrence: RecurrenceType.none, recurrenceEnd: null);
    }

    String? freq;
    String? untilRaw;
    for (final part in normalized.split(';')) {
      final eq = part.indexOf('=');
      if (eq <= 0) continue;
      final key = part.substring(0, eq).trim().toUpperCase();
      final value = part.substring(eq + 1).trim().toUpperCase();
      if (key == 'FREQ') freq = value;
      if (key == 'UNTIL') untilRaw = value;
    }

    final recurrence = switch (freq) {
      'DAILY' => RecurrenceType.daily,
      'WEEKLY' => RecurrenceType.weekly,
      'MONTHLY' => RecurrenceType.monthly,
      'YEARLY' => RecurrenceType.yearly,
      _ => RecurrenceType.none,
    };
    if (recurrence == RecurrenceType.none) {
      return (recurrence: RecurrenceType.none, recurrenceEnd: null);
    }
    return (
      recurrence: recurrence,
      recurrenceEnd: untilRaw == null ? null : _parseRruleUntil(untilRaw),
    );
  }

  // -------------------------------------------------------------------
  // Internals
  // -------------------------------------------------------------------

  static String _decodeViewKeyHex(String viewKey) {
    final trimmed = viewKey.trim();
    if (trimmed.startsWith('nsec1')) {
      return _nostr.services.bech32
          .decodeNsecKeyToPrivateKey(trimmed)
          .toLowerCase();
    }
    if (RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(trimmed)) {
      return trimmed.toLowerCase();
    }
    throw const FormatException('Invalid Formstr viewKey');
  }

  static int _encodeStartSeconds(Event event) {
    if (event.isAllDay) {
      final u = event.startTimeUtc.toUtc();
      return DateTime.utc(u.year, u.month, u.day).millisecondsSinceEpoch ~/
          1000;
    }
    return event.startTimeUtc.toUtc().millisecondsSinceEpoch ~/ 1000;
  }

  static int _encodeEndSeconds(Event event) {
    if (event.isAllDay) {
      final start = event.startTimeUtc.toUtc();
      final end = event.endTimeUtc.toUtc();
      final startMidnight = DateTime.utc(start.year, start.month, start.day);
      var endMidnight = DateTime.utc(end.year, end.month, end.day);
      if (!endMidnight.isAfter(startMidnight)) {
        endMidnight = startMidnight.add(const Duration(days: 1));
      } else if (end.hour > 0 || end.minute > 0 || end.second > 0) {
        // Echoes all-day events often store 23:59:59 of the last day;
        // Formstr expects midnight of the following day.
        endMidnight = endMidnight.add(const Duration(days: 1));
      }
      return endMidnight.millisecondsSinceEpoch ~/ 1000;
    }
    final startSec = _encodeStartSeconds(event);
    final endSec = event.endTimeUtc.toUtc().millisecondsSinceEpoch ~/ 1000;
    return endSec >= startSec ? endSec : startSec;
  }

  static Event? _eventFromTagList({
    required List<dynamic> tags,
    required String fallbackDTag,
    required String fallbackDescription,
    required DateTime createdAt,
    required String syncOwnerPubkey,
    required String defaultTimezone,
    required bool isDateBasedNip52,
    required String? formstrViewKey,
    required String formstrEventId,
    required String? formstrCalendarId,
    required String? calendarColorHex,
  }) {
    var id = fallbackDTag;
    var title = '';
    var description = fallbackDescription;
    DateTime? startUtc;
    DateTime? endUtc;
    var timezone = defaultTimezone;
    String? location;
    var recurrence = RecurrenceType.none;
    DateTime? recurrenceEnd;

    for (var i = 0; i < tags.length; i++) {
      final raw = tags[i];
      if (raw is! List || raw.length < 2) continue;
      final key = raw[0]?.toString() ?? '';
      final val = raw[1];
      if (val == null) continue;
      final strVal = val.toString();

      switch (key) {
        case 'd':
          if (strVal.isNotEmpty) id = strVal;
          break;
        case 'title':
        case 'name':
          title = strVal;
          break;
        case 'description':
          description = strVal;
          break;
        case 'start':
          startUtc = isDateBasedNip52
              ? _parseDateTag(strVal)
              : _parseUnixSeconds(val);
          break;
        case 'end':
          endUtc = isDateBasedNip52
              ? _parseDateTag(strVal)
              : _parseUnixSeconds(val);
          break;
        case 'start_tzid':
          if (strVal.isNotEmpty) timezone = strVal;
          break;
        case 'location':
          if (strVal.isNotEmpty && location == null) {
            location = strVal;
          }
          break;
        case 'L':
          if (strVal == 'rrule' && i + 1 < tags.length) {
            final next = tags[i + 1];
            if (next is List &&
                next.length >= 2 &&
                next[0]?.toString() == 'l' &&
                next[1] != null) {
              final parsed = parseRecurrenceRule(next[1].toString());
              recurrence = parsed.recurrence;
              recurrenceEnd = parsed.recurrenceEnd;
            }
          }
          break;
      }
    }

    if (startUtc == null || id.isEmpty) return null;
    endUtc ??= isDateBasedNip52
        ? startUtc.add(const Duration(days: 1))
        : startUtc.add(const Duration(hours: 1));
    if (endUtc.isBefore(startUtc)) {
      endUtc = startUtc;
    }

    final isAllDay = isDateBasedNip52 || _looksAllDay(startUtc, endUtc);
    final normalizedEndUtc = isAllDay && endUtc.isAfter(startUtc)
        ? endUtc.subtract(const Duration(seconds: 1))
        : endUtc;

    return Event(
      id: id,
      title: title,
      description: description,
      startTimeUtc: startUtc,
      endTimeUtc: normalizedEndUtc.isBefore(startUtc)
          ? startUtc
          : normalizedEndUtc,
      timezone: timezone,
      isAllDay: isAllDay,
      recurrence: recurrence,
      recurrenceEnd: recurrenceEnd,
      color: cssHexToFlutterArgb(calendarColorHex),
      location: location,
      synced: true,
      syncOwnerPubkey: syncOwnerPubkey,
      formstrViewKey: formstrViewKey,
      formstrEventId: formstrEventId,
      formstrCalendarId: formstrCalendarId,
      createdAt: createdAt,
      updatedAt: createdAt,
    );
  }

  static DateTime? _parseUnixSeconds(dynamic raw) {
    final num? seconds = raw is num ? raw : num.tryParse(raw.toString().trim());
    if (seconds == null || !seconds.isFinite) return null;
    // Formstr writes Unix seconds; tolerate millisecond values defensively.
    final ms = seconds.abs() > 1e12
        ? seconds.round()
        : (seconds * 1000).round();
    return DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
  }

  static DateTime? _parseDateTag(String raw) {
    final match = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(raw.trim());
    if (match == null) return _parseUnixSeconds(raw);
    final year = int.parse(match.group(1)!);
    final month = int.parse(match.group(2)!);
    final day = int.parse(match.group(3)!);
    return DateTime.utc(year, month, day);
  }

  /// Mirrors Formstr's `isAllDayEvent`: starts and ends at midnight (either UTC
  /// or local wall clock) spanning at least one whole day.
  static bool _looksAllDay(DateTime startUtc, DateTime endUtc) {
    if (!endUtc.isAfter(startUtc)) return false;
    final duration = endUtc.difference(startUtc);
    if (duration.inHours < 23) return false;
    final utcMidnight =
        startUtc.hour == 0 &&
        startUtc.minute == 0 &&
        endUtc.hour == 0 &&
        endUtc.minute == 0;
    if (utcMidnight) return true;
    final startLocal = startUtc.toLocal();
    final endLocal = endUtc.toLocal();
    return startLocal.hour == 0 &&
        startLocal.minute == 0 &&
        endLocal.hour == 0 &&
        endLocal.minute == 0;
  }

  static DateTime? _parseRruleUntil(String raw) {
    final clean = raw.trim();
    final full = RegExp(
      r'^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z?$',
    ).firstMatch(clean);
    if (full != null) {
      return DateTime.utc(
        int.parse(full.group(1)!),
        int.parse(full.group(2)!),
        int.parse(full.group(3)!),
        int.parse(full.group(4)!),
        int.parse(full.group(5)!),
        int.parse(full.group(6)!),
      );
    }
    final dateOnly = RegExp(r'^(\d{4})(\d{2})(\d{2})$').firstMatch(clean);
    if (dateOnly != null) {
      return DateTime.utc(
        int.parse(dateOnly.group(1)!),
        int.parse(dateOnly.group(2)!),
        int.parse(dateOnly.group(3)!),
        23,
        59,
        59,
      );
    }
    return null;
  }
}
