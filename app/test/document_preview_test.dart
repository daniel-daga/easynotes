/// What a PDF's row shows of it, read by the real PDFium.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:easynotes/core/document_preview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:pdfrx/pdfrx.dart';

import 'support/pdf.dart';

void main() {
  setUpAll(() => Pdfrx.cacheDirectoryPath = Directory.systemTemp.path);

  void expectFirstPage(DocumentPreview preview) {
    final picture = img.decodeJpg(preview.thumbnail!)!;
    // 200 by 300 points, 512 pixels high.
    expect([picture.width, picture.height], [341, 512]);
    // The square is at the bottom left; the rest is paper.
    expect(picture.getPixel(100, 400).luminance, lessThan(40));
    expect(picture.getPixel(300, 60).luminance, greaterThan(215));
  }

  test('a PDF in memory gives its first page and how many there are', () async {
    final preview = await readDocument(bytes: pdf(pages: 3));
    expect(preview.pages, 3);
    expectFirstPage(preview);
  });

  test('and so does one read from its path', () async {
    final dir = Directory.systemTemp.createTempSync('preview');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/lease.pdf')
      ..writeAsBytesSync(pdf(pages: 40));
    final preview = await readDocument(path: file.path);
    expect(preview.pages, 40);
    expectFirstPage(preview);
  });

  test('a strip of a page still fits what the core accepts', () async {
    final strip = ascii.encode(
      ascii.decode(pdf(pages: 1)).replaceFirst('200 300', '900 001'),
    );
    final preview = await readDocument(bytes: strip);
    final picture = img.decodeJpg(preview.thumbnail!)!;
    expect(picture.width, 512);
    expect(picture.height, greaterThan(0));
  });

  test('one that cannot be read has neither', () async {
    for (final bytes in [
      lockedPdf,
      Uint8List.fromList('%PDF-1.4 and nothing else'.codeUnits),
    ]) {
      final preview = await readDocument(bytes: bytes);
      expect((preview.thumbnail, preview.pages), (null, null));
    }
    final missing = await readDocument(path: '/not/here.pdf');
    expect((missing.thumbnail, missing.pages), (null, null));
  });
}
