/*
 * znotes plugin ABI, version 1 — the single source of truth for the host (Swift), the Rust SDK (bindgen) and
 * C/Swift plugins. Reference: docs/plugins/api.md.
 *
 * Rules (summary, details in api.md):
 * - All text offsets are UTF-16 code units (NSString/NSRange). Text crosses the boundary as UTF-8 (ZnStr).
 * - Strings and arrays passed into a call are borrowed for the duration of the call. Buffers the host returns
 *   (ZnBuf, arrays inside out-structs) belong to the caller and are released with host->buf_free.
 * - Every table and parameter struct starts with `struct_size`. Fields are only appended; a reader uses a field
 *   only if `struct_size` covers it. Arrays are ZnArray {ptr, n, elem_size}: walk with `elem_size`, read only
 *   fields inside min(elem_size, known size), treat missing fields as zero.
 * - Unknown enum values (decoration kind, event type, ...) are ignored by the receiver.
 * - Host functions must be called on the main thread, except log, report_error, post_to_main, has_capability
 *   and buf_free.
 * - Documents, panels and the plugin itself are opaque uint64 handles; a stale handle gives ZN_ERR_STALE.
 *
 * ABI v1 is FROZEN. ZN_ABI_DRAFT_REVISION 4 is its final revision and does not change any more: the host loads only
 * plugins built for it and refuses the drafts before it. Later additions (functions and fields at the end, new enum
 * values and flags) are found by `struct_size` and has_capability. A change that breaks a plugin built with this header
 * needs ABI version 2. What may be added: api.md, "Compatibility".
 * - ZnStr, ZnBuf, ZnArray, ZnRange and ZnBlockRect never grow: they are parts of other structs.
 * - A struct has no unnamed bytes at its end: a field added there would read garbage of older plugins. `reserved` takes
 *   them (checked in abi.c).
 * - A plugin fills `reserved` fields and flags it does not know with zeros.
 * - Every host of the final revision has all functions up to and including run_host_command.
 */
#ifndef ZNOTES_PLUGIN_H
#define ZNOTES_PLUGIN_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define ZN_ABI_VERSION 1u
#define ZN_ABI_DRAFT_REVISION 4u /* final; the name is kept so that drafts get a clear error */

/* ---- Status codes ------------------------------------------------------------------------------------------ */

typedef int32_t ZnStatus;
enum {
    ZN_OK = 0,
    /* Returned by the host. A plugin may pass them back from on_command/on_event without being disabled. */
    ZN_ERR_INVALID_ARG = -1,   /* NULL, struct_size/elem_size below the v1 minimum, unknown required enum, empty id */
    ZN_ERR_INVALID_UTF8 = -2,  /* invalid UTF-8 in a ZnStr */
    ZN_ERR_OUT_OF_RANGE = -3,  /* range outside the document or splitting a surrogate pair */
    ZN_ERR_OVERLAP = -4,       /* edits of apply_edits overlap */
    ZN_ERR_STALE = -5,         /* dead handle: plugin disabled, tab closed, panel destroyed */
    ZN_ERR_STALE_REV = -6,     /* base_rev is not the current revision: re-read the text and retry */
    ZN_ERR_WRONG_THREAD = -7,  /* called off the main thread */
    ZN_ERR_TOO_LARGE = -8,     /* doc_state over 4 KB, string over a documented limit */
    ZN_ERR_CONFLICT = -9,      /* duplicate command id */
    ZN_ERR_UNSUPPORTED = -10,  /* capability not implemented by this host */
    ZN_ERR_NOT_FOUND = -11,    /* unknown setting key, command id, toolbar item */
    /* Returned by the plugin. */
    ZN_ERR_PLUGIN = -100,      /* handled failure ("nothing to do"); the plugin stays enabled */
    ZN_ERR_PANIC = -101        /* the plugin panicked; the host disables it without calling deinit */
};

/* ---- Basic types ------------------------------------------------------------------------------------------- */

typedef uint64_t ZnPlugin; /* this plugin instance, given to init */
typedef uint64_t ZnDoc;    /* a tab's document; 0 = none */
typedef uint64_t ZnPanel;

