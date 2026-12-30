//! Commands for the end-to-end tests. They exist only when the app runs a test script (`ZNOTES_TEST_SCRIPT`).

use crate::app::App;
use std::fmt::Write;
use znotes_plugin::*;

pub fn command(app: &mut App, id: &str, doc: Option<Doc>) -> Result<()> {
    let (name, arg) = id.split_once(':').unwrap_or((id, ""));
    match name {
        // The answer goes into the file: the test waits for it.
        "test-state" => return write(arg, &state(app, doc.map_or(0, |d| d.handle()))),
        "test-slow" => app.worker.set_slow(arg.parse().unwrap_or(0)),
        "test-refuse" => app.refuse_next = true,
        "test-panic" => app.worker.panic_next(),
        "test-done" => app.press_result(None),
        "test-again" => app.press_result(arg.parse().ok()),
        "test-convert" => {
            let (from, to) = arg.split_once(',').ok_or(Error::INVALID_ARG)?;
            app.press_question(from.parse().unwrap_or(0), to.parse().unwrap_or(0));
        }
        _ => return Err(Error::NOT_FOUND),
    }
    Ok(())
}

fn write(file: &str, text: &str) -> Result<()> {
    // Written whole or not at all.
    let tmp = format!("{file}.tmp");
    std::fs::write(&tmp, text).and_then(|()| std::fs::rename(&tmp, file)).map_err(|_| Error::PLUGIN)
}

fn state(app: &App, key: u64) -> String {
    let mut out = String::from("{");
    if let Some((is_busy, issues, columns)) = app.state(key) {
        let delimiter = match columns.map(|c| c.delimiter) {
            None => "unknown",
            Some(None) => "none",
            Some(Some(d)) => d.name(),
        };
        let _ = write!(out, "\"busy\":{is_busy},\"issues\":{issues},\"delimiter\":\"{delimiter}\",");
    }
    let _ = write!(
        out,
        "\"checks\":{},\"longest\":{},\"typing\":{},\"applying\":{},\"painting\":{},\"colored\":{},",
        app.checks,
        app.longest.as_secs_f64() * 1000.0,
        app.typing.as_secs_f64() * 1000.0,
        app.applying.as_secs_f64() * 1000.0,
        app.painting.as_secs_f64() * 1000.0,
        app.tabs.get(&key).filter(|t| t.painted.is_some()).map_or(0, |t| t.colored)
    );
    let table = app.tabs.get(&key).and_then(|t| t.table.as_ref());
    let _ = write!(out, "\"table\":{},", table.map_or("null".to_string(), |t| t.state()));
    out += "\"window\":";
    list(&app.result_texts(), &mut out);
    out += ",\"announced\":";
    list(&app.announced, &mut out);
    out + "}"
}

pub fn list(texts: &[String], out: &mut String) {
    out.push('[');
    for (i, text) in texts.iter().enumerate() {
        out.push_str(if i > 0 { ",\"" } else { "\"" });
        for c in text.chars() {
            match c {
                '"' | '\\' => out.extend(['\\', c]),
                c if c < ' ' => {
                    let _ = write!(out, "\\u{:04x}", c as u32);
                }
                c => out.push(c),
            }
        }
        out.push('"');
    }
    out.push(']');
}
