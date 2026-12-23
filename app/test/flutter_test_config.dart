import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Every test runs on a platform with no share sheet, as a desktop is, unless
/// it mocks one of its own. An unanswered platform channel never replies
/// inside a widget test's fake clock, so without this a tap on "Send link"
/// would wait forever for a sheet that is not there.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(noShareSheet);
  // The screenshot flag has no window to take it in a test.
  setUp(noSecureScreen);
  // Nor is there a mail app or a store to open.
  setUp(noExternalLinks);
  await testMain();
}

void noShareSheet() => TestDefaultBinaryMessengerBinding
    .instance
    .defaultBinaryMessenger
    .setMockMethodCallHandler(
      const MethodChannel('eu.fraisl.easynotes/content_sharing'),
      (call) async => false,
    );

void noSecureScreen() => TestDefaultBinaryMessengerBinding
    .instance
    .defaultBinaryMessenger
    .setMockMethodCallHandler(
      const MethodChannel('eu.fraisl.easynotes/secure_screen'),
      (call) async => null,
    );

void noExternalLinks() => TestDefaultBinaryMessengerBinding
    .instance
    .defaultBinaryMessenger
    .setMockMethodCallHandler(
      const MethodChannel('eu.fraisl.easynotes/external_links'),
      (call) async => false,
    );
