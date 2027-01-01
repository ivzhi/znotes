use super::model::Kind;
use super::parse::{self, Work};
use super::*;
use crate::clock::linear;
use crate::diagram_wire::{Icon, IconLink, ViewKind, MOST_ICON_NAMES};
use std::path::Path;

const EXAMPLES: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/structurizr");

fn read(text: &str, view: Option<u64>) -> std::result::Result<Drawn, Failure> {
    super::read(text, &Files::default(), false, Which { view, key: None }, |_| ())
}

fn parse(text: &str) -> std::result::Result<Work, Failure> {
    parse::parse(text, &Files::default())
}

fn word(text: &str) -> String {
    text.replace('\\', "\\\\").replace('\n', "\\n").replace('\t', " ")
}

/// Names of an element and of those it is in, as in expected.txt.
fn path(work: &Work, e: usize) -> String {
    let of_one = |e: usize| {
        let its = &work.model.elements[e];
        let number = its.deployed.as_ref().filter(|d| d.of.is_some()).map(|d| format!("#{}", d.number));
        word(&its.name) + &number.unwrap_or_default()
    };
    let mut names: Vec<String> = work.model.around(e).map(of_one).collect();
    names.reverse();
    names.join("/")
}

fn element(work: &Work, e: usize) -> String {
    let element = &work.model.elements[e];
    let class = match element.kind {
        Kind::Custom => "CustomElement",
        Kind::Person => "Person",
        Kind::System => "SoftwareSystem",
        Kind::Container => "Container",
        Kind::Component => "Component",
        Kind::Node => "DeploymentNode",
        Kind::Infrastructure => "InfrastructureNode",
        Kind::SystemInstance => "SoftwareSystemInstance",
        Kind::ContainerInstance => "ContainerInstance",
    };
    let groups = std::iter::successors(element.group, |g| work.model.groups[*g].outer);
    let mut groups: Vec<&str> = groups.map(|g| &*work.model.groups[g].name).collect();
    groups.reverse();
    let technology = if element.kind == Kind::Custom { "" } else { &element.technology };
    let mut tags: Vec<&str> = Vec::new();
    element.tags.iter().for_each(|t| {
        if !tags.contains(&&**t) {
            tags.push(t)
        }
    });
    let words = [&groups.join(&work.model.separator), &*element.description, technology, &tags.join(",")];
    let count = element.deployed.as_ref().filter(|_| element.kind == Kind::Node).map(|d| format!("\tx{}", d.count));
    format!("  E {class}\t{}\t{}{}\n", path(work, e), words.map(word).join("\t"), count.unwrap_or_default())
}

/// The text of a file of the examples with all that it includes, as the plugin finds it.
fn parse_file(path: &Path) -> std::result::Result<Work, Failure> {
    let text = std::fs::read_to_string(path).unwrap();
    let (mut paths, mut texts, mut links) = (vec![path.to_path_buf()], Vec::<Arc<str>>::new(), Vec::new());
    loop {
        let failure = match parse::parse(&text, &Files::new(&texts, &links, &Styling::default())) {
            Err(failure) if failure.fault == Fault::Asked => failure,
            done => return done,
        };
        let mut next = vec![paths[failure.file as usize].parent().unwrap().join(&failure.message)];
        while let Some(path) = next.pop() {
            if path.is_dir() {
                let mut all: Vec<_> = std::fs::read_dir(path).unwrap().map(|e| e.unwrap().path()).collect();
                all.retain(|p| !p.file_name().unwrap().to_str().unwrap().starts_with('.'));
                all.sort();
                next.extend(all.into_iter().rev());
            } else {
                texts.push(std::fs::read_to_string(&path).unwrap().into());
                paths.push(path);
                links.push(Link { from: failure.file, path: failure.message.clone(), to: texts.len() as u32 });
            }
        }
    }
}

/// What scripts/structurizr-reference/Dump.java prints for a file.
fn dump(file: &Path) -> std::result::Result<String, Failure> {
    let work = parse_file(file)?;
    let mut out = String::new();
    let (views, places) = views::list(&work);
    for (view, its) in views.iter().zip(places.iter().map(|p| &work.views[*p])) {
        let (class, about) = match view.kind {
            ViewKind::Landscape => ("SystemLandscapeView", "System Landscape View"),
            ViewKind::Context => ("SystemContextView", "System Context View: "),
            ViewKind::Container => ("ContainerView", "Container View: "),
            ViewKind::Component => ("ComponentView", "Component View: "),
            ViewKind::Dynamic if its.subject.is_none() => ("DynamicView", "Dynamic View"),
            ViewKind::Dynamic => ("DynamicView", "Dynamic View: "),
            ViewKind::Deployment => ("DeploymentView", "Deployment View: "),
            ViewKind::Filtered => ("FilteredView", ""),
            ViewKind::Custom => ("CustomView", ""),
            ViewKind::Image => ("ImageView", ""),
        };
        let name = if its.title.is_empty() { word(&view.name) } else { String::new() };
        let first = if its.is_first { "default" } else { "" };
        let (title, text) = (word(&its.title), word(&its.description));
        out += &format!("VIEW {class}\t{}\t{about}{name}\t{title}\t{text}\t{first}\n", view.key);
        let content = match select::content(&work, its) {
            Ok(content) => content,
            Err(f) if ["NoSuchView", "EmptyView"].contains(&&*f.code) => continue,
            Err(f) => return Err(f),
        };
        let mut lines: Vec<String> = content.elements.iter().map(|e| element(&work, *e)).collect();
        let ends = |r: usize| [work.model.relations[r].from, work.model.relations[r].to].map(|e| path(&work, e));
        for r in content.relations {
            let ([from, to], r) = (ends(r), &work.model.relations[r]);
            lines.push(format!("  R {from}\t{to}\t{}\t{}\n", word(&r.description), word(&r.technology)));
        }
        for step in content.steps {
            let ([from, to], r) = (ends(step.relation), &work.model.relations[step.relation]);
            let sign = if step.is_response { "<" } else { ">" };
            let text = if step.description.is_empty() { &*r.description } else { &step.description };
            let words = [&step.order, text, &*r.technology].map(word);
            lines.push(format!("  S {}\t{from}\t{sign}\t{to}\t{}\t{}\n", words[0], words[1], words[2]));
        }
        // As in Java: by units of UTF-16.
        lines.sort_by_key(|l| l.trim_end_matches('\n').encode_utf16().collect::<Vec<_>>());
        out.extend(lines);
    }
    Ok(out)
}

/// The names of filtered views, and of those znotes does not draw, are not those of Structurizr.
fn comparable(text: &str) -> String {
    let line = |l: &str| {
        let mut words: Vec<&str> = l.split('\t').collect();
        let is_other = ["VIEW FilteredView", "VIEW CustomView", "VIEW ImageView"].contains(&words[0]);
        // Without a title of its own that is the name of its file.
        if words[0] == "VIEW ImageView" {
            words[3] = "";
        }
        // The name of a view with a title is its title.
        if l.starts_with("VIEW") && (!words[3].is_empty() || is_other) {
            words[2] = "";
        }
        words.join("\t") + "\n"
    };
    text.lines().map(line).collect()
}

/// Structurizr itself has written expected.txt: scripts/structurizr-reference.sh.
#[test]
fn views_are_those_of_structurizr() {
    let expected = std::fs::read_to_string(Path::new(EXAMPLES).join("expected.txt")).unwrap();
    let (mut views, mut wrong) = (0, String::new());
    for file in expected.split("FILE ").skip(1) {
        let (name, wanted) = file.split_once('\n').unwrap();
        let got = dump(&Path::new(EXAMPLES).join(name)).unwrap_or_else(|f| format!("ERROR {}\n", f.line));
        let (got, wanted) = (comparable(&got), comparable(wanted));
        views += wanted.matches("VIEW ").count();
        if got != wanted {
            wrong += &format!("---- {name}\n{}", difference(&wanted, &got));
        }
    }
    assert!(wrong.is_empty(), "{wrong}");
    assert!(views > 100, "{views}");
}

fn difference(wanted: &str, got: &str) -> String {
    let only = |a: &str, b: &str, sign: &str| -> String {
        a.lines().filter(|l| !b.lines().any(|x| x == *l)).map(|l| format!("{sign} {l}\n")).collect()
    };
    only(wanted, got, "-") + &only(got, wanted, "+")
}

fn in_model(text: &str) -> String {
    format!("workspace {{\nmodel {{\n{text}\n}}\n}}")
}

fn in_views(text: &str) -> String {
    let model = "a = softwareSystem A {\nw = container W\n}\nb = softwareSystem B\na -> b Uses";
    format!("workspace {{\nmodel {{\n{model}\n}}\nviews {{\n{text}\n}}\n}}")
}

/// The message, its values after `|`, and the line.
#[track_caller]
fn says(text: &str, wanted: &str) {
    let Err(f) = read(text, None) else { panic!("it is right: {text}") };
    let values = if f.message.is_empty() { String::new() } else { format!("|{}", f.message.replace(NEXT, "|")) };
    assert_eq!(format!("{} {}{values}", f.line, f.code), wanted, "{text}");
}

