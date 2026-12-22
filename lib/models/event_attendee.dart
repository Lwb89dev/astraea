import '../utils/formatter.dart';

/// Invitation status for a single event attendee.
enum AttendeeStatus {
  invited,
  accepted,
  declined;

  static AttendeeStatus fromJson(String? raw) {
    return switch (raw) {
      'accepted' => AttendeeStatus.accepted,
      'declined' => AttendeeStatus.declined,
      _ => AttendeeStatus.invited,
    };
  }
}

/// One person invited to an event, keyed by their 64-char hex Nostr pubkey.
///
/// Stored inside the event's encrypted local/synced payload so attendee lists
/// remain private to the calendar owner (never exposed in cleartext tags on
/// the event itself).
class EventAttendee {
  const EventAttendee({
    required this.pubkeyHex,
    required this.npub,
    this.displayName,
    this.nip05,
    this.picture,
    this.status = AttendeeStatus.invited,
    this.inviteSentAt,
  });

  final String pubkeyHex;
  final String npub;
  final String? displayName;
  final String? nip05;
  final String? picture;
  final AttendeeStatus status;

  /// When the encrypted ADR-007 invite was last published to relays for this
  /// attendee, or `null` if it still needs to be sent.
  final DateTime? inviteSentAt;

  /// Primary human-readable label: display name → NIP-05 → truncated npub.
  String get bestLabel {
    final name = displayName?.trim();
    if (name != null && name.isNotEmpty) return name;
    final id = nip05?.trim();
    if (id != null && id.isNotEmpty) return id;
    return Formatter.truncateKey(npub.isNotEmpty ? npub : pubkeyHex);
  }

  /// Secondary identifier line showing NIP-05 (when distinct from [bestLabel])
  /// and/or truncated npub so the user can always verify the exact identity.
  String get secondaryLabel {
    final id = nip05?.trim();
    final shortNpub = Formatter.truncateKey(
      npub.isNotEmpty ? npub : pubkeyHex,
      head: 10,
      tail: 6,
    );
    if (id != null && id.isNotEmpty && id != bestLabel) {
      return '$id · $shortNpub';
    }
    return shortNpub;
  }

  EventAttendee copyWith({
    String? displayName,
    String? nip05,
    String? picture,
    AttendeeStatus? status,
    DateTime? inviteSentAt,
  }) {
    return EventAttendee(
      pubkeyHex: pubkeyHex,
      npub: npub,
      displayName: displayName ?? this.displayName,
      nip05: nip05 ?? this.nip05,
      picture: picture ?? this.picture,
      status: status ?? this.status,
      inviteSentAt: inviteSentAt ?? this.inviteSentAt,
    );
  }

  Map<String, dynamic> toJson() => {
    'pubkeyHex': pubkeyHex,
    'npub': npub,
    if (displayName != null && displayName!.isNotEmpty)
      'displayName': displayName,
    if (nip05 != null && nip05!.isNotEmpty) 'nip05': nip05,
    if (picture != null && picture!.isNotEmpty) 'picture': picture,
    'status': status.name,
    if (inviteSentAt != null)
      'inviteSentAt': inviteSentAt!.toUtc().millisecondsSinceEpoch,
  };

  static EventAttendee? tryParse(dynamic raw) {
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    final pubkey = (map['pubkeyHex'] as String?)?.trim().toLowerCase() ?? '';
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(pubkey)) return null;
    final npub = (map['npub'] as String?)?.trim() ?? '';
    final rawSent = map['inviteSentAt'];
    DateTime? sentAt;
    if (rawSent is int) {
      sentAt = DateTime.fromMillisecondsSinceEpoch(rawSent, isUtc: true);
    } else if (rawSent is String) {
      sentAt = DateTime.tryParse(rawSent)?.toUtc();
    }
    return EventAttendee(
      pubkeyHex: pubkey,
      npub: npub,
      displayName: map['displayName'] as String?,
      nip05: map['nip05'] as String?,
      picture: map['picture'] as String?,
      status: AttendeeStatus.fromJson(map['status'] as String?),
      inviteSentAt: sentAt,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is EventAttendee &&
          pubkeyHex == other.pubkeyHex &&
          npub == other.npub &&
          displayName == other.displayName &&
          nip05 == other.nip05 &&
          picture == other.picture &&
          status == other.status &&
          inviteSentAt == other.inviteSentAt;

  @override
  int get hashCode => Object.hash(
    pubkeyHex,
    npub,
    displayName,
    nip05,
    picture,
    status,
    inviteSentAt,
  );
}
