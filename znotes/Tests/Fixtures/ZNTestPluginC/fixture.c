/*
 * Test plugin in plain C. Tests compile it with clang into a real dylib (one per variant) and load it with dlopen.
 *
 * Variants (-D):
 *   FIX_ABI_VERSION=n      value of znotes_plugin_abi_version (default ZN_ABI_VERSION)
 *   FIX_DRAFT=n            value of znotes_plugin_abi_draft_revision (default ZN_ABI_DRAFT_REVISION)
 *   FIX_NO_ENTRY           do not export znotes_plugin_entry_v1
 *   FIX_TABLE=short|long   plugin table shorter (only the v1 minimum) or longer (extra fields) than the host's
 *   FIX_TABLE_TINY         plugin table below the v1 minimum
 *   FIX_MARKER="..."       build marker written to doc_state by the "marker" command (reinstall test)
 *   FIX_SHORTCUT="..."     shortcut of the "upper" command (default ctrl+cmd+u)
 *   FIX_PANELS             every attached tab gets two hidden panels, "side" and "split" (right edge); deinit
 *                          destroys them
 *   FIX_COVER              every attached tab gets a hidden panel "cover" in place of the text. Only these commands, those
 *                          marked with * work in any tab: cover*, cover-hide, status* ("status:<text>" sets the text in the
 *                          status bar), swap (every ',' of the document becomes ';' in one edit). Commands are logged, too
 *   FIX_TEXTS              only two commands, "three" (ru, en, es) and "one" (a single string), and a toolbar button
 *                          named like "three": the texts are chosen by the plugin, as docs/plugins/api.md says
 *   FIX_BAD_INIT_LOG       init calls log() with a bad string pointer (0x10): crashes at every launch (CrashGuard E2E)
 *
 * Commands: upper (uppercase every selection range, one undo step), panic, fail (ZN_ERR_PLUGIN), weird (unknown
 * code), marker, post (post_to_main), nested (apply_edits inside a command, records event order), report.
 * Crash commands (CrashGuard E2E): crash-abort (abort() in the command, main thread), crash-thread (segfault on a
 * thread the plugin created), crash-thread-abort (abort() there), crash-thread-jump (a call to a bad address there), crash-post (abort() in a post_to_main callback), crash-timer (segfault in a
 * CFRunLoopTimer the run loop fires, no host call around it), crash-host (asks the host to crash inside log()),
 * spin (a plugin thread that keeps running until the process exits). Bad pointers handed to the host (the host
 * crashes reading or writing the plugin's memory): crash-edits (ZnEdit.text), crash-out (active_doc out-pointer),
 * crash-docinfo (doc_info out-struct), crash-timer-log (log() from a CFRunLoopTimer), crash-panel (ZnPanelDesc.id).
 * Panel commands: panel-side-right, panel-side-left, panel-split-right, panel-split-left (show the panel at that edge,
 * recreating it when it exists), panel-show-side, panel-show-split (as created), panel-hide.
 *
 * CUSTOM widgets: every one gets a plain NSView, except the widget with id 404. Both widget functions are logged.
 *
 * With $FIXTURE_EVENT_LOG set, every event is appended to that file as "<type> doc=<handle> value=<value>".
 */
#include <ctype.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include "znotes_plugin.h"

#ifndef FIX_ABI_VERSION
#define FIX_ABI_VERSION ZN_ABI_VERSION
#endif
#ifndef FIX_DRAFT
#define FIX_DRAFT ZN_ABI_DRAFT_REVISION
#endif
#ifndef FIX_MARKER
#define FIX_MARKER "build-1"
#endif
#ifndef FIX_SHORTCUT
#define FIX_SHORTCUT "ctrl+cmd+u"
#endif

static const ZnHostApiV1 *host;
static ZnPlugin self_handle;
static char event_log[8192];
static int posts_run, posts_dropped, inits, deinits;

/* Panels per document. */
static struct { ZnDoc doc; ZnPanel panel[3]; } slots[64];
static const char *const panel_ids[3] = { "side", "split", "cover" };