#[test]
fn mistakes_have_a_reason_and_a_line() {
    for (text, wanted) in [
        ("model {\n}", "1 NoWorkspace"),
        ("// nothing", "1 NoWorkspace"),
        ("workspace extends other.dsl {\n}", "1 base|other.dsl"),
        ("workspace extends other.JSON {\n}", "1 NotSupported|workspace extends <*.json>"),
        ("workspace extends {\n}", "1 Expected|workspace extends <file|url> {"),
        ("workspace extends other.dsl\n", "1 Expected|workspace extends <file|url> {"),
        ("workspace extends a b {\n}", "1 TooManyWords|workspace extends <file|url> {"),
        ("workspace Extends other.dsl {\n}", "0 Nothing"),
        ("workspace {\n}\nworkspace {\n}", "3 Twice|workspace"),
        ("workspace {\nmodel {\n", "2 NotClosed"),
        ("workspace {\n}\n}", "3 Unexpected|}"),
        ("workspace \"\"\"\nname", "1 TextNotClosed"),
        ("workspace {\n!include\n}", "2 Expected|!include <file|directory|url>"),
        ("workspace {\n!include x y\n}", "2 TooManyWords|!include <file|directory|url>"),
        ("workspace {\n!include x {\n}", "2 Unexpected|{"),
        ("workspace {\n!constant A B\n}", "2 Removed|!constant|!const"),
        ("workspace {\n!identifiers deep\n}", "2 WrongValue|deep"),
        ("workspace {\n!const A B\n!const A C\n}", "3 Exists|A"),
        ("workspace {\n!const A! B\n}", "2 WrongName|A!"),
        ("workspace {\nmodel {\n}\n}", "0 Nothing"),
        ("workspace {\n}", "0 Nothing"),
    ] {
        says(text, wanted);
    }
    // The first line of what stands here is the third.
    for (text, wanted) in [
        ("persn A", "3 Unexpected|persn"),
        ("person", "3 Expected|person <name> [description] [tags]"),
        ("person A B C D", "3 TooManyWords|person <name> [description] [tags]"),
        ("a = person A\na = person B", "4 Exists|a"),
        ("person A\nperson A", "4 Exists|A"),
        ("a! = person A", "3 WrongName|a!"),
        ("a = person A\na -> b", "4 NotFound|b"),
        ("a = person A\n!script x.groovy\na -> b", "5 NotFoundAfter|b|!script|4"),
        ("a = person A\n!ref a {\n}", "4 Removed|!ref|!element"),
        ("!extend a {\n}", "3 Removed|!extend|!element"),
        ("archetypes", "3 Expected|archetypes {"),
        ("archetypes {\nx = y {\n}\n}", "4 Unexpected|y"),
        // It is not there yet when it is made of itself.
        ("archetypes {\nx = x {\n}\n}", "4 Unexpected|x"),
        ("archetypes {\nx = --X-> {\n}\n}", "4 Unexpected|--X->"),
        ("archetypes {\nx = y\ny = x\n}", "4 Unexpected|y"),
        ("archetypes {\nx! = person\n}", "4 WrongName|x!"),
        ("archetypes {\nx = group {\n}\n}", "4 Unexpected|{"),
        ("archetypes {\nproperties {\n}\n}", "4 Unexpected|properties"),
        ("archetypes {\nx = person {\ntechnology Y\n}\n}", "5 Unexpected|technology"),
        ("archetypes {\nx = person {\ntag A B\n}\n}", "5 TooManyWords|tag <tag>"),
        ("softwareSystem A {\narchetypes {\n}\n}", "4 Unexpected|archetypes"),
        ("a = person A\nb = person B\na --x-> b", "5 Unexpected|--x->"),
        ("a = person A\nb = softwareSystem B {\n--x-> a\n}", "5 Unexpected|--x->"),
        ("!elements {\n}", "3 Expected|!elements <expression>"),
        ("!elements a b {\n}", "3 TooManyWords|!elements <expression>"),
        ("!elements nobody {\n}", "3 NothingFound|nobody"),
        ("!elements element==nobody {\n}", "3 NotFound|nobody"),
        ("person A\n!script x\n!elements element==nobody {\n}", "5 NotFoundAfter|nobody|!script|4"),
        ("!elements element.group==A {\n}", "3 NoExpression|element.group==A"),
        ("!elements \"element.tag==A && \" {\n}", "3 Unexpected|&&"),
        ("person A\n!relationships \"*->*\" {\n}", "4 NothingFound|*->*"),
        ("a = person A\n!elements a {\na -> nobody\n}", "5 NotFound|nobody"),
        ("a = person A\n!elements a {\n-> this\n}", "5 NotFound|this"),
        ("a = person A\n!elements a {\n!elements a\n}", "5 Unexpected|!elements"),
        ("a = person A\na -> a\n!relationships \"a->*\" {\ndescription B\n}", "6 Unexpected|description"),
        ("enterprise E {\n}", "3 Removed|enterprise|group"),
        ("group A", "3 Expected|group <name> {"),
        ("group A {\ngroup B {\n}\n}", "4 NoGroupSeparator"),
        ("a = softwareSystem A {\nc = container C\n-> c\n}", "5 ParentAndChild"),
        ("a = person A\nb = person B\na -> b\na -> b", "6 RelationExists|A|B"),
        ("person A {\ncontainer B\n}", "4 Unexpected|container"),
        ("person A {\ndescription B {\n}\n}", "4 Unexpected|{"),
        ("!impliedRelationships maybe", "3 WrongValue|maybe"),
        // A line that goes on is where it starts.
        ("person A\npersn \\\n  \"B\" \\\n  C", "4 Unexpected|persn"),
    ] {
        says(&in_model(text), wanted);
    }
    // And here the tenth.
    for (text, wanted) in [
        ("systemLandskape", "10 Unexpected|systemLandskape"),
        ("systemLandscape one {\n}\nsystemContext a one {\n}", "12 Exists|one"),
        ("systemLandscape one/two {\n}", "10 WrongKey|one/two"),
        ("systemContext", "10 Expected|systemContext <software system identifier> [key] [description] {"),
        ("systemLandscape {\nautoLayout up\n}", "11 WrongValue|up"),
        ("systemLandscape {\ninclud *\n}", "11 Unexpected|includ"),
        ("systemLandscape {\ninclude\n}", "11 Expected|include <identifier|expression>"),
        ("styles {\nelement A {\nshap Box\n}\n}", "12 Unexpected|shap"),
        ("styles {\nelement A {\nshape Round\n}\n}", "12 WrongValue|Round"),
        ("styles {\nrelationship A {\nstyle wavy\n}\n}", "12 WrongValue|wavy"),
    ] {
        says(&in_views(text), wanted);
    }
}

/// A mistake in one view leaves the others.
#[test]
fn a_view_with_a_mistake_stays_in_the_list() {
    for (view, wanted) in [
        ("systemContext nobody x {\n}", "10 NotFound|nobody"),
        ("systemContext w x {\n}", "10 NotASystem|w"),
        ("component a x {\n}", "10 NotAContainer|a"),
        ("systemLandscape x {\n}", "10 EmptyView"),
        ("systemLandscape x {\ninclude *\nexclude *\n}", "10 EmptyView"),
        ("systemLandscape x {\ninclude nobody\n}", "11 NotFound|nobody"),
        ("systemLandscape x {\ninclude w\n}", "11 NotInThisView|w"),
        ("systemContext a x {\nexclude a\n}", "11 IsTheSubject|A"),
        ("systemLandscape x {\ninclude element.group==A\n}", "11 NoExpression|element.group==A"),
        ("systemLandscape x {\ninclude element.properties[a]\n}", "11 NoExpression|element.properties[a]"),
        ("systemLandscape x {\ninclude \"element.tag==A && element.tag==B\"\n}", "10 EmptyView"),
        ("systemLandscape x {\ninclude \"->element.tag==A\"\n}", "11 NothingFound|element.tag==A"),
        ("systemLandscape x {\ninclude element.type==Node\n}", "11 WrongValue|Node"),
        ("systemLandscape x {\ninclude \"->\"\n}", "11 Unexpected|->"),
        ("custom x Title {\ndiagram {\n}\n}", "10 NoSuchView|custom"),
        ("image a x {\nimage a.png\n}", "10 NoSuchView|image"),
        ("dynamic nobody x {\n}", "10 NotFound|nobody"),
        ("dynamic a x {\n}", "10 EmptyView"),
        ("dynamic * x {\na -> b\na -> nobody\n}", "12 NotFound|nobody"),
        ("dynamic * x {\nw -> a\n}", "11 NotRelated|w|a"),
        ("dynamic a x {\n{\na -> b\n}\n}", "12 NotInThisView|A"),
        ("dynamic * x {\n1: a ->\n}", "11 Expected|[order:] <identifier> -> <identifier> [description] [technology]"),
        ("dynamic * x {\na b c\n}", "11 TooManyWords|[order:] <identifier> [description]"),
        ("deployment * Live x {\ninclude *\nanimation {\nq\n}\n}", "10 NotFound|Live"),
        ("deployment w Live x {\ninclude *\n}", "10 NotASystem|w"),
        ("filtered y include Tag x", "10 NotABase|y"),
    ] {
        let text = in_views(&format!("{view}\nsystemContext a good {{\ninclude *\n}}"));
        says(&text, wanted);
        let Err(failure) = read(&text, None) else { panic!() };
        assert_eq!(failure.views.iter().map(|v| &*v.key).collect::<Vec<_>>(), ["x", "good"]);
        let good = read(&text, Some(failure.views[1].id)).unwrap();
        assert_eq!((good.kind, &*good.title, good.views.len()), ("systemContext", "A", 2));
    }
}

