"""Tests of the script embedded in .github/workflows/quick-superseded.yml."""
import contextlib
import io
import json
import os
import pathlib
import textwrap
import unittest
import urllib.error
import urllib.parse
from unittest import mock

WORKFLOWS = pathlib.Path(__file__).resolve().parent.parent / ".github/workflows"
WORKFLOW = WORKFLOWS / "quick-superseded.yml"


def load():
    # The workflow downloads no code, so the script lives in its last `run:` block.
    script = textwrap.dedent(WORKFLOW.read_text().split("        run: |\n", 1)[1])
    namespace = {"__name__": "quick_superseded"}
    exec(compile(script, str(WORKFLOW), "exec"), namespace)
    return namespace


SCRIPT = load()


def job(name, status="completed", conclusion=None, runner=""):
    return {"name": name, "status": status, "conclusion": conclusion, "runner_id": 3 if runner else 0,
            "runner_name": runner, "steps": [{}] if runner else []}


CHOICE = job("quick-needed", conclusion="success", runner="l")
CHOOSING = ("in_progress", None, [job("quick-needed", "in_progress", runner="l")])
WAITING = ("queued", None, [CHOICE, job("quick", "queued")])
RUNNING = ("in_progress", None, [CHOICE, job("quick", "in_progress", runner="m")])
SKIPPED = ("completed", "success", [CHOICE, job("quick", conclusion="skipped")])
CANCELLED = ("completed", "cancelled", [CHOICE, job("quick", conclusion="cancelled")])
CANCELLED_AT_WORK = ("completed", "cancelled", [CHOICE, job("quick", conclusion="cancelled", runner="m")])
NO_RUNNER = ("completed", "failure", [CHOICE, job("quick", conclusion="cancelled")])
PASSED = ("completed", "success", [CHOICE, job("quick", conclusion="success", runner="m")])
FAILED = ("completed", "failure", [CHOICE, job("quick", conclusion="failure", runner="m")])

CANCEL, RERUN = "/actions/runs/6/cancel", "/actions/runs/6/rerun"


class FakeGitHub:
    """Run 5 is the full check of a pull request, run 6 is the quick check of the same commit."""

    def __init__(self, *states):
        self.full = {"path": ".github/workflows/znotes.yml", "event": "pull_request", "head_sha": "aaa",
                     "head_repository": {"full_name": "owner/repo"}}
        self.quick = {"id": 6, "run_number": 7, "run_attempt": 1, "head_branch": "agent/a"}
        self.runs = [self.quick]
        self.states = list(states)  # one per poll, the last one repeats
        self.state = None
        self.cancel_error = None
        self.posts = []

    def __call__(self, path, method="GET", **query):
        if method == "POST":
            self.posts.append(path)
            if path == CANCEL and self.cancel_error:
                raise urllib.error.HTTPError(path, self.cancel_error, "error", None, None)
            return None
        if path == "/actions/runs/5":
            return self.full
        if path == "/actions/runs/6":
            self.state = self.states.pop(0) if len(self.states) > 1 else self.states[0]
            return dict(self.quick, status=self.state[0], conclusion=self.state[1])
        if path == "/actions/runs/6/jobs":
            return {"jobs": self.state[2]}
        assert path == "/actions/workflows/znotes-quick.yml/runs", path
        return {"workflow_runs": [self.quick] if query.get("head_sha") == "aaa" and self.runs else self.runs}