/* Borrowed UTF-8 string (not NUL-terminated). */
typedef struct ZnStr {
    const char *ptr;
    size_t len;
} ZnStr;

/* Bytes owned by the receiver; release with host->buf_free(buf.ptr). */
typedef struct ZnBuf {
    uint8_t *ptr;
    size_t len;
} ZnBuf;

/* Array of `n` elements, each `elem_size` bytes apart. */
typedef struct ZnArray {
    const void *ptr;
    size_t n;
    size_t elem_size;
} ZnArray;

/* UTF-16 range. */
typedef struct ZnRange {
    uint32_t start;
    uint32_t len;
} ZnRange;

typedef enum ZnLogLevel { ZN_LOG_DEBUG = 0, ZN_LOG_INFO = 1, ZN_LOG_WARN = 2, ZN_LOG_ERROR = 3 } ZnLogLevel;

/* ---- Documents, text, selection ---------------------------------------------------------------------------- */

typedef struct ZnDocInfo {
    uint32_t struct_size;
    uint32_t length;   /* UTF-16 units */
    uint64_t rev;      /* bumped on every text change */
    bool dirty;
    bool has_path;
    ZnBuf path;        /* UTF-8 file path (empty for untitled), owned by the caller */
} ZnDocInfo;

/* Element of the ZnArray given to apply_edits. */
typedef struct ZnEdit {
    ZnRange range;     /* relative to the text of base_rev */
    ZnStr text;        /* replacement, UTF-8 */
} ZnEdit;

typedef enum ZnSelectionKind { ZN_SEL_LINEAR = 0, ZN_SEL_MULTI = 1, ZN_SEL_BLOCK = 2 } ZnSelectionKind;

/* Block (column) selection: lines and visual columns (tabs expanded with the editor's tab width, columns past a
 * line end are virtual spaces). */
typedef struct ZnBlockRect {
    uint32_t anchor_line, anchor_vcol;
    uint32_t head_line, head_vcol;
} ZnBlockRect;

typedef struct ZnSelection {
    uint32_t struct_size;
    uint32_t kind;     /* ZnSelectionKind */
    ZnArray ranges;    /* of ZnRange; for BLOCK the real piece of every line. From get_selection: free ptr with buf_free */
    ZnBlockRect block; /* valid for BLOCK */
} ZnSelection;

/* ---- Commands, toolbar ------------------------------------------------------------------------------------- */

enum {
    ZN_CMD_ANY_TAB = 1u << 0 /* capability "commands.any_tab": the command works in every tab. Run in a tab the plugin is not
                              * attached to, it attaches the plugin until the tab closes: DOC_ATTACHED, then on_command.
                              * Older hosts ignore it */
};

typedef struct ZnCommandDesc {
    uint32_t struct_size;
    uint32_t flags;    /* ZN_CMD_* */
    ZnStr id;          /* unique within the plugin, e.g. "uppercase" */
    ZnStr title_ru;    /* may be empty: title_en is used for every language */
    ZnStr title_en;    /* may be empty: title_ru is used for every language */
    ZnStr shortcut;    /* e.g. "ctrl+cmd+u", "cmd+shift+k"; empty = none */
} ZnCommandDesc;

typedef enum ZnToolbarKind {
    ZN_TB_BUTTON = 0, ZN_TB_TOGGLE = 1, ZN_TB_DROPDOWN = 2, ZN_TB_SEPARATOR = 3
} ZnToolbarKind;

/* TITLE_ONLY, for a DROPDOWN: the button always has the title of the item and is as wide as the title; the chosen option
 * is ignored. Without the flag there is room for the longest option. An older znotes ignores the flag. */
enum { ZN_TB_STATE_DISABLED = 1u << 0, ZN_TB_STATE_ON = 1u << 1, ZN_TB_STATE_TITLE_ONLY = 1u << 2 };

/* DROPDOWN: the chosen option is kept in bits 8..23 of `state` as its index + 1; 0 = none is chosen:
 * state = (index + 1) << ZN_TB_STATE_SELECTED_SHIFT. With 0 the button has the title of the item. */
enum { ZN_TB_STATE_SELECTED_SHIFT = 8, ZN_TB_STATE_SELECTED_MASK = 0x00ffff00 };