fn ids(text: &str) -> Vec<(String, u64)> {
    let work = parse(text).unwrap();
    views::list(&work).0.iter().map(|v| (format!("{}:{}:{}", v.kind.name(), v.name, v.key), v.id)).collect()
}

#[test]
fn a_view_is_known_by_what_it_is() {
    let some = ids(&in_views("systemContext a key {\n}\ncontainer a {\n}\ncontainer a {\n}"));
    // Written down: the same in every process and in every version.
    assert_eq!(some[0], ("systemContext:A:key".into(), 4_441_323_419_784_151_779));
    assert!(some[1].1 != some[2].1);
    // Others come and move, and the key may be of any view.
    let more = ids(&in_views("systemLandscape {\n}\ncontainer a {\n}\nsystemLandscape key {\n}\ncontainer a {\n}"));
    assert_eq!([more[1].1, more[2].1, more[3].1], [some[1].1, some[0].1, some[2].1]);
    let made = ids(&in_model("a = softwareSystem A"));
    let later = ids(&in_model("b = softwareSystem B {\ncontainer C\n}\na = softwareSystem A"));
    assert!(made.iter().all(|v| later.contains(v)) && made.len() == 2 && later.len() == 4);
}

#[test]
fn the_first_view_is_the_one_the_author_wants() {
    let text =
        |a: &str, b: &str| in_views(&format!("systemLandscape one {{\n{a}\n}}\nsystemContext a two {{\n{b}\n}}"));
    let first = |text: &str| views::list(&parse(text).unwrap()).0.iter().position(|v| v.first).unwrap();
    assert_eq!([first(&text("", "")), first(&text("", "default")), first(&text("default", ""))], [0, 1, 0]);
    // An unknown one is the first too.
    let drawn = read(&text("", "default\ninclude *"), Some(5)).unwrap();
    assert_eq!(drawn.kind, "systemContext");
    assert!(read(&in_model("person A"), None).unwrap().views.iter().all(|v| v.made));
}

#[test]
fn what_is_not_done_is_said() {
    let warnings = |text: &str| -> Vec<(String, String)> {
        read(text, None).unwrap().warnings.into_iter().map(|w| (w.code, w.text)).collect()
    };
    assert_eq!(warnings(&in_model("person A\n!docs x\n!adrs y\n!decisions z")), []);
    let script = "person A\n!script groovy {\nif (x) { \"\n  }\n!plugin some.Class {\na b\n}\n!components {\nclasses x\nstrategy {\n}\n}";
    // Frames of groups look as they do.
    let group = in_views("styles {\nelement \"Group:A\" {\ncolor #ff0000\n}\nelement Group {\nstroke Red\n}\nelement Groups {\ncolor Red\n}\n}");
    assert_eq!(warnings(&group).len(), 1);
    assert_eq!(warnings(&group)[0].0, "NoStyle");
    assert_eq!(warnings(&group)[0].1.split(", ").count(), 2);
    assert_eq!(warnings(&in_model(script)), [("Incomplete".to_string(), "4, 7, 10".to_string())]);
    let many = in_model(&format!("person A\n{}", "!script x\n".repeat(11)));
    assert_eq!(warnings(&many)[0].1, "4, 5, 6, 7, 8, 9, 10, 11, 12, 13, …");
}

#[test]
fn looks_that_are_not_there_are_said() {
    let styles = "styles {\nelement A {\nicon a.png\nbackground red\nbackground #12\ncolor \"#fff\\\"/><script>\"\n}\nrelationship B {\nrouting Curved\njump true\n}\n}\ntheme default\nterminology {\nrelationship x\n}";
    let text = in_views(&format!("systemLandscape {{\ninclude *\n}}\n{styles}"));
    let warnings = read(&text, None).unwrap().warnings;
    let warnings: Vec<_> = warnings.iter().map(|w| (&*w.code, &*w.text)).collect();
    assert_eq!(warnings, [("NoStyle", "21, 22, 27"), ("NoColor", "17, 18"), ("Foreign", "15, 25")]);
}

#[test]
fn numbers_that_are_not_taken_as_written_are_said() {
    let element = "element Element {\nwidth wide\nheight 1\nstrokeWidth 11\nfontSize -2\nopacity 101\n}";
    let relation = "relationship Relationship {\nthickness 0\nposition 1.5\nwidth 99999999999999999999\n}";
    let view = "systemLandscape {\ninclude *\nautoLayout lr 5000 x\n}";
    let drawn = read(&in_views(&format!("{view}\nstyles {{\n{element}\n{relation}\n}}")), None).unwrap();
    let warnings: Vec<_> = drawn.warnings.iter().map(|w| (&*w.code, &*w.text)).collect();
    assert_eq!(warnings, [("NoNumber", "12, 16, 17, 18, 19, 20, 23, 24, 25")]);
    // What is too large or too small becomes the nearest that may be, what is no number is nothing.
    for part in ["\"high\":50", "\"stroke\":10", "\"alpha\":100", "\"thick\":1", "\"wide\":1000", "\"ranks\":1000"] {
        assert!(drawn.scene.contains(part), "{part}: {}", drawn.scene);
    }
    assert!(!drawn.scene.contains("\"gaps\"") && !drawn.scene.contains("\"size\"") && !drawn.scene.contains("\"at\""));
}

#[test]
fn styles_of_a_theme_and_words_for_kinds() {
    let model = "a = person A\nb = softwareSystem B {\nc = container C \"\" Rust\n}\na -> c";
    let views = "systemLandscape {\ninclude *\n}\ncontainer b {\ninclude *\n}\nterminology {\nperson Actor\nsoftwareSystem Product\ncontainer \"\"\n}\n\
        styles {\nelement Person {\nbackground #000002\nstroke #000003\n}\ndark {\nelement Person {\nbackground #000001\n}\n}\nlight {\nelement Person {\ncolor #000004\n}\n}\n}";
    let text = format!("workspace {{\nmodel {{\n{model}\n}}\nviews {{\n{views}\n}}\n}}");
    let scene = |dark| super::read(&text, &Files::default(), dark, Which::default(), |_| ()).unwrap();
    let (light, dark) = (scene(false), scene(true));
    assert!(light.warnings.is_empty() && dark.warnings.is_empty());
    for part in ["\"back\":\"#000002\"", "\"fore\":\"#000004\"", "\"edge\":\"#000003\""] {
        assert!(light.scene.contains(part), "{part}: {}", light.scene);
    }
    assert!(dark.scene.contains("\"back\":\"#000001\"") && !dark.scene.contains("#000004"));
    // What is said for any theme stays where the theme says nothing else.
    assert!(dark.scene.contains("\"edge\":\"#000003\""));
    assert!(light.scene.contains("[Actor]") && light.scene.contains("[Product]"), "{}", light.scene);
    let containers = read(&text, Some(light.views[1].id)).unwrap().scene;
    assert!(containers.contains("[Container: Rust]") && containers.contains("\"[Product]\""), "{containers}");
    // Of one tag the later style is stronger, also when an earlier one is for the theme.
    let later = in_views(
        "styles {\ndark {\nelement Element {\nbackground #000001\n}\n}\nelement Element {\nbackground #000002\n}\n}",
    );
    let later = later.replace("views {", "views {\nsystemLandscape {\ninclude *\n}");
    let drawn = super::read(&later, &Files::default(), true, Which::default(), |_| ()).unwrap();
    assert!(drawn.scene.contains("#000002") && !drawn.scene.contains("#000001"), "{}", drawn.scene);
    // The brackets are not changed, and the picture is there.
    let brackets = read(&in_views("terminology {\nmetadata round\n}"), None).unwrap();
    assert_eq!(brackets.warnings.iter().map(|w| &*w.code).collect::<Vec<_>>(), ["NoStyle"]);
    says(&in_views("styles {\nlight {\ndark {\n}\n}\n}"), "12 Unexpected|dark");
    says(&in_views("terminology {\nenterprise x\n}"), "11 Unexpected|enterprise");
    says(&in_views("styles {\nelement A {\nborder wavy\n}\n}"), "12 WrongValue|wavy");
    says(&in_views("styles {\nelement A {\nmetadata no\n}\n}"), "12 WrongValue|no");
}

/// A scene of one picture with these themes, which are called `1`, `2`…, and icons.
fn themed(text: &str, themes: &[&str], shown: &[(By, &str, u32)]) -> Drawn {
    let icon = Icon { width: 2, height: 1, pixels: vec![255; 8].into() };
    let styling = Styling {
        themes: themes.iter().map(|t| (*t).into()).collect(),
        named: (0..=themes.len() as u32).map(|n| Link { from: 0, path: n.to_string(), to: n }).collect(),
        icons: vec![icon],
        shown: shown.iter().map(|(by, name, to)| IconLink { by: *by, name: (*name).into(), to: *to }).collect(),
    };
    super::read(text, &Files::new(&[], &[], &styling), false, Which::default(), |_| ()).unwrap()
}

