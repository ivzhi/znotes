#!/usr/bin/env python3
"""Tests of scripts/clean_test_temp.py: python3 scripts/test_clean_test_temp.py"""
import os
import pathlib
import tempfile
import time
import unittest

import clean_test_temp

ID = "0EF56716-4444-4ABC-8DEF-0123456789AB"
OF_TESTS = [f"znotes-bar-{ID}", f"!znotes-tree-{ID[:8]}", f"zn-l-{ID[:8]}", f"!zn-l-{ID[:8]}", f"znotes-move-{ID[:8]}-new",
            f"znotes-markdown-e2e-{ID}", f"znotes-panel-fixture-{ID}.dylib", f"fixture-cache-{ID}.dylib",
            f"znotes-fixture-cache-{ID}"]
OTHERS = ["znotes", "znotes-notes", f"znotes-bar-{ID}.txt", ID, f"other-{ID}", "zn-c-12345", f"my-znotes-{ID}"]


class Clean(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = pathlib.Path(temp.name)

    def make(self, names, age):
        for name in names:
            path = self.folder / name
            if "." in name:
                path.write_text("x")
            else:
                (path / "inside").mkdir(parents=True)
            then = time.time() - age
            os.utime(path, (then, then))

    def left(self):
        return sorted(os.listdir(self.folder))

    def test_only_old_entries_of_the_tests_are_removed(self):
        self.make(OF_TESTS + OTHERS, age=2 * clean_test_temp.AGE)
        self.assertEqual(clean_test_temp.clean(self.folder, time.time()), len(OF_TESTS))
        self.assertEqual(self.left(), sorted(OTHERS))

    def test_a_run_that_goes_on_keeps_its_folders(self):
        self.make(OF_TESTS, age=60)
        self.assertEqual(clean_test_temp.clean(self.folder, time.time()), 0)
        self.assertEqual(self.left(), sorted(OF_TESTS))

    def test_the_shared_folder_of_the_tree_tests_is_cleaned_after_an_hour(self):
        names = OF_TESTS[:2]
        self.folder = self.folder / clean_test_temp.SHARED
        self.make(names[:1], age=2 * clean_test_temp.SHARED_AGE)
        self.make(names[1:], age=60)
        self.assertEqual(clean_test_temp.clean_temporary(self.folder.parent, time.time()), 1)
        self.assertEqual(self.left(), names[1:])


if __name__ == "__main__":
    unittest.main()
