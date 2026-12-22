import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/app_localizations.dart';
import '../../models/event_attendee.dart';
import '../../providers/auth_provider.dart';
import '../../providers/service_providers.dart';
import '../../providers/settings_provider.dart';
import '../../services/nostr_person_search_service.dart';
import '../../utils/formatter.dart';
import '../../widgets/astraea_ui.dart';

/// Editor section for managing an event's invited Nostr attendees. Works for
/// both brand-new and existing events: people are added to the event draft and
/// encrypted ADR-007 invites are published on save/sync.
class AttendeesEditorSection extends ConsumerWidget {
  const AttendeesEditorSection({
    super.key,
    required this.attendees,
    required this.onAdd,
    required this.onRemove,
  });

  final List<EventAttendee> attendees;
  final ValueChanged<EventAttendee> onAdd;
  final ValueChanged<EventAttendee> onRemove;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return AstraeaSection(
      title: l10n.inviteSectionTitle,
      child: AstraeaGlassSurface(
        padding: const EdgeInsets.all(12),
        shadow: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (attendees.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 2, 4, 10),
                child: Text(
                  l10n.noAttendeesYet,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              )
            else
              Column(
                children: [
                  for (var i = 0; i < attendees.length; i++) ...[
                    if (i > 0) const Divider(height: 1),
                    _AttendeeRow(
                      attendee: attendees[i],
                      onRemove: () => onRemove(attendees[i]),
                    ),
                  ],
                  const SizedBox(height: 8),
                ],
              ),
            ActionChip(
              avatar: const Icon(Icons.person_add_alt_1_rounded, size: 18),
              label: Text(l10n.inviteButtonLabel),
              onPressed: () async {
                final picked = await showAttendeeSearchSheet(
                  context: context,
                  existingPubkeys: attendees.map((a) => a.pubkeyHex).toSet(),
                );
                if (picked != null) onAdd(picked);
              },
            ),
          ],
        ),
      ),
    );
  }
}

/// Read-only attendee list shown on [EventDetailsScreen].
class AttendeesDetailSection extends StatelessWidget {
  const AttendeesDetailSection({super.key, required this.attendees});