fn with_theme(names: &str, styles: &str) -> String {
    in_views(&format!("systemLandscape {{\ninclude *\n}}\n{names}\nstyles {{\n{styles}\n}}"))
}

#[test]
fn themes_are_under_the_styles_of_the_text() {
    let one = r##"{"name": "x", "logo": {"a": [[1, {}]]}, "elements": [
        {"tag": "Element", "background": "#000001", "color": "#000002", "stroke": "#000003", "shape": "Hexagon",
         "width": 450, "fontSize": "30", "opacity": 5000, "border": "Dotted", "metadata": false, "strokeWidth": -1,
         "properties": {"background": "#ffffff"}, "colour": 5, "description": null},
        {"tag": "Software System", "background": "#000004"}, {"background": "#000009"},
        {"tag": "Element", "background": "#000005", "colorScheme": "Dark"}],
        "relationships": [{"tag": "Relationship", "color": "#000006", "dashed": false, "thickness": 4}]}"##;
    let two = r##"{"elements": [{"tag": "Element", "color": "#000007"}]}"##;
    let scene = themed(&with_theme("themes 1 2 1", "element Element {\nstroke #000008\n}"), &[one, two], &[]).scene;
    for part in [
        // The later tag, the later theme, the text.
        "\"back\":\"#000004\"",
        "\"fore\":\"#000007\"",
        "\"edge\":\"#000008\"",
        "\"shape\":\"hexagon\"",
        "\"wide\":450",
        "\"size\":30",
        "\"alpha\":100",
        "\"border\":\"dotted\"",
        "\"about\":\"\"",
        "\"dash\":\"solid\"",
        "\"fore\":\"#000006\"",
        "\"thick\":4",
    ] {
        assert!(scene.contains(part), "{part}: {scene}");
    }
    for part in ["#ffffff", "#000009", "#000005", "\"stroke\""] {
        assert!(!scene.contains(part), "{part}: {scene}");
    }
    // A theme that is not there, the plugin explains; a name that it has not seen is said here.
    let drawn = themed(&with_theme("themes 0 https://a.b/x", ""), &[], &[]);
    assert_eq!(drawn.warnings, [Warning { code: "Foreign".into(), text: "13".into() }]);
    says(&in_views("theme"), "10 Expected|theme <default|url|file>");
    says(&in_views("theme a b"), "10 TooManyWords|theme <default|url|file>");
}

#[test]
fn what_is_no_theme_is_said_and_the_picture_stays() {
    let deep = format!("{{\"a\": {}", "[".repeat(100_000));
    let bad = [
        "",
        "<html>",
        "[]",
        "5",
        "{",
        "{}x",
        "{\"a\"}",
        "{\"a\": 1,}",
        "{,}",
        "{\"a\": [1,]}",
        "{\"a\": tru}",
        "{\"a\": 1 2}",
        "{\"a\": \"\\x\"}",
        "{\"a\": \"\\u12\"}",
        "{\"a\": \"\n\"}",
        "{\"a\": \"",
        "{\"a\": 1]",
        "{a: 1}",
        "{\"a\": NaN}",
        &deep,
    ];
    for theme in bad {
        assert_eq!(theme::read(theme), None, "{theme:.40}");
        let drawn = themed(&with_theme("theme 1", ""), &[theme], &[]);
        assert_eq!(drawn.warnings, [Warning { code: "BadTheme".into(), text: "1".into() }]);
        assert!(drawn.scene.contains("\"name\":\"A\""));
        assert!(icons(theme).is_empty());
    }
    for good in ["{}", "\u{feff} { } ", "{\"elements\": {}}", "{\"elements\": [1, [{\"tag\": \"a\"}]], \"b\": -1.5e3}"]
    {
        assert_eq!(theme::read(good), Some(vec![]), "{good}");
    }
}

#[test]
fn icons_of_a_theme_are_only_named() {
    // Lines have no icons.
    let theme = r#"{"elements": [{"tag": "Element", "icon": "a\/\u0062.png", "iconPosition": "Top"}, {"tag": "x", "icon": "c \ud83d\ude00\ud83d"},
        {"tag": "Nobody", "icon": "a/b.png"}, {"tag": "y", "icon": ""}, {"icon": "d"}], "relationships": [{"tag": "Relationship", "icon": "e"}]}"#;
    let names: Vec<Arc<str>> = ["a/b.png", "c 😀\u{fffd}", "d"].map(Into::into).into();
    assert_eq!(icons(theme), names);
    // Only those of the elements in the picture, each one once.
    let text = with_theme("theme 1", "");
    let drawn = themed(&text, &[theme], &[]);
    assert_eq!(drawn.wanted, [(1, "a/b.png".into())]);
    assert!(drawn.warnings.is_empty() && !drawn.scene.contains("\"icon\""));
    // It is there, or the plugin says why not.
    let drawn = themed(&text, &[theme], &[(By::Theme(1), "a/b.png", 1)]);
    assert!(drawn.wanted.is_empty());
    assert_eq!(drawn.scene.matches("\"icon\":0,\"side\":\"top\"").count(), 2);
    assert_eq!(drawn.scene.matches("data:image/png;base64,").count(), 1);
    let drawn = themed(&text, &[theme], &[(By::Theme(1), "a/b.png", 0)]);
    assert!(drawn.wanted.is_empty() && !drawn.scene.contains("\"icon\""));
    // The icon of the text is stronger, also when it is not there. Its names are not those of a theme.
    let own = with_theme("theme 1", "element Element {\nicon a/b.png\niconPosition left\n}");
    let drawn = themed(&own, &[theme], &[(By::Text(0), "a/b.png", 0), (By::Theme(1), "a/b.png", 1)]);
    assert!(drawn.wanted.is_empty() && !drawn.scene.contains("\"icon\""));
    let drawn = themed(&own, &[theme], &[(By::Theme(1), "a/b.png", 1)]);
    assert_eq!(drawn.warnings, [Warning { code: "Foreign".into(), text: "16".into() }]);
    says(&with_theme("", "element A {\niconPosition right\n}"), "16 WrongValue|right");
}

/// The list of names and the picture end at the same one.
#[test]
fn icons_after_the_limit_are_not_asked_for() {
    let theme = |last: &str| {
        let many: String =
            (0..MOST_ICON_NAMES).map(|i| format!("{{\"tag\": \"t\", \"icon\": \"{i}.png\"}},")).collect();
        format!("{{\"elements\": [{many}{{\"tag\": \"Element\", \"icon\": \"{last}\"}}]}}")
    };
    for (last, wanted, codes) in [("7.png", vec![(1, "7.png".into())], vec![]), ("late.png", vec![], vec!["NoIcons"])] {
        let theme = theme(last);
        let names = icons(&theme);
        assert_eq!((names.len(), names.contains(&"late.png".into())), (MOST_ICON_NAMES, false));
        let drawn = themed(&with_theme("theme 1", ""), &[&theme], &[]);
        assert_eq!((drawn.wanted, drawn.warnings.iter().map(|w| &*w.code).collect()), (wanted, codes), "{last}");
        assert!(drawn.scene.contains("\"name\":\"A\""));
    }
}

#[test]
fn the_time_of_a_theme() {
    linear(
        "styles",
        3000,
        |n| {
            let one = |i| format!("{{\"tag\": \"{i}\", \"icon\": \"{i}\\n\"}},");
            format!("{{\"elements\": [{}{{}}]}}", (0..n).map(one).collect::<String>())
        },
        |t: &String| assert!(icons(std::hint::black_box(t)).len() >= 3000),
    );
    for part in ["[", "\\u0041", "\"a\",", " "] {
        let text = |n| format!("{{\"a\": [\"{}", part.repeat(n));
        linear(part, 20_000, text, |t: &String| assert!(icons(std::hint::black_box(t)).is_empty()));
    }
}

#[test]
fn values_are_put_once() {
    let name = |text: &str| parse(&in_model(text)).unwrap().model.elements[0].name.to_string();
    assert_eq!(name("!const A x\n!const B \"${A}-${A}\"\nperson \"${B} ${C}\""), "x-x ${C}");
    // The environment is not looked at.
    assert_eq!(name("person \"${HOME} ${PATH}\""), "${HOME} ${PATH}");
    assert_eq!(name("person \"$ ${ ${} ${A ${${A}\""), "$ ${ ${} ${A ${${A}");
    // A value with a name in it stays as it is, though the name gets a value later.
    assert_eq!(name("!const A \"${B}\"\n!const B x\nperson ${A}"), "${B}");
    assert_eq!(name("!var A 1\n!var A \"${A}2\"\nperson ${A}"), "12");
}

