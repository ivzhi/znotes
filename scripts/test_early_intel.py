"""Tests of scripts/early_intel.py and of the workflows that use it."""
import http.client
import os
import pathlib
import re
import tempfile
import unittest
import urllib.error
from unittest import mock

import early_intel
import intel_fallback

WORKFLOWS = pathlib.Path(__file__).resolve().parent.parent / ".github/workflows"
NOW = 1_800_000_000  # 2027-01-15T08:00:00Z
LATE, RECENT = "2027-01-15T07:39:00Z", "2027-01-15T07:41:00Z"  # 21 and 19 minutes ago
BOT = "github-actions[bot]"


def job(name, status="queued", label="macos-15", created=LATE, runner=0, conclusion=None):
    return {"id": 10, "name": name, "status": status, "conclusion": conclusion, "created_at": created, "labels": [label],
            "runner_id": runner, "runner_name": "r" if runner else "", "steps": [{}] if runner else []}


def waiting(created=LATE):
    return [job("supersede-older", "completed", "ubuntu-latest", conclusion="skipped"),
            job("arm-needed", "completed", "ubuntu-latest", conclusion="skipped"), job("build-and-test", created=created)]


class FakeGitHub:
    """The queue of the repository. A cancel ends a run, a re-run adds an attempt."""

    def __init__(self):
        self.runs, self.jobs, self.pulls, self.files = {}, {}, [], {}
        self.posts = []
        self.fail = []  # (path, method, HTTP status or an exception), each answers once
        self.on_cancel = lambda run: run.update(status="completed", conclusion="cancelled")

    def add(self, number, jobs, **changes):
        self.runs[number] = {
            "id": number, "path": ".github/workflows/znotes.yml", "event": "pull_request", "status": "queued", "conclusion": None,
            "run_attempt": 1, "run_number": number, "workflow_id": 1, "head_sha": f"sha{number}", "head_branch": f"b{number}",
            "head_repository": {"full_name": "owner/repo"}, "triggering_actor": {"login": "someone"}, **changes}
        self.jobs[number] = jobs
        self.pulls.append({"number": number, "head": {"sha": f"sha{number}", "ref": f"b{number}",
                                                      "repo": {"full_name": "owner/repo"}}})
        self.files[number] = [{"filename": "znotes/Sources/a.swift"}]

    def busy(self, count, label="macos-15"):
        self.add(900, [job("quick", "in_progress", label, runner=1)] * count, path=".github/workflows/other.yml", event="push",
                 status="in_progress")

    def __call__(self, path, method="GET", **query):
        for failure in self.fail:
            if failure[:2] == (path, method):
                self.fail.remove(failure)
                if isinstance(failure[2], Exception):
                    raise failure[2]
                raise urllib.error.HTTPError(path, failure[2], "error", None, None)
        if method == "POST":
            self.posts.append(path)
            run = self.runs[int(path.split("/")[3])]
            if path.endswith("/cancel"):
                self.on_cancel(run)
            else:
                run.update(run_attempt=run["run_attempt"] + 1, status="queued", conclusion=None, triggering_actor={"login": BOT})
            return None
        if path == "/actions/runs":
            return {"workflow_runs": [dict(run) for run in self.runs.values() if run["status"] == query["status"]]}
        if path == "/actions/workflows/1/runs":
            return {"workflow_runs": [run for run in self.runs.values() if run["head_branch"] == query["branch"]]}
        if path == "/pulls":
            return self.pulls[(query["page"] - 1) * 100:query["page"] * 100]
        if path.startswith("/pulls/"):
            return self.files[int(path.split("/")[2])][(query["page"] - 1) * 100:query["page"] * 100]
        number = int(path.split("/")[3])
        return {"jobs": self.jobs[number]} if path.endswith("/jobs") else dict(self.runs[number])


