#!/usr/bin/env python3
"""Plan and write Odin's release version (pubspec.yaml `version: X.Y.Z+N`).

  version.py current                         print the pubspec version
  version.py plan [--patch|--minor|--major|--version X.Y.Z] [--skip-bump]
                  [--play N|none] [--asc N|none] [--write]
  version.py self-test

`plan` asks the stores for their latest build numbers unless --play/--asc are
given ("none" skips a store, for --ios-only or --android-only). The next build is
max(Play versionCode, App Store Connect build, pubspec build) + 1. It prints one
JSON object and, with --write, rewrites only the `version:` line.
"""

import argparse
import json
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
PUBSPEC = os.path.join(ROOT, "pubspec.yaml")
PLAY_PACKAGE = "com.odin.odin"
ASC_APP_ID = "6761715226"
ASC_PROFILE = "prism"

VERSION_LINE = re.compile(r"^version:\s*(\d+)\.(\d+)\.(\d+)\+(\d+)\s*$", re.M)
SEMVER = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")


def parse_pubspec(text):
    m = VERSION_LINE.search(text)
    if not m:
        raise ValueError("pubspec.yaml has no `version: X.Y.Z+N` line")
    major, minor, patch, build = map(int, m.groups())
    return (major, minor, patch), build


def bump(marketing, kind, explicit=None):
    if explicit:
        m = SEMVER.match(explicit)
        if not m:
            raise ValueError(f"--version must be X.Y.Z, got {explicit!r}")
        return tuple(map(int, m.groups()))
    major, minor, patch = marketing
    if kind == "major":
        return (major + 1, 0, 0)
    if kind == "minor":
        return (major, minor + 1, 0)
    if kind == "patch":
        return (major, minor, patch + 1)
    if kind == "none":
        return marketing
    raise ValueError(f"unknown bump {kind!r}")


def next_build(pubspec_build, store_builds):
    return max([pubspec_build] + [b for b in store_builds if b is not None]) + 1


def write_pubspec(text, version, build):
    new = f"version: {version[0]}.{version[1]}.{version[2]}+{build}"
    out, n = VERSION_LINE.subn(new, text, count=1)
    if n != 1:
        raise ValueError("pubspec.yaml has no `version: X.Y.Z+N` line")
    return out


def max_play_version_code(status):
    """Highest versionCode across every track in `gplay status` JSON."""
    src = {s.get("name"): s for s in status.get("sources", [])}
    if not src.get("tracks", {}).get("ok"):
        raise RuntimeError(f"gplay tracks: {src.get('tracks', {}).get('error', 'unavailable')}")
    codes = [
        int(c)
        for t in (status.get("tracks") or {}).get("tracks", [])
        for r in t.get("releases", [])
        for c in r.get("version_codes", [])
    ]
    return max(codes) if codes else 0


def asc_latest_build(next_build_json):
    v = next_build_json.get("latestObservedBuildNumber")
    return int(v) if v else 0


def _run_json(cmd):
    p = subprocess.run(cmd, capture_output=True, text=True)
    try:
        return json.loads(p.stdout)
    except json.JSONDecodeError:
        raise RuntimeError(f"{' '.join(cmd[:3])}: {(p.stderr or p.stdout).strip()[:300]}")


def query_play():
    return max_play_version_code(_run_json(["gplay", "status", "--package", PLAY_PACKAGE]))


def query_asc():
    return asc_latest_build(_run_json([
        "asc", "--profile", ASC_PROFILE, "builds", "next-build-number",
        "--app", ASC_APP_ID, "--platform", "IOS",
    ]))


def store_arg(value, query):
    if value == "none":
        return None
    if value is not None:
        return int(value)
    return query()