/// Each of them would take all memory or all stack if it were done first and counted later.
#[test]
fn limits() {
    let model = |text: &str, wanted: &str| says(&in_model(text), wanted);
    let deep = |n: usize| "x {\n".repeat(n) + &"}\n".repeat(n);
    let node = |n: usize| (0..n).map(|i| format!("deploymentNode N{i} {{\n")).collect::<String>() + &"}\n".repeat(n);
    let inside = |n: usize| format!("person A\ndeploymentEnvironment E {{\n{}\n}}", node(n));
    assert!(read(&in_model(&inside(61)), None).is_ok());
    model(&inside(62), "66 TooDeep|64");
    model(&deep(100_000).replace('x', "group x"), "5 NoGroupSeparator".replace('5', "4").as_str());
    let separator = "properties {\nstructurizr.groupSeparator /\n}\n";
    model(&format!("{separator}{}", deep(100_000).replace('x', "group x")), "68 TooDeep|64");

    let people = |n: usize| (0..n).map(|i| format!("p{i} = person P{i}\n")).collect::<String>();
    assert_eq!(parse(&in_model(&people(2000))).unwrap().model.elements.len(), 2000);
    model(&people(2001), "2003 TooManyElements|2000");

    let related = |n: usize| {
        let lines: String = (0..n).map(|i| format!("p{} -> p{} t{i}\n", i % 100, (i + 1) % 100)).collect();
        people(100) + &lines
    };
    assert_eq!(parse(&in_model(&related(10_000))).unwrap().model.relations.len(), 10_000);
    model(&related(100_000), "10103 TooManyRelations|10000");
    // Nine of ten are implied.
    let tree = |lines: String| {
        let system =
            |s: &str| format!("{s} = softwareSystem {s} {{\n{s}c = container C {{\n{s}d = component D\n}}\n}}\n");
        "!impliedRelationships com.structurizr.model.CreateImpliedRelationshipsUnlessSameRelationshipExistsStrategy\n"
            .to_string()
            + &system("a")
            + &system("b")
            + &lines
    };
    let many = tree((0..2000).map(|i| format!("ad -> bd t{i}\n")).collect());
    model(&many, "1125 TooManyRelations|10000");

    let views = |n: usize| in_views(&"systemLandscape {\ninclude *\n}\n".repeat(n));
    assert_eq!(read(&views(500), None).unwrap().views.len(), 500);
    says(&views(501), "1510 TooManyViews|500");
    let systems = |n: usize| (0..n).map(|i| format!("softwareSystem S{i}\n")).collect::<String>();
    assert_eq!(read(&in_model(&systems(499)), None).unwrap().views.len(), 500);
    model(&systems(500), "0 TooManyViews|500");

    let long = |n: usize| "я".repeat(n / 2);
    assert!(parse(&in_model(&format!("person {} {}", long(1024), long(4096)))).is_ok());
    for text in [
        format!("person {}", long(1026)),
        format!("person A {}", long(4098)),
        format!("person A B {}", long(1026)),
        format!("softwareSystem A {{\ncontainer B \"\" {}\n}}", long(1026)),
    ] {
        assert!(matches!(read(&in_model(&text), None), Err(f) if f.code == "TooLongText" && f.fault == Fault::Limit));
    }
    // A line without an end.
    model(&"a".repeat(200_000), &format!("3 Unexpected|{}", "a".repeat(200)));
    model(&format!("person {}", "a \\\n".repeat(50_000)), "3 TooManyWords|person <name> [description] [tags]");
}

/// Twice as long with every line, and a long one in many places.
#[test]
fn values_do_not_grow_without_end() {
    let twice: String = (1..60).map(|i| format!("!const A{i} \"${{A{}}}${{A{0}}}\"\n", i - 1)).collect();
    says(&in_model(&format!("!const A0 xx\n{twice}")), "19 TooLongValues");
    let many = format!("!const A {}\n// ${{A}}\nperson ${{A}}", "x".repeat(1000));
    assert!(parse(&in_model(&many)).is_ok());
    let many: String = (0..10_000).map(|i| format!("p{i} = person \"${{A}}${{A}}${{A}}{i}\"\n")).collect();
    says(&in_model(&format!("!const A {}\n{many}", "x".repeat(60_000))), "4 TooLongValues");
    let many: String = (0..10_000).map(|i| format!("!var B{i} ${{A}}\n")).collect();
    says(&in_model(&format!("!const A {}\n{many}", "x".repeat(60_000))), "73 TooLongValues");
}

/// A model where `a` and `b` are related, and one environment.
fn deployed(text: &str) -> String {
    let model = "a = softwareSystem A {\nw = container W\n}\nb = softwareSystem B\np = person P\nw -> b Uses";
    in_model(&format!("{model}\ndeploymentEnvironment Live {{\n{text}\n}}"))
}

#[test]
fn mistakes_in_an_environment() {
    let node = "deploymentNode <name> [description] [technology] [tags] [instances] {";
    // The first line of what stands here is the tenth.
    for (text, wanted) in [
        ("deploymentNode", &*format!("10 Expected|{node}")),
        ("deploymentNode N \"\" \"\" \"\" 1 2", &*format!("10 TooManyWords|{node}")),
        ("deploymentNode N \"\" \"\" \"\" 5..1", "10 WrongValue|5..1"),
        ("deploymentNode N {\ninstances +1\n}", "11 WrongValue|+1"),
        ("deploymentNode N {\ninfrastructureNode N2\ndeploymentNode N2\n}", "12 Exists|N2"),
        ("infrastructureNode I", "10 Unexpected|infrastructureNode"),
        ("instanceOf w", "10 Unexpected|instanceOf"),
        ("person A", "10 Unexpected|person"),
        ("properties {\n}", "10 Unexpected|properties"),
        ("deploymentNode N {\ninstanceOf p\n}", "11 NotASystemOrContainer|p"),
        ("deploymentNode N {\nsoftwareSystemInstance w\n}", "11 NotASystem|w"),
        ("deploymentNode N {\ncontainerInstance a\n}", "11 NotAContainer|a"),
        ("deploymentNode N {\ncontainerInstance nobody\n}", "11 NotFound|nobody"),
        (
            "deploymentNode N {\ninstanceOf w {\nhealthCheck Up\n}\n}",
            "12 Expected|healthCheck <name> <url> [interval] [timeout]",
        ),
        ("deploymentNode N {\ninstanceOf w {\ntechnology X\n}\n}", "12 Unexpected|technology"),
        ("n = deploymentNode N\nn -> p", "11 NotPermitted|N|P"),
        ("n = deploymentNode N {\nm = deploymentNode M\n}\nn -> m", "13 ParentAndChild"),
        (
            "n = deploymentNode N {\ninstanceOf w\ninstanceOf b\n}\nw -/> b",
            "14 Expected|<identifier> -/> <identifier> [description] {",
        ),
        ("n = deploymentNode N {\ninstanceOf w\ninstanceOf b\n}\nw -/> b Other {\n}", "14 NotRelated|w|b"),
        ("n = deploymentNode N\nn -/> b {\n}", "11 NotASystemOrContainer|n"),
        ("n = deploymentNode N {\nw -/> b {\n}\n}", "11 Unexpected|w"),
    ] {
        says(&deployed(text), wanted);
    }
    says(&in_model("deploymentEnvironment E\ndeploymentEnvironment E"), "4 Exists|E");
    // It is there, but nothing runs it.
    let model =
        "a = softwareSystem A\nb = softwareSystem B\ndeploymentEnvironment E {\ndeploymentNode N {\ninstanceOf a\n}\n}";
    let view = |what: &str| format!("views {{\ndeployment * E {{\ninclude \"{what}\"\n}}\n}}");
    for (what, wanted) in [
        ("b", "13 NoInstances|b"),
        ("->b->", "13 NoInstances|b"),
        ("element==b", "13 NoInstances|b"),
        ("c", "13 NotFound|c"),
    ] {
        says(&format!("workspace {{\nmodel {{\n{model}\n}}\n{}\n}}", view(what)), wanted);
    }
    // After `&&` or `||` it is just nothing.
    let what = "*\"\ninclude \"element.tag==X && b\"\ninclude \"element.tag==X || b";
    let text = format!("workspace {{\nmodel {{\n{model}\n}}\n{}\n}}", view(what));
    assert!(read(&text, None).is_ok());
    says(&in_model("person A\ndeploymentGroup G"), "4 Unexpected|deploymentGroup");
}

/// AC 14 and 20: a click on an instance leads to it, and on what is between instances to what the author has written.
#[test]
fn instances_have_lines() {
    let node = "deploymentNode N {\ninstanceOf w {\nhealthCheck Up http://a.b 10 1\n}\ninstanceOf b\n}";
    let drawn = read(&deployed(node), None).unwrap();
    assert!(drawn.warnings.is_empty());
    let view = drawn.views.iter().find(|v| v.name == "A - Live").unwrap();
    let drawn = read(&deployed(node), Some(view.id)).unwrap();
    assert_eq!((drawn.kind, &*drawn.title), ("deployment", "A - Live"));
    for part in [
        "\"line\":11,\"shape\":\"box\",\"name\":\"W\",\"about\":\"[Container]\"",
        "\"line\":14,\"shape\":\"box\",\"name\":\"B\"",
        "\"line\":10,\"group\":false,\"name\":\"N\"",
        "\"line\":8,\"dash\":\"dashed\",\"back\":false,\"from\":0,\"tail\":-1,\"to\":1,\"head\":-1,\"text\":\"Uses\"",
    ] {
        assert!(drawn.scene.contains(part), "{part}: {}", drawn.scene);
    }
}

/// Structurizr 5.0.3 takes `{` for the description of such a step.
#[test]
fn a_step_may_have_a_block() {
    let view = |step: &str| in_views(&format!("dynamic * x {{\n{step}\n}}"));
    let drawn = read(&view("a -> b {\nurl http://a.b\nproperties {\na b\n}\n}\nb -> a Back"), None).unwrap();
    assert!(drawn.scene.contains("\"text\":\"1: Uses\"") && drawn.scene.contains("\"text\":\"2: Back\""));
    assert_eq!(drawn.scene.matches("\"back\":true").count(), 1);
    says(&view("a -> b {\ncolor red\n}"), "12 Unexpected|color");
}

