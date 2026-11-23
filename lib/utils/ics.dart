import 'package:timezone/timezone.dart' as tz;
import 'package:uuid/uuid.dart';

import '../models/event_model.dart';
import '../models/event_place.dart';
import '../models/reminder_model.dart';

/// One VEVENT as [IcsCodec.decodeWithOrigin] read it, with what the importer
/// needs to treat it correctly.
class DecodedEvent {
  const DecodedEvent({
    required this.event,
    required this.fromOtherApp,
    required this.recurrenceSimplified,
  });

  final Event event;

  /// False for an event Astraea itself exported (its id is the original id, so
  /// re-importing is a last-write-wins merge). True for anything else: it got
  /// a stable id derived from the source UID, so importing the same calendar
  /// twice addresses the same event instead of adding a copy.
  final bool fromOtherApp;

  /// The source had a recurrence rule Astraea cannot expand (BYDAY, INTERVAL
  /// above 1, ...), so the event was imported as a one-off on its first date.
  final bool recurrenceSimplified;
}

/// Encodes/decodes Astraea events as iCalendar (RFC 5545) — the interchange
/// format every other calendar app speaks, so an export can be opened in
/// Thunderbird/Google Calendar/etc. and an .ics from them can be imported here.
///
/// Scope matches the app's own model rather than the whole spec: VEVENT with
/// UID/DTSTAMP/DTSTART/DTEND/SUMMARY/DESCRIPTION/LOCATION, RRULE limited to the
/// MVP presets (FREQ=DAILY|WEEKLY|MONTHLY|YEARLY [;UNTIL=]), and VALARM
/// reminders as negative TRIGGER durations. Anything richer that comes in from
/// another app (BYDAY, INTERVAL>1, EXDATE, VTIMEZONE definitions...) is
/// deliberately ignored rather than half-honoured — see [_parseRecurrence].
///
/// Times are written as UTC (`...Z`), which is exactly how events are stored,
/// so no timezone conversion happens on either side. The event's IANA zone is
/// carried in a private `X-ASTRAEA-TZ` property so an Astraea round trip keeps
/// it; other apps ignore unknown X- properties, per spec. Historical
/// `X-EPOCHS-*` properties are still accepted during import.
class IcsCodec {
  IcsCodec._();

  static const _uuid = Uuid();
  static const _prodId = '-//Astraea//Calendar on Nostr//EN';
  static const _tzProperty = 'X-ASTRAEA-TZ';
  static const _colorProperty = 'X-ASTRAEA-COLOR';
  static const _legacyTzProperty = 'X-EPOCHS-TZ';
  static const _legacyColorProperty = 'X-EPOCHS-COLOR';

  /// Set by an importer that had to drop a repeat rule before handing the
  /// event over (see `DeviceCalendarIcs`), so that the import summary still
  /// counts it as simplified.
  static const recurrenceSimplifiedProperty = 'X-ASTRAEA-SIMPLIFIED';

  // ---------------------------------------------------------------------
  // Encode
  // ---------------------------------------------------------------------

  /// Serializes [events] into one VCALENDAR document.
  static String encode(Iterable<Event> events) {
    final buffer = StringBuffer()
      ..writeln('BEGIN:VCALENDAR')
      ..writeln('VERSION:2.0')
      ..writeln('PRODID:$_prodId')
      ..writeln('CALSCALE:GREGORIAN');
    for (final event in events) {
      _writeEvent(buffer, event);
    }
    buffer.writeln('END:VCALENDAR');
    // RFC 5545 §3.1 mandates CRLF line breaks; strict parsers reject bare LF.
    // No value can contain a raw newline (see [_escape]), so this is safe.
    return buffer.toString().replaceAll('\n', '\r\n');
  }

