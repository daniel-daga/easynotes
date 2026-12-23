/// Draws the Play listing's phone screenshots: the app's own screens over
/// made-up notes, each under a line that says what it shows.
///
/// ```sh
/// just store-screenshots
/// ```
///
/// Run by `flutter test`, which is what draws a widget to a file without a
/// device, but kept out of `test/` because it checks nothing. The screens are
/// the real ones over the tests' fake library, so a picture cannot show what
/// the app does not have, and none needs a person's notes.
library;

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:easynotes/core/note_library.dart';
import 'package:easynotes/core/relay_profiles.dart';
import 'package:easynotes/main.dart' show easyNotesTheme;
import 'package:easynotes/ui/about_screen.dart';
import 'package:easynotes/ui/note_list_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show FontLoader;
import 'package:flutter_test/flutter_test.dart';

import '../test/support/fake_note_core.dart';
import '../test/support/fake_note_library.dart';

const _out = '../fastlane/metadata/android/en-US/images/phoneScreenshots';
const _canvas = Size(1080, 1920);

/// The colours of the icon and the feature graphic.
const _paper = Color(0xFFFCF7EA);
const _amber = Color(0xFFFBB003);
const _ink = Color(0xFF2A261E);
const _brown = Color(0xFF7A4B06);

const _relay = 'https://sync.example';

void main() {
  setUpAll(() async {
    // A test draws every glyph as a box until it is given the fonts, and
    // cannot read the app's own Roboto, which is WOFF2. The SDK has the same
    // one as TTF (see the fonts in pubspec.yaml).
    final sdk =
        '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts';
    for (final (family, files) in const [
      ('Roboto', ['Roboto-Regular.ttf', 'Roboto-Medium.ttf']),
      ('MaterialIcons', ['MaterialIcons-Regular.otf']),
    ]) {
      final loader = FontLoader(family);
      for (final file in files) {
        final bytes = await File('$sdk/$file').readAsBytes();
        loader.addFont(Future.value(ByteData.sublistView(bytes)));
      }
      await loader.load();
    }
  });

  testWidgets('1 notes', (tester) async {
    await _pump(
      tester,
      'Notes and lists,\nall in one place',
      'Colours, labels, pins and reminders',
      [_Phone(child: _list(await _library()))],
    );
    await _save(tester, '1_notes');
  });

  testWidgets('2 create', (tester) async {
    await _pump(
      tester,
      'Write it, list it\nor say it',
      'Text, checklists and voice notes, also offline',
      [_Phone(child: _list(await _library()))],
    );
    await tester.tap(find.byKey(const Key('new-note-button')));
    await tester.pumpAndSettle();
    await _save(tester, '2_create');
  });

  testWidgets('3 share', (tester) async {
    await _pump(
      tester,
      'Share a list\nwith one link',
      'No email address and no password',
      [_Phone(child: _list(await _library()))],
    );
    await tester.tap(find.text('Weekend groceries'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('share-button')));
    await tester.pumpAndSettle();
    await _save(tester, '3_share');
  });

  testWidgets('4 together', (tester) async {
    final before = await _library();
    final after = await _library();
    final list = after.core('groceries');
    for (final item in list.current.items.where((i) => !i.checked).take(2)) {
      await list.setChecked(item.id, true);
    }
    await list.addItem('Lemons');
    await _pump(
      tester,
      'They tick it off,\nyou see it',
      'Shared lists stay the same on every phone',
      [
        _Phone(label: 'Before', scale: 1.4, height: 960, child: _list(before)),
        _Phone(label: 'After', scale: 1.4, height: 960, child: _list(after)),
      ],
    );
    for (final library in [before, after]) {
      await tester.tap(
        find.descendant(
          of: find.byWidgetPredicate(
            (w) => w is NoteListScreen && w.library == library,
          ),
          matching: find.text('Weekend groceries'),
        ),
      );
      await tester.pumpAndSettle();
    }
    await _save(tester, '4_together');
  });

  testWidgets('5 encrypted', (tester) async {
    await _pump(
      tester,
      'Encrypted before it\nleaves your phone',
      'The server stores notes it cannot read',
      [
        const _Phone(
          height: 590,
          child: AboutScreen(
            profile: RelayProfile(id: 'store', url: _relay),
          ),
        ),
      ],
    );
    // Past the version, to what leaves the phone.
    await tester.drag(find.byType(ListView), const Offset(0, -190));
    await tester.pumpAndSettle();
    await _save(tester, '5_encrypted');
  });

  testWidgets('6 search', (tester) async {
    await _pump(
      tester,
      'Find it again\nin a moment',
      'By word, label, colour, reminder or person',
      [_Phone(child: _list(await _library()))],
    );
    await tester.tap(find.byKey(const Key('search-button')));
    await tester.pumpAndSettle();
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    await _save(tester, '6_search');
  });
}

Widget _list(FakeNoteLibrary library) => NoteListScreen(
  library: library,
  profile: const RelayProfile(id: 'store', url: _relay),
);