/// They are counted before they are made: what stands here in a few lines would be millions.
#[test]
fn limits_of_deployment_and_of_steps() {
    let node = |name: &str, what: &str, n: usize| {
        format!("deploymentNode {name} {{\n{}}}\n", format!("instanceOf {what}\n").repeat(n))
    };
    let environment = |name: &str, text: &str| format!("deploymentEnvironment {name} {{\n{text}}}\n");
    let two = |n: usize| environment("One", &node("N", "a", n)) + &environment("Two", &node("N", "a", n));
    let related = |n: usize| in_model(&format!("a = softwareSystem A\na -> a Asks\n{}", two(n)));
    // Two of them are related both ways, and a hundred nearly ten thousand times.
    let text = in_model(&format!("a = softwareSystem A\na -> a Asks\n{}", environment("E", &node("N", "a", 100))));
    assert_eq!(parse(&text).unwrap().model.relations.len(), 100 * 99 + 1);
    says(&related(500), "107 TooManyRelations|10000");
    let alone = |n: usize| in_model(&format!("a = softwareSystem A\n{}", two(n)));
    assert_eq!(parse(&alone(500)).unwrap().model.elements.len(), 1 + 2 * 501);
    says(&alone(1000), "2007 TooManyElements|2000");
    // Every line is a hundred of relationships.
    let lines: String = (0..200).map(|i| format!("a -> m r{i}\n")).collect();
    let many = format!("m = element M\na = softwareSystem A\n{}", environment("E", &(node("N", "a", 100) + &lines)));
    says(&in_model(&many), "208 TooManyRelations|10000");
    // A node may be opened again and again.
    let deep: String = (0..100).map(|i| format!("!element n{i} {{\nn{} = deploymentNode N\n}}\n", i + 1)).collect();
    says(&in_model(&environment("E", &format!("n0 = deploymentNode N\n{deep}"))), "195 TooDeep|64");

    let view = |n: usize| format!("dynamic * {{\n{}}}\n", "a -> b\n".repeat(n));
    assert!(read(&in_views(&view(2000)), None).is_ok());
    says(&in_views(&view(2001)), "2011 TooManySteps|2000");
    assert!(read(&in_views(&view(2000).repeat(5)), None).is_ok());
    says(&in_views(&view(2000).repeat(6)), "10021 TooManySteps|10000");
    let parallel = |n: usize| in_views(&format!("dynamic * {{\n{}a -> b\n{}}}", "{\n".repeat(n), "}\n".repeat(n)));
    assert!(read(&parallel(61), None).is_ok());
    says(&parallel(62), "72 TooDeep|64");
}

/// FR-6: a view that others are taken from is not in the list, whatever it says.
#[test]
fn views_that_are_filtered_are_hidden() {
    let text = in_views("systemLandscape all {\ninclude *\ndefault\nautoLayout lr\n}\nfiltered all exclude Container one\nfiltered nobody include A two\nsystemContext a three {\ninclude *\n}");
    let drawn = read(&text, None).unwrap();
    assert_eq!(drawn.views.iter().map(|v| &*v.key).collect::<Vec<_>>(), ["one", "two", "three"]);
    assert_eq!((drawn.kind, drawn.views[0].first), ("filtered", true));
    assert!(drawn.scene.contains("\"direction\":\"LR\""));
    let wrong = read(&text, Some(drawn.views[1].id)).err().unwrap();
    assert_eq!((&*wrong.code, wrong.line), ("NotABase", 16));
    assert_eq!(read(&text, Some(drawn.views[2].id)).unwrap().kind, "systemContext");
}

/// FR-5: `x.dsl#key` is one view without a list, also one that others are taken from.
#[test]
fn a_view_by_its_key() {
    let by_key = |text: &str, key: &str| {
        let which = Which { view: None, key: Some(key) };
        super::read(text, &Files::default(), false, which, |_| panic!("there is no list"))
    };
    let text = in_views("systemLandscape all \"All of it\" {\ninclude *\n}\nfiltered all exclude Container one\nsystemContext a around {\ninclude *\ntitle Near\n}\nsystemContext b {\ninclude *\ndefault\n}\ncustom other {\n}");
    for (key, kind, title) in
        [("all", "systemLandscape", ""), ("one", "filtered", ""), ("around", "systemContext", "Near")]
    {
        let drawn = by_key(&text, key).unwrap();
        assert_eq!((drawn.kind, &*drawn.title, drawn.views.len()), (kind, title, 0), "{key}");
    }
    let fails = |text: &str, key: &str| {
        let f = by_key(text, key).err().unwrap();
        assert!(f.views.is_empty() && f.message.len() < crate::diagram_wire::LARGEST_NOTE);
        format!("{} {}|{}", f.line, f.code, f.message.replace(NEXT, "|"))
    };
    assert_eq!(fails(&text, "other"), "22 NoSuchView|custom");
    assert_eq!(fails(&text, "All"), "0 NoSuchKey|All|all, one, around, other");
    assert_eq!(fails(&text, ""), "0 NoSuchKey||all, one, around, other");
    assert_eq!(fails(&in_model("person A"), "a\u{1f}b"), "0 NoKeys|a b");
    let many: String = (0..500).map(|i| format!("systemLandscape {}{i}\n", "k".repeat(1000))).collect();
    let many = fails(&in_views(&many), &"x".repeat(5000));
    assert!(many.ends_with(", …"), "{many}");
}

/// FR-23. Which of them is a link the plugin decides.
#[test]
fn addresses_of_elements_and_relationships() {
    let count = |text: &str, url: &str| {
        let scene = read(text, None).unwrap().scene;
        scene.matches(&format!("\"url\":\"{url}\"")).count()
    };
    let text = in_model("!const H https://a.b\na = softwareSystem A {\nurl ${H}/a\nw = container W\n}\nb = softwareSystem B {\nurl http://b.b\nurl \"\"\n}\nw -> b Uses {\nurl https://a.b/r\n}");
    // The relationship of the systems follows from that of the container.
    for (url, n) in [("https://a.b/a", 1), ("https://a.b/r", 1), ("http://b.b", 0)] {
        assert_eq!(count(&text, url), n, "{url}");
    }
    let live = "deploymentEnvironment Live {\ndeploymentNode N {\nurl http://n.n\ninstanceOf a\ninstanceOf a {\nurl http://i.i\n}\n}\n}";
    let text = in_views("deployment * Live {\ninclude *\n}")
        .replace("a -> b Uses", live)
        .replace("w = container W", "url http://a.a");
    for url in ["http://n.n", "http://a.a", "http://i.i"] {
        assert_eq!(count(&text, url), 1, "{url}");
    }
    let text = in_views("dynamic * x {\na -> b {\nurl http://s.s\n}\na -> b Again\n}")
        .replace("a -> b Uses", "a -> b Uses {\nurl http://r.r\n}");
    assert_eq!((count(&text, "http://s.s"), count(&text, "http://r.r")), (1, 1));
    says(&in_model("a = softwareSystem A {\nurl\n}"), "4 Expected|url <url>");
    says(&in_model("a = softwareSystem A {\nurl a b\n}"), "4 TooManyWords|url <url>");
    says(&in_model("a = softwareSystem A {\nurl a {\n}\n}"), "4 Unexpected|{");
}

/// What `!elements` and `!relationships` find gets the address, and nothing else does.
#[test]
fn addresses_of_many() {
    let urls = |text: &str| {
        let work = parse(text).unwrap();
        let model = &work.model;
        let own = |url: Option<&std::rc::Rc<str>>| url.map_or("-", |u| u).to_string();
        let elements: Vec<_> = (0..model.elements.len()).map(|e| own(model.url_of_element(e))).collect();
        let relations: Vec<_> = (0..model.relations.len()).map(|r| own(model.url_of_relation(r))).collect();
        (elements.join(" "), relations.join(" "))
    };
    let all = "a = softwareSystem A x T\nb = softwareSystem B x T\nc = softwareSystem C\n";
    let of = |text: &str| urls(&in_model(&format!("{all}{text}")));
    assert_eq!(of("!elements element.tag==T {\nurl http://t.t\n}").0, "http://t.t http://t.t -");
    assert_eq!(
        of("!elements element.tag==T {\nurl http://t.t\n}\n!element b {\nurl http://b.b\n}").0,
        "http://t.t http://b.b -"
    );
    let related = "a -> b One x F\nb -> c Two x F\nc -> a Three\n";
    let found = of(&format!("{related}!relationships relationship.tag==F {{\nurl http://f.f\n}}"));
    assert_eq!(found, ("- - -".into(), "http://f.f http://f.f -".into()));
    // One line makes two relationships with one address, and then one of them gets its own.
    let shared = "!elements element.tag==T {\nthis -> c Uses {\nurl http://two.two\n}\n}\n";
    assert_eq!(of(shared).1, "http://two.two http://two.two");
    let one = format!("{shared}!relationships \"a -> c\" {{\nurl http://one.one\n}}");
    assert_eq!(of(&one).1, "http://one.one http://two.two");
    says(&in_model(&format!("{all}!elements element.tag==T {{\nurl\n}}")), "7 Expected|url <url>");
}

