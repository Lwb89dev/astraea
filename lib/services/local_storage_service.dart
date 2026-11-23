import 'dart:convert';
import 'dart:developer' as developer;

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/app_settings.dart';
import '../models/event_model.dart';
import '../models/user_model.dart';
import '../utils/constants.dart';
import '../models/import_summary.dart';
import '../utils/ics.dart';
import '../utils/relay_url.dart';
import 'export_encryption_service.dart';
import 'nip46_client.dart';

/// Single facade for all local persistence: events (Hive), settings and the
/// relay/home-relay config (SharedPreferences), and the account private key
/// (flutter_secure_storage). Also owns event export/import (.ics).
///
/// Offline-first: every event write goes through here *before* being handed
/// to [CalendarSyncService] for relay publishing — the user must never lose
/// an event just because there is no network connection.
class LocalStorageService {
  LocalStorageService({
    required ExportEncryptionService exportEncryptionService,
  }) : _exportEncryption = exportEncryptionService;

  final ExportEncryptionService _exportEncryption;

  Box<Map>? _eventsBox;

  /// Must be called once at app startup, before any event read/write —
  /// typically in `main()` right after `WidgetsFlutterBinding.ensureInitialized()`.
  Future<void> init() async {
    developer.log(
      'LocalStorageService.init called',
      name: 'LocalStorageService',
    );
    await Hive.initFlutter();
    _eventsBox = await Hive.openBox<Map>(AppConstants.eventsBoxName);
  }

  Box<Map> get _requireEventsBox {
    final box = _eventsBox;
    if (box == null) {
      throw StateError('LocalStorageService.init() has not been called yet.');
    }
    return box;
  }

  // ---------------------------------------------------------------------
  // Events (Hive). Stored as JSON Maps (manual toJson/fromJson, no codegen).
  // ---------------------------------------------------------------------

  /// Returns all cached events (including local deletion tombstones, so the
  /// sync layer can reconcile them). Callers that render the calendar
  /// should filter out `deleted` events.
  Future<List<Event>> loadEvents() async {
    developer.log(
      'LocalStorageService.loadEvents called',
      name: 'LocalStorageService',
    );
    final box = _requireEventsBox;
    final events = <Event>[];
    for (final stored in box.values) {
      events.add(Event.fromJson(_asStringKeyedMap(stored)));
    }
    events.sort((a, b) => a.startTimeUtc.compareTo(b.startTimeUtc));
    return events;
  }

  /// Creates or updates an event in the local cache. Idempotent on [Event.id].
  Future<void> saveEvent(Event event) async {
    developer.log(
      'LocalStorageService.saveEvent called: ${event.id}',
      name: 'LocalStorageService',
    );
    await _requireEventsBox.put(event.id, event.toJson());
  }

  /// Hard-removes an event from the local cache. (Sync-aware deletion keeps
  /// a tombstone instead — see [CalendarSyncService.deleteEvent].)
  Future<void> deleteEvent(String eventId) async {
    developer.log(
      'LocalStorageService.deleteEvent called: $eventId',
      name: 'LocalStorageService',
    );
    await _requireEventsBox.delete(eventId);
  }

  /// Hive deserializes maps as `Map<dynamic, dynamic>`, including maps nested
  /// inside lists (for example event reminders). Normalize the complete value
  /// tree before handing it to the JSON factories.
  Map<String, dynamic> _asStringKeyedMap(Map<dynamic, dynamic> raw) {
    return raw.map(
      (key, value) => MapEntry(key.toString(), _normalizeStoredValue(value)),
    );
  }

  dynamic _normalizeStoredValue(dynamic value) {
    if (value is Map) {
      return _asStringKeyedMap(value);
    }
    if (value is List) {
      return value.map(_normalizeStoredValue).toList();
    }
    return value;
  }

  // ---------------------------------------------------------------------
  // Export / import (.ics — RFC 5545), optionally password-encrypted.
  // ---------------------------------------------------------------------