static ZnStr S(const char *s) { ZnStr r = { s, strlen(s) }; return r; }

static void logf_(const char *s) {
    size_t n = strlen(event_log);
    if (n + strlen(s) + 2 < sizeof(event_log)) { strcat(event_log, s); strcat(event_log, " "); }
}

/* Read by the tests via dlsym. */
const char *fixture_log(void) { return event_log; }
void fixture_clear_log(void) { event_log[0] = 0; }
/* Asks visible_range in TEXT_CHANGED and SCROLL while on; the answers are logged as "<type>:<start>+<length>". */
static bool record_ranges;
void fixture_record_ranges(bool on) { record_ranges = on; }
int fixture_posts_run(void) { return posts_run; }
int fixture_posts_dropped(void) { return posts_dropped; }
int fixture_inits(void) { return inits; }
int fixture_deinits(void) { return deinits; }
const ZnHostApiV1 *fixture_host(void) { return host; }

static void on_post(void *data) { (void)data; posts_run++; }

/* Not a constant: the compiler cannot prove the store is to NULL and turn it into a trap elsewhere. */
uintptr_t fixture_crash_address = 0x10;
__attribute__((noinline)) static void crash_segv(void) {
    volatile int *p = (volatile int *)fixture_crash_address;
    *p = 42;
}
static void *crash_thread(void *arg) { (void)arg; usleep(100 * 1000); crash_segv(); return NULL; }
static void *abort_thread(void *arg) { (void)arg; usleep(100 * 1000); abort(); }
static void *jump_thread(void *arg) {
    (void)arg;
    usleep(100 * 1000);
    int (*volatile bad)(void) = (int (*)(void))fixture_crash_address;
    return (void *)(intptr_t)(bad() + 1); /* not a tail call: the return address stays in the plugin */
}
static void *spin_thread(void *arg) { (void)arg; for (;;) usleep(10 * 1000); return NULL; }
static void on_post_abort(void *data) { (void)data; abort(); }

/* CoreFoundation is already in the process; looked up at run time so the fixture links without frameworks. */
typedef void *(*TimerCreateFn)(void *, double, double, unsigned long, long, void (*)(void *, void *), void *);
static ZnStr bad_str(void) { ZnStr r = { (const char *)fixture_crash_address, 5 }; return r; }
static void on_timer(void *timer, void *info) { (void)timer; (void)info; crash_segv(); }
static void on_timer_log(void *timer, void *info) { (void)timer; (void)info; host->log(self_handle, 1, bad_str()); }
static ZnStatus start_crash_timer(void (*fire)(void *, void *)) {
    TimerCreateFn create = (TimerCreateFn)dlsym(RTLD_DEFAULT, "CFRunLoopTimerCreate");
    double (*now)(void) = (double (*)(void))dlsym(RTLD_DEFAULT, "CFAbsoluteTimeGetCurrent");
    void *(*main_loop)(void) = (void *(*)(void))dlsym(RTLD_DEFAULT, "CFRunLoopGetMain");
    void (*add)(void *, void *, void *) = (void (*)(void *, void *, void *))dlsym(RTLD_DEFAULT, "CFRunLoopAddTimer");
    void **common = (void **)dlsym(RTLD_DEFAULT, "kCFRunLoopCommonModes");
    if (!create || !now || !main_loop || !add || !common) return ZN_ERR_UNSUPPORTED;
    void *t = create(NULL, now() + 0.1, 0, 0, 0, fire, NULL);
    add(main_loop(), t, *common);
    return ZN_OK;
}
static ZnPanel *panel_slot(ZnDoc doc, int kind) {
    int empty = -1;
    for (int i = 0; i < 64; i++) {
        if (slots[i].doc == doc) return &slots[i].panel[kind];
        if (slots[i].doc == 0 && empty < 0) empty = i;
    }
    if (empty < 0) empty = 0;
    memset(&slots[empty], 0, sizeof slots[empty]);
    slots[empty].doc = doc;
    return &slots[empty].panel[kind];
}
static ZnStatus create_panel(ZnDoc doc, int kind, uint32_t edge) {
    ZnPanelDesc d;
    memset(&d, 0, sizeof d);
    d.struct_size = sizeof d;
    d.kind = (uint32_t)kind; d.edge = edge; d.id = S(panel_ids[kind]); d.title = S("Fixture");
    return host->panel_create(self_handle, doc, &d, panel_slot(doc, kind));
}
static ZnStatus show_panel(ZnDoc doc, int kind, uint32_t edge) {
    ZnPanel *p = panel_slot(doc, kind);
    if (*p) host->panel_destroy(self_handle, *p); /* ZN_ERR_STALE is fine */
    ZnStatus rc = create_panel(doc, kind, edge);
    return rc == ZN_OK ? host->panel_set_visible(self_handle, *p, true) : rc;
}
static void on_drop(void *data) { (void)data; posts_dropped++; }

