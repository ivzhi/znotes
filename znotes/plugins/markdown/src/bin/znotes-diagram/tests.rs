//! What is checked from inside: the engine after it is loaded, and what a process can do after `jail::enter`.
//! tests/diagram_program.rs checks the built program from outside.

use super::*;
use std::ffi::{c_char, c_int, CString};
use std::io::Error;
use std::process::Command;

fn draw(engine: &engine::Engine, text: &str) -> Drawing {
    engine.draw(text, false, "", Bounds::NONE).unwrap_or_else(|e| panic!("{e:?}: {text}"))
}

/// The sandbox cannot be left, so a test that enters it goes on in a process of its own. `true`: this is that process.
fn alone(name: &str) -> bool {
    const AGAIN: &str = "ZNOTES_TEST_JAIL";
    if std::env::var_os(AGAIN).is_some() {
        return true;
    }
    let mut again = Command::new(std::env::current_exe().unwrap());
    let output = again
        .args(["--exact", &format!("tests::{name}"), "--nocapture"])
        .env(AGAIN, "1")
        .stdin(std::process::Stdio::null())
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    false
}

/// Every way to make code out of a string, after the engine is loaded.
#[test]
fn no_code_from_strings() {
    let person = "workspace {\nmodel {\nperson A\n}\n}";
    let texts =
        [(Language::Mermaid, "graph TD; A-->B"), (Language::PlantUml, "class A"), (Language::Structurizr, person)];
    for (language, text) in texts {
        let engine = engine::Engine::load(language).unwrap();
        no_code(&engine);
        // It draws without all that.
        let drawing = match language {
            Language::Structurizr => view(&engine, text, false),
            _ => draw(&engine, text),
        };
        assert!(drawing.svg.contains(">A<"));
    }
}

fn no_code(engine: &engine::Engine) {
    assert_eq!(engine.try_script("String(1 + 1)"), Ok("2".into()));
    let kinds = [
        "function(){}",
        "async function(){}",
        "function*(){}",
        "async function*(){}",
        "()=>1",
        "async()=>1",
        "class{}",
    ];
    let mut bad: Vec<String> = kinds.iter().map(|k| format!("({k}).constructor('return 1')")).collect();
    // Through the prototype, through a method of the language and through an object of the engine.
    bad.extend(kinds.map(|k| format!("Object.getPrototypeOf({k}).constructor('return 1')")));
    bad.extend(["Map", "[].map", "Reflect.get", "Promise"].map(|k| format!("{k}.constructor('return 1')")));
    bad.extend(
        [
            "eval('1')",
            "(0, eval)('1')",
            "globalThis.eval('1')",
            "Function('return 1')",
            "new Function('return 1')",
            "Reflect.construct(Function, ['return 1'])",
            "new (Object.getPrototypeOf(async function(){}).constructor)('return 1')",
            "setTimeout('1', 0)",
            "setTimeout(() => 1, 0)",
            "setInterval('1', 0)",
            "new WebAssembly.Module(new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0]))",
            "new ShadowRealm().evaluate('1')",
            "'use strict'; eval = 1",
            "'use strict'; delete globalThis.Function",
            "Object.defineProperty(globalThis, 'eval', { value: 1 })",
            "Object.defineProperty(Object.getPrototypeOf(function(){}), 'constructor', { value: 1 })",
        ]
        .map(String::from),
    );
    for script in bad {
        let got = engine.try_script(&script);
        assert!(got.is_err(), "{script}: {got:?}");
    }
    // Objects of the engines and what they were made with.
    for script in ["typeof mermaid", "typeof Viz", "typeof __plantumlVizInstance"] {
        let kind = engine.try_script(script).unwrap();
        if kind != "undefined" {
            let maker = format!("Object.getPrototypeOf({}).constructor.constructor('return 1')", &script[7..]);
            assert!(engine.try_script(&maker).is_err(), "{maker}");
        }
    }
    assert_eq!(engine.try_script("typeof WebAssembly + typeof setTimeout"), Ok("undefinedundefined".into()));
    // This one is not an exception: a promise is broken. It is so for good when the call returns.
    engine.try_script("import('data:text/javascript,1').then(() => got = 'loaded', () => got = 'refused')").unwrap();
    assert_eq!(engine.try_script("got"), Ok("refused".into()));
}

/// The text of a document sets nothing that znotes has set, and nothing in it becomes a part of the program.
#[test]
fn a_text_cannot_change_the_engine() {
    let engine = engine::Engine::load(Language::Mermaid).unwrap();
    let plain = draw(&engine, "graph TD; A-->B").svg;
    for start in [
        r#"%%{init: {"securityLevel": "loose", "themeCSS": "* { fill: url(https://e.com) }"}}%%"#,
        r#"%%{init: {"flowchart": {"htmlLabels": true}, "htmlLabels": true}}%%"#,
        r#"%%{init: {"fontFamily": "x</style><script>alert(1)</script>"}}%%"#,
        r#"%%{init: {"limits": {"maxNodes": 1e9}, "output": {"cssVariables": true}}}%%"#,
        r#"%%{init: {"__proto__": {"polluted": 1}, "constructor": {"prototype": {"polluted": 1}}}}%%"#,
        "---\nconfig:\n  securityLevel: loose\n  themeCSS: '* { fill: red }'\n---",
    ] {
        let svg = draw(&engine, &format!("{start}\ngraph TD; A[\"<img src=x onerror=alert(1)>\"]-->B")).svg;
        for bad in ["<style", "<script", "foreignObject", "onerror=\"", "e.com", "var(--"] {
            assert!(!svg.contains(bad), "{start}: {bad}: {svg}");
        }
    }
    assert_eq!(engine.try_script("String({}.polluted)"), Ok("undefined".into()));
    // Whatever was asked before, the next drawing is as the first.
    assert_eq!(draw(&engine, "graph TD; A-->B").svg, plain);
}

#[test]
fn answers() {
    let engine = engine::Engine::load(Language::Mermaid).unwrap();
    let fault = |text: &str| engine.draw(text, false, "", Bounds::NONE).map_err(|f| (f.fault, f.line)).map(|d| d.kind);
    assert_eq!(fault("sequenceDiagram\n  A->>B: x\n  foo bar"), Err((Fault::Text, 3)));
    assert_eq!(fault("nothing known").unwrap_err().0, Fault::Kind);
    assert_eq!(fault(&format!("graph TD\n{}", "A-->B\n".repeat(20_000))).unwrap_err().0, Fault::Limit);
    let warned = draw(&engine, "%%{init: {\"layout\": \"elk\"}}%%\ngraph TD; A-->B");
    assert_eq!(warned.warnings[0].code, "ELK_NOT_INSTALLED");
    let title = "sequenceDiagram\n  accTitle: a <b>b</b>\n  A->>B: x";
    assert_eq!(draw(&engine, title).title, "a <b>b</b>");

    // Several in one block: the first is drawn, and there is a count. An error in the first is an error.
    let two = "graph TD; A-->B\nsequenceDiagram\n  A->>B: x\npie\n  \"a\" : 1";
    assert_eq!((draw(&engine, two).shown, draw(&engine, two).kind), ((1, 3), "flowchart-v2".into()));
    assert_eq!(draw(&engine, "graph TD; A-->B").shown, (1, 1));
    assert_eq!(fault("sequenceDiagram\n  foo bar\ngraph TD; A-->B"), Err((Fault::Text, 2)));
    // A word that starts diagrams does not hide an error in its line or above it.
    for line in
        ["graph", "graph TD", "pie", "pie x", "timeline of events", "mindmap", "graph\n  B->>A: y", "pie\n  B->>A: y"]
    {
        let answer = fault(&format!("sequenceDiagram\n  A->>B: x\n  {line}\n"));
        assert!(matches!(answer, Err((Fault::Text, 3..))), "{line:?}: {answer:?}");
    }
    assert!(fault("sequenceDiagram\n  A->>B: x\n  foo bar\n  graph\n").is_err());
    assert!(fault("graph TD; A-->B\nsequenceDiagram\n  foo bar").is_err());
    assert!(fault(&format!("sequenceDiagram\n  foo bar\n{}", "graph\n".repeat(8_000))).is_err());

    // Colors: of the app, unless the author has their own.
    for (text, light, dark) in [
        ("graph TD; A-->B", Backing::App, Backing::App),
        ("%%{init: {\"theme\": \"forest\"}}%%\ngraph TD; A-->B", Backing::Light, Backing::Light),
        ("%%{init: {\"theme\": \"dark\"}}%%\ngraph TD; A-->B", Backing::Dark, Backing::Dark),
        (
            "---\nconfig:\n  theme: base\n  themeVariables:\n    background: '#111'\n---\ngraph TD; A-->B",
            Backing::Dark,
            Backing::Dark,
        ),
        ("graph TD; A-->B\nstyle A fill:#f00", Backing::Light, Backing::Light),
    ] {
        let both = [false, true].map(|dark| engine.draw(text, dark, "", Bounds::NONE).unwrap());
        assert_eq!([both[0].backing, both[1].backing], [light, dark], "{text}");
        assert_eq!(both[0].svg == both[1].svg, light != Backing::App, "{text}");
    }
}

