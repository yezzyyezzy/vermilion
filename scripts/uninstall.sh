#!/bin/bash
# 从 Claude Code 和 AGY 的配置里去掉 Vermilion 自己的内容，其他改动都保留。和应用里点「撤销」一样。
# 不删应用，也不删批注记录。
set -euo pipefail
cd "$(dirname "$0")/.."
for app in /Applications/Vermilion.app build/Vermilion.app; do
  if [ -x "$app/Contents/Helpers/vermilion" ]; then exec "$app/Contents/Helpers/vermilion" setup disconnect; fi
done
echo "找不到 Vermilion。先运行 bash scripts/install.sh，再运行这条命令。" >&2
exit 1
