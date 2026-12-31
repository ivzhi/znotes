#!/usr/bin/env python3
"""The draft of a release on GitHub (.github/workflows/release.yml). A person publishes it.

  draft_release.py check         fails if the tag GITHUB_REF_NAME is not "v" and the version of the app
                                 or its commit, which is checked out, is not in main; needs the full history
  draft_release.py draft FOLDER  puts the files of `make dist` into the draft of this tag, creates it if there is none

The draft of a tag is only one: another run replaces its files and keeps its title and text, which a person may have edited.
A published release is never changed. The text comes from znotes/docs/release-notes.md. Needs `gh` with GH_TOKEN.
"""
from __future__ import annotations

import hashlib
import json
import os
import pathlib
import plistlib
import subprocess
import sys
import tempfile
import zipfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
INFO = ROOT / "znotes/Resources/Info.plist"
NOTES = ROOT / "znotes/docs/release-notes.md"
SUMS = "SHA256SUMS.txt"
MAIN = "refs/remotes/origin/main"


class Failed(Exception):
    pass


def gh(*arguments: str) -> str:
    done = subprocess.run(["gh", *arguments], capture_output=True, text=True)
    if done.returncode:
        raise Failed(f"gh {' '.join(arguments[:2])} failed: {done.stderr.strip()}")
    return done.stdout


def check_tag(tag: str, info: pathlib.Path = INFO) -> str:
    """The version of the app."""
    version = plistlib.loads(info.read_bytes())["CFBundleShortVersionString"]
    if tag != f"v{version}":
        raise Failed(f"the tag is {tag}, but CFBundleShortVersionString is {version}: expected v{version}")
    return version


def check_in_main(tag: str, repository: pathlib.Path = ROOT) -> None:
    """The commit of the tag is HEAD: the jobs check out and build it."""
    done = subprocess.run(["git", "merge-base", "--is-ancestor", "HEAD", MAIN], cwd=repository, capture_output=True, text=True)
    if done.returncode == 1:
        raise Failed(f"the commit of the tag {tag} is not in main: a release is built only from a commit of main")
    if done.returncode:
        raise Failed(f"cannot check that the commit of the tag {tag} is in main: {done.stderr.strip()}")


def check_files(folder: pathlib.Path, version: str) -> tuple[str, list[pathlib.Path]]:
    """The name of the image and the archives of the plugins. Every file has to have the right checksum."""
    found = {path.name: hashlib.sha256(path.read_bytes()).hexdigest() for path in folder.iterdir() if path.name != SUMS}
    listed = {}
    for line in (folder / SUMS).read_text(encoding="utf-8").splitlines():
        digest, name = line.split(maxsplit=1)
        listed[name] = digest
    if found != listed:
        raise Failed(f"{SUMS} does not fit the files: {', '.join(sorted(name for name, _ in found.items() ^ listed.items()))}")
    images = [name for name in found if name.endswith(".dmg")]
    if len(images) != 1 or not images[0].startswith(f"znotes-{version}-"):
        raise Failed(f"expected one image of znotes {version}, found: {', '.join(images) or 'none'}")
    return images[0], sorted(folder / name for name in found if name.endswith(".zip"))


def notes(image: str, archives: list[pathlib.Path], template: str) -> str:
    lines: dict[str, list[str]] = {"ru": [], "en": []}
    folders = []
    for archive in archives:
        with zipfile.ZipFile(archive) as opened:
            path = next(name for name in opened.namelist() if name.count("/") == 1 and name.endswith("/plugin.json"))
            plugin = json.loads(opened.read(path))
        folders.append(path.split("/")[0])
        about = plugin.get("description") or {}
        for language, rows in lines.items():
            text = about if isinstance(about, str) else about.get(language) or about.get("en") or ""
            rows.append(f"  - **{plugin['name']} {plugin['version']}:** `{archive.name}`" + (f". {text}" if text else ""))
    values = {"dmg": image, "plugins_ru": "\n".join(lines["ru"]), "plugins_en": "\n".join(lines["en"]),
              "example": folders[0] if folders else ""}
    for name, value in values.items():
        template = template.replace("{" + name + "}", value)
    return template


def draft(tag: str, repository: str, folder: pathlib.Path, run=gh) -> str:
    """What was done."""
    image, archives = check_files(folder, check_tag(tag))
    files = sorted(folder.iterdir())
    pages = json.loads(run("api", "--paginate", "--slurp", f"repos/{repository}/releases?per_page=100"))
    releases = [release for page in pages for release in page if release["tag_name"] == tag]
    if any(not release["draft"] for release in releases):
        raise Failed(f"{tag} is already published, it was not changed")
    if len(releases) > 1:
        raise Failed(f"there are {len(releases)} drafts of {tag}: delete the extra ones")
    paths = [str(path) for path in files]
    if not releases:
        with tempfile.TemporaryDirectory() as temporary:
            text = pathlib.Path(temporary, "notes.md")
            text.write_text(notes(image, archives, NOTES.read_text(encoding="utf-8")), encoding="utf-8")
            run("release", "create", tag, *paths, "--repo", repository, "--draft", "--verify-tag",
                "--title", f"znotes {tag[1:]}", "--notes-file", str(text))
        return f"the draft of {tag} is created"
    run("release", "upload", tag, *paths, "--repo", repository, "--clobber")
    for asset in releases[0]["assets"]:
        if asset["name"] not in {path.name for path in files}:
            run("release", "delete-asset", tag, asset["name"], "--repo", repository, "--yes")
    return f"the files of the draft of {tag} are replaced, its text is the same"


def main(arguments: list[str]) -> int:
    tag = os.environ["GITHUB_REF_NAME"]
    try:
        if arguments == ["check"]:
            version = check_tag(tag)
            check_in_main(tag)
            print(f"znotes {version}")
        elif len(arguments) == 2 and arguments[0] == "draft":
            print(draft(tag, os.environ["GITHUB_REPOSITORY"], pathlib.Path(arguments[1])))
        else:
            print(__doc__, file=sys.stderr)
            return 2
    except Failed as error:
        print(f"::error::{error}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
