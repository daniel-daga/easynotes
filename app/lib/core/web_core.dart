/// Loading the Rust core in a browser without `eval`.
///
/// The bridge's own web loader appends the core's wasm-bindgen glue, then runs
/// `new Function('window.wasm_bindgen = wasm_bindgen')` to reach the binding
/// the glue declares. The page's Content-Security-Policy (`web/index.html`)
/// has no `'unsafe-eval'`, because on the web any script on the page can read
/// every note, so that call throws and the app never starts. This does the same
/// steps with one more same-origin script, `web/core_global.js`, in place of the
/// evaluated string.
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

// The web half of the bridge by name: this file is only built for the web, and
// the platform-neutral export would show the analyser the native class.
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated_web.dart'
    show ExternalLibrary;
import 'package:web/web.dart' as web;

import '../src/rust/frb_generated.dart' show RustLib;

/// Load the core the bundle ships and return it for `RustLib.init`.
Future<ExternalLibrary?> loadWebCore() async {
  final config = RustLib.kDefaultExternalLibraryLoaderConfig;
  final root = '${config.webPrefix}${config.stem}';
  await _appendScript('$root.js');
  await _appendScript('core_global.js');
  final init = web.window.getProperty<JSFunction?>(config.wasmBindgenName.toJS);
  if (init == null) {
    throw StateError('The web core loaded without its entry point.');
  }
  await (init.callAsFunction(null, '${root}_bg.wasm'.toJS)! as JSPromise)
      .toDart;
  return ExternalLibrary(
    debugInfo: 'moduleRoot=$root',
    wasmBindgenName: config.wasmBindgenName,
  );
}

Future<void> _appendScript(String src) async {
  final script = web.HTMLScriptElement()..src = src;
  final loaded = Future.any([
    script.onLoad.first,
    script.onError.first.then<web.Event>(
      (_) => throw StateError('Could not load $src.'),
    ),
  ]);
  web.document.head!.append(script);
  await loaded;
}
