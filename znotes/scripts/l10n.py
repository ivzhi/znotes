#!/usr/bin/env python3
"""Checks the texts of the interface: every one must go through `L`, `LOwn`, `LPlural` or `LMessage`
(docs/localization.md).

  l10n.py check          what `make test` and CI run; also: the translation template is up to date and the languages that
                         come with znotes (BUNDLED) have every text
  l10n.py template       writes the translation template, plugins/lang-template/, and adds the new texts, empty, to the
                         languages that come with znotes (`make l10n`)
  l10n.py status         what is not translated, what is not confirmed and what is the same as in English, by language
  l10n.py confirm --lang CODE [--plugin ID] KEY
                         the translation was reviewed after the Russian or English text had changed
  l10n.py reword [--plugin ID] OLD NEW
                         after the English text of key OLD was corrected into NEW without a change of meaning:
                         translations made by others still find it
  l10n.py pseudo DIR     makes a language plugin for tests in DIR: every text is the English one, marked and 40% longer

Fails when a call cannot be read, a Russian or English text is empty, the values in the two texts differ, a form of
a number is missing, one English text has two Russian ones without a context, a text bypasses these calls, or a value is
not explained in l10n-values.json. A language that comes with znotes fails when a text has no translation, a translation
has no text, is empty, has other values, lacks a form of a number, or was made for another Russian or English text.
The texts that macOS takes from Info.plist (`…UsageDescription`) must be in <language>.lproj/InfoPlist.strings for Russian,
English and every language that comes with znotes.
Deliberate exceptions are in l10n-exceptions.txt, each with a reason.

Exit code: 0 clean, 1 problems found.
"""
from __future__ import annotations

import argparse
import json
import plistlib
import re
import sys
from collections import defaultdict
from dataclasses import dataclass, field, replace
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
EXCEPTIONS = Path(__file__).resolve().parent / "l10n-exceptions.txt"
# What the translators see instead of the values: section → key → what `{0}`, `{1}`… are.
VALUES = Path(__file__).resolve().parent / "l10n-values.json"
PLUGINS = ROOT / "plugins"
INFO_PLIST = ROOT / "Resources" / "Info.plist"
TEMPLATE = PLUGINS / "lang-template"
# The code and the name are what a translator replaces.
TEMPLATE_MANIFEST = {"type": "language", "language": "xx", "name": "Language name", "version": "1.0.0"}
FORMER_KEYS = ROOT / "Sources" / "ZNotesCore" / "Localization" / "FormerKeys.swift"
FORMER_JSON = re.compile(r'(static let json = #"""\n)(.*?)(\n    """#)', re.S)
APP = "znotes"
# A text of a built-in plugin written in Rust: `NAME: "ru", "en";` in `texts!`, with `// note: …` above it if needed.
RUST_TEXT = re.compile(r'((?:^[ \t]*//[^\n]*\n)*)^[ \t]*[A-Z_0-9]+:[ \t]*("(?:[^"\\\n]|\\.)*"),[ \t]*("(?:[^"\\\n]|\\.)*");', re.M)

# The functions themselves and the kit for plugins, which has no interface of its own.
SKIPPED = ("Sources/ZNotesCore/Localization/", "Sources/ZNotesPluginKit/")

# Windows shown only in the languages that come with znotes: every text there is `LOwn`.
OWN_ONLY = ("Sources/ZNotesApp/Plugins/PluginQuestions.swift",)

# Plugins that do not come with znotes: a translation of znotes does not reach them, they carry all their languages themselves.
SEPARATE_PLUGINS = {"dev.znotes.csv"}
# The languages that come with znotes besides Russian and English, in plugins/lang-<code>/. All of them must be complete.
BUNDLED = ("es", "pt-BR", "pt-PT")
# Forms whole numbers need, by CLDR.
FORMS = {"ru": {"one", "few", "many"}, "en": {"one", "other"}, **{code: {"one", "many", "other"} for code in BUNDLED}}

CYRILLIC = re.compile(r"[\u0400-\u04FF]")
WORD = re.compile(r"[^\W\d_]{2}")
# What reads as a text wherever it is: "Save", "Find next", "Size: 5", "replacing…". A single lower-case word may be an
# identifier, so it is a text only in the places below.
TEXT = re.compile(r"^\W*[A-Z][a-z]+|[^\W\d_]{2}[,:;.!?…]*\s+(?:[^\w\s]*[^\W\d_]{2}|\W*\0)|\0\s+[^\W\d_]{2}|[^\W\d_]{2}…|[^\x00-\x7F]\s+[^\W\d_]{2}")
LOG = re.compile(r"(?<!\w)NSLog\(")
PLACEHOLDER = re.compile(r"\{[0-9]+\}")
# The same in the texts of plugins in Rust, where `{}` is the value.
ANY_PLACEHOLDER = re.compile(r"\{[0-9]*\}")
CALL = re.compile(r"(?<!\w)(L|LOwn|LPlural|LMessage)\(")
DEFINITION = re.compile(r"(func|struct|class|enum)\s+$")
# Ways around the calls above: only scripts/l10n-exceptions.txt can allow them.
INTERNAL = re.compile(r"\bLText\b|\bL10n\.(?:text|plural)\b")

