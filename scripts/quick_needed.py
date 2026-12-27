#!/usr/bin/env python3
"""Decides whether a push needs the job `quick` (.github/workflows/znotes-quick.yml, job `quick-needed`).

No if the full check of a pull request (znotes.yml) runs on the same commit: it builds and tests the same code, and macOS
runners are scarce. The pull request is usually opened right after the push, so the script waits a little for that run.
One opened later is handled by quick-superseded.yml. If GitHub does not answer, the check runs.
Writes `quick=true` or `quick=false` to GITHUB_OUTPUT.
"""
from __future__ import annotations

import json
import os
import time
import urllib.parse
import urllib.request

FULL = "znotes.yml"
PAUSES = (5,) * 6 + (None,)  # in 40 pull requests the run appeared within 10 seconds, or after more than 5 minutes


def github(path, **query):
    url = os.environ.get("GITHUB_API_URL", "https://api.github.com") + "/repos/" + os.environ["GITHUB_REPOSITORY"] + path
    request = urllib.request.Request(url + "?" + urllib.parse.urlencode(query), headers={
        "Authorization": "Bearer " + os.environ["GITHUB_TOKEN"],
        "Accept": "application/vnd.github+json",
    })
    with urllib.request.urlopen(request, timeout=10) as response:
        return json.loads(response.read())


def decide(api, env, sleep=time.sleep):
    """Returns (run the quick check?, explanation)."""
    error = None
    for pause in PAUSES:
        try:
            runs = api(f"/actions/workflows/{FULL}/runs", head_sha=env["GITHUB_SHA"], event="pull_request", per_page=100)
            for run in runs["workflow_runs"]:
                # The run of a fork may wait for an approval that never comes.
                if (run.get("head_repository") or {}).get("full_name") == env["GITHUB_REPOSITORY"]:
                    return False, f"the full check of a pull request is on this commit: run {run['id']}"
            error = None
        except (OSError, ValueError) as caught:  # an answer of GitHub other than 200, no network, a broken answer
            error = caught
        if pause:
            sleep(pause)
    return True, f"GitHub did not answer: {error}" if error else "no pull request runs the full check on this commit"


def main():
    quick, reason = decide(github, os.environ)
    line = f"Quick check: {'yes' if quick else 'no'} — {reason}"
    print(line)
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        output.write(f"quick={'true' if quick else 'false'}\n")
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
        summary.write(line + "\n")


if __name__ == "__main__":
    main()
