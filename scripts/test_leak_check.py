"""Runs leak_check.py on temporary repositories.

Violations are put together at run time: written out literally, they would be found in this file.
"""
import json
import os
import random
import string
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().with_name("leak_check.py")
sys.path.insert(0, str(SCRIPT.parent))
import leak_check  # noqa: E402

TOKEN = "ghp" + "_" + "".join(random.Random(7).choices(string.ascii_letters + string.digits, k=36))
HOME = "/Us" + "ers/somebody"
EMAIL = "some.body" + "@" + "mail.test-company.io"
HOST = "somebodys-macbook" + "." + "local"
KEY = "-----BEGIN " + "RSA PRIVATE KEY-----"
TERM = "Quuxington"
VIOLATIONS = {
    "github-pat": TOKEN,
    "home-path": HOME,
    "email": EMAIL,
    "local-hostname": HOST,
    "private-key": KEY,
    "private-term": TERM,
}
BOT = "1+bot[bot]@users.noreply.github.com"


class LeakCheckTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.repo = self.root / "repo"
        self.repo.mkdir()
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("GIT_", "GITHUB_")) and k != "PRIVATE_TERMS"}
        self.env.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.name", "Bot")
        self.git("config", "user.email", BOT)
        self.base = self.commit("Start", {"a.txt": "hello\n"})

    def git(self, *args, **env):
        r = subprocess.run(
            ["git", *args], cwd=self.repo, env={**self.env, **env}, check=True, stdout=subprocess.PIPE, universal_newlines=True
        )
        return r.stdout.strip()

    def commit(self, message, files=None, **env):
        for name, content in (files or {}).items():
            path = self.repo / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(content if isinstance(content, bytes) else content.encode())
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", message, **env)
        return self.git("rev-parse", "HEAD")

    def check(self, *args, terms=TERM, **env):
        r = subprocess.run(
            [sys.executable, str(SCRIPT), *(args or ("--base", self.base))],
            cwd=self.repo,
            env={**self.env, "PRIVATE_TERMS": terms, **env},
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            universal_newlines=True,
        )
        for value in VIOLATIONS.values():
            self.assertNotIn(value.lower(), r.stdout.lower(), "a found value is printed")
        return r.returncode, r.stdout

    def event(self, payload, **kwargs):
        path = self.root / "event.json"
        path.write_text(json.dumps(payload))
        return self.check("--github-event", GITHUB_EVENT_PATH=str(path), GITHUB_ACTIONS="true", **kwargs)

    def pull_request(self, title="Title", body=None, **kwargs):
        head = self.git("rev-parse", "HEAD")
        pr = {"title": title, "body": body, "base": {"sha": self.base}, "head": {"sha": head}}
        return self.event({"pull_request": pr}, **kwargs)

    def assertFound(self, result, *expected):
        code, out = result
        self.assertEqual(code, 1, out)
        for text in expected:
            self.assertIn(text, out)

    def assertClean(self, result):
        self.assertEqual(result[0], 0, result[1])

    def test_every_violation_in_a_file(self):
        self.commit("Add", {f"{rule}.txt": f"first line\nx = '{value}'\n" for rule, value in VIOLATIONS.items()})
        self.assertFound(self.pull_request(), *(f"{rule}.txt:2: {rule}" for rule in VIOLATIONS))

    def test_every_violation_in_a_commit_message(self):
        commits = {rule: self.commit(f"Subject\n\nsee {value} here") for rule, value in VIOLATIONS.items()}
        self.assertFound(self.pull_request(), *(f"commit {sha[:10]}, message:3: {rule}" for rule, sha in commits.items()))

    def test_every_violation_in_the_pull_request_text(self):
        body = "\n".join(f"see {value} here" for value in VIOLATIONS.values())
        self.assertFound(
            self.pull_request(body=body),
            *(f"pull request description:{n}: {rule}" for n, rule in enumerate(VIOLATIONS, 1)),
        )
        self.assertFound(self.pull_request(title=f"Fix {HOME}"), "pull request title:1: home-path")

    def test_violation_removed_by_the_next_commit(self):
        first = self.commit("Add", {f"{rule}.txt": f"x = '{value}'\n" for rule, value in VIOLATIONS.items()})
        self.git("rm", "-q", *(f"{rule}.txt" for rule in VIOLATIONS))
        self.commit("Remove")
        self.assertFound(self.pull_request(), *(f"{rule}.txt:1 (commit {first[:10]}): {rule}" for rule in VIOLATIONS))

    def test_violation_that_only_a_merge_commit_has(self):
        self.git("checkout", "-q", "-b", "side")
        self.commit("Side", {"side.txt": "side\n"})
        self.git("checkout", "-q", "main")
        self.commit("Main", {"main.txt": "main\n"})
        self.git("merge", "-q", "--no-commit", "--no-ff", "side")
        merge = self.commit("Merge", {"evil.txt": HOME})
        self.git("rm", "-q", "evil.txt")
        self.commit("Remove")
        self.assertFound(self.pull_request(), f"evil.txt:1 (commit {merge[:10]}): home-path")

    def test_author_and_committer(self):
        sha = self.commit("One", GIT_AUTHOR_EMAIL="me@laptop")
        self.commit("Two", GIT_COMMITTER_NAME=TERM)
        self.assertFound(self.pull_request(), f"commit {sha[:10]}, author: email", "committer: private-term")

    def test_name_in_a_coauthor_trailer(self):
        sha = self.commit(f"Subject\n\nCo-authored-by: {TERM} <1+x@users.noreply.github.com>")
        self.assertFound(self.pull_request(), f"commit {sha[:10]}, message:3: private-term")

    def test_token_in_files_that_gitleaks_skips_by_name(self):
        names = ["icon.svg", "package-lock.json", "go.sum", "jquery.js", "photo.png", "notes.pdf", "my-gitleaks.toml"]
        names.append("node_modules/a.txt")
        self.commit("Add", {name: f"x = '{TOKEN}'\n{name}\n" for name in names})
        self.assertFound(self.pull_request(), *(f"{name}:1: github-pat" for name in names))

    def test_file_names_are_checked_and_hidden(self):
        self.commit("Add", {f"docs/{TERM}.txt": f"{HOME}\n", f"{TOKEN}.txt": "x\n"})
        self.assertFound(self.pull_request(), "private-term", "github-pat", "<hidden file name, blob ")

    def test_file_name_cannot_forge_a_workflow_command(self):
        self.commit("Add", {"a\n::notice::b.txt": HOME, "::debug::c.txt": HOME + "/c", "d##[error]e.txt": HOME + "/d"})
        code, out = self.pull_request()
        self.assertEqual(code, 1)
        self.assertEqual(out.count(": home-path"), 3, out)
        self.assertNotIn("##[", out)
        for line in out.splitlines():
            self.assertFalse(line.strip().startswith("::"), line)

    def test_without_private_terms(self):
        self.commit("Add", {"a.txt": TERM})
        code, out = self.pull_request(terms="")
        self.assertEqual(code, 0, out)
        self.assertIn("::warning::PRIVATE_TERMS is not set", out)
        self.commit("Add", {"b.txt": HOME})
        self.assertFound(self.pull_request(terms=""), "::warning::", "b.txt:1: home-path")

    def test_push(self):
        head = self.commit("Add", {"a.txt": HOME})
        self.assertFound(self.event({"before": self.base, "after": head}), "a.txt:1: home-path")
        self.git("rm", "-q", "a.txt")
        clean = self.commit("Remove")
        self.assertClean(self.event({"before": head, "after": clean}))
        # The previous state is unknown, so everything is checked.
        self.assertFound(self.event({"before": "0" * 40, "after": clean}), "a.txt:1")

    def test_checked_files_cannot_switch_the_check_off(self):
        self.commit(
            "Add",
            {
                "a.txt": f"x = '{TOKEN}' # gitleaks:allow\n",
                ".gitleaksignore": "a.txt:github-pat:1\n",
                ".gitleaks.toml": "[allowlist]\npaths = ['.*']\n",
            },
        )
        self.assertFound(self.pull_request(), "a.txt:1: github-pat")

    def test_binary_and_utf16_files(self):
        self.commit("Add", {"a.bin": b"\0\1\n" + HOME.encode() + b"\0", "b.txt": f"x\n{EMAIL}".encode("utf-16")})
        self.assertFound(self.pull_request(), "a.bin:2: home-path", "b.txt:2: email")

    def test_local_run_sees_uncommitted_changes(self):
        (self.repo / "new.txt").write_text(HOME)
        (self.repo / "staged.txt").write_text(EMAIL)
        self.git("add", "staged.txt")
        text = self.root / "pr.md"
        text.write_text(HOST)
        result = self.check("--base", "main", "--text", str(text))
        self.assertFound(result, "new.txt:1: home-path", "staged.txt:1: email", "pr.md:1: local-hostname")

    def test_failure_of_the_check_is_not_a_success(self):
        self.assertEqual(self.check("--base", "nowhere")[0], 2)

    def test_allowed_values(self):
        allowed = [
            "/Us" + "ers/runner/work /Us" + "ers/u /ho" + "me/u.",
            "/Us" + "ers/<name> $HOME ~/.local/bin settings.local.json",
            "noreply@anthropic.com mail@example.com git@github.com:o/r.git icon@2x.png actions/checkout@v4",
            "key: cargo-macOS-" + "0123456789abcdef" * 4,
            "this.lexed.tokens,a=this.probe=new t.tokens,o=r.length-1;",
        ]
        trailer = "Co-authored-by: login <1+login@users.noreply.github.com>"
        self.commit(f"Subject\n\n{trailer}", {"a.txt": "\n".join(allowed)})
        self.assertClean(self.pull_request(body="\n".join(allowed)))

    def test_allowed_values_are_exact(self):
        text = "\n".join(["/Us" + "ers/runner2", "/ho" + "me/runner", "/ho" + "me/ub", "x@example.com" + ".evil.io"])
        self.commit("Add", {"a.txt": text})
        self.assertFound(self.pull_request(), *(f"a.txt:{n}: " for n in range(1, 5)))

    def test_copyright_line_of_a_license(self):
        root = SCRIPT.parent.parent
        texts = {name: (root / name).read_text("utf-8") for name in sorted(leak_check.LICENSE_FILES)}
        license_name = next(name for name in texts if name.endswith(".LICENSE"))
        line = next(s for s in texts[license_name].split("\n") if s.startswith("Copyright"))
        word = line.split()[3]  # taken from the file: written here, it would be found in this one
        terms = f"{word},{TERM}"
        self.commit("Licenses", texts)
        self.assertClean(self.pull_request(terms=terms))

        # Only this line, only in these files, only for private words.
        self.commit("Another file", {"other.LICENSE": "\n" + line + "\n"})
        self.assertFound(self.pull_request(terms=terms), "other.LICENSE:2: private-term")
        self.git("reset", "-q", "--hard", "HEAD~1")
        for name, text in texts.items():
            for extra, rule in ((line + " " + word, "private-term"), (word, "private-term"), (TERM, "private-term"),
                                (EMAIL, "email"), (HOME, "home-path"), (TOKEN, "github-pat")):
                self.commit("Change", {name: text + extra + "\n"})
                self.assertFound(self.pull_request(terms=terms), f"{name}:{text.count(chr(10)) + 1}: {rule}")
                self.git("reset", "-q", "--hard", "HEAD~1")