# Where a string becomes visible: `x.toolTip = …`, `title: …`, `showError(…)`.
PROPERTIES = "title|toolTip|messageText|informativeText|placeholderString|stringValue|prompt|message|label|headerToolTip|subtitle"
ARGUMENTS = (
    "title|withTitle|labelWithString|wrappingLabelWithString|checkboxWithTitle|radioButtonWithTitle"
    "|accessibilityDescription|actionName|undoName|tip|scope"
)
FUNCTIONS = r"setAccessibility(?:Label|Help|Title|Value|ValueDescription|RoleDescription)|setTitle|setActionName|showError|showStatus|showLabel|showMessage|notify|report|fail|sectionHeader"
# Helpers of the menus and windows that take a text first.
FUNCTIONS += "|item|submenu|entry|add|button|label|titled|applyLineOp"
VISIBLE = re.compile(rf"\.(?:{PROPERTIES})\s*=(?!=)|(?<![\w.])(?:{ARGUMENTS})\s*:|(?<!\w)(?:{FUNCTIONS})\(")


class SyntaxProblem(Exception):
    def __init__(self, pos: int, text: str):
        super().__init__(text)
        self.pos = pos


@dataclass
class Literal:
    start: int
    end: int = 0
    pieces: list[str] = field(default_factory=lambda: [""])
    values: list[str] = field(default_factory=list)

    @property
    def template(self) -> str:
        return self.pieces[0] + "".join(f"{{{i}}}{p}" for i, p in enumerate(self.pieces[1:]))

    @property
    def text(self) -> str:
        """Only what is written in the literal, without the values."""
        return "\0".join(self.pieces)


class Source:
    """Swift code split into string literals and the rest. `code` has the length of the file; the text of literals and
    comments is blanked in it, and the code inside `\\(…)` stays."""

    def __init__(self, text: str):
        self.text = text
        self.code = list(text)
        self.literals: list[Literal] = []
        self._code(0, nested=False)
        self.code = "".join(self.code)
        self.by_start = {l.start: l for l in self.literals}

    def line(self, pos: int) -> int:
        return self.text.count("\n", 0, pos) + 1

    def _blank(self, a: int, b: int) -> None:
        for i in range(a, b):
            if self.code[i] != "\n":
                self.code[i] = " "

    def _code(self, i: int, nested: bool) -> int:
        """Reads code up to the end or, inside a literal, to the `)` that closes the value. Returns its position."""
        t, depth = self.text, 0
        while i < len(t):
            if t.startswith("//", i):
                end = t.find("\n", i)
                end = len(t) if end < 0 else end
                self._blank(i, end)
                i = end
            elif t.startswith("/*", i):
                i = self._comment(i)
            elif m := re.compile(r'(#*)("""|")').match(t, i):
                i = self._literal(i, len(m[1]), m[2])
            else:
                if nested:
                    if t[i] == "(":
                        depth += 1
                    elif t[i] == ")":
                        if depth == 0:
                            return i
                        depth -= 1
                i += 1
        if nested:
            raise SyntaxProblem(i - 1, "a value in a string is not closed")
        return i

    def _comment(self, start: int) -> int:
        i, depth = start, 0
        while True:
            m = re.compile(r"/\*|\*/").search(self.text, i)
            if not m:
                raise SyntaxProblem(start, "a comment is not closed")
            depth += 1 if m[0] == "/*" else -1
            i = m.end()
            if depth == 0:
                self._blank(start, i)
                return i

    def _literal(self, start: int, hashes: int, quote: str) -> int:
        t = self.text
        lit = Literal(start)
        self.literals.append(lit)
        i = blank = start + hashes + len(quote)
        self._blank(start, i)
        close, escape = quote + "#" * hashes, "\\" + "#" * hashes
        while not t.startswith(close, i):
            if i >= len(t) or (t[i] == "\n" and quote == '"'):
                raise SyntaxProblem(start, "a string is not closed")
            if not t.startswith(escape, i):
                lit.pieces[-1] += t[i]
                i += 1
                continue
            i += len(escape)
            if t[i] == "(":
                self._blank(blank, i + 1)
                end = self._code(i + 1, nested=True)
                lit.values.append(" ".join(t[i + 1 : end].split()))
                lit.pieces.append("")
                i = blank = end + 1
                self.code[end] = " "
            elif m := re.compile(r"u\{([0-9a-fA-F]+)\}").match(t, i):
                lit.pieces[-1] += chr(int(m[1], 16))
                i = m.end()
            elif quote == '"""' and (m := re.compile(r"[ \t]*\n").match(t, i)):
                lit.pieces[-1] += "\1"  # the line goes on in the next one
                i = m.end()
            else:
                lit.pieces[-1] += {"n": "\n", "t": "\t", "r": "\r", "0": "\0"}.get(t[i], t[i])
                i += 1
        if quote == '"""':
            self._unindent(lit, t[t.rfind("\n", 0, i) + 1 : i])
        lit.end = i + len(close)
        self._blank(blank, lit.end)
        return lit.end

    @staticmethod
    def _unindent(lit: Literal, indent: str) -> None:
        lit.pieces = [re.sub(rf"([\n\1]){re.escape(indent)}", r"\1", p) for p in lit.pieces]
        lit.pieces[0] = lit.pieces[0].split("\n", 1)[1] if "\n" in lit.pieces[0] else lit.pieces[0]
        lit.pieces[-1] = lit.pieces[-1].rsplit("\n", 1)[0]
        lit.pieces = [p.replace("\1", "") for p in lit.pieces]

    def expression_end(self, i: int) -> int:
        """End of the expression that starts here: a comma, a closing bracket or the end of a line that does not go on."""
        depth = 0
        while i < len(self.code):
            if lit := self.by_start.get(i):
                i = lit.end
                continue
            c = self.code[i]
            if c in "([{":
                depth += 1
            elif c in ")]}":
                if depth == 0:
                    return i
                depth -= 1
            elif depth == 0 and c in ",;":
                return i
            elif depth == 0 and c == "\n" and self.code[: i].rstrip(" ")[-1:] not in "=+?:(&|":
                if not re.compile(r"\s*(?:[?:+.&|])").match(self.code, i):
                    return i
            i += 1
        return i

    def arguments(self, i: int) -> tuple[list[tuple[str | None, int, int]], int]:
        """Arguments of a call from the position after `(`: label, start, end. And the position after `)`."""
        out = []
        while True:
            while i < len(self.code) and self.code[i].isspace() and i not in self.by_start:
                i += 1
            if i >= len(self.code):
                raise SyntaxProblem(i - 1, "the call is not closed")
            if self.code[i] in ")]" and i not in self.by_start:
                return out, i + 1
            label = None
            if i not in self.by_start and (m := re.compile(r"(\.?\w+)\s*:\s*").match(self.code, i)):
                # Spaces after the label may be the blanked start of a literal.
                label = m[1]
                i = self.code.index(":", m.end(1)) + 1
                while self.code[i].isspace() and i not in self.by_start:
                    i += 1
            end = i
            while True:
                end = self.expression_end(end)
                if end < len(self.code) and self.code[end] not in ",)]":
                    end += 1
                    continue
                break
            out.append((label, i, end))
            i = end + 1 if end < len(self.code) and self.code[end] == "," else end

    def only_literal(self, start: int, end: int) -> Literal | None:
        lit = self.by_start.get(start)
        return lit if lit and not self.code[lit.end : end].strip() else None


