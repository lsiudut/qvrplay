#!/usr/bin/env python3
"""Resolve QVR Play's public version once, before exporting sources."""
import argparse
import json
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
NUMBER = r"(?:0|[1-9][0-9]*)"
BASE = rf"{NUMBER}\.{NUMBER}\.{NUMBER}"
TAG = re.compile(rf"v({BASE})(?:-rc\.([1-9][0-9]*))?")


def git(*args):
    return subprocess.check_output(
        ["git", "--no-optional-locks", "-C", str(ROOT), *args], text=True
    ).strip()


def numbers(base):
    return tuple(map(int, base.split(".")))


def tag_order(tag):
    base, rc = TAG.fullmatch(tag).groups()
    return numbers(base), rc is None, int(rc or 0)


def history():
    # Keep both lightweight and annotated tags, excluding tags on merged branches.
    tags = {}
    for line in git("for-each-ref", "--format=%(refname:strip=2) %(objectname) %(*objectname)",
                    "refs/tags/v*").splitlines():
        name, *objects = line.split()
        if TAG.fullmatch(name):
            tags.setdefault(objects[-1], []).append(name)
    commits = git("rev-list", "--first-parent", "HEAD").splitlines()
    for distance, commit in enumerate(commits):
        if commit in tags:
            names = sorted(tags[commit], key=tag_order, reverse=True)
            if distance == 0 and len(names) != 1:
                raise ValueError(f"Ambiguous version tags at {commit[:10]}: {names}")
            # Compare the newest tag with its predecessor, even when the
            # manifest has stayed unchanged for several releases.
            previous = next((tags[c] for c in commits[distance + 1:] if c in tags), [])
            for earlier in previous:
                if tag_order(names[0]) <= tag_order(earlier):
                    raise ValueError(f"{names[0]} must be newer than {earlier}")
            # Keep Android builds increasing across RC tags. Only a final
            # release starts a new counter.
            since_final = distance
            if "-rc." in names[0]:
                since_final = next((i for i in range(distance + 1, len(commits))
                                    if any("-rc." not in t for t in tags.get(commits[i], []))),
                                   len(commits))
            return distance, names[0], since_final
    return len(commits), None, len(commits)


def resolve(committed=False):
    repo = (ROOT / ".git").exists()
    manifest = (git("show", "HEAD:Cargo.toml") if repo and committed
                else (ROOT / "Cargo.toml").read_text())
    match = re.search(rf'^version\s*=\s*"({BASE})"', manifest.split("[package]", 1)[1], re.M)
    if not match:
        raise ValueError("Expected a major.minor.patch version in Cargo.toml")
    base = match[1]
    dirty = False
    sha = tag = None
    distance = since_final = 0
    rc = None
    if repo:
        sha = git("rev-parse", "HEAD")[:10]
        dirty = not committed and bool(git("status", "--porcelain", "--untracked-files=no"))
        distance, tag, since_final = history()
        if tag is None and git("rev-parse", "--is-shallow-repository") == "true":
            distance = since_final = 0
        if tag:
            tagged, rc = TAG.fullmatch(tag).groups()
            if numbers(tagged) < numbers(base):
                if distance == 0 and not dirty:
                    raise ValueError(f"{tag} is older than Cargo.toml {base}")
                # An explicit newer development target supersedes an old RC.
                rc = None
            else:
                base = tagged
            if base == tagged and not rc and (dirty or distance):
                major, minor, patch = base.split(".")
                base = f"{major}.{minor}.{int(patch) + 1}"

    exact = bool(tag and distance == 0 and not dirty)
    stage = ""
    if rc:
        stage = f"rc.{rc}" + ("" if exact else f".{distance}")
    elif not exact:
        stage = f"dev.{distance}"
    meta = "" if exact else (sha or "unknown") + (".dirty" if dirty else "")
    version = base + ("-" + stage if stage else "") + ("+" + meta if meta else "")

    # Final releases sort after all snapshots of their target version.
    major, minor, patch = map(int, base.split("."))
    slot = 999 if not stage else since_final
    if minor >= 100 or patch >= 100 or (stage and slot >= 999):
        raise ValueError("Version exceeds the reserved Android versionCode slots")
    code = ((major * 100 + minor) * 100 + patch) * 1000 + slot
    if not 0 < code <= 2100000000:
        raise ValueError("Invalid Android versionCode")

    suffix = (".g" + meta) if meta else ""
    native = base + ("~" + stage + suffix if stage else "")
    arch = base + re.sub(r"^([a-z]+)\.", r"\1", stage) + suffix
    return dict(version=version, base=base, commit=sha, distance=distance, dirty=dirty,
                tag=tag, release=exact and not rc, android_code=code,
                arch=arch, deb=native, rpm=native)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--committed", action="store_true", help="version the committed snapshot only")
    parser.add_argument("--check-tag", help="require an exact, clean tag build")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--field", default="version")
    parser.add_argument("--cargo", action="store_true")
    args = parser.parse_args()
    data = resolve(args.committed)
    if args.check_tag and (data["dirty"] or "v" + data["version"] != args.check_tag
                           or args.check_tag != data["tag"]):
        parser.error("release build requires the exact matching clean version tag")
    if args.field not in data:
        parser.error("unknown field")
    if args.cargo:
        # Watch branch changes, new tags, staging and edits to tracked files.
        for item in ("HEAD", "refs", "index", "packed-refs"):
            path = git("rev-parse", "--git-path", item)
            if (ROOT / path).exists():
                print(f"cargo:rerun-if-changed={path}")
        for path in git("ls-files").splitlines():
            print(f"cargo:rerun-if-changed={path}")
        print("cargo:rustc-env=QVRPLAY_VERSION=" + data["version"])
    else:
        print(json.dumps(data) if args.json else data[args.field])


if __name__ == "__main__":
    try:
        main()
    except (ValueError, subprocess.CalledProcessError, OSError) as exc:
        sys.exit(f"Cannot determine QVR Play version: {exc}")