  /// Serializes the local events (deletion tombstones excluded) into an
  /// iCalendar document, for backup or transfer to another device/app.
  ///
  /// Without [password] the result is a plain, standards-compliant `.ics` any
  /// calendar app can open. With one, the .ics is encrypted (PBKDF2 +
  /// AES-256-GCM, see [ExportEncryptionService]) and wrapped in a JSON
  /// envelope instead: a calendar export is exactly as sensitive as every
  /// title, location and time it contains, so this is the option for files
  /// going into cloud storage. The trade-off is that only Astraea can read it
  /// back.
  Future<String> exportEventsAsIcs({String? password}) async {
    developer.log(
      'LocalStorageService.exportEventsAsIcs called',
      name: 'LocalStorageService',
    );
    final ics = IcsCodec.encode((await loadEvents()).where((e) => !e.deleted));

    if (password == null) return ics;

    final encrypted = await _exportEncryption.encryptWithPassword(
      ics,
      password,
    );
    return jsonEncode({
      'version': 1,
      'exportedAt': DateTime.now().toIso8601String(),
      'encrypted': true,
      ...encrypted,
    });
  }

  /// Peeks at an export (without decrypting) to tell whether
  /// [importEventsFromIcs] will need a password — lets the UI prompt upfront
  /// instead of failing once first. False for anything that isn't a
  /// recognizable encrypted envelope, including a plain .ics.
  static bool isExportEncrypted(String raw) {
    final trimmed = raw.trimLeft();
    if (!trimmed.startsWith('{')) return false;
    try {
      return (jsonDecode(trimmed) as Map<String, dynamic>)['encrypted'] == true;
    } catch (_) {
      return false;
    }
  }

  /// Imports events from a plain `.ics` or an encrypted envelope produced by
  /// [exportEventsAsIcs]. [password] is required if (and only if) the export
  /// is encrypted — see [isExportEncrypted]; a wrong one surfaces as
  /// [SecretBoxAuthenticationError].
  ///
  /// Merges by [Event.id] with the same last-write-wins rule used for relay
  /// sync, so re-importing an old backup can't clobber newer local edits.
  /// Events from other apps are added only if absent (see [importEvents]).
  /// Returns how many events were actually written.
  Future<int> importEventsFromIcs(
    String raw, {
    String? password,
    required String defaultTimezone,
  }) async {
    final summary = await importEvents(
      raw,
      password: password,
      defaultTimezone: defaultTimezone,
    );
    return summary.added;
  }

  /// [importEventsFromIcs] with a full account of what happened.
  ///
  /// Two merge rules, by where an event came from:
  ///  * An Astraea export keeps its ids and merges last-write-wins, so an old
  ///    backup cannot clobber newer edits.
  ///  * An event from another app has an id derived from its UID (see
  ///    [IcsCodec.decodeWithOrigin]) and is added only if that id is unknown
  ///    here. Importing the same calendar again therefore adds nothing twice,
  ///    keeps the edits made to what was imported before, and does not bring
  ///    back an event that was deleted since: deletions are kept as
  ///    tombstones, which count as "already present".
  Future<ImportSummary> importEvents(
    String raw, {
    String? password,
    required String defaultTimezone,
  }) async {
    developer.log(
      'LocalStorageService.importEvents called',
      name: 'LocalStorageService',
    );
    final String ics;
    if (isExportEncrypted(raw)) {
      if (password == null) {
        throw StateError(
          'This export is encrypted: a password is required to import it.',
        );
      }
      final envelope = jsonDecode(raw) as Map<String, dynamic>;
      ics = await _exportEncryption.decryptWithPassword(envelope, password);
    } else {
      ics = raw;
    }

    final incoming = IcsCodec.decodeWithOrigin(
      ics,
      defaultTimezone: defaultTimezone,
    );
    final existingById = {for (final e in await loadEvents()) e.id: e};
    var added = 0;
    var alreadyPresent = 0;
    var simplified = 0;
    for (final decoded in incoming) {
      final event = decoded.event;
      final existing = existingById[event.id];
      final write = decoded.fromOtherApp
          ? existing == null
          : existing == null || event.updatedAt.isAfter(existing.updatedAt);
      if (!write) {
        alreadyPresent++;
        continue;
      }
      await saveEvent(event);
      // Remember it, so the same UID twice in one file is not written twice.
      existingById[event.id] = event;
      added++;
      if (decoded.recurrenceSimplified) simplified++;
    }
    return ImportSummary(
      added: added,
      alreadyPresent: alreadyPresent,
      recurrencesSimplified: simplified,
    );
  }