@dataclass
class Label:
    """One text of the interface: `ru` and `en` are templates, or forms by category."""

    key: str
    ru: str | dict[str, str]
    en: str | dict[str, str]
    note: str | None
    place: str
    values: list[str] = field(default_factory=list)  # what the placeholders are, see `describe`
    own: bool = False  # only in `LOwn`: an installed translation cannot change it, so the template does not have it

    @property
    def placeholders(self) -> list[str]:
        return sorted(set(ANY_PLACEHOLDER.findall(self.key)))


class Checker:
    def __init__(self, exceptions: list[tuple[str, str]] = ()):
        self.problems: list[str] = []
        self.labels: list[Label] = []
        self.exceptions = {e: 0 for e in exceptions}

    def problem(self, place: str, text: str) -> None:
        self.problems.append(f"{place}: {text}")

    def allowed(self, path: str, text: str) -> bool:
        text = text.replace("\n", "\\n").strip()
        found = [e for e in self.exceptions if e[0] in ("*", path) and e[1] in ("*", text)]
        for e in found:
            self.exceptions[e] += 1
        return bool(found)

    def file(self, path: str, text: str) -> None:
        try:
            source = Source(text)
        except SyntaxProblem as e:
            line = text.count("\n", 0, e.pos) + 1
            self.problem(f"{path}:{line}", str(e))
            return
        spans: list[tuple[int, int]] = []
        for m in CALL.finditer(source.code):
            if DEFINITION.search(source.code[max(0, m.start() - 10) : m.start()]):
                continue
            place = f"{path}:{source.line(m.start())}"
            if path in OWN_ONLY and m[1] != "LOwn":
                self.problem(place, f"{m[1]}: the texts of this file must be LOwn")
            try:
                args, end = source.arguments(m.end())
            except SyntaxProblem as e:
                self.problem(place, f"{m[1]}: {e}")
                continue
            known = len(self.problems)
            texts = self.call(source, m[1], args, place)
            # One problem is enough for a call that cannot be read.
            spans += texts if texts or len(self.problems) == known else [(m.end(), end)]
        self.bypasses(source, path, spans)

    # Calls

    def call(self, source: Source, name: str, args: list, place: str) -> list[tuple[int, int]]:
        """Checks one call. Returns the literals that are texts, so they are not reported as bypassing it."""
        if name == "LMessage" and [a[0] for a in args] == ["verbatim"]:
            return []
        hints: list[tuple[int, int]] = []
        positional = [a for a in args if a[0] is None]
        labelled = {a[0]: a for a in args if a[0] is not None}
        extra: dict[str, str | None] = {}
        for label in ("context", "note"):
            if label in labelled:
                _, a, b = labelled.pop(label)
                lit = source.only_literal(a, b)
                if not lit or lit.values:
                    self.problem(place, f"{name}: {label} must be a plain string")
                    return []
                extra[label] = lit.template
                hints.append((lit.start, lit.end))
        if name == "LPlural":
            return hints + self.plural(source, positional, labelled, extra, place)
        literals = [source.only_literal(a, b) for _, a, b in positional]
        if len(literals) != 2 or None in literals or labelled:
            self.problem(place, f"{name}: cannot read the call, it needs two string literals: Russian and English")
            return []
        ru, en = literals
        self.pair(ru, en, place)
        key = f"@{extra['context']}:{en.template}" if extra.get("context") else en.template
        self.labels.append(Label(key, self.renumber(ru, en), en.template, extra.get("note"), place, own=name == "LOwn"))
        return hints + [(l.start, l.end) for l in literals]

    def plural(self, source: Source, positional: list, labelled: dict, extra: dict, place: str) -> list[tuple[int, int]]:
        if len(positional) != 1 or set(labelled) != {"ru", "en"} or extra.get("context"):
            self.problem(place, "LPlural: cannot read the call, it needs a number, ru: and en:")
            return []
        forms: dict[str, dict[str, Literal]] = {}
        for lang, (_, a, b) in labelled.items():
            forms[lang] = {}
            items = source.arguments(a + 1)[0] if source.code[a] == "[" else [(None, a, b)]
            for category, x, y in items:
                lit = source.only_literal(x, y)
                if not lit or not category:
                    self.problem(place, f"LPlural: cannot read the forms of {lang}")
                    return []
                forms[lang][category.lstrip(".")] = lit
            if missing := FORMS[lang] - set(forms[lang]):
                self.problem(place, f"{lang}: no form {', '.join(sorted(missing))}")
            if unused := set(forms[lang]) - FORMS[lang]:
                self.problem(place, f"{lang}: the form {', '.join(sorted(unused))} is never used")
        spans = [(l.start, l.end) for f in forms.values() for l in f.values()]
        other = forms["en"].get("other")
        if not other:
            return spans
        for lang, by_category in forms.items():
            for lit in by_category.values():
                self.pair(lit if lang == "ru" else other, lit if lang == "en" else other, place)
        self.labels.append(Label(
            other.template, {c: self.renumber(l, other) for c, l in forms["ru"].items()},
            {c: self.renumber(l, other) for c, l in forms["en"].items()}, extra.get("note"), place))
        return spans

    @staticmethod
    def renumber(lit: Literal, en: Literal) -> str:
        """The template with the numbers the values have in English."""
        left = list(enumerate(en.values))
        out = lit.pieces[0]
        for value, piece in zip(lit.values, lit.pieces[1:]):
            found = next((x for x in left if x[1] == value), None)
            if found:
                left.remove(found)
            out += f"{{{found[0] if found else '?'}}}{piece}"
        return out

    def pair(self, ru: Literal, en: Literal, place: str) -> None:
        for lang, lit in (("ru", ru), ("en", en)):
            if not lit.template.strip():
                self.problem(place, f"{lang}: the text is empty")
            if any(PLACEHOLDER.search(p) for p in lit.pieces):
                self.problem(place, f"{lang}: “{lit.template}” has a number in braces, which means a value")
        if CYRILLIC.search(en.text):
            self.problem(place, f"en: “{en.template}” has Russian letters")
        if sorted(ru.values) != sorted(en.values):
            self.problem(place, f"the values differ: ru has {ru.values}, en has {en.values}")

    # Texts that bypass the calls

    def bypasses(self, source: Source, path: str, texts: list[tuple[int, int]]) -> None:
        def inside(lit: Literal) -> bool:
            return any(a <= lit.start and lit.end <= b for a, b in texts)

        found: dict[int, tuple[str, str]] = {}
        for lit in source.literals:
            if CYRILLIC.search(lit.text) and not inside(lit):
                found[lit.start] = (lit.template, "a Russian text bypasses L")
        logs = [(m.end(), source.arguments(m.end())[1]) for m in LOG.finditer(source.code)]
        for lit in source.literals:
            if TEXT.search(lit.text) and not inside(lit) and not any(a <= lit.start < b for a, b in logs):
                found.setdefault(lit.start, (lit.template, "a text bypasses L"))
        for m in VISIBLE.finditer(source.code):
            end = source.expression_end(m.end())
            for lit in source.literals:
                if m.end() <= lit.start < end and WORD.search(lit.text) and not inside(lit) and not self.is_nested(source, m.end(), lit):
                    found.setdefault(lit.start, (lit.template, "a visible text bypasses L"))
        for m in INTERNAL.finditer(source.code):
            found.setdefault(m.start(), (m[0], "only L, LOwn, LPlural and LMessage make texts, not"))
        for pos, (text, why) in sorted(found.items()):
            if not self.allowed(path, text):
                self.problem(f"{path}:{source.line(pos)}", f"{why}: “{text}”")

    @staticmethod
    def is_nested(source: Source, start: int, lit: Literal) -> bool:
        """The literal belongs to a call or an index inside the expression, such as `f(format: "…")` or `names["…"]`."""
        depth, i = [], start
        while i < lit.start:
            if inner := source.by_start.get(i):
                if inner.end <= lit.start:
                    i = inner.end
                    continue
                return True  # inside a value of another literal
            c = source.code[i]
            if c in "([{":
                before = source.code[start:i].rstrip()
                depth.append(c != "(" or bool(before) and (before[-1].isalnum() or before[-1] in "_)]"))
            elif c in ")]}" and depth:
                depth.pop()
            i += 1
        return any(depth)

    # The whole set

    def finish(self) -> None:
        by_key: dict[str, list[Label]] = defaultdict(list)
        for label in self.labels:
            by_key[label.key].append(label)
        for key, same in by_key.items():
            first = same[0]
            for other in same[1:]:
                if (other.ru, other.en) != (first.ru, first.en):
                    self.problem(other.place, f"“{key}” has another Russian text at {first.place}; add a context: to one of them")
        for (path, text), used in self.exceptions.items():
            if not used:
                self.problem(EXCEPTIONS.name, f"the exception is not needed: {path} | {text}")


