#!/bin/bash
# 编译并做成可以分发的 DMG：build/Vermilion-<版本>-<架构>.dmg。
# 只有本机签名，没有经过 Apple 公证，别人第一次打开时会被系统拦下，见 README。
#   bash scripts/build-dmg.sh
set -euo pipefail
cd "$(dirname "$0")/.."

bash scripts/build-app.sh
version="$(plutil -extract CFBundleShortVersionString raw build/Vermilion.app/Contents/Info.plist)"
dmg="build/Vermilion-$version-$(uname -m).dmg"

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
cp -R build/Vermilion.app "$stage/"
ln -s /Applications "$stage/Applications"
hdiutil create -volname "朱批 Vermilion $version" -srcfolder "$stage" -format UDZO -ov "$dmg"
hdiutil verify "$dmg"

echo
echo "做好了：$PWD/$dmg"
shasum -a 256 "$dmg"