  // ---------------------------------------------------------------------
  // Account private key (flutter_secure_storage — NEVER plaintext prefs).
  // ---------------------------------------------------------------------

  final FlutterSecureStorage _secureStorage = const FlutterSecureStorage();

  Future<SharedPreferences> get _prefs => SharedPreferences.getInstance();

  Future<void> savePrivateKey(String privateKeyHex) async {
    developer.log(
      'LocalStorageService.savePrivateKey called',
      name: 'LocalStorageService',
    );
    await _secureStorage.write(
      key: AppConstants.secureStoragePrivateKeyKey,
      value: privateKeyHex,
    );
  }

  Future<String?> loadPrivateKey() async {
    developer.log(
      'LocalStorageService.loadPrivateKey called',
      name: 'LocalStorageService',
    );
    return _secureStorage.read(key: AppConstants.secureStoragePrivateKeyKey);
  }

  Future<void> clearPrivateKey() async {
    developer.log(
      'LocalStorageService.clearPrivateKey called',
      name: 'LocalStorageService',
    );
    await _secureStorage.delete(key: AppConstants.secureStoragePrivateKeyKey);
  }

  // ---------------------------------------------------------------------
  // NIP-46 remote-signer session (flutter_secure_storage — it contains the
  // ephemeral client key and the bunker secret, both of which authorize this
  // device against the user's signer).
  // ---------------------------------------------------------------------

  Future<void> saveRemoteSignerSession(Nip46Session session) async {
    developer.log(
      'LocalStorageService.saveRemoteSignerSession called',
      name: 'LocalStorageService',
    );
    await _secureStorage.write(
      key: AppConstants.secureStorageRemoteSignerKey,
      value: jsonEncode(session.toJson()),
    );
  }

