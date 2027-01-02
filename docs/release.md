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

- **Store listings** are in `metadata/` (Play text in `metadata/play/`, App Store text and screenshots in
  `metadata/app-store/`). Both stores' first-launch forms were filled in on 2026-12-15.
- **France on the App Store:** left out on purpose. Odin implements standard encryption itself, and
  Apple asks for a French encryption declaration only for France. See the skill's "Export compliance".
- **Play "trader status"** (EU) is an account-level form in Play Console; only the account owner can
  fill it.
- **The private files** live only in the main checkout
  (`~/Development/codenameakshay/odin`): `android/odin-release.keystore`, `android/key.properties` and
  `odin-worker/wrangler.toml`. They are gitignored. Never create a new keystore: Play rejects updates
  signed with a different key.

- **Subscriptions (Odin Pro).** Both subscriptions already have a paywall review screenshot (they
  are Ready to Submit). The first App Store submission with the paywall must include them: add each
  as a review item next to the version (`asc review items add --submission <id> --item-type
  subscriptions --item-id 6848094420`, and `6848094527`).
- **Privacy answers for subscriptions.** Publish these together with that first paywall release, not
  before:
  - App Store: `asc --profile prism web privacy apply --app 6761715226 --file
    metadata/app-store/privacy.json`, then `asc --profile prism web privacy publish --app 6761715226`.
    The answer is Purchase history for Analytics and App Functionality, not linked to the user, as
    RevenueCat recommends for anonymous ids.
  - Play: in Data safety, add "Purchase history" (collected, not shared, not optional, for app
    functionality and analytics). RevenueCat keeps it under a random anonymous id; see
    `odin-worker/public/privacy.html`.
- **iPhone share menu signing.** Before the first release with `ios/ShareExtension/`, an Account Holder or
  Admin of team `X2955Z4CKQ` does this once at <https://developer.apple.com/account/resources>:
  1. Identifiers > + > App Groups: description `Odin`, identifier `group.com.hash.odin`.
  2. Identifiers > + > App IDs > App: description `Odin Share`, explicit bundle ID
     `com.hash.odin.ShareExtension`, tick App Groups, Register. Open it again, App Groups > Configure >
     tick `group.com.hash.odin`, Save.
  3. Identifiers > `com.hash.odin`: tick App Groups > Configure > tick `group.com.hash.odin`, Save.

  Changing `com.hash.odin` makes its old provisioning profiles invalid. Signing is automatic, so
  `make build-ipa-release` makes new ones, one per bundle ID. The App Store version stays as it is.
- **Terms of Use.** The App Store description must link Apple's standard EULA
  (https://www.apple.com/legal/internet-services/itunes/dev/stdeula/).
- **Worker secret.** Production has `REVENUECAT_SECRET_KEY`, a read-only V2 key (set 2026-12-16), and
  the `REVENUECAT_*` vars are in the production `wrangler.toml`. Without the secret every upload is
  free.
- **Share storage.** Before the first deploy with `ShareDO`, copy the `SHARE_STATE` and `SHARE_DO`
  bindings and their `v2` and `v3` `[[migrations]]` from `wrangler.toml.example` into the production
  `wrangler.toml`, and set the takedown key (see "Abuse reports and takedowns"). Keep `SHARE_STATE`:
  links made before the deploy still use it. Links made after the deploy exist only in `ShareDO`, so a
  rollback to an older worker makes them all answer 404.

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

## Abuse reports and takedowns

Reports come from the app's "Report" button and the receive page's "Report this file" link. They are KV records (`report:<id>:...`) kept 90 days. Use the scripts in `tool/admin/` from the repo root. They work on production; add `--local` to test against `wrangler dev`.

Takedowns need a key once, because wrangler can't reach links in `ShareDO`. Make one with `openssl rand -hex 32`, store it with `npx wrangler secret put ADMIN_TAKEDOWN_KEY` (in `odin-worker/`) and in a password manager, and export it as `ODIN_ADMIN_TAKEDOWN_KEY` when you run `takedown.sh`. Without it the script finds only old KV links, and fails for the rest.

```bash
tool/admin/reports.sh                          # newest first: time, id, reason, country, details, contact, link
tool/admin/takedown.sh <id | link | code>      # dry run: shows the R2 key and what it would delete
tool/admin/takedown.sh <id | link | code> --confirm
```

- Reports with a `link` include the key, so you can open the file in the app or browser to review it. Treat that output as private.
- A takedown deletes the bytes in R2 and the record, so `GET /api/v3/files/<id>` returns 404 right away. Reports about it stay until they expire.
- Without the key, wrangler cannot abort the multipart upload of an unfinished old upload. Deleting the record is enough: the bucket's lifecycle rule clears the leftover parts after a day.
- Set `REPORT_WEBHOOK_URL` (`npx wrangler secret put REPORT_WEBHOOK_URL`) to get a Discord or Slack ping with the id, reason and country for each report.

### Raising the minimum app version

Set `MIN_APP_VERSION = "2.0.2"` under `[vars]` in `odin-worker/wrangler.toml` and run `npx wrangler deploy`. Apps below it get 426 on upload and a full-screen "Update Odin" page. The app also checks the config at launch, so it blocks without waiting for an upload. Raise it only after the new version is live in both stores. Remove the line (and redeploy) to lift the floor. The CLI is never blocked.
