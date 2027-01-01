//! Markdown for znotes: the rendered document next to its source, or the source itself formatted in place.

mod address;
mod alert;
mod allow;
mod app;
mod blocks;
mod bytes;
#[cfg(test)]
mod clock;
mod decorate;
mod diagram;
mod diagram_block;
mod diagram_load;
mod diagram_map;
mod diagram_sheet;
mod diagram_view;
mod diagram_wire;
mod diff;
mod directives;
mod dsl_blocks;
mod edits;
mod figures;
mod files;
mod forms;
#[cfg(test)]
mod guide;
mod html;
mod identity;
mod image_ask;
mod image_load;
mod image_view;
mod images;
mod include_scan;
mod includes;
mod links;
mod look;
mod modes;
mod nesting;
mod parse;
mod picture;
mod plantuml_lines;
mod question;
mod raster;
mod read;
mod rows;
mod shapes;
mod spawn;
mod strings;
#[allow(dead_code)] // the program reads all of the language
mod structurizr_lines;
mod structurizr_says;
mod structurizr_scan;
mod structurizr_text;
mod styling;
mod svg_clean;
mod sync;
mod tab;
mod table;
mod templates;
mod testing;
mod text_diagrams;
mod toolbox;
mod view;
mod views;
mod worker;
mod wysiwyg;

znotes_plugin::znotes_plugin!(app::Markdown);