/// Expressions in expressions are not read without end.
#[test]
fn long_expressions() {
    for (start, end) in [
        ("element==", "*"),
        ("relationship.source==", "a"),
        ("->", "a"),
        ("a->", "b"),
        ("element!=", "a"),
        ("relationship.source==element!=", "a -> a"),
    ] {
        let text = in_views(&format!("systemLandscape {{\ninclude \"{}{end}\"\n}}", start.repeat(20_000)));
        assert!(read(&text, None).is_err());
    }
    // Only the first two count.
    let text = in_views(&format!("systemLandscape {{\ninclude \"{}nobody\"\n}}", "element==a && ".repeat(20_000)));
    assert!(read(&text, None).is_ok());
}

/// Structurizr 5.0.3 looks for the archetype by the word after the arrow, and does not find it.
#[test]
fn many_may_have_an_arrow_of_an_archetype() {
    let archetypes = "archetypes {\ntls = -> {\ntechnology TLS\ntags Secure\n}\n}";
    let text = in_model(&format!("{archetypes}\na = person A\nb = person B\n!elements a {{\n--tls-> b Asks\n}}"));
    let model = parse(&text).unwrap().model;
    assert_eq!((&*model.relations[0].technology, &*model.own_tags(0)[1]), ("TLS", "Secure"));
}

/// A relationship of a component makes one of its container too: that of the container itself has to come first.
/// Structurizr 5.0.3 takes them in the order of a hash, so it opens such a text or not by chance: no example for expected.txt.
#[test]
fn many_are_related_from_the_outside_in() {
    let model = "log = softwareSystem Log\ns = softwareSystem S {\ndb = container Db\nc = container C {\n\
                 k = component K {\n-> db Reads\n}\n}\n}";
    for what in ["element.type==Component || element.type==Container", "->db"] {
        let text = in_model(&format!("{model}\n!elements \"{what}\" {{\n-> log Writes\n}}"));
        let model = parse(&text).unwrap_or_else(|f| panic!("{what}: {f:?}")).model;
        let written = model.relations.iter().filter(|r| &*r.description == "Writes" && r.implied_by.is_none());
        assert_eq!(written.count(), 3, "{what}");
    }
}

/// Commands for many elements at once: what they do is counted, and is done in time.
#[test]
fn limits_of_many_at_once() {
    use crate::clock::thread_time;
    let people = |n: usize| (0..n).map(|i| format!("p{i} = person P{i} \"\" T{i}\n")).collect::<String>();
    let start = thread_time();
    let tags = "tags A,B,C,D\nproperties {\na b\n}\ndescription X";
    let all = "element.type==Person && element.tag!=Old";
    let related = format!(
        "x = softwareSystem X\n!elements \"{all}\" {{\n{tags}\nthis -> x Uses\n-> x Asks {{\ntags E\n}}\n}}\n\
         !relationships \"relationship.source==element.tag==A || relationship.tag==E\" {{\ntags F\n}}"
    );
    let work = parse(&in_model(&format!("{}{related}", people(1999)))).unwrap();
    assert_eq!(work.model.relations.len(), 2 * 1999);
    assert!((0..2 * 1999).all(|r| work.model.own_tags(r).iter().any(|t| **t == *"F")));
    let took = thread_time() - start;
    assert!(took < std::time::Duration::from_secs(2), "{took:?}");

    let model = |text: &str, wanted: &str| says(&in_model(text), wanted);
    let many = |n: usize| people(2000) + "!elements * {\n" + &"tags A\n".repeat(n) + "}";
    assert!(parse(&in_model(&many(499))).is_ok());
    model(&many(500), "2503 TooManyChanges|1000000");
    let many = "!elements * {\nproperties {\na b\n}\n}\n".repeat(300);
    model(&(people(2000) + &many), "3253 TooManyChanges|1000000");
    // Every archetype has all that the one before has.
    let tags = (0..100).map(|i| format!("t{i}")).collect::<Vec<_>>().join(",");
    let chain: String = (1..1000).map(|i| format!("a{i} = a{} {{\ntags {tags}\n}}\n", i - 1)).collect();
    let chain = format!("archetypes {{\na0 = person\n{chain}}}");
    assert!(matches!(read(&in_model(&chain), None), Err(f) if f.code == "TooManyChanges" && f.fault == Fault::Limit));
    let tags = (0..1000).map(|i| format!("t{i}")).collect::<Vec<_>>().join(" ");
    let wide = format!("archetypes {{\nx = person {{\ntags {tags}\n}}\n}}\n");
    let xs: String = (0..1500).map(|i| format!("x X{i}\n")).collect();
    model(&(wide + &xs), "1008 TooManyChanges|1000000");
    model(&(people(200) + "!elements * {\nthis -> this\n}"), "204 TooManyRelations|10000");
}

/// The plugin asks `is_structurizr` whether a text is for this parser: both have to skip the same lines at the start.
#[test]
fn the_plugin_knows_the_same_texts() {
    use crate::structurizr_text::is_structurizr;
    for start in [
        "",
        "\u{feff}",
        "// a\n# b\n\n",
        "/* a */\n",
        "/* a\nb\n c */  \n",
        "!const A b\n!var C \"d\"\n",
        "!const A \\\n  b\n",
        "!const A \"\"\"\nmodel\n\"\"\"\n",
        "!identifiers flat\n!impliedRelationships true\n",
    ] {
        let text = format!("{start}Workspace {{\n}}\n");
        assert!(parse::parse(&text, &Files::default()).is_ok() && is_structurizr(&text), "{text}");
        let text = format!("{start}model {{\n}}\n");
        assert!(parse::parse(&text, &Files::default()).is_err() && !is_structurizr(&text), "{text}");
    }
}

/// `all`: what each file has in it, and what includes it, as in `Link`.
fn with_files(text: &str, all: &[(u32, &str, &str)]) -> std::result::Result<Work, Failure> {
    let texts: Vec<Arc<str>> = all.iter().map(|f| f.2.into()).collect();
    let link = |(i, f): (usize, &(u32, &str, &str))| Link { from: f.0, path: f.1.into(), to: i as u32 + 1 };
    let links: Vec<Link> = all.iter().enumerate().map(link).collect();
    parse::parse(text, &Files::new(&texts, &links, &Styling::default()))
}

/// The line in the file, the file, and the line of the text that includes it.
#[track_caller]
fn fails(text: &str, all: &[(u32, &str, &str)], says: &str, at: (u32, u32, u32)) {
    let Err(f) = with_files(text, all) else { panic!("it is right: {text}") };
    let said = if f.code.is_empty() { format!("{:?}|{}", f.fault, f.message) } else { f.code.clone() };
    assert_eq!((&*said, (f.line, f.file, f.top)), (says, at), "{text}");
}

#[test]
fn a_mistake_in_a_file_has_its_line_there() {
    let text = in_model("\n!include a\nperson C");
    fails(&text, &[], "Asked|a", (4, 0, 0));
    fails(&text, &[(0, "a", "person A\n!include b")], "Asked|b", (2, 1, 4));
    fails(&text, &[(0, "a", "person A\n!include b"), (1, "b", "\n\nwhat")], "Unexpected", (3, 2, 4));
    // After a file the lines are those of the text again.
    fails(&in_model("!include a\nwhat"), &[(0, "a", "person A\n\n\nperson B")], "Unexpected", (4, 0, 0));
    fails(&text, &[(0, "a", "person A\n!include b\nwhat"), (1, "b", "\n\n\n")], "Unexpected", (3, 1, 4));
    fails("workspace {\n!include a", &[(0, "a", "\nmodel {")], "NotClosed", (2, 1, 2));
    fails(&text, &[(0, "a", "\nperson \"\"\"\nA")], "TextNotClosed", (2, 1, 4));
    // A line that goes on ends with its file.
    fails(&text, &[(0, "a", "person \\")], "Expected", (1, 1, 4));
    // The second file of a folder.
    fails(&text, &[(0, "a", "person A\n\nperson B"), (0, "a", ""), (0, "a", "\nwhat")], "Unexpected", (2, 3, 4));
}

#[test]
fn elements_of_a_file_have_the_line_that_includes_it() {
    let files = [(0, "a", "b = person B\n!include c"), (1, "c", "\n\n\na -> b Knows")];
    let work = with_files(&in_model("a = person A\n!include a\nc = person C"), &files).unwrap();
    let lines: Vec<u32> = work.model.elements.iter().map(|e| work.places.top(e.line)).collect();
    assert_eq!((lines, work.places.top(work.model.relations[0].line)), (vec![3, 4, 5], 4));
    let texts = ["b = person B\n!script x {\n}\na -> b".into()];
    let links = [Link { from: 0, path: "a".into(), to: 1 }];
    let text = in_model("a = person A\n!include a");
    let drawn =
        super::read(&text, &Files::new(&texts, &links, &Styling::default()), false, Which::default(), |_| ()).unwrap();
    assert_eq!(drawn.warnings[0].text, "4");
    assert_eq!(drawn.scene.matches("\"line\":4").count(), 2, "{}", drawn.scene);
}

