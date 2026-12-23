/// PDFs on a note: the row, and the viewer over the real PDFium. The core is
/// faked.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:easynotes/core/note_view.dart';
import 'package:easynotes/ui/document_viewer.dart';
import 'package:easynotes/ui/note_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart';

import 'support/fake_note_library.dart';
import 'support/pdf.dart';

void main() {
  late FakeNoteLibrary library;
  late String id;

  setUpAll(() => Pdfrx.cacheDirectoryPath = Directory.systemTemp.path);

  Future<AttachmentView> fresh(Uint8List bytes) async {
    library = FakeNoteLibrary();
    id = await library.createNote(kind: NoteKind.text);
    return library.core(id).importDocument('lease.pdf', bytes, pages: 2);
  }

  Future<void> pump(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: NoteScreen(
          core: library.core(id),
          storage: FakeStorageHealth(),
          noteId: id,
          invites: library,
          library: library,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// PDFium works on an isolate of its own, which a widget test's clock does
  /// not move: let real time pass until [done].
  Future<void> until(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(done(), isTrue);
  }

  Future<void> open(WidgetTester tester) async {
    await tester.tap(find.text('lease.pdf'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump(const Duration(seconds: 5));
  }

  testWidgets('a PDF is a row that opens the PDF', (tester) async {
    await fresh(pdf());
    await pump(tester);
    expect(find.textContaining('2 pages · '), findsOneWidget);

    await open(tester);
    final viewer = find.byType(PdfViewer);
    expect(viewer, findsOneWidget);
    PdfDocument? shown() => tester
        .widget<PdfViewer>(viewer)
        .documentRef
        .resolveListenable()
        .document;
    await until(tester, () => shown()?.pages.length == 2);
    expect(shown()!.pages.first.height, 300);
    expect(find.textContaining('can\'t be shown'), findsNothing);
    await close(tester);
  });

  testWidgets('a broken PDF says so and can still be saved', (tester) async {
    await fresh(Uint8List.fromList('%PDF-1.4 and nothing else'.codeUnits));
    await pump(tester);
    await open(tester);
    await until(
      tester,
      () => find.textContaining('can\'t be shown').evaluate().isNotEmpty,
    );
    expect(find.byKey(const Key('attachment-save')), findsOneWidget);
    await close(tester);
  });

  testWidgets('a PDF with a password says that is why', (tester) async {
    await fresh(lockedPdf);
    await pump(tester);
    await open(tester);
    await until(
      tester,
      () => find.textContaining('has a password').evaluate().isNotEmpty,
    );
    await close(tester);
  });

  testWidgets('the viewer closes when somebody removes the PDF', (
    tester,
  ) async {
    final lease = await fresh(pdf());
    await pump(tester);
    await open(tester);
    expect(find.byType(DocumentViewer), findsOneWidget);
    await library.core(id).removeAttachment(lease.id);
    await tester.pumpAndSettle();
    expect(find.byType(DocumentViewer), findsNothing);
    expect(find.byType(NoteScreen), findsOneWidget);
    await close(tester);
  });

  testWidgets('a PDF that is not here yet opens when it arrives', (
    tester,
  ) async {
    library = FakeNoteLibrary();
    id = await library.createNote(kind: NoteKind.text);
    final lease = await library
        .core(id)
        .importDocument('lease.pdf', pdf(), pages: 2);
    Uint8List? here;
    final transfers = Stream.value([
      AttachmentTransfer(
        note: id,
        attachment: lease.id,
        upload: false,
        thumbnail: false,
        state: TransferState.running,
        done: 1,
        of: 4,
      ),
    ]);
    final moved = ValueNotifier(transfers);
    await tester.pumpWidget(
      MaterialApp(
        home: ValueListenableBuilder(
          valueListenable: moved,
          builder: (_, transfers, _) => DocumentViewer(
            key: ValueKey(transfers),
            documents: const Stream.empty(),
            initial: lease,
            read: (_, {thumbnail = false}) async => here,
            transfers: transfers,
            onAction: (_, _) async {},
            onRetry: () {},
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Downloading'), findsOneWidget);
    expect(find.byType(PdfViewer), findsNothing);
    here = pdf();
    moved.value = Stream.value(const []);
    await tester.pump();
    await tester.pump();
    expect(find.byType(PdfViewer), findsOneWidget);
    await close(tester);
  });

  testWidgets('no menu offers to add a PDF yet', (tester) async {
    await fresh(pdf());
    await pump(tester);
    await tester.tap(find.byKey(const Key('add-attachment')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('attach-images')), findsOneWidget);
    expect(find.textContaining('PDF'), findsNothing);
    await close(tester);
  });
}