/* Element of the ZnArray given to set_toolbar. */
typedef struct ZnToolbarItem {
    uint32_t kind;     /* ZnToolbarKind */
    uint32_t state;    /* ZN_TB_STATE_* */
    ZnStr id;
    ZnStr title;       /* text, or tooltip when `symbol` is set */
    ZnStr symbol;      /* SF Symbol name, optional */
    ZnStr command_id;  /* run on click; a dropdown appends ":<option index>" */
    ZnArray options;   /* DROPDOWN: array of ZnStr titles */
} ZnToolbarItem;

/* ---- Panels (capability "panels") -------------------------------------------------------------------------- */

typedef enum ZnPanelKind {
    ZN_PANEL_SIDE = 0, ZN_PANEL_SPLIT = 1,
    ZN_PANEL_COVER = 2 /* in place of the text; `edge` and `size` mean nothing. Capability "panels.cover"; older hosts answer
                        * ZN_ERR_INVALID_ARG */
} ZnPanelKind;
typedef enum ZnEdge { ZN_EDGE_RIGHT = 0, ZN_EDGE_LEFT = 1 } ZnEdge;

typedef struct ZnPanelDesc {
    uint32_t struct_size;
    uint32_t kind;     /* ZnPanelKind */
    uint32_t edge;     /* ZnEdge */
    uint32_t reserved;
    double size;       /* width in points; 0 = host default (SIDE: last chosen in the window, SPLIT: half) */
    ZnStr id;          /* stable id inside the plugin (session restore) */
    ZnStr title;
} ZnPanelDesc;

/* ---- Decorations (capability "decorations") --------------------------------------------------------------- */

typedef enum ZnDecorationKind {
    ZN_DECO_STYLE = 0, ZN_DECO_HIDE = 1, ZN_DECO_BLOCK = 2, ZN_DECO_WIDGET = 3
} ZnDecorationKind;

enum {
    ZN_DECO_REVEAL_ON_CARET_LINE = 1u << 0,
    ZN_DECO_WIDE = 1u << 1,  /* BLOCK, WIDGET: in a column of text (set_text_column) it may be wider than the column, up to
                              * the margins, and stands in the middle then. Older hosts ignore it */
    ZN_DECO_LAYOUT = 1u << 2, /* BLOCK: widget_data points to a ZnLayout. Capability "decorations.layout"; older hosts ignore it */
    ZN_DECO_SYNTAX = 1u << 3  /* STYLE: widget_data points to a ZnSyntax. Capability "decorations.syntax"; older hosts ignore it */
};

enum {
    ZN_STYLE_BOLD = 1u << 0, ZN_STYLE_ITALIC = 1u << 1, ZN_STYLE_MONO = 1u << 2,
    ZN_STYLE_STRIKE = 1u << 3, ZN_STYLE_UNDERLINE = 1u << 4,
    /* Capability "decorations.style.script". Smaller text above or below the line; the host chooses the size and the shift,
     * and font_scale is on top of that. Both at once: only smaller. Older hosts ignore them. */
    ZN_STYLE_SUPERSCRIPT = 1u << 5, ZN_STYLE_SUBSCRIPT = 1u << 6,
    /* Capability "decorations.layout". Between the ordinary and the bold weight; BOLD where the font has nothing there. */
    ZN_STYLE_SEMIBOLD = 1u << 7
};

typedef enum ZnWidgetKind {
    ZN_WIDGET_CHECKBOX = 0, ZN_WIDGET_HRULE = 1, ZN_WIDGET_CUSTOM = 2,
    ZN_WIDGET_IMAGE = 3,  /* reserved: capability "decorations.widget.image" */
    ZN_WIDGET_TABLE = 4,  /* a grid with cells to edit, see ZnTable; capability "decorations.widget.table" */
    ZN_WIDGET_TEXT = 5    /* a short text, see ZnWidgetText; capability "decorations.widget.text" */
} ZnWidgetKind;

enum {
    ZN_WIDGET_CHECKED = 1u << 0,
    /* CUSTOM. Capability "decorations.widget.below". Where the source of the widget is shown, its view does not go: it
     * stands under the last line of the range, widget_height high. In place of the source it is as without the flag.
     * Without a reveal_range and ZN_DECO_REVEAL_ON_CARET_LINE nothing hides the source, and the view is always under it.
     * Such a widget stays when the text in its range is edited. Esc puts the cursor after it, as does the down arrow in the
     * last line of the text. Older hosts ignore the flag: ask for the capability first. */
    ZN_WIDGET_BELOW = 1u << 1
};

