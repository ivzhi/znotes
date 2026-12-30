#!/usr/bin/env python3
"""Moves pull requests that wait too long for a macos-15 runner to macos-15-intel, instead of the wait and not next to it.

`watch` (.github/workflows/early-intel.yml): one job for the whole repository. While pull requests wait for `build-and-test`,
it cancels a run that waited for WAIT and starts it again, if a macOS runner is free. Only whole runs can be cancelled.
`choose` (.github/workflows/znotes.yml, job `arm-needed`): in the attempt started that way skips `build-and-test`, so the job
on Intel takes its place. Writes `arm=true` or `arm=false` to GITHUB_OUTPUT.

Left to wait for macos-15: main, a run started again by hand, pull requests that touch ARM_ONLY.
"""
from __future__ import annotations

import datetime
import fnmatch
import http.client
import os
import sys
import time

from intel_fallback import ARM, AUTOMATIC, INTEL, unacquired
from supersede_main import cancel, github

FULL = ".github/workflows/znotes.yml"
CHOICE = "arm-needed"
WAIT = 20 * 60  # seconds
MACOS_RUNNERS = 5  # at once, for the whole account; only this repository is visible here
MAX_ATTEMPTS = 4  # as in rerun-unacquired.yml, which goes on if Intel gives no runner either

# A merge of these needs a green macos-15: CI, build scripts, dependencies. A folder ends with a slash.
ARM_ONLY = (".github/", "scripts/", "znotes/scripts/", "znotes/Resources/Info.plist", "znotes/Resources/znotes.entitlements")
ARM_ONLY_NAMES = ("Makefile", "Package.swift", "Package.resolved", "Cargo.toml", "Cargo.lock", "build.rs", "build.sh",
                  "rust-toolchain", "rust-toolchain.toml")
# Exceptions in these folders: neither the build nor the run of the tests depends on the processor through them.
# Which tests a change runs, notes for translators, benchmarks, the reference of Structurizr that is updated by hand.
# A folder ends with a slash, `*` is any text.
NOT_ARM_ONLY = ("znotes/scripts/test-map.ini", "znotes/scripts/l10n-values.json", "znotes/scripts/bench-*",
                "znotes/scripts/structurizr-reference.sh", "znotes/scripts/structurizr-reference/")

TICK = 180  # seconds; GITHUB_TOKEN has 1000 requests an hour for the whole repository
IDLE_TICKS = 3  # a run that ended without a runner is started again a minute later (rerun-unacquired.yml)
WATCH = 5.5 * 60 * 60  # seconds, the limit of a job is 6 hours. The next job already waits in the concurrency group.
# An answer other than 200 or no network, an answer cut short, broken JSON.
ERRORS = (OSError, http.client.HTTPException, ValueError)
SETTLE_PAUSE = 3  # seconds
SETTLE_POLLS = 200


def age(job, now):
    created = datetime.datetime.fromisoformat(job["created_at"].replace("Z", "+00:00"))
    return now - created.timestamp()


def has_runner(job):
    return bool(job.get("runner_id") or job.get("runner_name") or job.get("steps"))


def jobs_of(api, run):
    return api(f"/actions/runs/{int(run['id'])}/jobs", filter="latest", per_page=100)["jobs"]


def waiting_job(jobs):
    """The job that waits for macos-15, or None. A branch with an older znotes.yml has no CHOICE and cannot be moved."""
    if not any(job["name"] == CHOICE for job in jobs):
        return None
    return next((job for job in jobs
                 if job["name"] == ARM and job["status"] not in ("completed", "in_progress") and not has_runner(job)), None)


def watched(run):
    return (run["path"].split("@")[0] == FULL and run["event"] == "pull_request" and run["run_attempt"] < MAX_ATTEMPTS
            and (run["run_attempt"] == 1 or run["triggering_actor"]["login"] == AUTOMATIC))


