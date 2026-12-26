#!/bin/bash
# Builds Buoy.app: universal (Apple silicon + Intel), macOS 14.4 or later. Quit Buoy first.
# It is ad-hoc signed, so macOS asks for the audio permission again whenever the app has changed.
# The release workflow sets VERSION, BUILD_NUMBER and SIGN_IDENTITY (a Developer ID certificate).
set -e
cd "$(dirname "$0")"
app=Buoy.app/Contents
mkdir -p $app/MacOS $app/Resources icon/AppIcon.iconset

# Images: the SVGs are the only source. The menu bar uses its two directly.
for size in 16 32 128 256 512; do
  for scale in 1 2; do
    px=$((size * scale)); suffix=$([ $scale = 2 ] && echo @2x || true)
    sips -s format png -z $px $px icon/AppIcon.svg --out "icon/AppIcon.iconset/icon_${size}x${size}$suffix.png" >/dev/null
  done
done
iconutil -c icns icon/AppIcon.iconset -o $app/Resources/AppIcon.icns
cp icon/MenuIdle.svg icon/MenuActive.svg $app/Resources/

cp Info.plist $app/
plutil -replace CFBundleShortVersionString -string "${VERSION:-0.0.0}" $app/Info.plist
plutil -replace CFBundleVersion -string "${BUILD_NUMBER:-0}" $app/Info.plist
clang -fobjc-arc -O2 -Wall -Werror=unguarded-availability -Werror=unguarded-availability-new \
  -mmacosx-version-min=14.4 -arch arm64 -arch x86_64 \
  Buoy.m -framework AppKit -framework CoreAudio -framework QuartzCore -o $app/MacOS/Buoy
codesign -f -s "${SIGN_IDENTITY:--}" --options runtime --timestamp Buoy.app
