//! `Host::post_to_main` against a fake host: the closure is released exactly once, whatever the host answers.

use std::ffi::c_void;
use std::sync::atomic::{AtomicI32, AtomicUsize, Ordering};
use znotes_plugin::sys::*;
use znotes_plugin::*;

static ANSWER: AtomicI32 = AtomicI32::new(ZN_OK);
static RUNS: AtomicUsize = AtomicUsize::new(0);
static DROPS: AtomicUsize = AtomicUsize::new(0);

type Callback = Option<unsafe extern "C" fn(*mut c_void)>;

/// As the host: runs the job, or gives the data back and says STALE, or refuses it untouched.
unsafe extern "C" fn post_to_main(_: ZnPlugin, run: Callback, data: *mut c_void, drop: Callback) -> ZnStatus {
    let answer = ANSWER.load(Ordering::SeqCst);
    match answer {
        ZN_OK => unsafe { run.unwrap()(data) },
        ZN_ERR_STALE => unsafe { drop.unwrap()(data) },
        _ => {}
    }
    answer
}

struct Counted;

impl Drop for Counted {
    fn drop(&mut self) {
        DROPS.fetch_add(1, Ordering::SeqCst);
    }
}

struct Test;

impl Plugin for Test {
    fn init(_: Host) -> Result<Self> {
        Ok(Test)
    }
    fn on_command(&mut self, host: Host, _: &str, _: Option<Doc>) -> Result<()> {
        let data = Counted;
        host.post_to_main(move |_| {
            let _data = data;
            RUNS.fetch_add(1, Ordering::SeqCst);
        })
    }
}

znotes_plugin!(Test);

#[test]
fn data_is_released_exactly_once() {
    let mut host: ZnHostApiV1 = unsafe { std::mem::zeroed() };
    host.struct_size = std::mem::size_of::<ZnHostApiV1>() as u32;
    host.api_version = ZN_ABI_VERSION;
    host.draft_revision = ZN_ABI_DRAFT_REVISION;
    host.post_to_main = Some(post_to_main);
    let host: &'static ZnHostApiV1 = Box::leak(Box::new(host));
    let mut plugin: ZnPluginApiV1 = unsafe { std::mem::zeroed() };
    plugin.struct_size = std::mem::size_of::<ZnPluginApiV1>() as u32;
    assert_eq!(unsafe { znotes_plugin_entry_v1(host, &mut plugin) }, ZN_OK);
    assert_eq!(unsafe { plugin.init.unwrap()(plugin.ctx, 1) }, ZN_OK);

    for (answer, runs) in [(ZN_OK, 1), (ZN_ERR_STALE, 0), (ZN_ERR_INVALID_ARG, 0)] {
        ANSWER.store(answer, Ordering::SeqCst);
        RUNS.store(0, Ordering::SeqCst);
        DROPS.store(0, Ordering::SeqCst);
        let id = "post";
        let rc = unsafe { plugin.on_command.unwrap()(plugin.ctx, ZnStr { ptr: id.as_ptr().cast(), len: id.len() }, 0) };
        assert_eq!(rc, answer);
        assert_eq!(RUNS.load(Ordering::SeqCst), runs, "runs, answer {answer}");
        assert_eq!(DROPS.load(Ordering::SeqCst), 1, "releases, answer {answer}");
    }
}