class WatchTests(unittest.TestCase):
    """Run 5 waited for 21 minutes and must be moved; each test changes one thing about it."""

    EXCEPTIONS = ("znotes/scripts/test-map.ini", "znotes/scripts/l10n-values.json", "znotes/scripts/bench-markdown.sh",
                  "znotes/scripts/bench-csv.py", "znotes/scripts/structurizr-reference.sh",
                  "znotes/scripts/structurizr-reference/Dump.java")

    def setUp(self):
        self.github = FakeGitHub()
        self.github.add(5, waiting())
        self.known = {}

    def tick(self, **options):
        self.waits, self.report = early_intel.tick(self.github, NOW, self.known, lambda _: None, **options)
        return self.github.posts

    def moves(self, *numbers):
        return [f"/actions/runs/{number}/{action}" for number in numbers for action in ("cancel", "rerun")]

    def test_long_wait(self):
        self.assertEqual(self.tick(), self.moves(5))

    def test_short_wait(self):
        self.github.jobs[5] = waiting(RECENT)
        self.assertEqual(self.tick(), [])
        self.assertTrue(self.waits)

    def test_manual_check_changes_nothing(self):
        self.assertEqual(self.tick(dry_run=True), [])
        self.assertIn("would be moved", self.report[0])

    def test_all_runners_are_taken(self):
        self.github.busy(5)
        self.assertEqual(self.tick(), [])
        self.assertTrue(self.waits)
        self.github.busy(4)
        self.assertEqual(self.tick(), self.moves(5))

    def test_intel_runners_and_jobs_that_wait_for_them_take_a_place(self):
        self.github.busy(4)
        self.github.jobs[900].append(job("build-and-test-intel", label="macos-15-intel"))
        self.assertEqual(self.tick(), [])

    def test_linux_and_finished_jobs_and_waits_for_arm_take_no_place(self):
        self.github.busy(4)
        self.github.jobs[900] += [job("a", "in_progress", "ubuntu-latest", runner=1), job("b", "completed", runner=1), job("c")]
        self.assertEqual(self.tick(), self.moves(5))

    def test_one_free_runner_goes_to_the_oldest_only(self):
        self.github.busy(4)
        self.github.add(4, waiting("2027-01-15T07:00:00Z"))
        self.assertEqual(self.tick(), self.moves(4))

    def test_main(self):
        self.github.runs[5].update(event="push", head_branch="main")
        self.assertEqual(self.tick(), [])
        self.assertFalse(early_intel.watched(self.github.runs[5]))
        self.github.runs[5]["event"] = "pull_request"
        self.assertTrue(early_intel.watched(self.github.runs[5]))

    def test_other_workflow(self):
        self.github.runs[5]["path"] = ".github/workflows/znotes-bench.yml"
        self.assertEqual(self.tick(), [])

    def test_rerun_by_hand_waits_for_arm(self):
        self.github.runs[5]["run_attempt"] = 2
        self.assertEqual(self.tick(), [])
        self.github.runs[5]["triggering_actor"]["login"] = BOT
        self.assertEqual(self.tick(), self.moves(5))

    def test_last_attempt(self):
        self.github.runs[5].update(run_attempt=4, triggering_actor={"login": BOT})
        self.assertEqual(self.tick(), [])

    def test_job_with_a_runner(self):
        self.github.jobs[5][-1] = job("build-and-test", "in_progress", runner=1)
        self.assertEqual(self.tick(), [])
        self.assertFalse(self.waits)

    def test_branch_with_an_older_workflow(self):
        del self.github.jobs[5][1]
        self.assertEqual(self.tick(), [])

    def test_files_that_need_arm(self):
        for path in (".github/workflows/znotes.yml", "scripts/early_intel.py", "znotes/scripts/ci.sh", "znotes/Makefile",
                     "znotes/Package.swift", "znotes/Package.resolved", "znotes/plugins/markdown/Cargo.lock",
                     "znotes/sdk/rust/znotes-plugin/Cargo.toml", "znotes/plugins/markdown/build.sh", "znotes/Resources/Info.plist",
                     "znotes/scripts/bundle.sh", "znotes/scripts/l10n.py", "znotes/scripts/test_bench_actions.py",
                     "znotes/scripts/structurizr-reference-2.sh", "znotes/scripts/structurizr-reference/Cargo.toml",
                     "scripts/bench-a.sh"):
            with self.subTest(path=path):
                self.known = {}
                self.github.files[5] = [{"filename": path}]
                self.assertEqual(self.tick(), [])
                self.assertEqual(self.tick(), [])
                self.assertFalse(self.waits)  # nothing to watch for

    def test_files_that_do_not_need_arm(self):
        for path in ("znotes/Sources/scripts/a.swift", "znotes/README.md", "znotes/Sources/Makefile.swift", "znotes/Resources/a.plist",
                     *self.EXCEPTIONS):
            with self.subTest(path=path):
                self.assertFalse(early_intel.arm_only(path))

    def test_only_exceptions_in_the_scripts(self):
        self.github.files[5] = [{"filename": path} for path in self.EXCEPTIONS]
        self.assertEqual(self.tick(), self.moves(5))

    def test_exceptions_next_to_a_file_that_needs_arm(self):
        for path in (".github/workflows/znotes.yml", "znotes/scripts/ci.sh", "znotes/scripts/bundle.sh", "znotes/Package.resolved"):
            with self.subTest(path=path):
                self.known = {}
                self.github.files[5] = [{"filename": name} for name in (*self.EXCEPTIONS, path)]
                self.assertEqual(self.tick(), [])
                self.assertIn("its files need macos-15", self.report[0])

    def test_file_moved_out_of_the_scripts_and_long_lists(self):
        plain = [{"filename": f"{i}.swift"} for i in range(100)]
        self.github.files[5] = plain + [{"filename": "a.sh", "previous_filename": "znotes/scripts/a.sh"}]
        self.assertEqual(self.tick(), [])
        self.known = {}
        self.github.files[5] = plain * 30  # GitHub shows no more than this
        self.assertEqual(self.tick(), [])

    def test_outdated_commit_or_closed_pull_request(self):
        self.github.pulls = []
        self.assertEqual(self.tick(), [])

    def test_runner_that_came_after_the_look(self):
        jobs = early_intel.jobs_of
        answers = [waiting(), [*waiting()[:2], job("build-and-test", "in_progress", runner=1)]]
        with mock.patch.object(early_intel, "jobs_of", lambda api, run: answers.pop(0) if answers else jobs(api, run)):
            self.assertEqual(self.tick(), [])

    def end(self, conclusion, *jobs):
        def cancel(run):
            run.update(status="completed", conclusion=conclusion)
            self.github.jobs[5] = list(jobs)
        self.github.on_cancel = cancel

    def test_run_that_ended_before_the_cancel(self):
        refused = job("build-and-test", "completed", conclusion="cancelled")
        for conclusion, jobs in (("failure", [job("build-and-test", "completed", runner=1, conclusion="failure")]),
                                 ("failure", [refused, job("build-and-test-intel", "completed", runner=1, conclusion="failure")]),
                                 ("success", [refused])):
            with self.subTest(conclusion=conclusion, jobs=len(jobs)):
                self.setUp()
                self.end(conclusion, *jobs)
                self.assertEqual(self.tick(), self.moves(5)[:1])

    def test_refusal_of_github_just_before_the_cancel(self):
        self.end("failure", job("build-and-test", "completed", conclusion="cancelled"),
                 job("build-and-test-intel", "completed", conclusion="cancelled"))
        self.assertEqual(self.tick(), self.moves(5))

    def test_newer_commit_during_the_move(self):
        def cancel(run):
            run.update(status="completed", conclusion="cancelled")
            self.github.add(6, [], head_branch="b5")
        self.github.on_cancel = cancel
        self.assertEqual(self.tick(), self.moves(5)[:1])

    def test_errors_during_the_move_do_not_lose_the_check(self):
        for path, method in (("/actions/runs/5/cancel", "POST"), ("/actions/runs/5", "GET"), ("/actions/runs/5/rerun", "POST")):
            for error in (503, http.client.IncompleteRead(b""), ValueError("broken JSON")):
                with self.subTest(path=path, error=error):
                    self.setUp()
                    self.github.fail = [(path, method, error)] * 2
                    self.assertEqual(self.tick(), self.moves(5))

    def test_somebody_else_started_it_again(self):
        self.github.on_cancel = lambda run: run.update(run_attempt=2)
        self.assertEqual(self.tick(), self.moves(5)[:1])

    def watch(self):
        clock = [NOW]
        early_intel.watch(self.github, lambda seconds: clock.__setitem__(0, clock[0] + seconds), lambda: clock[0])
        return clock[0] - NOW

    @mock.patch.dict(os.environ, {"GITHUB_STEP_SUMMARY": ""})
    @mock.patch("builtins.print")
    def test_watch(self, _):
        self.github.jobs[5] = waiting(RECENT)
        self.github.fail = [("/actions/runs", "GET", 500)]
        original = self.github.on_cancel

        def cancel(run):
            original(run)
            self.github.jobs[5] = [job("build-and-test-intel", label="macos-15-intel")]
        self.github.on_cancel = cancel
        self.assertLess(self.watch(), 30 * 60)  # ends when nothing waits
        self.assertEqual(self.github.posts, self.moves(5))

    @mock.patch.dict(os.environ, {"GITHUB_STEP_SUMMARY": ""})
    @mock.patch("builtins.print")
    def test_watch_ends_before_the_limit_of_a_job(self, _):
        self.github.busy(5)
        self.assertLess(self.watch(), 355 * 60)


