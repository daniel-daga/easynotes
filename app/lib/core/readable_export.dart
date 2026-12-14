/// Every note as Markdown in one zip: the readable export
/// ([ADR 0041](../../../docs/decisions.md#adr-0041)).
///
/// It is the way out that needs nothing but a text editor, and the safety
/// net to take before anything risky — a relay move, a restore, a test. That
/// is why it is built only from what [NoteLibrary] already shows the screens:
/// it shares no code with the sync engine, the reseed set or the backup file,
/// so a bug in those cannot also break the copy taken to guard against it.
///
/// It is **not encrypted** and it is **not a backup**: it cannot be read back
/// as notes. Text can be pasted into a note, and a checklist's lines become
/// items again when the note is switched to a checklist, because the body is
/// written in the interchange format ([contentForSharing]).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import 'content_interchange.dart';
import 'note_library.dart';
import 'note_view.dart';

/// What an export produced, and what it could not include.
class ReadableExport {
  const ReadableExport({
    required this.fileName,
    required this.bytes,
    required this.notes,
    required this.attachments,
    required this.missing,
    required this.failed,
  });

  /// A name to offer the save dialog, `easynotes-export-YYYY-MM-DD.zip`.
  final String fileName;

  /// The zip.
  final Uint8List bytes;

  /// Notes written.
  final int notes;

  /// Attachment files written.
  final int attachments;

  /// Attachments named in a note whose bytes are not on this device, as
  /// `note title — file name`. Opening the note on a device that has them, or
  /// once they have downloaded, and exporting again includes them.
  final List<String> missing;

  /// Notes that could not be read at all, as `note id — reason`.
  final List<String> failed;
}

/// The longest a file or folder name in the zip may be, before the suffix
/// that keeps it unique. Short enough for every file system people unzip on.
const _maxName = 80;

/// Build the export of every note in [library], including archived and
/// trashed ones.
///
/// [onProgress] counts notes. [isCancelled] is read before each note; a
/// cancelled export throws [ReadableExportCancelled] and returns nothing,
/// because half an export that looks whole is worse than none.
Future<ReadableExport> buildReadableExport(
  NoteLibrary library, {
  DateTime? now,
  void Function(int done, int total)? onProgress,
  bool Function()? isCancelled,
}) async {
  final at = (now ?? DateTime.now()).toLocal();
  final day = _date(at);
  final root = 'EasyNotes export $day';
  final archive = Archive();
  final names = _Names();
  final missing = <String>[];
  final failed = <String>[];
  var written = 0;
  var files = 0;

  final summaries = [...library.notes];
  final reminders = <String, List<Reminder>>{};
  for (final reminder in library.reminders) {
    reminders.putIfAbsent(reminder.noteId, () => []).add(reminder);
  }

  onProgress?.call(0, summaries.length);
  for (var i = 0; i < summaries.length; i++) {
    if (isCancelled?.call() ?? false) throw const ReadableExportCancelled();
    final summary = summaries[i];
    final shelf = summary.trashed
        ? 'Trash'
        : summary.archived
        ? 'Archive'
        : 'Notes';
    try {
      final core = await library.openNote(summary.id);
      try {
        final view = core.current;
        final pending = await core.pendingAttachments();
        final title = view.title.trim().isNotEmpty
            ? view.title.trim()
            : summary.title.trim();
        final base = names.take(
          '$root/$shelf',
          _fileName(title.isNotEmpty ? title : _firstLine(view)),
          summary.id,
        );
        final folder = '$root/$shelf/$base';

        final attached = <_Attached>[];
        for (final attachment in [...view.attachments, ...pending]) {
          final file = names.take(
            folder,
            _fileName(
              attachment.name.isEmpty ? attachment.id : attachment.name,
            ),
            attachment.id,
            keepExtension: true,
          );
          Uint8List? bytes;
          try {
            bytes = await core.readAttachment(attachment.id);
          } on Object {
            bytes = null;
          }
          if (bytes == null) {
            missing.add(
              '${title.isEmpty ? summary.id : title} — ${attachment.name}',
            );
            attached.add(_Attached(attachment, null));
            continue;
          }
          archive.add(
            ArchiveFile.bytes('$folder/$file', bytes)
              // Pictures and sound are compressed already; deflating them
              // again costs time and saves nothing.
              ..compression = CompressionType.none,
          );
          files++;
          attached.add(_Attached(attachment, '$base/$file'));
        }

        final markdown = _markdown(
          summary: summary,
          view: view,
          title: title,
          reminders: reminders[summary.id] ?? const [],
          attached: attached,
        );
        archive.add(
          ArchiveFile.bytes('$root/$shelf/$base.md', utf8.encode(markdown)),
        );
        written++;
      } finally {
        await core.dispose();
      }
    } on Object catch (error) {
      failed.add('${summary.id} — $error');
    }
    onProgress?.call(i + 1, summaries.length);
  }

  archive.add(
    ArchiveFile.bytes(
      '$root/README.txt',
      utf8.encode(
        _readme(
          at: at,
          notes: written,
          attachments: files,
          missing: missing,
          failed: failed,
        ),
      ),
    ),
  );

  return ReadableExport(
    fileName: 'easynotes-export-$day.zip',
    bytes: ZipEncoder().encodeBytes(archive),
    notes: written,
    attachments: files,
    missing: List.unmodifiable(missing),
    failed: List.unmodifiable(failed),
  );
}

