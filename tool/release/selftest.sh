#!/usr/bin/env bash
# Offline self-check for tool/release: no network, no store calls, no writes outside a temp dir.
set -euo pipefail
cd "$(dirname "$0")"
python3 version.py self-test
./notes_commits.sh --self-test
for s in *.sh; do bash -n "$s"; done
plutil -lint -s ExportOptions.plist
echo "tool/release self-test: ok"
