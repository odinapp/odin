#!/usr/bin/env bash
# Take a file down: delete its bytes in R2, then its record.
#   tool/admin/takedown.sh <id | full link | typed code> [--confirm] [--local]
# Default is a dry run. --confirm deletes. --local targets `wrangler dev`'s
# local storage (odin-worker/.wrangler/state) instead of production.
# Needs ODIN_ADMIN_TAKEDOWN_KEY (the worker's ADMIN_TAKEDOWN_KEY secret); without it only old KV links are found.
set -euo pipefail

usage() { sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-2}"; }

target="" confirm=0 scope="--remote"
for a in "$@"; do
  case "$a" in
    --confirm) confirm=1 ;;
    --local) scope="--local" ;;
    -h|--help) usage 0 ;;
    -*) echo "unknown flag: $a" >&2; usage ;;
    *) [ -z "$target" ] || usage; target="$a" ;;
  esac
done
[ -n "$target" ] || usage

id="$(node -e '
  const raw = process.argv[1].trim();
  let id = "";
  if (raw.includes("/d/")) {
    const m = /^(?:https?:\/\/[^/\s]+)?\/d\/([0-9A-Za-z]{8}(?:[0-9A-Za-z]{8})?)(?:[/?#].*)?$/.exec(raw);
    if (m) id = m[1].toUpperCase();
  } else if (/^[0-9A-Za-z\s-]+$/.test(raw)) {
    const clean = raw.replace(/[\s-]+/g, "");
    if (clean.length === 8 || clean.length === 16 || clean.length === 28) id = clean.slice(0, clean.length === 16 ? 16 : 8).toUpperCase();
  }
  if (!/^[0-9A-Z]{8}([0-9A-Z]{8})?$/.test(id)) {
    process.stderr.write("could not read a valid 8- or 16-symbol id from input\n");
    process.exit(2);
  }
  console.log(id);
' -- "$target")"
[[ "$id" =~ ^[0-9A-Z]{8}([0-9A-Z]{8})?$ ]] || { echo "could not read a valid 8- or 16-symbol id from input" >&2; exit 2; }

# When ODIN_ADMIN_TAKEDOWN_KEY is set, use the Worker admin endpoint (handles both ShareDO and legacy KV records).
if [ -n "${ODIN_ADMIN_TAKEDOWN_KEY:-}" ]; then
  if [ "$scope" = "--local" ]; then
    api_url="http://127.0.0.1:8787"
  else
    api_url="${ODIN_API_URL:-https://odin.prismwalls.com}"
  fi
  api_url="${api_url%/}"
  method="GET"
  if [ "$confirm" -eq 1 ]; then method="DELETE"; fi
  http_code="$(curl -sS -o /tmp/odin-takedown-resp.$$ -w '%{http_code}' -X "$method" \
    -H "Authorization: Bearer $ODIN_ADMIN_TAKEDOWN_KEY" \
    "$api_url/api/v3/admin/takedown/$id")"
  body="$(cat /tmp/odin-takedown-resp.$$)"
  rm -f /tmp/odin-takedown-resp.$$
  if [ "$http_code" = "404" ]; then
    # The worker also answers 404 when it has no ADMIN_TAKEDOWN_KEY. A request without a key tells them
    # apart: 403 when takedowns are on.
    probe="$(curl -sS -o /dev/null -w '%{http_code}' "$api_url/api/v3/admin/takedown/$id")"
    if [ "$probe" != "403" ]; then
      echo "the worker at $api_url has no ADMIN_TAKEDOWN_KEY secret, so nothing was checked or deleted (see docs/release.md)" >&2
      exit 1
    fi
    echo "no record for $id (already expired or taken down). Nothing to delete."
    exit 0
  fi
  if [ "$http_code" != "200" ]; then
    echo "admin takedown failed (HTTP $http_code): $body" >&2
    exit 1
  fi
  if [ "$confirm" -ne 1 ]; then
    echo "dry run ($api_url): $body"
    echo "add --confirm to delete."
  else
    echo "taken down: $id ($body)"
  fi
  exit 0
fi

cd "$(dirname "$0")/../../odin-worker"
[ -f wrangler.toml ] || { echo "odin-worker/wrangler.toml is missing (copy wrangler.toml.example)" >&2; exit 2; }
kvflags=()
if [ "$scope" = "--local" ]; then kvflags=(--preview); fi
bucket="$(node -e '
  const lines = require("fs").readFileSync("wrangler.toml", "utf8").split(/\r?\n/);
  const scope = process.argv[1];
  const find = key => {
    const re = new RegExp(`^[ \\t]*${key}[ \\t]*=[ \\t]*(["\\x27])([^"\\x27]+)\\1[ \\t]*(?:#.*)?$`);
    for (const line of lines) {
      const m = re.exec(line);
      if (m) return m[2];
    }
    return "";
  };
  const bucket = scope === "--local"
    ? (find("preview_bucket_name") || find("bucket_name"))
    : find("bucket_name");
  if (!bucket) {
    const want = scope === "--local" ? "preview_bucket_name or bucket_name" : "bucket_name";
    process.stderr.write(`no ${want} in wrangler.toml\n`);
    process.exit(2);
  }
  if (!/^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$/.test(bucket)) {
    process.stderr.write("invalid bucket name in wrangler.toml\n");
    process.exit(2);
  }
  console.log(bucket);
' -- "$scope")"
[[ "$bucket" =~ ^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$ ]] || { echo "invalid bucket name in wrangler.toml" >&2; exit 2; }

wr() { npx --no-install wrangler "$@" "$scope"; }

where="PRODUCTION"
if [ "$scope" = "--local" ]; then where="LOCAL (wrangler dev storage)"; fi
echo "target: $where, id $id, bucket $bucket"

rec="$(wr kv key get "$id" --binding KV_METADATA ${kvflags[@]+"${kvflags[@]}"} --text)"
if [ "$rec" = "Value not found" ]; then
  echo "no KV record for $id. Newer links are not in KV, so this link may still be live." >&2
  echo "Set ODIN_ADMIN_TAKEDOWN_KEY and run this again (see docs/release.md)." >&2
  exit 1
fi

parsed="$(printf '%s' "$rec" | node -e '
  const id = process.argv[1];
  let r;
  try {
    r = JSON.parse(require("fs").readFileSync(0, "utf8"));
  } catch {
    process.stderr.write(`invalid KV record JSON for ${id}\n`);
    process.exit(1);
  }
  if (!r || typeof r !== "object" || Array.isArray(r)) {
    process.stderr.write(`KV record for ${id} is not a JSON object\n`);
    process.exit(1);
  }
  if (r.status !== "complete" && r.status !== "uploading") {
    process.stderr.write(`unexpected status in KV record for ${id}\n`);
    process.exit(1);
  }
  const keyRe = new RegExp(`^d[0-9]+/${id}/[0-9a-f]{16}$`);
  if (typeof r.r2Key !== "string" || !keyRe.test(r.r2Key)) {
    process.stderr.write(`unexpected r2Key in KV record for ${id}\n`);
    process.exit(1);
  }
  const uploadId = typeof r.uploadId === "string"
    ? r.uploadId
        .replace(/\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)/g, "")
        .replace(/\x1b[PX^_][\s\S]*?(?:\x1b\\|\x07)/g, "")
        .replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, "")
        .replace(/\x1b[@-Z\\-_]/g, "")
        .replace(/\x9b[0-?]*[ -/]*[@-~]/g, "")
        .replace(/\x9d[^\x07\x9c]*(?:\x07|\x9c)/g, "")
        .replace(/[\x90\x98\x9e\x9f][\s\S]*?(?:\x9c|\x07)/g, "")
        .replace(/[\x00-\x20\x7f-\x9f\u061c\u200e\u200f\u2028\u2029\u202a-\u202e\u2066-\u2069\s]+/g, "") || "-"
    : "-";
  console.log(`${r.status} ${r.r2Key} ${uploadId}`);
