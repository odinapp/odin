# Releasing Odin

An agent does the release. Type `/odin-release` (or "release odin") in Claude Code. It runs
`.claude/skills/odin-release/SKILL.md` from start to end and asks nothing in the normal case: your prompt
is the approval for the worker deploy, both store uploads, the App Store submission, the version commit
on `main`, the tag and the GitHub release.

## What one run does

1. Creates or resets the release worktree (`$MAIN-release`, detached at `origin/main`) and copies the
   keystore, `key.properties` and `odin-worker/wrangler.toml` into it from the main checkout.
2. Runs `make release-preflight`: git state, store access, signing, Cloudflare login, then the gates.
3. Bumps `pubspec.yaml`: next patch version, and build number = highest of Play, App Store Connect and
   pubspec, plus 1.
4. Writes release notes (500 characters at most) from the commits since the last `v*` tag.
5. Deploys the worker if `odin-worker/` changed, then smoke-tests production. A failed check stops the run
   before the stores.
6. Builds the app bundle and uploads it to Play `production` at 100%.
7. Builds the signed ipa, uploads it, and submits the App Store version for review with automatic release.
8. Runs only after every enabled store accepted the build. It builds and checks the release APK, commits
   `chore(release): vX.Y.Z+N`, pushes `main`, tags it, and publishes a GitHub release with the APK.
   `--beta` skips the GitHub release. `--rollout` publishes it as a prerelease (`--latest=false`).
   If one store fails after the other accepted the build, nothing is committed: fix it and run
   `/odin-release --ios-only --skip-bump` (or `--android-only --skip-bump`).

Common variations:

```text
/odin-release --beta              Play internal + TestFlight only
/odin-release --rollout 0.2       staged production rollout
/odin-release --minor             or --major, or --version 2.0.0
/odin-release --ios-only          or --android-only, --worker-only
/odin-release --ios-only --skip-bump   retry one store with the same build number
```

## Do these once, by hand

- **Play access:** in Play Console > Users and permissions, give
  `gplay-cli@prism-wallpapers.iam.gserviceaccount.com` the Release manager role on Odin. Until then
  Android uploads fail with 403.
- **Play first launch:** store listing, Data safety form, content rating, target audience, app access and
  ads declarations.
- **App Store first launch:** age rating, screenshots, description, keywords, support URL, copyright,
  content rights, category, price, availability and App Review details in App Store Connect.
- **Export compliance:** `ios/Runner/Info.plist` says the app uses no non-exempt encryption. Odin
  encrypts files, so confirm that answer.
- **The private files** live only in the main checkout
  (`~/Development/codenameakshay/odin`): `android/odin-release.keystore`, `android/key.properties` and
  `odin-worker/wrangler.toml`. They are gitignored. Never create a new keystore: Play rejects updates
  signed with a different key.

App Review rejections also come back to you: fix the cause, then run `/odin-release --ios-only`.

## Without the agent

```sh
make release-worktree        # prints the worktree path; cd there
make release-preflight
make release-notes-commits
python3 tool/release/version.py plan --write
(cd odin-worker && npx wrangler deploy)   # only if the worker changed
make release-smoke           # production worker checks; stop here if it fails
make build-aab-release && make build-ipa-release
make release-selftest        # offline self-check of tool/release
```

The upload, submit and publish commands are in the skill. Failure modes and fixes are in
`.claude/skills/odin-release/references/troubleshooting.md`. To prove a change works before you release,
use `/verify-odin` (`.claude/skills/verify-odin/SKILL.md`).
