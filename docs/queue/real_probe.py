#!/usr/bin/env python3
"""用真的 vermilion 服务，看慢的批注会不会交给后台分身、后面的还用不用等。

  python3 real_probe.py claude|agy <vermilion 程序> <技能 SKILL.md>

批注和时间安排同 parallel_probe.py：第一条要查 75 秒，后面三条都是小改和提问。由脚本代替应用写 comments.json。
审阅数据放在测试文件夹里（VERMILION_HOME），不碰正式的 Vermilion，不改 ~/.claude 或 ~/.gemini 里的设置，约 3 分钟。
"""
import glob
import json
import os
import shutil
import sys
import time

import parallel_probe as pp

m0, sp = pp.m0, pp.sp
PROMPT = (
    "当前文件夹里的 report.md 已经写好。先读当前文件夹里的 vermilion-guide.md，照它用 MCP 服务 {server} 的工具请我审阅"
    "（说明里的 vermilion 服务在这里叫 {server}，不要用已安装的 vermilion-review 技能），paths 传 {path}。"
    "一直做到返回「审阅结束」。"
)


def now():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


class RealRun(sp.StandbyRun):
    def __init__(self, cli, binary, skill):
        sp.PROMPT = PROMPT
        super().__init__(cli, "real")
        self.binary, self.seen, self.log = os.path.realpath(binary), {}, []
        with open(os.path.join(self.folder, "lookup.py"), "w") as handle:
            handle.write(pp.LOOKUP)
        shutil.copy(skill, os.path.join(self.folder, "vermilion-guide.md"))
        # 等待命令由 CLI 启动，环境变量跟着传下去。
        os.environ.update(VERMILION_HOME=os.path.join(self.folder, "home"), VERMILION_OPEN="/usr/bin/true", VERMILION_STANDBY="1")
        server = {"command": self.binary, "args": ["mcp"], "env": {k: os.environ[k] for k in (
            "VERMILION_HOME", "VERMILION_OPEN", "VERMILION_STANDBY")}}
        path = os.path.join(self.folder, "mcp.json" if cli == "claude" else ".agents/mcp_config.json")
        config = json.load(open(path, encoding="utf-8"))
        entry = config["mcpServers"][m0.SERVERS[cli]]
        entry.update(server)
        if cli == "agy":
            entry["tools"] = {n: {"eager": True} for n in ("request_review", "reply_and_wait", "get_review")}
            settings = json.loads(self.argv[2])
            settings["permissions"]["allow"].append("command(%s wait)" % self.binary)
            self.argv[2] = json.dumps(settings)
        else:
            self.argv[self.argv.index("--allowedTools") + 1] = ",".join(
                ["mcp__zhupi__" + n for n in ("request_review", "reply_and_wait", "get_review")]
                + ["Bash(python3:*)", "Bash(%s wait:*)" % self.binary, "Agent"])
        m0.write_json(path, config)
        # 真的服务不写这份记录。补一条「已连上」，Claude Code 15 秒、AGY 40 秒后开始打字。
        with open(self.events_path, "w") as handle:
            handle.write(json.dumps({"t": time.time() - (25 if cli == "claude" else 0), "event": "client"}) + "\n")
        self.steps = self.play()

    def data(self, name):
        found = glob.glob(os.path.join(self.folder, "home", "sessions", "*", name))
        try:
            return json.load(open(found[0], encoding="utf-8")) if found else None
        except ValueError:
            return None

    def write(self, name, value):
        path = os.path.join(os.path.dirname(glob.glob(os.path.join(self.folder, "home", "sessions", "*", "request.json"))[0]), name)
        m0.write_json(path + ".new", value)
        os.replace(path + ".new", path)

    def look(self):
        """记下每条批注第一次被取走、交给分身、得到回应的时刻。"""
        replies = self.data("replies.json") or {}
        ids = list(sp.NOTES)
        marks = [("取走", ids[int(seq) - 1]) for seq in replies.get("deliveries", {})]
        marks += [("交给分身", name) for name in replies.get("handoffs") or {}]
        marks += [("回应", a["reply"]["annotationId"]) for a in replies.get("answers", [])]
        for mark in marks:
            if mark not in self.seen:
                self.seen[mark] = time.time()
                self.mark("%s %s" % mark)

    def stop_reason(self, started, recent):
        self.look()
        return super().stop_reason(started, recent)

    def put(self, name, body=None):
        quote, words = sp.NOTES[name]
        lines = open(os.path.join(self.folder, "report.md"), encoding="utf-8").read().split("\n")
        line = next((n for n, text in enumerate(lines, 1) if quote in text), 1)
        self.log.append({
            "seq": len(self.log) + 1, "annotationId": name, "file": 0, "text": words, "isFollowUp": False, "sentAt": now(),
            "annotation": {"id": name, "kind": "comment", "quote": quote, "prefix": "", "suffix": "", "startLine": line,
                           "endLine": line, "sourceExcerpt": quote, "body": words, "replacement": None, "orphaned": False}})
        self.write("comments.json", {"schemaVersion": 3, "messages": self.log, "userEdits": 0, "approvedFiles": []})
        self.told[name] = time.time()
        self.mark("写批注 " + name)

    def play(self):
        yield from self.until("有人在等", lambda: (self.data("waiter.json") or {}).get("waiting"), 300)
        yield from self.pause(8)
        self.put("a1")
        yield from self.until("取走 a1", lambda: ("取走", "a1") in self.seen, 120)
        for name in ("a2", "a3", "a4"):
            yield from self.pause(8)
            self.put(name)
        yield from self.until("全部回应", lambda: all(("回应", n) in self.seen for n in sp.NOTES), 300)
        yield from self.pause(8)
        request = self.data("request.json")
        self.write("result.json", {"schemaVersion": 3, "sessionId": request["sessionId"], "outcome": "approved",
                                   "overallComment": "", "files": [], "completedAt": now()})
        self.mark("结束审阅")
        yield from self.pause(20)

    def judge(self, started, reason):
        out = super().judge(started, reason)
        out["每条"] = {name: {what: round(self.seen[(what, name)] - put, 1) for what in ("取走", "交给分身", "回应")
                            if (what, name) in self.seen} for name, put in self.told.items()}
        replies = self.data("replies.json") or {}
        out["送过几次"], out["回应了几次"] = replies.get("deliveries"), len(replies.get("answers", []))
        out["改对了"] = {words: words in out["report"] for words in pp.WANTED}
        out["用量"] = pp.usage(self.folder) if self.cli == "claude" else None
        return out


if __name__ == "__main__":
    run = RealRun(*sys.argv[1:4])
    run.execute(False)
    print(json.dumps(run.summary, ensure_ascii=False, indent=1).replace(m0.HOME, "~"))
