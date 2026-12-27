"""Tests of scripts/quick_needed.py and of .github/workflows/znotes-quick.yml that uses it."""
import pathlib
import unittest
import urllib.error

import quick_needed

WORKFLOWS = pathlib.Path(__file__).resolve().parent.parent / ".github/workflows"
FULL = {"id": 9, "status": "queued", "conclusion": None, "head_repository": {"full_name": "owner/repo"}}


class QuickNeededTests(unittest.TestCase):
    def setUp(self):
        self.answers = [[]]  # one per request, the last one repeats
        self.pauses = []

    def api(self, path, **query):
        self.assertEqual(path, "/actions/workflows/znotes.yml/runs")
        self.assertEqual((query["head_sha"], query["event"]), ("aaa", "pull_request"))
        answer = self.answers.pop(0) if len(self.answers) > 1 else self.answers[0]
        if isinstance(answer, Exception):
            raise answer
        return {"workflow_runs": answer}

    def decide(self):
        return quick_needed.decide(self.api, {"GITHUB_SHA": "aaa", "GITHUB_REPOSITORY": "owner/repo"}, self.pauses.append)

    def test_branch_without_a_pull_request(self):
        self.assertTrue(self.decide()[0])
        self.assertLessEqual(sum(self.pauses), 60)

    def test_full_check_waits_runs_or_is_over(self):
        for status in ("queued", "pending", "in_progress", "completed"):
            with self.subTest(status=status):
                self.answers = [[dict(FULL, status=status)]]
                self.assertFalse(self.decide()[0])
        self.assertEqual(self.pauses, [])

    def test_pull_request_opened_right_after_the_push(self):
        self.answers = [[], [], [FULL]]
        self.assertFalse(self.decide()[0])

    def test_pull_request_of_a_fork(self):
        self.answers = [[dict(FULL, head_repository={"full_name": "fork/repo"}), dict(FULL, head_repository=None)]]
        self.assertTrue(self.decide()[0])

    def test_github_does_not_answer(self):
        self.answers = [urllib.error.HTTPError("", 503, "error", None, None)]
        quick, reason = self.decide()
        self.assertTrue(quick)
        self.assertIn("did not answer", reason)
        self.answers = [TimeoutError(), [FULL]]
        self.assertFalse(self.decide()[0])

    def test_workflow(self):
        text = (WORKFLOWS / "znotes-quick.yml").read_text()
        self.assertTrue((WORKFLOWS / quick_needed.FULL).exists())
        self.assertIn("needs: quick-needed\n", text)
        self.assertIn("if: ${{ !cancelled() && needs.quick-needed.outputs.quick != 'false' }}\n", text)
        self.assertNotIn(": write", text)


if __name__ == "__main__":
    unittest.main()
