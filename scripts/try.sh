#!/bin/bash
# 试一次完整的审阅。
#   bash scripts/try.sh              用两份示例文件，点完成后由脚本假装 AI 修改，再送审一次
#   bash scripts/try.sh 文件.md ...  审自己的文件，脚本不会改它们
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
vermilion="$root/build/Vermilion.app/Contents/Helpers/vermilion"

if [ $# -gt 0 ]; then exec "$vermilion" review "$@"; fi

folder="$root/build/试用/$(date +%m%d-%H%M%S)"
mkdir -p "$folder"
report="$folder/示例报告.md"
list="$folder/演练清单.md"
cp "$root/samples/示例报告.md" "$report"
cp "$root/samples/演练清单.md" "$list"

result="$("$vermilion" review "$report" "$list" --note "两份文件各批一处，然后点右上角的「完成」，选「要求修改」")"
echo "$result"
case "$result" in *"审阅结果：需要修改"*) ;; *) exit 0 ;; esac
session="$(echo "$result" | sed -n 's/^会话：//p' | head -1)"

# 改法是写死的，和你批了什么无关，只为看窗口怎么跟着变。
change() { sleep 3; perl -CSDA -Mutf8 -0pi -e "$2" "$1"; echo "已改：$(basename "$1")，$3"; }
echo
echo "现在脚本假装 AI 在改文件，看 Vermilion 的窗口。"
change "$report" 's/成本大约会下降/成本每月会下降约 390 美元，降幅 21%/' "写出具体数字"
change "$report" 's/(团队的要求有三条：)/故障集中在每月月初，那几天要出月报。\n\n$1/' "加了一段"
change "$list" 's/\| 待定 \|/| 值班工程师 |/g' "填上负责人"
change "$report" 's/\n> 费用不含一次性的迁移工时。\n//' "删了一句"
change "$list" 's/当天回退，第二天复盘。/两小时内回退，第二天上午复盘，结论写进报告。/' "写清时限"
sleep 3

echo
echo "改完了，再次送审，带上对每份文件第一条批注的回应。"
replies="$folder/回应.json"
cat > "$replies" <<'JSON'
[{"annotation_id": "a1", "status": "done", "message": "写了具体数字：每月约 390 美元，降幅 21%。"},
 {"annotation_id": "b1", "status": "question", "message": "负责人先写了值班工程师，要不要写到具体的人？"}]
JSON
"$vermilion" review "$report" "$list" --previous "$session" --replies "$replies" --note "改好了，请看绿线标出的地方"
