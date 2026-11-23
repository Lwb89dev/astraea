import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:timezone/timezone.dart' as tz;

import '../l10n/app_localizations.dart';
import '../models/import_summary.dart';
import '../providers/events_provider.dart';
import '../providers/service_providers.dart';
import '../providers/settings_provider.dart';
import '../services/device_calendar_service.dart';
import '../services/local_storage_service.dart';
import '../widgets/astraea_ui.dart';

/// "Import from another calendar", the equivalent of the import step a new
/// browser offers: say where your events are now and bring them over.
///
/// Two sources. The calendars on the phone (Android: everything the installed
/// calendar apps keep in the system calendar) and a calendar file (`.ics`),
/// which every calendar app can export. Both end up in the same importer, so
/// they follow the same rules: times land at the right instant, importing
/// twice adds nothing twice, and anything already here is left as it is.
class ImportCalendarScreen extends ConsumerStatefulWidget {
  const ImportCalendarScreen({super.key});

  @override
  ConsumerState<ImportCalendarScreen> createState() =>
      _ImportCalendarScreenState();
}

enum _Stage { sources, calendars, working, done }

class _ImportCalendarScreenState extends ConsumerState<ImportCalendarScreen> {
  static const _maxFileBytes = 10 * 1024 * 1024;

  _Stage _stage = _Stage.sources;
  List<DeviceCalendar> _calendars = const [];
  final Set<String> _selected = {};
  ImportSummary _summary = const ImportSummary();
  bool _truncated = false;

  String get _timezone =>
      ref.read(settingsProvider).value?.timezone ?? tz.local.name;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return PopScope(
      // Leaving mid-import would orphan the work; let it finish.
      canPop: _stage != _Stage.working,
      child: Scaffold(
        appBar: AppBar(title: Text(l10n.importFromAnotherCalendar)),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: switch (_stage) {
                _Stage.sources => _buildSources(context),
                _Stage.calendars => _buildCalendars(context),
                _Stage.working => _buildWorking(context),
                _Stage.done => _buildDone(context),
              },
            ),
          ),
        ),
      ),
    );
  }

  // ── Stage: where are your events? ──────────────────────────────────────

  Widget _buildSources(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final deviceSupported = ref
        .watch(deviceCalendarServiceProvider)
        .isSupported;
    return ListView(
      padding: const EdgeInsets.all(AstraeaTokens.space4),
      children: [
        Text(
          l10n.importAnotherIntro,
          style: Theme.of(context).textTheme.bodyLarge,
        ),
        const SizedBox(height: AstraeaTokens.space4),
        if (deviceSupported)
          _SourceCard(
            key: const Key('import-source-device'),
            icon: Icons.phone_android_outlined,
            title: l10n.importSourceDevice,
            subtitle: l10n.importSourceDeviceSubtitle,
            onTap: _chooseDevice,
          ),
        _SourceCard(
          key: const Key('import-source-file'),
          icon: Icons.description_outlined,
          title: l10n.importSourceFile,
          subtitle: l10n.importSourceFileSubtitle,
          onTap: _chooseFile,
        ),
        const SizedBox(height: AstraeaTokens.space4),
        Text(
          l10n.importNoDuplicatesNote,
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }

  // ── Stage: which calendars? ────────────────────────────────────────────

  Widget _buildCalendars(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final total = _calendars
        .where((c) => _selected.contains(c.id))
        .fold<int>(0, (sum, c) => sum + c.eventCount);
    return Column(
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(AstraeaTokens.space4),
            children: [
              Text(
                l10n.importChooseCalendars,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: AstraeaTokens.space2),
              for (final calendar in _calendars)
                CheckboxListTile(
                  key: Key('import-calendar-${calendar.id}'),
                  value: _selected.contains(calendar.id),
                  onChanged: (on) => setState(() {
                    if (on == true) {
                      _selected.add(calendar.id);
                    } else {
                      _selected.remove(calendar.id);
                    }
                  }),
                  secondary: CircleAvatar(
                    radius: 10,
                    backgroundColor: Color(calendar.color),
                  ),
                  title: Text(calendar.name),
                  subtitle: Text(
                    [
                      if (calendar.account.isNotEmpty &&
                          calendar.account != calendar.name)
                        calendar.account,
                      l10n.importCalendarEventCount(calendar.eventCount),
                    ].join(' · '),
                  ),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(AstraeaTokens.space4),
          child: SizedBox(
            width: double.infinity,
            child: FilledButton(
              key: const Key('import-selected'),
              onPressed: total == 0 ? null : _importDevice,
              child: Text(l10n.importSelectedButton(total)),
            ),
          ),
        ),
      ],
    );
  }

  // ── Stage: working / done ──────────────────────────────────────────────

  Widget _buildWorking(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Center(
      child: Semantics(
        liveRegion: true,
        label: l10n.importWorking,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: AstraeaTokens.space4),
            Text(l10n.importWorking),
          ],
        ),
      ),
    );
  }

  Widget _buildDone(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final lines = <String>[
      l10n.importResultAdded(_summary.added),
      if (_summary.alreadyPresent > 0)
        l10n.importResultAlreadyHere(_summary.alreadyPresent),
      if (_summary.recurrencesSimplified > 0)
        l10n.importResultSimplified(_summary.recurrencesSimplified),
      if (_truncated) l10n.importResultTruncated,
    ];
    return ListView(
      padding: const EdgeInsets.all(AstraeaTokens.space4),
      children: [
        Icon(
          Icons.check_circle_outline,
          size: 56,
          color: theme.colorScheme.primary,
        ),
        const SizedBox(height: AstraeaTokens.space3),
        Text(
          l10n.importFinishedTitle,
          style: theme.textTheme.titleLarge,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: AstraeaTokens.space4),
        for (final line in lines)
          Padding(
            padding: const EdgeInsets.only(bottom: AstraeaTokens.space3),
            child: Text(line, style: theme.textTheme.bodyLarge),
          ),
        const SizedBox(height: AstraeaTokens.space3),
        FilledButton(
          key: const Key('import-done'),
          onPressed: () => Navigator.of(context).pop(_summary),
          child: Text(l10n.done),
        ),
      ],
    );
  }

  // ── Actions ────────────────────────────────────────────────────────────

  Future<void> _chooseDevice() async {
    final l10n = AppLocalizations.of(context);
    final service = ref.read(deviceCalendarServiceProvider);
    try {
      var granted = await service.hasPermission();
      if (!granted) granted = await service.requestPermission();
      if (!granted) {
        _tell(l10n.importPermissionDenied);
        return;
      }
      final calendars = await service.calendars();
      if (!mounted) return;
      if (calendars.isEmpty) {
        _tell(l10n.importNoDeviceCalendars);
        return;
      }
      setState(() {
        _calendars = calendars;
        // Start with what the user can see in their calendar app; hidden
        // calendars are usually holidays and birthdays they never look at.
        _selected
          ..clear()
          ..addAll(
            calendars
                .where((c) => c.visible && c.eventCount > 0)
                .map((c) => c.id),
          );
        _stage = _Stage.calendars;
      });
    } catch (e) {
      _fail(e);
    }
  }

  Future<void> _importDevice() async {
    final service = ref.read(deviceCalendarServiceProvider);
    final ids = [
      for (final c in _calendars)
        if (_selected.contains(c.id)) c.id,
    ];
    setState(() => _stage = _Stage.working);
    try {
      final events = await service.events(ids);
      final summary = await ref
          .read(eventsProvider.notifier)
          .importSummaryFromIcs(events.ics, defaultTimezone: _timezone);
      if (!mounted) return;
      setState(() {
        _summary = summary;
        _truncated = events.truncated;
        _stage = _Stage.done;
      });
    } catch (e) {
      if (mounted) setState(() => _stage = _Stage.calendars);
      _fail(e);
    }
  }

  Future<void> _chooseFile() async {
    final l10n = AppLocalizations.of(context);
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['ics', 'ical'],
        withData: true,
      );
      final picked = result?.files.single;
      if (picked == null) return;
      final bytes = picked.bytes;
      if (bytes == null) throw StateError(l10n.couldNotReadSelectedFile);
      if (bytes.length > _maxFileBytes) {
        throw StateError(l10n.selectedFileTooLarge);
      }
      // Other apps' exports are not always clean UTF-8; one bad byte in a note
      // should not cost the whole calendar.
      final raw = utf8.decode(bytes, allowMalformed: true);
      if (LocalStorageService.isExportEncrypted(raw)) {
        _tell(l10n.importEncryptedUseSettings);
        return;
      }
      setState(() => _stage = _Stage.working);
      final summary = await ref
          .read(eventsProvider.notifier)
          .importSummaryFromIcs(raw, defaultTimezone: _timezone);
      if (!mounted) return;
      setState(() {
        _summary = summary;
        _truncated = false;
        _stage = _Stage.done;
      });
    } catch (e) {
      if (mounted) setState(() => _stage = _Stage.sources);
      _fail(e);
    }
  }

  void _tell(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  void _fail(Object error) {
    if (!mounted) return;
    _tell(AppLocalizations.of(context).importFailed(_describe(error)));
  }

  /// What is safe to show about a failure. A decode error can quote the bytes
  /// it choked on, which are the user's calendar, so only fixed messages and
  /// codes are surfaced; anything else is reduced to its type.
  static String _describe(Object error) => switch (error) {
    PlatformException(:final code) => code,
    FormatException(:final message) when message.length < 80 => message,
    StateError(:final message) => message,
    _ => error.runtimeType.toString(),
  };
}

