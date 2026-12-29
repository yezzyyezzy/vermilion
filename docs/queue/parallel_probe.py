#!/usr/bin/env python3
"""批注排队实验：前一条很慢时，后面几条能不能不等它。

  python3 parallel_probe.py claude mcp-serial      现在的做法：处理完一条，再调用 reply_and_wait 取下一条
  python3 parallel_probe.py claude command-fork    主会话只管收和派，每条交给一个后台分身去改、去回应
  python3 parallel_probe.py agy command-serial|command-fork
  python3 parallel_probe.py claude|agy command-fork-burst   五条同时来，其中两对各改同一行，看几个分身会不会互相覆盖

第一条要运行 lookup.py 才知道答案，要 75 秒；它被取走以后，每隔 8 秒再来一条，一共四条，
最后一条和第一条改的是同一行。由脚本扮演用户，不需要人操作。沿用 ../standby 的假服务和伪终端，
不碰正式的 Vermilion，不改 ~/.claude 或 ~/.gemini 里的设置。每次是一个真的会话，会用掉一点额度，约 4 分钟。
记录写在 ~/Projects/zhupi/queue-probe/runs/ 里。
"""
import glob
import json
import os
import re
import shlex
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "standby"))
import standby_probe as sp                                      # noqa: E402

m0 = sp.m0
sp.BASE = os.path.join(m0.HOME, "Projects", "zhupi", "queue-probe")
sp.ME = os.path.abspath(__file__)
sp.NOTES = {
    "a1": ("成本大约会下降", "写出具体数字。运行 python3 lookup.py 查（要一分多钟），把这半句改成「成本下降 X%」，X 用查到的数。"),
    "a2": ("过去一年出过四次", "改成「过去一年出过五次」。"),
    "a3": ("旧系统保留 90 天只读", "为什么是 90 天？先别改，跟我说说 30 天够不够。"),
    "a4": ("具体取决于用量", "改成「具体取决于每月用量」。"),
}
WANTED = ["成本下降 23.7%", "过去一年出过五次", "旧系统保留 90 天只读", "具体取决于每月用量"]
BURST = {
    "b1": ("成本大约会下降", "改成「成本会明显下降」。"),
    "b2": ("具体取决于用量", "改成「具体取决于每月用量」。"),
    "b3": ("过去一年出过四次", "改成「过去一年出过五次」。"),
    "b4": ("超过 30 分钟的故障", "改成「超过 30 分钟的严重故障」。"),
    "b5": ("旧系统保留 90 天只读", "改成「旧系统保留 60 天只读」。"),
}
BURST_WANTED = ["成本会明显下降，具体取决于每月用量", "过去一年出过五次超过 30 分钟的严重故障", "旧系统保留 60 天只读"]
LOOKUP = 'import time\ntime.sleep(75)\nprint("成本下降 23.7%")\n'
sp.WAIT_SCRIPT = sp.WAIT_SCRIPT.replace(
    "        print(", '        with open(os.path.join(HERE, "times.jsonl"), "a") as handle:\n'
    '            handle.write(json.dumps({"t": time.time(), "upto": len(lines)}) + "\\n")\n        print(', 1)
sp.TOOLS = sp.TOOLS + [{
    "name": "reply", "description": "把回应显示在用户的批注下面，立即返回，不等下一条。后台分身改完自己那条以后用它。",
    "inputSchema": sp.REPLY}]

SPAWN = {
    "claude": "用 Agent 工具（subagent_type 设为 fork）",
    "agy": "用 invoke_subagent 工具（类型 self，工作区用 inherit，要允许它用 MCP 工具、写文件和运行命令）",
}
FORK_RULE = (
    "你只管收批注和派活，不要自己处理。每条批注%s各开一个后台分身，几条就开几个，不等它们做完。"
    "交代分身：会话 ID、文件路径、批注编号、原文和批注全文；只处理这一条，只用编辑工具改相关的几个字，不整份重写；"
    "提示文件已变就重新读取再改；只是提问的不改文件；做完由分身自己调用 MCP 工具 reply 回应这一条，然后结束。"
    "派完马上重新运行等待命令，等下一批。分身做完的通知不用再处理。"
)
PROMPT = (
    "当前文件夹里的 report.md 已经写好。请调用 MCP 服务 {server} 的工具 request_review 请我审阅"
    "（{server} 不是命令行程序，不要改用别的审阅服务或技能），path 传绝对路径 {path}。"
    "它会返回我的批注，或者一条在后台等批注的命令，照它说的做，一直循环到出现「审阅结束」。"
    "等的时候说一句「已送审」就行，不要轮询，不要猜结果，不要重复请求。"
)


class QueueServer(sp.StandbyServer):
    def dispatch(self, rid, method, params):
        if method == "tools/call" and params.get("name") == "reply":
            args = params.get("arguments") or {}
            self.log("call", name="reply", id=rid, ids=[r.get("annotation_id") for r in args.get("replies") or []], args=args)
            return m0.text("回应已经显示给用户。这条做完了，不用再调用别的。")
        result = super().dispatch(rid, method, params)
        if self.mode.startswith("command-fork") and params.get("name") == "request_review":
            result["content"][0]["text"] += "\n\n" + FORK_RULE % SPAWN[self.cli]
        return result