  static void _writeEvent(StringBuffer buffer, Event event) {
    buffer
      ..writeln('BEGIN:VEVENT')
      ..writeln('UID:${event.id}@astraea')
      ..writeln('DTSTAMP:${_formatUtc(event.updatedAt)}');

    if (event.isAllDay) {
      // All-day events use a DATE value and a non-inclusive end date.
      buffer
        ..writeln('DTSTART;VALUE=DATE:${_formatDate(event.startTimeUtc)}')
        ..writeln(
          'DTEND;VALUE=DATE:${_formatDate(event.endTimeUtc.add(const Duration(days: 1)))}',
        );
    } else {
      buffer
        ..writeln('DTSTART:${_formatUtc(event.startTimeUtc)}')
        ..writeln('DTEND:${_formatUtc(event.endTimeUtc)}');
    }

    buffer.writeln('SUMMARY:${_escape(event.title)}');
    if (event.description.isNotEmpty) {
      buffer.writeln('DESCRIPTION:${_escape(event.description)}');
    }
    final location = event.location;
    if (location != null && location.isNotEmpty) {
      buffer.writeln('LOCATION:${_escape(location)}');
    }
    final place = event.place;
    if (place != null) {
      buffer.writeln(
        'GEO:${formatCoordinate(place.latitude)};${formatCoordinate(place.longitude)}',
      );
    }
    final rrule = _formatRecurrence(event);
    if (rrule != null) buffer.writeln('RRULE:$rrule');

    buffer
      ..writeln('$_tzProperty:${event.timezone}')
      ..writeln('$_colorProperty:${event.color}');

    for (final reminder in event.reminders) {
      buffer
        ..writeln('BEGIN:VALARM')
        ..writeln('ACTION:DISPLAY')
        ..writeln('DESCRIPTION:${_escape(event.title)}')
        ..writeln('TRIGGER:${_formatTrigger(reminder.minutesBefore)}')
        ..writeln('END:VALARM');
    }
    buffer.writeln('END:VEVENT');
  }

  static String? _formatRecurrence(Event event) {
    if (event.recurrence == RecurrenceType.none) return null;
    final freq = switch (event.recurrence) {
      RecurrenceType.daily => 'DAILY',
      RecurrenceType.weekly => 'WEEKLY',
      RecurrenceType.monthly => 'MONTHLY',
      RecurrenceType.yearly => 'YEARLY',
      RecurrenceType.none => null,
    };
    if (freq == null) return null;
    final until = event.recurrenceEnd;
    return until == null
        ? 'FREQ=$freq'
        : 'FREQ=$freq;UNTIL=${_formatUtc(until)}';
  }

  /// A reminder as a negative ISO-8601 duration ("-PT15M", "-P1D"). 0 minutes
  /// means "at start" → "PT0S".
  static String _formatTrigger(int minutesBefore) {
    if (minutesBefore <= 0) return 'PT0S';
    if (minutesBefore % 1440 == 0) return '-P${minutesBefore ~/ 1440}D';
    if (minutesBefore % 60 == 0) return '-PT${minutesBefore ~/ 60}H';
    return '-PT${minutesBefore}M';
  }

  static String _formatUtc(DateTime instant) {
    final u = instant.toUtc();
    return '${_pad4(u.year)}${_pad2(u.month)}${_pad2(u.day)}'
        'T${_pad2(u.hour)}${_pad2(u.minute)}${_pad2(u.second)}Z';
  }

  static String _formatDate(DateTime instant) {
    final u = instant.toUtc();
    return '${_pad4(u.year)}${_pad2(u.month)}${_pad2(u.day)}';
  }

  static String _pad2(int v) => v.toString().padLeft(2, '0');
  static String _pad4(int v) => v.toString().padLeft(4, '0');

  /// RFC 5545 §3.3.11 text escaping: backslash, newline, comma, semicolon.
  /// Stray carriage returns are dropped — a raw CR inside a value would break
  /// the document's CRLF framing.
  static String _escape(String value) {
    return value
        .replaceAll('\r', '')
        .replaceAll('\\', '\\\\')
        .replaceAll('\n', '\\n')
        .replaceAll(',', '\\,')
        .replaceAll(';', '\\;');
  }

