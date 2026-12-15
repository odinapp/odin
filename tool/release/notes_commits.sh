#!/usr/bin/env bash
# Gather the raw input for Odin's release notes: the commits since the last v* tag.
#   tool/release/notes_commits.sh [repo-dir]    print last tag, worker change flag, commits
#   tool/release/notes_commits.sh --self-test
# The agent writes the user-facing notes from this list; this script never writes them.
set -euo pipefail

gather() {
  local dir="${1:-.}" tag range
  tag=$(git -C "$dir" describe --tags --abbrev=0 --match 'v*' HEAD 2>/dev/null || true)
  range="${tag:+$tag..}HEAD"
  echo "last_tag: ${tag:-none}"
  if [ -z "$tag" ] || ! git -C "$dir" diff --quiet "$tag" HEAD -- odin-worker/; then
    echo "worker_changed: yes"
  else
    echo "worker_changed: no"
  fi
  echo "commits:"
  git -C "$dir" log "$range" --no-merges --pretty=format:'- %s' \
    | grep -vE '^- (chore|ci|test|style|docs|build)(\(|:|!)' || true
  echo
}

self_test() {
  local t
  t=$(mktemp -d)
  trap 'rm -rf "$t"' RETURN
  git -C "$t" init -q
  git -C "$t" -c user.name=t -c user.email=t@t commit -q --allow-empty -m 'feat: old'
  git -C "$t" tag v1.0.0
  mkdir -p "$t/odin-worker" && echo x > "$t/odin-worker/a.ts" && git -C "$t" add odin-worker
  git -C "$t" -c user.name=t -c user.email=t@t commit -q -m 'fix(worker): faster uploads'
  git -C "$t" -c user.name=t -c user.email=t@t commit -q --allow-empty -m 'chore(release): v1.0.1+7'
  git -C "$t" -c user.name=t -c user.email=t@t commit -q --allow-empty -m 'feat(app): share sheet'
  git -C "$t" -c user.name=t -c user.email=t@t commit -q --allow-empty -m 'test: more'
  local out
  out=$(gather "$t")
  grep -qx 'last_tag: v1.0.0' <<<"$out"
  grep -qx 'worker_changed: yes' <<<"$out"
  grep -qx -- '- fix(worker): faster uploads' <<<"$out"
  grep -qx -- '- feat(app): share sheet' <<<"$out"
  if grep -q 'chore(release)\|^- test:\|feat: old' <<<"$out"; then echo "filter failed" >&2; return 1; fi
  git -C "$t" tag 'v1.0.1+7'
  git -C "$t" -c user.name=t -c user.email=t@t commit -q --allow-empty -m 'feat: next'
  out=$(gather "$t")
  grep -qx 'last_tag: v1.0.1+7' <<<"$out"
  grep -qx 'worker_changed: no' <<<"$out"
  # Only filtered commits since the tag: grep -v matches nothing, and that must not abort under pipefail.
  git -C "$t" tag 'v1.0.2+8'
  git -C "$t" -c user.name=t -c user.email=t@t commit -q --allow-empty -m 'chore: tidy'
  git -C "$t" -c user.name=t -c user.email=t@t commit -q --allow-empty -m 'test: more cases'
  out=$(gather "$t")
  grep -qx 'last_tag: v1.0.2+8' <<<"$out"
  if grep -q '^- ' <<<"$out"; then echo "only-filtered case printed commits" >&2; return 1; fi
  echo "notes_commits.sh self-test: ok"
}

if [ "${1:-}" = "--self-test" ]; then self_test; else gather "${1:-.}"; fi