/// The person stopped the export before it finished.
class ReadableExportCancelled implements Exception {
  const ReadableExportCancelled();

  @override
  String toString() => 'The export was cancelled.';
}

class _Attached {
  const _Attached(this.view, this.path);

  final AttachmentView view;

  /// Relative to the note's Markdown file, or null when the bytes are not on
  /// this device.
  final String? path;
}

String _markdown({
  required NoteSummary summary,
  required NoteView view,
  required String title,
  required List<Reminder> reminders,
  required List<_Attached> attached,
}) {
  final out = StringBuffer('---\n');
  void field(String key, Object? value) {
    // JSON's strings and lists are valid YAML flow values, and escaping them
    // that way is one rule rather than YAML's several.
    out.writeln('$key: ${jsonEncode(value)}');
  }

  field('title', title);
  field('kind', view.kind.name);
  if (summary.tags.isNotEmpty) {
    field('labels', [for (final tag in summary.tags) tag.name]);
  }
  final colour = summary.colour ?? view.colour;
  if (colour != null) field('colour', colour.name);
  if (summary.pinned) field('pinned', true);
  if (summary.archived) field('archived', true);
  if (summary.trashed) field('trashed', true);
  if (summary.collaborators.isNotEmpty) {
    field('shared_with', [
      for (final person in summary.collaborators) person.displayName,
    ]);
  }
  if (reminders.isNotEmpty) {
    out.writeln('reminders:');
    for (final reminder in reminders) {
      out.writeln(
        '  - ${jsonEncode({'at': reminder.fireAt.toUtc().toIso8601String(), 'repeat': reminder.repeat.name, 'timezone': reminder.timezone})}',
      );
    }
  }
  field('id', summary.id);
  out.writeln('---');
  out.writeln();

  if (title.isNotEmpty) {
    out.writeln('# ${title.replaceAll('\n', ' ')}');
    out.writeln();
  }

  // Both halves when both have something: a merge can leave content on the
  // side a conversion emptied, and the screens show it rather than hide it,
  // so the export does too.
  final items = contentForSharing(
    NoteView(title: '', items: view.items, kind: NoteKind.checklist),
  );
  final parts = view.kind == NoteKind.text
      ? [view.body, items]
      : [items, view.body];
  final body = parts.where((part) => part.trim().isNotEmpty).join('\n\n');
  if (body.isNotEmpty) out.writeln(body);

  if (attached.isNotEmpty) {
    out.writeln();
    out.writeln('## Attachments');
    out.writeln();
    for (final file in attached) {
      final name = file.view.name.isEmpty ? file.view.id : file.view.name;
      final label = file.view.description.trim().isEmpty
          ? name
          : file.view.description.trim();
      final path = file.path;
      if (path == null) {
        out.writeln('- $name (not on this device when exported)');
      } else if (file.view.kind == AttachmentKind.image) {
        out.writeln('![${_escapeLabel(label)}](${_link(path)})');
      } else {
        out.writeln('- [${_escapeLabel(label)}](${_link(path)})');
      }
    }
  }
  return out.toString();
}

