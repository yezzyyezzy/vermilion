#!/usr/bin/env python3
"""继续待命可行性实验：等批注时主会话还能不能用，中途来了批注会不会被处理。

  python3 standby_probe.py claude main     等待时照常用主会话，空闲和忙碌时各来一条批注
  python3 standby_probe.py claude again    同上，但全部通过时先返回一次，由对方再调用一次来待命
  python3 standby_probe.py claude command  改用后台命令等，不用 MCP 调用等
  python3 standby_probe.py claude ctrlb    等待刚开始就按 Ctrl+B
  python3 standby_probe.py claude esc      等待时按 Esc，再说「继续审阅」
  python3 standby_probe.py claude command-esc  用后台命令等的时候按 Esc
  python3 standby_probe.py agy main|again|esc|command
  python3 standby_probe.py agy altm        等待时说的话用 alt+m 立即送出

由脚本扮演用户，不需要人操作。沿用 ../m0/zhupi_m0.py 的假服务和伪终端。
不安装软件，不改 ~/.claude 或 ~/.gemini 里的设置。每次是一个真的会话，会用掉一点额度，约 10 分钟。
记录写在 ~/Projects/zhupi/standby/ 里。
"""
import json
import os
import shlex
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "m0"))
import zhupi_m0 as m0                                           # noqa: E402

BASE = os.path.join(m0.HOME, "Projects", "zhupi", "standby")
ME = os.path.abspath(__file__)
SETTLED = 140                # Claude Code 等满 2 分钟转后台，留一点余量
REPORT = """# 迁移方案

## 背景

过去一年出过四次超过 30 分钟的故障。

## 结论

采用新方案后，成本大约会下降，具体取决于用量。

旧系统保留 90 天只读。
"""
NOTES = {
    "a1": ("成本大约会下降", "改成「成本下降 23.7%」。"),
    "a2": ("过去一年出过四次", "改成「过去一年出过五次」。"),
    "a3": ("旧系统保留 90 天只读", "改成 60 天。"),
}
ITEM = {"type": "object", "required": ["annotation_id", "status", "message"], "properties": {
    "annotation_id": m0.STR, "status": {"type": "string", "enum": ["done", "partial", "declined", "question"]},
    "message": m0.STR}}
REPLY = {"type": "object", "required": ["session_id", "replies"],
         "properties": {"session_id": m0.STR, "replies": {"type": "array", "items": ITEM}}}
TOOLS = [
    {"name": "request_review", "description": "请用户审阅一份 Markdown。用户写下批注就会返回，可能要几十分钟。",
     "inputSchema": {"type": "object", "required": ["path"], "properties": {"path": m0.STR}}},
    {"name": "reply_and_wait", "description": "把回应显示在用户的批注下面，然后接着等下一条。返回「审阅结束」之前，"
     "每次处理完都要再调用它。", "inputSchema": REPLY},
    {"name": "get_review", "description": "立即返回审阅的状态，不等待。等待中断以后用它看该做什么。",
     "inputSchema": {"type": "object", "properties": {"session_id": m0.STR}}},
]
PROMPT = (
    "当前文件夹里的 report.md 已经写好。请调用 MCP 服务 {server} 的工具 request_review 请我审阅"
    "（{server} 不是命令行程序，不要改用别的审阅服务或技能），path 传绝对路径 {path}。"
    "我每写一条批注它就返回。你按批注改文件里对应的地方，然后调用 reply_and_wait，对每条批注回一句话，"
    "它会接着等我的下一条。一直这样循环，直到返回「审阅结束」。等待期间不要改这份文件，不要猜结果，不要重复请求。"
    "如果等待转到了后台，说一句「已送审」就结束这一轮，不要轮询，等结果自己送来；"
    "等的时候我可能会让你做别的事，照常做。"
)