typedef enum ZnTableAlign {
    ZN_TABLE_ALIGN_NONE = 0, ZN_TABLE_ALIGN_LEFT = 1, ZN_TABLE_ALIGN_CENTER = 2, ZN_TABLE_ALIGN_RIGHT = 3
} ZnTableAlign;

enum { ZN_TABLE_CELL_MISSING = 1u << 0 };

/* A cell of a TABLE. Ranges are those of the text and lie inside the decoration. */
typedef struct ZnTableCell {
    ZnRange place;    /* everything between the separators, with the spaces around the text */
    ZnRange range;    /* the text without spaces and tabs around it; len = 0: where to type it */
    uint32_t flags;   /* ZN_TABLE_CELL_* */
    uint32_t reserved;
    ZnStr before;     /* MISSING: the row is too short and has no such cell. What the first typed text needs around it */
    ZnStr after;
} ZnTableCell;

/* `widget_data` of a TABLE. The range of its decoration is the lines of the table without the last line break. The host
 * draws the grid, edits the text of the cells and keeps `|` in it escaped; the plugin changes rows and columns. HIDE and
 * STYLE inside a cell change its look; the cell with the cursor shows its source. */
typedef struct ZnTable {
    uint32_t struct_size;
    uint32_t reserved;
    ZnArray aligns;   /* uint32_t (ZnTableAlign), one for every column */
    ZnArray cells;    /* ZnTableCell, row by row, the header first; every row has a cell for every column */
} ZnTable;

/* `value` of a WIDGET event of a TABLE. The cursor is in one of its cells; the plugin changes the text. */
typedef enum ZnTableAction {
    ZN_TABLE_ADD_ROW = 1,    /* Tab in the last cell: a row below, the cursor goes to its first cell */
    ZN_TABLE_DELETE_ROW = 2  /* the row with the cursor; never the header */
} ZnTableAction;

/* `widget_data` of a TEXT: what is shown in place of the source, in the font of the line. One line of 1 to
 * ZN_WIDGET_TEXT_MAX bytes without control characters. Its colour is fg_token of the decoration, its style the BOLD,
 * ITALIC, MONO, STRIKE and UNDERLINE of style_flags. */
typedef struct ZnWidgetText {
    uint32_t struct_size;
    uint32_t reserved;
    ZnStr text;
} ZnWidgetText;

/* `widget_data` of a BLOCK with ZN_DECO_LAYOUT: the room its lines take. Lengths are in em, the font size of the tab, except
 * corner_radius and rule_width, which are in points. 0 = as without the field; a number that is not finite or is below 0 is 0.
 * Blocks inside each other: pad_x, pad_y and space_before add up, line_height and empty_height are those of the innermost block
 * that has them, indent adds up too. Lines behind a CUSTOM or TABLE widget get only space_before.
 * indent and hang: capability "decorations.layout.hang", older hosts do not read them. */
typedef struct ZnLayout {
    uint32_t struct_size;
    uint32_t rule_token;    /* ZnColorToken of a line under the last row, as wide as the text; 0 = none */
    float line_height;      /* the least height of a row; the text stands in its middle */
    float empty_height;     /* the exact height of a line where nothing but spaces and what HIDE covers is, hidden or shown */
    float space_before;     /* above the first line, outside of the background and the bar */
    float pad_x;            /* from the edge of the background or from the bar to the text, on both sides */
    float pad_y;            /* above and below the text, inside the background. When the first or the last line is hidden, it
                             * stands in place of that line; while the source of the line is shown, there is none on that side */
    float corner_radius;    /* of the background */
    float rule_gap;         /* from the last row to the line under it */
    float rule_width;       /* of that line, 0 = 1; also of an HRULE inside the block */
    float indent;           /* on the left, outside of the background and the bar; for every line of the block */
    uint32_t hang;          /* so many first UTF-16 units of the line where the block starts stand to the left of its text: the
                             * marks and the spaces of a list item, counted from the start of that line. The text does not move
                             * when they are hidden, shown or replaced by a widget */
} ZnLayout;