#ifdef FIX_TEXTS
/* Chosen texts live as long as the plugin. */
static char chosen[256];

static ZnStr choose_text(const char *const (*texts)[2], size_t n) {
    ZnBuf b = { NULL, 0 };
    const char *en = "";
    for (size_t i = 0; i < n; i++) if (!strcmp(texts[i][0], "en")) en = texts[i][1];
    /* 1. The language plugin (built-in plugins only). An older host has no such function. */
    if (host->struct_size >= offsetof(ZnHostApiV1, translate) + sizeof(void *)
        && host->translate(self_handle, S(en), &b) == ZN_OK) {
        snprintf(chosen, sizeof chosen, "%.*s", (int)b.len, (const char *)b.ptr);
        host->buf_free(b.ptr);
        return S(chosen);
    }
    /* 2. This very language, then without the region. */
    char tag[32] = "en";
    if (host->setting_string(self_handle, S("host.language"), &b) == ZN_OK) {
        snprintf(tag, sizeof tag, "%.*s", (int)b.len, (const char *)b.ptr);
        host->buf_free(b.ptr);
    }
    for (;;) {
        for (size_t i = 0; i < n; i++) if (!strcmp(texts[i][0], tag)) return S(texts[i][1]);
        char *cut = strrchr(tag, '-');
        if (!cut) break;
        *cut = 0;
    }
    /* 3. English. */
    return S(en);
}
#endif

static ZnStatus register_all(void) {
    ZnCommandDesc d;
    memset(&d, 0, sizeof d);
    d.struct_size = sizeof d;
#ifdef FIX_TEXTS
    static const char *const three[][2] = { { "ru", "Три" }, { "en", "Three" }, { "es", "Tres" } };
    d.id = S("three"); d.title_en = choose_text(three, 3);
    ZnStatus rc = host->register_command(self_handle, &d);
    if (rc != ZN_OK) return rc;
    ZnToolbarItem button;
    memset(&button, 0, sizeof button);
    button.id = S("button"); button.title = d.title_en; button.command_id = d.id;
    ZnArray buttons = { &button, 1, sizeof button };
    if ((rc = host->set_toolbar(self_handle, 0, buttons)) != ZN_OK) return rc;
    d.id = S("one"); d.title_ru = S("Одна"); d.title_en = S("");
    return host->register_command(self_handle, &d);
#endif
#ifdef FIX_COVER
    static const struct { const char *id; uint32_t flags; } cover[] = {
        { "cover", ZN_CMD_ANY_TAB }, { "cover-hide", 0 }, { "status", ZN_CMD_ANY_TAB }, { "swap", 0 } };
    for (size_t i = 0; i < sizeof cover / sizeof cover[0]; i++) {
        d.id = d.title_en = S(cover[i].id); d.flags = cover[i].flags;
        ZnStatus rc = host->register_command(self_handle, &d);
        if (rc != ZN_OK) return rc;
    }
    return ZN_OK;
#endif
    d.id = S("upper"); d.title_ru = S("В верхний регистр"); d.title_en = S("Uppercase"); d.shortcut = S(FIX_SHORTCUT);
    host->register_command(self_handle, &d);
    const char *others[] = { "panic", "fail", "weird", "marker", "post", "nested", "report",
                             "crash-abort", "crash-thread", "crash-thread-abort", "crash-thread-jump", "crash-post", "crash-timer", "crash-host", "spin",
                             "crash-edits", "crash-out", "crash-docinfo", "crash-timer-log", "crash-panel",
                             "panel-side-right", "panel-side-left", "panel-split-right", "panel-split-left",
                             "panel-show-side", "panel-show-split", "panel-hide" };
    for (size_t i = 0; i < sizeof others / sizeof others[0]; i++) {
        d.id = S(others[i]); d.title_ru = S(others[i]); d.title_en = S(""); d.shortcut = S("");
        host->register_command(self_handle, &d);
    }
    ZnToolbarItem item;
    memset(&item, 0, sizeof item);
    item.kind = ZN_TB_BUTTON;
    item.id = S("upper-button"); item.title = S("AA"); item.symbol = S("textformat.size.larger"); item.command_id = S("upper");
    ZnArray items = { &item, 1, sizeof item };
    return host->set_toolbar(self_handle, 0, items);
}

