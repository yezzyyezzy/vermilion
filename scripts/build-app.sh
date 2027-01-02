#!/bin/bash
# 编译并组装 build/Vermilion.app。不安装软件，不写这个文件夹以外的地方。
set -euo pipefail
cd "$(dirname "$0")/.."

[ "$(uname)" = Darwin ] || { echo "要在 Mac 上运行"; exit 1; }

echo "正在编译，第一次大约要一两分钟……"
# 只装 Command Line Tools 时，SwiftPM 会多传几个不存在的搜索路径，链接器每次都警告，和代码无关，滤掉。
swift build -c release 2>&1 | grep -v "ld: warning: search path '/Library/Developer/CommandLineTools/Developer/"
bin="$(swift build -c release --show-bin-path)"

app="build/Vermilion.app"
next="build/.next/Vermilion.app"
rm -rf build/.next
mkdir -p "$next/Contents/MacOS" "$next/Contents/Helpers" "$next/Contents/Resources"
cp "$bin/VermilionApp" "$next/Contents/MacOS/Vermilion"
cp "$bin/vermilion" "$next/Contents/Helpers/vermilion"
cp -R Resources/web "$next/Contents/Resources/web"
cp Resources/THIRD-PARTY-LICENSES.txt "$next/Contents/Resources/"
mkdir "$next/Contents/Resources/integrations"   # 接入时从这里拿登记内容和技能
cp -R integrations/claude-code integrations/agy "$next/Contents/Resources/integrations/"
iconutil -c icns Resources/AppIcon.iconset -o "$next/Contents/Resources/AppIcon.icns"
cp Resources/Info.plist "$next/Contents/Info.plist"

plutil -lint "$next/Contents/Info.plist"
# 开启 Hardened Runtime：别的程序不能往里面注入代码，借用它的文件夹权限。
codesign --force --options runtime --sign - "$next/Contents/Helpers/vermilion"
codesign --force --options runtime --sign - "$next"
codesign --verify --deep --strict "$next"

# 旧版还开着就先关掉，不然系统会继续用旧的。批注是随写随存的，不会丢。
if pkill -f "$PWD/$app/Contents/MacOS/Vermilion"; then echo "已关闭正在运行的旧版"; sleep 1; fi
rm -rf "$app"
mv "$next" "$app"
rm -rf build/.next

echo
echo "编译好了：$PWD/$app"
echo "试用：bash \"$PWD/scripts/try.sh\""
