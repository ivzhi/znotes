//! CSV for znotes: which delimiter a file has, what is wrong with it, and which column the cursor is in.
//!
//! `parse`, `delimiter` and `check` know nothing about znotes and macOS.

mod app;
mod check;
mod colors;
mod convert;
mod delimiter;
mod doc;
mod forms;
mod parse;
mod strings;
mod table;
mod testing;
mod worker;

znotes_plugin::znotes_plugin!(app::Csv);