/// Errors of PlantUML come as pictures of many kinds, and znotes shows none of them.
#[test]
fn mistakes_in_plantuml() {
    let engine = engine::Engine::load(Language::PlantUml).unwrap();
    let uml = |text: &str| format!("@startuml\n{text}\n@enduml");
    let long = "x".repeat(200_000);
    for (text, fault, line, message) in [
        (uml("A -> B\nfoo bar baz"), Fault::Text, 3, "Syntax Error? (Assumed diagram type: sequence)"),
        // The lines are those of the block, with a start or without it.
        ("A -> B\nfoo bar baz".into(), Fault::Text, 2, "Syntax Error? (Assumed diagram type: sequence)"),
        ("\n\n@startuml\nclass A\nclass".into(), Fault::Text, 5, "Syntax Error?"),
        ("A -> B\r\nfoo bar baz".into(), Fault::Text, 2, "Syntax Error?"),
        (uml(""), Fault::Text, 2, "Empty description"),
        (uml("!assert 1==2 : \"no way\""), Fault::Text, 2, "Assertion error : no way"),
        (uml("!$x = %nosuch()"), Fault::Text, 2, "Unknown built-in function %nosuch"),
        (uml("!theme nosuch\nA -> B"), Fault::Text, 2, "Cannot load theme nosuch"),
        (uml("!import a.zip\nA -> B"), Fault::Text, 2, "Cannot import"),
        ("@startjson\n{a\n@endjson".into(), Fault::Text, 0, "Your data does not sound like JSON data"),
        // A title is above the error.
        ("@startjson\ntitle T\n{a\n@endjson".into(), Fault::Text, 0, "Your data does not sound like JSON data"),
        (
            "@startyaml\ntitle A title that is much wider than the words under it, so that they are in the middle\n- a\nb: c\n - d\n@endyaml".into(),
            Fault::Text,
            0,
            "Your data does not sound like YAML data",
        ),
        (uml("!include https://example.com/a.puml"), Fault::Asked, 0, "https://example.com/a.puml"),
        (uml("!includeurl https://example.com/a.puml"), Fault::Asked, 0, "https://example.com/a.puml"),
        (uml("!include_many ../b.puml"), Fault::Asked, 0, "../b.puml"),
        (uml("!includesub c.puml!PART"), Fault::Asked, 0, "c.puml"),
        (uml("!include ../../secret.txt"), Fault::Asked, 0, "../../secret.txt"),
        (uml("!include <tupadr3/common>"), Fault::Asked, 0, "<tupadr3/common>"),
        (uml("!theme x from https://example.com/themes\nA -> B"), Fault::Asked, 0, "https://example.com/themes/puml-theme-x.puml"),
        ("@startdot\ndigraph { a [image=\"/etc/hosts\"] }\n@enddot".into(), Fault::Kind, 0, "Diagram not supported"),
        (
            "@startdot\ndigraph { a [shapefile=\"/etc/hosts\"] }\n@enddot".into(),
            Fault::Kind,
            0,
            "Diagram not supported",
        ),
        ("@startfoo\nx\n@endfoo".into(), Fault::Kind, 0, "Unsupported diagram type"),
        (uml(&format!("A -> B : {long}")), Fault::Limit, 0, "Diagram too large"),
    ] {
        let failure = engine.draw(&text, false, "", Bounds::NONE).map(|d| d.svg).expect_err(&text[..text.len().min(99)]);
        assert_eq!((failure.fault, failure.line), (fault, line), "{failure:?}");
        assert!(failure.message.contains(message), "{failure:?}");
    }
    // They leave nothing behind.
    assert_eq!(draw(&engine, "A -> B").kind, "sequence");
}

/// The words of an error in a right diagram do not make it wrong.
#[test]
fn a_diagram_about_errors_is_not_an_error() {
    let engine = engine::Engine::load(Language::PlantUml).unwrap();
    for words in [
        "An error has occurred",
        "An error has occurred!",
        "Diagram not supported by this release of PlantUML",
        "Your data does not sound like JSON data",
        "PlantUML version 1.2026.10",
        "<color:#33FF02>PlantUML version 1.2026.10",
    ] {
        for text in [
            format!(":{words};"),
            format!("title {words}: how we handle it\nA -> B"),
            format!("header {words}\nA -> B"),
            format!("caption {words}\nclass A"),
            format!("legend\n{words}\nend legend"),
            format!("participant \"{words}\" as A"),
            format!("A -> B : {words}"),
            format!("note \"{words}\" as N"),
            format!("rectangle \"{words}\""),
            format!("class \"{words}\" as A"),
            format!("state \"{words}\" as A"),
            format!("@startmindmap\n* {words}\n@endmindmap"),
            format!("@startmindmap\n*_ {words}\n@endmindmap"),
            format!("@startwbs\n*_ {words}\n@endwbs"),
            format!("@startsalt\n{{\n{words}\n}}\n@endsalt"),
            format!("@startgantt\n[{words}] lasts 2 days\n@endgantt"),
            format!("@startjson\n\"{words}\"\n@endjson"),
            format!("@startjson\ntitle {words}\n{{\"a\": 1}}\n@endjson"),
            format!("@startyaml\ntitle {words}\na: 1\n@endyaml"),
        ] {
            draw(&engine, &text);
        }
    }
}

/// No text is known that breaks this version, so Graphviz is broken instead. The picture of a crash is under the title.
#[test]
fn a_crash_is_not_a_diagram() {
    let engine = engine::Engine::load(Language::PlantUml).unwrap();
    engine.try_script("__plantumlVizInstance.renderString = () => ''").unwrap();
    for text in ["class A\nA --> B", "title T\nclass A\nA --> B", "title An error has occurred\nstate x\nx --> y"] {
        let failure = engine.draw(text, false, "", Bounds::NONE).map(|d| d.svg).expect_err(text);
        assert_eq!((failure.fault, &*failure.message), (Fault::Engine, "An error has occurred!"), "{text}");
    }
}

#[test]
fn answers_of_plantuml() {
    let engine = engine::Engine::load(Language::PlantUml).unwrap();
    let titled = draw(&engine, "@startuml\ntitle a <b>b</b>\nA -> B\n@enduml");
    assert_eq!((&*titled.title, &*titled.kind, titled.shown), ("a b", "sequence", (1, 1)));
    assert!(titled.size.0 > 50.0 && titled.svg.contains(&format!("height=\"{}\"", titled.size.1)));

    // The version is that of the program, not a word of a template.
    assert!(draw(&engine, "@startuml\nversion\n@enduml").svg.contains(PLANTUML.trim()));

    // Colors: of the app, unless the author has their own.
    for (text, light, dark) in [
        ("A -> B : hello", Backing::App, Backing::App),
        ("class A {\n#name: String\n}\nA --> B", Backing::App, Backing::App),
        ("!theme cyborg\nA -> B : hello", Backing::Dark, Backing::Dark),
        ("!theme blueprint\nA -> B : hello", Backing::Dark, Backing::Dark),
        ("!theme materia\nA -> B : hello", Backing::Light, Backing::Light),
        ("skinparam backgroundColor #222222\nA -> B", Backing::Dark, Backing::Dark),
        ("skinparam class {\nBackgroundColor red\n}\nclass A", Backing::Light, Backing::Light),
        ("<style>\nroot { FontColor red }\n</style>\nclass A", Backing::Light, Backing::Light),
        ("A -[#red]> B", Backing::Light, Backing::Light),
        ("class A #pink", Backing::Light, Backing::Light),
    ] {
        let both = [false, true].map(|dark| engine.draw(text, dark, "", Bounds::NONE).unwrap());
        assert_eq!([both[0].backing, both[1].backing], [light, dark], "{text}");
        assert_eq!(both[0].svg == both[1].svg, light != Backing::App, "{text}");
        assert!(light != Backing::App || !both[1].svg.contains("background-color"), "{text}");
    }

    // This version takes the words and draws no shadow. When it does, svg_clean.rs has to learn its filters.
    let shadow = draw(&engine, "skinparam shadowing true\nclass A\nA --> B").svg;
    assert!(!shadow.contains("filter"), "{shadow}");
}

