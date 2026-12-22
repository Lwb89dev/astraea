import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'package:http/http.dart' as http;

import '../models/event_attendee.dart';
import '../models/profile.dart';
import '../utils/formatter.dart';
import 'nostr_service.dart';

/// How a candidate was discovered in [NostrPersonSearchService.search].
enum PersonLookupSource { directKey, nip05, contact, networkSearch }

/// One person returned by [NostrPersonSearchService.search], ready to be
/// previewed and added as an [EventAttendee].
class NostrPersonCandidate {
  const NostrPersonCandidate({
    required this.pubkeyHex,
    required this.npub,
    this.displayName,
    this.name,
    this.nip05,
    this.picture,
    required this.source,
    this.isContact = false,
    this.nip05Verified = false,
  });

  final String pubkeyHex;
  final String npub;
  final String? displayName;
  final String? name;
  final String? nip05;
  final String? picture;
  final PersonLookupSource source;
  final bool isContact;
  final bool nip05Verified;

  String get bestLabel {
    final dn = displayName?.trim();
    if (dn != null && dn.isNotEmpty) return dn;
    final n = name?.trim();
    if (n != null && n.isNotEmpty) return n;
    final id = nip05?.trim();
    if (id != null && id.isNotEmpty) return id;
    return Formatter.truncateKey(npub.isNotEmpty ? npub : pubkeyHex);
  }

  EventAttendee toAttendee() => EventAttendee(
    pubkeyHex: pubkeyHex,
    npub: npub,
    displayName: displayName?.trim().isNotEmpty == true
        ? displayName!.trim()
        : (name?.trim().isNotEmpty == true ? name!.trim() : null),
    nip05: nip05?.trim().isNotEmpty == true ? nip05!.trim() : null,
    picture: picture?.trim().isNotEmpty == true ? picture!.trim() : null,
  );
}

/// Resolves and searches for Nostr people by:
///  1. Direct `npub1…` (with or without `nostr:` prefix) or 64-char hex pubkey.
///  2. Direct NIP-05 identifier (`name@domain`) via HTTPS `.well-known/nostr.json`
///     (SSRF-hardened: HTTPS only, redirects disabled, bounded body & timeout).
///  3. Username / handle / partial NIP-05 across the signed-in user's NIP-02
///     contact list (`kind: 3` → `kind: 0`, cached per session) AND NIP-50
///     Nostr network search relays (`kind: 0` with `search` filter).
class NostrPersonSearchService {
  NostrPersonSearchService({
    required NostrService nostrService,
    http.Client? httpClient,
  }) : _nostr = nostrService,
       _http = httpClient ?? http.Client();

  final NostrService _nostr;
  final http.Client _http;

  static const int _maxNip05BodyBytes = 64 * 1024;
  static const Duration _nip05Timeout = Duration(seconds: 8);
  static const Duration _contactsCacheTtl = Duration(minutes: 10);
  static const int _maxResults = 15;

  static final RegExp _hex64 = RegExp(r'^[0-9a-f]{64}$');
  static final RegExp _nip05Local = RegExp(r'^[a-zA-Z0-9._-]+$');
  static final RegExp _dnsLabel = RegExp(
    r'^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$',
  );
  static final RegExp _ipv4Literal = RegExp(r'^\d{1,3}(?:\.\d{1,3}){3}$');

  String? _cachedContactsOwner;
  DateTime? _cachedContactsAt;
  List<NostrProfile> _cachedContacts = const [];