String _readme({
  required DateTime at,
  required int notes,
  required int attachments,
  required List<String> missing,
  required List<String> failed,
}) {
  final out = StringBuffer()
    ..writeln('EasyNotes export, ${at.toIso8601String()}')
    ..writeln()
    ..writeln('This file is NOT encrypted. Anyone who has it can read every')
    ..writeln('note in it. It is not a backup either: it cannot be read back')
    ..writeln('into EasyNotes as notes.')
    ..writeln()
    ..writeln('Notes: $notes. Attachments: $attachments.')
    ..writeln()
    ..writeln('Each note is a Markdown file in Notes, Archive or Trash. The')
    ..writeln('lines between the two --- at the top are its labels, colour,')
    ..writeln('reminders and the like. A checklist is written as [x] and [ ]')
    ..writeln('lines, and a section heading as a # line.');
  if (missing.isNotEmpty) {
    out
      ..writeln()
      ..writeln('Not on this device, so not in this export:');
    for (final line in missing) {
      out.writeln('  $line');
    }
  }
  if (failed.isNotEmpty) {
    out
      ..writeln()
      ..writeln('Could not be read:');
    for (final line in failed) {
      out.writeln('  $line');
    }
  }
  return out.toString();
}

/// Names already used in each folder, compared without case, because the
/// zip will be unpacked on file systems that ignore it.
class _Names {
  final Map<String, Set<String>> _used = {};

  /// [name] if it is free in [folder], otherwise [name] with a short form of
  /// [id] added — before the extension when [keepExtension].
  String take(
    String folder,
    String name,
    String id, {
    bool keepExtension = false,
  }) {
    final used = _used.putIfAbsent(folder, () => {});
    var candidate = name;
    if (used.contains(candidate.toLowerCase())) {
      final short = _fileName(id.length > 8 ? id.substring(0, 8) : id);
      final dot = keepExtension ? name.lastIndexOf('.') : -1;
      candidate = dot > 0
          ? '${name.substring(0, dot)} ($short)${name.substring(dot)}'
          : '$name ($short)';
      for (var n = 2; used.contains(candidate.toLowerCase()); n++) {
        candidate = dot > 0
            ? '${name.substring(0, dot)} ($short $n)${name.substring(dot)}'
            : '$name ($short $n)';
      }
    }
    used.add(candidate.toLowerCase());
    return candidate;
  }
}

/// A name that is safe as one path segment on Windows, macOS and Linux.
String _fileName(String raw) {
  var name = raw
      .replaceAll(RegExp(r'[\x00-\x1f\x7f/\\:*?"<>|]'), '_')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (name.length > _maxName) {
    final dot = name.lastIndexOf('.');
    final ext = dot > 0 && name.length - dot <= 10 ? name.substring(dot) : '';
    name = name.substring(0, _maxName - ext.length).trimRight() + ext;
  }
  // Windows drops a trailing dot or space, which would make two names one.
  name = name.replaceAll(RegExp(r'[. ]+$'), '');
  if (name.isEmpty || name == '..') return 'Untitled';
  const reserved = {'CON', 'PRN', 'AUX', 'NUL'};
  final stem = name.split('.').first.toUpperCase();
  if (reserved.contains(stem) || RegExp(r'^(COM|LPT)[1-9]$').hasMatch(stem)) {
    return '_$name';
  }
  return name;
}

/// What a note with no title is called: its first line of text or items.
String _firstLine(NoteView view) {
  final text = [
    view.body,
    for (final item in view.items) item.text,
  ].expand((part) => part.split('\n')).map((line) => line.trim());
  return text.firstWhere((line) => line.isNotEmpty, orElse: () => 'Untitled');
}

/// A relative link that survives spaces and brackets in file names.
String _link(String path) => path.split('/').map(Uri.encodeComponent).join('/');

String _escapeLabel(String label) => label
    .replaceAll('\n', ' ')
    .replaceAllMapped(RegExp(r'[\[\]\\]'), (m) => '\\${m[0]}');

String _date(DateTime at) =>
    '${at.year.toString().padLeft(4, '0')}-'
    '${at.month.toString().padLeft(2, '0')}-'
    '${at.day.toString().padLeft(2, '0')}';
