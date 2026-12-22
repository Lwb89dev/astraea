/// App-wide constants shared across services/providers/UI.
class AppConstants {
  AppConstants._();

  static const String appName = 'Echoes Calendar';

  // ---------------------------------------------------------------------
  // Nostr event kinds
  // ---------------------------------------------------------------------

  /// Nostr kind used for encrypted calendar events. 30078 = "Application-
  /// specific Data" (parameterized replaceable event, NIP-78): the relay
  /// keeps only the latest version per `d` tag, so updating an event =
  /// republishing the same `d` tag. Each Astraea event JSON is NIP-44
  /// self-encrypted (conversation key with the user's own keypair) before
  /// being placed in `content`.
  static const int calendarEventKind = 30078;

  /// Formstr Calendar (calendar.formstr.app) private calendar list kind
  /// (parameterized replaceable, NIP-44 self-encrypted tag list holding
  /// `["a", "<kind>:<pubkey>:<dTag>", "<relayUrl>", "<viewKeyNsec>"]` refs).
  static const int formstrCalendarListKind = 32123;

  /// Formstr Calendar private calendar event kind (parameterized replaceable,
  /// NIP-44 self-encrypted with the per-event `viewKey` carried in kind 32123).
  static const int formstrPrivateEventKind = 32678;

  /// Standard NIP-52 public calendar event kinds (date-based and time-based).
  /// Read-only on pull so Echoes Calendar never leaks private events in clear.
  static const int nip52DateEventKind = 31922;
  static const int nip52TimeEventKind = 31923;

  /// NIP-02 contact list (follows) kind, used to surface followed contacts
  /// first when searching for someone to invite to an event.
  static const int contactListKind = 3;

  /// NIP-09 event deletion request kind, used to retract a calendar event
  /// from the relays. Relays may ignore deletion requests, so deletion is
  /// also tracked with a local `deleted` flag (see [CalendarSyncService]).
  static const int deletionEventKind = 5;

  /// The `d`-tag prefix that scopes our parameterized replaceable events to
  /// Astraea, so the sync REQ can filter to just this app's data
  /// (`#d` values starting with this) and ignore other kind-30078 apps
  /// sharing the same keypair. Full tag remains `epochs:<event-uuid>` for
  /// wire compatibility with calendars created before the Astraea rename.
  static const String dTagPrefix = 'epochs:';

  /// `d`-tag prefix for ADR-007 encrypted event invites (`kind: 30078`,
  /// `p`-tagged to the invitee, NIP-44 encrypted to the invitee's pubkey).
  static const String inviteDTagPrefix = 'astraea-invite:v1:';

  // ---------------------------------------------------------------------
  // Default relays
  // ---------------------------------------------------------------------

  /// The implicit relay set for installations that chose relays before this
  /// list existed (see [LocalStorageService.loadSettings]) — must stay
  /// exactly what it always was, or an in-place app update would silently
  /// start talking to relay operators the user never actually chose.
  static const List<String> defaultRelays = [
    'wss://nos.lol',
    'wss://relay.damus.io',
  ];

  /// Public relays suggested during onboarding and in Settings. They are
  /// deliberately not selected on the user's behalf — each is only added if
  /// the user taps it — since choosing a relay reveals the user's IP address
  /// and Nostr public key to its operator. A longer list than
  /// [defaultRelays] on purpose: redundancy against any one of them being
  /// slow or temporarily unreachable.
  static const List<String> suggestedRelays = [
    ...defaultRelays,
    'wss://relay.formstr.app',
    'wss://relay.primal.net',
    'wss://relay.nostr.band',
    'wss://nostr.mom',
    'wss://relay.snort.social',
  ];

  /// Well-known metadata-oriented relays always queried (in addition to the
  /// user's own) when fetching the account's public kind-0 profile. The user's
  /// relays are chosen for *event storage*: there's no reason to expect they
  /// also carry a profile that was very likely published by a different Nostr
  /// client to that client's own defaults.
  static const List<String> profileMetadataFallbackRelayUrls = [
    'wss://relay.damus.io',
    'wss://nos.lol',
    'wss://purplepag.es',
  ];

  /// Public Nostr relays that implement NIP-50 (`search` filter on `kind: 0`
  /// profiles) for finding invitees by username or NIP-05 handle.
  static const List<String> nip50SearchRelayUrls = [
    'wss://relay.nostr.band',
    'wss://search.nos.today',
    'wss://relay.primal.net',
  ];

  /// The developer's Lightning address, offered in Settings > Support.
  static const String lightningAddress = 'lwb89@blink.sv';

  /// Public Nominatim search endpoint. The geocoding service takes this as
  /// its default and accepts another HTTPS URI in its constructor.
  static const String nominatimSearchUrl =
      'https://nominatim.openstreetmap.org/search';

