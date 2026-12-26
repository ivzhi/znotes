/*
 * A plugin built when ABI v1 was frozen. The znotes_plugin.h next to it is a copy of the header of the final revision.
 * Do not change either file: they stand for the plugins people already have (AbiFreezeTests). If a test fails with
 * them, the change of the ABI is incompatible.
 *
 * Commands: edit (the first "1" becomes "22"), table (a grid over the whole text, 2 columns and 2 rows), rest (the other
 * structs: selection, toolbar, panel, state of the tab, setting, command of znotes).
 */
#include <string.h>
#include "znotes_plugin.h"

static const ZnHostApiV1 *host;
static ZnPlugin me;

static ZnStr S(const char *s) { ZnStr r = { s, strlen(s) }; return r; }
#define TRY(call) do { ZnStatus rc = (call); if (rc != ZN_OK) return rc; } while (0)
#define CHECK(condition) do { if (!(condition)) return ZN_ERR_PLUGIN; } while (0)

/* The document must have a path. */
static ZnStatus info(ZnDoc doc, ZnDocInfo *out) {
    memset(out, 0, sizeof *out);
    out->struct_size = sizeof *out;
    TRY(host->doc_info(me, doc, out));
    size_t path = out->path.len;
    host->buf_free(out->path.ptr);
    CHECK(out->has_path && path > 0);
    return ZN_OK;
}

static ZnStatus edit(ZnDoc doc) {
    ZnDocInfo i;
    TRY(info(doc, &i));
    ZnRange all = { 0, i.length };
    ZnBuf text = { NULL, 0 };
    TRY(host->doc_text(me, doc, all, &text));
    const uint8_t *one = memchr(text.ptr, '1', text.len);
    ZnRange r = { one ? (uint32_t)(one - text.ptr) : 0, 1 };
    host->buf_free(text.ptr);
    CHECK(one);
    ZnEdit e = { r, S("22") };
    ZnArray edits = { &e, 1, sizeof e };
    return host->apply_edits(me, doc, i.rev, edits, S("Edit"));
}

/* "| a | b |\n|---|---|\n| 1 | 2 |" */
static ZnStatus table(ZnDoc doc) {
    ZnDocInfo i;
    TRY(info(doc, &i));
    ZnTableCell cells[4];
    memset(cells, 0, sizeof cells);
    const uint32_t starts[4] = { 1, 5, 21, 25 };
    for (int k = 0; k < 4; k++) {
        cells[k].place = (ZnRange){ starts[k], 3 };
        cells[k].range = (ZnRange){ starts[k] + 1, 1 };
    }
    uint32_t aligns[2] = { ZN_TABLE_ALIGN_NONE, ZN_TABLE_ALIGN_RIGHT };
    ZnTable t;
    memset(&t, 0, sizeof t);
    t.struct_size = sizeof t;
    t.aligns = (ZnArray){ aligns, 2, sizeof aligns[0] };
    t.cells = (ZnArray){ cells, 4, sizeof cells[0] };
    ZnDecoration d[2];
    memset(d, 0, sizeof d);
    d[0].deco_id = 7;
    d[0].kind = ZN_DECO_WIDGET;
    d[0].range = (ZnRange){ 0, i.length };
    d[0].widget_kind = ZN_WIDGET_TABLE;
    d[0].widget_data = &t;
    d[0].reveal_range = (ZnRange){ 0, 1 };
    d[0].widget_height = 20;
    d[1].kind = ZN_DECO_STYLE;
    d[1].range = (ZnRange){ 2, 1 };
    d[1].style_flags = ZN_STYLE_BOLD;
    return host->set_decorations(me, doc, i.rev, 3, (ZnArray){ d, 2, sizeof d[0] });
}