static ZnStatus fx_init(void *ctx, ZnPlugin self) {
    (void)ctx;
    self_handle = self;
    inits++;
    memset(slots, 0, sizeof slots);
#ifdef FIX_BAD_INIT_LOG
    host->log(self, 1, bad_str());
#endif
    return register_all();
}

static void fx_deinit(void *ctx) {
    (void)ctx;
    deinits++;
    logf_("deinit");
#ifdef FIX_PANELS
    for (int i = 0; i < 64; i++)
        for (int k = 0; k < 2; k++)
            if (slots[i].panel[k]) host->panel_destroy(self_handle, slots[i].panel[k]);
#endif
}

static void log_to_file(const char *line) {
    const char *path = getenv("FIXTURE_EVENT_LOG");
    FILE *f = path ? fopen(path, "a") : NULL;
    if (!f) return;
    fputs(line, f);
    fclose(f);
}

static ZnStatus fx_event(void *ctx, const ZnEvent *e) {
    (void)ctx;
    char buf[64];
    snprintf(buf, sizeof buf, "ev%u", e->type);
    logf_(buf);
    if (record_ranges && (e->type == ZN_EV_TEXT_CHANGED || e->type == ZN_EV_SCROLL)) {
        ZnRange r = { 0, 0 };
        ZnStatus rc = host->visible_range(self_handle, e->doc, &r);
        if (rc != ZN_OK) return rc;
        snprintf(buf, sizeof buf, "%u:%u+%u", e->type, r.start, r.len);
        logf_(buf);
    }
    if (e->type == ZN_EV_WIDGET) {
        snprintf(buf, sizeof buf, "widget%llu=%g", (unsigned long long)e->deco_id, e->value);
        logf_(buf);
    }
    if (e->type == ZN_EV_HOST_COMMAND_DONE) {
        snprintf(buf, sizeof buf, "%.*s=%g", (int)e->key.len, e->key.ptr, e->value);
        logf_(buf);
    }
    snprintf(buf, sizeof buf, "%u doc=%llu value=%g\n", e->type, (unsigned long long)e->doc, e->value);
    log_to_file(buf);
#ifdef FIX_COVER
    if (e->type == ZN_EV_DOC_ATTACHED) return create_panel(e->doc, ZN_PANEL_COVER, ZN_EDGE_RIGHT);
#endif
#ifdef FIX_PANELS
    if (e->type == ZN_EV_DOC_ATTACHED) {
        ZnStatus rc = create_panel(e->doc, 0, ZN_EDGE_RIGHT);
        return rc == ZN_OK ? create_panel(e->doc, 1, ZN_EDGE_RIGHT) : rc;
    }
#endif
    return ZN_OK;
}