/* `widget_data` of a STYLE with ZN_DECO_SYNTAX: a piece of code, which znotes colours as it does files in that language. The
 * colours are over fg_token of this decoration and under those of the decorations after it. HIDE inside `code` (the `>` of a
 * quote) is not a part of the code. */
typedef struct ZnSyntax {
    uint32_t struct_size;
    uint32_t reserved;
    ZnRange code;     /* what to colour: inside the range of the decoration, without the fences */
    ZnStr language;   /* the name the author gave it: "js", "Python", "c++". One znotes does not know, an empty one or one over
                       * ZN_SYNTAX_LANGUAGE_MAX bytes is no error: the code has one colour */
} ZnSyntax;

/* The cell of a TABLE that has the cursor on the screen (table_cursor_get). */
typedef struct ZnTableCursor {
    uint32_t struct_size;
    uint32_t row, column;    /* from 0; row 0 is the header */
    uint32_t rows, columns;  /* of the grid on the screen, the header included */
    uint32_t reserved;
    uint64_t deco_id;
} ZnTableCursor;

/* Theme colour tokens (0 = none). The host maps them to light/dark colours. */
typedef enum ZnColorToken {
    ZN_COLOR_NONE = 0, ZN_COLOR_TEXT = 1, ZN_COLOR_SECONDARY = 2, ZN_COLOR_ACCENT = 3, ZN_COLOR_LINK = 4,
    ZN_COLOR_CODE_BG = 5, ZN_COLOR_QUOTE_BAR = 6, ZN_COLOR_HIGHLIGHT = 7, ZN_COLOR_WARNING = 8, ZN_COLOR_ERROR = 9,
    /* Capability "decorations.color.alerts": green and purple. Older hosts take them for "none". */
    ZN_COLOR_SUCCESS = 10, ZN_COLOR_IMPORTANT = 11
} ZnColorToken;

/* Element of the ZnArray given to set_decorations. Fields are read by `kind`. */
typedef struct ZnDecoration {
    uint64_t deco_id;      /* unique within the layer; given to create_widget_view and WIDGET events */
    ZnRange range;
    uint32_t kind;         /* ZnDecorationKind */
    uint32_t flags;        /* ZN_DECO_* */
    uint32_t style_flags;  /* ZN_STYLE_* (STYLE, a TEXT widget) */
    float font_scale;      /* STYLE: font size multiplier, 0 = 1 */
    uint32_t fg_token;     /* STYLE, a TEXT widget */
    uint32_t bg_token;     /* STYLE, BLOCK */
    uint32_t bar_token;    /* BLOCK */
    uint32_t widget_kind;  /* ZnWidgetKind (WIDGET) */
    uint32_t widget_flags; /* ZN_WIDGET_* */
    float widget_width;    /* hint in points (CUSTOM), 0 = the rest of the line; the host lays out the real rectangle */
    const void *widget_data; /* TABLE: ZnTable; TEXT: ZnWidgetText; BLOCK with ZN_DECO_LAYOUT: ZnLayout;
                              * STYLE with ZN_DECO_SYNTAX: ZnSyntax; reserved for IMAGE */
    /* HIDE, WIDGET: the source is shown while the cursor is in this range, its ends included. len = 0: no range of
     * its own, ZN_DECO_REVEAL_ON_CARET_LINE decides by the lines of the decoration. */
    ZnRange reveal_range;
    float widget_height;   /* WIDGET: height in points, 0 = one line. A widget over several lines: the first one has
                            * the height, the others have neither height nor line number */
    uint32_t reserved;     /* 0 */
} ZnDecoration;

/* ---- Events ------------------------------------------------------------------------------------------------ */

