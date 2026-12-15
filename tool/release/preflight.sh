#!/usr/bin/env bash
# Odin release preflight. Read-only: prints one line per check, then a one-line verdict.
#   tool/release/preflight.sh [--android-only|--ios-only|--worker-only] [--no-gates|--force-gates]
# Gates (slow) run only when every other check passed, unless --force-gates.
# Exit 0 only when every check that ran passed.
set -uo pipefail
cd "$(dirname "$0")/../.."
REPO=$(pwd)
MAIN="${ODIN_MAIN:-$HOME/Development/codenameakshay/odin}"
CF_ACCOUNT=bc455bbb5c1264123e8565e360dd6da9
TEAM=X2955Z4CKQ
ASC_KEY="${ASC_KEY_PATH:-$HOME/.asc/keys/AuthKey_B3QRNA5QHB.p8}"
android=1 ios=1 worker=1 gates=auto
for a in "$@"; do
  case "$a" in
    --android-only) ios=0 worker=0 ;;
    --ios-only) android=0 worker=0 ;;
    --worker-only) android=0 ios=0 ;;
    --no-gates) gates=no ;;
    --force-gates) gates=yes ;;
    *) echo "preflight: unknown flag $a" >&2; exit 2 ;;
  esac
done

passed=() failed=()
ok() { echo "PASS  $1"; passed+=("$1"); }
bad() { echo "FAIL  $1: $2"; failed+=("$1"); }

# 1. git: clean and exactly origin/main (a release worktree is detached at origin/main).
git fetch -q origin main 2>/dev/null
branch=$(git branch --show-current)
dirty=$(git status --porcelain | head -3 | tr '\n' ' ')
if [ -n "$branch" ] && [ "$branch" != main ]; then bad git "on branch $branch, not main (use tool/release/worktree.sh)"
elif [ -n "$dirty" ]; then bad git "uncommitted changes: $dirty"
elif [ "$(git rev-parse HEAD)" != "$(git rev-parse origin/main)" ]; then bad git "HEAD $(git rev-parse --short HEAD) != origin/main $(git rev-parse --short origin/main)"
else ok "git (clean, HEAD = origin/main $(git rev-parse --short HEAD))"; fi

# 2. .env must not point a store build at a dev server.
api=$(sed -n 's/^API_URL=//p' .env 2>/dev/null | tr -d '"'"'"' ')
if [ -z "$api" ] || [ "$api" = "https://odin.prismwalls.com/" ]; then ok ".env (production API)"
else bad .env "API_URL=$api would ship in the app; empty .env first"; fi

