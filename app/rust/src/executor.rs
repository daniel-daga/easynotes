//! Which thread a bridge call runs on, in a tab.
//!
//! flutter_rust_bridge gives an ordinary method a Web Worker and runs an
//! `async` one on the page's own thread. The page's thread is the one thread
//! that may not wait: where any other sleeps until a lock is free, it throws
//! `Atomics.wait cannot be called in this context`. The locks this crate takes
//! are asked for instead ([`crate::lock`]), but a Tokio watch channel has a
//! lock inside it that nobody outside can take that way, and the core sends on
//! one for nearly everything it does. A worker reading that channel at that
//! moment was enough. The throw is a JavaScript exception, so it unwinds no
//! Rust: whatever the call held stays held for good, the core's own lock
//! included, and the next synchronous call spins on it until the tab is
//! closed. The sync engine a call like that had started on the page died, or
//! froze the tab, the same way.
//!
//! So no call runs the core on the page except a `#[frb(sync)]` one, which only
//! reads or hands something over. An `async` method starts on a worker, and
//! everything it spawns stays there: `fetch`, sockets, timers and IndexedDB all
//! work on a worker's event loop too. Natively nothing changes.

use flutter_rust_bridge::for_generated::{
    BaseCodec, Executor, NoOpErrorListener, SimpleAsyncRuntime, SimpleExecutor, SimpleHandler,
    SimpleThreadPool, TaskContext, TaskInfo, TaskRetFutTrait,
};
use std::future::Future;

#[cfg(not(target_arch = "wasm32"))]
type Pool = SimpleThreadPool;
#[cfg(target_arch = "wasm32")]
type Pool = &'static std::thread::LocalKey<SimpleThreadPool>;

type Inner = SimpleExecutor<NoOpErrorListener, Pool, SimpleAsyncRuntime>;

pub type AppHandler = SimpleHandler<OffThePage, NoOpErrorListener>;

/// The bridge's own executor, with `async` calls moved off a page's thread.
pub struct OffThePage(Inner);

#[cfg(not(target_arch = "wasm32"))]
fn pool() -> Pool {
    Pool::default()
}

#[cfg(target_arch = "wasm32")]
fn pool() -> Pool {
    // Dart only ever calls from the page, so there is one pool.
    thread_local! {
        static POOL: SimpleThreadPool = SimpleThreadPool::default();
    }
    &POOL
}

fn inner(pool: Pool) -> Inner {
    SimpleExecutor::new(NoOpErrorListener, pool, Default::default())
}

pub(crate) fn handler() -> AppHandler {
    // The check the bridge's default handler makes.
    assert_eq!(
        crate::frb_generated::FLUTTER_RUST_BRIDGE_CODEGEN_VERSION,
        flutter_rust_bridge::for_generated::FLUTTER_RUST_BRIDGE_RUNTIME_VERSION,
        "the generated bridge and flutter_rust_bridge are different versions"
    );
    SimpleHandler::new(OffThePage(inner(pool())), NoOpErrorListener)
}

impl Executor for OffThePage {
    fn execute_normal<Rust2DartCodec, TaskFn>(&self, task_info: TaskInfo, task: TaskFn)
    where
        TaskFn: FnOnce(TaskContext) -> Result<Rust2DartCodec::Message, Rust2DartCodec::Message>
            + Send
            + 'static,
        Rust2DartCodec: BaseCodec,
    {
        self.0
            .execute_normal::<Rust2DartCodec, TaskFn>(task_info, task);
    }

    fn execute_sync<Rust2DartCodec, SyncTaskFn>(
        &self,
        task_info: TaskInfo,
        sync_task: SyncTaskFn,
    ) -> Rust2DartCodec::Message
    where
        SyncTaskFn: FnOnce() -> Result<Rust2DartCodec::Message, Rust2DartCodec::Message>,
        Rust2DartCodec: BaseCodec,
    {
        self.0
            .execute_sync::<Rust2DartCodec, SyncTaskFn>(task_info, sync_task)
    }

    #[cfg(not(target_arch = "wasm32"))]
    fn execute_async<Rust2DartCodec, TaskFn, TaskRetFut>(&self, task_info: TaskInfo, task: TaskFn)
    where
        TaskFn: FnOnce(TaskContext) -> TaskRetFut + Send + 'static,
        TaskRetFut: Future<Output = Result<Rust2DartCodec::Message, Rust2DartCodec::Message>>
            + TaskRetFutTrait,
        Rust2DartCodec: BaseCodec,
    {
        self.0
            .execute_async::<Rust2DartCodec, TaskFn, TaskRetFut>(task_info, task);
    }

    #[cfg(target_arch = "wasm32")]
    fn execute_async<Rust2DartCodec, TaskFn, TaskRetFut>(&self, task_info: TaskInfo, task: TaskFn)
    where
        TaskFn: FnOnce(TaskContext) -> TaskRetFut + Send + 'static,
        TaskRetFut: Future<Output = Result<Rust2DartCodec::Message, Rust2DartCodec::Message>>
            + TaskRetFutTrait,
        Rust2DartCodec: BaseCodec,
    {
        use flutter_rust_bridge::for_generated::wasm_bindgen::{JsCast, JsValue};
        use flutter_rust_bridge::for_generated::{MessagePort, TransferClosure};
        let TaskInfo {
            port,
            debug_name,
            mode,
        } = task_info;
        // The `MessagePort` Dart waits on for this one answer. A JavaScript
        // value belongs to one thread, so it is moved by the browser rather
        // than by the closure.
        let port: JsValue = port.expect("an async call has a port to answer on").into();
        let start = move |moved: &[JsValue]| {
            let task_info = TaskInfo {
                port: Some(moved[0].clone().unchecked_into::<MessagePort>()),
                debug_name,
                mode,
            };
            // `task` is first called here, so its future is made, polled and
            // dropped on this worker. The worker takes other calls between two
            // polls of it, as any event loop does.
            inner(pool()).execute_async::<Rust2DartCodec, TaskFn, TaskRetFut>(task_info, task);
        };
        let call = TransferClosure::new(vec![port.clone()], vec![port], start);
        self.0.thread_pool().with(|pool| {
            pool.execute(call)
                .expect("a worker could not be started for this call")
        });
    }
}
