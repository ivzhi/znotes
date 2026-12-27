"""Tests of scripts/supersede_main.py and of the job in .github/workflows/znotes.yml that uses it."""
import pathlib
import unittest
import urllib.error

import supersede_main

WORKFLOW = pathlib.Path(__file__).resolve().parent.parent / ".github/workflows/znotes.yml"


def job(name, status="queued", conclusion=None, runner=""):
    return {"name": name, "status": status, "conclusion": conclusion, "runner_id": 3 if runner else 0,
            "runner_name": runner, "steps": [{}] if runner else []}


class SupersedeMainTests(unittest.TestCase):
    """Run 8 has just started; run 7 of an older commit waits for macos-15. Each test changes one thing about it."""

    def setUp(self):
        self.env = {"GITHUB_REF_NAME": "main", "GITHUB_RUN_NUMBER": "8"}
        self.new = self.run_of(8, "bbb")
        self.old = self.run_of(7, "aaa")
        self.runs = [self.new, self.old]
        self.jobs = {7: [job("supersede-older", "completed", "success", runner="l"), job("build-and-test")]}
        self.head = "bbb"
        self.cancel_error = None
        self.cancelled = []

    @staticmethod
    def run_of(number, sha):
        return {"id": number, "run_number": number, "run_attempt": 1, "status": "queued", "head_sha": sha,
                "triggering_actor": {"login": "someone"}}

    def api(self, path, method="GET", **query):
        if method == "POST":
            self.assertTrue(path.endswith("/cancel"), path)
            self.cancelled.append(int(path.split("/")[3]))
            if self.cancel_error:
                raise urllib.error.HTTPError(path, self.cancel_error, "error", None, None)
            return None
        if path == "/git/ref/heads/main":
            return {"object": {"sha": self.head}}
        if path == "/actions/workflows/znotes.yml/runs":
            self.assertEqual((query["branch"], query["event"]), ("main", "push"))  # never the runs of pull requests
            return {"workflow_runs": self.runs}
        self.assertEqual(query["filter"], "latest")
        return {"jobs": self.jobs[int(path.split("/")[3])]}

    def supersede(self):
        supersede_main.supersede(self.api, self.env)
        return self.cancelled

    def test_older_run_without_a_runner(self):
        self.assertEqual(self.supersede(), [7])

    def test_several_older_runs(self):
        self.runs.append(self.run_of(6, "999"))
        self.jobs[6] = []  # its jobs are not created yet
        self.assertEqual(self.supersede(), [7, 6])

    def test_started_run_goes_on(self):
        self.old["status"] = "in_progress"
        self.jobs[7] = [job("build-and-test", "in_progress", runner="m")]
        self.assertEqual(self.supersede(), [])

    def test_run_that_waits_for_intel(self):
        self.old["status"] = "in_progress"
        self.jobs[7] = [job("build-and-test", "completed", "cancelled"),
                        job("intel-needed", "completed", "success", runner="l"), job("build-and-test-intel")]
        self.assertEqual(self.supersede(), [7])

    def test_run_that_works_on_intel(self):
        self.jobs[7] = [job("build-and-test", "completed", "cancelled"),
                        job("build-and-test-intel", "in_progress", runner="i")]
        self.assertEqual(self.supersede(), [])

    def test_newer_and_finished_runs(self):
        self.env["GITHUB_RUN_NUMBER"] = "7"  # an older run, late or re-run, does not touch the newer one
        self.assertEqual(self.supersede(), [])
        self.env["GITHUB_RUN_NUMBER"] = "8"
        self.old["status"] = "completed"
        self.assertEqual(self.supersede(), [])

    def test_head_of_the_branch_with_an_older_number(self):
        self.head = "aaa"
        self.assertEqual(self.supersede(), [])

    def test_rerun_by_hand_stays_and_automatic_does_not(self):
        self.old["run_attempt"] = 2
        self.assertEqual(self.supersede(), [])
        self.old["triggering_actor"] = {"login": "github-actions[bot]"}
        self.assertEqual(self.supersede(), [7])

    def test_dry_run(self):
        self.env["DRY_RUN"] = "true"
        self.assertEqual(self.supersede(), [])

    def test_run_that_ended_before_the_cancel(self):
        self.cancel_error = 409
        self.assertEqual(self.supersede(), [7])

    def test_other_errors_are_not_hidden(self):
        self.cancel_error = 403
        with self.assertRaises(urllib.error.HTTPError):
            self.supersede()

    def test_job_of_the_workflow(self):
        text = WORKFLOW.read_text()
        self.assertIn("\n  supersede-older:\n    if: ${{ github.event_name == 'push' }}\n", text)
        self.assertIn("run: python3 scripts/supersede_main.py\n", text)


if __name__ == "__main__":
    unittest.main()