/// The same made-up notes in every picture.
Future<FakeNoteLibrary> _library() async {
  FakeNoteCore text(String title, String body) =>
      FakeNoteCore(title: title, kind: NoteKind.text, body: body);
  final library = FakeNoteLibrary(
    notes: {
      'garden': FakeNoteCore(
        title: 'Garden ideas',
        items: const ['Move the rosemary', 'Sow basil', 'Fix the drip line'],
      ),
      'pasta': text(
        'Lemon pasta',
        'Serves two\n200 g spaghetti\n1 lemon, zest and juice\n40 g parmesan',
      ),
      'packing': FakeNoteCore(
        title: 'Packing list',
        items: const ['Passport', 'Chargers', 'Swimming things', 'Tickets'],
      ),
      'standup': text(
        'Standup notes',
        'Finished the import\nToday: empty states\nBlocked on: nothing',
      ),
      'trip': text(
        'Trip to Lisbon',
        'Fly out Friday 18:40\nTram 28 early\nDinner in Alfama',
      ),
      'groceries': FakeNoteCore(
        title: 'Weekend groceries',
        items: const [
          'Oat milk',
          'Cherry tomatoes',
          'Basil',
          'Olive oil',
          'Sourdough bread',
          'Coffee beans',
        ],
      ),
    },
  )..setUpSharing('Mia');
  final groceries = library.core('groceries');
  for (final item in groceries.current.items.skip(4).toList()) {
    await groceries.setChecked(item.id, true);
  }
  for (final (id, colour, label) in const [
    ('groceries', NoteColour.yellow, 'Home'),
    ('trip', NoteColour.blue, 'Travel'),
    ('standup', NoteColour.purple, 'Work'),
    ('packing', NoteColour.pink, 'Travel'),
    ('pasta', NoteColour.orange, null),
    ('garden', NoteColour.teal, 'Home'),
  ]) {
    await library.setColour(id, colour);
    if (label != null) await library.addTag(id, label);
  }
  await library.setTickedShown(true);
  await library.setPinned('trip', true);
  await library.setPinned('groceries', true);
  library.setPeople(
    'groceries',
    const People(
      shared: true,
      canManage: true,
      people: [
        Person(member: 'me', invite: '', name: 'Mia', owner: true, me: true),
        Person(member: 'jonas', invite: 'i', name: 'Jonas'),
      ],
    ),
  );
  return library;
}

/// A phone with a screen of the app on it, 360 logical pixels wide.
class _Phone extends StatelessWidget {
  const _Phone({
    required this.child,
    this.label,
    this.scale = 2.3,
    this.height = 640,
  });

  final Widget child;
  final String? label;
  final double scale;

  /// In logical pixels, like the width.
  final double height;

  @override
  Widget build(BuildContext context) {
    final screen = Size(360, height);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (label case final label?)
          Padding(
            padding: const EdgeInsets.only(bottom: 20),
            child: Text(label, style: _type(40, _brown, FontWeight.w500)),
          ),
        SizedBox.fromSize(
          size: screen * scale,
          child: FittedBox(
            child: Container(
              foregroundDecoration: BoxDecoration(
                borderRadius: BorderRadius.circular(36),
                border: Border.all(color: _ink, width: 6),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(36),
                child: SizedBox.fromSize(
                  size: screen,
                  child: MediaQuery(
                    data: MediaQueryData(
                      size: screen,
                      padding: const EdgeInsets.only(top: 14),
                      viewPadding: const EdgeInsets.only(top: 14),
                    ),
                    child: MaterialApp(
                      debugShowCheckedModeBanner: false,
                      theme: easyNotesTheme(Brightness.light),
                      home: child,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

TextStyle _type(double size, Color colour, FontWeight weight) => TextStyle(
  fontFamily: 'Roboto',
  fontSize: size,
  height: 1.15,
  color: colour,
  fontWeight: weight,
);

final _picture = GlobalKey();

Future<void> _pump(
  WidgetTester tester,
  String title,
  String detail,
  List<_Phone> phones,
) async {
  // A test draws shadows as outlines, and wants the setting back at its end.
  debugDisableShadows = false;
  tester.view.physicalSize = _canvas;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    RepaintBoundary(
      key: _picture,
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: ColoredBox(
          color: _paper,
          child: Stack(
            children: [
              const Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                height: 620,
                child: ColoredBox(color: _amber),
              ),
              Positioned(
                left: 60,
                right: 60,
                top: 76,
                child: Column(
                  children: [
                    Text(
                      title,
                      textAlign: TextAlign.center,
                      style: _type(84, _ink, FontWeight.w500),
                    ),
                    const SizedBox(height: 20),
                    Text(
                      detail,
                      textAlign: TextAlign.center,
                      style: _type(40, _brown, FontWeight.w400),
                    ),
                  ],
                ),
              ),
              Positioned(
                left: 0,
                right: 0,
                top: 400,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: phones,
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _save(WidgetTester tester, String name) async {
  await tester.runAsync(() async {
    final boundary =
        _picture.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage();
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    await File('$_out/$name.png').writeAsBytes(png!.buffer.asUint8List());
  });
  debugDisableShadows = true;
}
