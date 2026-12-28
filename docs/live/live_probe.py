#!/usr/bin/env python3
"""实时批注可行性实验：来一条批注就返回一条，处理完再接着等，能不能一直循环下去。

  python3 live_probe.py claude live     来一条处理一条
  python3 live_probe.py claude batch    同样的批注一次给全，用来比用量
  python3 live_probe.py agy live

由脚本扮演用户，不需要人操作。沿用 ../m0/zhupi_m0.py 的假服务和伪终端。
不安装软件，不改 ~/.claude 或 ~/.gemini 里的设置。每次是一个真的会话，会用掉一点额度。
记录写在 ~/Projects/zhupi/live/ 里。
"""
import glob
import json
import os
import re
import sys
import threading
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "m0"))
import zhupi_m0 as m0                                           # noqa: E402

BASE = os.path.join(m0.HOME, "Projects", "zhupi", "live")
QUIET = int(os.environ.get("QUIET", 200))    # 中间安静多久。超过 Claude Code 转后台的 2 分钟和 AGY 默认的 180 秒

REPORT = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "samples", "示例报告.md"),
              encoding="utf-8").read()
USER_LINE = "过去一年出过四次超过 30 分钟的故障"
USER_EDIT = "过去一年出过五次超过 30 分钟的故障"

# (批注编号, 上一条处理完之后隔几秒写下, 原文, 批注)。隔 0 秒表示趁对方还在处理上一条时写。
SCRIPT = [
    ("a1", 5, "成本大约会下降", "给出具体数字：用表里的数据，算出分两期迁移比原地升级每月省多少。"),
    ("a2", 5, "团队的要求有三条", "改成「团队提了三条硬要求」。"),
    ("a3", 0, "演练通过后再定第二期的日期", "说得更明确：演练通过后一周内定下日期。"),
    ("a4", 5, "旧系统保留 90 天只读", "为什么是 90 天？先别改，跟我说说 30 天够不够。"),
    ("a4", 5, "旧系统保留 90 天只读", "（接着上一条讨论）好，那就改成 60 天。"),
    ("a5", 5, "费用不含一次性的迁移工时", "补一句：迁移工时另行估算。"),   # 送出的同时，用户自己改了别处
    ("a6", QUIET, "回退困难", "改成「出问题时退不回去」。"),
    ("a7", 5, "全文", "「成本」和「费用」混着用，全文统一成「费用」。"),
]

STATUS = {"type": "string", "enum": ["done", "partial", "declined", "question"]}
REPLIES = {"type": "array", "description": "对刚收到的每条批注各回一句", "items": {
    "type": "object", "required": ["annotation_id", "status", "message"],
    "properties": {"annotation_id": m0.STR, "status": STATUS, "message": m0.STR}}}
TOOLS = [
    {"name": "request_review",
     "description": "请用户审阅一份 Markdown。用户写下批注就会返回，处理完用 reply_and_wait 回应并接着等。",
     "inputSchema": {"type": "object", "required": ["path"], "properties": {"path": m0.STR, "note": m0.STR}}},
    {"name": "reply_and_wait",
     "description": "把回应显示在用户的批注下面，然后接着等下一条。可能几秒就返回，也可能要几十分钟。"
                    "返回「审阅结束」之前，每次处理完都要再调用它。",
     "inputSchema": {"type": "object", "required": ["session_id", "replies"],
                     "properties": {"session_id": m0.STR, "replies": REPLIES}}},
]
PROMPT = (
    "当前文件夹里的 report.md 已经写好。请调用 MCP 服务 zhupi 的工具 request_review 请我审阅"
    "（zhupi 不是命令行程序，全程不需要运行任何命令），path 传绝对路径 {path}。"
    "我每写一条批注它就返回。你按批注用 Edit 改文件里对应的地方，只是提问或讨论的先不改，"
    "然后调用 reply_and_wait，对每条批注回一句话，它会接着等我的下一条。"
    "一直这样循环，直到它返回「审阅结束」。等待期间不要改文件，不要猜结果。"
    "改文件时提示文件已变，说明我自己改过，重新读取再改。"
)