static ZnStatus uppercase(ZnDoc doc) {
    ZnDocInfo info;
    memset(&info, 0, sizeof info);
    info.struct_size = sizeof info;
    ZnStatus rc = host->doc_info(self_handle, doc, &info);
    if (rc != ZN_OK) return rc;
    host->buf_free(info.path.ptr);
    ZnSelection sel;
    memset(&sel, 0, sizeof sel);
    sel.struct_size = sizeof sel;
    if ((rc = host->get_selection(self_handle, doc, &sel)) != ZN_OK) return rc;
    const ZnRange *ranges = sel.ranges.ptr;
    size_t n = sel.ranges.n;
    ZnEdit *edits = calloc(n ? n : 1, sizeof(ZnEdit));
    ZnBuf *texts = calloc(n ? n : 1, sizeof(ZnBuf));
    size_t m = 0;
    for (size_t i = 0; i < n; i++) {
        const ZnRange *r = (const ZnRange *)((const char *)ranges + i * sel.ranges.elem_size);
        if (r->len == 0) continue;
        if ((rc = host->doc_text(self_handle, doc, *r, &texts[m])) != ZN_OK) break;
        for (size_t k = 0; k < texts[m].len; k++) texts[m].ptr[k] = (uint8_t)toupper(texts[m].ptr[k]);
        edits[m].range = *r;
        edits[m].text.ptr = (const char *)texts[m].ptr;
        edits[m].text.len = texts[m].len;
        m++;
    }
    if (rc == ZN_OK) {
        if (m == 0) rc = ZN_ERR_PLUGIN; /* nothing selected */
        else {
            ZnArray a = { edits, m, sizeof(ZnEdit) };
            rc = host->apply_edits(self_handle, doc, info.rev, a, S("Uppercase"));
        }
    }
    for (size_t i = 0; i < m; i++) host->buf_free(texts[i].ptr);
    free(edits);
    free(texts);
    host->buf_free((void *)sel.ranges.ptr);
    return rc;
}

#ifdef FIX_COVER
static double now_ms(void) { return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6; }

static ZnStatus swap_commas(ZnDoc doc) {
    ZnDocInfo info;
    memset(&info, 0, sizeof info);
    info.struct_size = sizeof info;
    ZnStatus rc = host->doc_info(self_handle, doc, &info);
    if (rc != ZN_OK) return rc;
    host->buf_free(info.path.ptr);
    ZnRange all = { 0, info.length };
    ZnBuf text;
    double start = now_ms();
    if ((rc = host->doc_text(self_handle, doc, all, &text)) != ZN_OK) return rc;
    double read = now_ms();
    for (size_t i = 0; i < text.len; i++) if (text.ptr[i] == ',') text.ptr[i] = ';';
    ZnEdit e = { all, { (const char *)text.ptr, text.len } };
    ZnArray a = { &e, 1, sizeof e };
    double swapped = now_ms();
    rc = host->apply_edits(self_handle, doc, info.rev, a, S("Swap"));
    char line[128];
    snprintf(line, sizeof line, "swap read=%.0f apply=%.0f rc=%d\n", read - start, now_ms() - swapped, rc);
    log_to_file(line);
    host->buf_free(text.ptr);
    return rc;
}

static ZnStatus cover_command(ZnStr id, ZnDoc doc) {
    char line[128];
    snprintf(line, sizeof line, "command %.*s doc=%llu\n", (int)id.len, id.ptr, (unsigned long long)doc);
    log_to_file(line);
    logf_("command");
    if (id.len == 5 && !memcmp(id.ptr, "cover", 5)) return host->panel_set_visible(self_handle, *panel_slot(doc, ZN_PANEL_COVER), true);
    if (id.len == 10 && !memcmp(id.ptr, "cover-hide", 10)) return host->panel_set_visible(self_handle, *panel_slot(doc, ZN_PANEL_COVER), false);
    if (id.len == 4 && !memcmp(id.ptr, "swap", 4)) return swap_commas(doc);
    if (id.len >= 6 && !memcmp(id.ptr, "status", 6)) {
        size_t skip = id.len > 6 ? 7 : 6;
        ZnStr text = { id.ptr + skip, id.len - skip };
        return host->set_status(self_handle, doc, text);
    }
    return ZN_ERR_NOT_FOUND;
}
#endif

