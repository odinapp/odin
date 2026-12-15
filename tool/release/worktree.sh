#!/usr/bin/env bash
# Create (or reset) the release worktree at origin/main and copy the gitignored release files into it.
#   tool/release/worktree.sh            prints only the worktree path on stdout
# Env: ODIN_MAIN (main checkout), ODIN_RELEASE_WT (worktree path, default "$ODIN_MAIN-release").
# Never prints key.properties. Refuses to reset a worktree with uncommitted or unpushed work.
set -euo pipefail
MAIN="${ODIN_MAIN:-$HOME/Development/codenameakshay/odin}"
WT="${ODIN_RELEASE_WT:-$MAIN-release}"
die() { echo "worktree: $*" >&2; exit 1; }

git -C "$MAIN" fetch -q origin main --tags
if [ -e "$WT/.git" ]; then
  # An uncommitted pubspec bump or an unpushed commit is a release in flight; everything else is
  # build noise (the Flutter tool rewrites a few tracked files) and is discarded.
  git -C "$WT" diff --quiet HEAD -- pubspec.yaml || die "$WT has an uncommitted pubspec.yaml bump; finish that release (--skip-bump) or discard it"
  [ -z "$(git -C "$WT" rev-list origin/main..HEAD)" ] || die "$WT has commits not on origin/main (an unpushed bump?); push or drop them first"
  git -C "$WT" checkout -q -f --detach origin/main
else
  git -C "$MAIN" worktree add -q --detach "$WT" origin/main
fi

for f in android/odin-release.keystore android/key.properties; do
  [ -f "$MAIN/$f" ] || die "missing $MAIN/$f (see docs/release.md); never generate a new keystore"
  cp -p "$MAIN/$f" "$WT/$f"
  chmod 600 "$WT/$f"
done
[ "$(sed -n 's/^storeFile=//p' "$WT/android/key.properties" | tr -d '\r ')" = "odin-release.keystore" ] \
  || die "android/key.properties storeFile must be odin-release.keystore (Gradle resolves it from android/)"
if [ -f "$MAIN/odin-worker/wrangler.toml" ]; then cp -p "$MAIN/odin-worker/wrangler.toml" "$WT/odin-worker/wrangler.toml"; fi
: > "$WT/.env"   # empty .env: the app falls back to the production API_URL
if [ -f "$WT/odin-worker/package.json" ]; then
  (cd "$WT/odin-worker" && npm ci --no-audit --no-fund >/dev/null)   # stdout stays clean: only $WT is printed
fi
# pub get: without it the format gate can't read analysis_options.yaml and reports false changes.
if [ -f "$WT/pubspec.lock" ]; then
  (cd "$WT" && fvm flutter pub get >/dev/null)
  for f in analysis_options.yaml android/gradle.properties; do
    if git -C "$WT" ls-files --error-unmatch "$f" >/dev/null 2>&1; then
      git -C "$WT" checkout -q -- "$f"
    fi
  done
fi
[ "$(git -C "$WT" status --short --ignored android/key.properties android/odin-release.keystore | grep -c '^!!')" = 2 ] \
  || die "key files are not gitignored in $WT"
echo "$WT"
