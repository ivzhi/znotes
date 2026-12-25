//! Markdown for znotes: the rendered document next to its source.

mod app;
#[cfg(test)]
mod decorate;
mod diff;
// Only for its tests until the toolbox has buttons.
#[cfg(test)]
mod edits;
mod files;
mod html;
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

znotes_plugin::znotes_plugin!(app::Markdown);