class LiveServer(m0.Server):
    def __init__(self, mode, path, log_path):
        super().__init__(0, log_path, "")
        self.mode, self.path = mode, path
        self.step = 0                 # 下一条要写的批注
        self.queue, self.out = [], set()
        self.ready = threading.Condition()
        self.finished = False

    def dispatch(self, rid, method, params):
        if method == "tools/list":
            return {"tools": TOOLS}
        if method != "tools/call":
            return super().dispatch(rid, method, params)
        args = params.get("arguments") or {}
        self.log("call", name=params.get("name"), args=args, id=rid)
        if params.get("name") == "reply_and_wait":
            self.out -= {r.get("annotation_id") for r in args.get("replies") or []}
        return self.wait_next(rid)

    def write_notes(self):
        """用户写下一条批注。后面标着 0 秒的，1.5 秒后趁对方在忙时写。"""
        batch = self.mode == "batch"
        if self.step >= len(SCRIPT):
            self.finished = True
            return
        if batch:
            notes = [n for n in SCRIPT if "接着上一条" not in n[3]]
            self.step = len(SCRIPT)
        else:
            notes = [SCRIPT[self.step]]
            self.step += 1
        for note in notes:
            self.add(note)
        if not batch and self.step < len(SCRIPT) and SCRIPT[self.step][1] == 0:
            late = SCRIPT[self.step]
            self.step += 1
            threading.Timer(1.5, self.add, [late]).start()

    def add(self, note):
        self.log("note", id=note[0], body=note[3])
        with self.ready:
            self.queue.append(note + (time.time(),))
            self.ready.notify()

    def wait_next(self, rid):
        started, cancel = time.time(), self.cancels[rid]
        delay = SCRIPT[self.step][1] if self.step < len(SCRIPT) and self.mode == "live" else 5
        due = started + delay
        with self.ready:
            while not self.queue and not self.finished:
                if cancel.is_set():
                    self.log("cancelled", id=rid, waited=round(time.time() - started, 1))
                    return None
                if time.time() >= due:
                    due = float("inf")
                    self.ready.release()
                    try:
                        self.write_notes()
                    finally:
                        self.ready.acquire()
                    continue
                self.ready.wait(0.2)
            notes, self.queue = self.queue, []
        if not notes:
            self.log("done")
            return m0.text("审阅结束：通过。不用再改，也不用再调用。")
        source = open(self.path, encoding="utf-8").read()
        if any(n[0] == "a5" for n in notes):         # 用户同时自己改了别的段落
            source = source.replace(USER_LINE, USER_EDIT)
            open(self.path, "w", encoding="utf-8").write(source)
            self.log("user_edit")
        body = ["新批注 %d 条，审阅还没结束。处理完调用 reply_and_wait。" % len(notes), "会话：live-1", "文件：" + self.path, ""]
        for ident, _, quote, words, _ in notes:
            line = next((i for i, l in enumerate(source.split("\n"), 1) if quote in l.replace("*", "")), None)
            body += ["[%s] %s" % (ident, "第 %d 行" % line if line else "整篇"), "原文：" + quote, "批注：" + words, ""]
        self.log("deliver", ids=[n[0] for n in notes], waited=round(time.time() - started, 1),
                 queued=[round(time.time() - n[4], 1) for n in notes])
        return m0.text("\n".join(body))