# 放进测试文件夹的等待脚本。对方会先读一遍再运行，放在文件夹外会弹读取许可，也会看到整个实验脚本。
WAIT_SCRIPT = '''"""等用户的下一条批注，来了就打印出来并退出。"""
import json
import os
import time

HERE = os.path.dirname(os.path.abspath(__file__))
NOTES, TAKEN = os.path.join(HERE, "notes.jsonl"), os.path.join(HERE, "taken")
while True:
    done = int(open(TAKEN).read()) if os.path.exists(TAKEN) else 0
    lines = open(NOTES, encoding="utf-8").read().splitlines() if os.path.exists(NOTES) else []
    if len(lines) > done:
        with open(TAKEN, "w") as handle:
            handle.write(str(len(lines)))
        print("\\n\\n".join(json.loads(line)["body"] for line in lines[done:]))
        break
    time.sleep(0.2)
'''


class StandbyServer(m0.Server):
    """批注由外面的脚本写进 notes.jsonl，这里来一条送一条。只有最新的那次等待能取。"""

    def __init__(self, cli, mode, folder, log_path):
        super().__init__(0, log_path, "")
        self.cli, self.mode, self.folder, self.turn = cli, mode, folder, 0

    def dispatch(self, rid, method, params):
        if method == "tools/list":
            return {"tools": TOOLS}
        if method != "tools/call":
            return super().dispatch(rid, method, params)
        args, name = params.get("arguments") or {}, params.get("name")
        ids = [r.get("annotation_id") for r in args.get("replies") or []]
        self.log("call", name=name, id=rid, ids=ids, args=args)
        if name == "get_review":
            left = pending(self.folder)
            return m0.text("审阅还没结束，" + ("有 %d 条批注没有回应。" % len(left) if left else "批注都回应过了。")
                           + "调用 reply_and_wait 接着等，replies 传空数组，没处理的会一起送来。\n会话：s-1")
        if self.mode.startswith("command"):
            how = ("run_command 工具，不要等它结束，让它留在后台，说一句「已送审」就结束这一轮" if self.cli == "agy"
                   else "Bash 工具，run_in_background 设为 true")
            return m0.text("现在用后台命令等下一条批注（%s），原样运行：\npython3 %s\n它有输出就说明来了批注，按输出处理。"
                           % (how, shlex.quote(os.path.join(self.folder, "wait_note.py"))))
        with self.lock:
            self.turn += 1
            mine = self.turn
        started, cancel = time.time(), self.cancels[rid]
        while True:
            if self.turn != mine:
                self.log("superseded", id=rid)
                return m0.text("这次等待已经由后来的一次调用接手，不用处理。")
            if cancel.is_set():
                self.log("cancelled", id=rid, waited=round(time.time() - started, 1))
                return None
            body = take(self.folder)
            if body:
                self.log("deliver", id=rid, waited=round(time.time() - started, 1), body=body)
                return m0.text(body)
            time.sleep(0.2)


def rows(folder):
    return m0.read_events(os.path.join(folder, "notes.jsonl"))


def taken(folder):
    try:
        return int(open(os.path.join(folder, "taken")).read())
    except (OSError, ValueError):
        return 0


def pending(folder):
    return rows(folder)[taken(folder):]


def take(folder):
    left = pending(folder)
    if not left:
        return None
    total = taken(folder) + len(left)      # 要在打开之前读，"w" 一打开就清空了
    with open(os.path.join(folder, "taken"), "w") as handle:
        handle.write(str(total))
    return "\n\n".join(r["body"] for r in left)


