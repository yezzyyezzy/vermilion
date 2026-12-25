#!/bin/bash
# 正式接入 Claude Code 和 AGY。装好后在任何文件夹里都能送审，重复运行也没关系。
# 会改这些地方，只加朱批自己的内容，改之前先备份：
#   /Applications/Vermilion.app
#   ~/.claude.json、~/.claude/settings.json、~/.claude/skills/vermilion-review/
#   ~/.gemini/config/mcp_config.json、~/.gemini/antigravity-cli/settings.json、~/.gemini/config/skills/vermilion-review/
# 撤销：bash scripts/uninstall.sh
set -euo pipefail
exec python3 "$(dirname "$0")/integrate.py" install
