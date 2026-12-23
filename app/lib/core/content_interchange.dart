import 'note_view.dart';

/// Text-only interchange for a note. Titles and personal note metadata are
/// deliberately excluded.
///
/// A checklist comes out as Markdown task lines, and a section heading as a
/// `# Line` — the same two forms `parse_list_line` reads on the way back in and
/// `looksLikeTaskList` recognises, so a list shared out and back keeps its
/// sections ([ADR 0037](../../docs/decisions.md#adr-0037)).
///
/// [bodyText] is [NoteCore.bodyText]: the body with its tables as Markdown.
/// Both halves go out when both have something, the note's own kind first. A
/// checklist keeps its tables under its items, and a merge can leave content on
/// the side a conversion emptied; the screens draw both, so this has them too.
String contentForSharing(NoteView note, String bodyText) {
  final items = itemsAsMarkdown(note.items);
  final parts = note.kind == NoteKind.text
      ? [bodyText, items]
      : [items, bodyText];
  return parts.where((part) => part.trim().isNotEmpty).join('\n\n');
}

/// The items half of [contentForSharing].
String itemsAsMarkdown(Iterable<ItemView> items) => items
    .map(
      (item) => item.heading
          ? '# ${item.text}'
          : '[${item.checked ? 'x' : ' '}] ${item.text}',
    )
    .join('\n');