class QueueRun(sp.StandbyRun):
    def __init__(self, cli, mode):
        sp.PROMPT = PROMPT
        self.burst = mode.endswith("-burst")
        self.wanted = BURST_WANTED if self.burst else WANTED
        if self.burst:
            sp.NOTES = BURST
        super().__init__(cli, mode)
        with open(os.path.join(self.folder, "lookup.py"), "w") as handle:
            handle.write(LOOKUP)
        if cli == "claude":
            index = self.argv.index("--allowedTools") + 1
            self.argv[index] += ",Agent"
        self.steps = self.play()

    def put(self, name, body=None):
        if body is None:
            quote, words = sp.NOTES[name]
            how = "处理完调用 reply_and_wait 回应。" if self.mode.endswith("serial") else FORK_RULE % SPAWN[self.cli]
            wait = "" if self.mode == "mcp-serial" or self.mode.endswith("serial") else (
                "\n等待命令（后台运行）：python3 " + shlex.quote(os.path.join(self.folder, "wait_note.py")))
            body = ("新批注，审阅还没结束。%s%s\n会话：s-1\n文件：%s\n[%s]\n原文：%s\n批注：%s"
                    % (how, wait, os.path.join(self.folder, "report.md"), name, quote, words))
        super().put(name, body)

    def play(self):
        yield from self.until("请求审阅", self.calls, 300)
        yield from self.pause(8)
        if self.burst:
            for name in BURST:
                self.put(name)
            for name in BURST:
                yield from self.answered(name)
            yield from self.pause(5)
            self.put("end", "审阅结束：通过。不用再改，也不用再等。")
            yield from self.pause(15)
            return
        self.put("a1")
        yield from self.until("取走 a1", lambda: sp.taken(self.folder) >= 1, 120)
        for name in ("a2", "a3", "a4"):
            yield from self.pause(8)
            self.put(name)
        for name in ("a1", "a2", "a3", "a4"):
            yield from self.answered(name)
        yield from self.pause(5)
        self.put("end", "审阅结束：通过。不用再改，也不用再等。")
        yield from self.pause(15)

    def judge(self, started, reason):
        out = super().judge(started, reason)
        events = m0.read_events(self.events_path)
        takes = [(e["t"], e["upto"]) for e in m0.read_events(os.path.join(self.folder, "times.jsonl"))]
        count = 0
        for e in events:
            if e["event"] == "deliver":
                count += e["body"].count("新批注")
                takes.append((e["t"], count))
        table = {}
        for number, name in enumerate(sp.NOTES, 1):
            if name not in self.told:
                continue
            put = self.told[name]
            took = min((t for t, upto in takes if upto >= number), default=None)
            said = min((e["t"] for e in self.calls(name)), default=None)
            table[name] = {"取走前等": took and round(took - put, 1), "写完到回应": said and round(said - put, 1),
                           "几次回应": len(self.calls(name))}
        out["每条"] = table
        out["改对了"] = {words: words in out["report"] for words in self.wanted}
        out["用量"] = usage(self.folder) if self.cli == "claude" else None
        return out


def usage(folder):
    """主会话和分身分开算。同一条回复会分几行写，按 ID 只算一次。"""
    root = os.path.join(m0.HOME, ".claude", "projects", re.sub(r"[^A-Za-z0-9]", "-", os.path.realpath(folder)))
    total, seen = {}, set()
    # 分身的记录里带着父会话的一条旧消息，先数主会话，数过的不再数。
    for path in sorted(glob.glob(os.path.join(root, "**", "*.jsonl"), recursive=True), key=lambda p: "subagents" in p):
        kind, messages = "分身" if "subagents" in path else "主会话", {}
        for line in open(path, encoding="utf-8"):
            message = json.loads(line).get("message") or {}
            if isinstance(message, dict) and message.get("usage") and message.get("id") not in seen:
                messages[message.get("id")] = (message.get("model"), message["usage"])
        seen |= set(messages)
        row = total.setdefault(kind, {"个数": 0, "请求": 0, "模型": []})
        row["个数"] += 1
        row["请求"] += len(messages)
        row["模型"] = sorted(set(row["模型"]) | {str(m) for m, _ in messages.values()})
        for key in ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"):
            row[key] = row.get(key, 0) + sum(u.get(key) or 0 for _, u in messages.values())
    return total


if __name__ == "__main__":
    for stream in (sys.stdin, sys.stdout):
        stream.reconfigure(encoding="utf-8")
    if sys.argv[1] == "serve":
        QueueServer(*sys.argv[2:6]).serve()
    else:
        run = QueueRun(sys.argv[1], sys.argv[2])
        run.execute(False)
        print(json.dumps(run.summary, ensure_ascii=False, indent=1).replace(m0.HOME, "~"))