typedef enum ZnEventType {
    ZN_EV_DOC_ATTACHED = 1,      /* doc */
    ZN_EV_DOC_DETACHED = 2,      /* doc (tab closed or plugin detached from it) */
    ZN_EV_TEXT_CHANGED = 3,      /* doc, rev, range (before the edit), text (inserted) */
    ZN_EV_SELECTION_CHANGED = 4, /* doc; coalesced to one per runloop turn */
    ZN_EV_DID_SAVE = 5,          /* doc */
    ZN_EV_ACTIVE_DOC_CHANGED = 6,/* doc (0 when no tab is active) */
    ZN_EV_SCROLL = 7,            /* doc; a scroll, a resize of the visible part, or other lines visible without a
                                  * scroll (after an edit); at most once per frame */
    ZN_EV_SETTINGS_CHANGED = 8,  /* key (empty = several) */
    ZN_EV_PANEL_RESIZED = 9,     /* doc, panel, value */
    ZN_EV_PANEL_VISIBILITY = 10, /* doc, panel, value (0/1) */
    ZN_EV_PANEL_DESTROYED = 11,  /* doc, panel */
    ZN_EV_WIDGET = 12,           /* doc, deco_id, value (action), text (payload). CHECKBOX: a click, value is the state it
                                  * would get (1 checked, 0 not); the plugin changes the text itself. TABLE: value is a
                                  * ZnTableAction */
    ZN_EV_APP_WILL_TERMINATE = 13,
    ZN_EV_HOST_COMMAND_DONE = 14 /* doc, key (command name), value (1 done, 0 cancelled or failed) */
} ZnEventType;

typedef struct ZnEvent {
    uint32_t struct_size;
    uint32_t type;   /* ZnEventType; unknown types must be ignored */
    ZnDoc doc;
    uint64_t rev;
    ZnRange range;
    ZnStr text;
    ZnPanel panel;
    uint64_t deco_id;
    double value;
    ZnStr key;
} ZnEvent;

/* ---- Host table -------------------------------------------------------------------------------------------- */

