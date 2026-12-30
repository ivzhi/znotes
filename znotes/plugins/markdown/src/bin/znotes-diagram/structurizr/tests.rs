use super::model::Kind;
use super::parse::{parse, Work};
use super::*;
use crate::diagram_wire::ViewKind;
use std::path::Path;

const EXAMPLES: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/structurizr");

fn read(text: &str, view: Option<u64>) -> std::result::Result<Drawn, Failure> {
    super::read(text, view, |_| ())
}

fn word(text: &str) -> String {
    text.replace('\\', "\\\\").replace('\n', "\\n").replace('\t', " ")
}

/// Names of a relationship's ends and of elements in them, as in expected.txt.
fn path(work: &Work, e: usize) -> String {
    let mut names: Vec<String> = work.model.around(e).map(|e| word(&work.model.elements[e].name)).collect();
    names.reverse();
    names.join("/")
}

/// What scripts/structurizr-reference/Dump.java prints for a file.
fn dump(text: &str) -> std::result::Result<String, Failure> {
    let work = parse(text)?;
    let mut out = String::new();
    for (view, its) in views::list(&work).iter().zip(&work.views) {
        let (class, about) = match view.kind {
            ViewKind::Landscape => ("SystemLandscapeView", "System Landscape View"),
            ViewKind::Context => ("SystemContextView", "System Context View: "),
            ViewKind::Container => ("ContainerView", "Container View: "),
            ViewKind::Component => ("ComponentView", "Component View: "),
            ViewKind::Dynamic => ("DynamicView", ""),
            ViewKind::Deployment => ("DeploymentView", ""),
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
            Err(f) if ["NoSuchView", "NoViewYet", "EmptyView"].contains(&&*f.code) => continue,
            Err(f) => return Err(f),
        };
        let mut lines: Vec<String> = Vec::new();
        for e in content.elements {
            let element = &work.model.elements[e];
            let class = match element.kind {
                Kind::Custom => "CustomElement",
                Kind::Person => "Person",
                Kind::System => "SoftwareSystem",
                Kind::Container => "Container",
                Kind::Component => "Component",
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
            lines.push(format!("  E {class}\t{}\t{}\n", path(&work, e), words.map(word).join("\t")));
        }
        for r in content.relations {
            let r = &work.model.relations[r];
            let (from, to) = (path(&work, r.from), path(&work, r.to));
            lines.push(format!("  R {from}\t{to}\t{}\t{}\n", word(&r.description), word(&r.technology)));
        }
        // As in Java: by units of UTF-16.
        lines.sort_by_key(|l| l.trim_end().encode_utf16().collect::<Vec<_>>());
        out.extend(lines);
    }
    Ok(out)
}

/// The names of views that znotes does not draw are not those of Structurizr.
fn comparable(text: &str) -> String {
    let line = |l: &str| {
        let mut words: Vec<&str> = l.split('\t').collect();
        let is_drawn = ["SystemLandscapeView", "SystemContextView", "ContainerView", "ComponentView"];
        // The name of a view with a title is its title.
        if l.starts_with("VIEW") && (!words[3].is_empty() || !is_drawn.iter().any(|d| words[0].ends_with(d))) {
            words[2] = "";
        }
        words.join("\t") + "\n"
    };
    // Of those that Structurizr makes itself znotes has only what it can draw.
    text.lines().filter(|l| !l.starts_with("VIEW DeploymentView\t\t")).map(line).collect()
}

/// Structurizr itself has written expected.txt: scripts/structurizr-reference.sh.
#[test]
fn views_are_those_of_structurizr() {
    let expected = std::fs::read_to_string(Path::new(EXAMPLES).join("expected.txt")).unwrap();
    let (mut views, mut wrong) = (0, String::new());
    for file in expected.split("FILE ").skip(1) {
        let (name, wanted) = file.split_once('\n').unwrap();
        let text = std::fs::read_to_string(Path::new(EXAMPLES).join(name)).unwrap();
        let got = dump(&text).unwrap_or_else(|f| format!("ERROR {}\n", f.line));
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
        ("workspace extends other.dsl {\n}", "1 NotSupported|extends"),
        ("workspace {\n}\nworkspace {\n}", "3 Twice|workspace"),
        ("workspace {\nmodel {\n", "2 NotClosed"),
        ("workspace {\n}\n}", "3 Unexpected|}"),
        ("workspace \"\"\"\nname", "1 TextNotClosed"),
        ("workspace {\n!include x\n}", "2 NotSupported|!include"),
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
        ("archetypes {\n}", "3 NotSupported|archetypes"),
        ("!elements \"*\" {\n}", "3 NotSupported|!elements"),
        ("a = person A\nb = person B\na --x-> b", "5 NotSupported|archetypes"),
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
        ("systemLandscape x {\ninclude element.technology==Java\n}", "11 NoExpression|element.technology==Java"),
        (
            "systemLandscape x {\ninclude \"element.tag==A && element.tag==B\"\n}",
            "11 NoExpression|element.tag==A && element.tag==B",
        ),
        ("systemLandscape x {\ninclude element.type==Node\n}", "11 WrongValue|Node"),
        ("systemLandscape x {\ninclude \"->\"\n}", "11 Unexpected|->"),
        ("custom x Title {\ndiagram {\n}\n}", "10 NoSuchView|custom"),
        ("image a x {\nimage a.png\n}", "10 NoSuchView|image"),
        ("dynamic a x {\na -> b\n{\n{\nb -> a\n}\n}\n}", "10 NoViewYet|dynamic"),
        ("deployment * Live x {\ninclude *\nanimation {\nq\n}\n}", "10 NoViewYet|deployment"),
        ("filtered y include Tag x", "10 NoViewYet|filtered"),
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
    views::list(&work).iter().map(|v| (format!("{}:{}:{}", v.kind.name(), v.name, v.key), v.id)).collect()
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
    let first = |text: &str| views::list(&parse(text).unwrap()).iter().position(|v| v.first).unwrap();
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
    let styles = "styles {\nelement A {\nshape Hexagon\nbackground red\nbackground #12\ncolor \"#fff\\\"/><script>\"\n}\nlight {\nelement B {\n}\n}\n}\ntheme default\nterminology {\nperson x\n}";
    let text = in_views(&format!("systemLandscape {{\ninclude *\n}}\n{styles}"));
    let warnings = read(&text, None).unwrap().warnings;
    let warnings: Vec<_> = warnings.iter().map(|w| (&*w.code, &*w.text)).collect();
    assert_eq!(warnings, [("NoStyle", "15, 20, 25, 26"), ("NoColor", "17, 18")]);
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
    let inside = |n: usize| format!("person A\ndeploymentEnvironment E {{\n{}\n}}", deep(n));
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

/// Expressions in expressions are not read without end.
#[test]
fn long_expressions() {
    for (start, end) in
        [("element==", "*"), ("relationship.source==", "a"), ("->", "a"), ("a->", "b"), ("element!=", "a")]
    {
        let text = in_views(&format!("systemLandscape {{\ninclude \"{}{end}\"\n}}", start.repeat(20_000)));
        assert!(read(&text, None).is_err());
    }
}