def active_runs(api):
    runs = {}
    for status in ("queued", "in_progress"):
        for run in api("/actions/runs", status=status, per_page=100)["workflow_runs"]:
            runs[run["id"]] = run
    return list(runs.values())


def taken(jobs):
    """macOS runners in use, and those that jobs on Intel wait for: a free runner is given to one pull request only."""
    count = 0
    for job in jobs:
        labels = job.get("labels") or []
        if job["status"] == "completed" or not any(label.startswith("macos") for label in labels):
            continue
        count += has_runner(job) or job["status"] == "in_progress" or any(label.endswith("-intel") for label in labels)
    return count


def pull_request(api, run):
    """The number of the open pull request with this commit at its head, or None."""
    def key(sha, ref, repo):
        return sha, ref, (repo or {}).get("full_name")

    head = key(run["head_sha"], run["head_branch"], run.get("head_repository"))
    page = 1
    while True:
        pulls = api("/pulls", state="open", per_page=100, page=page)
        for pull in pulls:
            if key(pull["head"]["sha"], pull["head"]["ref"], pull["head"]["repo"]) == head:
                return pull["number"]
        if len(pulls) < 100:
            return None
        page += 1


def matches(path, rules):
    return any(path.startswith(rule) if rule.endswith("/") else fnmatch.fnmatchcase(path, rule) for rule in rules)


def arm_only(path):
    if path.rsplit("/", 1)[-1] in ARM_ONLY_NAMES:
        return True
    return matches(path, ARM_ONLY) and not matches(path, NOT_ARM_ONLY)


def needs_arm(api, number):
    page = 1
    while page <= 30:  # GitHub lists 3000 files at most
        files = api(f"/pulls/{int(number)}/files", per_page=100, page=page)
        if any(arm_only(path) for file in files for path in (file["filename"], file.get("previous_filename")) if path):
            return True
        if len(files) < 100:
            return False
        page += 1
    return True


def newer_run(api, run):
    runs = api(f"/actions/workflows/{int(run['workflow_id'])}/runs",
               branch=run["head_branch"], event=run["event"], per_page=100)["workflow_runs"]
    repo = (run.get("head_repository") or {}).get("full_name")
    return any(other["run_number"] > run["run_number"] and (other.get("head_repository") or {}).get("full_name") == repo
               for other in runs)


def move(api, run, sleep):
    """Cancels the run and starts it again. After the cancel no error of GitHub may stop this: the check would be lost."""
    path = f"/actions/runs/{int(run['id'])}"
    if not waiting_job(jobs_of(api, run)):  # asked right before the cancel: a runner may come at any moment
        return "left alone: it is not waiting any more"
    asked = False
    error = None
    for _ in range(SETTLE_POLLS):
        try:
            if not asked:
                cancel(api, run)  # an answer may be lost although it worked, so a failure is not the end either
                asked = True
            state = api(path)
            if state["run_attempt"] > run["run_attempt"]:
                return "moved to Intel"
            if state["status"] == "completed":
                # GitHub may refuse the runner just before the cancel: that ends as a failure, and nothing was checked.
                checked = any(job["name"] in (ARM, INTEL) and has_runner(job) for job in jobs_of(api, run))
                if state["conclusion"] != "cancelled" and (checked or state["conclusion"] == "success"):
                    return f"left alone: it ended as {state['conclusion']}"
                if newer_run(api, run):  # they share a concurrency group: the older one would cancel the newer
                    return "not started again: there is a newer run"
                api(path + "/rerun", method="POST")
                return "moved to Intel"
        except ERRORS as caught:
            error = caught
        sleep(SETTLE_PAUSE)
    raise SystemExit(f"run {run['id']} may be cancelled and not started again, look at it by hand: gh run rerun {run['id']} ({error})")