' -- "$id")"
read -r status r2key upload_id <<< "$parsed"
[[ "$r2key" =~ ^d[0-9]+/${id}/[0-9a-f]{16}$ ]] || { echo "invalid r2Key for $id" >&2; exit 1; }
echo "record: status=$status r2Key=$r2key"

if [ "$status" = "uploading" ]; then
  echo "note: the upload is unfinished (multipart $upload_id). wrangler cannot abort a multipart upload;"
  echo "      deleting the record stops it (the upload token no longer matches) and the bucket's lifecycle rule"
  echo "      clears the leftover parts."
fi

r2_cmd="wrangler r2 object delete $bucket/$r2key $scope"
kv_cmd="wrangler kv key delete $id --binding KV_METADATA${kvflags[*]+ ${kvflags[*]}} $scope"

if [ "$confirm" -ne 1 ]; then
  echo "dry run. Would run:"
  if [ "$status" = "uploading" ]; then
    echo "  $kv_cmd"
    echo "  $r2_cmd"
  else
    echo "  $r2_cmd"
    echo "  $kv_cmd"
  fi
  echo "add --confirm to do it."
  exit 0
fi

if [ "$status" = "uploading" ]; then
  wr kv key delete "$id" --binding KV_METADATA ${kvflags[@]+"${kvflags[@]}"}
  wr r2 object delete "$bucket/$r2key"
else
  wr r2 object delete "$bucket/$r2key"
  wr kv key delete "$id" --binding KV_METADATA ${kvflags[@]+"${kvflags[@]}"}
fi
echo "taken down: $id"
