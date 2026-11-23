import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';

import '../utils/ics.dart';

/// A calendar the phone already holds, as Android's calendar provider reports
/// it: one per account or app that keeps events there (Google, DAVx5, Nextcloud,
/// a local calendar app...).
class DeviceCalendar {
  const DeviceCalendar({
    required this.id,
    required this.name,
    required this.account,
    required this.color,
    required this.eventCount,
    required this.visible,
  });

  final String id;
  final String name;

  /// The account that owns it, such as an email address, or an app name for a
  /// local calendar. Shown so two calendars called "Calendar" can be told apart.
  final String account;

  /// ARGB colour (0xAARRGGBB) the source app gave it.
  final int color;
  final int eventCount;

  /// Whether the source app shows it. A hidden calendar is usually one the
  /// user does not care about (subscribed holidays, birthdays...).
  final bool visible;

  factory DeviceCalendar.fromMap(Map<Object?, Object?> map) => DeviceCalendar(
    id: '${map['id']}',
    name: (map['name'] as String?)?.trim().isNotEmpty == true
        ? (map['name'] as String).trim()
        : '${map['account'] ?? ''}',
    account: (map['account'] as String?) ?? '',
    // Android sends ARGB as a signed 32-bit int, which arrives negative.
    color: ((map['color'] as num?)?.toInt() ?? 0xFF2196F3) & 0xFFFFFFFF,
    eventCount: (map['eventCount'] as num?)?.toInt() ?? 0,
    visible: map['visible'] != false,
  );
}

/// Events read from the device, ready to be turned into an `.ics` document.
class DeviceEvents {
  const DeviceEvents({
    required this.ics,
    required this.eventCount,
    required this.recurrencesSimplified,
    required this.truncated,
  });

  /// An iCalendar document, so the device import goes through exactly the
  /// same parser (time zones, recurrence limits, stable ids) as an `.ics` file.
  final String ics;
  final int eventCount;

  /// Events whose repeat rule had exceptions or extra dates that Astraea
  /// cannot express; they are imported as a single event.
  final int recurrencesSimplified;

  /// More events than [DeviceCalendarService.maxEvents] were available.
  final bool truncated;
}

/// Reads the calendars of the device through a small native bridge
/// (`MainActivity.kt`, Android only). Needs the READ_CALENDAR permission,
/// requested only when the user chooses to import.
///
/// The bridge returns plain rows; turning them into iCalendar happens here in
/// Dart ([DeviceCalendarIcs]) so it can be tested without a phone.
class DeviceCalendarService {
  /// [supported] overrides the platform check, which tests use to exercise
  /// both the Android and the everywhere-else layout.
  DeviceCalendarService({MethodChannel? channel, this._supported})
    : _channel = channel ?? const MethodChannel(channelName);

  static const channelName = 'com.example.astraea/device_calendar';

  /// Upper bound on events read in one go, so a huge calendar cannot exhaust
  /// memory. The native side applies the same limit.
  static const maxEvents = 20000;

  final MethodChannel _channel;
  final bool? _supported;

  /// Only Android has a calendar provider to read.
  static bool get platformSupported => !kIsWeb && Platform.isAndroid;

  bool get isSupported => _supported ?? platformSupported;

  Future<bool> hasPermission() async =>
      await _channel.invokeMethod<bool>('hasPermission') ?? false;

  /// Asks for READ_CALENDAR. Returns whether it is now granted.
  Future<bool> requestPermission() async =>
      await _channel.invokeMethod<bool>('requestPermission') ?? false;

  Future<List<DeviceCalendar>> calendars() async {
    final rows =
        await _channel.invokeListMethod<Map<Object?, Object?>>('calendars') ??
        const [];
    return [for (final row in rows) DeviceCalendar.fromMap(row)];
  }

  /// Reads the events of [calendarIds] and returns them as iCalendar.
  Future<DeviceEvents> events(List<String> calendarIds) async {
    final result = await _channel.invokeMapMethod<Object?, Object?>('events', {
      'calendarIds': calendarIds,
      'limit': maxEvents,
    });
    final rows = [
      for (final row in (result?['rows'] as List<Object?>? ?? const []))
        if (row is Map<Object?, Object?>) row,
    ];
    return DeviceCalendarIcs.build(
      rows,
      truncated: result?['truncated'] == true,
    );
  }
}

/// Turns the rows Android's calendar provider returns into an iCalendar
/// document. Pure Dart so it is covered by ordinary unit tests.
class DeviceCalendarIcs {
  DeviceCalendarIcs._();

  static DeviceEvents build(
    List<Map<Object?, Object?>> rows, {
    bool truncated = false,
  }) {
    final out = StringBuffer()
      ..write('BEGIN:VCALENDAR\r\n')
      ..write('VERSION:2.0\r\n')
      ..write('PRODID:-//Astraea//Device calendar import//EN\r\n');
    var count = 0;
    var simplified = 0;
    for (final row in rows) {
      final built = _event(row);
      if (built == null) continue;
      out.write(built.text);
      count++;
      if (built.recurrenceSimplified) simplified++;
    }
    out.write('END:VCALENDAR\r\n');
    return DeviceEvents(
      ics: out.toString(),
      eventCount: count,
      recurrencesSimplified: simplified,
      truncated: truncated,
    );
  }

