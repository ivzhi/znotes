"""Tests of the script embedded in .github/workflows/rerun-unacquired.yml."""
import contextlib
import io
import os
import pathlib
import textwrap
import unittest
import urllib.error
from unittest import mock

WORKFLOW = pathlib.Path(__file__).resolve().parent.parent / ".github/workflows/rerun-unacquired.yml"


def load():
    # The workflow downloads no code, so the script lives in its last `run:` block.
    script = textwrap.dedent(WORKFLOW.read_text().split("        run: |\n", 1)[1])
    namespace = {"__name__": "rerun_unacquired"}
    exec(compile(script, str(WORKFLOW), "exec"), namespace)
    return namespace


SCRIPT = load()
NOT_ACQUIRED = "The job was not acquired by Runner of type hosted even after multiple attempts"


class FakeGitHub:
    """A run that must be re-run; each test changes one thing about it."""

    def __init__(self):
        self.run = {
            "path": ".github/workflows/znotes.yml", "status": "completed", "run_attempt": 1, "run_number": 7,
            "workflow_id": 1, "event": "pull_request", "head_sha": "aaa", "head_branch": "feature",
            "head_repository": {"full_name": "owner/repo"},
        }
        self.jobs = [{"id": 10, "name": "build-and-test", "conclusion": "cancelled", "runner_id": 0, "runner_name": "", "steps": []}]
        self.annotations = [{"message": NOT_ACQUIRED}]
        self.pulls = [{"head": {"sha": "aaa", "ref": "feature", "repo": {"full_name": "owner/repo"}}}]
        self.branch_sha = "aaa"
        self.runs = [self.run]
        self.reruns = []
        self.errors = {}  # start of a path: HTTP status GitHub answers with

    def __call__(self, path, method="GET", **query):
        if method == "POST":
            self.reruns.append(path)
            return None
        for start, code in self.errors.items():
            if path.startswith(start):
                raise urllib.error.HTTPError(path, code, "error", None, None)
        if path.endswith("/annotations"):
            return self.annotations
        if path.endswith("/jobs"):
            return {"jobs": self.jobs}
        if path == "/pulls":
            start = (query["page"] - 1) * 100
            return self.pulls[start:start + 100]
        if path.startswith("/git/ref/heads/"):
            return {"object": {"sha": self.branch_sha}}
        if path.startswith("/actions/workflows/"):
            return {"workflow_runs": self.runs}
        return self.run