class QuickSupersededTests(unittest.TestCase):
    def posts(self, *states, dry_run="false", **changes):
        github = FakeGitHub(*states)
        for name, value in changes.items():
            setattr(github, name, value)
        with mock.patch.dict(os.environ, {"RUN_ID": "5", "DRY_RUN": dry_run, "GITHUB_STEP_SUMMARY": "",
                                          "GITHUB_REPOSITORY": "owner/repo"}), \
                contextlib.redirect_stdout(io.StringIO()):
            SCRIPT["main"](github, sleep=lambda _: None)
        return github.posts

    def test_quick_check_without_a_machine_yet(self):
        self.assertEqual(self.posts(WAITING, WAITING, CANCELLED), [CANCEL, RERUN])

    def test_quick_check_at_work(self):
        self.assertEqual(self.posts(RUNNING, RUNNING, CANCELLED_AT_WORK), [CANCEL, RERUN])

    def test_choice_sees_the_full_check_by_itself(self):
        self.assertEqual(self.posts(("queued", None, []), CHOOSING, SKIPPED), [])

    def test_choice_was_made_just_before_the_pull_request(self):
        self.assertEqual(self.posts(CHOOSING, WAITING, CANCELLED), [CANCEL, RERUN])

    def test_quick_check_that_got_no_runner(self):
        self.assertEqual(self.posts(NO_RUNNER), [RERUN])

    def test_result_of_the_tests_stays(self):
        for state in (PASSED, FAILED, CANCELLED_AT_WORK):
            with self.subTest(state=state[:2]):
                self.assertEqual(self.posts(state), [])

    def test_quick_check_that_ended_before_the_cancel(self):
        for state in (PASSED, FAILED):
            self.assertEqual(self.posts(RUNNING, state), [CANCEL])
            self.assertEqual(self.posts(RUNNING, state, cancel_error=409), [CANCEL])

    def test_other_errors_of_github_fail_the_job(self):
        with self.assertRaises(urllib.error.HTTPError):
            self.posts(WAITING, cancel_error=403)

    def over_http(self, github, failures):
        """Runs the script with its real requests; `failures` maps a request to the errors of its first tries.

        An error with `done` set comes after GitHub did the work: only the answer is lost.
        """
        def urlopen(request, timeout):
            url = urllib.parse.urlsplit(request.full_url)
            path = url.path.removeprefix("/repos/owner/repo")
            key = f"{request.method} {path}"
            if github.posts and failures.get(key):
                code, done = failures[key].pop(0)
                if done:
                    github(path, request.method)
                raise urllib.error.HTTPError(path, code, "error", None, None)
            answer = github(path, request.method, **dict(urllib.parse.parse_qsl(url.query)))
            return contextlib.nullcontext(io.BytesIO(json.dumps(answer).encode() if answer else b""))

        env = {"RUN_ID": "5", "DRY_RUN": "false", "GITHUB_STEP_SUMMARY": "", "GITHUB_REPOSITORY": "owner/repo",
               "GITHUB_TOKEN": "t", "GITHUB_API_URL": "https://api.github.com"}
        with mock.patch.dict(os.environ, env), mock.patch("urllib.request.urlopen", urlopen), \
                mock.patch("time.sleep"), contextlib.redirect_stdout(io.StringIO()):
            SCRIPT["main"](sleep=lambda _: None)
        return github.posts

    def test_failure_of_github_after_the_cancel(self):
        for request in ("GET /actions/runs/6", "GET /actions/runs/6/jobs",
                        "GET /actions/workflows/znotes-quick.yml/runs", "POST " + RERUN):
            with self.subTest(request=request):
                posts = self.over_http(FakeGitHub(WAITING, CANCELLED), {request: [(502, False), (503, False)]})
                self.assertEqual(posts, [CANCEL, RERUN])

    def test_failure_that_does_not_pass(self):
        with self.assertRaises(urllib.error.HTTPError):
            self.over_http(FakeGitHub(WAITING, CANCELLED), {"GET /actions/runs/6": [(502, False)] * 3})

    def test_refusal_is_not_repeated(self):
        failures = {"POST " + RERUN: [(403, False), (403, False)]}
        with self.assertRaises(urllib.error.HTTPError):
            self.over_http(FakeGitHub(WAITING, CANCELLED), failures)
        self.assertEqual(len(failures["POST " + RERUN]), 1)

    def test_rerun_whose_answer_was_lost(self):
        class Restarted(FakeGitHub):
            def __call__(self, path, method="GET", **query):
                if path == RERUN:
                    self.quick["run_attempt"] = 2
                return super().__call__(path, method, **query)

        posts = self.over_http(Restarted(WAITING, CANCELLED), {"POST " + RERUN: [(502, True), (403, False)]})
        self.assertEqual(posts, [CANCEL, RERUN])

    def test_cancel_whose_answer_was_lost(self):
        self.assertEqual(self.posts(RUNNING, CANCELLED_AT_WORK, cancel_error=409), [CANCEL, RERUN])

    def test_newer_push_is_not_cancelled(self):
        runs = [{"id": 8, "run_number": 8, "head_branch": "agent/a"}]
        self.assertEqual(self.posts(WAITING, CANCELLED, runs=runs), [CANCEL])

    def test_branch_with_the_older_workflow(self):
        self.assertEqual(self.posts(("queued", None, [job("quick", "queued")])), [])

    def test_no_quick_check(self):
        self.assertEqual(self.posts(WAITING, runs=[]), [])

    def test_manual_check_changes_nothing(self):
        for state in (WAITING, RUNNING, NO_RUNNER):
            self.assertEqual(self.posts(state, dry_run="true"), [])

    def test_run_that_is_not_a_full_check_of_a_pull_request(self):
        full = FakeGitHub(WAITING).full
        for change in ({"event": "push"}, {"path": ".github/workflows/leak-check.yml"},
                       {"head_repository": {"full_name": "fork/repo"}}, {"head_repository": None}):
            with self.subTest(change=change):
                self.assertEqual(self.posts(WAITING, full=dict(full, **change)), [])

    def test_quick_check_that_does_not_end(self):
        with self.assertRaises(SystemExit):
            self.posts(WAITING)

    def test_names_and_rights_in_the_workflows(self):
        quick = (WORKFLOWS / SCRIPT["QUICK_WORKFLOW"]).read_text()
        self.assertIn("name: znotes-quick\n", quick)
        for name in (SCRIPT["QUICK"], SCRIPT["CHOICE"]):
            self.assertIn(f"\n  {name}:\n", quick)
        own = WORKFLOW.read_text()
        self.assertNotIn("uses:", own)  # it has a write token, so it downloads no code
        self.assertIn("permissions:\n  actions: write\n\n", own)


if __name__ == "__main__":
    unittest.main()
