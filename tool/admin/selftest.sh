#!/usr/bin/env bash
set -euo pipefail

SRC_DIR="$(cd "$(dirname "$0")" && pwd)"

bash -n "$SRC_DIR/reports.sh" "$SRC_DIR/takedown.sh" "$SRC_DIR/selftest.sh"

T="$(mktemp -d)"
trap 'rm -rf "${T:-}"' EXIT

mkdir -p "$T/repo/tool/admin" "$T/repo/odin-worker" "$T/bin"
cp "$SRC_DIR/reports.sh" "$SRC_DIR/takedown.sh" "$T/repo/tool/admin/"
chmod +x "$T/repo/tool/admin/reports.sh" "$T/repo/tool/admin/takedown.sh"

REPORTS="$T/repo/tool/admin/reports.sh"
TAKEDOWN="$T/repo/tool/admin/takedown.sh"
TOML="$T/repo/odin-worker/wrangler.toml"
LOG="$T/wrangler.log"
OUT="$T/out"
ERR="$T/err"

cat > "$T/bin/npx" <<'EOF'
#!/usr/bin/env node
const fs = require("fs");
const args = process.argv.slice(2);
if (process.env.MOCK_LOG) {
  fs.appendFileSync(process.env.MOCK_LOG, JSON.stringify(args) + "\n");
}
if (args[0] !== "--no-install" || args[1] !== "wrangler") {
  process.stderr.write(`unexpected npx invocation: ${JSON.stringify(args)}\n`);
  process.exit(99);
}
const cmd = args.slice(2);
if (cmd[0] === "kv" && cmd[1] === "key" && cmd[2] === "list") {
  const code = Number(process.env.MOCK_LIST_EXIT || 0);
  if (code !== 0) {
    process.stderr.write(process.env.MOCK_LIST_STDERR || "mock list error\n");
    process.exit(code);
  }
  process.stdout.write(process.env.MOCK_LIST_STDOUT ?? "[]");
  process.exit(0);
}
if (cmd[0] === "kv" && cmd[1] === "key" && cmd[2] === "get") {
  const code = Number(process.env.MOCK_GET_EXIT || 0);
  if (code !== 0) {
    process.stderr.write(process.env.MOCK_GET_STDERR || "mock get error\n");
    process.exit(code);
  }
  const key = cmd[3];
  const map = process.env.MOCK_GET_MAP ? JSON.parse(process.env.MOCK_GET_MAP) : {};
  if (Object.prototype.hasOwnProperty.call(map, key)) {
    const entry = map[key];
    if (typeof entry === "string") {
      process.stdout.write(entry);
      process.exit(0);
    }
    if (entry.stderr) process.stderr.write(entry.stderr);
    if (entry.stdout) process.stdout.write(entry.stdout);
    process.exit(Number(entry.exit || 0));
  }
  process.stdout.write("Value not found\n");
  process.exit(0);
}
if (cmd[0] === "kv" && cmd[1] === "key" && cmd[2] === "delete") {
  const code = Number(process.env.MOCK_KV_DEL_EXIT || 0);
  if (code !== 0) {
    process.stderr.write(process.env.MOCK_KV_DEL_STDERR || "mock kv delete error\n");
    process.exit(code);
  }
  process.exit(0);
}
if (cmd[0] === "r2" && cmd[1] === "object" && cmd[2] === "delete") {
  const code = Number(process.env.MOCK_R2_DEL_EXIT || 0);
  if (code !== 0) {
    process.stderr.write(process.env.MOCK_R2_DEL_STDERR || "mock r2 delete error\n");
    process.exit(code);
  }
  process.exit(0);
}
process.stderr.write(`unhandled wrangler command: ${JSON.stringify(cmd)}\n`);
process.exit(98);
EOF
chmod +x "$T/bin/npx"

export PATH="$T/bin:$PATH"
export MOCK_LOG="$LOG"

