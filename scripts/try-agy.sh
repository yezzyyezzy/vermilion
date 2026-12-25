#!/bin/bash
# 用真的 AGY 试一次。只对这一次有效：服务和技能放在新建的试用文件夹里，许可只给这次会话，
# 不改 ~/.gemini 里的设置。AGY 会照常保存会话记录，并记住你信任这个试用文件夹。
#   bash scripts/try-agy.sh
#   bash scripts/try-agy.sh "写一份……给我审"
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
command -v agy >/dev/null || { echo "找不到 agy 命令"; exit 1; }
zhupi="$root/build/Zhupi.app/Contents/Helpers/zhupi"
[ -x "$zhupi" ] || { echo "先运行 bash scripts/build-app.sh"; exit 1; }

folder="$root/build/试用/agy-$(date +%m%d-%H%M%S)"
mkdir -p "$folder/.agents"
git init -q "$folder"        # 自成一个仓库，AGY 不会把朱批的代码当成工作区
cp -R "$root/integrations/agy/skills" "$folder/.agents/skills"

# --settings 会不会整组替换 permissions，官方文档没说。所以先读出用户原有的规则，
# 加上朱批再传进去，免得这次会话丢了用户设的禁止规则。读不懂就不传，由用户在弹窗上点。
settings="$folder/.zhupi-settings.json"
python3 - "$root/integrations/agy" "$folder" "$zhupi" "$settings" <<'PY'
import json, os, sys
source, folder, zhupi, target = sys.argv[1:]
config = json.load(open(os.path.join(source, "mcp_config.json"), encoding="utf-8"))
config["mcpServers"]["zhupi"]["command"] = zhupi
with open(os.path.join(folder, ".agents", "mcp_config.json"), "w", encoding="utf-8") as out:
    json.dump(config, out, ensure_ascii=False, indent=2)

ours = json.load(open(os.path.join(source, "settings.json"), encoding="utf-8"))["permissions"]["allow"]
try:
    with open(os.path.expanduser("~/.gemini/antigravity-cli/settings.json"), encoding="utf-8-sig") as file:
        permissions = json.load(file).get("permissions") or {}
    permissions["allow"] = (permissions.get("allow") or []) + ours
except FileNotFoundError:
    permissions = {"allow": ours}
except (ValueError, AttributeError, TypeError, OSError):
    sys.exit(0)
with open(target, "w", encoding="utf-8") as out:
    json.dump({"permissions": permissions}, out, ensure_ascii=False, indent=2)
PY
arguments=(--mode accept-edits)
if [ -f "$settings" ]; then
  arguments+=(--settings "$settings")
else
  echo "读不懂 AGY 现有的设置，这次不预先许可。AGY 问能不能用 zhupi 时，选「允许」就行。"
fi

cd "$folder"
exec agy "${arguments[@]}" --prompt-interactive \
  "${1:-写两份 Markdown 给我审：report.md 是一份 800 字左右的报告，比较自建和托管 PostgreSQL；checklist.md 是对应的迁移清单。}"
