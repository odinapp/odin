#!/usr/bin/env bash
# Build and sign Odin's App Store ipa (com.hash.odin, team X2955Z4CKQ) from pubspec's version.
# Signs with the `prism` App Store Connect API key, so it needs no Apple ID in Xcode
# (the path Prism 3.0.9 shipped with). Prints the ipa path on the last line.
set -euo pipefail
cd "$(dirname "$0")/../.."
KEY_ID="${ASC_KEY_ID:-B3QRNA5QHB}"
KEY_PATH="${ASC_KEY_PATH:-$HOME/.asc/keys/AuthKey_$KEY_ID.p8}"
[ -f "$KEY_PATH" ] || { echo "build_ipa: missing $KEY_PATH" >&2; exit 1; }
ISSUER=$(asc --profile prism auth issuer-id)

version=$(sed -n 's/^version: //p' pubspec.yaml | head -1)
[ -n "$version" ] && [[ "$version" == *+* ]] || { echo "build_ipa: bad version in pubspec.yaml" >&2; exit 1; }
name=${version%%+*}
number=${version##*+}
ARCHIVE=build/ios/archive/Runner.xcarchive
AUTH=(-allowProvisioningUpdates -authenticationKeyPath "$KEY_PATH"
      -authenticationKeyID "$KEY_ID" -authenticationKeyIssuerID "$ISSUER")

rm -rf build/ios/archive build/ios/ipa build/ios/iphonesimulator
fvm flutter build ios --config-only --release --build-name "$name" --build-number "$number"
xcodebuild -workspace ios/Runner.xcworkspace -scheme Runner -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$ARCHIVE" archive "${AUTH[@]}" -quiet
./scripts/fix_ios_archive_dsyms.sh "$ARCHIVE"
xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath build/ios/ipa \
  -exportOptionsPlist tool/release/ExportOptions.plist "${AUTH[@]}" -quiet

shopt -s nullglob
ipas=(build/ios/ipa/*.ipa)
ipa="${ipas[0]:-}"
[ -n "$ipa" ] || { echo "build_ipa: export produced no ipa" >&2; exit 1; }
built=$(unzip -p "$ipa" 'Payload/*.app/Info.plist' | plutil -extract CFBundleVersion raw -)
[ "$built" = "$number" ] || { echo "build_ipa: ipa CFBundleVersion $built != pubspec $number" >&2; exit 1; }
echo "$ipa"
