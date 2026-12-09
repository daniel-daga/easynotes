import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';

/// Off the web the bridge's own loader finds the library (`web_core.dart`
/// says why the web needs its own).
Future<ExternalLibrary?> loadWebCore() async => null;
