#!/usr/bin/env bash
# Smoke-test a deployed Odin worker. Read-only GETs; exits 1 on the first failed check.
#   tool/release/smoke.sh [base-url]    default https://odin.prismwalls.com
#   SMOKE_SKIP_ASSETLINKS=1 tool/release/smoke.sh http://127.0.0.1:8787   (local dev has no fingerprints)
set -euo pipefail
BASE="${1:-https://odin.prismwalls.com}"
BASE="${BASE%/}"
fail() { echo "smoke FAIL: $*" >&2; exit 1; }

cfg=$(curl -sS -m 20 "$BASE/api/v3/config") || fail "config: request failed"
python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["tiers"]["free"]["maxBytes"] > 0' "$cfg" 2>/dev/null \
  || fail "config: no tiers in $cfg"
echo "smoke ok: /api/v3/config returns tiers"

hdr=$(curl -sS -m 20 -o /dev/null -D - "$BASE/d/AAAAAAAA") || fail "receive page: request failed"
head -1 <<<"$hdr" | grep -q ' 200' || fail "receive page: $(head -1 <<<"$hdr")"
grep -qi "^content-security-policy:.*script-src 'self'" <<<"$hdr" || fail "receive page: no page CSP header"
echo "smoke ok: /d/AAAAAAAA is 200 with the page CSP"

if [ "${SMOKE_SKIP_ASSETLINKS:-0}" != 1 ]; then
  al=$(curl -sS -m 20 "$BASE/.well-known/assetlinks.json") || fail "assetlinks: request failed"
  python3 -c '
import json, sys
d = json.loads(sys.argv[1])
ok = any(e.get("target", {}).get("package_name") == "com.odin.odin"
         and e.get("target", {}).get("sha256_cert_fingerprints")
         for e in d)
sys.exit(0 if ok else 1)' "$al" 2>/dev/null || fail "assetlinks: com.odin.odin with fingerprints missing: ${al:0:200}"
  echo "smoke ok: assetlinks.json lists com.odin.odin"
fi