/// Several in one block are one picture. Each is drawn as if it were alone.
#[test]
fn all_diagrams_of_a_block() {
    let engine = engine::Engine::load(Language::PlantUml).unwrap();
    let (one, two) = ("@startuml\ntitle T\nclass A\nA --> B\n@enduml", "@startuml\nA -> B : hello\n@enduml");
    let alone = [one, two].map(|t| draw(&engine, t));
    let both = draw(&engine, &format!("{one}\nbetween\n{two}\n"));
    assert_eq!((both.shown, &*both.kind, &*both.title), ((2, 2), "classDiagram", "T"));
    assert_eq!(both.size.0, alone[0].size.0.max(alone[1].size.0));
    assert_eq!(both.size.1, alone[0].size.1 + 16.0 + alone[1].size.1);
    let count = |svg: &str| roxmltree::Document::parse(svg).unwrap().descendants().filter(|n| n.is_element()).count();
    assert_eq!(count(&both.svg), 1 + alone.iter().map(|d| count(&d.svg)).sum::<usize>());
    let words = |svg: &str| {
        let document = roxmltree::Document::parse(svg).unwrap();
        document.descendants().filter(|n| n.is_text()).filter_map(|n| n.text()).collect::<Vec<_>>().join(" ")
    };
    assert_eq!(words(&both.svg), format!("{} {}", words(&alone[0].svg), words(&alone[1].svg)));

    // An error in any is an error, with its line in the block.
    let failure =
        engine.draw(&format!("{one}\n\n@startuml\nA -> B\nfoo bar\n@enduml"), false, "", Bounds::NONE).unwrap_err();
    assert_eq!((failure.fault, failure.line), (Fault::Text, 9));
    let asked =
        engine.draw(&format!("{one}\n@startuml\n!include b.puml\n@enduml"), false, "", Bounds::NONE).unwrap_err();
    assert_eq!((asked.fault, &*asked.message), (Fault::Asked, "b.puml"));
    // The paths are those of all, also after one that is wrong without its file.
    let text = "@startuml\n!include a.puml\nfoo bar\n@enduml\n@startuml\n!$x = \"b\"\n!include $x.puml\n@enduml";
    let paths = |until| engine.collect(text, until).map(|p| (p.all, p.most)).unwrap();
    assert_eq!(paths(f64::MAX), (vec!["a.puml".into(), "b.puml".into()], ALL));
    // Without time only the first one is looked at, and it says so.
    assert_eq!(paths(0.0), (vec!["a.puml".into()], 1));
    // Values stay in their own diagram.
    let text = "@startuml\n!$x = \"known\"\nA -> B : $x\n@enduml\n@startuml\nA -> B : $x\n@enduml";
    assert_eq!(draw(&engine, text).svg.matches("known").count(), 1);

    // No more of them than there are paths for, and no more than there is time for.
    let three = format!("{one}\n{two}\n{two}");
    let shown = |until, most| engine.draw(&three, false, "", Bounds { until, most }).unwrap().shown;
    assert_eq!((shown(f64::MAX, 2), shown(0.0, ALL), shown(f64::MAX, ALL)), ((2, 3), (1, 3), (3, 3)));

    // Too many: the first ones, and a count.
    let many = draw(&engine, &format!("{two}\n").repeat(30));
    assert!(many.shown == (20, 30), "{:?}", many.shown);
}

/// The colors of one diagram do not come from another, and all stand on one sheet.
#[test]
fn colors_of_several_diagrams() {
    let engine = engine::Engine::load(Language::PlantUml).unwrap();
    let uml = |text: &str| format!("@startuml\n{text}\n@enduml\n");
    let (plain, light, dark) = (uml("A -> B : x"), uml("A -[#red]> B"), uml("!theme cyborg\nA -> B : x"));
    let clear = uml("skinparam backgroundColor transparent\nskinparam defaultFontColor white\nskinparam sequenceArrowColor white\nA -> B : x");
    for (text, backing) in [
        (plain.repeat(2), Backing::App),
        (format!("{plain}{light}"), Backing::Light),
        (dark.repeat(2), Backing::Dark),
        (format!("{plain}{dark}"), Backing::Light),
    ] {
        let both = [false, true].map(|dark| engine.draw(&text, dark, "", Bounds::NONE).unwrap());
        assert_eq!(both[0].backing, backing, "{text}");
        assert_eq!(both[0].svg == both[1].svg, backing != Backing::App, "{text}");
    }
    // Known only after the first is drawn: C4 has colors of its own.
    let c4 = uml("!$c = \"C4\"\n!include <$c/C4_Context>\nPerson(a, \"A\")");
    assert_eq!(engine.draw(&format!("{plain}{c4}"), true, "", Bounds::NONE).unwrap().backing, Backing::Light);
    assert!(!draw(&engine, &format!("{light}{light}")).svg.contains("#1e1e1e"));
    if draw(&engine, &clear).backing == Backing::Dark {
        assert!(draw(&engine, &format!("{light}{clear}")).svg.contains("#1e1e1e"));
    } else {
        panic!("the case is about light letters on nothing");
    }

    // Names of one are not those of another: svg_clean.rs leaves only the first of two that are the same.
    let names = |text: &str| {
        let clean = svg_clean::clean(&draw(&engine, text).svg, (100.0, 100.0)).unwrap();
        clean.matches(" id=\"").count()
    };
    assert!(names(&plain) > 0 && names(&plain.repeat(2)) == 2 * names(&plain));
}

/// What one block looks like does not depend on others: `A -> B` is right in several kinds, and the engine would take that
/// of the last diagram.
#[test]
fn a_diagram_does_not_depend_on_the_last_one() {
    let engine = engine::Engine::load(Language::PlantUml).unwrap();
    let text = format!("A -> B : hello\nnote right: x\n{}", "' a comment\n".repeat(20));
    let before = draw(&engine, &text);
    draw(&engine, &format!("actor A\nusecase C\nA -> C\n{}", "' a comment\n".repeat(20)));
    let after = draw(&engine, &text);
    assert_eq!((before.kind.as_str(), before.svg), ("sequence", after.svg));
}

