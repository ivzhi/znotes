//! The Rust view of the ABI structs must match the C compiler's (Sources/ZNotesPluginABI/abi.c),
//! the same table the Swift layout test checks.

use std::collections::HashMap;
use std::mem::{offset_of, size_of};
use std::path::PathBuf;
use std::process::Command;
use znotes_plugin::sys::*;

fn c_layout() -> HashMap<String, usize> {
    let abi = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../Sources/ZNotesPluginABI");
    let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR"));
    let main = dir.join("layout_main.c");
    std::fs::write(
        &main,
        "#include <stdio.h>\n#include \"znotes_plugin_layout.h\"\n\
         int main(void) { for (size_t i = 0; i < zn_abi_layout_count(); i++) \
         printf(\"%s %zu\\n\", zn_abi_layout_name(i), zn_abi_layout_value(i)); return 0; }\n",
    )
    .unwrap();
    let exe = dir.join("layout_main");
    let st = Command::new("xcrun")
        .args(["clang", "-I"])
        .arg(abi.join("include"))
        .arg(abi.join("abi.c"))
        .arg(&main)
        .arg("-o")
        .arg(&exe)
        .status()
        .expect("xcrun clang");
    assert!(st.success());
    let out = Command::new(&exe).output().unwrap();
    String::from_utf8(out.stdout)
        .unwrap()
        .lines()
        .map(|l| {
            let (k, v) = l.rsplit_once(' ').unwrap();
            (k.to_string(), v.parse().unwrap())
        })
        .collect()
}

