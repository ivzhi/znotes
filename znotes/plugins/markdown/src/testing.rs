//! Commands for the end-to-end tests. They exist only when the app runs a test script (`ZNOTES_TEST_SCRIPT`).
//!
//! A command that answers gets the file for the answer in its id: `test-state:<file>`, `test-eval:<file>\n<JavaScript>`.
//! An empty answer says that there is nothing to ask yet.

use crate::address::Address;
use crate::app::{later, App};
use crate::bytes::Bytes;
use crate::image_load::Loaded;
use crate::includes::Needs;
use crate::modes::Mode;
use crate::tab::{quote, Fail};
use crate::view::PANIC_NEXT;
use std::fmt::Write;
use std::sync::atomic::Ordering;
use znotes_plugin::*;

const EVAL: &str = "try { return JSON.stringify((() => (%))()) ?? 'null' } catch (e) { return 'error: ' + e }";

pub fn command(app: &mut App, id: &str, doc: Option<Doc>) -> Result<()> {
    let (name, arg) = id.split_once(':').unwrap_or((id, ""));
    let key = doc.map_or(0, |d| d.handle());
    if name == "test-state" {
        return write(arg, &state(app, key));
    }
    if name == "test-panic-parse" {
        app.worker.panic_next();
        return Ok(());
    }
    if name == "test-panic" {
        panic!("test");
    }
    if name == "test-hidden-room" {
        app.hidden_room = arg.parse().map_err(|_| Error::INVALID_ARG)?;
        return Ok(());
    }
    if name == "test-hold-images" {
        app.held = Some(Vec::new());
        return Ok(());
    }
    if name == "test-release-images" {
        for (key, task, image) in app.held.take().unwrap_or_default() {
            app.image_read(key, task, image);
        }
        return Ok(());
    }
    if name == "test-web" {
        let (address, answer) = arg.split_once('\n').ok_or(Error::INVALID_ARG)?;
        let (kind, text) = answer.split_once('\n').unwrap_or((answer, ""));
        let (kind, text) = (kind.to_string(), text.to_string());
        let answer = move || match &*kind {
            "text" => {
                let mut data = Bytes::with_room(text.len()).filter(|_| !text.is_empty());
                data.as_mut().map(|d| d.push(text.as_bytes()));
                data.map_or(Loaded::Empty, Loaded::Data)
            }
            "moved" => Loaded::Moved(text.clone()),
            "large" => Loaded::TooLarge,
            _ => Loaded::Nothing,
        };
        app.web.insert(address.into(), Box::new(answer));
        return Ok(());
    }
    // The window of a large diagram, and where files of pictures go.
    match name {
        "test-large" => return write(arg, &large(app)),
        "test-large-key" => {
            if let Some(view) = &app.figures.large {
                view.key(arg);
            }
            return Ok(());
        }
        "test-large-view" => {
            if let Some(view) = &app.figures.large {
                view.take_view(arg.parse().unwrap_or(usize::MAX));
            }
            return Ok(());
        }
        "test-large-click" => {
            let at = arg.split_once(' ').and_then(|(x, y)| Some((x.parse().ok()?, y.parse().ok()?)));
            if let Some((view, (x, y))) = app.figures.large.as_ref().zip(at) {
                view.click(x, y);
            }
            return Ok(());
        }
        "test-save-to" => {
            app.figures.save_to = Some(arg.into());
            return Ok(());
        }
        _ => {}
    }
    if name == "test-slow" {
        app.worker.set_slow(arg.parse().unwrap_or(0));
        return Ok(());
    }
    match name {
        "test-form-state" => return write(arg, &app.form_state()),
        "test-form" => app.fill_form(arg),
        "test-form-file" => app.choose_in_form(arg.as_ref()),
        "test-form-press" => app.press_in_form(arg.parse().unwrap_or(usize::MAX)),
        _ => {}
    }
    if name.starts_with("test-form") {
        return Ok(());
    }
    if name == "test-press-load" {
        return press_load(app, key, arg);
    }
    if name == "test-eval" {
        return eval(app, key, arg);
    }
    // A button of the error of the first diagram in the text that has one: `<number>[ <address>]`, or `double`.
    if name == "test-press-diagram" {
        if arg == "double" {
            return double(app, key, None);
        }
        let (number, before) = arg.split_once(' ').map_or((arg, None), |(n, address)| (n, Some(address)));
        return app.press_diagram(key, number.parse().unwrap_or(0), before).ok_or(Error::PLUGIN);
    }
    // The list of views of the first diagram in the text that has one: `<number>`.
    if name == "test-choose-view" {
        return app.take_view(key, arg.parse().unwrap_or(usize::MAX)).ok_or(Error::PLUGIN);
    }
    // The menu of the first image that has views: `<number>`.
    if name == "test-image-view" {
        if let Some(look) = app.tabs.get(&key).and_then(|t| t.look.as_ref()) {
            look.take_view_of_picture(arg.parse().unwrap_or(usize::MAX));
        }
        return Ok(());
    }
    // `<file>\n<what>`: see `mouse_in_diagram`.
    if name == "test-mouse" {
        let (file, what) = arg.split_once('\n').ok_or(Error::PLUGIN)?;
        let menu = app.mouse_in_diagram(key, what).ok_or(Error::PLUGIN)?;
        return write(file, &menu.join("\n"));
    }
    let next = app.id();
    let tab = app.tabs.get(&key).ok_or(Error::PLUGIN)?;
    let view = tab.view.as_ref().ok_or(Error::PLUGIN)?;
    match name {
        "test-kill" => view.kill_page(),
        // As a portion that never ends.
        "test-hang" => app.send(key, Some("while (true) {}".into())),
        // znotes stands still for longer than a page may be silent. The page answers soon after that.
        "test-freeze" => {
            app.send(key, Some("await new Promise((r) => setTimeout(r, 11500)); return ''".into()));
            std::thread::sleep(std::time::Duration::from_secs(11));
        }
        "test-panic-handler" => {
            PANIC_NEXT.store(true, Ordering::Relaxed);
            view.call(next, "return ''");
        }
        "test-picture" => view.picture(arg.to_string()),
        "test-press" => view.press(arg == "stop"),
        _ => return Err(Error::NOT_FOUND),
    }
    Ok(())
}