class _SourceCard extends StatelessWidget {
  const _SourceCard({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: const EdgeInsets.only(bottom: AstraeaTokens.space3),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(
          horizontal: AstraeaTokens.space4,
          vertical: AstraeaTokens.space2,
        ),
        leading: Icon(icon, size: 32),
        title: Text(title),
        subtitle: Text(subtitle),
        trailing: const Icon(Icons.chevron_right),
        onTap: onTap,
      ),
    );
  }
}

/// The first-run offer: asked once, and only when the calendar is empty, so
/// nobody who already has events is ever nagged. Returns true when the user
/// chose to import.
Future<bool> offerImportOnFirstRun(BuildContext context, WidgetRef ref) async {
  final storage = ref.read(localStorageServiceProvider);
  if (await storage.hasSeenImportOffer()) return false;
  final events = await ref.read(eventsProvider.future);
  // Considered either way, so an upgrade with existing events is never asked
  // later, and a dismissed offer never returns.
  await storage.markImportOfferSeen();
  if (events.any((e) => !e.deleted)) return false;
  if (!context.mounted) return false;
  final l10n = AppLocalizations.of(context);
  final accepted = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(l10n.importOfferTitle),
      content: Text(l10n.importOfferBody),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: Text(l10n.importOfferNotNow),
        ),
        FilledButton(
          key: const Key('import-offer-accept'),
          onPressed: () => Navigator.of(ctx).pop(true),
          child: Text(l10n.importButton),
        ),
      ],
    ),
  );
  if (accepted != true || !context.mounted) return false;
  await Navigator.of(
    context,
  ).push(MaterialPageRoute(builder: (_) => const ImportCalendarScreen()));
  return true;
}