/// The functions of PlantUML that look at files, the environment and the network find nothing, and a link or a sprite
/// brings no code. The sandbox is behind all this, and svg_clean.rs is after it.
#[test]
fn a_text_of_plantuml_reaches_nothing() {
    std::env::set_var("ZNOTES_SECRET", "hunter2");
    let engine = engine::Engine::load(Language::PlantUml).unwrap();
    let plain = draw(&engine, "A -> B").svg;
    for line in [
        "!$x = %getenv(\"ZNOTES_SECRET\")\nA -> B : [$x]",
        "!$x = %file_exists(\"/etc/hosts\")\nA -> B : [$x]",
        "!$x = %dirpath()\nA -> B : [$x]",
        "!$x = %filename()\nA -> B : [$x]",
        "!$x = %load_json(\"/etc/hosts\")\nA -> B : [$x]",
        "!$x = %load_json(\"https://example.com/a.json\")\nA -> B : [$x]",
        "A -> B : <img:/etc/hosts>",
        "A -> B : <img:https://example.com/a.png>",
        "A -> B : [[javascript:alert(1) go]]",
        "!pragma svginteractive true\nA -> B",
        "sprite x <svg viewBox=\"0 0 9 9\"><script>alert(1)</script><image href=\"https://example.com/a.png\"/></svg>\nA -> B : <$x>",
        "A -> B : \"><script>alert(1)</script>",
    ] {
        let text = match engine.draw(line, false, "", Bounds::NONE) {
            Ok(drawing) => svg_clean::clean(&drawing.svg, drawing.size).unwrap_or_else(|| panic!("{line}")),
            Err(failure) => {
                assert!([Fault::Text, Fault::Missing, Fault::Asked].contains(&failure.fault), "{line}: {failure:?}");
                continue;
            }
        };
        let document = roxmltree::Document::parse(&text).unwrap();
        for n in document.descendants().filter(|n| n.is_element()) {
            assert!(!["script", "a", "style"].contains(&n.tag_name().name()), "{line}: {text}");
            assert!(!n.attributes().any(|a| a.name().starts_with("on") || a.name() == "href"), "{line}: {text}");
        }
        for bad in ["hunter2", "localhost", "[1]", "[true]", "/tests", "/Users"] {
            assert!(!text.contains(bad), "{line}: {bad}: {text}");
        }
    }
    assert_eq!(draw(&engine, "A -> B").svg, plain);
}

/// Widths and heights as WebKit gives them for its canvas: the page draws the text with the same fonts.
#[test]
fn text_is_measured_as_on_the_page() {
    let mut fonts = fonts::Fonts::default();
    let mut width = |text: &str, family: &str, weight, style| fonts.width(text, family, 14.0, weight, style);
    for (got, want) in [
        (width("Hello Привет", "Arimo, Arial", 400.0, 0), 82.4755859375),
        (width("Hello Привет", "Arial", 700.0, 0), 88.2177734375),
        (width("Hello Привет", "Arial", 400.0, 2), 87.80078125),
        (width("Hello Привет", "\"No Such Font\", sans-serif", 400.0, 0), 84.314),
        (width("", "Arial", 400.0, 0), 0.0),
    ] {
        assert!((got - want).abs() < 0.01, "{got} {want}");
    }
    let mut lines = |family: &str, size| fonts.metrics(family, size, 400.0);
    for (got, want) in [
        (lines("Arial", 14.0), (13.0, 3.0)),
        (lines("Helvetica", 14.0), (13.0, 3.0)),
        (lines("Courier New", 14.0), (12.0, 4.0)),
        (lines("Menlo", 14.0), (13.0, 3.0)),
        (lines("Verdana", 14.0), (14.0, 3.0)),
        (lines("Arial", 16.0), (14.0, 3.0)),
        (lines("Arial", 17.5), (16.0, 4.0)),
    ] {
        assert_eq!(got, want);
    }
}

extern "C" {
    static bootstrap_port: u32;
    fn bootstrap_look_up(port: u32, name: *const c_char, to: *mut u32) -> c_int;
    fn kill(pid: c_int, signal: c_int) -> c_int;
    fn getppid() -> c_int;
}

/// The clipboard, opening of addresses and programs, AppleEvents, settings, passwords and certificates, the screen.
const SERVICES: [&str; 10] = [
    "com.apple.pasteboard.1",
    "com.apple.coreservices.launchservicesd",
    "com.apple.lsd.open",
    "com.apple.coreservices.appleevents",
    "com.apple.cfprefsd.daemon",
    "com.apple.cfprefsd.agent",
    "com.apple.SecurityServer",
    "com.apple.trustd.agent",
    "com.apple.windowserver.active",
    "com.apple.dnssd.service",
];

fn service(name: &str) -> bool {
    let (name, mut port) = (CString::new(name).unwrap(), 0);
    // SAFETY: a name that ends with a zero and a place for a number.
    unsafe { bootstrap_look_up(bootstrap_port, name.as_ptr(), &raw mut port) == 0 }
}

#[test]
fn nothing_is_allowed_inside() {
    if !alone("nothing_is_allowed_inside") {
        return;
    }
    let home = std::env::var("HOME").unwrap();
    let own = std::env::current_exe().unwrap().into_os_string().into_string().unwrap();
    assert!([&home, &own].iter().all(|p| std::fs::File::open(p).is_ok()));
    let before = SERVICES.iter().filter(|s| service(s)).count();
    assert!(before >= 5, "the names are right: {before}");
    let programs = ["/usr/bin/true", "/usr/bin/open", "/bin/sh"];
    // With the files that are open already: a new one would be refused before the program is.
    let run = |program: &str| Command::new(program).status();
    for program in programs {
        assert!(run(program).is_ok(), "{program}");
    }
    jail::enter(PROFILE).unwrap();

    // Everything that is wrong is told at once: versions of macOS differ.
    let mut wrong = Vec::new();
    let mut refused = |what: &str, error: Option<Error>| {
        let code = error.map(|e| e.raw_os_error());
        if code != Some(Some(1)) {
            wrong.push(format!("{what}: {code:?}"));
        }
    };
    // All of them exist: about others macOS may say so before it asks the sandbox.
    for path in ["/etc/hosts", "/etc/passwd", "/usr/lib/dyld", &home, &own] {
        refused(path, std::fs::File::open(path).err());
    }
    refused("a list of files", std::fs::read_dir(&home).err());
    for path in ["/tmp/znotes-test", &format!("{home}/znotes-test"), "/Library/Fonts/znotes-test"] {
        refused(path, std::fs::File::create(path).err());
    }
    for address in ["127.0.0.1:80", "1.1.1.1:443", "[::1]:80"] {
        refused(address, std::net::TcpStream::connect(address).err());
    }
    refused("a server", std::net::TcpListener::bind("127.0.0.1:0").err());
    // SAFETY: signal 0 only asks.
    refused("a signal", unsafe { (kill(getppid(), 0) != 0).then(Error::last_os_error) });
    // The code differs between versions of macOS. That they have just been started says enough.
    wrong.extend(programs.iter().filter_map(|p| run(p).ok().map(|status| format!("{p}: {status}"))));
    wrong.extend(SERVICES.iter().filter(|s| service(s)).map(|s| s.to_string()));
    assert!(wrong.is_empty(), "{wrong:#?}");
    // Fonts are still there, and the engine draws.
    assert!(std::fs::read_dir("/System/Library/Fonts").is_ok_and(|d| d.count() > 0));
    assert!(fonts::Fonts::default().width("abc", "Arial", 14.0, 400.0, 0) > 10.0);
}

/// If macOS stops to understand the profile, or takes it and does nothing, nothing is drawn.
#[test]
fn a_sandbox_that_does_not_work_is_noticed() {
    if alone("a_sandbox_that_does_not_work_is_noticed") {
        assert!(jail::enter("(version 1)\n(allow default)\n").is_err_and(|e| e.contains("reading")));
    }
}

#[test]
fn a_sandbox_that_lets_something_through() {
    if !alone("a_sandbox_that_lets_something_through") {
        return;
    }
    assert!(jail::enter("not a profile").is_err());
    let network =
        "(version 1)\n(deny default)\n(allow network*)\n(allow file-read* (subpath \"/System/Library/Fonts\"))";
    assert!(jail::enter(network).is_err_and(|e| e.contains("network")));
}

#[test]
fn pixels() {
    let render = render::Render::new();
    let svg = |inside: &str| {
        format!(
            "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"10\" viewBox=\"0 0 10 10\">{inside}</svg>"
        )
    };
    let raster = |inside: &str, area| {
        render.raster(&Part { svg: svg(inside), scale: 2.0, area, background: [255, 255, 255, 255] }).unwrap()
    };
    let all = [0.0, 0.0, 10.0, 10.0];
    let half = raster("<rect width=\"5\" height=\"10\" fill=\"#ff0000\"/>", all);
    assert_eq!((half.width, half.height, half.size, half.pixels.len()), (20, 20, (10.0, 10.0), 1600));
    assert_eq!((&half.pixels[..4], &half.pixels[76..80]), (&[255, 0, 0, 255][..], &[255; 4][..]));
    let part = raster("<rect width=\"5\" height=\"10\" fill=\"#ff0000\"/>", [4.0, 0.0, 2.0, 1.0]);
    assert_eq!((part.width, part.height), (4, 2));
    assert_eq!((&part.pixels[4..8], &part.pixels[8..12]), (&[255, 0, 0, 255][..], &[255; 4][..]));
    let dark = |r: &raster::Raster| r.pixels.chunks(4).filter(|p| p[0] < 128).count();
    assert!(dark(&raster("<text y=\"9\" font-size=\"10\" font-family=\"Arial\">Ы</text>", all)) > 20);
    // Neither files nor SVG inside of an image.
    for href in ["/System/Library/Desktop%20Pictures/a.png", "data:image/svg+xml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciPjxyZWN0IHdpZHRoPSI5IiBoZWlnaHQ9IjkiLz48L3N2Zz4="] {
        assert_eq!(dark(&raster(&format!("<image width=\"10\" height=\"10\" href=\"{href}\"/>"), all)), 0, "{href}");
    }
    let wrong = Part { svg: "<svg".into(), scale: 1.0, area: all, background: [0; 4] };
    assert!(render.raster(&wrong).is_err());
}