/// A view that cannot be drawn says where, in its file too.
#[test]
fn a_view_of_a_file() {
    let texts = ["\nsystemLandscape {\ninclude nobody\n}".into()];
    let links = [Link { from: 0, path: "a".into(), to: 1 }];
    let failure = super::read(
        &in_views("!include a"),
        &Files::new(&texts, &links, &Styling::default()),
        false,
        Which::default(),
        |_| (),
    )
    .err()
    .unwrap();
    assert_eq!((failure.line, failure.file, failure.top, failure.views.len()), (3, 1, 10, 1));
}

#[test]
fn files_in_files_have_a_limit() {
    let own = [(0, "a", "!include b"), (1, "b", "\n!include a"), (2, "a", "")];
    let links = [(0, "a", 1), (1, "b", 2), (2, "a", 1)].map(|(from, path, to)| Link { from, path: path.into(), to });
    let texts: Vec<Arc<str>> = own.iter().map(|f| f.2.into()).collect();
    let Err(f) = parse::parse(&in_model("!include a"), &Files::new(&texts, &links, &Styling::default())) else {
        panic!()
    };
    assert_eq!((f.fault, &*f.message, f.line, f.file, f.top), (Fault::Circle, "a", 2, 2, 3));

    let names: Vec<String> = (0..20).map(|i| i.to_string()).collect();
    let texts: Vec<String> = (1..20).map(|i| format!("!include {i}")).collect();
    let deep = |count: usize| -> Vec<(u32, &str, &str)> {
        (0..count).map(|i| (i as u32, &*names[i], if i + 1 < count { &*texts[i] } else { "" })).collect()
    };
    assert!(with_files(&in_model("!include 0"), &deep(16)).is_ok());
    fails(&in_model("!include 0"), &deep(17), "TooDeep", (1, 16, 3));

    // Each one has the next one many times.
    let many: Vec<(u32, String)> = (0..8).map(|i| (i, format!("!include {}\n", i + 1).repeat(10))).collect();
    let mut all: Vec<_> = many.iter().map(|(i, text)| (*i, &*names[*i as usize], &**text)).collect();
    all.push((8, "8", ""));
    let Err(f) = with_files(&in_model("!include 0"), &all) else { panic!() };
    assert_eq!((&*f.code, f.fault), ("TooManyIncludes", Fault::Limit));
    let large = "\n".repeat(1 << 20);
    let all = [(0, "a", &*large)];
    assert!(with_files(&in_model(&"!include a\n".repeat(10)), &all).is_ok());
    fails(&in_model(&"!include a\n".repeat(11)), &all, "TooManyIncludes", (13, 0, 0));
    fails(&in_model(&format!("!include {}", "x".repeat(1025))), &[], "TooLongText", (3, 0, 0));
}

/// Structurizr says the same of the views: own/extends*.dsl. Here are the lines.
#[test]
fn a_workspace_goes_on_with_another() {
    let base = "\n\nworkspace {\nmodel {\na = person A\nb = person B\na -> b\n}\n}";
    let text = "// x\nworkspace extends base {\nmodel {\nc = person C\nc -> a\nb = person B Again\n}\n}";
    let work = with_files(text, &[(0, "base", base)]).unwrap();
    let top = |line: u32| work.places.top(line);
    // One that is declared again stands where that is.
    assert_eq!(work.model.elements.iter().map(|e| top(e.line)).collect::<Vec<_>>(), [2, 6, 4]);
    assert_eq!(work.model.relations.iter().map(|r| top(r.line)).collect::<Vec<_>>(), [2, 5]);

    let fail = |base: &str, says: &str, at: (u32, u32, u32)| fails(text, &[(0, "base", base)], says, at);
    fail("workspace {\nwhat\n}", "Unexpected", (2, 1, 2));
    fail("\nworkspace {\nmodel {\n}", "NotClosed", (2, 1, 2));
    fail("// nothing", "NoWorkspace", (1, 1, 2));
    fail("", "NoWorkspace", (1, 1, 2));
    fail("workspace {\n}\nmodel {\n}", "Unexpected", (3, 1, 2));
    // Its braces are its own.
    fail("workspace {\n}\n}", "Unexpected", (3, 1, 2));
    fail("\u{feff} \n{\"model\": {}}", "NotSupported", (2, 0, 0));
    // After the base the lines are those of the text again.
    fails("workspace extends base {\nwhat\n}", &[(0, "base", base)], "Unexpected", (2, 0, 0));
    fails("workspace extends base {\n", &[(0, "base", base)], "NotClosed", (1, 0, 0));
    fails("workspace extends base {\n}\nworkspace {\n}", &[(0, "base", base)], "Twice", (3, 0, 0));
    fails("workspace {\n}\nworkspace extends base {\n}", &[(0, "base", base)], "Twice", (3, 0, 0));
    // A folder has several files, or it is empty: that is for the plugin to say.
    fails(text, &[(0, "base", base), (0, "base", base)], "base", (2, 0, 0));
}

/// A base of a base, with a value that both of the others use.
#[test]
fn a_base_has_a_base() {
    let far = "!const NAME Shop\nworkspace {\nmodel {\nann = person Ann\n}\n}";
    let base = "workspace extends far {\nmodel {\nbob = person Bob\nann -> bob Knows\n}\n}";
    let text = "workspace extends base {\nmodel {\nshop = softwareSystem \"${NAME}\"\nbob -> shop Uses\n}\n\
                views {\nsystemLandscape all {\ninclude *\n}\n}\n}";
    let texts = [base.into(), far.into()];
    let links = [(0, "base", 1), (1, "far", 2)].map(|(from, path, to)| Link { from, path: path.into(), to });
    let drawn = super::read(text, &Files::new(&texts, &links, &Styling::default()), false, Which::default(), |_| ());
    let scene = drawn.map_err(|f| format!("{f:?}")).unwrap().scene;
    assert!(["Ann", "Bob", "Knows", "Shop", "Uses"].iter().all(|w| scene.contains(&format!("\"{w}\""))), "{scene}");
}

/// What stands above `workspace extends` is known neither to the base nor after it.
#[test]
fn values_and_a_base() {
    let base = "workspace {\n!const OWN base\nmodel {\nperson \"${ABOVE} ${OWN}\"\n}\n}";
    let text =
        "!const ABOVE above\n!const PATH base\nworkspace extends ${PATH} {\nmodel {\nperson \"${ABOVE}-${OWN}\"\n}\n}";
    let work = with_files(text, &[(0, "base", base)]).unwrap();
    let names: Vec<&str> = work.model.elements.iter().map(|e| &*e.name).collect();
    assert_eq!(names, ["${ABOVE} base", "${ABOVE}-base"]);
}

#[test]
fn bases_and_includes_have_one_limit() {
    let names: Vec<String> = (0..20).map(|i| i.to_string()).collect();
    let deep = |count: usize, is_mixed: bool| {
        let text = |i: usize| match i {
            _ if i == count => "workspace {\nmodel {\nperson A\n}\n}".to_string(),
            // The file that is included extends the next one.
            _ if is_mixed && i % 2 == 0 => format!("!include {i}"),
            _ => format!("workspace extends {i} {{\n}}"),
        };
        let texts: Vec<String> = (0..=count).map(text).collect();
        let all: Vec<_> = (0..count).map(|i| (i as u32, &*names[i], &*texts[i + 1])).collect();
        with_files(&texts[0], &all).map(|_| ()).map_err(|f| (f.code, f.line, f.file, f.top))
    };
    for is_mixed in [false, true] {
        assert_eq!(deep(16, is_mixed), Ok(()), "{is_mixed}");
        assert_eq!(deep(17, is_mixed), Err(("TooDeep".into(), 1, 16, 1)), "{is_mixed}");
    }
    let circle = |texts: [&str; 3]| {
        let links =
            [(0, "a", 1), (1, "b", 2), (2, "a", 1)].map(|(from, path, to)| Link { from, path: path.into(), to });
        let files: Vec<Arc<str>> = texts[1..].iter().map(|t| (*t).into()).collect();
        let Err(f) = parse::parse(texts[0], &Files::new(&files, &links, &Styling::default())) else {
            panic!("{texts:?}")
        };
        assert_eq!((f.fault, &*f.message, f.file, f.top), (Fault::Circle, "a", 2, 1), "{texts:?}");
    };
    let extends = ["workspace extends a {\n}", "workspace extends b {\n}", "workspace extends a {\n}"];
    circle(extends);
    circle([extends[0], extends[1], "!include a"]);
    circle([extends[0], "!include b", extends[2]]);
    circle([extends[0], "workspace {\n!include b\n}", "!include a"]);
}

/// Every base keeps its model for its views, and tags are counted for that.
#[test]
fn a_base_with_views_is_counted() {
    let tags = "x,".repeat(400_000);
    let part = format!("softwareSystem A {{\ntags {tags}\n}}");
    let base = |views: &str| format!("workspace {{\nmodel {{\n{part}\n}}\n{views}}}");
    let next = |path: &str| format!("workspace extends {path} {{\nviews {{\nsystemLandscape {{\n}}\n}}\n}}");
    let first = base("views {\nsystemLandscape {\n}\n}\n");
    let all = [(0, "a", &*next("b")), (1, "b", &*next("c")), (2, "c", &*first)];
    fails(&next("a"), &all, "TooManyChanges", (1, 0, 0));
    assert!(with_files(&next("a"), &[(0, "a", &*base(""))]).is_ok());
}