def read_exceptions(text: str) -> list[tuple[str, str]]:
    out = []
    for line in text.splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        parts = [p.strip() for p in line.split(" | ")]
        if len(parts) != 3 or not all(parts):
            raise SystemExit(f"{EXCEPTIONS.name}: need “file | text | reason”: {line}")
        out.append((parts[0], parts[1]))
    return out


def read_sources() -> Checker:
    checker = Checker(read_exceptions(EXCEPTIONS.read_text(encoding="utf-8")))
    for file in sorted((ROOT / "Sources").rglob("*.swift")):
        path = file.relative_to(ROOT).as_posix()
        if not path.startswith(SKIPPED):
            checker.file(path, file.read_text(encoding="utf-8"))
    checker.finish()
    return checker


def rust_texts(source: str, place: str, problems: list[str]) -> list[Label]:
    """The `texts!` of a plugin."""
    block = re.search(r"^texts! \{\n(.*?)^\}", source, re.S | re.M)
    if not block:
        problems.append(f"{place}: no texts! block")
        return []
    out = []
    for m in RUST_TEXT.finditer(block[1]):
        ru, en = (json.loads(m[i]) for i in (2, 3))
        note = " ".join(re.findall(r"// note: *(.*)", m[1])) or None
        out.append(Label(en, ru, en, note, place))
    if rest := RUST_TEXT.sub("", block[1]).strip():
        problems.append(f"{place}: cannot read the texts: {rest.splitlines()[0]}")
    return out


