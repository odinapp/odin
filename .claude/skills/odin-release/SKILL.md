---
name: odin-release
description: Release Odin in one run - preflight, version bump, release notes, Cloudflare worker deploy with production smoke checks, signed Android app bundle to Google Play, signed iOS build to App Store Connect (App Store review or TestFlight), then the bump commit, tag and a GitHub release with a public APK. Use when the user says /odin-release, "release odin", "ship odin", "push odin to play", "push odin to testflight", "cut an odin build", "bump odin version", or "deploy odin worker".
---

# Odin release

One prompt takes Odin from `main` to the stores and the worker to production.

**The owner's invocation is the approval** for every step below: the worker deploy, both store uploads, the
App Store submission, the bump commit and push to `main`, the tag and the public GitHub release. Do not
stop to ask in the normal case. Stop only when a check fails or something is wrong (each step says what
counts), or when a flag asks for something riskier than the default. Never force-push, never generate a
new keystore, never print `android/key.properties`.

All builds run locally on the Mac: they need the upload keystore and the signing key, which never leave
it. Do not offload them to Boat. Run `(cd android && ./gradlew --stop)` after every Gradle build.

## Identifiers

| Thing | Value |
|---|---|
| Main checkout (holds the private files) | `/Users/codenameakshay/Development/codenameakshay/odin` (`$MAIN`) |
| Release worktree | `$MAIN-release`, detached at `origin/main` (`tool/release/worktree.sh`) |
| Android package / Play CLI | `com.odin.odin` / `gplay` (profile `splitfast`, service account `gplay-cli@prism-wallpapers.iam.gserviceaccount.com`) |
| Upload keystore | `android/odin-release.keystore`, alias `odin`, plus `android/key.properties` (gitignored, mode 600) |
| Upload key SHA-256 | `A6:7B:9E:70:0E:F1:A5:F5:88:3F:AE:5F:FA:6C:C0:F6:F2:C7:5D:58:08:A7:89:E0:A3:D8:08:4A:8B:BA:93:C4` |
| iOS bundle id / team | `com.hash.odin` / `X2955Z4CKQ` (automatic signing) |
| App Store Connect | app `6761715226`, always `asc --profile prism` (the default profile is another team), primary locale `en-GB` |
| TestFlight group | `Internal Testers` (internal, access to all builds, so every upload reaches it) |
| ASC API key (signing) | `~/.asc/keys/AuthKey_B3QRNA5QHB.p8`, key id `B3QRNA5QHB` |
| Cloudflare | account `bc455bbb5c1264123e8565e360dd6da9`, pinned as `account_id` in gitignored `odin-worker/wrangler.toml` |
| Production | `https://odin.prismwalls.com` |
| GitHub | `odinapp/odin` (public, `main` unprotected), tags `vX.Y.Z+N` |

## Flags

| Flag | Effect |
|---|---|
| *(none)* | Full release: `--patch` bump, worker if `odin-worker/` changed since the last tag, Play `production` at 100%, App Store version submitted for review with automatic release, publish. |
| `--patch` / `--minor` / `--major` | Marketing version bump (`--patch` is the default). |
| `--version x.y.z` | Use this marketing version. |
| `--beta` | Play `internal` track and TestFlight only (no App Store version, no review). |
| `--rollout 0.2` | Staged production rollout at that fraction. Ignored with `--beta`. |
| `--worker` | Deploy the worker even if `odin-worker/` did not change. |
| `--android-only` / `--ios-only` | Only that store (no worker unless `--worker`). |
| `--worker-only` | Deploy and smoke-test the worker. No bump, no stores, no tag. |
| `--skip-bump` | Retry with the version already in `pubspec.yaml` (after a partial run). |

## 0. Release worktree

```sh
WT=$(tool/release/worktree.sh) && [ -d "$WT" ] && cd "$WT"
```

Under `--skip-bump`, skip `worktree.sh`: it protects the uncommitted bump and would refuse. Go straight to
the existing worktree: `WT="${ODIN_MAIN:-$HOME/Development/codenameakshay/odin}-release"; cd "$WT"`.

It fetches, creates or resets `$MAIN-release` detached at `origin/main`, copies the keystore,
`key.properties` and `odin-worker/wrangler.toml` from `$MAIN`, writes an empty `.env` (production API) and
runs `npm ci` in `odin-worker/`. It refuses to reset a worktree that holds an uncommitted `pubspec.yaml`
bump or an unpushed commit: that is an unfinished release. Finish it with `--skip-bump`, or, if no store
accepted that build, discard it with `git -C "$WT" checkout pubspec.yaml`.

Every later step runs in `$WT`.

## 1. Preflight

```sh
make release-preflight ARGS="<--android-only|--ios-only|--worker-only, if given> [--worker] [--skip-bump]"
```