pass_count=0
pass() { pass_count=$((pass_count + 1)); echo "ok $pass_count - $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

clear_mock() {
  : > "$LOG"
  : > "$OUT"
  : > "$ERR"
  unset MOCK_LIST_EXIT MOCK_LIST_STDERR MOCK_LIST_STDOUT
  unset MOCK_GET_EXIT MOCK_GET_STDERR MOCK_GET_MAP
  unset MOCK_KV_DEL_EXIT MOCK_KV_DEL_STDERR
  unset MOCK_R2_DEL_EXIT MOCK_R2_DEL_STDERR
}

run_cmd() {
  RC=0
  "$@" >"$OUT" 2>"$ERR" || RC=$?
}

write_default_toml() {
  cat > "$TOML" <<'EOF'
name = "odin"
[[r2_buckets]]
binding = "R2_BUCKET"
bucket_name = "odin-prod"
preview_bucket_name = "odin-preview"
EOF
}

assert_log() {
  local expected="$1"
  node -e '
    const fs = require("fs");
    const actual = fs.readFileSync(process.argv[1], "utf8").split("\n").filter(Boolean).map(l => JSON.parse(l));
    const expected = JSON.parse(process.argv[2]);
    if (JSON.stringify(actual) !== JSON.stringify(expected)) {
      console.error("log mismatch:\n  expected:", JSON.stringify(expected), "\n  actual:  ", JSON.stringify(actual));
      process.exit(1);
    }
  ' -- "$LOG" "$expected" || fail "wrangler call log mismatch"
}

pass "bash -n syntax check"

write_default_toml

# --- reports.sh tests ---

clear_mock
export MOCK_LIST_STDOUT='[{"name":"report:K7QM3XPA:1"}]'
export MOCK_GET_MAP="$(node -e '
  const payload = {
    at: "2026-06-01T12:00:00Z\x1b[31m",
    id: "K7QM3XPA\u202e",
    reason: "other\x9b31m",
    country: "US\x1b]0;pwn\x07",
    details: "hello\x1b[2J \x1b]52;c;ZGF0YQ==\x07\x1b]0;st\x1b\\\x1bP1$r\x1b\\\x1bM\x9b31mred\x9b0m\x9d0;c1osc\x9c\x90c1dcs\x9c\r\n2099-01-01T00:00:00Z  FAKE1234  csam  XX\tend\u202eevil\u2028sep",
    contact: "a@b.com\nfake: header",
    link: "https://odin.prismwalls.com/d/K7QM3XPA#sec\r\n\x1b[2Ktail"
  };
  console.log(JSON.stringify({ "report:K7QM3XPA:1": JSON.stringify(payload) }));
')"
run_cmd "$REPORTS"
[ "$RC" -eq 0 ] || fail "reports.sh sanitize exited $RC: $(cat "$ERR")"
node -e '
  const out = require("fs").readFileSync(process.argv[1], "utf8");
  const bad = /[\x00-\x09\x0b-\x1f\x7f-\x9f\u061c\u200e\u200f\u2028\u2029\u202a-\u202e\u2066-\u2069]/;
  if (bad.test(out)) {
    console.error("unsanitized control/bidi char in output:", JSON.stringify(out));
    process.exit(1);
  }
  for (const leaked of ["52;c;", "ZGF0YQ==", "2J", "31m", "c1osc", "c1dcs", "1$r", "2K"]) {
    if (out.includes(leaked)) {
      console.error("leaked escape payload:", leaked, "in", JSON.stringify(out));
      process.exit(1);
    }
  }
  const lines = out.replace(/\n$/, "").split("\n");
  if (lines.length !== 4) {
    console.error("expected 4 lines (no forged newline rows), got", lines.length, lines);
    process.exit(1);
  }
  if (lines[0] !== "2026-06-01T12:00:00Z  K7QM3XPA  other  US") {
    console.error("unexpected header line:", JSON.stringify(lines[0]));
    process.exit(1);
  }
  if (lines[1] !== "    details: hello red 2099-01-01T00:00:00Z  FAKE1234  csam  XX endevilsep") {
    console.error("unexpected details line:", JSON.stringify(lines[1]));
    process.exit(1);
  }
  if (lines[2] !== "    contact: a@b.com fake: header") {
    console.error("unexpected contact line:", JSON.stringify(lines[2]));
    process.exit(1);
  }
  if (lines[3] !== "    link: https://odin.prismwalls.com/d/K7QM3XPA#sec tail") {
    console.error("unexpected link line:", JSON.stringify(lines[3]));
    process.exit(1);
  }
' -- "$OUT" || fail "reports.sh sanitization checks failed"
assert_log '[["--no-install","wrangler","kv","key","list","--binding","KV_METADATA","--prefix","report:","--remote"],["--no-install","wrangler","kv","key","get","report:K7QM3XPA:1","--binding","KV_METADATA","--text","--remote"]]'
pass "reports.sh strips ANSI/OSC/C1/CR/LF/bidi and passes --remote without --preview"

clear_mock
export MOCK_LIST_STDOUT='[{"name":"report:OLD11111:1"},{"name":"report:GONE2222:2"},{"name":"report:NEW33333:3"}]'
export MOCK_GET_MAP="$(node -e '
  console.log(JSON.stringify({
    "report:OLD11111:1": JSON.stringify({ at: "2026-01-01T00:00:00Z", id: "OLD11111", reason: "other", country: "DE", details: "old", contact: null, link: "https://odin.prismwalls.com/d/OLD11111#k" }),
    "report:GONE2222:2": "Value not found\n",
    "report:NEW33333:3": JSON.stringify({ at: "2026-06-01T00:00:00Z", id: "NEW33333", reason: "malware", country: null, details: null, contact: null, link: null })
  }));
')"
run_cmd "$REPORTS" --local
[ "$RC" -eq 0 ] || fail "reports.sh --local exited $RC: $(cat "$ERR")"
node -e '
  const out = require("fs").readFileSync(process.argv[1], "utf8");
  const iNew = out.indexOf("NEW33333");
  const iOld = out.indexOf("OLD11111");
  if (iNew < 0 || iOld < 0 || iNew >= iOld) {
    console.error("expected NEW33333 before OLD11111:", out);
    process.exit(1);
  }
  if (out.includes("GONE2222") || out.includes("Value not found")) {
    console.error("expired key leaked:", out);
    process.exit(1);
  }
  if (!out.includes("(key not shared)") || !out.includes("malware  -")) {
    console.error("missing default placeholders:", out);
    process.exit(1);
  }
' -- "$OUT" || fail "reports.sh expired-key/sort check failed"
assert_log '[["--no-install","wrangler","kv","key","list","--binding","KV_METADATA","--preview","--prefix","report:","--local"],["--no-install","wrangler","kv","key","get","report:OLD11111:1","--binding","KV_METADATA","--preview","--text","--local"],["--no-install","wrangler","kv","key","get","report:GONE2222:2","--binding","KV_METADATA","--preview","--text","--local"],["--no-install","wrangler","kv","key","get","report:NEW33333:3","--binding","KV_METADATA","--preview","--text","--local"]]'
pass "reports.sh skips expired keys, sorts newest first, and passes --local --preview"

clear_mock
export MOCK_LIST_STDOUT='[{"name":"report:GONE2222:1"}]'
export MOCK_GET_MAP='{"report:GONE2222:1":"Value not found\n"}'
run_cmd "$REPORTS"
[ "$RC" -eq 0 ] || fail "reports.sh all-expired exited $RC"
[ "$(cat "$OUT")" = "no reports" ] || fail "expected 'no reports', got: $(cat "$OUT")"
pass "reports.sh prints 'no reports' when all listed keys expired"

clear_mock
export MOCK_LIST_STDOUT='[]'
run_cmd "$REPORTS"
[ "$RC" -eq 0 ] || fail "reports.sh empty list exited $RC"
[ "$(cat "$OUT")" = "no reports" ] || fail "expected 'no reports', got: $(cat "$OUT")"
assert_log '[["--no-install","wrangler","kv","key","list","--binding","KV_METADATA","--prefix","report:","--remote"]]'
pass "reports.sh handles empty list"

clear_mock
export MOCK_LIST_EXIT=1
export MOCK_LIST_STDERR="wrangler list auth failure"
run_cmd "$REPORTS"
[ "$RC" -ne 0 ] || fail "reports.sh should fail when kv key list fails"
grep -q "wrangler list auth failure" "$ERR" || fail "reports.sh swallowed list stderr: $(cat "$ERR")"
pass "reports.sh fails non-zero and preserves stderr on kv key list error"

clear_mock
export MOCK_LIST_STDOUT='[{"name":"report:K7QM3XPA:1"}]'
export MOCK_GET_EXIT=1
export MOCK_GET_STDERR="wrangler get network failure"
run_cmd "$REPORTS"
[ "$RC" -ne 0 ] || fail "reports.sh should fail when kv key get fails"
grep -q "wrangler get network failure" "$ERR" || fail "reports.sh swallowed get stderr: $(cat "$ERR")"
pass "reports.sh fails non-zero and preserves stderr on kv key get error"

# --- takedown.sh tests ---

COMPLETE_REC='{"status":"complete","r2Key":"d7/K7QM3XPA/0123456789abcdef","uploadId":"up-1"}'

for input in \
  "K7QM3XPA" \
  "k7qm3xpa" \
  "https://odin.prismwalls.com/d/K7QM3XPA#supersecret" \
  "/d/k7qm3xpa?foo=1#bar" \
  "K7QM3XPA-AAAA-BBBB-CCCC-DDDD-EEEE" \
  "k7qm-3xpa-1111-2222-3333-4444-5555"
do
  clear_mock
  export MOCK_GET_MAP="{\"K7QM3XPA\":$(node -e 'console.log(JSON.stringify(process.argv[1]))' -- "$COMPLETE_REC")}"
  run_cmd "$TAKEDOWN" "$input"
  [ "$RC" -eq 0 ] || fail "takedown.sh valid input '$input' exited $RC: $(cat "$ERR")"
  grep -q "id K7QM3XPA" "$OUT" || fail "takedown.sh did not resolve '$input' to K7QM3XPA: $(cat "$OUT")"
  assert_log '[["--no-install","wrangler","kv","key","get","K7QM3XPA","--binding","KV_METADATA","--text","--remote"]]'
done
pass "takedown.sh accepts bare, lowercase, /d/ link, and 28-char typed code"

for bad_input in \
  "/d/SHORT#SECRET" \
  "https://odin.prismwalls.com/d/SHORT#SECRET" \
  "https://odin.prismwalls.com/d/K7QM3XPA9#SECRET" \
  "https://odin.prismwalls.com/privacy" \
  "/privacy" \
  "K7QM3XPA123" \
  "K7QM3XP" \
  "K7QM3XPA;echo" \
  '$(id)1234' \
  "--remote"
do
  clear_mock
  run_cmd "$TAKEDOWN" "$bad_input"
  [ "$RC" -eq 2 ] || fail "takedown.sh invalid input '$bad_input' expected exit 2, got $RC"
  assert_log '[]'
done

clear_mock
run_cmd "$TAKEDOWN" $'\033[2Jbad'
[ "$RC" -eq 2 ] || fail "takedown.sh ANSI invalid input expected exit 2, got $RC"
assert_log '[]'
node -e '
  const err = require("fs").readFileSync(process.argv[1], "utf8");
  if (/[\x00-\x08\x0b-\x1f\x7f-\x9f]/.test(err)) {
    console.error("stderr echoed raw escape sequence:", JSON.stringify(err));
    process.exit(1);
  }
' -- "$ERR" || fail "takedown.sh echoed raw escape sequence on stderr"
pass "takedown.sh rejects malformed, wrong-length, URL, and injection inputs with exit 2 and 0 wrangler calls"

clear_mock
export MOCK_GET_MAP="{\"K7QM3XPA\":$(node -e 'console.log(JSON.stringify(process.argv[1]))' -- "$COMPLETE_REC")}"
run_cmd "$TAKEDOWN" "K7QM3XPA"
[ "$RC" -eq 0 ] || fail "takedown.sh dry-run complete exited $RC"
assert_log '[["--no-install","wrangler","kv","key","get","K7QM3XPA","--binding","KV_METADATA","--text","--remote"]]'
node -e '
  const out = require("fs").readFileSync(process.argv[1], "utf8");
  const iR2 = out.indexOf("wrangler r2 object delete odin-prod/d7/K7QM3XPA/0123456789abcdef --remote");
  const iKv = out.indexOf("wrangler kv key delete K7QM3XPA --binding KV_METADATA --remote");
  if (iR2 < 0 || iKv < 0 || iR2 >= iKv) {
    console.error("dry-run complete order wrong:", out);
    process.exit(1);
  }
' -- "$OUT" || fail "takedown.sh dry-run complete output wrong"
pass "takedown.sh dry-run on complete prints R2 then KV and makes no delete calls"

clear_mock
export MOCK_GET_MAP="{\"K7QM3XPA\":$(node -e 'console.log(JSON.stringify(process.argv[1]))' -- "$COMPLETE_REC")}"
run_cmd "$TAKEDOWN" "K7QM3XPA" --confirm
[ "$RC" -eq 0 ] || fail "takedown.sh --confirm complete exited $RC: $(cat "$ERR")"
grep -q "taken down: K7QM3XPA" "$OUT" || fail "missing confirmation message: $(cat "$OUT")"
assert_log '[["--no-install","wrangler","kv","key","get","K7QM3XPA","--binding","KV_METADATA","--text","--remote"],["--no-install","wrangler","r2","object","delete","odin-prod/d7/K7QM3XPA/0123456789abcdef","--remote"],["--no-install","wrangler","kv","key","delete","K7QM3XPA","--binding","KV_METADATA","--remote"]]'
pass "takedown.sh --confirm on complete deletes R2 first, then KV"

UPLOADING_REC="$(node -e 'console.log(JSON.stringify({ status: "uploading", r2Key: "d7/K7QM3XPA/abcdef0123456789", uploadId: "\x1b[31mup\r\nid\x07" }))')"

clear_mock
export MOCK_GET_MAP="{\"K7QM3XPA\":$(node -e 'console.log(JSON.stringify(process.argv[1]))' -- "$UPLOADING_REC")}"
run_cmd "$TAKEDOWN" "K7QM3XPA"
[ "$RC" -eq 0 ] || fail "takedown.sh dry-run uploading exited $RC"
assert_log '[["--no-install","wrangler","kv","key","get","K7QM3XPA","--binding","KV_METADATA","--text","--remote"]]'
node -e '
  const out = require("fs").readFileSync(process.argv[1], "utf8");
  const iKv = out.indexOf("wrangler kv key delete K7QM3XPA --binding KV_METADATA --remote");
  const iR2 = out.indexOf("wrangler r2 object delete odin-prod/d7/K7QM3XPA/abcdef0123456789 --remote");
  if (iKv < 0 || iR2 < 0 || iKv >= iR2) {
    console.error("dry-run uploading order wrong:", out);
    process.exit(1);
  }
  if (!out.includes("unfinished (multipart upid)")) {
    console.error("expected sanitized uploadId in note:", out);
    process.exit(1);
  }
  if (/[\x00-\x09\x0b-\x1f\x7f-\x9f]/.test(out)) {
    console.error("unsanitized control chars in uploading output:", JSON.stringify(out));
    process.exit(1);
  }
' -- "$OUT" || fail "takedown.sh dry-run uploading output wrong"
pass "takedown.sh dry-run on uploading prints sanitized note and KV then R2"

clear_mock
export MOCK_GET_MAP="{\"K7QM3XPA\":$(node -e 'console.log(JSON.stringify(process.argv[1]))' -- "$UPLOADING_REC")}"
run_cmd "$TAKEDOWN" "K7QM3XPA" --confirm
[ "$RC" -eq 0 ] || fail "takedown.sh --confirm uploading exited $RC: $(cat "$ERR")"
grep -q "unfinished (multipart upid)" "$OUT" || fail "missing unfinished note: $(cat "$OUT")"
grep -q "taken down: K7QM3XPA" "$OUT" || fail "missing taken down message: $(cat "$OUT")"
assert_log '[["--no-install","wrangler","kv","key","get","K7QM3XPA","--binding","KV_METADATA","--text","--remote"],["--no-install","wrangler","kv","key","delete","K7QM3XPA","--binding","KV_METADATA","--remote"],["--no-install","wrangler","r2","object","delete","odin-prod/d7/K7QM3XPA/abcdef0123456789","--remote"]]'
pass "takedown.sh --confirm on uploading deletes KV first, then R2"

clear_mock
export MOCK_GET_MAP="{\"K7QM3XPA\":$(node -e 'console.log(JSON.stringify(process.argv[1]))' -- "$COMPLETE_REC")}"
run_cmd "$TAKEDOWN" "K7QM3XPA" --local --confirm
[ "$RC" -eq 0 ] || fail "takedown.sh --local --confirm exited $RC: $(cat "$ERR")"
assert_log '[["--no-install","wrangler","kv","key","get","K7QM3XPA","--binding","KV_METADATA","--preview","--text","--local"],["--no-install","wrangler","r2","object","delete","odin-preview/d7/K7QM3XPA/0123456789abcdef","--local"],["--no-install","wrangler","kv","key","delete","K7QM3XPA","--binding","KV_METADATA","--preview","--local"]]'
pass "takedown.sh --local uses preview_bucket_name and passes --local --preview"

cat > "$TOML" <<'EOF'
name = "odin"
[[r2_buckets]]
binding = "R2_BUCKET"
# preview_bucket_name = "commented-preview"
bucket_name = "odin-prod"
EOF
clear_mock
export MOCK_GET_MAP="{\"K7QM3XPA\":$(node -e 'console.log(JSON.stringify(process.argv[1]))' -- "$COMPLETE_REC")}"
run_cmd "$TAKEDOWN" "K7QM3XPA" --local --confirm
[ "$RC" -eq 0 ] || fail "takedown.sh --local fallback exited $RC: $(cat "$ERR")"
assert_log '[["--no-install","wrangler","kv","key","get","K7QM3XPA","--binding","KV_METADATA","--preview","--text","--local"],["--no-install","wrangler","r2","object","delete","odin-prod/d7/K7QM3XPA/0123456789abcdef","--local"],["--no-install","wrangler","kv","key","delete","K7QM3XPA","--binding","KV_METADATA","--preview","--local"]]'
pass "takedown.sh --local falls back to bucket_name when preview_bucket_name is absent"

cat > "$TOML" <<'EOF'
name = "odin"
[[r2_buckets]]
binding = "R2_BUCKET"
bucket_name = "odin-prod" # "trailing comment" with quotes
preview_bucket_name = 'odin-preview' # 'another' "comment"
EOF
clear_mock
export MOCK_GET_MAP="{\"K7QM3XPA\":$(node -e 'console.log(JSON.stringify(process.argv[1]))' -- "$COMPLETE_REC")}"
run_cmd "$TAKEDOWN" "K7QM3XPA"
[ "$RC" -eq 0 ] || fail "takedown.sh toml trailing comment default exited $RC: $(cat "$ERR")"
grep -q "bucket odin-prod" "$OUT" || fail "wrong prod bucket from commented toml: $(cat "$OUT")"
clear_mock
export MOCK_GET_MAP="{\"K7QM3XPA\":$(node -e 'console.log(JSON.stringify(process.argv[1]))' -- "$COMPLETE_REC")}"
run_cmd "$TAKEDOWN" "K7QM3XPA" --local
[ "$RC" -eq 0 ] || fail "takedown.sh toml trailing comment local exited $RC: $(cat "$ERR")"
grep -q "bucket odin-preview" "$OUT" || fail "wrong preview bucket from commented toml: $(cat "$OUT")"
pass "takedown.sh parses wrangler.toml cleanly with trailing quoted comments and single quotes"

for bad_bucket in "bad/bucket" "bad..bucket" "-leading"; do
  cat > "$TOML" <<EOF
name = "odin"
[[r2_buckets]]
binding = "R2_BUCKET"
bucket_name = "$bad_bucket"
EOF
  clear_mock
  run_cmd "$TAKEDOWN" "K7QM3XPA" --confirm
  [ "$RC" -eq 2 ] || fail "takedown.sh invalid bucket '$bad_bucket' expected exit 2, got $RC"
  assert_log '[]'
done
pass "takedown.sh rejects invalid bucket names in wrangler.toml"

write_default_toml

clear_mock
export MOCK_GET_MAP='{"K7QM3XPA":"Value not found\n"}'
run_cmd "$TAKEDOWN" "K7QM3XPA" --confirm
[ "$RC" -ne 0 ] || fail "takedown.sh said success for a link that may still be live"
grep -q "ODIN_ADMIN_TAKEDOWN_KEY" "$ERR" || fail "unexpected missing key output: $(cat "$ERR")"
assert_log '[["--no-install","wrangler","kv","key","get","K7QM3XPA","--binding","KV_METADATA","--text","--remote"]]'
pass "takedown.sh fails on Value not found without the admin key, with zero deletes"

clear_mock
export MOCK_GET_EXIT=1
export MOCK_GET_STDERR="KV authentication failed"
run_cmd "$TAKEDOWN" "K7QM3XPA" --confirm
[ "$RC" -ne 0 ] || fail "takedown.sh should fail when kv key get fails"
grep -q "KV authentication failed" "$ERR" || fail "takedown.sh swallowed stderr: $(cat "$ERR")"
assert_log '[["--no-install","wrangler","kv","key","get","K7QM3XPA","--binding","KV_METADATA","--text","--remote"]]'
pass "takedown.sh fails non-zero and preserves stderr on wrangler error"

for bad_rec in \
  'not json' \
  '[]' \
  'null' \
  '{"status":"deleted","r2Key":"d7/K7QM3XPA/0123456789abcdef"}' \
  '{"status":"complete","r2Key":"d7/OTHER123/0123456789abcdef"}' \
  '{"status":"complete","r2Key":"../other-bucket/secret"}' \
  '{"status":"complete","r2Key":"d7/K7QM3XPA/nothex0123456789"}' \
  '{"status":"complete"}'
do
  clear_mock
  export MOCK_GET_MAP="{\"K7QM3XPA\":$(node -e 'console.log(JSON.stringify(process.argv[1]))' -- "$bad_rec")}"
  run_cmd "$TAKEDOWN" "K7QM3XPA" --confirm
  [ "$RC" -ne 0 ] || fail "takedown.sh accepted corrupt record: $bad_rec"
  assert_log '[["--no-install","wrangler","kv","key","get","K7QM3XPA","--binding","KV_METADATA","--text","--remote"]]'
done
pass "takedown.sh rejects corrupt/mismatched KV records with non-zero exit and zero delete calls"

# --- admin endpoint (--local vs ODIN_API_URL) ---
cat > "$T/bin/curl" <<'EOF'
#!/usr/bin/env node
const fs = require("fs");
const args = process.argv.slice(2);
if (process.env.MOCK_CURL_LOG) {
  fs.appendFileSync(process.env.MOCK_CURL_LOG, JSON.stringify(args) + "\n");
}
const oIdx = args.indexOf("-o");
if (oIdx >= 0 && args[oIdx + 1]) fs.writeFileSync(args[oIdx + 1], '{"deleted":true}');
const authed = args.some(a => a.startsWith("Authorization:"));
process.stdout.write((authed ? process.env.MOCK_CURL_CODE : process.env.MOCK_CURL_PROBE) || "200");
EOF
chmod +x "$T/bin/curl"
export MOCK_CURL_LOG="$T/curl.log"
: > "$MOCK_CURL_LOG"
ODIN_ADMIN_TAKEDOWN_KEY="test-key" ODIN_API_URL="https://odin.prismwalls.com" \
  run_cmd "$TAKEDOWN" "K7QM3XPA" --local --confirm
[ "$RC" -eq 0 ] || fail "takedown.sh --local with ODIN_ADMIN_TAKEDOWN_KEY exited $RC: $(cat "$ERR")"
grep -q "http://127.0.0.1:8787/api/v3/admin/takedown/K7QM3XPA" "$MOCK_CURL_LOG" || fail "expected loopback URL, got: $(cat "$MOCK_CURL_LOG")"
! grep -q "https://odin.prismwalls.com" "$MOCK_CURL_LOG" || fail "--local leaked remote ODIN_API_URL: $(cat "$MOCK_CURL_LOG")"
pass "takedown.sh --local ignores ODIN_API_URL and never hits remote host"

MOCK_CURL_CODE=404 MOCK_CURL_PROBE=403 ODIN_ADMIN_TAKEDOWN_KEY="test-key" run_cmd "$TAKEDOWN" "K7QM3XPA" --confirm
[ "$RC" -eq 0 ] || fail "takedown.sh failed for a link that is gone: $(cat "$ERR")"
grep -q "Nothing to delete" "$OUT" || fail "unexpected output for a link that is gone: $(cat "$OUT")"
pass "takedown.sh exits 0 when the worker says the link is gone"

MOCK_CURL_CODE=404 MOCK_CURL_PROBE=404 ODIN_ADMIN_TAKEDOWN_KEY="test-key" run_cmd "$TAKEDOWN" "K7QM3XPA" --confirm
[ "$RC" -ne 0 ] || fail "takedown.sh said success while the worker has takedowns off"
grep -q "no ADMIN_TAKEDOWN_KEY secret" "$ERR" || fail "unexpected output with takedowns off: $(cat "$ERR")"
pass "takedown.sh fails when the worker has no ADMIN_TAKEDOWN_KEY"

echo "ALL $pass_count CHECKS PASSED"