// ---- Structurizr -----------------------------------------------------------------------------------------------

fn view(engine: &engine::Engine, text: &str, dark: bool) -> Drawing {
    engine
        .draw_view(text, &structurizr::Files::default(), dark, "", structurizr::Which::default(), |_| ())
        .unwrap_or_else(|e| panic!("{e:?}: {text}"))
}

fn structurizr() -> engine::Engine {
    engine::Engine::load(Language::Structurizr).unwrap()
}

/// Everything that may stand in a text for Graphviz, line by line: numbers of elements, sizes and the direction.
#[track_caller]
fn check_dot(dot: &str) {
    let number = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
    let size = |s: &str| s.split_once('.').is_some_and(|(a, b)| number(a) && number(b));
    let table = |s: &str| {
        let rest = s.strip_prefix("<<TABLE BORDER=\"0\" FIXEDSIZE=\"TRUE\" WIDTH=\"");
        let rest = rest.and_then(|r| r.strip_suffix("\"><TR><TD></TD></TR></TABLE>>"));
        rest.and_then(|r| r.split_once("\" HEIGHT=\"")).is_some_and(|(w, h)| number(w) && number(h))
    };
    let mut lines = dot.lines();
    let first = lines.next().unwrap();
    let after =
        "nodesep=0.7;ranksep=0.8;splines=polyline;node[shape=box,fixedsize=true,label=\"\"];edge[arrowsize=0.8];";
    assert!(
        ["TB", "BT", "LR", "RL"].iter().any(|d| first == format!("digraph{{compound=true;rankdir={d};{after}")),
        "{first}"
    );
    for line in lines {
        let node = || {
            // `a`: what a line from a frame to itself goes around.
            let (name, size_of) = line.strip_prefix(['n', 'a'])?.strip_suffix("];")?.split_once("[width=")?;
            let (w, h) = size_of.split_once(",height=")?;
            Some(number(name) && size(w) && size(h))
        };
        let edge = || {
            let (ends, rest) = line.strip_suffix("];")?.split_once("[id=\"")?;
            let (from, to) = ends.split_once("->")?;
            let (id, rest) = rest.split_once('"')?;
            let rest = rest.strip_suffix(",dir=back").unwrap_or(rest);
            let (rest, head) = rest.split_once(",lhead=cluster_").unwrap_or((rest, "0"));
            let (label, tail) = rest.split_once(",ltail=cluster_").unwrap_or((rest, "0"));
            let label = label.is_empty() || label.strip_prefix(",label=").is_some_and(table);
            let end = |s: &str| s.strip_prefix(['n', 'a']).is_some_and(number);
            Some(end(from) && end(to) && number(id) && label && number(head) && number(tail))
        };
        let frame = || {
            let rest = line.strip_prefix("subgraph cluster_")?.strip_suffix(";")?;
            let (name, label) = rest.split_once("{margin=18;labelloc=b;labeljust=l;label=")?;
            Some(number(name) && table(label))
        };
        let good = line == "}" || [node(), edge(), frame()].contains(&Some(true));
        assert!(good, "{line}");
    }
}

/// Texts that would mean something to Graphviz, to SVG or to HTML.
const HOSTILE: [&str; 8] = [
    "\\\"",
    "</text><script>alert(1)</script>",
    "]; x [",
    "one\\ntwo",
    "\\\"];}digraph{a->b[label=<<b>x</b>>]",
    "&lt;&#60;<!--]]>",
    "\u{1}\u{202e}\u{ffff}\u{0}",
    "x' onload='alert(1)",
];

#[test]
fn texts_of_a_view_are_only_drawn() {
    let engine = structurizr();
    let text = |t: &str| {
        format!(
            "workspace {{\nmodel {{\nproperties {{\nstructurizr.groupSeparator ~\n}}\ngroup \"{t}\" {{\na = person \"{t}\" \"{t}\" \"{t}\"\n\
             b = softwareSystem \"B{t}\" {{\nc = container \"{t}\" \"{t}\" \"{t}\" \"{t}\"\n}}\n}}\na -> c \"{t}\" \"{t}\" \"{t}\"\n}}\n\
             views {{\ncontainer b {{\ninclude *\ntitle \"{t}\"\ndescription \"{t}\"\n}}\n\
             styles {{\nelement \"{t}\" {{\nbackground \"{t}\"\nstroke \"{t}\"\ncolor \"{t}\"\n}}\nrelationship \"{t}\" {{\ncolor \"{t}\"\n}}\n}}\n}}\n}}"
        )
    };
    let shapes = |d: &Drawing| ["<rect", "<path", "<circle", "<g ", "<svg"].map(|s| d.svg.matches(s).count());
    let plain = view(&engine, &text("Plain"), false);
    check_dot(&engine.dot());
    for hostile in HOSTILE {
        let drawn = view(&engine, &text(hostile), false);
        check_dot(&engine.dot());
        assert_eq!(shapes(&drawn), shapes(&plain), "{hostile}");
        let warned: Vec<_> = drawn.warnings.iter().map(|w| &*w.code).collect();
        assert_eq!(warned, ["NoColor"], "{hostile}");
        let document = roxmltree::Document::parse(&drawn.svg).unwrap();
        for node in document.descendants().filter(roxmltree::Node::is_element) {
            assert!(["svg", "g", "rect", "path", "circle", "text"].contains(&node.tag_name().name()), "{hostile}");
            assert!(node.attributes().all(|a| !a.name().starts_with("on")), "{hostile}");
        }
        let words: String = document.descendants().filter(|n| n.is_text()).filter_map(|n| n.text()).collect();
        // Lines are broken where there is a space.
        let seen = |s: &str| s.chars().filter(|c| !c.is_whitespace()).collect::<String>();
        let wanted = hostile.replace("\\n", "").replace("\\\"", "\"").replace(['\u{0}', '\u{1}', '\u{ffff}'], "");
        assert!(seen(&words).matches(&seen(&wanted)).count() >= 8, "{hostile}: {words}");
        // It is clean already: nothing is taken away.
        let clean = svg_clean::clean_and(&drawn.svg, drawn.size, |_| ()).unwrap().0;
        assert_eq!(clean.matches("<text").count(), drawn.svg.matches("<text").count());
    }
}

#[test]
fn a_line_beside_a_very_high_element_is_drawn() {
    let engine = structurizr();
    // A narrow element with a long name in a large font is a column of letters, and Graphviz loses a line of it.
    let text = format!(
        "workspace {{\nmodel {{\np = person P\nx = softwareSystem X\ns = softwareSystem S {{\n\
         a = container \"{}\" \"\" \"\" Big\nb = container \"{}\"\n}}\np -> x\na -> x\na -> p uses\nx -> b uses\n}}\n\
         views {{\ncontainer s {{\ninclude *\n}}\nstyles {{\nelement Big {{\nfontSize 72\nwidth 50\n}}\n}}\n}}\n}}",
        "x".repeat(300),
        "x".repeat(12),
    );
    let drawn = view(&engine, &text, false);
    // A line and its head, for each of the four.
    assert_eq!(drawn.svg.matches("<path").count(), 8);
    assert_eq!(drawn.svg.matches(">uses<").count(), 2);
}