def manifest_texts(manifest: dict, place: str, problems: list[str]) -> list[Label]:
    """Texts of plugin.json by languages; a single string is the same in every language."""
    texts = [manifest.get("name"), manifest.get("description")] + [s.get("title") for s in manifest.get("settings", [])]
    out = []
    for text in texts:
        if not isinstance(text, dict):
            continue
        if not text.get("ru") or not text.get("en"):
            problems.append(f"{place}: a text needs ru and en: {text}")
            continue
        out.append(Label(text["en"], text["ru"], text["en"], None, place))
    return out


def plugin_labels(plugins: Path, problems: list[str]) -> dict[str, list[Label]]:
    """Texts of the plugins that come with znotes, by plugin id."""
    out = {}
    for file in sorted(plugins.glob("*/plugin.json")):
        manifest = json.loads(file.read_text(encoding="utf-8"))
        if manifest.get("type") == "language" or manifest["id"] in SEPARATE_PLUGINS:
            continue
        folder = file.parent
        place = folder.relative_to(plugins.parent).as_posix()
        labels = manifest_texts(manifest, f"{place}/plugin.json", problems)
        strings = folder / "src" / "strings.rs"
        labels += rust_texts(strings.read_text(encoding="utf-8"), f"{place}/src/strings.rs", problems)
        for source in sorted((folder / "src").rglob("*.rs")):
            if source != strings and re.search(r"\.text\(\s*&\[", source.read_text(encoding="utf-8")):
                problems.append(f"{source.relative_to(plugins.parent).as_posix()}: texts belong to texts! in strings.rs")
        out[manifest["id"]] = labels
    return out


def sections(labels: list[Label], plugins: dict[str, list[Label]]) -> dict[str, dict[str, Label]]:
    """Section of strings.json → key → text. Of equal keys the one with a note tells more; `own` if all of them are."""
    out = {}
    for name, texts in [(APP, labels), *plugins.items()]:
        by_key: dict[str, Label] = {}
        for label in texts:
            if label.key not in by_key or (label.note and not by_key[label.key].note):
                by_key[label.key] = label
        shared = {label.key for label in texts if not label.own}
        by_key = {key: replace(label, own=key not in shared) for key, label in by_key.items()}
        out[name] = dict(sorted(by_key.items()))
    return out


def describe(texts: dict[str, dict[str, Label]], table: dict[str, dict[str, list[str]]]) -> list[str]:
    """Gives the texts the explanations of their values. Returns what is not explained or not needed."""
    out = []
    for section, labels in texts.items():
        for key, label in labels.items():
            label.values = table.get(section, {}).get(key, [])
            if len(label.values) != len(label.placeholders) or not all(v.strip() for v in label.values):
                out.append(f"{label.place}: say in {VALUES.name} what {', '.join(label.placeholders) or 'no value'} is in “{key}” ({section})")
    for section, keys in table.items():
        out += [f"{VALUES.name}: there is no text “{key}” in {section}" for key in keys if key not in texts.get(section, {})]
    return out


def template(texts: dict[str, dict[str, Label]]) -> dict:
    """strings.json of the translation template: every text an installed translation can change, not translated yet."""
    def entry(label: Label) -> dict:
        out: dict = {"ru": label.ru, "en": label.en}
        if label.note:
            out["note"] = label.note
        if label.values:
            out["values"] = dict(zip(label.placeholders, label.values))
        if isinstance(label.en, dict):
            out["forms"] = {c: "" for c in label.en}
        else:
            out["text"] = ""
        return out

    return {"format": 1, "strings": {name: {k: entry(l) for k, l in keys.items() if not l.own} for name, keys in texts.items()}}


def dumps(content: dict) -> str:
    return json.dumps(content, ensure_ascii=False, indent=2) + "\n"


# Languages that come with znotes


