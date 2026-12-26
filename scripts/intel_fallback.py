#!/usr/bin/env python3
"""Decides whether a znotes run needs the job on macos-15-intel (.github/workflows/znotes.yml, job `intel-needed`).

Yes only if GitHub gave `build-and-test` no macos-15 runner and the commit is still current. Failed tests, a timeout and
a cancel by hand do not count. One pass on Intel per run: an automatic re-run (rerun-unacquired.yml) does not repeat it,
a re-run by hand does. Writes `intel=true` or `intel=false` to GITHUB_OUTPUT.
"""
from __future__ import annotations

import json
import os
import time
import urllib.error
import urllib.parse
import urllib.request

ARM = "build-and-test"
INTEL = "build-and-test-intel"
MARKER = "was not acquired by Runner"
AUTOMATIC = "github-actions[bot]"


def github(path, **query):
    url = os.environ.get("GITHUB_API_URL", "https://api.github.com") + "/repos/" + os.environ["GITHUB_REPOSITORY"] + path
    if query:
        url += "?" + urllib.parse.urlencode(query)
    request = urllib.request.Request(url, headers={
        "Authorization": "Bearer " + os.environ["GITHUB_TOKEN"],
        "Accept": "application/vnd.github+json",
    })
    for pause in (2, 10, None):
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                return json.loads(response.read())
        except urllib.error.URLError as error:
            if pause is None or getattr(error, "code", 500) < 500:
                raise
            time.sleep(pause)


def unacquired(api, job, sleep):
    if job.get("runner_id") or job.get("runner_name") or job.get("steps"):
        return False
    # This runs seconds after the job ended: the annotation may be a little late.
    for pause in (5, 15, None):
        notes = api(f"/check-runs/{int(job['id'])}/annotations", per_page=100)
        if any(MARKER in (note.get("message") or "") for note in notes):
            return True
        if pause:
            sleep(pause)
    return False


def current(api, env):
    if env["GITHUB_EVENT_NAME"] == "pull_request":
        pull = api(f"/pulls/{int(env['PULL_REQUEST'])}")
        return pull["state"] == "open" and pull["head"]["sha"] == env["HEAD_SHA"]
    if env["GITHUB_EVENT_NAME"] == "push":
        try:
            ref = api("/git/ref/heads/" + urllib.parse.quote(env["GITHUB_REF_NAME"]))
        except urllib.error.HTTPError as error:
            if error.code != 404:
                raise
            return False  # the branch was deleted
        return ref["object"]["sha"] == env["HEAD_SHA"]
    return False


def decide(api, env, sleep=time.sleep):
    """Returns (run on Intel?, explanation)."""
    attempt = int(env["GITHUB_RUN_ATTEMPT"])
    jobs = api(f"/actions/runs/{int(env['GITHUB_RUN_ID'])}/jobs", filter="all", per_page=100)["jobs"]
    arm = [job for job in jobs if job["name"] == ARM and job["run_attempt"] == attempt]
    if len(arm) != 1 or not unacquired(api, arm[0], sleep):
        return False, f"{ARM} was not left without a runner"
    if env["TRIGGERING_ACTOR"] == AUTOMATIC and any(
            job["name"] == INTEL and job["run_attempt"] < attempt and job.get("runner_name") for job in jobs):
        return False, "this commit already ran on Intel in an earlier attempt"
    if not current(api, env):
        return False, "the commit is outdated, its branch was deleted or its pull request is closed"
    return True, "GitHub gave no macos-15 runner"


def main():
    intel, reason = decide(github, os.environ)
    line = f"Intel: {'yes' if intel else 'no'} — {reason}"
    print(line)
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        output.write(f"intel={'true' if intel else 'false'}\n")
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
        summary.write(line + "\n")


if __name__ == "__main__":
    main()
