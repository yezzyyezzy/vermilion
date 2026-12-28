#!/bin/bash
# 用真的 Claude Code 试一次。只对这一次有效：不改 ~/.claude，不登记服务，不装技能。
#   bash scripts/try-claude.sh
#   bash scripts/try-claude.sh "写一份……给我审"
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
command -v claude >/dev/null || { echo "找不到 claude 命令"; exit 1; }

folder="$root/build/试用/claude-$(date +%m%d-%H%M%S)"
mkdir -p "$folder"
vermilion="$root/build/Vermilion.app/Contents/Helpers/vermilion"
[ -x "$vermilion" ] || { echo "先运行 bash scripts/build-app.sh"; exit 1; }
cat > "$folder/.mcp-vermilion.json" <<JSON
{"mcpServers":{"vermilion":{"type":"stdio","command":"$vermilion","args":["mcp"],"env":{"VERMILION_STANDBY":"1"},"timeout":86400000}}}
JSON

cd "$folder"
exec claude --strict-mcp-config --mcp-config "$folder/.mcp-vermilion.json" \
  --plugin-dir "$root/integrations/claude-code" \
  --permission-mode acceptEdits \
  --allowedTools "mcp__vermilion__request_review,mcp__vermilion__reply_and_wait,mcp__vermilion__get_review,Bash($vermilion wait:*),Skill(vermilion:vermilion-review)" \
  -- "${1:-写两份 Markdown 给我审：report.md 是一份 800 字左右的报告，比较自建和托管 PostgreSQL；checklist.md 是对应的迁移清单。}"