def translation_problems(code: str, entry: object, label: Label) -> list[str]:
    """Why znotes cannot show the translation."""
    def text_problem(text: object, which: str = "") -> list[str]:
        if not isinstance(text, str) or not text.strip():
            return [f"not translated{which}"]
        # How often a value stands in the text is up to the translator; `{}` has no number and stands once.
        if set(PLACEHOLDER.findall(text)) != set(PLACEHOLDER.findall(label.key)) or text.count("{}") != label.key.count("{}"):
            return [f"other values than in English{which}: “{text}”"]
        return []

    if not isinstance(entry, dict):
        return ["cannot read the translation"]
    if not isinstance(label.en, dict):
        return ["needs text, not forms"] if "forms" in entry else text_problem(entry.get("text"))
    forms = entry.get("forms")
    if not isinstance(forms, dict) or "text" in entry:
        return ["needs forms, not text"]
    out = [f"no form {c}" for c in sorted(FORMS[code] - set(forms))] + [f"the form {c} is never used" for c in sorted(set(forms) - FORMS[code])]
    for category in sorted(FORMS[code] & set(forms)):
        out += text_problem(forms[category], f" (form {category})")
    return out


def source_of(label: Label) -> dict:
    """The texts a translation is made for. The key has the English one, but only one form of a number."""
    return {"ru": dict(label.ru), "en": dict(label.en)} if isinstance(label.en, dict) else {"ru": label.ru}


def is_confirmed(entry: dict, label: Label) -> bool:
    return {k: entry.get(k) for k in ("ru", "en") if k in entry} == source_of(label)


@dataclass
class Status:
    """A translation against the texts of znotes: (section, key, why)."""

    bad: list[tuple[str, str, str]] = field(default_factory=list)
    unconfirmed: list[tuple[str, str, str]] = field(default_factory=list)
    extra: list[tuple[str, str, str]] = field(default_factory=list)


def language_status(code: str, strings: dict[str, dict], texts: dict[str, dict[str, Label]]) -> Status:
    out = Status()
    for section, labels in texts.items():
        have = strings.get(section, {})
        for key, label in labels.items():
            if key not in have:
                out.bad.append((section, key, f"no translation of the text at {label.place}"))
            elif problems := translation_problems(code, have[key], label):
                out.bad += [(section, key, p) for p in problems]
            elif not is_confirmed(have[key], label):
                out.unconfirmed.append((section, key, f"the text at {label.place} has changed since it was translated"))
    for section, entries in strings.items():
        out.extra += [(section, key, "a translation of a text that does not exist") for key in entries if key not in texts.get(section, {})]
    return out


def same_as_english(strings: dict[str, dict], texts: dict[str, dict[str, Label]]) -> list[tuple[str, str]]:
    """Translations equal to the English text: `Terminal`, or a text that was copied and never translated."""
    out = []
    for section, labels in texts.items():
        for key, label in labels.items():
            entry = strings.get(section, {}).get(key, {})
            forms = entry.get("forms") or {"other": entry.get("text")}
            english = set(label.en.values()) if isinstance(label.en, dict) else {label.en}
            if any(WORD.search(ANY_PLACEHOLDER.sub("", text or "")) and text in english for text in forms.values()):
                out.append((section, key))
    return out


def language_problems(code: str, strings: dict[str, dict], texts: dict[str, dict[str, Label]]) -> list[str]:
    status = language_status(code, strings, texts)
    hint = f"; review the translation and run: l10n.py confirm --lang {code} [--plugin ID] KEY"
    return ([f"{code}: “{key}” ({section}): {why}" for section, key, why in status.bad + status.extra]
            + [f"{code}: “{key}” ({section}): {why}{hint}" for section, key, why in status.unconfirmed])


def with_new_texts(code: str, strings: dict[str, dict], texts: dict[str, dict[str, Label]]) -> dict[str, dict]:
    """The same translations and an empty one for every text that has none, sorted."""
    def empty(label: Label) -> dict:
        target = {"forms": {c: "" for c in sorted(FORMS[code])}} if isinstance(label.en, dict) else {"text": ""}
        return {**source_of(label), **target}

    out = {}
    for section in [*texts, *(s for s in strings if s not in texts)]:
        entries = {k: empty(l) for k, l in texts.get(section, {}).items()} | strings.get(section, {})
        out[section] = dict(sorted(entries.items()))
    return out


def confirm(strings: dict[str, dict], texts: dict[str, dict[str, Label]], code: str, section: str, key: str) -> None:
    """Marks the translation as made for the texts of today."""
    label = texts.get(section, {}).get(key)
    if not label:
        raise ValueError(f"no text “{key}” in {section}")
    entry = strings.get(section, {}).get(key)
    if entry is None:
        raise ValueError(f"{code}: “{key}” has no translation")
    if problems := translation_problems(code, entry, label):
        raise ValueError(f"{code}: “{key}”: {problems[0]}")
    target = "forms" if "forms" in entry else "text"
    strings[section][key] = {**source_of(label), target: entry[target]}


def language_folder(code: str) -> Path:
    return PLUGINS / f"lang-{code.lower()}"


def read_language(code: str) -> dict[str, dict]:
    file = language_folder(code) / "strings.json"
    return json.loads(file.read_text(encoding="utf-8"))["strings"] if file.exists() else {}


def write_language(code: str, strings: dict[str, dict]) -> None:
    (language_folder(code) / "strings.json").write_text(dumps({"format": 1, "strings": strings}), encoding="utf-8")