class RerunUnacquiredTests(unittest.TestCase):
    def setUp(self):
        self.github = FakeGitHub()

    def reruns(self, dry_run="false"):
        with mock.patch.dict(os.environ, {"RUN_ID": "5", "DRY_RUN": dry_run, "GITHUB_STEP_SUMMARY": ""}), \
                contextlib.redirect_stdout(io.StringIO()) as output:
            SCRIPT["main"](self.github)
        self.report = output.getvalue()
        return self.github.reruns

    def test_run_without_runner_is_rerun(self):
        self.assertEqual(self.reruns(), ["/actions/runs/5/rerun"])

    def test_manual_check_starts_nothing(self):
        self.assertEqual(self.reruns(dry_run="true"), [])

    def test_third_attempt_is_rerun_and_fourth_is_not(self):
        self.github.run["run_attempt"] = 4
        self.assertEqual(self.reruns(), [])
        self.github.run["run_attempt"] = 3
        self.assertEqual(len(self.reruns()), 1)

    def test_failed_tests(self):
        self.github.jobs = [{"id": 10, "name": "build-and-test", "conclusion": "failure", "runner_id": 3, "runner_name": "r", "steps": [{}]}]
        self.assertEqual(self.reruns(), [])

    def test_failed_tests_next_to_a_job_without_runner(self):
        self.github.jobs.append({"id": 11, "name": "other", "conclusion": "failure", "runner_id": 3, "runner_name": "r", "steps": [{}]})
        self.assertEqual(self.reruns(), [])

    def intel(self, conclusion, runner="r"):
        self.github.jobs += [
            {"id": 12, "name": "intel-needed", "conclusion": "success", "runner_id": 4, "runner_name": "l", "steps": [{}]},
            {"id": 13, "name": "build-and-test-intel", "conclusion": conclusion, "runner_id": 5 if runner else 0,
             "runner_name": runner, "steps": [{}] if runner else []},
        ]

    def test_pull_request_that_passed_on_intel(self):
        self.intel("success")
        self.assertEqual(self.reruns(), [])

    def test_push_that_passed_on_intel_still_needs_arm64(self):
        self.intel("success")
        self.github.run.update(event="push", head_branch="main")
        self.assertEqual(len(self.reruns()), 1)

    def moved_to_intel(self, conclusion, runner="r"):
        """The attempt started by early-intel.yml: Intel instead of macos-15."""
        self.intel(conclusion, runner)
        self.github.run["run_attempt"] = 2
        self.github.jobs[0]["conclusion"] = "skipped"

    def test_attempt_moved_to_intel(self):
        self.moved_to_intel("failure")
        self.assertEqual(self.reruns(), [])
        self.github.jobs.pop()
        self.moved_to_intel("cancelled", runner="")
        self.assertEqual(len(self.reruns()), 1)

    def test_wait_cancelled_by_early_intel(self):
        self.github.run["conclusion"] = "cancelled"
        self.github.annotations = []
        self.assertEqual(self.reruns(), [])

    def test_failure_on_intel_stays(self):
        self.intel("failure")
        self.assertEqual(self.reruns(), [])
        self.github.run.update(event="push", head_branch="main")
        self.assertEqual(self.reruns(), [])

    def test_no_runner_on_intel_either(self):
        self.intel("cancelled", runner="")
        self.assertEqual(len(self.reruns()), 1)

    def test_intel_skipped_because_it_ran_in_an_earlier_attempt(self):
        self.intel("skipped", runner="")
        self.github.run.update(event="push", head_branch="main", run_attempt=2)
        self.assertEqual(len(self.reruns()), 1)

    def test_broken_choice_of_intel_does_not_stop_the_rerun(self):
        self.github.jobs.append({"id": 12, "name": "intel-needed", "conclusion": "failure", "runner_id": 4,
                                 "runner_name": "l", "steps": [{}]})
        self.assertEqual(len(self.reruns()), 1)

    def test_broken_cancel_of_older_runs_does_not_stop_the_rerun(self):
        self.github.run.update(event="push", head_branch="main")
        self.github.jobs.append({"id": 14, "name": "supersede-older", "conclusion": "failure", "runner_id": 4,
                                 "runner_name": "l", "steps": [{}]})
        self.assertEqual(len(self.reruns()), 1)

    def test_run_of_main_cancelled_by_a_newer_commit(self):
        self.github.run.update(event="push", head_branch="main")
        self.github.runs = [dict(self.github.run, run_number=8), self.github.run]
        self.github.branch_sha = "bbb"
        self.github.annotations = [{"message": "The operation was canceled."}]
        self.assertEqual(self.reruns(), [])

    def test_manual_cancel_before_a_runner(self):
        self.github.annotations = [{"message": "The operation was canceled."}]
        self.assertEqual(self.reruns(), [])

    def test_outdated_commit_or_closed_pull_request(self):
        self.github.pulls[0]["head"]["sha"] = "bbb"
        self.assertEqual(self.reruns(), [])
        self.github.pulls = []
        self.assertEqual(self.reruns(), [])

    def test_pull_request_on_the_second_page(self):
        other = {"head": {"sha": "zzz", "ref": "other", "repo": None}}
        self.github.pulls = [other] * 100 + self.github.pulls
        self.assertEqual(len(self.reruns()), 1)

    def test_push_to_a_branch_that_moved_on(self):
        self.github.run.update(event="push", head_branch="main")
        self.github.branch_sha = "bbb"
        self.assertEqual(self.reruns(), [])
        self.github.branch_sha = "aaa"
        self.assertEqual(len(self.reruns()), 1)

    def test_push_to_a_deleted_branch(self):
        self.github.run["event"] = "push"
        self.github.errors = {"/git/ref/heads/feature": 404}
        self.assertEqual(self.reruns(), [])
        self.assertIn("- NO: the branch is still at this commit (the branch was deleted)\n", self.report)
        self.assertIn("Decision: do not re-run\n", self.report)

    def test_other_errors_of_github_fail_the_job(self):
        self.github.run["event"] = "push"
        for path, code in (("/git/ref/heads/", 403), ("/git/ref/heads/", 500), ("/git/ref/heads/", 503),
                           ("/actions/runs/5", 404), ("/check-runs/", 404), ("/actions/workflows/", 404)):
            with self.subTest(path=path, code=code):
                self.github.errors = {path: code}
                with self.assertRaises(urllib.error.HTTPError) as caught:
                    self.reruns()
                self.assertEqual(caught.exception.code, code)
                self.assertEqual(self.github.reruns, [])

    def bench(self):
        self.github.run.update(path=".github/workflows/znotes-bench.yml", event="schedule", head_branch="main")
        self.github.jobs[0]["name"] = "bench"
        self.github.pulls = []
        self.github.branch_sha = "bbb"  # main goes on during the night

    def test_nightly_benchmark_without_runner(self):
        self.bench()
        self.assertEqual(self.reruns(), ["/actions/runs/5/rerun"])

    def test_nightly_benchmark_has_a_limit_of_attempts(self):
        self.bench()
        self.github.run["run_attempt"] = 4
        self.assertEqual(self.reruns(), [])

    def test_nightly_benchmark_that_failed_or_ran_out_of_time(self):
        self.bench()
        for conclusion in ("failure", "cancelled"):
            with self.subTest(conclusion=conclusion):
                self.github.jobs[0].update(conclusion=conclusion, runner_id=3, runner_name="r", steps=[{}])
                self.assertEqual(self.reruns(), [])

    def test_benchmark_started_by_hand(self):
        self.bench()
        self.github.run["event"] = "workflow_dispatch"
        self.assertEqual(self.reruns(), [])

    def test_benchmark_of_the_next_night(self):
        self.bench()
        self.github.runs = [dict(self.github.run, run_number=8)]
        self.assertEqual(self.reruns(), [])

    def test_workflow_follows_both(self):
        self.assertIn("workflows: [znotes, znotes-bench]\n", WORKFLOW.read_text())

    def test_newer_run_of_the_same_branch(self):
        self.github.runs = [dict(self.github.run, run_number=8), self.github.run]
        self.assertEqual(self.reruns(), [])

    def test_newer_run_of_a_fork_with_the_same_branch_name(self):
        self.github.runs = [dict(self.github.run, run_number=8, head_repository={"full_name": "fork/repo"})]
        self.assertEqual(len(self.reruns()), 1)

    def test_run_still_in_progress_or_of_another_workflow(self):
        self.github.run["status"] = "in_progress"
        self.assertEqual(self.reruns(), [])
        self.github.run.update(status="completed", path=".github/workflows/leak-check.yml")
        self.assertEqual(self.reruns(), [])


if __name__ == "__main__":
    unittest.main()
