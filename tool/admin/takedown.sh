#!/usr/bin/env bash
# Take a file down: delete its R2 object, then its KV record.
#   tool/admin/takedown.sh <id | full link | typed code> [--confirm] [--local]
# Default is a dry run. --confirm deletes. --local targets `wrangler dev`'s
# local storage (odin-worker/.wrangler/state) instead of production.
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

# Pull the 8-symbol id out of a link (/d/<ID>#<SECRET>), a typed code (<ID>-SSSS-...) or a bare id.
if [[ "$target" == */d/* ]]; then raw="${target#*/d/}"; else raw="$target"; fi
id="$(printf '%s' "$raw" | tr 'a-z' 'A-Z' | tr -cd '0-9A-Z' | cut -c1-8)"
[[ "$id" =~ ^[0-9A-Z]{8}$ ]] || { echo "could not read an 8-symbol id from: $target" >&2; exit 2; }

cd "$(dirname "$0")/../../odin-worker"
[ -f wrangler.toml ] || { echo "odin-worker/wrangler.toml is missing (copy wrangler.toml.example)" >&2; exit 2; }
# `wrangler dev` keeps its data under the preview namespace and bucket, so --local uses those.
key=bucket_name; kvflag=""
if [ "$scope" = "--local" ]; then key=preview_bucket_name; kvflag="--preview"; fi
bucket="$(sed -n "s/^$key *= *\"\(.*\)\"/\1/p" wrangler.toml | head -1)"
[ -n "$bucket" ] || { echo "no $key in wrangler.toml" >&2; exit 2; }

wr() { npx --no-install wrangler "$@" $scope; }

where="PRODUCTION"; [ "$scope" = "--local" ] && where="LOCAL (wrangler dev storage)"
echo "target: $where, id $id, bucket $bucket"

rec="$(wr kv key get "$id" --binding KV_METADATA $kvflag --text 2>/dev/null || true)"
if ! printf '%s' "$rec" | node -e 'JSON.parse(require("fs").readFileSync(0, "utf8"))' 2>/dev/null; then
  echo "no KV record for $id (already expired or taken down). Nothing to delete."
  exit 0
fi
read -r status r2key upload_id < <(printf '%s' "$rec" | node -e '
  const r = JSON.parse(require("fs").readFileSync(0, "utf8"));
  console.log([r.status, r.r2Key, r.uploadId].join(" "));')
echo "record: status=$status r2Key=$r2key"

if [ "$status" != "complete" ]; then
  echo "note: the upload is unfinished (multipart $upload_id). wrangler cannot abort a multipart upload;"
  echo "      deleting the record stops it (the upload token no longer matches) and the bucket's lifecycle rule"
  echo "      clears the leftover parts."
fi

if [ "$confirm" -ne 1 ]; then
  echo "dry run. Would run:"
  echo "  wrangler r2 object delete $bucket/$r2key $scope"
  echo "  wrangler kv key delete $id --binding KV_METADATA $kvflag $scope"
  echo "add --confirm to do it."
  exit 0
fi

wr r2 object delete "$bucket/$r2key"
wr kv key delete "$id" --binding KV_METADATA $kvflag
echo "taken down: $id"