  /// Returns the stored remote-signer session, or `null` if there is none or
  /// the stored blob no longer validates ([Nip46Session.fromJson] re-checks
  /// every field). A half-readable session is treated as absent so a corrupted
  /// value degrades to "signed out" instead of to undefined behaviour.
  Future<Nip46Session?> loadRemoteSignerSession() async {
    final raw = await _secureStorage.read(
      key: AppConstants.secureStorageRemoteSignerKey,
    );
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      return Nip46Session.fromJson(decoded);
    } catch (_) {
      return null;
    }
  }

  Future<void> clearRemoteSignerSession() async {
    await _secureStorage.delete(key: AppConstants.secureStorageRemoteSignerKey);
  }

  /// Clears the whole local session: account private key, remote-signer
  /// session, public key and login method. Every secret the account owns has
  /// to be listed here — anything forgotten survives a sign-out.
  Future<void> clearSession() async {
    developer.log(
      'LocalStorageService.clearSession called',
      name: 'LocalStorageService',
    );
    await clearPrivateKey();
    await clearRemoteSignerSession();
    final prefs = await _prefs;
    await prefs.remove(AppConstants.prefsPublicKeyKey);
    await prefs.remove(AppConstants.prefsLoginMethodKey);
    await prefs.remove(AppConstants.prefsProfileCacheKey);
  }

  /// One-time forward migration for events written before sync ownership was
  /// stored explicitly. A previously synced event necessarily belonged to the
  /// account that was persisted alongside it; offline/never-synced events stay
  /// unclaimed so linking an account can still upload them intentionally.
  Future<void> claimLegacySyncedEvents(String publicKeyHex) async {
    for (final event in await loadEvents()) {
      if (event.syncOwnerPubkey == null &&
          (event.synced || event.nostrEventId != null)) {
        await saveEvent(event.copyWith(syncOwnerPubkey: publicKeyHex));
      }
    }
  }

  // ---------------------------------------------------------------------
  // Public key + login method (SharedPreferences — the pubkey is public).
  // ---------------------------------------------------------------------

  Future<void> savePublicKey(String publicKeyHex) async {
    final prefs = await _prefs;
    await prefs.setString(AppConstants.prefsPublicKeyKey, publicKeyHex);
  }

  Future<String?> loadPublicKey() async {
    final prefs = await _prefs;
    return prefs.getString(AppConstants.prefsPublicKeyKey);
  }

  Future<void> saveLoginMethod(LoginMethod method) async {
    final prefs = await _prefs;
    await prefs.setString(AppConstants.prefsLoginMethodKey, method.name);
  }

  Future<LoginMethod?> loadLoginMethod() async {
    final prefs = await _prefs;
    final raw = prefs.getString(AppConstants.prefsLoginMethodKey);
    if (raw == null) return null;
    try {
      return LoginMethod.values.byName(raw);
    } on ArgumentError {
      return null;
    }
  }

  // ---------------------------------------------------------------------
  // Onboarding completion flag. Kept separate from the account so a user can
  // finish in local-only mode and a successful login cannot skip relay setup.
  // ---------------------------------------------------------------------

  Future<bool> hasEntered() async {
    final prefs = await _prefs;
    return prefs.getBool(AppConstants.prefsEnteredKey) ?? false;
  }

  Future<void> setEntered() async {
    developer.log(
      'LocalStorageService.setEntered called',
      name: 'LocalStorageService',
    );
    final prefs = await _prefs;
    await prefs.setBool(AppConstants.prefsEnteredKey, true);
  }

  /// Whether the first-run "import from another calendar" offer has already
  /// been considered. See [AppConstants.prefsImportOfferSeenKey].
  Future<bool> hasSeenImportOffer() async {
    final prefs = await _prefs;
    return prefs.getBool(AppConstants.prefsImportOfferSeenKey) ?? false;
  }

  Future<void> markImportOfferSeen() async {
    final prefs = await _prefs;
    await prefs.setBool(AppConstants.prefsImportOfferSeenKey, true);
  }

  // ---------------------------------------------------------------------
  // App settings (relays, home relay, timezone, notifications toggle).
  // ---------------------------------------------------------------------

  Future<AppSettings> loadSettings() async {
    developer.log(
      'LocalStorageService.loadSettings called',
      name: 'LocalStorageService',
    );
    final prefs = await _prefs;
    final rawRelays = prefs.getString(AppConstants.prefsRelaysKey);
    // Before relay selection existed, a missing preference meant the two
    // built-in defaults. Preserve that behavior for upgraded installations,
    // while a genuinely fresh onboarding starts with no implicit selection.
    final relays = rawRelays == null && await hasEntered()
        ? AppConstants.defaultRelays
        : _decodeRelayUrls(rawRelays);
    return AppSettings(
      relays: relays,
      homeRelayUrl: prefs.getString(AppConstants.prefsHomeRelayKey),
      timezone: prefs.getString(AppConstants.prefsTimezoneKey),
      notificationsEnabled:
          prefs.getBool(AppConstants.prefsNotificationsEnabledKey) ?? true,
      locale: prefs.getString(AppConstants.prefsLocaleKey),
      accent: prefs.getString(AppConstants.prefsAccentKey),
    );
  }

  /// Upper bound on the relay list. Redundancy across a handful of relays is
  /// the point; dozens is not redundancy, it is an amplifier — every publish
  /// fans out to all of them, and every one learns the account's pubkey and
  /// the device's IP address. The cap is enforced on *read* as well as write
  /// because SharedPreferences is a plain file: a backup/restore tool, or
  /// anything with access to app storage, can put whatever it likes in there.
  static const int maxRelays = 16;

  /// Preferences can outlive several app versions and may be edited by
  /// backup/restore tools. Treat a malformed relay value as an empty choice
  /// instead of making the entire Settings provider (and sync) fail to load.
  List<String> _decodeRelayUrls(String? raw) {
    if (raw == null) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      final relays = <String>{};
      for (final value in decoded) {
        if (value is! String) continue;
        final normalized = normalizeRelayUrl(value);
        if (normalized != null) relays.add(normalized);
        if (relays.length >= maxRelays) break;
      }
      return relays.toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  Future<void> saveSettings(AppSettings settings) async {
    developer.log(
      'LocalStorageService.saveSettings called',
      name: 'LocalStorageService',
    );
    final prefs = await _prefs;
    await prefs.setString(
      AppConstants.prefsRelaysKey,
      jsonEncode(settings.relays.take(maxRelays).toList(growable: false)),
    );
    final home = settings.homeRelayUrl;
    if (home == null || home.isEmpty) {
      await prefs.remove(AppConstants.prefsHomeRelayKey);
    } else {
      await prefs.setString(AppConstants.prefsHomeRelayKey, home);
    }
    final tz = settings.timezone;
    if (tz == null || tz.isEmpty) {
      await prefs.remove(AppConstants.prefsTimezoneKey);
    } else {
      await prefs.setString(AppConstants.prefsTimezoneKey, tz);
    }
    await prefs.setBool(
      AppConstants.prefsNotificationsEnabledKey,
      settings.notificationsEnabled,
    );
    final locale = settings.locale;
    if (locale == null || locale.isEmpty) {
      await prefs.remove(AppConstants.prefsLocaleKey);
    } else {
      await prefs.setString(AppConstants.prefsLocaleKey, locale);
    }
    final accent = settings.accent;
    if (accent == null || accent.isEmpty) {
      await prefs.remove(AppConstants.prefsAccentKey);
    } else {
      await prefs.setString(AppConstants.prefsAccentKey, accent);
    }
  }

  // ---------------------------------------------------------------------
  // Scheduled-notification bookkeeping (SharedPreferences).
  //
  // [NotificationService] schedules one OS notification per (occurrence,
  // reminder), so an event owns a varying set of ids. Persisting the exact set
  // — rather than deriving ids from a hash of the event id — is what makes
  // cancel-on-edit/delete reliable across app restarts and collision-free
  // between events.
  // ---------------------------------------------------------------------

  Future<Map<String, List<int>>> _loadNotificationIdMap() async {
    final prefs = await _prefs;
    final raw = prefs.getString(AppConstants.prefsNotificationIdsKey);
    if (raw == null) return {};
    try {
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      return decoded.map(
        (k, v) => MapEntry(k, (v as List<dynamic>).cast<int>()),
      );
    } catch (_) {
      return {};
    }
  }

  Future<void> _saveNotificationIdMap(Map<String, List<int>> map) async {
    final prefs = await _prefs;
    await prefs.setString(
      AppConstants.prefsNotificationIdsKey,
      jsonEncode(map),
    );
  }

  /// The notification ids currently scheduled for [eventId] (empty if none).
  Future<List<int>> loadNotificationIds(String eventId) async {
    return (await _loadNotificationIdMap())[eventId] ?? const [];
  }

  Future<void> saveNotificationIds(String eventId, List<int> ids) async {
    final map = await _loadNotificationIdMap();
    if (ids.isEmpty) {
      map.remove(eventId);
    } else {
      map[eventId] = ids;
    }
    await _saveNotificationIdMap(map);
  }

  Future<void> clearNotificationIds(String eventId) =>
      saveNotificationIds(eventId, const []);

  /// Every scheduled id across all events — used to cancel everything when the
  /// reminders toggle is switched off.
  Future<List<int>> loadAllNotificationIds() async {
    final map = await _loadNotificationIdMap();
    return [for (final ids in map.values) ...ids];
  }

  Future<void> clearAllNotificationIds() async {
    final prefs = await _prefs;
    await prefs.remove(AppConstants.prefsNotificationIdsKey);
  }

  /// Allocates [count] fresh, never-before-used notification ids. Wraps well
  /// below 2^31 so the ids stay valid Android request codes.
  Future<List<int>> allocateNotificationIds(int count) async {
    final prefs = await _prefs;
    final next = prefs.getInt(AppConstants.prefsNotificationNextIdKey) ?? 1;
    final ids = [for (var i = 0; i < count; i++) (next + i) % 0x7FFFFFF];
    await prefs.setInt(
      AppConstants.prefsNotificationNextIdKey,
      (next + count) % 0x7FFFFFF,
    );
    return ids;
  }
}