  static String _unescape(String value) {
    final out = StringBuffer();
    for (var i = 0; i < value.length; i++) {
      if (value[i] == '\\' && i + 1 < value.length) {
        final next = value[i + 1];
        out.write(switch (next) {
          'n' || 'N' => '\n',
          '\\' => '\\',
          ',' => ',',
          ';' => ';',
          _ => next,
        });
        i++;
      } else {
        out.write(value[i]);
      }
    }
    return out.toString();
  }

  // ---------------------------------------------------------------------
  // Decode
  // ---------------------------------------------------------------------

  /// Parses a VCALENDAR document into events. Throws [FormatException] if the
  /// text isn't an iCalendar document at all; individual VEVENTs that can't be
  /// understood (no DTSTART) are skipped rather than failing the whole import.
  ///
  /// [defaultTimezone] is used for events that carry no app timezone property
  /// anything exported by another app).
  static List<Event> decode(String text, {required String defaultTimezone}) {
    return [
      for (final decoded in decodeWithOrigin(
        text,
        defaultTimezone: defaultTimezone,
      ))
        decoded.event,
    ];
  }

  /// Like [decode], but also says where each event came from and whether its
  /// recurrence had to be simplified — what an importer needs to merge it
  /// sensibly and to tell the user what was lost.
  static List<DecodedEvent> decodeWithOrigin(
    String text, {
    required String defaultTimezone,
  }) {
    if (!text.contains('BEGIN:VCALENDAR')) {
      throw const FormatException('Not an iCalendar (.ics) file.');
    }
    final lines = _unfold(text);
    final events = <DecodedEvent>[];

    List<String>? current;
    for (final line in lines) {
      if (line == 'BEGIN:VEVENT') {
        current = [];
      } else if (line == 'END:VEVENT') {
        if (current != null) {
          final event = _parseEvent(current, defaultTimezone);
          if (event != null) events.add(event);
        }
        current = null;
      } else {
        current?.add(line);
      }
    }
    return events;
  }

  /// RFC 5545 line unfolding: a CRLF followed by a space/tab continues the
  /// previous line. Must run before any property parsing.
  static List<String> _unfold(String text) {
    final raw = text
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .split('\n');
    final out = <String>[];
    for (final line in raw) {
      if (line.isEmpty) continue;
      if ((line.startsWith(' ') || line.startsWith('\t')) && out.isNotEmpty) {
        out[out.length - 1] = out.last + line.substring(1);
      } else {
        out.add(line);
      }
    }
    return out;
  }