  /// Identifying agent required by the public Nominatim usage policy.
  static const String geocoderUserAgent =
      'EchoesCalendar/1.3.0 (+https://github.com/Lwb89dev/astraea)';

  // ---------------------------------------------------------------------
  // SharedPreferences keys (non-sensitive settings)
  // ---------------------------------------------------------------------

  // These persisted values intentionally retain their historical `epochs.*`
  // names. Renaming them would log users out and hide local calendars after an
  // in-place app update.
  static const String prefsRelaysKey = 'epochs.relays';
  static const String prefsHomeRelayKey = 'epochs.home_relay';
  static const String prefsPublicKeyKey = 'epochs.pubkey';
  static const String prefsLoginMethodKey = 'epochs.login_method';
  static const String prefsTimezoneKey = 'epochs.timezone';
  static const String prefsNotificationsEnabledKey =
      'epochs.notifications_enabled';

  /// IETF BCP-47 tag ("it", "pt-BR" is not used here — the supported set is
  /// flat language codes, see AppLocalizations.supportedLocales). Null/absent
  /// means "follow the system language".
  static const String prefsLocaleKey = 'astraea.locale';

  /// [AppAccent.prefsValue]. Null/absent means the default (Bitcoin orange).
  static const String prefsAccentKey = 'astraea.accent';

  /// Last-fetched profile metadata (name/avatar URL) for the signed-in
  /// account, so Settings shows something immediately on launch instead of a
  /// blank state while [ProfileNotifier] re-fetches from the relays.
  static const String prefsProfileCacheKey = 'epochs.profile_cache';

  /// Set once first-run onboarding is complete. The historical key name is
  /// retained so upgrades do not show onboarding again to existing users.
  static const String prefsEnteredKey = 'epochs.entered';

  /// Set once the "coming from another calendar?" offer has been considered
  /// (shown, or skipped because the calendar already had events), so it is
  /// never offered twice.
  static const String prefsImportOfferSeenKey = 'astraea.import_offer_seen';

  /// Maps an event id to the OS notification ids currently scheduled for it,
  /// so they can be cancelled exactly (across app restarts) when the event is
  /// edited or deleted — deriving ids from a hash of the event id instead
  /// would risk collisions between events.
  static const String prefsNotificationIdsKey = 'epochs.notification_ids';

  /// Monotonic allocator for the ids above.
  static const String prefsNotificationNextIdKey =
      'epochs.notification_next_id';

  /// flutter_secure_storage key for the account private key (nsec/hex).
  /// The legacy value is part of the on-device data migration contract.
  static const String secureStoragePrivateKeyKey = 'epochs.privkey';

  /// flutter_secure_storage key for the NIP-46 remote-signer session JSON
  /// (ephemeral client key + bunker secret + signer/relay coordinates). It is
  /// secret material — the client key authorizes this device against the
  /// user's signer — so it lives beside the private key, never in
  /// SharedPreferences.
  static const String secureStorageRemoteSignerKey = 'astraea.nip46_session';

  /// Name of the Hive box that holds the calendar events. Kept stable across
  /// the Astraea rename so existing calendars remain available.
  static const String eventsBoxName = 'epochs_events';

  // ---------------------------------------------------------------------
  // Notifications
  // ---------------------------------------------------------------------

  /// Android notification channel for scheduled event reminders. Channel IDs
  /// are immutable on Android, so this historical id must remain stable.
  static const String reminderChannelId = 'epochs.reminders';
  static const String reminderChannelName = 'Event reminders';
  static const String reminderChannelDescription =
      'Scheduled reminders for your upcoming calendar events.';

  // ---------------------------------------------------------------------
  // Sync
  // ---------------------------------------------------------------------

  /// Upper bound on how long a REQ waits for stored events before the
  /// relay's EOSE ("end of stored events"), after which we treat the
  /// initial fetch as complete even if a slow relay never sent EOSE.
  static const Duration syncEoseTimeout = Duration(seconds: 10);

  /// Shorter timeout for interactive Nostr profile / NIP-50 searches so typing
  /// a username in the invite picker stays responsive even if one relay stalls.
  static const Duration personSearchTimeout = Duration(seconds: 4);

  /// Upper bound on how long we wait for a NIP-46 remote signer to answer one
  /// request. Generous on purpose: a bunker typically has to wake the user's
  /// phone and show an approval prompt. Without it a silent signer would hang
  /// the calling screen indefinitely.
  static const Duration remoteSignerRequestTimeout = Duration(seconds: 90);

  /// Upper bound on how long we wait for Amber to respond to a request
  /// (get_public_key, sign_event, nip44_*). `amberflutter`'s Android side
  /// only resolves the method channel on RESULT_OK: if the user cancels in
  /// Amber it never resolves or rejects, so this timeout is our only way to
  /// recover from a hung request (same rationale as Echoes).
  static const Duration amberInteractionTimeout = Duration(seconds: 60);
}