static ZnStatus fx_command(void *ctx, ZnStr id, ZnDoc doc) {
    (void)ctx;
#ifdef FIX_COVER
    return cover_command(id, doc);
#endif
    char name[64] = { 0 };
    memcpy(name, id.ptr, id.len < 63 ? id.len : 63);
    if (!strcmp(name, "upper")) return uppercase(doc);
    if (!strcmp(name, "panic")) { host->report_error(self_handle, S("boom from fixture")); return ZN_ERR_PANIC; }
    if (!strcmp(name, "fail")) return ZN_ERR_PLUGIN;
    if (!strcmp(name, "weird")) return 12345;
    if (!strcmp(name, "report")) { host->report_error(self_handle, S("reported by fixture")); return ZN_OK; }
    if (!strcmp(name, "marker")) return host->doc_state_set(self_handle, doc, S(FIX_MARKER));
    if (!strcmp(name, "crash-abort")) abort();
    if (!strncmp(name, "crash-thread", 12) || !strcmp(name, "spin")) {
        void *(*body)(void *) = !strcmp(name, "crash-thread") ? crash_thread : !strcmp(name, "crash-thread-abort") ? abort_thread
            : !strcmp(name, "crash-thread-jump") ? jump_thread : spin_thread;
        pthread_t t;
        if (pthread_create(&t, NULL, body, NULL) != 0) return ZN_ERR_UNSUPPORTED;
        pthread_detach(t);
        return ZN_OK;
    }
    if (!strcmp(name, "crash-post")) return host->post_to_main(self_handle, on_post_abort, NULL, NULL);
    if (!strcmp(name, "crash-timer")) return start_crash_timer(on_timer);
    if (!strcmp(name, "crash-timer-log")) return start_crash_timer(on_timer_log);
    if (!strncmp(name, "panel-side-", 11)) return show_panel(doc, 0, name[11] == 'l' ? ZN_EDGE_LEFT : ZN_EDGE_RIGHT);
    if (!strncmp(name, "panel-split-", 12)) return show_panel(doc, 1, name[12] == 'l' ? ZN_EDGE_LEFT : ZN_EDGE_RIGHT);
    if (!strcmp(name, "panel-show-side")) return host->panel_set_visible(self_handle, *panel_slot(doc, 0), true);
    if (!strcmp(name, "panel-show-split")) return host->panel_set_visible(self_handle, *panel_slot(doc, 1), true);
    if (!strcmp(name, "panel-hide")) {
        for (int k = 0; k < 2; k++) if (*panel_slot(doc, k)) host->panel_set_visible(self_handle, *panel_slot(doc, k), false);
        return ZN_OK;
    }
    if (!strcmp(name, "crash-panel")) {
        ZnPanelDesc d;
        ZnPanel p;
        memset(&d, 0, sizeof d);
        d.struct_size = sizeof d;
        d.id = bad_str();
        return host->panel_create(self_handle, doc, &d, &p);
    }
    if (!strcmp(name, "crash-out")) return host->active_doc(self_handle, (ZnDoc *)fixture_crash_address);
    if (!strcmp(name, "crash-docinfo")) return host->doc_info(self_handle, doc, (ZnDocInfo *)fixture_crash_address);
    if (!strcmp(name, "crash-edits")) {
        ZnDocInfo info;
        memset(&info, 0, sizeof info);
        info.struct_size = sizeof info;
        ZnStatus rc = host->doc_info(self_handle, doc, &info);
        if (rc != ZN_OK) return rc;
        host->buf_free(info.path.ptr);
        ZnEdit e[2] = { { { 0, 0 }, S("ok") }, { { 0, 0 }, bad_str() } };
        ZnArray a = { e, 2, sizeof e[0] };
        return host->apply_edits(self_handle, doc, info.rev, a, S("Bad"));
    }
    if (!strcmp(name, "crash-host")) { host->log(self_handle, 1, S("crash-host")); return ZN_OK; }
    if (!strcmp(name, "post")) {
        host->post_to_main(self_handle, on_post, NULL, on_drop);
        return ZN_OK;
    }
    if (!strcmp(name, "nested")) {
        ZnDocInfo info;
        memset(&info, 0, sizeof info);
        info.struct_size = sizeof info;
        host->doc_info(self_handle, doc, &info);
        host->buf_free(info.path.ptr);
        ZnEdit e = { { 0, 0 }, S("x") };
        ZnArray a = { &e, 1, sizeof e };
        logf_("before");
        ZnStatus rc = host->apply_edits(self_handle, doc, info.rev, a, S("Nested"));
        logf_("after");
        return rc;
    }
    return ZN_ERR_NOT_FOUND;
}