typedef struct ZnHostApiV1 {
    uint32_t struct_size;
    uint32_t api_version;     /* ZN_ABI_VERSION */
    uint32_t draft_revision;  /* ZN_ABI_DRAFT_REVISION */
    uint32_t reserved;

    /* Service (any thread). */
    void (*log)(ZnPlugin self, uint32_t level, ZnStr msg);
    /* Disables the plugin after the current call returns (deinit is called) and shows `msg` to the user. */
    void (*report_error)(ZnPlugin self, ZnStr msg);
    /* Runs fn(data) on the main thread. If the plugin is disabled first, drop_fn(data) runs instead (may be NULL).
     * If it is disabled already, drop_fn(data) runs inside this call, on the calling thread, and the result is
     * ZN_ERR_STALE: do not release `data` again. After any other error drop_fn is not called. */
    ZnStatus (*post_to_main)(ZnPlugin self, void (*fn)(void *data), void *data, void (*drop_fn)(void *data));
    bool (*has_capability)(ZnStr name);
    void (*buf_free)(void *ptr);

    /* Documents. */
    ZnStatus (*active_doc)(ZnPlugin self, ZnDoc *out);
    ZnStatus (*doc_info)(ZnPlugin self, ZnDoc doc, ZnDocInfo *out);
    ZnStatus (*doc_text)(ZnPlugin self, ZnDoc doc, ZnRange range, ZnBuf *out);
    /* Atomic, one Undo step; see api.md for overlap, ordering and error rules. */
    ZnStatus (*apply_edits)(ZnPlugin self, ZnDoc doc, uint64_t base_rev, ZnArray edits, ZnStr undo_name);
    ZnStatus (*get_selection)(ZnPlugin self, ZnDoc doc, ZnSelection *out);
    ZnStatus (*set_selection)(ZnPlugin self, ZnDoc doc, const ZnSelection *sel);
    /* Per-tab plugin state (≤ 4 KB), kept in the session. */
    ZnStatus (*doc_state_get)(ZnPlugin self, ZnDoc doc, ZnBuf *out);
    ZnStatus (*doc_state_set)(ZnPlugin self, ZnDoc doc, ZnStr bytes);

    /* Commands (menu "Plugins › <plugin>", shortcuts) and the toolbar above the editor.
     * register_command: a shortcut taken by znotes or another plugin is dropped and the call still returns ZN_OK;
     * a malformed shortcut is ZN_ERR_INVALID_ARG, a duplicate id ZN_ERR_CONFLICT. */
    ZnStatus (*register_command)(ZnPlugin self, const ZnCommandDesc *desc);
    ZnStatus (*unregister_command)(ZnPlugin self, ZnStr id);
    /* doc = 0: for every tab the plugin is attached to. Replaces the plugin's items. */
    ZnStatus (*set_toolbar)(ZnPlugin self, ZnDoc doc, ZnArray items);
    ZnStatus (*set_toolbar_item_state)(ZnPlugin self, ZnDoc doc, ZnStr item_id, uint32_t state);

    /* Scrolling. During ZN_EV_TEXT_CHANGED the new text is not laid out yet: visible_range is still the range before
     * the edit, or one in between after several edits. If the edit changed the range, ZN_EV_SCROLL follows. */
    ZnStatus (*visible_range)(ZnPlugin self, ZnDoc doc, ZnRange *out);
    ZnStatus (*scroll_to)(ZnPlugin self, ZnDoc doc, uint32_t offset, uint32_t align /* 0 top, 1 center */);

    /* Panels: NSView container owned by the host (+0); the plugin only adds/removes subviews. A new panel is hidden
     * unless the session remembers it as visible; a tab shows one panel next to the text and one COVER at a time. Rules:
     * api.md, "Panels". */
    ZnStatus (*panel_create)(ZnPlugin self, ZnDoc doc, const ZnPanelDesc *desc, ZnPanel *out);
    void *(*panel_native_view)(ZnPlugin self, ZnPanel panel);
    ZnStatus (*panel_set_visible)(ZnPlugin self, ZnPanel panel, bool visible);
    ZnStatus (*panel_destroy)(ZnPlugin self, ZnPanel panel);

    /* Decorations: `layer` is replaced atomically; a layer older than the document's `rev` is dropped. */
    ZnStatus (*set_decorations)(ZnPlugin self, ZnDoc doc, uint64_t rev, uint32_t layer, ZnArray decorations);
    ZnStatus (*clear_decorations)(ZnPlugin self, ZnDoc doc, uint32_t layer);

    /* Settings declared in plugin.json (user value or the manifest default). */
    ZnStatus (*setting_bool)(ZnPlugin self, ZnStr key, bool *out);
    ZnStatus (*setting_int)(ZnPlugin self, ZnStr key, int64_t *out);
    ZnStatus (*setting_double)(ZnPlugin self, ZnStr key, double *out);
    ZnStatus (*setting_string)(ZnPlugin self, ZnStr key, ZnBuf *out);

    /* The text of a built-in plugin, given in English, in the interface language (from the active language plugin).
     * ZN_ERR_NOT_FOUND: no translation, or the plugin is not built in; use your own. See api.md, "Languages". */
    ZnStatus (*translate)(ZnPlugin self, ZnStr en, ZnBuf *out);

    /* Runs a command of znotes on a document (capability "host.commands").
     * `id`: list.checklist, list.bulleted, list.numbered, list.toggle_done, file.save.
     * `target` NULL = the current selection, `base_rev` is then not checked; with a target a stale `base_rev` is
     * ZN_ERR_STALE_REV. ZN_OK means the command is accepted. See api.md, "Commands of znotes". */
    ZnStatus (*run_host_command)(ZnPlugin self, ZnDoc doc, uint64_t base_rev, ZnStr id, const ZnRange *target);

    /* The end of the final revision of v1. Functions are added below: before a call check that struct_size covers it. */

    /* Capability "decorations.widget.table.cursor". The missing cells of a row are all at one place of the text, so the
     * selection does not tell them apart; these two do.
     * get: the cell with the cursor. ZN_ERR_NOT_FOUND: the cursor is not in a grid of this plugin (outside of a table, the
     * source is shown, several selections, or the layer for the new text has not come yet).
     * set: which of the cells at the cursor has it. Call it right after set_selection; the grid may come later. It counts
     * until the cursor moves. See api.md, "Decorations". */
    ZnStatus (*table_cursor_get)(ZnPlugin self, ZnDoc doc, ZnTableCursor *out);
    ZnStatus (*table_cursor_set)(ZnPlugin self, ZnDoc doc, uint32_t row, uint32_t column);

    /* Capability "editor.text_column". `on`: the plugin shows formatted text in this tab, and znotes may keep it in a column
     * of the width in the settings ("host.text_column_unit", "host.text_column"). false: the text takes the whole width again.
     * Formatted text also has its own choice of the font, at first the main one and not the monospaced one: call it with no
     * limit in the settings, too. Detaching and disabling the plugin take it back. */
    ZnStatus (*set_text_column)(ZnPlugin self, ZnDoc doc, bool on);

    /* Capability "status". One line in the status bar while this tab is active, up to ZN_STATUS_MAX bytes; it replaces the
     * plugin's previous one, empty: none. Detaching and disabling the plugin remove it. */
    ZnStatus (*set_status)(ZnPlugin self, ZnDoc doc, ZnStr text);
} ZnHostApiV1;