def cmd_plan(args):
    with open(PUBSPEC) as f:
        text = f.read()
    marketing, build = parse_pubspec(text)
    current = "%d.%d.%d+%d" % (*marketing, build)
    play = store_arg(args.play, query_play)
    asc = store_arg(args.asc, query_asc)
    if args.skip_bump:
        version, nb = marketing, build
        stale = [b for b in (play, asc) if b is not None and b > build]
        if stale:
            raise RuntimeError(f"--skip-bump: a store already has build {max(stale)} > pubspec {build}")
    else:
        kind = "major" if args.major else "minor" if args.minor else "patch"
        version, nb = bump(marketing, kind, args.version), next_build(build, [play, asc])
    plan = {
        "current": current,
        "version": "%d.%d.%d" % version,
        "build": nb,
        "full": "%d.%d.%d+%d" % (*version, nb),
        "play_latest": play,
        "asc_latest": asc,
        "written": False,
    }
    if args.write and plan["full"] != current:
        with open(PUBSPEC, "w") as f:
            f.write(write_pubspec(text, version, nb))
        plan["written"] = True
    print(json.dumps(plan))


def self_test():
    text = "name: odin\n# version: 9.9.9+9 in a comment\nversion: 1.0.0+6\nenvironment:\n"
    assert parse_pubspec(text) == ((1, 0, 0), 6)
    assert bump((1, 0, 0), "patch") == (1, 0, 1)
    assert bump((1, 2, 3), "minor") == (1, 3, 0)
    assert bump((1, 2, 3), "major") == (2, 0, 0)
    assert bump((1, 2, 3), "patch", "4.5.6") == (4, 5, 6)
    for bad in ("1.2", "v1.2.3", "1.2.3+4"):
        try:
            bump((1, 0, 0), "patch", bad)
            raise AssertionError(bad)
        except ValueError:
            pass
    assert next_build(6, [9, 7]) == 10
    assert next_build(6, [None, 3]) == 7
    assert next_build(12, [9, 11]) == 13  # pubspec ahead of both stores
    out = write_pubspec(text, (1, 0, 1), 10)
    assert "\nversion: 1.0.1+10\n" in out and "# version: 9.9.9+9" in out
    assert out.count("\n") == text.count("\n")
    status = {"sources": [{"name": "tracks", "ok": True}], "tracks": {"tracks": [
        {"track": "internal", "releases": [{"version_codes": [385]}]},
        {"track": "production", "releases": [{"version_codes": [310, 311]}]},
        {"track": "beta", "releases": []}]}}
    assert max_play_version_code(status) == 385
    assert max_play_version_code({"sources": [{"name": "tracks", "ok": True}], "tracks": {"tracks": []}}) == 0
    try:
        max_play_version_code({"sources": [{"name": "tracks", "ok": False, "error": "403"}]})
        raise AssertionError("403 must raise")
    except RuntimeError:
        pass
    assert asc_latest_build({"latestObservedBuildNumber": "6"}) == 6
    assert asc_latest_build({"latestObservedBuildNumber": None}) == 0
    try:
        parse_pubspec("name: odin\n")
        raise AssertionError("missing version must raise")
    except ValueError:
        pass
    print("version.py self-test: ok")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("current")
    sub.add_parser("self-test")
    p = sub.add_parser("plan")
    g = p.add_mutually_exclusive_group()
    g.add_argument("--patch", action="store_true")
    g.add_argument("--minor", action="store_true")
    g.add_argument("--major", action="store_true")
    g.add_argument("--version")
    p.add_argument("--skip-bump", action="store_true")
    p.add_argument("--play", help="latest Play versionCode, or 'none' (default: ask gplay)")
    p.add_argument("--asc", help="latest App Store Connect build, or 'none' (default: ask asc)")
    p.add_argument("--write", action="store_true")
    args = ap.parse_args()
    try:
        if args.cmd == "self-test":
            self_test()
        elif args.cmd == "current":
            with open(PUBSPEC) as f:
                v, b = parse_pubspec(f.read())
            print("%d.%d.%d+%d" % (*v, b))
        else:
            cmd_plan(args)
    except (ValueError, RuntimeError) as e:
        print(f"version.py: {e}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
