#!/usr/bin/env python3
"""Cancels the older runs of main that still wait for a macOS runner (.github/workflows/znotes.yml, job `supersede-older`).

A run that got a macOS runner, even on Intel, goes on to its end. The run of the commit at the head of main is never
cancelled, and neither is a re-run by hand: that is how the commit that broke main is found.
With DRY_RUN=true shows what would be cancelled and changes nothing.
"""
from __future__ import annotations

import json
import os
import time
import urllib.error
import urllib.parse
import urllib.request

from intel_fallback import ARM, AUTOMATIC, INTEL

WORKFLOW = "znotes.yml"


def github(path, method="GET", **query):
    url = os.environ.get("GITHUB_API_URL", "https://api.github.com") + "/repos/" + os.environ["GITHUB_REPOSITORY"] + path
    if query:
        url += "?" + urllib.parse.urlencode(query)
    request = urllib.request.Request(url, method=method, headers={
        "Authorization": "Bearer " + os.environ["GITHUB_TOKEN"],
        "Accept": "application/vnd.github+json",
    })
    for pause in (2, 10, None):
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                body = response.read()
            return json.loads(body) if body else None
        except OSError as error:  # an answer of GitHub other than 200, no network
            if pause is None or getattr(error, "code", 500) < 500:
                raise
        time.sleep(pause)


def has_runner(api, run):
    jobs = api(f"/actions/runs/{int(run['id'])}/jobs", filter="latest", per_page=100)["jobs"]
    return any(job["name"] in (ARM, INTEL) and (job.get("runner_id") or job.get("runner_name") or job.get("steps"))
               for job in jobs)


def cancel(api, run):
    try:
        api(f"/actions/runs/{int(run['id'])}/cancel", method="POST")
    except urllib.error.HTTPError as error:
        if error.code != 409:  # the run is already over
            raise


def supersede(api, env):
    """Returns [(run, what was done)] for the unfinished older runs."""
    branch = env["GITHUB_REF_NAME"]
    head = api("/git/ref/heads/" + urllib.parse.quote(branch))["object"]["sha"]
    runs = api(f"/actions/workflows/{WORKFLOW}/runs", branch=branch, event="push", per_page=100)["workflow_runs"]
    done = []
    for run in runs:
        if run["status"] == "completed" or run["run_number"] >= int(env["GITHUB_RUN_NUMBER"]):
            continue
        if run["head_sha"] == head:  # two pushes at once may be numbered in the wrong order
            result = "left alone: its commit is the head of the branch"
        elif run["run_attempt"] > 1 and run["triggering_actor"]["login"] != AUTOMATIC:
            result = "left alone: re-run by hand"
        elif has_runner(api, run):  # asked right before the cancel: a runner may come at any moment
            result = "left alone: it has a macOS runner"
        elif env.get("DRY_RUN") == "true":
            result = "would be cancelled: no macOS runner yet"
        else:
            cancel(api, run)
            result = "cancelled: no macOS runner yet"
        done.append((run, result))
    return done


def main():
    lines = [f"- run {run['id']} ({run['head_sha'][:7]}): {result}" for run, result in supersede(github, os.environ)]
    report = "\n".join(["Older runs of this branch:"] + (lines or ["- none"]))
    print(report)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
            summary.write(report + "\n")


if __name__ == "__main__":
    main()