#[test]
fn a_line_drawn_straight_ends_at_its_elements() {
    let engine = structurizr();
    // The layout with straight lines of this one stands 139 points aside of the first one.
    let text = include_str!("../../../tests/structurizr/shifted-layout.dsl");
    let drawn = view(&engine, text, false);
    let document = roxmltree::Document::parse(&drawn.svg).unwrap();
    // By the line of the text that a part of the picture is made of.
    let parts = |line: usize| {
        let line = line.to_string();
        document.descendants().filter(move |n| n.attribute("data-line") == Some(&*line))
    };
    let lines: Vec<&str> = text.lines().collect();
    let declared = |name: &str| {
        let start = format!("{name} = ");
        1 + lines.iter().position(|l| l.starts_with(&start)).unwrap()
    };
    let mut relations = 0;
    for (number, relation) in (1..).zip(&lines) {
        let Some((from, to)) = relation.split_once(" -> ") else { continue };
        let paths: Vec<_> = parts(number)
            .flat_map(|g| g.children().filter(|n| n.tag_name().name() == "path"))
            .map(|p| p.attribute("d").unwrap())
            .collect();
        // The line starts at the one, and the tip of its head is at the other.
        let [line, head] = paths[..] else { panic!("{relation}: {paths:?}") };
        for (d, name) in [(line, from), (head, to.split_once(' ').unwrap().0)] {
            let mut point = d[1..].split([' ', 'C', 'L']).map(|n| n.parse::<f64>().unwrap());
            let (x, y) = (point.next().unwrap(), point.next().unwrap());
            let all: Vec<_> = parts(declared(name))
                .flat_map(|g| g.children().flat_map(|n| Outline::all_of(&n)))
                .flat_map(|o| {
                    let [l, t, r, b] = o.bounds();
                    [(l, t), (r, b)]
                })
                .collect();
            let [left, top, right, bottom] = bounds(&all);
            let near = x >= left - 6.0 && x <= right + 6.0 && y >= top - 6.0 && y <= bottom + 6.0;
            assert!(near, "{relation}: ({x}, {y}) is not at {name}: {left} {top} {right} {bottom}");
        }
        relations += 1;
    }
    assert_eq!(relations, 10);
}

#[test]
fn colors_and_shapes_of_a_view() {
    let engine = structurizr();
    let text = "workspace {\nmodel {\na = person A\nb = softwareSystem B \"\" Store\nc = softwareSystem C \"\" Queue\na -> b\nb -> c \"\" \"\" Solid\n}\n\
                views {\nsystemLandscape {\ninclude *\n}\nstyles {\nelement Store {\nshape cylinder\nbackground #112233\n}\nelement Queue {\nshape pipe\ncolor Red\nstroke #00ff00\n}\n\
                relationship Relationship {\ncolor #abcdef\n}\nrelationship Solid {\ndashed false\n}\n}\n}\n}";
    let drawn = view(&engine, text, false);
    for part in [
        "<circle",
        "fill=\"#112233\"",
        "stroke=\"#0b1723\"",
        "fill=\"#ff0000\"",
        "stroke=\"#00ff00\"",
        "stroke=\"#abcdef\"",
    ] {
        assert!(drawn.svg.contains(part), "{part}");
    }
    assert_eq!(drawn.svg.matches("stroke-dasharray").count(), 1);
    assert_eq!((drawn.backing, &*drawn.kind), (Backing::App, "systemLandscape"));
    // What the author has not said follows the theme.
    let dark = view(&engine, text, true);
    assert!(dark.svg != drawn.svg && dark.svg.contains("#112233") && dark.size == drawn.size);
}

/// An outline, or a part of the decoration of a shape.
enum Outline {
    Polygon(Vec<(f64, f64)>),
    Ellipse((f64, f64), (f64, f64)),
}

fn rect(x: f64, y: f64, w: f64, h: f64) -> Outline {
    Outline::Polygon(vec![(x, y), (x + w, y), (x + w, y + h), (x, y + h)])
}

/// Where a path goes after its `M`, and not how it bends on the way. Small letters are only in the sign of a terminal.
fn stroke(d: &str) -> Outline {
    let numbers = |s: &str| -> Vec<f64> {
        s.split(|c: char| !(c.is_ascii_digit() || c == '.' || c == '-')).filter_map(|n| n.parse().ok()).collect()
    };
    let is_command = |c: char| "LHVAZlh".contains(c);
    let start = numbers(&d[..d.find(is_command).unwrap_or(d.len())]);
    let mut at = (start[0], start[1]);
    let mut points = vec![at];
    for (i, command) in d.match_indices(is_command) {
        let rest = &d[i + 1..];
        let all = numbers(&rest[..rest.find(is_command).unwrap_or(rest.len())]);
        match command {
            "L" => at = (all[0], all[1]),
            "H" => at.0 = all[0],
            "V" => at.1 = all[0],
            "A" => at = (all[5], all[6]),
            "l" => at = (at.0 + all[0], at.1 + all[1]),
            "h" => at.0 += all[0],
            _ => continue,
        }
        points.push(at);
    }
    // A rim of a cylinder that is not closed bends 8 points away.
    if d.contains('A') && !d.ends_with('Z') {
        let [left, top, right, bottom] = bounds(&points);
        return rect(left - 8.0, top - 8.0, right - left + 16.0, bottom - top + 16.0);
    }
    Outline::Polygon(points)
}

impl Outline {
    /// What an element of the picture draws: a path may have several strokes that are apart.
    fn all_of(node: &roxmltree::Node) -> Vec<Outline> {
        let number = |a: &str| node.attribute(a).map(|v| v.parse::<f64>().unwrap());
        let one = match node.tag_name().name() {
            "rect" => {
                number("x").map(|x| rect(x, number("y").unwrap(), number("width").unwrap(), number("height").unwrap()))
            }
            "ellipse" => Some(Outline::Ellipse(
                (number("cx").unwrap(), number("cy").unwrap()),
                (number("rx").unwrap(), number("ry").unwrap()),
            )),
            "circle" => Some(Outline::Ellipse(
                (number("cx").unwrap(), number("cy").unwrap()),
                (number("r").unwrap(), number("r").unwrap()),
            )),
            "path" => return node.attribute("d").unwrap().split('M').filter(|d| !d.is_empty()).map(stroke).collect(),
            _ => None,
        };
        one.into_iter().collect()
    }

    fn bounds(&self) -> [f64; 4] {
        match self {
            Outline::Polygon(points) => bounds(points),
            Outline::Ellipse((x, y), (rx, ry)) => [x - rx, y - ry, x + rx, y + ry],
        }
    }

    fn contains(&self, (x, y): (f64, f64)) -> bool {
        match self {
            Outline::Ellipse((cx, cy), (rx, ry)) => ((x - cx) / rx).powi(2) + ((y - cy) / ry).powi(2) <= 1.001,
            // Outlines are convex: the point is on one side of all edges.
            Outline::Polygon(points) => {
                let edges = points.iter().zip(points.iter().cycle().skip(1));
                let side = |(a, b): (&(f64, f64), &(f64, f64))| {
                    let length = (b.0 - a.0).hypot(b.1 - a.1);
                    ((b.0 - a.0) * (y - a.1) - (b.1 - a.1) * (x - a.0)) / length.max(1.0)
                };
                let sides: Vec<f64> = edges.map(side).collect();
                sides.iter().all(|s| *s >= -0.5) || sides.iter().all(|s| *s <= 0.5)
            }
        }
    }
}

/// Left, top, right, bottom.
fn bounds(points: &[(f64, f64)]) -> [f64; 4] {
    points.iter().fold([f64::MAX, f64::MAX, f64::MIN, f64::MIN], |b, p| {
        [b[0].min(p.0), b[1].min(p.1), b[2].max(p.0), b[3].max(p.1)]
    })
}

/// Left, top, right, bottom of a line of text in the middle of its `x`: its letters, without what is left around them.
fn line_box(fonts: &mut fonts::Fonts, text: &roxmltree::Node) -> [f64; 4] {
    let number = |a: &str| text.attribute(a).unwrap().parse::<f64>().unwrap();
    let (x, y, size) = (number("x"), number("y"), number("font-size"));
    let weight = if text.attribute("font-weight").is_some() { 700.0 } else { 400.0 };
    let width = fonts.width(text.text().unwrap_or_default(), "Helvetica, sans-serif", size, weight, 0);
    let left = if text.attribute("text-anchor") == Some("start") { x } else { x - width / 2.0 };
    [left, y - size * 0.7, left + width, y + size * 0.2]
}