Pass `--worker` when `--worker` was given with `--android-only` or `--ios-only`. Pass `--skip-bump` when
retrying a partial release (it allows the uncommitted `pubspec.yaml` and nothing else).

Checks, each printed as PASS/FAIL, then one verdict line:
git clean and `HEAD = origin/main`; `.env` has no non-production `API_URL`; tools on PATH; `gh` push
access; the keystore in `$MAIN` (mode 600) and in this tree; `gplay status` opens an edit on
`com.odin.odin`; `asc --profile prism` sees `6761715226`; the pbxproj team and bundle id, an Apple
Development identity for `X2955Z4CKQ` and the API key file; `wrangler whoami` has the Odin account and
`wrangler.toml` pins it; then the gates (`make check`, `make cli-test`,
`cd packages/odin_cli && fvm dart test`, `cd odin-worker && npx tsc --noEmit && npx vitest run`).
The gates run only when every other check passed (`--force-gates` runs them anyway).

Gate logs land in `/tmp/odin-gate-<name>.log`. Any FAIL ends the run: print the verdict line and the fix
from [references/troubleshooting.md](references/troubleshooting.md). The signing check proves the
prerequisites only; the archive in step 6 is the real proof.

## 2. Version

Skip under `--worker-only`.

```sh
python3 tool/release/version.py plan [--minor|--major|--version X.Y.Z] [--skip-bump] \
  [--play none] [--asc none] --write
```

Pass `--play none` with `--ios-only` and `--asc none` with `--android-only`. It prints one JSON line:
`version`, `build`, `full`, `play_latest`, `asc_latest`. The build number is max(highest Play versionCode
on any track, highest App Store Connect build, pubspec build) + 1, so it is safe on both stores. It
rewrites only the `version:` line. With `--skip-bump` it keeps pubspec and fails when a store already has
a higher build. Set `VERSION`, `BUILD` and `TAG=v$VERSION+$BUILD` from the JSON.

## 3. Release notes

Skip under `--worker-only`.

```sh
make release-notes-commits     # last v* tag, worker_changed: yes|no, and the commits since it
mkdir -p build/release
```

Write the notes yourself from that list, following `~/.claude/skills/asc-whats-new-writer/SKILL.md`
(benefit-first, "you", the strongest change in the first sentence, group as New / Improved / Fixed, no
implementation detail), with these overrides: no approval wait and no localisation (the invocation is the
approval; Odin ships `en-GB` only), and **500 characters at most**, because the same text goes to Play
(500 per locale; the whole edit is rejected above it) and the App Store "What's New". British spelling.
Plain text, no markdown. Never mention the worker, the API version, CI or refactors.

Write the text to `build/release/notes.txt`, then:

```sh
python3 -c 'import sys; n=len(open(sys.argv[1]).read().strip()); assert n<=500, f"{n} chars (>500)"' build/release/notes.txt
python3 -c 'import json,sys; t=open(sys.argv[1]).read().strip(); json.dump([{"language":l,"text":t} for l in ("en-GB","en-US")], open(sys.argv[2],"w"))' \
  build/release/notes.txt build/release/notes-play.json
```

Both Play locales carry the same text, so it shows whichever language the listing uses.

## 4. Worker

Run when `--worker`, `--worker-only`, or (`worker_changed: yes` and neither `--android-only` nor `--ios-only` was given). Otherwise report `worker: unchanged` (or `skipped`).

```sh
(cd odin-worker && npx wrangler deploy)
tool/release/smoke.sh          # config has tiers; /d/AAAAAAAA is 200 with the page CSP; assetlinks lists com.odin.odin
```

If the deploy or any smoke check fails, **stop before touching the stores** and report. The bump is not
committed; `git checkout pubspec.yaml` discards it. To undo a bad deploy, see troubleshooting.

## 5. Android

Skip under `--ios-only` and `--worker-only`.

```sh
make build-aab-release
(cd android && ./gradlew --stop)
AAB=build/app/outputs/bundle/release/app-release.aab
GOT=$(bundletool dump manifest --bundle="$AAB" --xpath=/manifest/@android:versionCode); [ "$GOT" = "$BUILD" ]
gplay preflight --file "$AAB" --fail-on error
```

`gplay preflight` exit 1: read the findings. Stop on a `debuggable` or `testOnly` flag, a private key or a
server token. Anything else (a public client id) is advisory: note it and continue.

```sh
TRACK=production; ROLL=()
# --beta:         TRACK=internal
# --rollout 0.2:  ROLL=(--rollout 0.2 --status inProgress)
gplay --profile splitfast release --package com.odin.odin --track "$TRACK" --bundle "$AAB" \
  --release-notes @build/release/notes-play.json "${ROLL[@]}" --wait --output json
```

