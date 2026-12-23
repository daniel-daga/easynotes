/// Everything about the app rather than about a note: sync, how lists
/// suggest, what goes in and out of this device, and what the app is.
///
/// These used to be rows of the drawer, one after another under the labels,
/// and the drawer had become a list of chores. The drawer is for getting to
/// notes; this page is for the rest.
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../core/bridge_error.dart';
import '../core/external_links.dart';
import '../core/note_library.dart';
import '../core/sync_status.dart';
import 'about_screen.dart' show appVersion, supportContact;
import 'sync_button.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    required this.library,
    required this.hasRelay,
    required this.onSyncDevices,
    required this.onImportKeep,
    required this.onExportNotes,
    this.onSaveBackup,
    this.onRestoreBackup,
    this.onTour,
    required this.onAbout,
    this.contact = supportContact,
  });

  final NoteLibrary library;

  /// Whether this collection has a sync server, for the sync row's line.
  final bool hasRelay;

  /// Open Sync & devices: the server, the account, other devices, joining.
  final VoidCallback onSyncDevices;

  /// Bring an extracted Google Keep export into this device.
  final Future<void> Function() onImportKeep;

  /// Save every note as Markdown in one zip.
  final Future<void> Function() onExportNotes;

  /// Save an encrypted backup file; null without an account.
  final Future<void> Function()? onSaveBackup;

  /// Restore a backup file into this collection; null without an account.
  final Future<void> Function()? onRestoreBackup;

  /// Show the way around the note list again.
  final VoidCallback? onTour;

  final VoidCallback onAbout;

  /// Where feedback goes: an address or a URL, or empty for a build that was
  /// given none, which then does not ask for any.
  final String contact;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  /// Whether there is a rating to give: only on a copy Google Play installed.
  bool _canRate = false;

  @override
  void initState() {
    super.initState();
    unawaited(
      installedFromPlay().then((fromPlay) {
        if (mounted && fromPlay) setState(() => _canRate = true);
      }),
    );
  }

  /// A mail to the publisher, or their page. The version goes into the
  /// subject, in plain sight and before anything is sent; nothing else about
  /// this device does.
  Future<void> _sendFeedback() async {
    final contact = widget.contact;
    final link = contact.contains('://')
        ? Uri.parse(contact)
        : Uri.parse(
            'mailto:$contact?subject='
            '${Uri.encodeComponent('EasyNotes $appVersion feedback'.replaceAll('  ', ' '))}',
          );
    await _open(() => openExternal(link), 'Write to $contact');
  }

  Future<void> _rate() => _open(openPlayListing, 'Could not open Google Play.');

  /// Leave the app for something, or say [otherwise] where nothing opens it.
  Future<void> _open(Future<bool> Function() leave, String otherwise) async {
    final messenger = ScaffoldMessenger.of(context);
    if (await leave()) return;
    messenger.showSnackBar(SnackBar(content: Text(otherwise)));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        children: [
          SyncStatusTile(
            watch: widget.library.watchSync,
            initial: whileOpen(
              () => widget.library.syncStatus,
              const SyncStatus.offline(),
            ),
            hasRelay: widget.hasRelay,
            onTap: widget.onSyncDevices,
          ),
          // Whether this device offers back the lines this person adds over
          // and over, and how to forget what it has learned. Both together,
          // because a switch that stops learning is not the same as deleting
          // what was learned and a person looking for one will want the other.
          const _SectionTitle('Lists'),
          SwitchListTile(
            key: const Key('suggestions-setting'),
            title: const Text('Suggest what I add'),
            subtitle: const Text(
              'When you start a new line, offers what you often add to that '
              'list and what is crossed off on it. What you add is remembered '
              'on this device and never sent anywhere.',
            ),
            value: whileOpen(() => widget.library.suggestionsEnabled, false),
            onChanged: (on) async {
              await widget.library.setSuggestionsEnabled(on);
              if (mounted) setState(() {});
            },
          ),
          ListTile(
            key: const Key('forget-suggestions'),
            leading: const Icon(Icons.delete_sweep_outlined),
            title: const Text('Forget what I have added'),
            onTap: () async {
              final messenger = ScaffoldMessenger.maybeOf(context);
              final cleared = await widget.library.forgetSuggestions();
              if (!mounted) return;
              messenger?.showSnackBar(
                SnackBar(
                  content: Text(
                    cleared == 1
                        ? 'Forgotten on 1 list.'
                        : 'Forgotten on $cleared lists.',
                  ),
                ),
              );
            },
          ),
          const _SectionTitle('Your notes'),
          ListTile(
            key: const Key('import-keep-entry'),
            leading: const Icon(Icons.upload_file_outlined),
            title: const Text('Import from Google Keep'),
            onTap: widget.onImportKeep,
          ),
          ListTile(
            key: const Key('export-notes-entry'),
            leading: const Icon(Icons.download_outlined),
            title: const Text('Export all notes'),
            subtitle: const Text('Markdown files in a zip, unencrypted'),
            onTap: widget.onExportNotes,
          ),
          if (widget.onSaveBackup case final save?)
            ListTile(
              key: const Key('save-backup-entry'),
              leading: const Icon(Icons.lock_outline),
              title: const Text('Save a backup'),
              subtitle: const Text('Encrypted, opens with your twelve words'),
              onTap: save,
            ),
          if (widget.onRestoreBackup case final restore?)
            ListTile(
              key: const Key('restore-backup-entry'),
              leading: const Icon(Icons.settings_backup_restore),
              title: const Text('Restore from a backup file'),
              onTap: restore,
            ),
          const _SectionTitle('Help and feedback'),
          if (widget.onTour case final tour?)
            ListTile(
              key: const Key('tour-entry'),
              leading: const Icon(Icons.explore_outlined),
              title: const Text('Take the tour'),
              onTap: tour,
            ),
          if (widget.contact.isNotEmpty)
            ListTile(
              key: const Key('feedback-entry'),
              leading: const Icon(Icons.feedback_outlined),
              title: const Text('Send feedback'),
              subtitle: const Text('Report a problem or suggest something'),
              onTap: _sendFeedback,
            ),
          if (_canRate)
            ListTile(
              key: const Key('rate-entry'),
              leading: const Icon(Icons.star_outline),
              title: const Text('Rate EasyNotes'),
              subtitle: const Text('Opens Google Play'),
              onTap: _rate,
            ),
          ListTile(
            key: const Key('about-entry'),
            leading: const Icon(Icons.info_outline),
            title: const Text('About and privacy'),
            onTap: widget.onAbout,
          ),
          const SizedBox(height: 16),
        ],
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.title);

  final String title;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 24, 16, 4),
      child: Text(
        title,
        style: theme.textTheme.titleSmall?.copyWith(
          color: theme.colorScheme.primary,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
