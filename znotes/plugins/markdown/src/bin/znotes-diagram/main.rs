//! Draws diagrams for the Markdown plugin: requests of `diagram_wire` come on the standard input, answers go to the
//! standard output, one for each; for a text with views their list goes first. It ends with the input.
//!
//! The text of a diagram may be written by anybody, and the engine that reads it is large. So the order below matters: by
//! the time the first byte of a request is read, the process cannot open files, reach the network or start programs.

#[cfg(test)]
#[path = "../../clock.rs"]
#[allow(dead_code)]
mod clock;
#[path = "../../diagram_wire.rs"]
mod diagram_wire;
mod engine;
mod fonts;
/// Of the plugin: the program knows nothing about it.
mod includes {
    pub type Lacks = ();
}
#[path = "../../jail.rs"]
mod jail;
#[path = "../../raster.rs"]
#[allow(dead_code)] // the plugin reads what is written here
mod raster;
mod render;
mod structurizr;
#[path = "../../structurizr_lines.rs"]
#[allow(dead_code)] // the plugin has to know less
mod structurizr_lines;
#[path = "../../structurizr_says.rs"]
mod structurizr_says;
#[path = "../../structurizr_text.rs"]
#[allow(dead_code)] // whether a text is one of Structurizr the plugin asks
mod structurizr_text;
#[cfg(test)]
#[path = "../../svg_clean.rs"]
mod svg_clean;
#[cfg(test)]
mod tests;

use diagram_wire::*;
use std::process::ExitCode;
use std::time::Duration;

const PROFILE: &str = "(version 1)
(deny default)
; fonts of macOS: to measure and to draw text
(allow file-read* (subpath \"/System/Library/Fonts\"))
; fonts installed for all users
(allow file-read* (subpath \"/Library/Fonts\"))
";

/// Memory in bytes, as Activity Monitor counts it.
const MEMORY: u64 = 768 << 20;

fn main() -> ExitCode {
    if !jail::only_pipes() {
        eprintln!("{PROGRAM}: something is open besides the standard input and output");
        return ExitCode::from(2);
    }
    let argument = std::env::args_os().nth(1);
    let Some(language) = Language::ALL.into_iter().find(|l| argument.as_ref().is_some_and(|a| a == l.name())) else {
        eprintln!("{PROGRAM}: the argument is the language: mermaid, plantuml or structurizr");
        return ExitCode::from(2);
    };
    if !jail::watch(MEMORY, Duration::from_millis(50), 3) {
        return ExitCode::from(2);
    }
    // CoreText needs a while for the first text of a process, and the engine for its loading: both at once.
    let warm = std::thread::spawn(|| objc2::rc::autoreleasepool(|_| fonts::warm_up()));
    let engine = engine::Engine::load(language).and_then(|engine| {
        let _ = warm.join();
        jail::enter(PROFILE).map(|()| engine)
    });
    let engine = match engine {
        Ok(engine) => engine,
        Err(e) => {
            eprintln!("{PROGRAM}: {e}");
            return ExitCode::from(2);
        }
    };
    let render = render::Render::new();
    let (mut from, mut to) = (std::io::stdin().lock(), std::io::stdout().lock());
    loop {
        let request = match Request::read(&mut from) {
            Ok(Some(request)) => request,
            Ok(None) => return ExitCode::SUCCESS,
            Err(e) => {
                eprintln!("{PROGRAM}: {e}");
                return ExitCode::FAILURE;
            }
        };
        let sent = objc2::rc::autoreleasepool(|_| match request {
            Request::Draw { dark, font, text, files, links, bounds, view, key, styling } => {
                let drawn = match language {
                    Language::Structurizr => {
                        // When nobody reads it, the answer fails too.
                        let tell = |views: &Views| _ = send(&mut to, &views_bytes(views));
                        let which = structurizr::Which { view, key: key.as_deref() };
                        engine.draw_view(
                            &text,
                            &structurizr::Files::new(&files, &links, &styling),
                            dark,
                            &font,
                            which,
                            tell,
                        )
                    }
                    _ => engine.include(&files, &links).and_then(|()| engine.draw(&text, dark, &font, bounds)),
                };
                send(&mut to, &drawn.map_or_else(|f| f.bytes(), |d| d.bytes()))
            }
            Request::Icons { theme } => send(&mut to, &names_bytes(&structurizr::icons(&theme))),
            Request::Collect { text, until } => match engine.collect(&text, until) {
                Ok(paths) => send(&mut to, &paths.bytes()),
                Err(e) => Err(std::io::Error::other(e)),
            },
            Request::Raster(part) => match render.raster(&part) {
                Ok(raster) => raster.write(&mut to),
                Err(message) => send(&mut to, &Failure::new(Fault::Engine, 0, message).bytes()),
            },
        });
        if sent.is_err() {
            return ExitCode::FAILURE;
        }
    }
}