def tick(api, now, files, sleep, dry_run=False):
    """One look at the queue. Returns (does anything wait?, [what was done])."""
    runs = active_runs(api)
    jobs = {}
    late = []
    waits = False
    for run in runs:
        if not watched(run):
            continue
        jobs[run["id"]] = jobs_of(api, run)
        job = waiting_job(jobs[run["id"]])
        if not job:
            # The jobs of a new run appear a little later, and those of an attempt on Intel need no watch.
            waits = waits or not jobs[run["id"]]
            continue
        if files.get(run["head_sha"]):  # already reported
            continue
        waits = True
        if age(job, now) > WAIT:
            late.append((age(job, now), run))
    report = []
    free = None
    for waited, run in sorted(late, key=lambda item: -item[0]):
        name = f"run {run['id']} ({run['head_sha'][:7]}), {int(waited // 60)} min"
        number = pull_request(api, run)
        if number is None:
            files[run["head_sha"]] = True  # nobody needs its result
            report.append(f"{name}: left alone: no open pull request has this commit at its head")
            continue
        if run["head_sha"] not in files:
            files[run["head_sha"]] = needs_arm(api, number)
        if files[run["head_sha"]]:
            report.append(f"{name}: left alone: its files need macos-15")
            continue
        if free is None:
            for other in runs:
                if other["id"] not in jobs:
                    jobs[other["id"]] = jobs_of(api, other)
            free = MACOS_RUNNERS - sum(taken(found) for found in jobs.values())
        if free <= 0:
            report.append(f"{name}: waits on: no free macOS runner")
            continue
        result = "would be moved to Intel" if dry_run else move(api, run, sleep)
        if not result.startswith("left alone: it ended"):
            free -= 1
        report.append(f"{name}: {result}")
    return waits, report


def watch(api, sleep=time.sleep, clock=time.time, dry_run=False):
    start = clock()
    files = {}  # commit: do its files need macos-15
    idle = errors = 0
    while True:
        try:
            waits, report = tick(api, clock(), files, sleep, dry_run)
            errors = 0
        except ERRORS as error:
            errors += 1
            if errors == 5:
                raise
            waits, report = True, [f"GitHub did not answer: {error}"]
        for line in report or (["nothing to move"] if dry_run else []):
            say(line)
        idle = 0 if waits else idle + 1
        if dry_run or idle >= IDLE_TICKS or clock() - start > WATCH:
            return
        sleep(TICK)


def say(line):
    print(time.strftime("%H:%M:%S", time.gmtime()), line, flush=True)
    # The summary has only the moves: a wait is repeated every few minutes.
    if os.environ.get("GITHUB_STEP_SUMMARY") and "waits on" not in line:
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
            summary.write(f"- {line}\n")


def moved(api, env):
    """Was the previous attempt cancelled by `watch`? The other automatic re-run follows only a refusal of GitHub."""
    attempt = int(env["GITHUB_RUN_ATTEMPT"])
    if attempt < 2 or env["GITHUB_EVENT_NAME"] != "pull_request" or env["TRIGGERING_ACTOR"] != AUTOMATIC:
        return False
    jobs = api(f"/actions/runs/{int(env['GITHUB_RUN_ID'])}/attempts/{attempt - 1}/jobs", per_page=100)["jobs"]
    # With a runner too: it may have come between the last look and the cancel.
    return any(job["name"] == ARM and job["conclusion"] == "cancelled" and not unacquired(api, job, lambda _: None)
               for job in jobs)


def choose(api, env):
    intel = moved(api, env)
    line = "macos-15 was not given in time, the commit is checked on Intel" if intel else "The commit waits for macos-15"
    print(line)
    with open(env["GITHUB_OUTPUT"], "a") as output:
        output.write(f"arm={'false' if intel else 'true'}\n")
    with open(env["GITHUB_STEP_SUMMARY"], "a") as summary:
        summary.write(line + "\n")


if __name__ == "__main__":
    if sys.argv[1:] == ["choose"]:
        choose(github, os.environ)
    elif sys.argv[1:] == ["watch"]:
        watch(github, dry_run=os.environ.get("DRY_RUN") != "false")
    else:
        raise SystemExit("usage: early_intel.py choose|watch")