Keep the JSON for the summary. If the upload fails, Play committed nothing: report, stop the run, and
leave the bump uncommitted. One exception: "Only releases with status draft may be created on draft app"
means the Play app was never published. Rerun once with `--status draft` and report that the owner must
finish the first release in Play Console.

## 6. iOS

Skip under `--android-only` and `--worker-only`.

```sh
set -o pipefail; make build-ipa-release 2>&1 | tee build/release/ipa.log   # tool/release/build_ipa.sh; checks CFBundleVersion == $BUILD
IPA=$(tail -1 build/release/ipa.log); [ -f "$IPA" ] || { echo "iOS build failed: read build/release/ipa.log"; false; }
```

`build_ipa.sh` runs `flutter build ios --config-only`, archives and exports with
`-allowProvisioningUpdates` and the `prism` API key (no Apple ID in Xcode needed; the path Prism 3.0.9
shipped with), patches framework dSYMs and prints the ipa path.

**`--beta` (TestFlight only):**

```sh
asc --profile prism builds upload --app 6761715226 --ipa "$IPA" --wait \
  --test-notes "$(cat build/release/notes.txt)" --locale en-GB
```

**Default (App Store, automatic release):**

```sh
A=(--profile prism)
asc "${A[@]}" builds upload --app 6761715226 --ipa "$IPA" --wait
asc "${A[@]}" versions list --app 6761715226 --platform IOS --output json > build/release/versions.json
```

`VID` is `data.id` (or `id`) in the `versions list` and `versions create` JSON. From `versions.json`, pick the version whose `appVersionState` (or `appStoreState`) is editable:
`PREPARE_FOR_SUBMISSION`, `DEVELOPER_REJECTED`, `REJECTED`, `METADATA_REJECTED` or `INVALID_BINARY`.
- One exists: `VID=<its id>`. If its `versionString` is not `$VERSION`, rename it:
  `asc "${A[@]}" versions update --version-id "$VID" --version "$VERSION"`.
- None exists: `asc "${A[@]}" versions create --app 6761715226 --version "$VERSION" --platform IOS --release-type AFTER_APPROVAL`,
  and take `VID` from its output.
- A version is `WAITING_FOR_REVIEW`, `IN_REVIEW` or `PENDING_DEVELOPER_RELEASE`: something is wrong. Leave
  the build on TestFlight and report it. Use `~/.claude/skills/asc-submission-health/SKILL.md` only if
  the owner asks.

```sh
asc "${A[@]}" versions update --version-id "$VID" --release-type AFTER_APPROVAL
asc "${A[@]}" versions attach-build --version-id "$VID" --build-number "$BUILD" --wait
# What's New only when an earlier version was ever live; Apple does not take it on an app's first version.
asc "${A[@]}" apps info edit --app 6761715226 --version-id "$VID" --locale en-GB --whats-new "$(cat build/release/notes.txt)"
asc "${A[@]}" validate --app 6761715226 --version "$VERSION" --platform IOS --output json > build/release/validate.json
```

Blocking errors are entries with error severity in `validate.json` (or a non-zero exit from `asc validate`).
If `validate` reports blocking errors, do not submit. The build stays attached and on TestFlight; list
the blockers in the summary (on the first launch the listing is a human item). Otherwise:

```sh
asc "${A[@]}" review submit --app 6761715226 --version-id "$VID" --build-number "$BUILD" --dry-run
asc "${A[@]}" review submit --app 6761715226 --version-id "$VID" --build-number "$BUILD" --confirm
```

If both stores are enabled and iOS fails after Play accepted `$BUILD`, **stop before step 7**. Do not
commit, push, tag or create a GitHub release. Leave `pubspec.yaml` uncommitted in `$WT` (`worktree.sh`
protects it), report Play as accepted and iOS as failed, and tell the owner to retry with
`/odin-release --ios-only --skip-bump`, which runs step 7 once iOS succeeds.

## 7. Publish

Run only after **every enabled store accepted `$BUILD`**: Play and the App Store on a full run, the single
enabled store on `--android-only` or `--ios-only`. Skip under `--worker-only`.

If Android shipped (in this run, or earlier for this `$BUILD` when finishing a partial run with
`--ios-only --skip-bump`) and not `--beta`, build the public APK and check its signing key **before**
committing, pushing or tagging:

```sh
make build-apk-release && (cd android && ./gradlew --stop)
APK="build/release/odin-$VERSION+$BUILD.apk"
cp build/app/outputs/flutter-apk/app-release.apk "$APK" \
  && "$(ls -d ~/Library/Android/sdk/build-tools/* | sort -V | tail -1)/apksigner" verify --print-certs "$APK" \
    | grep -qi 'SHA-256 digest: a67b9e700ef1a5f5883fae5ffa6cc0f6f2c75d5808a789e0a3d8084a8bba93c4' \
  && (cd build/release && shasum -a 256 "$(basename "$APK")" > "$(basename "$APK").sha256")
```

