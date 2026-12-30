// The ABI is header-only; SwiftPM needs one source file for a C target.
// Layout facts as seen by the C compiler, compared with Swift's view in the layout tests.
#include "znotes_plugin.h"

// A struct that may grow ends with its last field, F. Unnamed bytes after it would become the next field: a plugin built
// before does not clear them, and `struct_size` or `elem_size` says that it has filled them. Name them `reserved`.
#define ENDS_WITH(T, F) _Static_assert(sizeof(T) == offsetof(T, F) + sizeof(((T *)0)->F), #T " has unnamed bytes after " #F)
ENDS_WITH(ZnDocInfo, path);
ENDS_WITH(ZnEdit, text);
ENDS_WITH(ZnSelection, block);
ENDS_WITH(ZnCommandDesc, shortcut);
ENDS_WITH(ZnToolbarItem, options);
ENDS_WITH(ZnPanelDesc, title);
ENDS_WITH(ZnTableCell, after);
ENDS_WITH(ZnTable, cells);
ENDS_WITH(ZnTableCursor, deco_id);
ENDS_WITH(ZnWidgetText, text);
ENDS_WITH(ZnLayout, hang);
ENDS_WITH(ZnSyntax, language);
ENDS_WITH(ZnDecoration, reserved);
ENDS_WITH(ZnEvent, key);
ENDS_WITH(ZnHostApiV1, set_status);
ENDS_WITH(ZnPluginApiV1, will_release_widget_view);

#define ROW(T, F) { #T "." #F, offsetof(T, F) }
typedef struct { const char *name; size_t value; } ZnLayoutRow;

static const ZnLayoutRow rows[] = {
    { "ZnStr", sizeof(ZnStr) }, { "ZnBuf", sizeof(ZnBuf) }, { "ZnArray", sizeof(ZnArray) }, { "ZnRange", sizeof(ZnRange) },
    { "ZnDocInfo", sizeof(ZnDocInfo) }, ROW(ZnDocInfo, rev), ROW(ZnDocInfo, path),
    { "ZnEdit", sizeof(ZnEdit) }, ROW(ZnEdit, text),
    { "ZnSelection", sizeof(ZnSelection) }, ROW(ZnSelection, ranges), ROW(ZnSelection, block),
    { "ZnCommandDesc", sizeof(ZnCommandDesc) }, ROW(ZnCommandDesc, id), ROW(ZnCommandDesc, shortcut),
    { "ZnToolbarItem", sizeof(ZnToolbarItem) }, ROW(ZnToolbarItem, command_id), ROW(ZnToolbarItem, options),
    { "ZnPanelDesc", sizeof(ZnPanelDesc) }, ROW(ZnPanelDesc, size), ROW(ZnPanelDesc, title),
    { "ZnDecoration", sizeof(ZnDecoration) }, ROW(ZnDecoration, range), ROW(ZnDecoration, kind), ROW(ZnDecoration, font_scale),
    ROW(ZnDecoration, bar_token), ROW(ZnDecoration, widget_width), ROW(ZnDecoration, widget_data),
    ROW(ZnDecoration, reveal_range), ROW(ZnDecoration, widget_height), ROW(ZnDecoration, reserved),
    { "ZnTableCell", sizeof(ZnTableCell) }, ROW(ZnTableCell, range), ROW(ZnTableCell, before), ROW(ZnTableCell, after),
    { "ZnTable", sizeof(ZnTable) }, ROW(ZnTable, aligns), ROW(ZnTable, cells),
    { "ZnTableCursor", sizeof(ZnTableCursor) }, ROW(ZnTableCursor, row), ROW(ZnTableCursor, columns), ROW(ZnTableCursor, deco_id),
    { "ZnWidgetText", sizeof(ZnWidgetText) }, ROW(ZnWidgetText, text),
    { "ZnLayout", sizeof(ZnLayout) }, ROW(ZnLayout, rule_token), ROW(ZnLayout, line_height), ROW(ZnLayout, rule_width),
    ROW(ZnLayout, indent), ROW(ZnLayout, hang),
    { "ZnSyntax", sizeof(ZnSyntax) }, ROW(ZnSyntax, code), ROW(ZnSyntax, language),
    { "ZnEvent", sizeof(ZnEvent) }, ROW(ZnEvent, doc), ROW(ZnEvent, range), ROW(ZnEvent, text), ROW(ZnEvent, deco_id), ROW(ZnEvent, key),
    { "ZnHostApiV1", sizeof(ZnHostApiV1) }, ROW(ZnHostApiV1, log), ROW(ZnHostApiV1, apply_edits), ROW(ZnHostApiV1, register_command),
    ROW(ZnHostApiV1, panel_create), ROW(ZnHostApiV1, set_decorations), ROW(ZnHostApiV1, setting_string),
    ROW(ZnHostApiV1, translate), ROW(ZnHostApiV1, run_host_command),
    ROW(ZnHostApiV1, table_cursor_get), ROW(ZnHostApiV1, table_cursor_set), ROW(ZnHostApiV1, set_text_column),
    ROW(ZnHostApiV1, set_status),
    { "ZnPluginApiV1", sizeof(ZnPluginApiV1) }, ROW(ZnPluginApiV1, ctx), ROW(ZnPluginApiV1, on_command),
    ROW(ZnPluginApiV1, will_release_widget_view),
    { "ZN_PLUGIN_API_V1_MIN_SIZE", ZN_PLUGIN_API_V1_MIN_SIZE }, { "ZN_TOOLBAR_ITEM_MIN_SIZE", ZN_TOOLBAR_ITEM_MIN_SIZE },
    { "ZN_EDIT_MIN_SIZE", ZN_EDIT_MIN_SIZE }, { "ZN_TABLE_MIN_SIZE", ZN_TABLE_MIN_SIZE },
    { "ZN_TABLE_CELL_MIN_SIZE", ZN_TABLE_CELL_MIN_SIZE }, { "ZN_DECORATION_MIN_SIZE", ZN_DECORATION_MIN_SIZE },
    { "ZN_WIDGET_TEXT_MIN_SIZE", ZN_WIDGET_TEXT_MIN_SIZE }, { "ZN_LAYOUT_MIN_SIZE", ZN_LAYOUT_MIN_SIZE },
    { "ZN_SYNTAX_MIN_SIZE", ZN_SYNTAX_MIN_SIZE },
};

size_t zn_abi_layout_count(void) { return sizeof(rows) / sizeof(rows[0]); }
const char *zn_abi_layout_name(size_t i) { return rows[i].name; }
size_t zn_abi_layout_value(size_t i) { return rows[i].value; }
