//! The SDK against a fake host table: entry fills the table, a new plugin value per init, panics become
//! report_error + ZN_ERR_PANIC, commands are registered with the right strings.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Mutex;
use znotes_plugin::sys::*;
use znotes_plugin::*;

static REPORTED: Mutex<Vec<String>> = Mutex::new(Vec::new());
static COMMANDS: Mutex<Vec<(String, String, String, String)>> = Mutex::new(Vec::new());
static INITS: AtomicUsize = AtomicUsize::new(0);
static DROPS: AtomicUsize = AtomicUsize::new(0);

unsafe fn s(z: ZnStr) -> String {
    if z.len == 0 {
        return String::new();
    }
    String::from_utf8(unsafe { std::slice::from_raw_parts(z.ptr.cast::<u8>(), z.len) }.to_vec()).unwrap()
}

unsafe extern "C" fn report_error(_: ZnPlugin, msg: ZnStr) {
    REPORTED.lock().unwrap().push(unsafe { s(msg) });
}

unsafe extern "C" fn register_command(_: ZnPlugin, d: *const ZnCommandDesc) -> ZnStatus {
    let d = unsafe { &*d };
    assert_eq!(d.struct_size as usize, std::mem::size_of::<ZnCommandDesc>());
    COMMANDS.lock().unwrap().push(unsafe { (s(d.id), s(d.title_ru), s(d.title_en), s(d.shortcut)) });
    ZN_OK
}

fn host_table() -> &'static ZnHostApiV1 {
    let mut t: ZnHostApiV1 = unsafe { std::mem::zeroed() };
    t.struct_size = std::mem::size_of::<ZnHostApiV1>() as u32;
    t.api_version = ZN_ABI_VERSION;
    t.draft_revision = ZN_ABI_DRAFT_REVISION;
    t.report_error = Some(report_error);
    t.register_command = Some(register_command);
    Box::leak(Box::new(t))
}

struct Test {
    n: usize,
}

impl Plugin for Test {
    fn init(host: Host) -> Result<Self> {
        host.register_command(&Command::new("go", "Пуск", "Go").shortcut("cmd+shift+k"))?;
        Ok(Test { n: INITS.fetch_add(1, Ordering::SeqCst) })
    }
    fn on_command(&mut self, _: Host, id: &str, _: Option<Doc>) -> Result<()> {
        match id {
            "go" => Ok(()),
            "nothing" => Err(Error::PLUGIN),
            "panic" => panic!("boom {}", self.n),
            _ => Err(Error::NOT_FOUND),
        }
    }
}

impl Drop for Test {
    fn drop(&mut self) {
        DROPS.fetch_add(1, Ordering::SeqCst);
    }
}

znotes_plugin!(Test);

fn new_instance(me: ZnPlugin) -> ZnPluginApiV1 {
    let mut out: ZnPluginApiV1 = unsafe { std::mem::zeroed() };
    out.struct_size = std::mem::size_of::<ZnPluginApiV1>() as u32;
    assert_eq!(unsafe { znotes_plugin_entry_v1(host_table(), &mut out) }, ZN_OK);
    assert_eq!(out.struct_size as usize, std::mem::size_of::<ZnPluginApiV1>());
    assert_eq!(unsafe { out.init.unwrap()(out.ctx, me) }, ZN_OK);
    out
}

fn cmd(t: &ZnPluginApiV1, id: &str) -> ZnStatus {
    unsafe { t.on_command.unwrap()(t.ctx, ZnStr { ptr: id.as_ptr().cast(), len: id.len() }, 7) }
}

#[test]
fn lifecycle_commands_and_panics() {
    // (one test: the statics are shared)
    assert_eq!(znotes_plugin_abi_version(), ZN_ABI_VERSION);
    assert_eq!(znotes_plugin_abi_draft_revision(), ZN_ABI_DRAFT_REVISION);

    let a = new_instance(1);
    assert_eq!(COMMANDS.lock().unwrap()[0], ("go".into(), "Пуск".into(), "Go".into(), "cmd+shift+k".into()));
    assert_eq!(cmd(&a, "go"), ZN_OK);
    assert_eq!(cmd(&a, "nothing"), ZN_ERR_PLUGIN);
    assert_eq!(cmd(&a, "zzz"), ZN_ERR_NOT_FOUND);
    unsafe { a.deinit.unwrap()(a.ctx) };
    assert_eq!(DROPS.load(Ordering::SeqCst), 1, "deinit drops the plugin");

    // Enabling again creates a new value.
    let b = new_instance(2);
    assert_eq!(INITS.load(Ordering::SeqCst), 2);
    assert_eq!(cmd(&b, "panic"), ZN_ERR_PANIC);
    assert_eq!(REPORTED.lock().unwrap().as_slice(), ["panic: boom 1".to_string()]);
    assert_eq!(DROPS.load(Ordering::SeqCst), 1, "a panicked plugin is not dropped");
    // The host never calls it again; if it did, the SDK answers without touching the plugin.
    assert_eq!(cmd(&b, "go"), ZN_ERR_PLUGIN);
}

#[test]
fn entry_respects_host_capacity_and_version() {
    // A host whose table is smaller than ours: only `cap` bytes are written.
    let size = std::mem::size_of::<ZnPluginApiV1>();
    let mut table = std::mem::MaybeUninit::<ZnPluginApiV1>::uninit();
    let out = table.as_mut_ptr();
    unsafe { std::ptr::write_bytes(out.cast::<u8>(), 0xAA, size) };
    let cap = std::mem::offset_of!(ZnPluginApiV1, on_command) + 8;
    unsafe { (*out).struct_size = cap as u32 };
    assert_eq!(unsafe { znotes_plugin_entry_v1(host_table(), out) }, ZN_OK);
    let bytes = unsafe { std::slice::from_raw_parts(out.cast::<u8>(), size) };
    assert!(bytes[cap..].iter().all(|&b| b == 0xAA), "nothing written past the host's capacity");

    let mut t: ZnHostApiV1 = *host_table();
    t.draft_revision = ZN_ABI_DRAFT_REVISION + 1;
    let mut o: ZnPluginApiV1 = unsafe { std::mem::zeroed() };
    o.struct_size = std::mem::size_of::<ZnPluginApiV1>() as u32;
    assert_eq!(unsafe { znotes_plugin_entry_v1(&t, &mut o) }, ZN_ERR_UNSUPPORTED);
}
