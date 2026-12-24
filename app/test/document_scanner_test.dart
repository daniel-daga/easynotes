/// The channel to the system's document scanner. The scanner itself needs a
/// phone; what the note does with a scan is in `attachments_screen_test.dart`.
library;

import 'package:easynotes/core/attachment_files.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('eu.fraisl.easynotes/document_scanner');
  const files = DeviceAttachmentFiles();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];

  void answer(Object? Function(MethodCall) reply) =>
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return reply(call);
      });

  setUp(calls.clear);
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('a phone is asked whether it has a scanner', () async {
    for (final phone in [TargetPlatform.android, TargetPlatform.iOS]) {
      debugDefaultTargetPlatformOverride = phone;
      answer((_) => true);
      expect(await files.canScan(), isTrue);
      answer((_) => false);
      expect(await files.canScan(), isFalse);
      answer((_) => throw PlatformException(code: 'broken'));
      expect(await files.canScan(), isFalse);
    }
  });

  test('a desktop is not asked', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    answer((_) => true);
    expect(await files.canScan(), isFalse);
    expect(calls, isEmpty);
  });

  test('a scan is a file with a name, and goes when it is told to', () async {
    answer((call) => call.method == 'scan' ? '/cache/scans/1.pdf' : null);
    final scan = await files.scanDocument();
    expect(scan!.path, '/cache/scans/1.pdf');
    expect(scan.name, matches(r'^Scan \d{4}-\d\d-\d\d \d\d\.\d\d\.pdf$'));

    await files.discardScan(scan);
    expect(calls.last.method, 'discard');
    expect(calls.last.arguments, {'path': '/cache/scans/1.pdf'});
  });

  test('a cancelled scan is nothing', () async {
    answer((_) => null);
    expect(await files.scanDocument(), isNull);
  });

  test('a scan is named after the minute it was made', () {
    expect(scanName(DateTime(2027, 1, 5, 9, 7)), 'Scan 2027-01-05 09.07.pdf');
  });
}