# 3. Tools.
missing=()
for t in fvm git gh python3 npx curl; do command -v "$t" >/dev/null || missing+=("$t"); done
[ $android = 1 ] && { command -v gplay >/dev/null || missing+=(gplay); }
[ $ios = 1 ] && { command -v asc >/dev/null || missing+=(asc); command -v xcodebuild >/dev/null || missing+=(xcodebuild); }
[ ${#missing[@]} = 0 ] && ok tools || bad tools "not on PATH: ${missing[*]}"

# 4. GitHub push access (bump commit, tag, release).
if [ $android = 1 ] || [ $ios = 1 ]; then
  push=$(gh api repos/odinapp/odin --jq .permissions.push 2>/dev/null)
  [ "$push" = true ] && ok "gh (push to odinapp/odin)" || bad gh "no push access to odinapp/odin (gh auth status)"
fi

# 5. Android keystore in the main checkout, and in this tree when it is a release worktree.
if [ $android = 1 ]; then
  ks_err=""
  for f in android/odin-release.keystore android/key.properties; do
    [ -f "$MAIN/$f" ] || ks_err+="missing $MAIN/$f; "
    [ -f "$MAIN/$f" ] && [ "$(stat -f %Lp "$MAIN/$f")" != 600 ] && ks_err+="$MAIN/$f is not mode 600; "
    [ "$REPO" != "$MAIN" ] && [ ! -f "$REPO/$f" ] && ks_err+="$f not copied into this tree (run tool/release/worktree.sh); "
  done
  [ -z "$ks_err" ] && ok "keystore (alias $(sed -n 's/^keyAlias=//p' "$MAIN/android/key.properties"))" || bad keystore "${ks_err%; }"
fi

# 6. Play: gplay can open an edit on com.odin.odin (gplay status opens one to read the tracks).
if [ $android = 1 ]; then
  st=$(gplay status --package com.odin.odin 2>&1)
  if grep -q '"name":"tracks","ok":true' <<<"$st"; then ok "gplay (edit opens on com.odin.odin)"
  else bad gplay "$(grep -o '"name":"tracks","ok":false,"error":"[^"]*"' <<<"$st" | sed 's/.*"error":"//;s/"$//' || echo "$st" | head -c 200)"; fi
fi

# 7. App Store Connect: the prism profile sees app 6761715226 (com.hash.odin).
if [ $ios = 1 ]; then
  if asc --profile prism apps view --id 6761715226 --output json 2>/dev/null | grep -q '"bundleId":"com.hash.odin"'; then ok "asc (prism profile sees 6761715226 com.hash.odin)"
  else bad asc "asc --profile prism cannot see app 6761715226"; fi
fi

# 8. iOS signing prerequisites: team in the project, an Apple Development identity for that team, the API key.
if [ $ios = 1 ]; then
  sign_err=""
  grep -q "DEVELOPMENT_TEAM = $TEAM;" ios/Runner.xcodeproj/project.pbxproj || sign_err+="pbxproj team is not $TEAM; "
  grep -q 'PRODUCT_BUNDLE_IDENTIFIER = com.hash.odin;' ios/Runner.xcodeproj/project.pbxproj || sign_err+="bundle id is not com.hash.odin; "
  have_id=0
  for h in $(security find-identity -v -p codesigning | awk '/Apple Development|Apple Distribution/{print $2}'); do
    security find-certificate -a -Z -p | awk -v h="$h" '/^SHA-1 hash:/{p=($3==h)} p' | sed -n '/BEGIN/,/END/p' \
      | openssl x509 -noout -subject 2>/dev/null | grep -q "OU=$TEAM" && { have_id=1; break; }
  done
  [ $have_id = 1 ] || sign_err+="no Apple Development/Distribution identity for team $TEAM in the keychain; "
  [ -f "$ASC_KEY" ] || sign_err+="missing API key $ASC_KEY; "
  [ -z "$sign_err" ] && ok "signing (team $TEAM identity + prism API key)" || bad signing "${sign_err%; }"
fi

# 9. Cloudflare: wrangler logged in to the Odin account, and the worker config is present.
if [ $worker = 1 ]; then
  who=$(cd odin-worker && npx --no-install wrangler whoami --json 2>/dev/null)
  cfg="$REPO/odin-worker/wrangler.toml"
  [ -f "$cfg" ] || cfg="$MAIN/odin-worker/wrangler.toml"
  if [ ! -d odin-worker/node_modules ]; then bad wrangler "odin-worker/node_modules missing (cd odin-worker && npm ci)"
  elif ! grep -q "\"$CF_ACCOUNT\"" <<<"$who"; then bad wrangler "not logged in to account $CF_ACCOUNT (npx wrangler login)"
  elif [ ! -f "$cfg" ]; then bad wrangler "no odin-worker/wrangler.toml here or in $MAIN (copy it there; it is gitignored)"
  elif ! grep -q "^account_id = \"$CF_ACCOUNT\"" "$cfg"; then bad wrangler "$cfg does not pin account_id = \"$CF_ACCOUNT\""
  else ok "wrangler (account $CF_ACCOUNT, $cfg)"; fi
fi

# 10. Gates.
run_gate() { local name="$1"; shift; if (set -e; "$@") >"/tmp/odin-gate-$name.log" 2>&1; then ok "gate $name"; else bad "gate $name" "see /tmp/odin-gate-$name.log"; fi; }
if [ $gates = no ] || { [ $gates = auto ] && [ ${#failed[@]} -gt 0 ]; }; then
  echo "SKIP  gates ($([ $gates = no ] && echo --no-gates || echo 'an earlier check failed; --force-gates runs them anyway'))"
else
  if [ $android = 1 ] || [ $ios = 1 ]; then
    run_gate check make check
    run_gate cli-test make cli-test
    run_gate cli bash -c 'cd packages/odin_cli && fvm dart test'
  fi
  run_gate worker bash -c 'cd odin-worker && npx tsc --noEmit && npx vitest run'
fi

if [ ${#failed[@]} = 0 ]; then
  echo "preflight OK: ${#passed[@]} checks passed"
else
  echo "preflight FAILED: ${failed[*]} (${#passed[@]} passed)"
  exit 1
fi