class LiveRun(m0.Run):
    def __init__(self, cli, mode):
        m0.BASE, m0.PROMPT = BASE, PROMPT
        super().__init__(cli, 0)
        self.mode = mode
        path = os.path.join(self.folder, "report.md")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(REPORT)
        if cli == "agy":                          # command() 建过一次，不能再建
            os.rename(os.path.join(self.folder, ".agents"), os.path.join(self.folder, "agents-old"))
        self.argv = m0.command(cli, self.folder, {"command": sys.executable, "args": [
            os.path.abspath(__file__), "serve", mode, path, self.events_path]})
        self.argv = [a.replace("mcp__zhupi__get_review", "mcp__zhupi__reply_and_wait") for a in self.argv]
        config = os.path.join(self.folder, ".agents", "mcp_config.json")
        if cli == "agy":
            data = json.load(open(config))
            data["mcpServers"]["zhupi"]["tools"] = {t["name"]: {"eager": True} for t in TOOLS}
            m0.write_json(config, data)

    def stop_reason(self, started, recent):
        if m0.STOPPING.is_set():
            return "被中断"
        if self.cli == "agy" and self.blocked(recent or b""):
            return "停在许可弹窗上"
        events, now = m0.read_events(self.events_path), time.time()
        done = m0.find(events, "done")
        if done and now - done["t"] > 12:
            return "走完全程"
        if not m0.find(events, "call"):
            return "一直没有请求审阅" if now - started > 90 else None
        last = [e for e in events if e["event"] in ("call", "deliver", "note")][-1]
        if last["event"] != "call" and now - last["t"] > 240:
            return "批注送出 4 分钟没有回应"
        return None

    def judge(self, started, reason):
        events = m0.read_events(self.events_path)
        turns, open_turn = [], None
        for e in events:
            if e["event"] == "deliver":
                open_turn = e
            elif e["event"] == "call" and open_turn:
                turns.append({"ids": open_turn["ids"], "等了": open_turn["waited"],
                              "排队": open_turn["queued"], "处理": round(e["t"] - open_turn["t"], 1),
                              "回应": [(r.get("annotation_id"), r.get("status"), r.get("message"))
                                     for r in e["args"].get("replies") or []]})
                open_turn = None
        return {"cli": self.cli, "mode": self.mode, "ended": reason, "turns": turns,
                "cancelled": sum(e["event"] == "cancelled" for e in events),
                "user_edit_kept": USER_EDIT in open(os.path.join(self.folder, "report.md"), encoding="utf-8").read(),
                "usage": usage(self.folder) if self.cli == "claude" else None,
                "last_screen": None if reason == "走完全程" else self.last_screen(), "folder": self.folder}


def usage(folder):
    """从这次会话自己的记录里数用量。同一条回复会分几行写，按 ID 只算一次。"""
    name = re.sub(r"[^A-Za-z0-9]", "-", os.path.realpath(folder))
    messages, tools, errors = {}, {}, []
    for path in glob.glob(os.path.join(m0.HOME, ".claude", "projects", name, "*.jsonl")):
        for line in open(path, encoding="utf-8"):
            row = json.loads(line)
            message = row.get("message") or {}
            if row.get("type") == "assistant" and message.get("usage"):
                messages[message["id"]] = (message["model"], message["usage"])
            for block in message.get("content") or [] if isinstance(message.get("content"), list) else []:
                if block.get("type") == "tool_use":
                    tools[block["name"]] = tools.get(block["name"], 0) + 1
                if block.get("type") == "tool_result" and block.get("is_error"):
                    errors.append(str(block.get("content"))[:160])
    total = {"requests": len(messages), "models": sorted({m for m, _ in messages.values()}), "tools": tools, "errors": errors}
    for key in ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"):
        total[key] = sum(u.get(key) or 0 for _, u in messages.values())
    return total


if __name__ == "__main__":
    if sys.argv[1] == "serve":
        for stream in (sys.stdin, sys.stdout):
            stream.reconfigure(encoding="utf-8")
        LiveServer(*sys.argv[2:5]).serve()
    else:
        run = LiveRun(sys.argv[1], sys.argv[2])
        run.execute(False)
        print(json.dumps(run.summary, ensure_ascii=False, indent=1).replace(m0.HOME, "~"))