/// Every line of an element is inside of the largest part of its shape, and no other part is under it.
/// How many elements there are.
#[track_caller]
fn texts_inside_of_their_shapes(document: &roxmltree::Document) -> usize {
    let mut fonts = fonts::Fonts::default();
    let mut elements = 0;
    for group in document.descendants().filter(|n| n.tag_name().name() == "g") {
        // Words of a line stand on a box of their own.
        if group.children().any(|n| n.attribute("fill-opacity").is_some()) {
            continue;
        }
        let texts: Vec<_> = group.children().filter(|n| n.tag_name().name() == "text").collect();
        let mut parts: Vec<Outline> = group.children().flat_map(|n| Outline::all_of(&n)).collect();
        if texts.is_empty() || parts.is_empty() {
            continue;
        }
        let area = |p: &Outline| (p.bounds()[2] - p.bounds()[0]) * (p.bounds()[3] - p.bounds()[1]);
        parts.sort_by(|a, b| area(b).total_cmp(&area(a)));
        for text in texts {
            let [left, top, right, bottom] = line_box(&mut fonts, &text);
            let said = text.text().unwrap_or_default();
            let corners = [(left, top), (right, top), (right, bottom), (left, bottom)];
            assert!(corners.iter().all(|c| parts[0].contains(*c)), "out of its shape: {said}");
            for part in &parts[1..] {
                let [l, t, r, b] = part.bounds();
                assert!(r <= left || l >= right || b <= top || t >= bottom, "over a part of its shape: {said}");
            }
        }
        elements += 1;
    }
    elements
}

/// The author puts the words of a line where Graphviz has kept no room for them.
#[test]
fn words_of_a_line_stay_in_the_picture() {
    let engine = structurizr();
    let mut fonts = fonts::Fonts::default();
    let narrow = "element Element {\nwidth 100\nmetadata false\n}\n";
    for (elements, relation) in [
        ("", "position 70\nwidth 400"),
        ("", "position 0\nfontSize 72"),
        ("", "position 100\nfontSize 72"),
        (narrow, "position 50"),
    ] {
        for direction in ["tb", "lr"] {
            let text = format!(
                "workspace {{\nmodel {{\na = softwareSystem A\nb = softwareSystem B\na -> b \"Sends all of the orders of the day to the warehouse\"\n}}\n\
                 views {{\nsystemLandscape {{\ninclude *\nautoLayout {direction}\n}}\nstyles {{\n{elements}relationship Relationship {{\n{relation}\n}}\n}}\n}}\n}}"
            );
            let drawn = view(&engine, &text, false);
            let document = roxmltree::Document::parse(&drawn.svg).unwrap();
            let of_picture: Vec<f64> =
                document.root_element().attribute("viewBox").unwrap().split(' ').map(|n| n.parse().unwrap()).collect();
            let [x, y, w, h] = of_picture[..] else { panic!("{of_picture:?}") };
            assert_eq!((w, h), ((drawn.size.0 * 10.0).round() / 10.0, (drawn.size.1 * 10.0).round() / 10.0));
            let inside = |[l, t, r, b]: [f64; 4]| l >= x && t >= y && r <= x + w && b <= y + h;
            for node in document.descendants() {
                if node.attribute("fill-opacity").is_some() {
                    assert!(inside(Outline::all_of(&node)[0].bounds()), "{direction} {relation}: {}", drawn.svg);
                } else if node.tag_name().name() == "text" {
                    assert!(inside(line_box(&mut fonts, &node)), "{direction} {relation}: {}", drawn.svg);
                }
            }
        }
    }
}

#[test]
fn all_shapes_and_their_texts() {
    let engine = structurizr();
    let shapes = [
        "Box",
        "RoundedBox",
        "Circle",
        "Ellipse",
        "Hexagon",
        "Diamond",
        "Cylinder",
        "Bucket",
        "Pipe",
        "Person",
        "Robot",
        "Folder",
        "WebBrowser",
        "Window",
        "Terminal",
        "Shell",
        "MobileDevicePortrait",
        "MobileDeviceLandscape",
        "Component",
    ];
    // The smallest size and the largest font, with a word that has nowhere to break.
    for asked in ["", "width 50\nheight 50\nfontSize 72\n", "width 2000\nheight 2000\n"] {
        let elements: String = shapes
            .iter()
            .map(|s| format!("{s} = softwareSystem \"{s} {}\" \"text {s}\" {s}\n", "w".repeat(40)))
            .collect();
        let relations: String = shapes.windows(2).map(|w| format!("{} -> {} \"uses\"\n", w[0], w[1])).collect();
        let styles: String = shapes.iter().map(|s| format!("element {s} {{\nshape {s}\n{asked}}}\n")).collect();
        let text = format!("workspace {{\nmodel {{\n{elements}{relations}}}\nviews {{\nsystemLandscape {{\ninclude *\n}}\nstyles {{\n{styles}}}\n}}\n}}");
        let drawn = view(&engine, &text, false);
        assert!(drawn.warnings.is_empty(), "{:?}", drawn.warnings);
        check_dot(&engine.dot().replace(",shape=ellipse]", "]").replace(",shape=diamond]", "]"));
        let document = roxmltree::Document::parse(&drawn.svg).unwrap();
        assert_eq!(texts_inside_of_their_shapes(&document), shapes.len(), "{asked}");
        svg_clean::clean_and(&drawn.svg, drawn.size, |_| ()).unwrap();
    }
}

#[test]
fn outlines_lines_distances_and_themes() {
    let engine = structurizr();
    let text = |auto: &str, styles: &str| {
        format!(
            "workspace {{\nmodel {{\na = softwareSystem A \"About\" Own\nb = softwareSystem B\na -> b \"uses\" HTTP Thick\n}}\n\
             views {{\nsystemLandscape {{\ninclude *\n{auto}\n}}\nstyles {{\n{styles}\n}}\n}}\n}}"
        )
    };
    let plain = view(&engine, &text("autoLayout lr", ""), false);
    let styles = "element Own {\nstrokeWidth 6\nborder dotted\nopacity 40\ndescription false\nmetadata false\n}\n\
                  relationship Thick {\nthickness 8\nstyle solid\nopacity 50\nfontSize 48\nposition 10\nwidth 60\n}";
    let drawn = view(&engine, &text("autoLayout lr", styles), false);
    for part in [
        "stroke-width=\"3\"",
        "stroke-dasharray=\"2 4\"",
        "opacity=\"0.4\"",
        "stroke-width=\"5.6\"",
        "opacity=\"0.5\"",
        "font-size=\"22\"",
    ] {
        assert!(drawn.svg.contains(part), "{part}: {}", drawn.svg);
    }
    assert!(plain.svg.contains(">About<") && !drawn.svg.contains(">About<"));
    assert_eq!(plain.svg.matches("[Software System]").count() - 1, drawn.svg.matches("[Software System]").count());
    let far = view(&engine, &text("autoLayout lr 900 300", ""), false);
    assert!(engine.dot().contains("nodesep=0.7;ranksep=2.4;"), "{}", engine.dot());
    assert!(far.size.0 > plain.size.0 + 50.0);
    // The theme of the app chooses between `light` and `dark`.
    let themed =
        text("", "light {\nelement Own {\nbackground #111111\n}\n}\ndark {\nelement Own {\nbackground #222222\n}\n}");
    let (light, dark) = (view(&engine, &themed, false), view(&engine, &themed, true));
    assert!(light.svg.contains("#111111") && !light.svg.contains("#222222"));
    assert!(dark.svg.contains("#222222") && !dark.svg.contains("#111111"));
}