  static DecodedEvent? _parseEvent(List<String> lines, String defaultTimezone) {
    String? uid;
    DateTime? stamp;
    String? recurrenceId;
    String? startZone;
    String? endZoneId;
    var recurrenceRulePresent = false;
    var recurrenceDropped = false;
    String? summary;
    String? description;
    String? location;
    String? geo;
    String? timezone;
    String? color;
    DateTime? start;
    DateTime? end;
    var isAllDay = false;
    var recurrence = RecurrenceType.none;
    DateTime? recurrenceEnd;
    final reminders = <Reminder>[];

    for (final line in lines) {
      final split = _splitProperty(line);
      if (split == null) continue;
      final (name, params, value) = split;

      switch (name) {
        case 'UID':
          uid = value;
        case 'DTSTAMP':
          stamp = _parseDateTime(value);
        case 'SUMMARY':
          summary = _unescape(value);
        case 'DESCRIPTION':
          // A VALARM's own DESCRIPTION would land here too; only take the
          // first (the VEVENT's), never let an alarm overwrite it.
          description ??= _unescape(value);
        case 'LOCATION':
          location = _unescape(value);
        case 'GEO':
          geo ??= value;
        case _tzProperty || _legacyTzProperty:
          timezone = value.trim();
        case _colorProperty || _legacyColorProperty:
          color = value.trim();
        case 'DTSTART':
          isAllDay = params.toUpperCase().contains('VALUE=DATE');
          final zoneId = _tzid(params);
          start = _parseDateTimeIn(value, zoneId, defaultTimezone);
          startZone = zoneId == null ? null : _resolveZone(zoneId)?.name;
          endZoneId ??= zoneId;
        case 'DTEND':
          // A DTEND without its own TZID is in the same zone as the start.
          end = _parseDateTimeIn(
            value,
            _tzid(params) ?? endZoneId,
            defaultTimezone,
          );
        case recurrenceSimplifiedProperty:
          recurrenceDropped = true;
        case 'RECURRENCE-ID':
          // Overrides one occurrence of a series and shares the series' UID.
          recurrenceId = value.trim();
        case 'RRULE':
          recurrenceRulePresent = true;
          final parsed = _parseRecurrence(value);
          recurrence = parsed.$1;
          recurrenceEnd = parsed.$2;
        case 'TRIGGER':
          final minutes = _parseTrigger(value);
          if (minutes != null) reminders.add(Reminder(minutesBefore: minutes));
      }
    }

    if (start == null) return null; // Not a usable event.
    if (isAllDay && end != null) {
      // DTEND is exclusive for DATE values; bring it back to the last day.
      end = end.subtract(const Duration(days: 1));
    }
    final effectiveEnd = end ?? start.add(const Duration(hours: 1));
    final now = DateTime.now().toUtc();

    final appId = _appUidId(uid);
    final event = Event(
      // Reuse the exported id when this came from Astraea (or its former
      // Epochs identity), so re-importing an export updates events in place
      // instead of duplicating them. Anything else gets an id derived from
      // its UID, so importing the same calendar again addresses the same
      // event; with no UID there is nothing to derive from, so a fresh one.
      id: appId ?? (uid == null ? _uuid.v4() : _foreignId(uid, recurrenceId)),
      title: summary ?? '',
      description: description ?? '',
      startTimeUtc: start,
      endTimeUtc: effectiveEnd.isAfter(start)
          ? effectiveEnd
          : start.add(const Duration(hours: 1)),
      timezone: timezone ?? startZone ?? defaultTimezone,
      isAllDay: isAllDay,
      recurrence: recurrence,
      recurrenceEnd: recurrenceEnd,
      reminders: reminders,
      color: color ?? '0xFF2196F3',
      location: (location != null && location.isNotEmpty) ? location : null,
      place: EventPlace.fromIcsGeo(
        geo,
        label: (location != null && location.isNotEmpty) ? location : null,
      ),
      synced: false,
      createdAt: now,
      // An Astraea export writes the event's last change as DTSTAMP, and the
      // merge on import is last-write-wins on it: stamping a restored backup
      // "now" would let an old file overwrite newer local edits. Other apps'
      // DTSTAMP says when their file was written, not when the event changed,
      // so those are stamped "now" (and are never overwritten anyway).
      updatedAt: appId != null ? (stamp ?? now) : now,
    );
    return DecodedEvent(
      event: event,
      fromOtherApp: appId == null,
      recurrenceSimplified:
          recurrenceDropped ||
          (recurrenceRulePresent && recurrence == RecurrenceType.none),
    );
  }

  /// Id for an event that came from another app: stable for a given UID (and
  /// RECURRENCE-ID, so a moved occurrence does not overwrite its series).
  static String _foreignId(String uid, String? recurrenceId) {
    final key = recurrenceId == null ? uid : '$uid|$recurrenceId';
    return _uuid.v5(Namespace.url.value, 'astraea:ics-import:$key');
  }

  /// Extracts an event id from current and pre-rename Astraea export UIDs.
  static String? _appUidId(String? uid) {
    if (uid == null) return null;
    for (final suffix in const ['@astraea', '@epochs']) {
      if (uid.endsWith(suffix)) {
        return uid.substring(0, uid.length - suffix.length);
      }
    }
    return null;
  }

  /// Splits "NAME;PARAM=X:value" into its name, parameters and value. Returns
  /// null for a line with no colon (malformed).
  static (String, String, String)? _splitProperty(String line) {
    final colon = line.indexOf(':');
    if (colon < 0) return null;
    final head = line.substring(0, colon);
    final value = line.substring(colon + 1);
    final semi = head.indexOf(';');
    if (semi < 0) return (head.toUpperCase(), '', value);
    // Parameter *values* keep their case: a TZID such as Europe/Rome is
    // case-sensitive. Callers upper-case when comparing keywords.
    return (
      head.substring(0, semi).toUpperCase(),
      head.substring(semi + 1),
      value,
    );
  }

