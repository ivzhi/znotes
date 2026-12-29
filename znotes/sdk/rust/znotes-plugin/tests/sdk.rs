//! The SDK against a fake host table: entry fills the table, a new plugin value per init, panics become
//! report_error + ZN_ERR_PANIC, commands are registered with the right strings.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Mutex;
use znotes_plugin::sys::*;
use znotes_plugin::*;

static REPORTED: Mutex<Vec<String>> = Mutex::new(Vec::new());
static COMMANDS: Mutex<Vec<(String, String, String, String)>> = Mutex::new(Vec::new());
static PICKED: Mutex<Vec<String>> = Mutex::new(Vec::new());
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
    FLAGS.lock().unwrap().push(d.flags);
    COMMANDS.lock().unwrap().push(unsafe { (s(d.id), s(d.title_ru), s(d.title_en), s(d.shortcut)) });
    ZN_OK
}

static FLAGS: Mutex<Vec<u32>> = Mutex::new(Vec::new());
static STATUSES: Mutex<Vec<String>> = Mutex::new(Vec::new());
static PANELS: Mutex<Vec<u32>> = Mutex::new(Vec::new());

unsafe extern "C" fn set_status(_: ZnPlugin, doc: ZnDoc, text: ZnStr) -> ZnStatus {
    assert_eq!(doc, 7);
    STATUSES.lock().unwrap().push(unsafe { s(text) });
    ZN_OK
}

unsafe extern "C" fn panel_create(_: ZnPlugin, _: ZnDoc, d: *const ZnPanelDesc, out: *mut ZnPanel) -> ZnStatus {
    PANELS.lock().unwrap().push(unsafe { (*d).kind });
    unsafe { *out = 9 };
    ZN_OK
}

unsafe extern "C" fn has_capability(name: ZnStr) -> bool {
    ["panels.cover", "commands.any_tab"].contains(&unsafe { s(name) }.as_str())
}

unsafe extern "C" fn has_no_capability(_: ZnStr) -> bool {
    false
}

/// `host.language` and `translate` of a plugin that is built in (instances from 100 on) or not.
static LANGUAGE: Mutex<&str> = Mutex::new("en");

fn give(text: &str, out: *mut ZnBuf) -> ZnStatus {
    let bytes = Box::leak(text.as_bytes().to_vec().into_boxed_slice()); // buf_free of this host does nothing
    unsafe { *out = ZnBuf { ptr: bytes.as_mut_ptr(), len: bytes.len() } };
    ZN_OK
}

unsafe extern "C" fn setting_string(_: ZnPlugin, key: ZnStr, out: *mut ZnBuf) -> ZnStatus {
    assert_eq!(unsafe { s(key) }, "host.language");
    give(*LANGUAGE.lock().unwrap(), out)
}

unsafe extern "C" fn translate(me: ZnPlugin, en: ZnStr, out: *mut ZnBuf) -> ZnStatus {
    if me >= 100 && unsafe { s(en) } == "Split" {
        return give("Geteilt", out);
    }
    ZN_ERR_NOT_FOUND
}