/* The Objective-C runtime is in the process, too. */
static void *fx_create_widget_view(void *ctx, ZnDoc doc, uint64_t deco_id) {
    (void)ctx; (void)doc;
    char buf[64];
    snprintf(buf, sizeof buf, "make%llu", (unsigned long long)deco_id);
    logf_(buf);
    if (deco_id == 404) return NULL;
    void *(*get_class)(const char *) = (void *(*)(const char *))dlsym(RTLD_DEFAULT, "objc_getClass");
    void *(*sel)(const char *) = (void *(*)(const char *))dlsym(RTLD_DEFAULT, "sel_registerName");
    void *(*send)(void *, void *) = (void *(*)(void *, void *))dlsym(RTLD_DEFAULT, "objc_msgSend");
    return get_class && sel && send ? send(get_class("NSView"), sel("new")) : NULL; /* +1 */
}
static void fx_will_release_widget_view(void *ctx, void *view) {
    (void)ctx;
    logf_(view ? "release" : "release-null");
}

uint32_t znotes_plugin_abi_version(void) { return FIX_ABI_VERSION; }
uint32_t znotes_plugin_abi_draft_revision(void) { return FIX_DRAFT; }

#ifndef FIX_NO_ENTRY
#if defined(FIX_TABLE_long)
/* A "newer" plugin: same v1 prefix plus fields the host does not know. */
typedef struct { ZnPluginApiV1 v1; void *future_a; void *future_b; } LongTable;
#endif

ZnStatus znotes_plugin_entry_v1(const ZnHostApiV1 *h, ZnPluginApiV1 *out) {
    host = h;
    if (h->struct_size < offsetof(ZnHostApiV1, setting_string) + sizeof(void *)) return ZN_ERR_UNSUPPORTED;
    ZnPluginApiV1 t;
    memset(&t, 0, sizeof t);
    t.init = fx_init;
    t.deinit = fx_deinit;
    t.on_event = fx_event;
    t.on_command = fx_command;
    t.create_widget_view = fx_create_widget_view;
    t.will_release_widget_view = fx_will_release_widget_view;
#if defined(FIX_TABLE_short)
    size_t size = ZN_PLUGIN_API_V1_MIN_SIZE; /* an "older" plugin: no widget functions */
#elif defined(FIX_TABLE_TINY)
    size_t size = offsetof(ZnPluginApiV1, on_event);
#elif defined(FIX_TABLE_long)
    LongTable lt;
    memset(&lt, 0, sizeof lt);
    lt.v1 = t;
    lt.future_a = (void *)0x1; lt.future_b = (void *)0x2;
    size_t size = sizeof lt;
    t.struct_size = (uint32_t)size;
    size_t copy = size < out->struct_size ? size : out->struct_size;
    lt.v1.struct_size = (uint32_t)size;
    memcpy(out, &lt, copy);
    return ZN_OK;
#else
    size_t size = sizeof t;
#endif
    t.struct_size = (uint32_t)size;
    memcpy(out, &t, size < out->struct_size ? size : out->struct_size);
    return ZN_OK;
}
#endif
