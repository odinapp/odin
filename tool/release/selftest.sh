#!/usr/bin/env bash
# Offline self-check for tool/release: no network, no store calls, no writes outside a temp dir.
set -euo pipefail
cd "$(dirname "$0")"
HERE=$(pwd)
python3 version.py self-test
./notes_commits.sh --self-test
for s in *.sh; do bash -n "$s"; done
plutil -lint -s ExportOptions.plist

T=$(mktemp -d)
SRV_PID=""
trap '[ -z "$SRV_PID" ] || kill "$SRV_PID" 2>/dev/null || true; rm -rf "$T"' EXIT
export NO_PROXY=127.0.0.1 no_proxy=127.0.0.1
die() { echo "selftest FAIL: $*" >&2; exit 1; }
g() { git -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
mode_of() { stat -f %Lp "$1" 2>/dev/null || stat -c %a "$1"; }

# worktree.sh against a temp origin + main checkout.
git init -q --bare "$T/origin.git"
git -C "$T/origin.git" symbolic-ref HEAD refs/heads/main
git init -q "$T/main"
git -C "$T/main" checkout -q -b main
printf 'android/key.properties\nandroid/odin-release.keystore\n.env\nodin-worker/wrangler.toml\n' > "$T/main/.gitignore"
printf 'name: odin\nversion: 1.0.0+1\n' > "$T/main/pubspec.yaml"
mkdir -p "$T/main/android"
: > "$T/main/android/.gitkeep"   # the real repo tracks android/, so the worktree has the directory
g -C "$T/main" add .gitignore pubspec.yaml android/.gitkeep
g -C "$T/main" commit -q -m init
git -C "$T/main" remote add origin "$T/origin.git"
git -C "$T/main" push -q origin main
echo fake > "$T/main/android/odin-release.keystore"
echo 'storeFile=odin-release.keystore' > "$T/main/android/key.properties"
chmod 644 "$T/main/android/odin-release.keystore" "$T/main/android/key.properties"

wt() { ODIN_MAIN="$T/main" ODIN_RELEASE_WT="$T/wt" "$HERE/worktree.sh"; }
out=$(wt 2>/dev/null) || die "worktree.sh: initial creation failed"
[ "$out" = "$T/wt" ] || die "worktree.sh: stdout is not only the path: $out"
for f in android/odin-release.keystore android/key.properties; do
  [ "$(mode_of "$T/wt/$f")" = 600 ] || die "worktree.sh: $f is not mode 600"
done
[ -f "$T/wt/.env" ] && [ ! -s "$T/wt/.env" ] || die "worktree.sh: .env is not empty"

echo '# bump' >> "$T/wt/pubspec.yaml"
if wt >/dev/null 2>&1; then die "worktree.sh: reset an uncommitted pubspec bump"; fi
git -C "$T/wt" checkout -q pubspec.yaml

g -C "$T/wt" commit -q --allow-empty -m unpushed
if wt >/dev/null 2>&1; then die "worktree.sh: reset an unpushed commit"; fi
git -C "$T/wt" reset -q --hard origin/main

echo 'storeFile=other.keystore' > "$T/main/android/key.properties"
if wt >/dev/null 2>&1; then die "worktree.sh: accepted a bad storeFile"; fi
echo 'storeFile=odin-release.keystore' > "$T/main/android/key.properties"
wt >/dev/null 2>&1 || die "worktree.sh: reset of a clean worktree failed"
echo "worktree.sh self-test: ok"

# smoke.sh against a loopback server (random port).
cat > "$T/server.py" <<'PY'
import http.server, json, sys
mode, portfile = sys.argv[1], sys.argv[2]

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        hdrs = {"Content-Type": "application/json"}
        code = 200
        if self.path == "/api/v3/config":
            body = json.dumps({} if mode == "notiers" else {"tiers": {"free": {"maxBytes": 100}}})
        elif self.path == "/d/AAAAAAAA":
            body = "<html></html>"
            hdrs["Content-Type"] = "text/html"
            if mode != "nocsp":
                hdrs["Content-Security-Policy"] = "default-src 'none'; script-src 'self'"
        elif self.path == "/.well-known/assetlinks.json":
            pkg = "com.other.app" if mode == "nopkg" else "com.odin.odin"
            fps = [] if mode == "nofp" else ["AA:BB:CC"]
            body = json.dumps([{"relation": ["delegate_permission/common.handle_all_urls"],
                                "target": {"namespace": "android_app", "package_name": pkg,
                                           "sha256_cert_fingerprints": fps}}], indent=2)
        else:
            code, body = 404, "{}"
        data = body.encode()
        self.send_response(code)
        for k, v in hdrs.items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(portfile, "w").write(str(s.server_address[1]))
s.serve_forever()
PY

smoke_case() {   # <mode> <pass|fail>
  local mode="$1" want="$2" i rc
  rm -f "$T/port"
  python3 -I "$T/server.py" "$mode" "$T/port" &
  SRV_PID=$!
  for i in $(seq 1 100); do [ -s "$T/port" ] && break; sleep 0.1; done
  [ -s "$T/port" ] || die "smoke.sh: test server did not start"
  if "$HERE/smoke.sh" "http://127.0.0.1:$(cat "$T/port")" >/dev/null 2>&1; then rc=pass; else rc=fail; fi
  kill "$SRV_PID" 2>/dev/null || true
  wait "$SRV_PID" 2>/dev/null || true
  SRV_PID=""
  [ "$rc" = "$want" ] || die "smoke.sh: case '$mode' expected $want, got $rc"
}
smoke_case ok pass
smoke_case notiers fail
smoke_case nocsp fail
smoke_case nopkg fail
smoke_case nofp fail
echo "smoke.sh self-test: ok"

echo "tool/release self-test: ok"