  /// Parses "20260715T130000Z", "20260715T130000" or "20260715" (DATE) with no
  /// zone context, so a local time is read as UTC. Only used for values that
  /// carry no zone of their own, such as an RRULE's UNTIL.
  static DateTime? _parseDateTime(String value) =>
      _parseDateTimeIn(value, null, 'UTC');

  /// Parses an iCalendar date-time. A UTC value (`...Z`) and a plain DATE are
  /// taken as they are. A local date-time is read in [tzid] when the property
  /// names one, otherwise in [defaultTimezone] (RFC 5545 "floating" time means
  /// the viewer's own zone). If neither zone can be resolved it falls back to
  /// treating the wall-clock time as UTC, which is what this parser did before
  /// it knew about zones.
  static DateTime? _parseDateTimeIn(
    String value,
    String? tzid,
    String defaultTimezone,
  ) {
    final v = value.trim();
    final match = RegExp(
      r'^(\d{4})(\d{2})(\d{2})(?:T(\d{2})(\d{2})(\d{2})(Z?))?$',
    ).firstMatch(v);
    if (match == null) return null;
    final year = int.parse(match.group(1)!);
    final month = int.parse(match.group(2)!);
    final day = int.parse(match.group(3)!);
    final hasTime = match.group(4) != null;
    final isUtc = match.group(7) == 'Z';
    final hour = int.parse(match.group(4) ?? '0');
    final minute = int.parse(match.group(5) ?? '0');
    final second = int.parse(match.group(6) ?? '0');
    if (!hasTime || isUtc) {
      return DateTime.utc(year, month, day, hour, minute, second);
    }
    final location =
        (tzid == null ? null : _resolveZone(tzid)) ??
        _resolveZone(defaultTimezone);
    if (location == null) {
      return DateTime.utc(year, month, day, hour, minute, second);
    }
    final local = tz.TZDateTime(
      location,
      year,
      month,
      day,
      hour,
      minute,
      second,
    );
    return DateTime.fromMillisecondsSinceEpoch(
      local.millisecondsSinceEpoch,
      isUtc: true,
    );
  }

  /// The TZID parameter of a property, quotes stripped, or null.
  static String? _tzid(String params) {
    final match = RegExp(
      r'(?:^|;)TZID=("[^"]*"|[^;]*)',
      caseSensitive: false,
    ).firstMatch(params);
    final raw = match?.group(1)?.replaceAll('"', '').trim();
    return (raw == null || raw.isEmpty) ? null : raw;
  }

  /// Finds the IANA zone a TZID refers to, or null. Accepts the IANA name
  /// itself, Windows zone names (what Outlook writes), and the path-prefixed
  /// form some apps use (`/mozilla.org/20050126_1/Europe/Rome`). Needs the
  /// timezone database to be initialised, as it is at app start; without it
  /// everything resolves to null.
  static tz.Location? _resolveZone(String raw) {
    final name = raw.trim();
    if (name.isEmpty) return null;
    final candidates = <String>[?_windowsZones[name], name];
    final parts = name.split('/').where((part) => part.isNotEmpty).toList();
    for (var i = 1; i < parts.length; i++) {
      candidates.add(parts.sublist(i).join('/'));
    }
    for (final candidate in candidates) {
      try {
        return tz.getLocation(candidate);
      } catch (_) {
        // Not a known zone name; try the next spelling.
      }
    }
    return null;
  }