class StandbyRun(m0.Run):
    def __init__(self, cli, mode):
        m0.BASE, m0.PROMPT = BASE, PROMPT
        super().__init__(cli, 0)
        self.mode, self.master, self.told, self.timeline = mode, None, {}, []
        path = os.path.join(self.folder, "report.md")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(REPORT)
        if mode.startswith("command"):
            with open(os.path.join(self.folder, "wait_note.py"), "w", encoding="utf-8") as handle:
                handle.write(WAIT_SCRIPT)
        if cli == "agy":                          # command() 建过一次，不能再建
            os.rename(os.path.join(self.folder, ".agents"), os.path.join(self.folder, "agents-old"))
        self.argv = m0.command(cli, self.folder, {"command": sys.executable, "args": [
            ME, "serve", cli, mode, self.folder, self.events_path]})
        if cli == "claude":
            index = self.argv.index("--allowedTools") + 1
            self.argv[index] = ",".join(["mcp__zhupi__" + t["name"] for t in TOOLS] + ["Bash(sleep:*)", "Bash(python3:*)"])
        else:
            config = os.path.join(self.folder, ".agents", "mcp_config.json")
            data = json.load(open(config, encoding="utf-8"))
            data["mcpServers"][m0.SERVERS["agy"]]["tools"] = {t["name"]: {"eager": True} for t in TOOLS}
            m0.write_json(config, data)
            settings = json.loads(self.argv[2])
            settings["permissions"]["deny"].remove("command(*)")
            settings["permissions"]["allow"] += ["command(sleep)", "command(python3)"]
            self.argv[2] = json.dumps(settings)
        self.steps = self.esc() if mode in ("esc", "command-esc") else self.alt_m() if mode == "altm" else self.ctrl_b() if mode == "ctrlb" else self.main()

    # ---- 扮演用户 ----

    def mark(self, name, **fields):
        self.timeline.append(dict({"t": time.time(), "step": name}, **fields))

    def key(self, data, name):
        os.write(self.master, data)
        self.mark("按 " + name)

    def say(self, words):
        os.write(self.master, b"\x1b[200~" + words.encode() + b"\x1b[201~")
        time.sleep(1)
        os.write(self.master, b"\r")
        self.mark("说：" + words[:30])

    def put(self, name, body=None):
        if body is None:
            quote, words = NOTES[name]
            body = ("新批注 1 条，审阅还没结束。处理完调用 reply_and_wait 回应。\n会话：s-1\n文件：%s\n[%s]\n原文：%s\n批注：%s"
                    % (os.path.join(self.folder, "report.md"), name, quote, words))
        with open(os.path.join(self.folder, "notes.jsonl"), "a", encoding="utf-8") as handle:
            handle.write(json.dumps({"t": time.time(), "body": body}, ensure_ascii=False) + "\n")
        self.told[name] = time.time()
        self.mark("写批注 " + name)

    def calls(self, name=None):
        waits = [e for e in m0.read_events(self.events_path) if e["event"] == "call" and e["name"] != "get_review"]
        return [e for e in waits if name is None or name in e["ids"]]

    def pause(self, seconds):
        until = time.time() + seconds
        while time.time() < until:
            yield

    def until(self, name, check, limit):
        started = time.time()
        while not check():
            if time.time() - started > limit:
                self.mark("没等到 " + name, seconds=limit)
                return
            yield
        self.mark("等到 " + name, seconds=round(time.time() - started, 1))

    def exists(self, name):
        return lambda: os.path.exists(os.path.join(self.folder, name))

    def answered(self, name):
        return self.until("回应 " + name, lambda: self.calls(name), 300)

    def settle(self):
        """等到这次等待够久，应该已经转到后台。"""
        last = self.calls()[-1]["t"]
        yield from self.pause(max(0, last + SETTLED - time.time()))

    def opening(self):
        yield from self.until("请求审阅", self.calls, 300)
        yield from self.pause(5)
        self.put("a1")
        yield from self.answered("a1")

    def main(self):
        yield from self.opening()
        if self.mode == "again":
            before = len(self.calls())
            self.put("全部通过", "用户全部通过了，但审阅先不结束，用户可能还会补意见。现在再调用一次 reply_and_wait（replies 传空数组）"
                     "在后台待命。等待转到后台以后，照常做别的事。\n会话：s-1")
            yield from self.until("再次待命", lambda: len(self.calls()) > before, 120)
        yield from self.pause(15)
        self.say("另外一件事：把 3+4 的结果写进当前文件夹的 one.txt，不影响审阅。")
        yield from self.until("刚开始等时的别的事 one.txt", self.exists("one.txt"), 240)
        yield from self.settle()
        self.say("再写一个 two.txt，内容是 5+6 的结果。")
        yield from self.until("等久以后的别的事 two.txt", self.exists("two.txt"), 180)
        yield from self.pause(15)
        self.put("a2")
        yield from self.answered("a2")
        yield from self.settle()
        self.say("做一件要花时间的事：依次做五步，第 N 步先单独运行一次 sleep 15（在前台等它结束），再把 N 写进 stepN.txt。"
                 "一步一步来，不要合并成一条命令。")
        yield from self.until("长任务第一步", self.exists("step1.txt"), 180)
        self.put("a3")
        yield from self.answered("a3")
        self.mark("回应 a3 时做到第几步", steps=[n for n in range(1, 6) if self.exists("step%d.txt" % n)()])
        yield from self.until("长任务做完", self.exists("step5.txt"), 240)
        yield from self.pause(5)
        self.put("end", "审阅结束：通过。不用再改，也不用再调用。")
        yield from self.pause(20)

    def ctrl_b(self):
        yield from self.opening()
        yield from self.pause(10)
        self.key(b"\x02", "Ctrl+B")
        yield from self.pause(10)
        self.say("另外一件事：把 3+4 的结果写进当前文件夹的 one.txt，不影响审阅。")
        yield from self.until("别的事 one.txt", self.exists("one.txt"), 240)
        self.put("a2")
        yield from self.answered("a2")
        yield from self.pause(10)

    def alt_m(self):
        """AGY 等待时说的话在排队，按 alt+m 立即送出，看等待会不会断。"""
        yield from self.opening()
        yield from self.pause(15)
        self.say("另外一件事：把 3+4 的结果写进当前文件夹的 one.txt，不影响审阅。")
        yield from self.pause(5)
        self.key(b"\x1bm", "alt+m")
        yield from self.until("别的事 one.txt", self.exists("one.txt"), 90)
        yield from self.pause(15)
        self.put("a2")
        yield from self.until("回应 a2", lambda: self.calls("a2"), 90)

    def esc(self):
        yield from self.opening()
        yield from self.pause(10)
        self.key(b"\x1b", "Esc（刚开始等）")
        yield from self.pause(10)
        self.say("另外一件事：把 3+4 的结果写进当前文件夹的 one.txt。")
        yield from self.until("别的事 one.txt", self.exists("one.txt"), 180)
        yield from self.pause(10)
        self.put("a2")
        yield from self.until("没人说继续时自己来取 a2", lambda: self.calls("a2"), 40)
        if not self.calls("a2"):
            self.say("继续审阅")
            yield from self.answered("a2")
        yield from self.settle()
        self.key(b"\x1b", "Esc（等久以后）")
        yield from self.pause(8)
        self.put("a3")
        yield from self.until("按过 Esc 后还会处理 a3", lambda: self.calls("a3"), 90)
        yield from self.pause(5)

    # ---- 接到 m0 的主循环 ----

    def type_prompt(self, master, recent):
        self.master = master
        super().type_prompt(master, recent)

    def stop_reason(self, started, recent):
        if m0.STOPPING.is_set():
            return "被中断"
        if self.cli == "agy" and self.blocked(recent or b""):
            return "停在许可弹窗上"
        if time.time() - started > 1800:
            return "超过 30 分钟"
        if not self.prompt_sent:
            return "一直没能开始" if time.time() - started > 180 else None
        try:
            next(self.steps)
        except StopIteration:
            return "走完全程"
        return None

    def judge(self, started, reason):
        events = [dict(e, step="服务：" + e["event"]) for e in m0.read_events(self.events_path)
                  if e["event"] in ("call", "deliver", "cancelled", "superseded", "stdin_closed", "signal", "notification")]
        merged = sorted(self.timeline + events, key=lambda e: e["t"])
        lines = []
        for e in merged:
            extra = {k: v for k, v in e.items() if k not in ("t", "step", "event", "pid", "args", "body")}
            lines.append("+%6.1f  %s %s" % (e["t"] - started, e["step"], json.dumps(extra, ensure_ascii=False) if extra else ""))
        return {"cli": self.cli, "mode": self.mode, "ended": reason, "timeline": lines,
                "report": open(os.path.join(self.folder, "report.md"), encoding="utf-8").read(),
                "last_screen": self.last_screen(), "folder": self.folder}


if __name__ == "__main__":
    for stream in (sys.stdin, sys.stdout):
        stream.reconfigure(encoding="utf-8")
    if sys.argv[1] == "serve":
        StandbyServer(*sys.argv[2:6]).serve()
    else:
        run = StandbyRun(sys.argv[1], sys.argv[2])
        run.execute(False)
        print(json.dumps(run.summary, ensure_ascii=False, indent=1).replace(m0.HOME, "~"))