#[test]
fn rust_layout_matches_c() {
    let c = c_layout();
    let ptr = size_of::<usize>();
    let rust: Vec<(&str, usize)> = vec![
        ("ZnStr", size_of::<ZnStr>()),
        ("ZnBuf", size_of::<ZnBuf>()),
        ("ZnArray", size_of::<ZnArray>()),
        ("ZnRange", size_of::<ZnRange>()),
        ("ZnDocInfo", size_of::<ZnDocInfo>()),
        ("ZnDocInfo.rev", offset_of!(ZnDocInfo, rev)),
        ("ZnDocInfo.path", offset_of!(ZnDocInfo, path)),
        ("ZnEdit", size_of::<ZnEdit>()),
        ("ZnEdit.text", offset_of!(ZnEdit, text)),
        ("ZnSelection", size_of::<ZnSelection>()),
        ("ZnSelection.ranges", offset_of!(ZnSelection, ranges)),
        ("ZnSelection.block", offset_of!(ZnSelection, block)),
        ("ZnCommandDesc", size_of::<ZnCommandDesc>()),
        ("ZnCommandDesc.id", offset_of!(ZnCommandDesc, id)),
        ("ZnCommandDesc.shortcut", offset_of!(ZnCommandDesc, shortcut)),
        ("ZnToolbarItem", size_of::<ZnToolbarItem>()),
        ("ZnToolbarItem.command_id", offset_of!(ZnToolbarItem, command_id)),
        ("ZnToolbarItem.options", offset_of!(ZnToolbarItem, options)),
        ("ZnPanelDesc", size_of::<ZnPanelDesc>()),
        ("ZnPanelDesc.size", offset_of!(ZnPanelDesc, size)),
        ("ZnPanelDesc.title", offset_of!(ZnPanelDesc, title)),
        ("ZnDecoration", size_of::<ZnDecoration>()),
        ("ZnDecoration.range", offset_of!(ZnDecoration, range)),
        ("ZnDecoration.kind", offset_of!(ZnDecoration, kind)),
        ("ZnDecoration.font_scale", offset_of!(ZnDecoration, font_scale)),
        ("ZnDecoration.bar_token", offset_of!(ZnDecoration, bar_token)),
        ("ZnDecoration.widget_width", offset_of!(ZnDecoration, widget_width)),
        ("ZnDecoration.widget_data", offset_of!(ZnDecoration, widget_data)),
        ("ZnDecoration.reveal_range", offset_of!(ZnDecoration, reveal_range)),
        ("ZnDecoration.widget_height", offset_of!(ZnDecoration, widget_height)),
        ("ZnDecoration.reserved", offset_of!(ZnDecoration, reserved)),
        ("ZnTableCell", size_of::<ZnTableCell>()),
        ("ZnTableCell.range", offset_of!(ZnTableCell, range)),
        ("ZnTableCell.before", offset_of!(ZnTableCell, before)),
        ("ZnTableCell.after", offset_of!(ZnTableCell, after)),
        ("ZnTable", size_of::<ZnTable>()),
        ("ZnTable.aligns", offset_of!(ZnTable, aligns)),
        ("ZnTable.cells", offset_of!(ZnTable, cells)),
        ("ZnTableCursor", size_of::<ZnTableCursor>()),
        ("ZnTableCursor.row", offset_of!(ZnTableCursor, row)),
        ("ZnTableCursor.columns", offset_of!(ZnTableCursor, columns)),
        ("ZnTableCursor.deco_id", offset_of!(ZnTableCursor, deco_id)),
        ("ZnWidgetText", size_of::<ZnWidgetText>()),
        ("ZnWidgetText.text", offset_of!(ZnWidgetText, text)),
        ("ZnLayout", size_of::<ZnLayout>()),
        ("ZnLayout.rule_token", offset_of!(ZnLayout, rule_token)),
        ("ZnLayout.line_height", offset_of!(ZnLayout, line_height)),
        ("ZnLayout.rule_width", offset_of!(ZnLayout, rule_width)),
        ("ZnLayout.indent", offset_of!(ZnLayout, indent)),
        ("ZnLayout.hang", offset_of!(ZnLayout, hang)),
        ("ZnSyntax", size_of::<ZnSyntax>()),
        ("ZnSyntax.code", offset_of!(ZnSyntax, code)),
        ("ZnSyntax.language", offset_of!(ZnSyntax, language)),
        ("ZnEvent", size_of::<ZnEvent>()),
        ("ZnEvent.doc", offset_of!(ZnEvent, doc)),
        ("ZnEvent.range", offset_of!(ZnEvent, range)),
        ("ZnEvent.text", offset_of!(ZnEvent, text)),
        ("ZnEvent.deco_id", offset_of!(ZnEvent, deco_id)),
        ("ZnEvent.key", offset_of!(ZnEvent, key)),
        ("ZnHostApiV1", size_of::<ZnHostApiV1>()),
        ("ZnHostApiV1.log", offset_of!(ZnHostApiV1, log)),
        ("ZnHostApiV1.apply_edits", offset_of!(ZnHostApiV1, apply_edits)),
        ("ZnHostApiV1.register_command", offset_of!(ZnHostApiV1, register_command)),
        ("ZnHostApiV1.panel_create", offset_of!(ZnHostApiV1, panel_create)),
        ("ZnHostApiV1.set_decorations", offset_of!(ZnHostApiV1, set_decorations)),
        ("ZnHostApiV1.setting_string", offset_of!(ZnHostApiV1, setting_string)),
        ("ZnHostApiV1.translate", offset_of!(ZnHostApiV1, translate)),
        ("ZnHostApiV1.run_host_command", offset_of!(ZnHostApiV1, run_host_command)),
        ("ZnHostApiV1.table_cursor_get", offset_of!(ZnHostApiV1, table_cursor_get)),
        ("ZnHostApiV1.table_cursor_set", offset_of!(ZnHostApiV1, table_cursor_set)),
        ("ZnHostApiV1.set_text_column", offset_of!(ZnHostApiV1, set_text_column)),
        ("ZnHostApiV1.set_status", offset_of!(ZnHostApiV1, set_status)),
        ("ZnPluginApiV1", size_of::<ZnPluginApiV1>()),
        ("ZnPluginApiV1.ctx", offset_of!(ZnPluginApiV1, ctx)),
        ("ZnPluginApiV1.on_command", offset_of!(ZnPluginApiV1, on_command)),
        ("ZnPluginApiV1.will_release_widget_view", offset_of!(ZnPluginApiV1, will_release_widget_view)),
        ("ZN_PLUGIN_API_V1_MIN_SIZE", offset_of!(ZnPluginApiV1, on_command) + ptr),
        ("ZN_TOOLBAR_ITEM_MIN_SIZE", offset_of!(ZnToolbarItem, command_id) + size_of::<ZnStr>()),
        ("ZN_EDIT_MIN_SIZE", offset_of!(ZnEdit, text) + size_of::<ZnStr>()),
        ("ZN_TABLE_MIN_SIZE", offset_of!(ZnTable, cells) + size_of::<ZnArray>()),
        ("ZN_TABLE_CELL_MIN_SIZE", offset_of!(ZnTableCell, after) + size_of::<ZnStr>()),
        ("ZN_WIDGET_TEXT_MIN_SIZE", offset_of!(ZnWidgetText, text) + size_of::<ZnStr>()),
        ("ZN_LAYOUT_MIN_SIZE", offset_of!(ZnLayout, rule_width) + size_of::<f32>()),
        ("ZN_SYNTAX_MIN_SIZE", offset_of!(ZnSyntax, language) + size_of::<ZnStr>()),
        ("ZN_DECORATION_MIN_SIZE", offset_of!(ZnDecoration, bar_token) + size_of::<u32>()),
    ];
    assert_eq!(rust.len(), c.len(), "the C table has rows this test does not check");
    for (name, value) in rust {
        assert_eq!(Some(&value), c.get(name), "{name}");
    }
}