/* ---- Plugin table (filled by znotes_plugin_entry_v1) ------------------------------------------------------- */

typedef struct ZnPluginApiV1 {
    /* In: capacity of the host's struct. Out: size of the plugin's struct (≤ capacity is written). */
    uint32_t struct_size;
    uint32_t reserved;
    void *ctx;
    ZnStatus (*init)(void *ctx, ZnPlugin self);
    void (*deinit)(void *ctx);
    ZnStatus (*on_event)(void *ctx, const ZnEvent *event);
    ZnStatus (*on_command)(void *ctx, ZnStr command_id, ZnDoc doc);
    /* Optional (NULL): views for ZN_WIDGET_CUSTOM. Returns an NSView* retained (+1); the host owns it. */
    void *(*create_widget_view)(void *ctx, ZnDoc doc, uint64_t deco_id);
    /* Optional: called before the host releases a widget view; the plugin unsubscribes but does not release it. */
    void (*will_release_widget_view)(void *ctx, void *view);
} ZnPluginApiV1;

/* Smallest plugin table the v1 host accepts: everything up to and including on_command. */
#define ZN_PLUGIN_API_V1_MIN_SIZE (offsetof(ZnPluginApiV1, on_command) + sizeof(void *))
/* Smallest elements accepted in arrays, and the smallest ZnTable, ZnWidgetText, ZnLayout and ZnSyntax. They end at a field of v1 and
 * never at sizeof of a struct that may grow: a new field must not refuse plugins built before it. */
#define ZN_EDIT_MIN_SIZE (offsetof(ZnEdit, text) + sizeof(ZnStr))
#define ZN_RANGE_MIN_SIZE sizeof(ZnRange)
#define ZN_TOOLBAR_ITEM_MIN_SIZE (offsetof(ZnToolbarItem, command_id) + sizeof(ZnStr))
#define ZN_TABLE_MIN_SIZE (offsetof(ZnTable, cells) + sizeof(ZnArray))
#define ZN_TABLE_CELL_MIN_SIZE (offsetof(ZnTableCell, after) + sizeof(ZnStr))
#define ZN_WIDGET_TEXT_MIN_SIZE (offsetof(ZnWidgetText, text) + sizeof(ZnStr))
#define ZN_LAYOUT_MIN_SIZE (offsetof(ZnLayout, rule_width) + sizeof(float))
#define ZN_SYNTAX_MIN_SIZE (offsetof(ZnSyntax, language) + sizeof(ZnStr))
#define ZN_DECORATION_MIN_SIZE (offsetof(ZnDecoration, bar_token) + sizeof(uint32_t))
#define ZN_DOC_STATE_MAX 4096
#define ZN_WIDGET_TEXT_MAX 256
#define ZN_SYNTAX_LANGUAGE_MAX 64
#define ZN_STATUS_MAX 1024

/* ---- Symbols a plugin exports ------------------------------------------------------------------------------ */

typedef uint32_t (*ZnAbiVersionFn)(void);       /* "znotes_plugin_abi_version": returns ZN_ABI_VERSION */
typedef uint32_t (*ZnAbiDraftRevisionFn)(void); /* "znotes_plugin_abi_draft_revision": ZN_ABI_DRAFT_REVISION */
typedef ZnStatus (*ZnEntryV1Fn)(const ZnHostApiV1 *host, ZnPluginApiV1 *out); /* "znotes_plugin_entry_v1" */

#ifdef __cplusplus
}
#endif

#endif /* ZNOTES_PLUGIN_H */
