// Put the web core's entry point on `window`, where the bridge looks for it.
//
// The core's wasm-bindgen glue (`pkg/rust_lib_easynotes.js`) declares
// `wasm_bindgen` with a top-level `let`. Every classic script on the page can
// see that binding, but it is not a property of `window`. The bridge's own
// loader copies it across by evaluating a string, which the page's
// Content-Security-Policy refuses, so `lib/core/web_core.dart` loads this file
// after the glue instead.
window.wasm_bindgen = wasm_bindgen;