/// Two clicks on the first button of a frame, or of a diagram without `url`. The second one comes as soon as the next
/// question is there, and counts as such however late it is.
fn double(app: &mut App, key: u64, url: Option<String>) -> Result<()> {
    let was = question(app, key, url.as_deref()).ok_or(Error::PLUGIN)?;
    press_first(app, key, url.as_deref());
    second_click(app, key, url, was);
    Ok(())
}

fn question(app: &App, key: u64, url: Option<&str>) -> Option<String> {
    let look = app.tabs.get(&key)?.look.as_ref()?;
    match url {
        Some(url) => look.question(url),
        None => look.question_of_diagram(),
    }
}

fn press_first(app: &mut App, key: u64, url: Option<&str>) {
    if url.is_none() {
        app.press_diagram(key, 0, None);
    } else if let Some(look) = app.tabs.get(&key).and_then(|t| t.look.as_ref()) {
        look.press(url);
    }
}

fn second_click(app: &mut App, key: u64, url: Option<String>, was: String) {
    if question(app, key, url.as_deref()).is_some_and(|q| q != was) {
        crate::question::at_once(|| press_first(app, key, url.as_deref()));
        app.second_clicks += 1;
        return;
    }
    let host = app.host;
    std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(5));
        later(host, move |a| second_click(a, key, url, was));
    });
}

/// The button of a frame: `[<address of the image>[\n<how>]]`. How: `twice`, `double`, or an address that the frame
/// asks for from the moment between the press and its handling.
fn press_load(app: &mut App, key: u64, arg: &str) -> Result<()> {
    let (url, how) = arg.split_once('\n').unwrap_or((arg, ""));
    if how == "double" {
        return double(app, key, Some(url.into()));
    }
    let look = app.tabs.get(&key).and_then(|t| t.look.as_ref()).ok_or(Error::PLUGIN)?;
    let one = Some(url).filter(|u| !u.is_empty());
    if !how.is_empty() && how != "twice" {
        let needs = Needs { addresses: [Address::written(how).ok_or(Error::INVALID_ARG)?].into(), ..Needs::default() };
        let url = url.to_string();
        later(app.host, move |a| {
            if let Some(look) = a.tabs.get_mut(&key).and_then(|t| t.look.as_mut()) {
                look.ask_instead(&url, needs);
            }
            a.send_layer(key);
        });
    }
    look.press(one);
    if how == "twice" {
        look.press(one);
    }
    Ok(())
}

/// A page that is still loading would run the script in the empty document before it, or never answer; without a web
/// view nothing runs at all. The answer is empty then, and the test asks again.
fn eval(app: &mut App, key: u64, arg: &str) -> Result<()> {
    let (file, js) = arg.split_once('\n').ok_or(Error::INVALID_ARG)?;
    let next = app.id();
    let page = app.tabs.get(&key).filter(|t| t.loaded).and_then(|t| t.view.as_ref()).filter(|v| v.has_web());
    let Some(view) = page else { return write(file, "") };
    app.evals.insert(next, file.to_string());
    view.call(next, &EVAL.replace('%', js));
    Ok(())
}

