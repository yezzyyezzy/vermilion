#!/bin/bash
# 在这台 Mac 上编译 Vermilion，放进 /Applications 并打开。重复运行就是更新。
#   bash scripts/install.sh
# 这个脚本不改任何命令行工具的配置。打开以后，在「接入命令行工具」里点一下才会接入。
set -euo pipefail
cd "$(dirname "$0")/.."

stop() { echo "$1" >&2; exit 1; }
[ "$(uname)" = Darwin ] || stop "Vermilion 只能在 Mac 上用。"
[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ] || stop "需要 macOS 14 或更新的版本，这台是 $(sw_vers -productVersion)。"
xcode-select -p >/dev/null 2>&1 || stop "需要 Apple 的命令行开发工具。先运行 xcode-select --install，装好后再运行一次这条命令。"
xcrun --find swift >/dev/null 2>&1 || stop "找不到 swift。先运行 xcode-select --install，装好后再运行一次这条命令。"

bash scripts/build-app.sh
# 旧版还开着就先关掉，批注是随写随存的，不会丢。命令行工具不用退出。
if pkill -f "^/Applications/Vermilion.app/Contents/MacOS/"; then echo "已关闭正在运行的旧版"; sleep 1; fi
build/Vermilion.app/Contents/Helpers/vermilion setup app
open /Applications/Vermilion.app
echo
echo "已打开 Vermilion。第一次用，或者有东西要更新时，它会自己显示「接入命令行工具」。"
echo "平时也能从菜单「Vermilion > 接入命令行工具…」打开。"
