#!/bin/bash
# 用真的 AGY 试一次。只对这一次有效：服务和技能放在新建的试用文件夹里，许可只给这次会话，
# 脚本自己不写 ~/.gemini。AGY 会照常往里面写：会话记录、工具说明的缓存，
# 以及 settings.json 里「信任这个试用文件夹」的一条。
# AGY 起来后会先停一下，输入「开始」它才动手，原因见下面的 first。
#   bash scripts/try-agy.sh
#   bash scripts/try-agy.sh "写一份……给我审"
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
command -v agy >/dev/null || { echo "找不到 agy 命令"; exit 1; }
vermilion="$root/build/Vermilion.app/Contents/Helpers/vermilion"
[ -x "$vermilion" ] || { echo "先运行 bash scripts/build-app.sh"; exit 1; }

folder="$root/build/试用/agy-$(date +%m%d-%H%M%S)"
mkdir -p "$folder/.agents"
git init -q "$folder"        # 自成一个仓库，AGY 不会把 Vermilion 的代码当成工作区
cp -R "$root/integrations/agy/skills" "$folder/.agents/skills"
# 装过 Vermilion 的机器上，全局配置里已经有叫 vermilion 的服务，重名时 AGY 连的是那个。所以试用的另起名字。
sed -i.bak 's/^vermilion 是 MCP 服务/vermilion-dev 是 MCP 服务/' "$folder/.agents/skills/vermilion-review/SKILL.md"
rm "$folder/.agents/skills/vermilion-review/SKILL.md.bak"

# 启动 AGY 之前，先按它的办法问一遍 vermilion 有哪些工具。没答对就停在这里，不让用户白等一轮。
python3 - "$vermilion" <<'PY'
import json, subprocess, sys
meta = {"io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientInfo": {"name": "try-agy", "version": "1"},
        "io.modelcontextprotocol/clientCapabilities": {}}
asks = "".join(json.dumps({"jsonrpc": "2.0", "id": i, "method": m, "params": {"_meta": meta}}) + "\n"
               for i, m in ((1, "server/discover"), (2, "tools/list")))
out = err = ""
try:
    done = subprocess.run([sys.argv[1], "mcp"], input=asks.encode(), stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, timeout=10)
    out, err = done.stdout.decode("utf-8", "replace"), done.stderr.decode("utf-8", "replace")
    replies = {r.get("id"): r.get("result") or {} for r in map(json.loads, out.splitlines())}
    names = {tool["name"] for tool in replies.get(2, {}).get("tools", [])}
    problem = None if names >= {"request_review", "reply_and_wait", "get_review"} else "没有列出三个审阅工具"
except subprocess.TimeoutExpired:
    problem = "10 秒内没有应答完"
except (OSError, ValueError, AttributeError) as error:
    problem = repr(error)
if problem:
    sys.exit("自检没过：vermilion mcp %s。请把下面的内容发回来。\n命令：%s mcp\n输出：%s\n错误：%s"
             % (problem, sys.argv[1], out.strip() or "无", err.strip() or "无"))
print("自检通过：vermilion mcp 能正常应答。")
PY

# --settings 会不会整组替换 permissions，官方文档没说。所以先读出用户原有的规则，
# 加上 Vermilion 再传进去，免得这次会话丢了用户设的禁止规则。读不懂就不传，由用户在弹窗上点。
settings="$folder/.vermilion-settings.json"
python3 - "$root/integrations/agy" "$folder" "$vermilion" "$settings" <<'PY'
import json, os, sys
source, folder, vermilion, target = sys.argv[1:]
config = json.load(open(os.path.join(source, "mcp_config.json"), encoding="utf-8"))
server = config["mcpServers"].pop("vermilion")
server.update(command=vermilion, env={"VERMILION_STANDBY": "1"})
config["mcpServers"]["vermilion-dev"] = server
with open(os.path.join(folder, ".agents", "mcp_config.json"), "w", encoding="utf-8") as out:
    json.dump(config, out, ensure_ascii=False, indent=2)

ours = ["mcp(vermilion-dev/*)", "command(%s wait)" % vermilion]
try:
    with open(os.path.expanduser("~/.gemini/antigravity-cli/settings.json"), encoding="utf-8-sig") as file:
        permissions = json.load(file).get("permissions") or {}
except FileNotFoundError:
    permissions = {}
except (ValueError, AttributeError, TypeError, OSError):
    sys.exit(0)
permissions["allow"] = [rule for rule in permissions.get("allow") or [] if rule != "mcp(vermilion/*)"] + ours
permissions["deny"] = (permissions.get("deny") or []) + ["mcp(vermilion/*)"]     # 这次不用已安装的那个
with open(target, "w", encoding="utf-8") as out:
    json.dump({"permissions": permissions}, out, ensure_ascii=False, indent=2)
PY
arguments=(--mode accept-edits)
if [ -f "$settings" ]; then
  arguments+=(--settings "$settings")
else
  echo "读不懂 AGY 现有的设置，这次不预先许可。AGY 问能不能用 vermilion-dev 时，选「允许」就行。"
fi

# 按文件夹登记的 MCP 服务，AGY 要到第一轮开始后才去连，所以第一轮看不到工具，第二轮才有
# （antigravity-cli 的 issue 1989）。第一轮只用来等它连上，由用户说「开始」进入第二轮。
task="${1:-写两份 Markdown 给我审：report.md 是一份 800 字左右的报告，比较自建和托管 PostgreSQL；checklist.md 是对应的迁移清单。}"
first="先不要动手，也不要调用任何工具，只回复一句：准备好了，请输入「开始」。等我说「开始」，再做这件事：$task"

cd "$folder"
echo "AGY 说准备好了以后，输入「开始」并回车。"
status=0
agy "${arguments[@]}" --log-file "$folder/agy.log" --prompt-interactive "$first" || status=$?
echo "文档在 $folder"
echo "如果 AGY 没能送审，把这份日志发回来：$folder/agy.log"
exit "$status"