  static ({String text, bool recurrenceSimplified})? _event(
    Map<Object?, Object?> row,
  ) {
    // An occurrence deleted from a series is kept by the provider as a
    // cancelled exception. It is not an event.
    if (_int(row['status']) == 2) return null;
    final startMs = _int(row['start']);
    if (startMs == null) return null;
    final allDay = _int(row['allDay']) == 1;

    // Android's UID: the account plus the id the account's server gave the
    // event (or the local row id when it has none), so re-syncing an account
    // does not make everything look new. Only ever hashed into an id.
    final syncId = _str(row['syncId']);
    final uid =
        '${_str(row['accountType']) ?? ''}:${_str(row['accountName']) ?? ''}:'
        '${syncId ?? 'local-${row['calendarId']}-${row['id']}'}';
    final originalSyncId = _str(row['originalSyncId']);
    final originalInstance = _int(row['originalInstanceTime']);

    final lines = <String>['BEGIN:VEVENT', 'UID:${_escapeUid(uid)}'];
    if (originalSyncId != null && originalInstance != null) {
      // An edited occurrence of a series: its own event, never the series'.
      lines.add(
        'RECURRENCE-ID:${_utc(DateTime.fromMillisecondsSinceEpoch(originalInstance, isUtc: true))}',
      );
    }

    final start = DateTime.fromMillisecondsSinceEpoch(startMs, isUtc: true);
    final endMs = _endMs(row, startMs, allDay);
    final end = DateTime.fromMillisecondsSinceEpoch(endMs, isUtc: true);
    if (allDay) {
      // The provider stores an all-day event as UTC midnight to the next UTC
      // midnight, which is exactly an iCalendar DATE range (end exclusive).
      lines
        ..add('DTSTART;VALUE=DATE:${_date(start)}')
        ..add('DTEND;VALUE=DATE:${_date(end)}');
    } else {
      lines
        ..add('DTSTART:${_utc(start)}')
        ..add('DTEND:${_utc(end)}');
      final zone = _str(row['timezone']);
      if (zone != null && zone != 'UTC') lines.add('X-ASTRAEA-TZ:$zone');
    }

    final title = _str(row['title']);
    if (title != null) lines.add('SUMMARY:${_escape(title)}');
    final description = _str(row['description']);
    if (description != null) lines.add('DESCRIPTION:${_escape(description)}');
    final location = _str(row['location']);
    if (location != null) lines.add('LOCATION:${_escape(location)}');

    final color = _int(row['color']);
    if (color != null) {
      final argb = (color & 0xFFFFFFFF).toRadixString(16).toUpperCase();
      lines.add('X-ASTRAEA-COLOR:0x${argb.padLeft(8, '0')}');
    }

    var simplified = false;
    final rrule = _str(row['rrule']);
    if (rrule != null) {
      final hasExceptions =
          _str(row['exdate']) != null ||
          _str(row['exrule']) != null ||
          _str(row['rdate']) != null;
      if (hasExceptions) {
        // Skipped occurrences or extra dates cannot be expressed. Importing the
        // bare rule would put events on days the user removed, so import one
        // event on the first date, and mark it so the summary says so.
        simplified = true;
        lines.add('${IcsCodec.recurrenceSimplifiedProperty}:RECURRENCE');
      } else {
        lines.add('RRULE:$rrule');
      }
    }

    for (final minutes in _reminders(row['reminders'])) {
      lines
        ..add('BEGIN:VALARM')
        ..add('ACTION:DISPLAY')
        ..add('TRIGGER:-PT${minutes}M')
        ..add('END:VALARM');
    }
    lines.add('END:VEVENT');

    return (
      text: '${lines.join('\r\n')}\r\n',
      recurrenceSimplified: simplified,
    );
  }

  /// End instant. Recurring events have no end in the provider, only a
  /// duration; without either, an hour (all-day: one day) like other apps.
  static int _endMs(Map<Object?, Object?> row, int startMs, bool allDay) {
    final end = _int(row['end']);
    if (end != null && end > startMs) return end;
    final seconds = _durationSeconds(_str(row['duration']));
    if (seconds != null && seconds > 0) return startMs + seconds * 1000;
    return startMs + (allDay ? 86400000 : 3600000);
  }

  /// RFC 2445 duration as the provider stores it: `P3600S` (no `T`, which the
  /// standard would require before time units, but is what Android writes),
  /// `PT1H`, `P1D`, `P2W`. Null if it is not one.
  static int? _durationSeconds(String? value) {
    if (value == null) return null;
    final match = RegExp(
      r'^P(?:(\d+)W)?(?:(\d+)D)?(?:T?(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?)?$',
    ).firstMatch(value.trim().toUpperCase());
    if (match == null) return null;
    int part(int i) => int.tryParse(match.group(i) ?? '0') ?? 0;
    return part(1) * 604800 +
        part(2) * 86400 +
        part(3) * 3600 +
        part(4) * 60 +
        part(5);
  }

  /// Distinct reminder lead times in minutes, ignoring negative or absurd ones.
  static List<int> _reminders(Object? raw) {
    if (raw is! List) return const [];
    final minutes = <int>{
      for (final value in raw)
        if (_int(value) case final m? when m >= 0 && m <= 40320) m,
    };
    return minutes.toList()..sort();
  }

  static String? _str(Object? value) {
    if (value is! String) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static int? _int(Object? value) => value is num ? value.toInt() : null;

  static String _two(int n) => n.toString().padLeft(2, '0');

  static String _date(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}${_two(d.month)}${_two(d.day)}';

  static String _utc(DateTime d) =>
      '${_date(d)}T${_two(d.hour)}${_two(d.minute)}${_two(d.second)}Z';

  /// Text values: backslash, semicolon, comma and newlines, per RFC 5545.
  static String _escape(String value) => value
      .replaceAll('\\', '\\\\')
      .replaceAll(';', '\\;')
      .replaceAll(',', '\\,')
      .replaceAll('\r\n', '\\n')
      .replaceAll('\n', '\\n')
      .replaceAll('\r', '\\n');

  static String _escapeUid(String uid) =>
      uid.replaceAll('\r', '').replaceAll('\n', '');
}