fn host_table() -> &'static ZnHostApiV1 {
    let mut t: ZnHostApiV1 = unsafe { std::mem::zeroed() };
    t.struct_size = std::mem::size_of::<ZnHostApiV1>() as u32;
    t.api_version = ZN_ABI_VERSION;
    t.draft_revision = ZN_ABI_DRAFT_REVISION;
    t.report_error = Some(report_error);
    t.register_command = Some(register_command);
    t.setting_string = Some(setting_string);
    t.translate = Some(translate);
    t.set_status = Some(set_status);
    t.panel_create = Some(panel_create);
    t.has_capability = Some(has_capability);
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
    fn on_command(&mut self, host: Host, id: &str, doc: Option<Doc>) -> Result<()> {
        match id {
            "status" => doc.unwrap().set_status("2, имя"),
            "cover" => doc.unwrap().create_panel(&PanelDesc::cover("table", "Table")).map(|_| ()),
            "any" => host.register_command(&Command::titled("any-tab", "Any").any_tab()),
            "go" => Ok(()),
            "texts" => {
                let pick = |texts: &[(&str, &str)]| host.text(texts).into_owned();
                *PICKED.lock().unwrap() = vec![
                    pick(&[("ru", "Сплит"), ("en", "Split"), ("es", "Dividir")]),
                    pick(&[("ru", "Ещё"), ("en", "More"), ("PT", "Mais"), ("pt_br", "Mais!"), ("de", "")]),
                    pick(&[("ru", "Одна")]),
                    pick(&[]),
                ];
                host.register_command(&Command::titled("own", &pick(&[("en", "One"), ("es", "Uno")])))
            }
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

fn new_instance_of(host: &ZnHostApiV1, me: ZnPlugin) -> ZnPluginApiV1 {
    let mut out: ZnPluginApiV1 = unsafe { std::mem::zeroed() };
    out.struct_size = std::mem::size_of::<ZnPluginApiV1>() as u32;
    assert_eq!(unsafe { znotes_plugin_entry_v1(host, &mut out) }, ZN_OK);
    assert_eq!(unsafe { out.init.unwrap()(out.ctx, me) }, ZN_OK);
    out
}

fn texts_of_a_plugin() {
    let texts = |t: &ZnPluginApiV1, language: &'static str| {
        *LANGUAGE.lock().unwrap() = language;
        assert_eq!(cmd(t, "texts"), ZN_OK);
        PICKED.lock().unwrap().clone()
    };
    let own = new_instance(3);
    assert_eq!(texts(&own, "ru"), ["Сплит", "Ещё", "Одна", ""]);
    assert_eq!(texts(&own, "en"), ["Split", "More", "Одна", ""]);
    assert_eq!(texts(&own, "es"), ["Dividir", "More", "Одна", ""]);
    let last = COMMANDS.lock().unwrap().last().unwrap().clone();
    assert_eq!(last, ("own".into(), "".into(), "Uno".into(), "".into()), "one title, for every language");
    assert_eq!(texts(&own, "es-MX")[0], "Dividir", "the language without its region");
    assert_eq!(texts(&own, "pt-BR")[1], "Mais!", "the exact code first, however it is spelled");
    assert_eq!(texts(&own, "pt-PT")[1], "Mais");
    assert_eq!(texts(&own, "de"), ["Split", "More", "Одна", ""], "an empty text is no translation");
    // Built in: the language plugin comes before the plugin's own Spanish.
    let builtin = new_instance(100);
    assert_eq!(texts(&builtin, "es"), ["Geteilt", "More", "Одна", ""]);

    // An older znotes: its table ends before `translate`, and what lies there is not a function.
    let mut old: ZnHostApiV1 = *host_table();
    old.struct_size = std::mem::offset_of!(ZnHostApiV1, translate) as u32;
    let old = new_instance_of(Box::leak(Box::new(old)), 101);
    assert_eq!(texts(&old, "es")[0], "Dividir");
    for t in [own, builtin, old] {
        unsafe { t.deinit.unwrap()(t.ctx) };
    }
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

    texts_of_a_plugin();
    additions_after_the_final_revision();
}

fn additions_after_the_final_revision() {
    let new = new_instance(4);
    for id in ["status", "cover", "any"] {
        assert_eq!(cmd(&new, id), ZN_OK, "{id}");
    }
    assert_eq!(STATUSES.lock().unwrap().as_slice(), ["2, имя"]);
    assert_eq!(PANELS.lock().unwrap().as_slice(), [ZN_PANEL_COVER]);
    assert_eq!(FLAGS.lock().unwrap().last(), Some(&ZN_CMD_ANY_TAB));
    assert_eq!(FLAGS.lock().unwrap()[0], 0, "an ordinary command");

    // An older znotes: a shorter table and no such capabilities. It would refuse the panel and ignore the flag.
    let mut old: ZnHostApiV1 = *host_table();
    old.struct_size = std::mem::offset_of!(ZnHostApiV1, set_status) as u32;
    old.has_capability = Some(has_no_capability);
    let old = new_instance_of(Box::leak(Box::new(old)), 5);
    let registered = FLAGS.lock().unwrap().len();
    for id in ["status", "cover", "any"] {
        assert_eq!(cmd(&old, id), ZN_ERR_UNSUPPORTED, "{id}");
    }
    assert_eq!(FLAGS.lock().unwrap().len(), registered);
    assert_eq!((STATUSES.lock().unwrap().len(), PANELS.lock().unwrap().len()), (1, 1));
    for t in [new, old] {
        unsafe { t.deinit.unwrap()(t.ctx) };
    }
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
