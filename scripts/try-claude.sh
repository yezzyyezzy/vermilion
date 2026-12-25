#!/bin/bash
# 用真的 Claude Code 试一次。只对这一次有效：不改 ~/.claude，不登记服务，不装技能。
#   bash scripts/try-claude.sh
#   bash scripts/try-claude.sh "写一份……给我审"
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
command -v claude >/dev/null || { echo "找不到 claude 命令"; exit 1; }

folder="$root/build/试用/claude-$(date +%m%d-%H%M%S)"
mkdir -p "$folder"
zhupi="$root/build/Zhupi.app/Contents/Helpers/zhupi"
[ -x "$zhupi" ] || { echo "先运行 bash scripts/build-app.sh"; exit 1; }
cat > "$folder/.mcp-zhupi.json" <<JSON
{"mcpServers":{"zhupi":{"type":"stdio","command":"$zhupi","args":["mcp"],"timeout":86400000}}}
JSON

cd "$folder"
exec claude --strict-mcp-config --mcp-config "$folder/.mcp-zhupi.json" \
  --plugin-dir "$root/integrations/claude-code" \
  --permission-mode acceptEdits \
  --allowedTools "mcp__zhupi__request_review,mcp__zhupi__get_review,Skill(zhupi:zhupi-review)" \
  -- "${1:-写两份 Markdown 给我审：report.md 是一份 800 字左右的报告，比较自建和托管 PostgreSQL；checklist.md 是对应的迁移清单。}"