class SpeedTests(unittest.TestCase):
    def test_long_runs_without_separators(self):
        for run in ("a" * 100_000, "a-" * 50_000, "a." * 50_000, "a@" * 50_000, "-" * 100_000):
            start = time.monotonic()
            leak_check.personal_data(leak_check.Unit("text", run), leak_check.term_patterns(TERM))
            self.assertLess(time.monotonic() - start, 5, run[:4])


class PrivateTermTests(unittest.TestCase):
    def matches(self, terms, text):
        return bool(leak_check.personal_data(leak_check.Unit("text", text), leak_check.term_patterns(terms)))

    def test_long_words_may_have_an_ending_and_short_ones_may_not(self):
        self.assertTrue(self.matches("Квуксов", "для КВУКСОВА"))
        self.assertTrue(self.matches("quux", "Quuxs-Mac"))
        self.assertTrue(self.matches("quux", "user_quux2"))
        self.assertFalse(self.matches("Квас", "переквасить"))
        self.assertFalse(self.matches("qux", "quxes"))
        self.assertTrue(self.matches("qux", "a Qux."))

    def test_separators_and_phrases(self):
        self.assertTrue(self.matches("aaaa, bbbb\ncccc dddd\n", "cccc\n  dddd"))
        self.assertTrue(self.matches("aaaa, bbbb\n", "bbbb"))
        self.assertFalse(self.matches(" ,\n, ", "anything"))


if __name__ == "__main__":
    unittest.main()
