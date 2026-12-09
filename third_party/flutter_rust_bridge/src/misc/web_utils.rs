use wasm_bindgen::prelude::*;

#[macro_export]
macro_rules! console_error {
    ($lit:literal) => {
        $crate::for_generated::web_utils::js_console_error($lit)
    };
    ($($tt:tt)*) => {
        $crate::for_generated::web_utils::js_console_error(&format!($($tt)*))
    };
}

#[wasm_bindgen]
extern "C" {
    #[wasm_bindgen(js_namespace = console, js_name = "log")]
    pub fn js_console_log(msg: &str);

    #[wasm_bindgen(js_namespace = console, js_name = "error")]
    pub fn js_console_error(msg: &str);
}

/// Extracts current script file path from artificially generated stack trace
///
/// EasyNotes patch (see third_party/README.md): without `eval`. Upstream copies
/// https://github.com/chemicstry/wasm_thread/blob/main/src/script_path.js and
/// evaluates it as a string, which a page whose Content-Security-Policy has no
/// `'unsafe-eval'` refuses, so the thread pool never starts. An `Error` made
/// from here has the same stack: its first frame with a URL is the
/// wasm-bindgen glue that constructed it, which is the script wanted.
pub(crate) fn script_path() -> Option<String> {
    let error = js_sys::Error::new("Harmless error to get script_path");
    let stack = js_sys::Reflect::get(&error, &JsValue::from_str("stack"))
        .ok()?
        .as_string()?;
    let parts = js_sys::RegExp::new(r"(?:\(|@)(\S+):\d+:\d+", "").exec(&stack)?;
    parts.get(1).as_string()
}

#[cfg(feature = "log")]
#[derive(Clone, Copy)]
pub(crate) struct WebConsoleLogger;

#[cfg(feature = "log")]
static WEB_CONSOLE_LOGGER: WebConsoleLogger = WebConsoleLogger;

#[cfg(feature = "log")]
impl WebConsoleLogger {
    pub(crate) fn init(level: log::LevelFilter) -> Result<(), log::SetLoggerError> {
        log::set_logger(&WEB_CONSOLE_LOGGER).map(|()| log::set_max_level(level))
    }
}

#[cfg(feature = "log")]
impl log::Log for WebConsoleLogger {
    fn enabled(&self, _metadata: &log::Metadata) -> bool {
        true
    }

    fn log(&self, record: &log::Record) {
        if self.enabled(record.metadata()) {
            js_console_log(&format!("{} - {}", record.level(), record.args()));
        }
    }

    fn flush(&self) {}
}
