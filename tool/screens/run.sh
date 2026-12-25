#!/usr/bin/env bash
# Screenshots every phone screen of the app on an iOS simulator and opens them.
#   tool/screens/run.sh [simulator-udid]    default: the first booted simulator
# Output: build/screens/index.html and one PNG per screen.
set -euo pipefail
cd -- "$(dirname -- "$0")/../.."
[ -f pubspec.yaml ] && [ -f tool/screens/main.dart ] || {
  echo "Run this script from the Odin repo." >&2
  exit 1
}

udid="${1:-$(xcrun simctl list devices booted | grep -oE '[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}' | head -1 || true)}"
[ -n "$udid" ] || { echo "Boot an iOS simulator first, or pass its UDID." >&2; exit 1; }

# `flutter run` rewrites these. Put them back, unless they already had changes
# of yours. Nothing else in ios/ is touched, so edits made meanwhile survive.
tracked=(ios/Podfile.lock ios/Runner.xcodeproj/project.pbxproj
  ios/Runner.xcodeproj/xcshareddata/xcschemes/Runner.xcscheme)
created=(ios/Runner.xcodeproj/project.xcworkspace/xcshareddata/swiftpm
  ios/Runner.xcworkspace/xcshareddata/swiftpm)
# A failed `git status` must not read as "clean".
changes=$(git status --porcelain -uall -- "${tracked[@]}" "${created[@]}") || exit 1

out="$PWD/build/screens"
rm -rf -- "$out"
mkdir -p -- "$out"
[ -f .env ] || touch .env # A declared asset; the capture never reads it.

cleanup() {
  # Or the next build started from Xcode would be this tool, not Odin.
  local f rc=0
  for f in ios/Flutter/Generated.xcconfig ios/Flutter/flutter_export_environment.sh; do
    [ -f "$f" ] && /usr/bin/sed -i '' -e '/FLUTTER_TARGET=/d' -e '/DART_DEFINES=/d' "$f" || true
  done
  [ -z "$changes" ] || return 0
  git checkout -q -- "${tracked[@]}" || rc=1
  git clean -fdq -- "${created[@]}" || rc=1
  [ "$rc" -eq 0 ] ||
    echo "Could not restore the project files in ios/: check git status." >&2
}
trap cleanup EXIT

# The app quits by itself when it is done, which ends `flutter run`.
fvm flutter run --debug -d "$udid" -t tool/screens/main.dart --dart-define="OUT=$out" || true

# Written last, so it is only there when every screen worked.
[ -f "$out/index.html" ] || { echo "Capture failed: see the error above." >&2; exit 1; }
echo "$out/index.html"
[ -n "${NO_OPEN:-}" ] || open "$out/index.html"