class ChooseTests(unittest.TestCase):
    """The attempt after a move; each test changes one thing about it."""

    def setUp(self):
        self.env = {"GITHUB_EVENT_NAME": "pull_request", "GITHUB_RUN_ID": "5", "GITHUB_RUN_ATTEMPT": "2", "TRIGGERING_ACTOR": BOT}
        self.job = job("build-and-test", "completed", conclusion="cancelled")
        self.notes = [{"message": "The operation was canceled."}]

    def api(self, path, **query):
        if path.endswith("/annotations"):
            return self.notes
        self.assertEqual(path, "/actions/runs/5/attempts/1/jobs")
        return {"jobs": [self.job]}

    def test_moved(self):
        self.assertTrue(early_intel.moved(self.api, self.env))

    def test_runner_came_at_the_moment_of_the_cancel(self):
        self.job = job("build-and-test", "completed", conclusion="cancelled", runner=1)
        self.assertTrue(early_intel.moved(self.api, self.env))

    def test_refusal_of_github(self):
        self.notes = [{"message": "The job " + intel_fallback.MARKER + " of type hosted"}]
        self.assertFalse(early_intel.moved(self.api, self.env))

    def test_no_runner_on_intel_after_a_move(self):
        self.job["conclusion"] = "skipped"
        self.assertFalse(early_intel.moved(self.api, self.env))

    def test_first_attempt_rerun_by_hand_and_main(self):
        for change in ({"GITHUB_RUN_ATTEMPT": "1"}, {"TRIGGERING_ACTOR": "someone"}, {"GITHUB_EVENT_NAME": "push"}):
            with self.subTest(change=change):
                self.assertFalse(early_intel.moved(self.api, {**self.env, **change}))

    @mock.patch("builtins.print")
    def test_output(self, _):
        with tempfile.TemporaryDirectory() as folder:
            output = pathlib.Path(folder, "output")
            self.env.update(GITHUB_OUTPUT=str(output), GITHUB_STEP_SUMMARY=str(pathlib.Path(folder, "summary")))
            early_intel.choose(self.api, self.env)
            self.assertEqual(output.read_text(), "arm=false\n")


class WorkflowTests(unittest.TestCase):
    def setUp(self):
        self.full = (WORKFLOWS / "znotes.yml").read_text()
        self.rerun = (WORKFLOWS / "rerun-unacquired.yml").read_text()

    def condition(self, name):
        return re.search(rf"\n  {name}:\n(?:    .*\n)*?    if: (.*)\n", self.full)[1]

    def test_only_one_of_the_two_jobs_runs(self):
        self.assertIn(f"needs.{early_intel.CHOICE}.outputs.arm != 'false'", self.condition(early_intel.ARM))
        self.assertIn(f"needs.{early_intel.CHOICE}.outputs.arm == 'false'", self.condition(early_intel.INTEL))
        self.assertIn("needs.build-and-test.result != 'skipped'", self.condition("intel-needed"))

    def test_rerun_unacquired_agrees(self):
        self.assertIn(f"MAX_ATTEMPTS = {early_intel.MAX_ATTEMPTS} ", self.rerun)
        self.assertRegex(self.rerun, rf'HELPERS = \(.*"{early_intel.CHOICE}"')


if __name__ == "__main__":
    unittest.main()