  /// Resolves a direct `npub1…` (or `nostr:npub1…`) or 64-char hex public key
  /// locally without touching the network. Returns `null` if [raw] is not a
  /// valid direct key.
  ({String pubkeyHex, String npub})? resolveDirectKey(String raw) {
    var trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.toLowerCase().startsWith('nostr:')) {
      trimmed = trimmed.substring(6).trim();
    }
    if (trimmed.toLowerCase().startsWith('npub1')) {
      final hex = _nostr.decodeNpubToHex(trimmed);
      if (hex == null) return null;
      return (pubkeyHex: hex, npub: _nostr.publicKeyToNpub(hex));
    }
    final lower = trimmed.toLowerCase();
    if (_hex64.hasMatch(lower)) {
      return (pubkeyHex: lower, npub: _nostr.publicKeyToNpub(lower));
    }
    return null;
  }

  /// Parses and validates a NIP-05 identifier (`local@domain`). Rejects IP
  /// literals, `localhost`, `.local`/`.internal` hosts, ports, paths, and
  /// malformed characters before any network call is attempted.
  static ({String local, String domain})? parseNip05Shape(String raw) {
    final trimmed = raw.trim();
    final at = trimmed.indexOf('@');
    if (at <= 0 || at != trimmed.lastIndexOf('@') || at >= trimmed.length - 1) {
      return null;
    }
    final local = trimmed.substring(0, at);
    final domain = trimmed.substring(at + 1).toLowerCase();
    if (!_nip05Local.hasMatch(local)) return null;
    if (domain.length > 253 ||
        domain.contains('/') ||
        domain.contains(':') ||
        domain.contains('?') ||
        domain.contains('#') ||
        !domain.contains('.')) {
      return null;
    }
    if (domain == 'localhost' ||
        domain.endsWith('.localhost') ||
        domain.endsWith('.local') ||
        domain.endsWith('.internal') ||
        _ipv4Literal.hasMatch(domain)) {
      return null;
    }
    final labels = domain.split('.');
    if (labels.length < 2 || labels.any((l) => !_dnsLabel.hasMatch(l))) {
      return null;
    }
    // Reject all-numeric TLDs (e.g. obfuscated IPs).
    if (RegExp(r'^\d+$').hasMatch(labels.last)) return null;
    return (local: local, domain: domain);
  }

  /// Resolves a validated NIP-05 identifier via
  /// `https://<domain>/.well-known/nostr.json?name=<local>`.
  ///
  /// SSRF-hardened: HTTPS only, redirects disabled, 8s timeout, and streamed
  /// response capped at 64 KiB. Returns `null` if invalid or not found.
  Future<({String pubkeyHex, String nip05})?> resolveNip05(
    String identifier,
  ) async {
    final shape = parseNip05Shape(identifier);
    if (shape == null) return null;

    final uri = Uri(
      scheme: 'https',
      host: shape.domain,
      path: '/.well-known/nostr.json',
      queryParameters: {'name': shape.local},
    );

    try {
      final request = http.Request('GET', uri)
        ..followRedirects = false
        ..headers['Accept'] = 'application/json';
      final response = await _http.send(request).timeout(_nip05Timeout);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return null;
      }

      final bytes = await _readBoundedBytes(
        response.stream,
        _maxNip05BodyBytes,
      ).timeout(_nip05Timeout);
      if (bytes == null) return null;

      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map<String, dynamic>) return null;
      final names = decoded['names'];
      if (names is! Map) return null;

      String? rawPubkey;
      final exact = names[shape.local];
      if (exact is String) {
        rawPubkey = exact;
      } else {
        final lowerLocal = shape.local.toLowerCase();
        for (final entry in names.entries) {
          if (entry.key.toString().toLowerCase() == lowerLocal &&
              entry.value is String) {
            rawPubkey = entry.value as String;
            break;
          }
        }
      }
      if (rawPubkey == null) return null;
      final pubkeyHex = rawPubkey.trim().toLowerCase();
      if (!_hex64.hasMatch(pubkeyHex)) return null;

      final canonicalNip05 = '${shape.local}@${shape.domain}';
      return (pubkeyHex: pubkeyHex, nip05: canonicalNip05);
    } catch (e) {
      developer.log(
        'NIP-05 lookup failed: $e',
        name: 'NostrPersonSearchService',
      );
      return null;
    }
  }

  /// Searches the Nostr network for people matching [rawQuery].
  ///
  /// Accepts:
  ///  - `npub1…` / `nostr:npub1…` / 64-char hex pubkey
  ///  - `name@domain` NIP-05 identifier
  ///  - username / display name / partial NIP-05 (2+ characters)
  Future<List<NostrPersonCandidate>> search(
    String rawQuery, {
    String? currentUserPubkeyHex,
    List<String> relayUrls = const [],
  }) async {
    final trimmed = rawQuery.trim();
    if (trimmed.isEmpty) return const [];

    // 1. Direct npub / hex key: instant local decode + best-effort profile fetch.
    final direct = resolveDirectKey(trimmed);
    if (direct != null) {
      NostrProfile? profile;
      try {
        profile = await _nostr.fetchProfileMetadata(
          publicKeyHex: direct.pubkeyHex,
          relayUrls: relayUrls,
        );
      } catch (_) {}
      return [
        NostrPersonCandidate(
          pubkeyHex: direct.pubkeyHex,
          npub: direct.npub,
          displayName: profile?.displayName,
          name: profile?.name,
          nip05: profile?.nip05,
          picture: profile?.picture,
          source: PersonLookupSource.directKey,
        ),
      ];
    }

    // 2. Direct NIP-05 identifier (`name@domain.tld`).
    final nip05Shape = parseNip05Shape(trimmed);
    if (nip05Shape != null) {
      final resolved = await resolveNip05(trimmed);
      if (resolved != null) {
        NostrProfile? profile;
        try {
          profile = await _nostr.fetchProfileMetadata(
            publicKeyHex: resolved.pubkeyHex,
            relayUrls: relayUrls,
          );
        } catch (_) {}
        return [
          NostrPersonCandidate(
            pubkeyHex: resolved.pubkeyHex,
            npub: _nostr.publicKeyToNpub(resolved.pubkeyHex),
            displayName: profile?.displayName,
            name: profile?.name,
            nip05: resolved.nip05,
            picture: profile?.picture,
            source: PersonLookupSource.nip05,
            nip05Verified: true,
          ),
        ];
      }
      // Fall through to relay search if the domain lookup didn't resolve
      // (e.g. user typed a NIP-05 whose server is temporarily down or partial).
    }

    // 3. Username / handle / partial NIP-05 search.
    final cleanQuery = trimmed.startsWith('@')
        ? trimmed.substring(1).trim()
        : trimmed;
    if (cleanQuery.length < 2) return const [];

    final contactsFuture = _searchContacts(
      cleanQuery,
      currentUserPubkeyHex: currentUserPubkeyHex,
      relayUrls: relayUrls,
    );
    final networkFuture = _searchNetworkNip50(cleanQuery, relayUrls: relayUrls);

    final results = await Future.wait([contactsFuture, networkFuture]);
    final contactMatches = results[0];
    final networkMatches = results[1];

    final byPubkey = <String, NostrPersonCandidate>{};
    for (final profile in contactMatches) {
      final hex = profile.publicKeyHex.toLowerCase();
      byPubkey[hex] = NostrPersonCandidate(
        pubkeyHex: hex,
        npub: _nostr.publicKeyToNpub(hex),
        displayName: profile.displayName,
        name: profile.name,
        nip05: profile.nip05,
        picture: profile.picture,
        source: PersonLookupSource.contact,
        isContact: true,
      );
    }
    for (final profile in networkMatches) {
      final hex = profile.publicKeyHex.toLowerCase();
      final existing = byPubkey[hex];
      if (existing != null) {
        // Keep the contact badge while filling in any missing metadata fields.
        byPubkey[hex] = NostrPersonCandidate(
          pubkeyHex: hex,
          npub: existing.npub,
          displayName: existing.displayName ?? profile.displayName,
          name: existing.name ?? profile.name,
          nip05: existing.nip05 ?? profile.nip05,
          picture: existing.picture ?? profile.picture,
          source: PersonLookupSource.contact,
          isContact: true,
        );
      } else {
        byPubkey[hex] = NostrPersonCandidate(
          pubkeyHex: hex,
          npub: _nostr.publicKeyToNpub(hex),
          displayName: profile.displayName,
          name: profile.name,
          nip05: profile.nip05,
          picture: profile.picture,
          source: PersonLookupSource.networkSearch,
        );
      }
    }

    final lowerQuery = cleanQuery.toLowerCase();
    final ranked = byPubkey.values.toList()
      ..sort((a, b) => _score(b, lowerQuery).compareTo(_score(a, lowerQuery)));
    return ranked.take(_maxResults).toList(growable: false);
  }

  /// Clears the in-memory contacts cache (for account sign-out / switch).
  void clearCache() {
    _cachedContactsOwner = null;
    _cachedContactsAt = null;
    _cachedContacts = const [];
  }

  Future<List<NostrProfile>> _searchContacts(
    String query, {
    required String? currentUserPubkeyHex,
    required List<String> relayUrls,
  }) async {
    if (currentUserPubkeyHex == null || currentUserPubkeyHex.isEmpty) {
      return const [];
    }
    try {
      final contacts = await _loadContacts(currentUserPubkeyHex, relayUrls);
      final q = query.toLowerCase();
      return contacts.where((p) => _matchesQuery(p, q)).toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  Future<List<NostrProfile>> _loadContacts(
    String ownerPubkeyHex,
    List<String> relayUrls,
  ) async {
    final now = DateTime.now();
    if (_cachedContactsOwner == ownerPubkeyHex &&
        _cachedContactsAt != null &&
        now.difference(_cachedContactsAt!) < _contactsCacheTtl) {
      return _cachedContacts;
    }
    final pubkeys = await _nostr.fetchContactPubkeys(
      publicKeyHex: ownerPubkeyHex,
      relayUrls: relayUrls,
    );
    if (pubkeys.isEmpty) {
      _cachedContactsOwner = ownerPubkeyHex;
      _cachedContactsAt = now;
      _cachedContacts = const [];
      return const [];
    }
    final profiles = await _nostr.fetchProfilesMetadata(
      pubkeysHex: pubkeys,
      relayUrls: relayUrls,
    );
    _cachedContactsOwner = ownerPubkeyHex;
    _cachedContactsAt = now;
    _cachedContacts = profiles.values.toList(growable: false);
    return _cachedContacts;
  }

  Future<List<NostrProfile>> _searchNetworkNip50(
    String query, {
    required List<String> relayUrls,
  }) async {
    try {
      return await _nostr.searchProfilesNip50(
        query: query,
        relayUrls: relayUrls,
      );
    } catch (_) {
      return const [];
    }
  }

  /// Reads at most [maxBytes] from [stream], cancelling immediately if the
  /// server exceeds the cap. Returns `null` if the cap is exceeded.
  static Future<List<int>?> _readBoundedBytes(
    Stream<List<int>> stream,
    int maxBytes,
  ) {
    final completer = Completer<List<int>?>();
    final bytes = <int>[];
    late final StreamSubscription<List<int>> sub;
    sub = stream.listen(
      (chunk) {
        if (bytes.length + chunk.length > maxBytes) {
          unawaited(sub.cancel());
          if (!completer.isCompleted) completer.complete(null);
          return;
        }
        bytes.addAll(chunk);
      },
      onDone: () {
        if (!completer.isCompleted) completer.complete(bytes);
      },
      onError: (Object error, StackTrace stack) {
        if (!completer.isCompleted) completer.completeError(error, stack);
      },
      cancelOnError: true,
    );
    return completer.future;
  }

  static bool _matchesQuery(NostrProfile profile, String lowerQuery) {
    bool contains(String? field) =>
        field != null && field.toLowerCase().contains(lowerQuery);
    return contains(profile.displayName) ||
        contains(profile.name) ||
        contains(profile.nip05);
  }

  static int _score(NostrPersonCandidate c, String lowerQuery) {
    var score = 0;
    if (c.isContact) score += 200;
    if (c.nip05Verified) score += 300;
    final nip05 = c.nip05?.trim().toLowerCase() ?? '';
    final name = c.name?.trim().toLowerCase() ?? '';
    final displayName = c.displayName?.trim().toLowerCase() ?? '';
    final nip05Local = nip05.contains('@') ? nip05.split('@').first : '';

    if (nip05 == lowerQuery ||
        name == lowerQuery ||
        displayName == lowerQuery ||
        nip05Local == lowerQuery) {
      score += 120;
    } else if (name.startsWith(lowerQuery) ||
        displayName.startsWith(lowerQuery) ||
        nip05.startsWith(lowerQuery)) {
      score += 60;
    } else if (name.contains(lowerQuery) ||
        displayName.contains(lowerQuery) ||
        nip05.contains(lowerQuery)) {
      score += 20;
    }
    if (nip05.isNotEmpty) score += 10;
    return score;
  }
}