If that fails, stop: nothing is committed. Then commit only `pubspec.yaml`, discard the Flutter-rewritten
files so a rebase is clean, push `main` first, and tag the commit that was pushed:

```sh
git add pubspec.yaml
git diff --cached --quiet || git commit -m "chore(release): $TAG"
git checkout -- .
git push origin HEAD:main   # if rejected because main moved: git fetch origin && git rebase origin/main && git push origin HEAD:main
# the tag must not already point at another commit
if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
  [ "$(git rev-parse "refs/tags/$TAG^{commit}")" = "$(git rev-parse HEAD)" ] || { echo "tag $TAG points elsewhere"; false; }
else
  git tag -a "$TAG" -m "Odin $VERSION ($BUILD)"
fi
git push origin "refs/tags/$TAG"
```

Never force.

GitHub release with the public APK:

- Skip it entirely on `--beta`: internal and TestFlight builds never get a public release.
- Skip it when Android did not ship (no APK).
- Production at 100%: pass `--latest`. With `--rollout <fraction>`: pass `--prerelease --latest=false`.

The APK is signed with the upload key and the Play install with the Play key; both are in
`assetlinks.json`, so links open either one, but a user cannot update one from the other.

```sh
LATEST=(--latest)                                   # --rollout: LATEST=(--prerelease --latest=false)
gh release view "$TAG" --repo odinapp/odin >/dev/null 2>&1 || \
  gh release create "$TAG" --repo odinapp/odin --verify-tag --title "Odin $VERSION ($BUILD)" \
    --notes-file build/release/notes.txt "${LATEST[@]}" "$APK" "$APK.sha256"
```

## 8. Summary

Report only what ran:

```
Odin release v$VERSION+$BUILD
  Worker:      deployed, smoke ok | unchanged | failed: <check>
  Play:        <track>, <completed | inProgress 20% | draft>, versionCode $BUILD | skipped | failed: <error>
  App Store:   submitted for review (automatic release) | TestFlight only | attached, not submitted: <blockers> | failed: <error>
  Gates:       all passed
  Commit:      <sha> pushed to main; tag $TAG
  GitHub:      <release URL> with odin-$VERSION+$BUILD.apk | skipped (<why>)
  Follow-ups:  <human-only items still open>
```

## Human-only items

These need the owner in a browser. The skill reports them and moves on.

- **Store listings** live in `metadata/`: `metadata/play/en-GB/` (push with
  `gplay --profile splitfast metadata push --package com.odin.odin --dir metadata/play --confirm`) and
  `metadata/app-store/` (`asc --profile prism metadata push --app 6761715226 --version <ver> --platform IOS
  --dir metadata/app-store`; screenshots with `asc screenshots upload --device-type IPHONE_69` and
  `IPAD_PRO_3GEN_129` from `metadata/app-store/screenshots/en-GB/`). Push them only when the copy changed.
  Both stores' first-launch forms were completed on 2026-12-15 (Play: data safety "no data collected",
  privacy policy https://odin.prismwalls.com/privacy; App Store: version 2.0.0, all metadata, App Privacy
  "Data Not Collected"). On Play the listing changes go through Google's review.
- **Export compliance.** Odin uses standard AES-256-GCM and HKDF-SHA256, partly through CryptoKit and partly
  in Dart (small chunks under 2 KB). Without France, Apple requires no documents, so
  `ITSAppUsesNonExemptEncryption` stays false and France is excluded from App Store availability. To add
  France: file the French (ANSSI) encryption declaration, upload it in App Store Connect > App
  Information > App Encryption Documentation, then set the key to true with the
  `ITSEncryptionExportComplianceCode` Apple returns, and make France available. Never flip the plist key
  or add France on its own.
- **App Review rejections.** Read the reason in App Store Connect, fix it, and rerun with `--ios-only`
  (add `--skip-bump` if the build itself was fine).

## Verified vs unverified commands

Verified read-only on 2026-12-15: `gplay status`, `gplay release/preflight/edits --help`,
`asc --profile prism apps view|builds next-build-number|versions list|validate|testflight groups list`,
every `asc` flag used above (from `--help`), `npx wrangler whoami --json`, `tool/release/smoke.sh`
against production, `gh api repos/odinapp/odin`, `tool/release/worktree.sh` and the preflight in a real
release worktree. The store mutations (`gplay release`, `asc builds upload`, `versions create|update`,
`attach-build`, `apps info edit`, `review submit`), `wrangler deploy`, `build_ipa.sh` and the APK
`apksigner` check were not run, because they upload, deploy or sign. Prism and SplitFast ship with the
same `gplay release`, `asc builds upload` and API-key `xcodebuild` commands.