  final List<EventAttendee> attendees;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.group_outlined,
                size: 20,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 16),
              Text(
                l10n.inviteSectionTitle,
                style: theme.textTheme.titleSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          AstraeaGlassSurface(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            shadow: false,
            child: Column(
              children: [
                for (var i = 0; i < attendees.length; i++) ...[
                  if (i > 0) const Divider(height: 1),
                  _AttendeeRow(attendee: attendees[i]),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Opens a live Nostr search bottom sheet where the user can look up an
/// invitee by `npub`, hex public key, `name@domain` (NIP-05), or username.
Future<EventAttendee?> showAttendeeSearchSheet({
  required BuildContext context,
  Set<String> existingPubkeys = const {},
}) {
  return showModalBottomSheet<EventAttendee>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (_) => _AttendeeSearchSheet(existingPubkeys: existingPubkeys),
  );
}

class _AttendeeSearchSheet extends ConsumerStatefulWidget {
  const _AttendeeSearchSheet({required this.existingPubkeys});

  final Set<String> existingPubkeys;

  @override
  ConsumerState<_AttendeeSearchSheet> createState() =>
      _AttendeeSearchSheetState();
}

class _AttendeeSearchSheetState extends ConsumerState<_AttendeeSearchSheet> {
  final _controller = TextEditingController();
  Timer? _debounce;
  String _lastQuery = '';
  int _searchGeneration = 0;
  bool _searching = false;
  bool _hasSearched = false;
  String? _error;
  List<NostrPersonCandidate> _results = const [];

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onQueryChanged);
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _controller.removeListener(_onQueryChanged);
    _controller.dispose();
    super.dispose();
  }

  void _onQueryChanged() {
    final query = _controller.text.trim();
    if (query == _lastQuery) return;
    _lastQuery = query;
    _debounce?.cancel();
    if (query.isEmpty) {
      _searchGeneration++;
      setState(() {
        _searching = false;
        _hasSearched = false;
        _error = null;
        _results = const [];
      });
      return;
    }

    // Direct npub/hex keys resolve instantly without waiting on debounce.
    final searchService = ref.read(nostrPersonSearchServiceProvider);
    final isDirectKey = searchService.resolveDirectKey(query) != null;
    if (isDirectKey) {
      unawaited(_runSearch(query));
      return;
    }

    // Username / NIP-05 queries wait briefly so we don't fire a relay query
    // on every single keystroke.
    final clean = query.startsWith('@') ? query.substring(1).trim() : query;
    if (clean.length < 2) {
      setState(() {
        _searching = false;
        _hasSearched = false;
        _error = null;
        _results = const [];
      });
      return;
    }
    setState(() {
      _searching = true;
      _error = null;
    });
    _debounce = Timer(const Duration(milliseconds: 350), () {
      unawaited(_runSearch(query));
    });
  }

  Future<void> _runSearch(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return;
    final generation = ++_searchGeneration;
    setState(() {
      _searching = true;
      _error = null;
    });

    final user = ref.read(authProvider).value;
    final relays = ref.read(settingsProvider).value?.allSyncRelays ?? const [];
    final service = ref.read(nostrPersonSearchServiceProvider);

    try {
      final results = await service.search(
        trimmed,
        currentUserPubkeyHex: user?.publicKeyHex,
        relayUrls: relays,
      );
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        _searching = false;
        _hasSearched = true;
        _results = results;
      });
    } catch (e) {
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        _searching = false;
        _hasSearched = true;
        _error = e.toString();
        _results = const [];
      });
    }
  }

  Future<void> _selectCandidate(NostrPersonCandidate candidate) async {
    if (widget.existingPubkeys.contains(candidate.pubkeyHex)) return;
    final l10n = AppLocalizations.of(context);

    // NIP-05 mappings are controlled by the domain operator rather than
    // cryptographic proof of identity — confirm the resolved npub before
    // attaching the recipient.
    if (candidate.source == PersonLookupSource.nip05 &&
        candidate.nip05 != null) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(l10n.confirmNip05Title),
          content: Text(
            l10n.confirmNip05Body(
              candidate.nip05!,
              Formatter.truncateKey(candidate.npub, head: 14, tail: 8),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(l10n.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(l10n.inviteButtonLabel),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }

    if (!mounted) return;
    Navigator.of(context).pop(candidate.toAttendee());
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final viewInsets = MediaQuery.of(context).viewInsets;

    return Padding(
      padding: EdgeInsets.only(bottom: viewInsets.bottom),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.78,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 12, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      l10n.inviteDialogTitle,
                      style: theme.textTheme.titleLarge,
                    ),
                  ),
                  IconButton(
                    tooltip: l10n.cancel,
                    icon: const Icon(Icons.close_rounded),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: TextField(
                controller: _controller,
                autofocus: true,
                autocorrect: false,
                enableSuggestions: false,
                textInputAction: TextInputAction.search,
                onSubmitted: (value) {
                  _debounce?.cancel();
                  unawaited(_runSearch(value));
                },
                decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.search_rounded),
                  hintText: '@username, ${l10n.inviteDialogHint}',
                  suffixIcon: _controller.text.isEmpty
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.clear_rounded),
                          onPressed: () => _controller.clear(),
                        ),
                ),
              ),
            ),
            if (_searching)
              const Padding(
                padding: EdgeInsets.fromLTRB(20, 10, 20, 0),
                child: LinearProgressIndicator(),
              ),
            const SizedBox(height: 8),
            Flexible(child: _buildResultsBody(context, l10n, theme, scheme)),
          ],
        ),
      ),
    );
  }

  Widget _buildResultsBody(
    BuildContext context,
    AppLocalizations l10n,
    ThemeData theme,
    ColorScheme scheme,
  ) {
    if (_error != null) {
      return Padding(
        padding: const EdgeInsets.all(24),
        child: Text(
          l10n.resolvePersonFailed(_error!),
          style: theme.textTheme.bodyMedium?.copyWith(color: scheme.error),
          textAlign: TextAlign.center,
        ),
      );
    }
    if (_results.isEmpty) {
      if (_hasSearched && !_searching) {
        return Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            l10n.resolvePersonFailed(_controller.text.trim()),
            style: theme.textTheme.bodyMedium?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
            textAlign: TextAlign.center,
          ),
        );
      }
      return Padding(
        padding: const EdgeInsets.fromLTRB(24, 12, 24, 24),
        child: Text(
          l10n.inviteDialogHint,
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
          textAlign: TextAlign.center,
        ),
      );
    }

    return ListView.separated(
      shrinkWrap: true,
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
      itemCount: _results.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (context, index) {
        final candidate = _results[index];
        final alreadyAdded = widget.existingPubkeys.contains(
          candidate.pubkeyHex,
        );
        final shortNpub = Formatter.truncateKey(
          candidate.npub,
          head: 10,
          tail: 6,
        );
        final nip05 = candidate.nip05?.trim();
        final subtitleParts = <String>[
          if (nip05 != null && nip05.isNotEmpty && nip05 != candidate.bestLabel)
            nip05,
          shortNpub,
        ];

        return ListTile(
          enabled: !alreadyAdded,
          leading: _PersonAvatar(label: candidate.bestLabel),
          title: Row(
            children: [
              Flexible(
                child: Text(
                  candidate.bestLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (candidate.nip05Verified) ...[
                const SizedBox(width: 4),
                Icon(Icons.verified_rounded, size: 16, color: scheme.primary),
              ] else if (candidate.isContact) ...[
                const SizedBox(width: 4),
                Icon(
                  Icons.people_outline_rounded,
                  size: 16,
                  color: scheme.primary,
                ),
              ],
            ],
          ),
          subtitle: Text(
            subtitleParts.join(' · '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: Icon(
            alreadyAdded
                ? Icons.check_rounded
                : Icons.add_circle_outline_rounded,
            color: alreadyAdded ? scheme.onSurfaceVariant : scheme.primary,
          ),
          onTap: alreadyAdded ? null : () => _selectCandidate(candidate),
        );
      },
    );
  }
}

class _AttendeeRow extends StatelessWidget {
  const _AttendeeRow({required this.attendee, this.onRemove});

  final EventAttendee attendee;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    final (statusLabel, statusColor) = switch (attendee.status) {
      AttendeeStatus.accepted => (l10n.attendeeStatusAccepted, Colors.green),
      AttendeeStatus.declined => (l10n.attendeeStatusDeclined, scheme.error),
      AttendeeStatus.invited => (
        l10n.attendeeStatusInvited,
        scheme.onSurfaceVariant,
      ),
    };

    return ListTile(
      contentPadding: EdgeInsets.zero,
      dense: true,
      leading: _PersonAvatar(label: attendee.bestLabel),
      title: Text(
        attendee.bestLabel,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text(
        attendee.secondaryLabel,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AstraeaTokens.radiusLg),
              border: Border.all(color: statusColor.withValues(alpha: 0.6)),
            ),
            child: Text(
              statusLabel,
              style: theme.textTheme.labelSmall?.copyWith(color: statusColor),
            ),
          ),
          if (onRemove != null)
            IconButton(
              icon: const Icon(Icons.close_rounded, size: 18),
              tooltip: l10n.delete,
              onPressed: onRemove,
            ),
        ],
      ),
    );
  }
}

class _PersonAvatar extends StatelessWidget {
  const _PersonAvatar({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final trimmed = label.trim();
    final initial = trimmed.isEmpty
        ? '?'
        : trimmed.substring(0, 1).toUpperCase();
    return CircleAvatar(
      radius: 17,
      backgroundColor: scheme.primary.withValues(alpha: 0.14),
      foregroundColor: scheme.primary,
      child: Text(
        initial,
        style: Theme.of(context).textTheme.labelLarge?.copyWith(
          color: scheme.primary,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}