static ZnStatus rest(ZnDoc doc) {
    ZnSelection s;
    memset(&s, 0, sizeof s);
    s.struct_size = sizeof s;
    ZnRange r[2] = { { 0, 1 }, { 2, 1 } };
    s.kind = ZN_SEL_MULTI;
    s.ranges = (ZnArray){ r, 2, sizeof r[0] };
    TRY(host->set_selection(me, doc, &s));
    memset(&s, 0, sizeof s);
    s.struct_size = sizeof s;
    TRY(host->get_selection(me, doc, &s));
    bool same = s.kind == ZN_SEL_MULTI && s.ranges.n == 2 && s.ranges.elem_size == sizeof(ZnRange)
        && ((const ZnRange *)s.ranges.ptr)[1].start == 2;
    host->buf_free((void *)s.ranges.ptr);
    CHECK(same);

    ZnStr options[2] = { S("One"), S("Two") };
    ZnToolbarItem item;
    memset(&item, 0, sizeof item);
    item.kind = ZN_TB_DROPDOWN;
    item.id = S("list"); item.title = S("List"); item.command_id = S("rest");
    item.options = (ZnArray){ options, 2, sizeof options[0] };
    TRY(host->set_toolbar(me, doc, (ZnArray){ &item, 1, sizeof item }));
    TRY(host->set_toolbar_item_state(me, doc, S("list"), 2u << ZN_TB_STATE_SELECTED_SHIFT));

    ZnPanelDesc p;
    ZnPanel panel = 0;
    memset(&p, 0, sizeof p);
    p.struct_size = sizeof p;
    p.kind = ZN_PANEL_SPLIT; p.edge = ZN_EDGE_LEFT; p.id = S("panel"); p.title = S("Panel");
    TRY(host->panel_create(me, doc, &p, &panel));
    CHECK(host->panel_native_view(me, panel) != NULL);
    TRY(host->panel_destroy(me, panel));

    ZnBuf b = { NULL, 0 };
    TRY(host->doc_state_set(me, doc, S("state")));
    TRY(host->doc_state_get(me, doc, &b));
    same = b.len == 5 && !memcmp(b.ptr, "state", 5);
    host->buf_free(b.ptr);
    CHECK(same);
    TRY(host->setting_string(me, S("host.language"), &b));
    host->buf_free(b.ptr);

    ZnRange visible;
    TRY(host->visible_range(me, doc, &visible));
    CHECK(host->translate(me, S("Split"), &b) == ZN_ERR_NOT_FOUND);
    return host->run_host_command(me, doc, 0, S("list.toggle_done"), NULL);
}

static ZnStatus init(void *ctx, ZnPlugin self) {
    (void)ctx;
    me = self;
    const char *const ids[] = { "edit", "table", "rest" };
    for (int i = 0; i < 3; i++) {
        ZnCommandDesc d;
        memset(&d, 0, sizeof d);
        d.struct_size = sizeof d;
        d.id = S(ids[i]); d.title_en = S(ids[i]);
        TRY(host->register_command(self, &d));
    }
    return ZN_OK;
}
static void deinit(void *ctx) { (void)ctx; }
static ZnStatus on_event(void *ctx, const ZnEvent *e) {
    (void)ctx;
    return e->struct_size >= sizeof *e ? ZN_OK : 12345; /* an unknown code: the plugin is disabled */
}
static ZnStatus on_command(void *ctx, ZnStr id, ZnDoc doc) {
    (void)ctx;
    if (id.len == 5) return table(doc);
    return !memcmp(id.ptr, "edit", 4) ? edit(doc) : rest(doc);
}

uint32_t znotes_plugin_abi_version(void) { return ZN_ABI_VERSION; }
uint32_t znotes_plugin_abi_draft_revision(void) { return ZN_ABI_DRAFT_REVISION; }

ZnStatus znotes_plugin_entry_v1(const ZnHostApiV1 *h, ZnPluginApiV1 *out) {
    /* Every function of the final revision is there. */
    if (h->struct_size < sizeof *h || h->draft_revision != ZN_ABI_DRAFT_REVISION) return ZN_ERR_UNSUPPORTED;
    host = h;
    ZnPluginApiV1 t;
    memset(&t, 0, sizeof t);
    t.struct_size = sizeof t;
    t.init = init;
    t.deinit = deinit;
    t.on_event = on_event;
    t.on_command = on_command;
    memcpy(out, &t, sizeof t < out->struct_size ? sizeof t : out->struct_size);
    return ZN_OK;
}
