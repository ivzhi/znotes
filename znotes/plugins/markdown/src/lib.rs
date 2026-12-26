//! Markdown for znotes: the rendered document next to its source, or the source itself formatted in place.

mod app;
mod decorate;
mod diff;
// Only for its tests until the toolbox has buttons.
#[cfg(test)]
mod edits;
mod files;
mod html;
mod identity;
mod image_load;
mod image_view;
mod images;
mod links;
mod modes;
mod nesting;
mod parse;
mod read;
mod strings;
mod sync;
mod tab;
#[cfg(test)]
mod table;
mod testing;
mod view;
mod worker;
mod wysiwyg;

znotes_plugin::znotes_plugin!(app::Markdown);