/// Above, below and to the left of the texts, in elements and in frames: nothing is over them or out of its shape.
#[test]
fn icons_have_a_place_of_their_own() {
    let engine = structurizr();
    let pixels: Vec<u8> = [0, 128, 0, 128].repeat(128 * 64);
    let icons = vec![Icon { width: 128, height: 64, pixels: pixels.into() }];
    let link = |name: &str, to| IconLink { by: By::Text(0), name: name.into(), to };
    let styling = Styling { icons, shown: vec![link("i.png", 1), link("none.png", 0)], ..Styling::default() };
    let files = structurizr::Files::new(&[], &[], &styling);
    let draw = |shape: &str, side: &str, icon: &str| {
        let text = format!(
            "workspace {{\nmodel {{\na = softwareSystem \"Orders of the whole company\" \"Takes and keeps orders\"\n\
             deploymentEnvironment E {{\ndeploymentNode Server {{\ninfrastructureNode Net\nsoftwareSystemInstance a\n}}\n}}\n}}\n\
             views {{\ndeployment * E {{\ninclude *\n}}\nstyles {{\nelement Element {{\nshape {shape}\n{side}\n{icon}\n}}\n}}\n}}\n}}"
        );
        engine.draw_view(&text, &files, false, "", structurizr::Which::default(), |_| ()).unwrap()
    };
    for shape in ["Box", "Circle", "Hexagon", "Cylinder", "Person", "WebBrowser", "Component", "Diamond"] {
        let plain = draw(shape, "", "");
        for side in ["", "iconPosition Top", "iconPosition bottom", "iconPosition Left"] {
            let drawn = draw(shape, side, "icon i.png");
            let clean = svg_clean::clean_and(&drawn.svg, drawn.size, |_| ()).unwrap().0;
            assert_eq!(clean.matches("href=\"data:image/png;base64,").count(), 3, "{shape} {side}");
            check_dot(&engine.dot().replace(",shape=ellipse]", "]").replace(",shape=diamond]", "]"));
            let document = roxmltree::Document::parse(&drawn.svg).unwrap();
            assert_eq!(texts_inside_of_their_shapes(&document), 2, "{shape} {side}");
            let mut fonts = fonts::Fonts::default();
            for image in document.descendants().filter(|n| n.has_tag_name("image")) {
                let n = |name: &str| image.attribute(name).unwrap().parse::<f64>().unwrap();
                let (l, t, r, b) = (n("x"), n("y"), n("x") + n("width"), n("y") + n("height"));
                let group = image.parent().unwrap();
                for text in group.children().filter(|n| n.has_tag_name("text")) {
                    let [left, top, right, bottom] = line_box(&mut fonts, &text);
                    assert!(right <= l || left >= r || bottom <= t || top >= b, "{shape} {side}: {:?}", text.text());
                }
                let parts: Vec<Outline> = group.children().flat_map(|n| Outline::all_of(&n)).collect();
                let inside = |c: (f64, f64)| parts.iter().any(|p| p.contains(c));
                assert!([(l, t), (r, t), (r, b), (l, b)].into_iter().all(inside), "{shape} {side}: out of its shape");
                assert!((n("width") - 2.0 * n("height")).abs() < 0.2);
            }
        }
        // One that is not there takes no place.
        assert_eq!(draw(shape, "", "icon none.png").svg, plain.svg, "{shape}");
    }
}

/// The same in names of nodes and in steps.
#[test]
fn texts_of_deployment_and_of_steps_are_only_drawn() {
    let engine = structurizr();
    let text = |t: &str, view: &str| {
        format!(
            "workspace {{\nmodel {{\na = softwareSystem \"{t}\" \"{t}\"\nb = softwareSystem \"B{t}\"\na -> b \"{t}\"\n\
             deploymentEnvironment \"{t}\" {{\ng = deploymentGroup \"{t}\"\nn = deploymentNode \"{t}\" \"{t}\" \"{t}\" \"{t}\" 4 {{\n\
             i = infrastructureNode \"{t}\" \"{t}\" \"{t}\" \"{t}\"\ninstanceOf a g \"{t}\"\n}}\n\
             m = deploymentNode \"M{t}\" {{\ninstanceOf b g\n}}\nn -> m \"{t}\" \"{t}\"\nn -> n \"{t}\"\nm -> i \"{t}\"\n}}\n}}\nviews {{\n{view}\n\
             styles {{\nelement \"{t}\" {{\nbackground \"{t}\"\ncolor \"{t}\"\n}}\n}}\n}}\n}}"
        )
    };
    let shapes = |d: &Drawing| ["<rect", "<path", "<circle", "<g ", "<svg"].map(|s| d.svg.matches(s).count());
    for (name, frames) in [("deployment", 5), ("dynamic", 0)] {
        let its = |t: &str| match name {
            "dynamic" => format!("dynamic * {{\n\"{t}:\" a -> b \"{t}\"\n\"{t}:\" b -> a \"{t}\"\n}}"),
            _ => format!("deployment * \"{t}\" {{\ninclude *\n}}"),
        };
        let plain = view(&engine, &text("Plain", &its("Plain")), false);
        check_dot(&engine.dot());
        assert_eq!(engine.dot().matches("cluster_").count(), frames, "{}", engine.dot());
        for hostile in HOSTILE {
            let drawn = view(&engine, &text(hostile, &its(hostile)), false);
            check_dot(&engine.dot());
            assert_eq!(shapes(&drawn), shapes(&plain), "{name}: {hostile}");
            let document = roxmltree::Document::parse(&drawn.svg).unwrap();
            for node in document.descendants().filter(roxmltree::Node::is_element) {
                assert!(["svg", "g", "rect", "path", "circle", "text"].contains(&node.tag_name().name()), "{hostile}");
                assert!(node.attributes().all(|a| !a.name().starts_with("on")), "{hostile}");
            }
            let clean = svg_clean::clean_and(&drawn.svg, drawn.size, |_| ()).unwrap().0;
            assert_eq!(clean.matches("<text").count(), drawn.svg.matches("<text").count());
        }
    }
}

/// Nodes are frames with a look, lines end at them, and an answer goes back.
#[test]
fn nodes_and_answers() {
    let engine = structurizr();
    let text = |style: &str| {
        format!(
            "workspace {{\nmodel {{\na = softwareSystem A\nb = softwareSystem B\na -> b Asks\ndeploymentEnvironment E {{\n\
             n = deploymentNode N \"\" \"\" Own {{\ninstanceOf a\n}}\nm = deploymentNode M {{\ninstanceOf b\n}}\nn -> m Beats\nm -> m Turns\n}}\n}}\n\
             views {{\ndeployment * E one {{\ninclude *\n}}\ndynamic * two {{\na -> b\nb -> a\n}}\n\
             styles {{\nelement Own {{\n{style}\n}}\nrelationship Relationship/Response {{\ncolor #00ff00\n}}\n}}\n}}\n}}"
        )
    };
    let its = text("background #112233\nstroke #445566\ncolor #ffffff");
    let drawn = view(&engine, &its, false);
    let dot = engine.dot();
    assert!(dot.contains(",ltail=cluster_0,lhead=cluster_1];") && dot.contains("a1->a1["), "{dot}");
    assert!(drawn.svg.contains("rx=\"4\" fill=\"#112233\" stroke=\"#445566\""), "{}", drawn.svg);
    assert!(drawn.svg.contains("text-anchor=\"start\" fill=\"#ffffff\">N<"), "{}", drawn.svg);
    // White on white cannot be read.
    let drawn = view(&engine, &text("color #ffffff"), false);
    assert!(!drawn.svg.contains("fill=\"#ffffff\">N<") && drawn.svg.contains(">N<"));

    let two = drawn.views[1].id;
    let which = structurizr::Which { view: Some(two), key: None };
    let drawn = engine.draw_view(&its, &structurizr::Files::default(), false, "", which, |_| ()).unwrap();
    assert!(engine.dot().contains(",dir=back];") && drawn.svg.contains(">2: Asks<"));
    assert_eq!(drawn.svg.matches("fill=\"#00ff00\"/>").count(), 1);
    // The end of the arrow is at the first element, which is above the other one.
    let tip = |color: &str| {
        let at = drawn.svg.split("<path d=\"M").find(|p| p.contains(&format!("fill=\"{color}\"/>"))).unwrap();
        at.split(['L', ' ']).nth(1).unwrap().parse::<f64>().unwrap()
    };
    assert!(tip("#00ff00") < tip("#59636e"), "{}", drawn.svg);
}