fn large(app: &App) -> String {
    let Some(view) = &app.figures.large else { return "{\"open\":false}".into() };
    let mut out = String::from("{\"title\":");
    quote(&view.title(), &mut out);
    out + "," + &view.state() + "}"
}

pub fn write(file: &str, text: &str) -> Result<()> {
    // Written whole or not at all: the test waits for the file.
    let tmp = format!("{file}.tmp");
    std::fs::write(&tmp, text).and_then(|()| std::fs::rename(&tmp, file)).map_err(|_| Error::PLUGIN)
}

fn state(app: &App, key: u64) -> String {
    let mut out = String::from("{");
    let mode = |m: Option<Mode>| match m {
        None => "undecided",
        Some(m) => m.name(),
    };
    let pages = app.tabs.values().filter(|t| t.view.as_ref().is_some_and(|v| v.has_web())).count();
    let _ = write!(out, "\"tabs\":{},\"pages\":{pages},\"reads\":{},", app.tabs.len(), app.reads);
    let _ = write!(out, "\"last\":\"{}\",\"opened\":[", mode(Some(app.last.mode)));
    for (i, url) in app.opened.iter().enumerate() {
        out.push_str(if i > 0 { "," } else { "" });
        quote(url, &mut out);
    }
    out.push_str("],\"requests\":[");
    for (i, url) in app.requests.iter().enumerate() {
        out.push_str(if i > 0 { "," } else { "" });
        quote(url, &mut out);
    }
    let _ = write!(out, "],\"second\":{}", app.second_clicks);
    let _ = write!(out, ",\"measured\":{}", crate::image_view::MEASURED.with(std::cell::Cell::get));
    let _ = write!(out, ",\"goal\":{},\"held\":{}", app.goal.is_some(), app.held.as_ref().map_or(0, Vec::len));
    if let Some(t) = app.tabs.get(&key) {
        let fail = match t.fail {
            None => "",
            Some(Fail::Crashed) => "crashed",
            Some(Fail::Hung) => "hung",
            Some(Fail::Parser) => "parser",
        };
        let _ = write!(
            out,
            ",\"mode\":\"{}\",\"big\":{},\"busy\":{},\"fresh\":{},\"sections\":{},\"fail\":\"{fail}\",\"place\":\"{:?}\",\"leader\":\"{:?}\"",
            mode(t.mode),
            t.big,
            t.busy(),
            !t.stale && !t.busy() && t.loaded,
            t.sections(),
            t.place,
            t.sync.leader,
        );
        if let Some(l) = &t.look {
            let ready = l.job == 0 && t.doc.info().is_ok_and(|i| i.rev == l.rev);
            let _ = write!(out, ",\"toolbox\":{}", t.toolbox.is_ready(t.doc));
            let _ = write!(out, ",\"formatted\":{ready},\"parsed\":[{},{}],\"images\":{{", l.parsed.0, l.parsed.1);
            for (i, (url, what)) in l.state().into_iter().enumerate() {
                out.push_str(if i > 0 { "," } else { "" });
                quote(&url, &mut out);
                out.push(':');
                quote(&what, &mut out);
            }
            out.push_str("},\"choices\":{");
            for (i, (url, views)) in l.views_of_pictures().into_iter().enumerate() {
                out.push_str(if i > 0 { "," } else { "" });
                quote(&url, &mut out);
                out.push(':');
                quote(&views.join("\n"), &mut out);
            }
            out.push_str("},\"pixels\":{");
            for (i, (url, (width, height))) in l.pixels().into_iter().enumerate() {
                out.push_str(if i > 0 { "," } else { "" });
                quote(url, &mut out);
                let _ = write!(out, ":[{width},{height}]");
            }
            let _ = write!(
                out,
                "}},\"drawn\":{},\"waiting\":{}",
                l.drawn_diagrams(),
                l.diagrams.len() - l.drawn_diagrams()
            );
            let _ = write!(out, ",\"diagrams\":[{}]", l.diagram_state());
        }
        let first = t.doc.visible_range().and_then(|v| t.doc.text_range(v)).unwrap_or_default();
        out.push_str(",\"first\":");
        quote(first.lines().next().unwrap_or(""), &mut out);
        if let Some(s) = t.view.as_ref().map(|v| v.strip()) {
            let _ = write!(out, ",\"refresh\":{},\"stop\":{},\"strip\":", s.refresh, s.stop);
            quote(&s.text, &mut out);
        }
    }
    out.push('}');
    out
}