  /// Windows zone name -> IANA, for the zones Outlook-style exports use most.
  /// Anything missing falls back to the importing user's own zone.
  static const _windowsZones = <String, String>{
    'UTC': 'UTC',
    'GMT Standard Time': 'Europe/London',
    'W. Europe Standard Time': 'Europe/Berlin',
    'Central Europe Standard Time': 'Europe/Budapest',
    'Romance Standard Time': 'Europe/Paris',
    'Central European Standard Time': 'Europe/Warsaw',
    'E. Europe Standard Time': 'Europe/Chisinau',
    'FLE Standard Time': 'Europe/Kyiv',
    'GTB Standard Time': 'Europe/Bucharest',
    'Russian Standard Time': 'Europe/Moscow',
    'Turkey Standard Time': 'Europe/Istanbul',
    'Eastern Standard Time': 'America/New_York',
    'Central Standard Time': 'America/Chicago',
    'Mountain Standard Time': 'America/Denver',
    'Pacific Standard Time': 'America/Los_Angeles',
    'US Mountain Standard Time': 'America/Phoenix',
    'Alaskan Standard Time': 'America/Anchorage',
    'Hawaiian Standard Time': 'Pacific/Honolulu',
    'Canada Central Standard Time': 'America/Regina',
    'Atlantic Standard Time': 'America/Halifax',
    'E. South America Standard Time': 'America/Sao_Paulo',
    'Argentina Standard Time': 'America/Argentina/Buenos_Aires',
    'India Standard Time': 'Asia/Kolkata',
    'China Standard Time': 'Asia/Shanghai',
    'Tokyo Standard Time': 'Asia/Tokyo',
    'Korea Standard Time': 'Asia/Seoul',
    'Singapore Standard Time': 'Asia/Singapore',
    'Arab Standard Time': 'Asia/Riyadh',
    'Israel Standard Time': 'Asia/Jerusalem',
    'Egypt Standard Time': 'Africa/Cairo',
    'South Africa Standard Time': 'Africa/Johannesburg',
    'AUS Eastern Standard Time': 'Australia/Sydney',
    'New Zealand Standard Time': 'Pacific/Auckland',
  };

  /// Maps an RRULE to the MVP presets. Only a bare FREQ (with an optional
  /// UNTIL) is honoured: an INTERVAL other than 1, or any BY* part, describes a
  /// pattern Astraea can't yet expand ([RecurrenceExpander] is preset-only), and
  /// silently importing it as a plain daily/weekly rule would put events on the
  /// wrong days. Those are dropped to a one-off event instead — visibly missing
  /// a recurrence beats silently wrong dates. Full RRULE is phase 2.
  static (RecurrenceType, DateTime?) _parseRecurrence(String value) {
    final parts = <String, String>{};
    for (final chunk in value.toUpperCase().split(';')) {
      final eq = chunk.indexOf('=');
      if (eq > 0) parts[chunk.substring(0, eq)] = chunk.substring(eq + 1);
    }
    final interval = parts['INTERVAL'];
    if (interval != null && interval != '1') return (RecurrenceType.none, null);
    if (parts.keys.any((k) => k.startsWith('BY'))) {
      return (RecurrenceType.none, null);
    }

    final type = switch (parts['FREQ']) {
      'DAILY' => RecurrenceType.daily,
      'WEEKLY' => RecurrenceType.weekly,
      'MONTHLY' => RecurrenceType.monthly,
      'YEARLY' => RecurrenceType.yearly,
      _ => RecurrenceType.none,
    };
    if (type == RecurrenceType.none) return (RecurrenceType.none, null);
    final until = parts['UNTIL'];
    return (type, until == null ? null : _parseDateTime(until));
  }

  /// Parses a VALARM TRIGGER duration into "minutes before the start". Only
  /// negative (or zero) durations relative to the start make sense as a
  /// reminder; a positive one (after the start) is ignored.
  static int? _parseTrigger(String value) {
    final v = value.trim().toUpperCase();
    final match = RegExp(
      r'^(-)?P(?:(\d+)W)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?)?$',
    ).firstMatch(v);
    if (match == null) return null;
    final negative = match.group(1) == '-';
    final weeks = int.tryParse(match.group(2) ?? '0') ?? 0;
    final days = int.tryParse(match.group(3) ?? '0') ?? 0;
    final hours = int.tryParse(match.group(4) ?? '0') ?? 0;
    final minutes = int.tryParse(match.group(5) ?? '0') ?? 0;
    final total = weeks * 7 * 1440 + days * 1440 + hours * 60 + minutes;
    if (total == 0) return 0; // "At start".
    return negative ? total : null;
  }
}
