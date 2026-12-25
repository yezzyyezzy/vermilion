#!/bin/bash
# 撤销 install.sh：从 Claude Code 和 AGY 的配置里去掉朱批自己的内容，之后的其他改动都保留。
# 不删应用，也不删批注记录。
set -euo pipefail
exec python3 "$(dirname "$0")/integrate.py" uninstall
