//! The bridge's handler. The generator looks for it by name in this module.

use crate::executor::AppHandler;
use std::sync::LazyLock;

/// Every generated call goes through this. What it changes is in
/// [`crate::executor`].
pub static FLUTTER_RUST_BRIDGE_HANDLER: LazyLock<AppHandler> =
    LazyLock::new(crate::executor::handler);
