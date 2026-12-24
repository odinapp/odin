#!/usr/bin/env bash
# Makes every launcher icon from the SVGs in this folder. Needs macOS, Xcode 26+, Google Chrome and ImageMagick.
#   make icons
# Edit the SVGs, never the PNGs. A sticker lies on tile.svg, or on tile-dark.svg in dark mode.
#   black     the main icon. iOS and macOS build it from assets/appicon/AppIcon.icon.
#   violet, stickers     the other choices on the Odin Pro page (lib/services/app_icon.dart).
set -euo pipefail
cd "$(dirname "$0")/../.."
src=tool/icons
bundle=assets/appicon/AppIcon.icon
ios=ios/Runner/Assets.xcassets
res=android/app/src/main/res
chrome=${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}
ictool="$(xcode-select -p)/../Applications/Icon Composer.app/Contents/Executables/ictool"
for tool in "$chrome" "$ictool"; do [ -x "$tool" ] || { echo "Not found: $tool" >&2; exit 1; }; done
command -v magick >/dev/null || { echo "Install ImageMagick: brew install imagemagick" >&2; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

for svg in tile tile-dark sticker-black sticker-violet sticker-stickers; do
  "$chrome" --headless --disable-gpu --hide-scrollbars --default-background-color=00000000 \
    --window-size=1024,1024 --screenshot="$tmp/$svg.png" "file://$PWD/$src/$svg.svg" >/dev/null 2>&1 || true
  [ -s "$tmp/$svg.png" ] || { echo "Chrome could not draw $svg.svg" >&2; exit 1; }
done

cp "$tmp"/tile.png "$tmp"/tile-dark.png "$bundle/Assets/"
cp "$tmp/sticker-black.png" "$bundle/Assets/sticker.png"

density=(mdpi 48 108 hdpi 72 162 xhdpi 96 216 xxhdpi 144 324 xxxhdpi 192 432)
for name in black violet stickers; do
  sticker=$tmp/sticker-$name.png

  # The finished tile as iOS draws it, with its rounded corners.
  cp -R "$bundle" "$tmp/$name.icon"
  cp "$sticker" "$tmp/$name.icon/Assets/sticker.png"
  "$ictool" "$tmp/$name.icon" --export-image --output-file "$tmp/$name.png" --platform iOS \
    --rendition Default --width 1024 --height 1024 --scale 1 >/dev/null 2>&1 || true
  [ -s "$tmp/$name.png" ] || { echo "ictool could not draw $name" >&2; exit 1; }
  magick "$tmp/$name.png" -resize 264x264 -depth 8 -strip "PNG32:assets/png/icon_$name.png"

  # Android: the launcher crops the middle 72 of 108 dp to its own shape, so the sticker is small.
  suffix=$([ "$name" = black ] || echo "_$name")
  for ((i = 0; i < ${#density[@]}; i += 3)); do
    dir=${density[i]} legacy=${density[i + 1]} layer=${density[i + 2]}
    mkdir -p "$res/drawable-$dir" "$res/mipmap-$dir"
    magick "$sticker" -resize 58% -background none -gravity center -extent 1024x1024 \
      -resize "${layer}x$layer" -depth 8 -strip "PNG32:$res/drawable-$dir/ic_launcher_foreground$suffix.png"
    magick "$tmp/tile.png" -alpha off -resize "${layer}x$layer" -depth 8 -strip \
      "PNG24:$res/drawable-$dir/ic_launcher_background.png"
    magick "$tmp/$name.png" -resize "${legacy}x$legacy" -depth 8 -strip \
      "PNG32:$res/mipmap-$dir/ic_launcher$suffix.png"
  done

  # iOS alternates are plain images, not .icon files, which would each add about 7 MB to the app.
  [ "$name" = black ] && continue
  set=$ios/AppIcon$([ "$name" = violet ] && echo Violet || echo Stickers).appiconset
  for look in tile tile-dark; do
    magick "$tmp/$look.png" "$sticker" -composite -alpha off -depth 8 -strip "PNG24:$set/$look.png"
  done
done

magick "$tmp/black.png" -resize 512x512 -depth 8 -strip PNG32:assets/icon.png
magick "$tmp/black.png" -resize 192x192 -depth 8 -strip PNG32:odin-worker/public/icon.png
magick "$tmp/black.png" -define icon:auto-resize=256,128,64,48,32,16 windows/runner/resources/app_icon.ico
echo "Icons made. Look at them before you commit."