def bundled_problems(texts: dict[str, dict[str, Label]]) -> list[str]:
    out = []
    for code in BUNDLED:
        folder = language_folder(code)
        place = folder.relative_to(ROOT).as_posix()
        try:
            manifest = json.loads((folder / "plugin.json").read_text(encoding="utf-8"))
            strings = read_language(code)
        except (OSError, ValueError, KeyError) as e:
            out.append(f"{code}: cannot read {place}: {e!r}")
            continue
        wanted = {"type": "language", "id": f"dev.znotes.lang.{code.lower()}", "language": code}
        out += [f"{code}: {place}/plugin.json: {k} must be “{v}”" for k, v in wanted.items() if manifest.get(k) != v]
        problems = language_problems(code, strings, texts)
        # Also finds a key that is there twice.
        if not problems and (folder / "strings.json").read_text(encoding="utf-8") != dumps({"format": 1, "strings": with_new_texts(code, strings, texts)}):
            problems = [f"{code}: {place}/strings.json is not in the usual order, run `make l10n`"]
        out += problems
    folders = {f.name for f in PLUGINS.glob("lang-*")} - {TEMPLATE.name} - {language_folder(c).name for c in BUNDLED}
    out += [f"plugins/{name}: the language is not in BUNDLED of l10n.py" for name in sorted(folders)]
    declared = plistlib.loads(INFO_PLIST.read_bytes())["CFBundleLocalizations"]
    if declared != ["ru", "en", *BUNDLED]:
        out.append(f"{INFO_PLIST.name}: CFBundleLocalizations is {declared}, znotes has {['ru', 'en', *BUNDLED]}")
    return out


def info_plist_problems(resources: Path) -> list[str]:
    """Texts that macOS shows itself and takes from the files of the app, not from `L`."""
    info = plistlib.loads((resources / "Info.plist").read_bytes())
    english = {k: v for k, v in info.items() if k.endswith("UsageDescription")}
    out = []
    for code in ("ru", "en", *BUNDLED):
        place = f"{code}.lproj/InfoPlist.strings"
        try:
            have = plistlib.loads((resources / place).read_bytes())
        except Exception as e:  # plistlib raises errors of its XML parser too
            out.append(f"{code}: cannot read Resources/{place}: {e!r}")
            continue
        out += [f"{code}: Resources/{place}: no translation of {k}" for k in english
                if not isinstance(have.get(k), str) or not have[k].strip()]
        out += [f"{code}: Resources/{place}: {k} is not in Info.plist" for k in have if k not in english]
        if code == "en":
            out += [f"en: Resources/{place}: {k} differs from Info.plist" for k, v in english.items() if k in have and have[k] != v]
    return out


def read_former(source: str) -> dict[str, dict[str, list[str]]]:
    return json.loads(FORMER_JSON.search(source)[2])


def write_former(source: str, table: dict) -> str:
    body = json.dumps(table, ensure_ascii=False, indent=2, sort_keys=True)
    body = "\n".join("    " + line for line in body.splitlines())
    return FORMER_JSON.sub(lambda m: m[1] + body + m[3], source)


def former_problems(table: dict, texts: dict[str, dict[str, Label]]) -> list[str]:
    out = []
    for section, keys in table.items():
        for now, before in keys.items():
            if now not in texts.get(section, {}):
                out.append(f"{FORMER_KEYS.name}: there is no text “{now}” in {section} any more; "
                           "move its former keys to the new one with reword, or remove them")
                continue
            for old in before:
                if set(PLACEHOLDER.findall(old)) != set(PLACEHOLDER.findall(now)):
                    out.append(f"{FORMER_KEYS.name}: “{old}” and “{now}” have different values")
    return out


def reword(table: dict, texts: dict[str, dict[str, Label]], section: str, old: str, new: str) -> dict:
    """The table with `old` as a former key of `new`, together with the former keys `old` had."""
    keys = texts.get(section)
    if keys is None:
        raise ValueError(f"no plugin {section}")
    if new not in keys:
        raise ValueError(f"no text “{new}” in {section}: change the code first")
    if old == new:
        raise ValueError("the keys are equal")
    if set(PLACEHOLDER.findall(old)) != set(PLACEHOLDER.findall(new)):
        raise ValueError("the values differ: this is another text")
    former = {k: list(v) for k, v in table.get(section, {}).items()}
    # A key that is still in use keeps its own former keys.
    earlier = former.get(old, []) if old in keys else former.pop(old, [])
    former[new] = [k for k in dict.fromkeys([old, *earlier, *former.get(new, [])]) if k != new]
    return {**table, section: former}


def read_texts() -> tuple[dict[str, dict[str, Label]], list[str]]:
    checker = read_sources()
    problems = checker.problems
    texts = sections(checker.labels, plugin_labels(PLUGINS, problems))
    if not problems:
        problems += describe(texts, json.loads(VALUES.read_text(encoding="utf-8")))
    return texts, problems


def template_files(texts: dict[str, dict[str, Label]]) -> dict[Path, str]:
    return {TEMPLATE / "plugin.json": dumps(TEMPLATE_MANIFEST), TEMPLATE / "strings.json": dumps(template(texts))}


def template_problems(texts: dict[str, dict[str, Label]]) -> list[str]:
    """What the template in the repository lacks, has on top or says differently."""
    out = []
    for path, wanted in template_files(texts).items():
        have = path.read_text(encoding="utf-8") if path.exists() else ""
        if have == wanted:
            continue
        different = []
        if path.name == "strings.json":
            try:
                old, new = (json.loads(t or "{}").get("strings", {}) for t in (have, wanted))
                different = [f"{s}: {k}" for s in sorted(set(old) | set(new))
                             for k in sorted(set(old.get(s, {})) | set(new.get(s, {})))
                             if old.get(s, {}).get(k) != new.get(s, {}).get(k)]
            except json.JSONDecodeError:
                pass
        which = "".join(f"\n  {k}" for k in different[:10])
        out.append(f"{path.relative_to(ROOT).as_posix()}: the translation template is behind the code, run `make l10n`{which}")
    return out


