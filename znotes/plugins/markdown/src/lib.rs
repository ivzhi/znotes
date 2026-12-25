//! Markdown for znotes: the rendered document next to its source.

mod app;
mod diff;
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
mod testing;
mod view;
mod worker;

znotes_plugin::znotes_plugin!(app::Markdown);
