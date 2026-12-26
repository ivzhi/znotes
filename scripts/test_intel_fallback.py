"""Tests of scripts/intel_fallback.py and of the jobs in .github/workflows/znotes.yml that use it."""
import pathlib
import unittest
import urllib.error

import intel_fallback

WORKFLOW = pathlib.Path(__file__).resolve().parent.parent / ".github/workflows/znotes.yml"
NOT_ACQUIRED = "The job was not acquired by Runner of type hosted even after multiple attempts"


def job(name, attempt=1, runner="", conclusion="cancelled"):
    return {"id": 10, "name": name, "run_attempt": attempt, "conclusion": conclusion, "runner_id": 7 if runner else 0,
            "runner_name": runner, "steps": [{}] if runner else []}


class IntelFallbackTests(unittest.TestCase):
    """A pull request whose job got no runner; each test changes one thing about it."""

    def setUp(self):
        self.env = {"GITHUB_EVENT_NAME": "pull_request", "GITHUB_RUN_ID": "5", "GITHUB_RUN_ATTEMPT": "1",
                    "GITHUB_REF_NAME": "8/merge", "PULL_REQUEST": "8", "HEAD_SHA": "aaa", "TRIGGERING_ACTOR": "someone"}
        self.jobs = [job("build-and-test")]
        self.annotations = [[{"message": NOT_ACQUIRED}]]  # one answer per request, the last one repeats
        self.pull = {"state": "open", "head": {"sha": "aaa"}}
        self.branch_sha = "aaa"
        self.branch_error = None

    def api(self, path, **query):
        if path.endswith("/annotations"):
            return self.annotations.pop(0) if len(self.annotations) > 1 else self.annotations[0]
        if path == "/actions/runs/5/jobs":
            self.assertEqual(query["filter"], "all")
            return {"jobs": self.jobs}
        if path == "/pulls/8":
            return self.pull
        self.assertEqual(path, "/git/ref/heads/main")
        if self.branch_error:
            raise urllib.error.HTTPError(path, self.branch_error, "error", None, None)
        return {"object": {"sha": self.branch_sha}}

    def intel(self):
        return intel_fallback.decide(self.api, self.env, sleep=lambda _: None)[0]

    def push(self):
        self.env.update(GITHUB_EVENT_NAME="push", GITHUB_REF_NAME="main", PULL_REQUEST="")

    def second_attempt(self, actor):
        self.jobs = [job("build-and-test"), job("build-and-test-intel", runner="r", conclusion="success"),
                     job("build-and-test", attempt=2)]
        self.env.update(GITHUB_RUN_ATTEMPT="2", TRIGGERING_ACTOR=actor)

    def test_no_runner(self):
        self.assertTrue(self.intel())

    def test_late_annotation(self):
        self.annotations.insert(0, [])
        self.assertTrue(self.intel())

    def test_timeout_or_cancel_after_the_start(self):
        self.jobs = [job("build-and-test", runner="r")]
        self.assertFalse(self.intel())

    def test_cancel_by_hand_before_a_runner(self):
        self.annotations = [[{"message": "The operation was canceled."}]]
        self.assertFalse(self.intel())

    def test_outdated_commit_or_closed_pull_request(self):
        self.pull["head"]["sha"] = "bbb"
        self.assertFalse(self.intel())
        self.pull = {"state": "closed", "head": {"sha": "aaa"}}
        self.assertFalse(self.intel())

    def test_push(self):
        self.push()
        self.assertTrue(self.intel())
        self.branch_sha = "bbb"
        self.assertFalse(self.intel())

    def test_push_to_a_deleted_branch(self):
        self.push()
        self.branch_error = 404
        self.assertFalse(self.intel())

    def test_other_errors_about_the_branch_are_not_hidden(self):
        self.push()
        for code in (403, 500):
            with self.subTest(code=code):
                self.branch_error = code
                with self.assertRaises(urllib.error.HTTPError):
                    self.intel()

    def test_automatic_rerun_does_not_repeat_intel(self):
        self.push()
        self.second_attempt("github-actions[bot]")
        self.assertFalse(self.intel())

    def test_rerun_by_hand_repeats_intel(self):
        self.second_attempt("someone")
        self.assertTrue(self.intel())

    def test_automatic_rerun_after_no_runner_on_intel(self):
        self.second_attempt("github-actions[bot]")
        self.jobs[1] = job("build-and-test-intel")
        self.assertTrue(self.intel())

    def test_earlier_attempt_does_not_speak_for_this_one(self):
        self.jobs = [job("build-and-test"), job("build-and-test", attempt=2, runner="r", conclusion="failure")]
        self.env["GITHUB_RUN_ATTEMPT"] = "2"
        self.assertFalse(self.intel())

    def test_job_names_of_the_workflow(self):
        text = WORKFLOW.read_text()
        for name in (intel_fallback.ARM, intel_fallback.INTEL):
            self.assertIn(f"\n  {name}:\n", text)


if __name__ == "__main__":
    unittest.main()