def report(problems: list[str]) -> int:
    for p in problems:
        print(f"l10n: {p}", file=sys.stderr)
    if problems:
        print(f"l10n: {len(problems)} problem(s), see docs/localization.md", file=sys.stderr)
    return 1 if problems else 0


def check() -> int:
    texts, problems = read_texts()
    if not problems:
        problems += former_problems(read_former(FORMER_KEYS.read_text(encoding="utf-8")), texts)
        problems += template_problems(texts)
        problems += bundled_problems(texts)
        problems += info_plist_problems(INFO_PLIST.parent)
    if problems:
        return report(problems)
    print(f"l10n: {sum(map(len, texts.values()))} texts in {', '.join(['ru', 'en', *BUNDLED])}, no problems")
    return 0


def write_template() -> int:
    texts, problems = read_texts()
    if problems:
        return report(problems)
    TEMPLATE.mkdir(parents=True, exist_ok=True)
    for path, content in template_files(texts).items():
        path.write_text(content, encoding="utf-8")
    for code in BUNDLED:
        write_language(code, with_new_texts(code, read_language(code), texts))
    return 0


def print_status() -> int:
    texts, problems = read_texts()
    if problems:
        return report(problems)
    for code in BUNDLED:
        status = language_status(code, read_language(code), texts)
        print(f"{code}: {sum(map(len, texts.values()))} texts")
        for title, found in (("not translated", status.bad), ("not confirmed", status.unconfirmed), ("not needed", status.extra)):
            print(f"  {title}: {len({f[:2] for f in found})}")
            for section, key, why in found:
                print(f"    “{key}” ({section}): {why}")
        same = same_as_english(read_language(code), texts)
        print(f"  the same as in English, not an error: {len(same)}")
        for section, key in same:
            print(f"    “{key}” ({section})")
    return 0


def run_confirm(code: str, section: str, key: str) -> int:
    texts, problems = read_texts()
    if problems:
        return report(problems)
    strings = read_language(code)
    try:
        confirm(strings, texts, code, section, key)
    except ValueError as e:
        print(f"l10n: {e}", file=sys.stderr)
        return 1
    write_language(code, strings)
    return 0


def is_known(old: str, section: str, before: dict, table: dict) -> bool:
    """The key was in the template or is a former key already."""
    former = table.get(section, {})
    return old in before.get(section, {}) or old in former or any(old in keys for keys in former.values())


def run_reword(section: str, old: str, new: str) -> int:
    texts, problems = read_texts()
    if problems:
        return report(problems)
    source = FORMER_KEYS.read_text(encoding="utf-8")
    table = read_former(source)
    # The template still has the texts as they were before the correction.
    template_file = TEMPLATE / "strings.json"
    before = json.loads(template_file.read_text(encoding="utf-8"))["strings"] if template_file.exists() else {}
    known = is_known(old, section, before, table)
    try:
        table = reword(table, texts, section, old, new)
    except ValueError as e:
        print(f"l10n: {e}", file=sys.stderr)
        return 1
    if not known:
        print(f"l10n: warning: the translation template had no text “{old}” in {section}. If the key has a typo, translations "
              f"made by others are lost: correct it in {FORMER_KEYS.name}. If `make l10n` was run before, check the key.", file=sys.stderr)
    FORMER_KEYS.write_text(write_former(source, table), encoding="utf-8")
    return write_template()


# A code of no language: znotes does not take English or Russian from a plugin.
PSEUDO = "qps-Ploc"


def marked(text: str) -> str:
    return "⟦" + text + "~" * (len(PLACEHOLDER.sub("", text)) * 2 // 5 + 1) + "⟧"


def pseudo(texts: dict[str, dict[str, Label]]) -> dict:
    """strings.json where a text that did not come from it is seen at once: it has no mark."""
    content = template(texts)
    for keys in content["strings"].values():
        for entry in keys.values():
            if "forms" in entry:
                entry["forms"] = {c: marked(t) for c, t in entry["en"].items()}
            else:
                entry["text"] = marked(entry["en"])
    return content


def write_pseudo(folder: Path) -> int:
    folder.mkdir(parents=True, exist_ok=True)
    # The forms of a number are the English ones.
    manifest = {"type": "language", "language": PSEUDO, "name": marked("Pseudo"), "version": "1.0.0"}
    for name, content in (("plugin.json", manifest), ("strings.json", pseudo(read_texts()[0]))):
        (folder / name).write_text(dumps(content), encoding="utf-8")
    return 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("check")
    commands.add_parser("template")
    commands.add_parser("status")
    confirmed = commands.add_parser("confirm")
    confirmed.add_argument("--lang", required=True, choices=BUNDLED)
    confirmed.add_argument("--plugin", default=APP)
    confirmed.add_argument("key")
    commands.add_parser("pseudo").add_argument("folder", type=Path)
    renamed = commands.add_parser("reword")
    renamed.add_argument("--plugin", default=APP)
    renamed.add_argument("old")
    renamed.add_argument("new")
    args = parser.parse_args()
    if args.command == "pseudo":
        sys.exit(write_pseudo(args.folder))
    if args.command == "status":
        sys.exit(print_status())
    if args.command == "confirm":
        sys.exit(run_confirm(args.lang, args.plugin, args.key))
    if args.command == "reword":
        sys.exit(run_reword(args.plugin, args.old, args.new))
    sys.exit(write_template() if args.command == "template" else check())
