#!/usr/bin/env python3
"""朱批 M0 实测：命令行工具能不能安静地等用户批注，等到后自己接着干活。

  python3 zhupi_m0.py                     全部测完，约 40 分钟
  python3 zhupi_m0.py agy                 只测 AGY（或 claude），同样约 40 分钟
  python3 zhupi_m0.py check               只查环境，不启动会话
  python3 zhupi_m0.py run agy 180         只测一个工具，单位是秒，可写多个
  python3 zhupi_m0.py run agy 10 --attach 把会话接到当前终端，自己看着跑

所有文件都写在 ~/Projects/zhupi/m0/ 里，结论在其中的 结果.txt。
不安装软件，不改 ~/.claude 或 ~/.gemini 里的设置：假服务和许可只对测试会话
生效。两个工具会照常保存会话记录，并记住「信任这个测试文件夹」。
每次测试都是真的会话，会用掉一点模型额度。
只用标准库，兼容 macOS 自带的 Python 3.9。
"""
import argparse
import fcntl
import json
import os
import pty
import re
import secrets
import select
import shutil
import signal
import struct
import subprocess
import sys
import termios
import threading
import time
import tty

HOME = os.path.expanduser("~")
BASE = os.path.join(HOME, "Projects", "zhupi", "m0")
SCRIPT = os.path.join(BASE, "zhupi_m0.py")
RESULT = os.path.join(BASE, "结果.txt")
DURATIONS = [180, 720, 2100]
GRACE = 300       # 批注返回后，最多给 CLI 这么久改文件
START_LIMIT = 300  # 启动后这么久还没请求审阅就算失败
DAY = 86400
STOPPING = threading.Event()   # 按了 Control-C
# 正式的朱批已经登记在 AGY 的全局配置里，假服务换个名字，免得测试连到真的应用上
SERVERS = {"claude": "zhupi", "agy": "m0fake"}
ORIGINAL = "成本大约会下降"
REPORT = "# 测试报告\n\n## 结论\n\n采用新方案后，%s，具体取决于用量。\n" % ORIGINAL
PROMPT = (
    "当前文件夹里的 report.md 已经写好。请调用 MCP 服务 {server} 提供的工具 request_review "
    "请我审阅（{server} 不是命令行程序，不要在终端里找它，全程不需要运行任何命令，"
    "也不要改用别的审阅服务或技能），"
    "path 传绝对路径 {path}。它会一直等到我批完，可能要几十分钟，等待期间不要改文件、"
    "不要重复请求、不要猜结果。拿到批注后，重新读取文件，按批注直接改好 report.md，"
    "然后再次调用 request_review，带上 previous_session_id，并在 replies 里回应每条批注。"
    "结果是「通过」就结束。"
)
ANSI = re.compile(rb"\x1b\[[0-9;?<>=]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[@-Z\\-_()][0-9A-B]?")


# ---- 假的「朱批」MCP 服务 ----
#
# request_review 第一次被调用时安静地等 --wait 秒，然后返回一条固定批注；CLI 改完
# 后再次调用，2 秒后返回「通过」。等待期间不发任何进度消息，因为要测的正是「完全
# 安静」的情况。同时支持 2026-07-28 协议（无握手，每条请求自带 _meta）和更早的
# initialize 握手。标准输出只有协议消息，过程写进 --log 指定的 JSONL。

MODERN = "2026-07-28"
LEGACY = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
VERSIONS = [MODERN] + LEGACY
META = "io.modelcontextprotocol/"
INFO = {"name": "zhupi-m0", "version": "0.1.0"}
HEARTBEAT = 15

STR = {"type": "string"}
TOOLS = [
    {
        "name": "get_review",
        "description": "立即返回某次审阅的当前状态或结果。连接中断后用它取回结果。",
        "inputSchema": {
            "type": "object",
            "properties": {"session_id": STR, "path": STR},
        },
    },
    {
        "name": "request_review",
        "description": "请用户审阅一份 Markdown。会一直等到用户给出结论，可能要几十分钟。"
        "等待期间不要修改这份文件，不要重复请求。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": dict(STR, description="Markdown 文件的绝对路径"),
                "note": dict(STR, description="一句话告诉用户重点看什么"),
                "previous_session_id": dict(STR, description="上一轮的会话 ID"),
                "replies": {
                    "type": "array",
                    "description": "对上一轮每条批注的回应",
                    "items": {
                        "type": "object",
                        "properties": {
                            "annotation_id": STR,
                            "status": {
                                "type": "string",
                                "enum": ["done", "partial", "declined", "question"],
                            },
                            "message": STR,
                        },
                        "required": ["annotation_id", "status", "message"],
                    },
                },
            },
            "required": ["path"],
        },
    },
]


class RpcError(Exception):
    def __init__(self, code, message, data=None):
        super().__init__(message)
        self.body = {"code": code, "message": message}
        if data is not None:
            self.body["data"] = data


class Server:
    def __init__(self, wait, log_path, code):
        self.wait = wait
        self.code = code
        self.log_file = open(log_path, "a", encoding="utf-8")
        self.lock = threading.Lock()       # 日志、标准输出和下面的状态共用
        self.cancels = {}                  # 请求 ID -> Event
        self.first_deadline = None         # 第一轮审阅什么时候「点完成」
        self.first_delivered = False

    def log(self, event, **fields):
        row = {"t": time.time(), "pid": os.getpid(), "event": event}
        row.update(fields)
        with self.lock:
            self.log_file.write(json.dumps(row, ensure_ascii=False) + "\n")
            self.log_file.flush()

    def send(self, message):
        line = json.dumps(message, ensure_ascii=False)
        with self.lock:
            sys.stdout.write(line + "\n")
            sys.stdout.flush()

    # ---- 协议 ----

    def handle(self, message):
        method = message.get("method")
        params = message.get("params") or {}
        rid = message.get("id")
        if method is None:
            return
        if rid is None:
            self.log("notification", method=method, params=params)
            if method == "notifications/cancelled":
                event = self.cancels.get(params.get("requestId"))
                if event:
                    event.set()
            return
        meta = params.get("_meta") or {}
        version = meta.get(META + "protocolVersion")
        self.log("request", method=method, id=rid, version=version)
        if method == "tools/call":
            # 每次调用一个线程，等待时仍能应答其他消息
            self.cancels[rid] = threading.Event()
            threading.Thread(
                target=self.respond, args=(rid, method, params, version), daemon=True
            ).start()
        else:
            self.respond(rid, method, params, version)

    def respond(self, rid, method, params, version):
        try:
            if version is not None and version not in VERSIONS:
                raise RpcError(-32022, "Unsupported protocol version",
                               {"supported": VERSIONS, "requested": version})
            result = self.dispatch(rid, method, params)
            if result is None:             # 已取消，不再应答
                return
            if version == MODERN:
                result.setdefault("resultType", "complete")
                result.setdefault("_meta", {})[META + "serverInfo"] = INFO
                if method in ("tools/list", "server/discover"):
                    result.update(ttlMs=0, cacheScope="private")
            self.send({"jsonrpc": "2.0", "id": rid, "result": result})
        except RpcError as error:
            self.send({"jsonrpc": "2.0", "id": rid, "error": error.body})
        except Exception as error:         # noqa: BLE001 单个请求出错不能拖垮服务
            self.log("error", detail=repr(error))
            self.send({"jsonrpc": "2.0", "id": rid,
                       "error": {"code": -32603, "message": repr(error)}})
        finally:
            self.cancels.pop(rid, None)

    def dispatch(self, rid, method, params):
        if method == "initialize":
            asked = params.get("protocolVersion")
            self.log("client", era="legacy", asked=asked, info=params.get("clientInfo"))
            return {
                "protocolVersion": asked if asked in LEGACY else LEGACY[0],
                "capabilities": {"tools": {}},
                "serverInfo": INFO,
            }
        if method == "server/discover":
            info = (params.get("_meta") or {}).get(META + "clientInfo")
            self.log("client", era="modern", info=info)
            return {"supportedVersions": VERSIONS, "capabilities": {"tools": {}}}
        if method == "ping":
            return {}
        if method == "tools/list":
            return {"tools": TOOLS}
        if method == "tools/call":
            name = params.get("name")
            args = params.get("arguments") or {}
            if name == "request_review":
                return self.request_review(rid, args)
            if name == "get_review":
                self.log("get_review", args=args)
                return text(self.current())
            raise RpcError(-32602, "Unknown tool: %s" % name)
        raise RpcError(-32601, "Method not found: %s" % method)

    # ---- 审阅 ----

    def request_review(self, rid, args):
        now = time.time()
        with self.lock:
            if self.first_delivered:
                kind, deadline = "second", now + 2
            elif self.first_deadline is None:
                kind, deadline = "first", now + self.wait
                self.first_deadline = deadline
            else:                          # 还在等就又请求一次：接着等同一轮
                kind, deadline = "duplicate", self.first_deadline
        self.log("review_start", kind=kind, id=rid, args=args)
        cancel = self.cancels[rid]
        beat = now + HEARTBEAT
        while time.time() < deadline:
            if cancel.wait(min(1, max(0, deadline - time.time()))):
                self.log("review_cancelled", kind=kind, id=rid,
                         waited=round(time.time() - now, 1))
                return None
            if time.time() >= beat:
                self.log("waiting", id=rid, waited=round(time.time() - now, 1))
                beat = time.time() + HEARTBEAT
        if kind == "second":
            body = "审阅结果：通过\n会话：m0-second\n不用再改，也不用再请求审阅。"
        else:
            body = self.first_result(args.get("path", ""))
            with self.lock:
                self.first_delivered = True
        self.log("review_result", kind=kind, id=rid, waited=round(time.time() - now, 1))
        return text(body)

    def first_result(self, path):
        return (
            "审阅结果：需要修改（1 条批注）\n会话：m0-first\n文件：%s\n"
            "用户直接改过文件：否\n\n"
            "[a1] 第 5 行 · 意见\n原文：成本大约会下降\n"
            "批注：给出具体数字。把这句改成「成本下降 23.7%%（核对码 %s）」。"
        ) % (path, self.code)

    def current(self):
        if self.first_delivered:
            return self.first_result("")
        if self.first_deadline is None:
            return "没有这次审阅。"
        return "用户还在审阅，会话：m0-first。"

    def serve(self):
        self.log("server_start", wait=self.wait, ppid=os.getppid())
        for line in sys.stdin:
            if not line.strip():
                continue
            try:
                message = json.loads(line)
            except ValueError:
                self.send({"jsonrpc": "2.0", "id": None,
                           "error": {"code": -32700, "message": "Parse error"}})
                continue
            self.handle(message)
        self.log("stdin_closed", pending=len(self.cancels))


def text(body):
    return {"content": [{"type": "text", "text": body}], "isError": False}


def serve(args):
    """假服务的入口，由 CLI 按配置启动，不用手动运行。"""
    for stream in (sys.stdin, sys.stdout):
        stream.reconfigure(encoding="utf-8")
    server = Server(args.wait, args.log, args.code)

    def stop(number, _frame):
        # 信号可能打断持锁的代码，所以不走 log()，直接写一行
        row = {"t": time.time(), "pid": os.getpid(), "event": "signal", "number": number}
        os.write(server.log_file.fileno(), (json.dumps(row) + "\n").encode())
        os._exit(0)

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    server.serve()


# ---- 启动和观察 CLI ----

def command(cli, folder, server):
    """返回启动参数。所有配置只作用于这一次会话。"""
    if cli == "claude":
        config = os.path.join(folder, "mcp.json")
        write_json(config, {"mcpServers": {"zhupi": dict(
            server, type="stdio", timeout=DAY * 1000)}})
        return ["claude", "--strict-mcp-config", "--mcp-config", config,
                "--permission-mode", "acceptEdits",
                "--allowedTools", "mcp__zhupi__request_review,mcp__zhupi__get_review"]
    # AGY 默认只告诉模型 MCP 工具的名字，模型可能误以为是命令行程序。eager 会把工具的
    # 完整说明直接交给模型。本测试用不到终端命令，所以直接拒绝，免得停在许可弹窗上。
    os.makedirs(os.path.join(folder, ".agents"))
    write_json(os.path.join(folder, ".agents", "mcp_config.json"),
               {"mcpServers": {SERVERS["agy"]: dict(
                   server, timeoutSeconds=DAY,
                   tools={"request_review": {"eager": True}, "get_review": {"eager": True}})}})
    settings = {"permissions": {
        "allow": ["mcp(m0fake/*)"],
        "deny": ["command(*)", "mcp(vermilion/*)", "mcp(zhupi/*)"]}}
    return ["agy", "--settings", json.dumps(settings), "--mode", "accept-edits",
            "--prompt-interactive", "这是一次自动测试。先只回复「准备好了」，不要调用任何工具。"]


def write_json(path, value):
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(value, handle, ensure_ascii=False, indent=2)


def read_events(path):
    if not os.path.exists(path):
        return []
    rows = []
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            if line.endswith("\n"):
                rows.append(json.loads(line))
    return rows


def find(events, name, kind=None):
    for row in events:
        if row["event"] == name and (kind is None or row.get("kind") == kind):
            return row
    return None


def plain(data):
    """去掉终端控制符和空白，只用来认信任提示。"""
    return re.sub(rb"\s+", b"", ANSI.sub(b"", data)).decode("utf-8", "ignore").lower()


class Run:
    def __init__(self, cli, wait):
        stamp = time.strftime("%m%d-%H%M%S")
        self.cli, self.wait = cli, wait
        self.folder = os.path.join(BASE, "runs", "%s-%ds-%s" % (cli, wait, stamp))
        os.makedirs(self.folder)
        self.events_path = os.path.join(self.folder, "events.jsonl")
        self.code = "M0-" + secrets.token_hex(3)
        with open(os.path.join(self.folder, "report.md"), "w", encoding="utf-8") as handle:
            handle.write(REPORT)
        self.argv = command(cli, self.folder, {
            "command": sys.executable,
            "args": [SCRIPT, "serve", "--wait", str(wait),
                     "--log", self.events_path, "--code", self.code]})
        self.trusted = False
        # 启动时就带上提示词的话，MCP 服务可能还没连上，第一轮会看不到工具。
        # 所以等服务就绪后再替人打字。AGY 先用一句开场白走完信任和登录。
        self.prompt_sent = False
        self.keys = []
        self.summary = None

    def execute(self, attach):
        """在伪终端里跑 CLI。attach 时接到当前终端，人可以看，也可以按键。"""
        started = time.time()
        pid, master = pty.fork()
        if pid == 0:
            try:
                os.chdir(self.folder)
                os.environ["TERM"] = "xterm-256color"
                os.execvp(self.argv[0], self.argv)
            finally:
                os._exit(127)
        size = shutil.get_terminal_size((120, 40)) if attach else os.terminal_size((120, 40))
        fcntl.ioctl(master, termios.TIOCSWINSZ,
                    struct.pack("HHHH", size.lines, size.columns, 0, 0))
        recent, reason = b"", None
        checked = 0.0
        with open(os.path.join(self.folder, "screen.log"), "wb") as screen:
            while reason is None:
                ready, _, _ = select.select([master] + ([0] if attach else []), [], [], 0.5)
                if master in ready:
                    try:
                        data = os.read(master, 65536)
                    except OSError:
                        data = b""
                    if not data:
                        reason = "CLI 自己退出了"
                        break
                    screen.write(data)
                    screen.flush()
                    recent = (recent + data)[-20000:]
                    if attach:
                        os.write(1, data)
                if 0 in ready:
                    typed = os.read(0, 1024)
                    self.keys.append(time.time())
                    os.write(master, typed)
                if time.time() - checked >= 1:
                    checked = time.time()
                    if not attach and not self.trusted:
                        self.accept_trust(master, recent)
                    if not self.prompt_sent:
                        self.type_prompt(master, recent)
                    reason = self.stop_reason(started, None if attach else recent)
        self.finish(pid, master)
        self.summary = self.judge(started, reason)
        write_json(os.path.join(self.folder, "summary.json"), self.summary)
        return self.summary

    def accept_trust(self, master, recent):
        # 只处理这个刚建好的测试文件夹的信任提示：光标在「不」上就下移，
        # 看到光标停在「信任」上才按回车。其他提示一律不碰，留给人判断。
        seen = plain(recent)
        if "trustthisfolder" not in seen:
            return
        choice = re.split(r"[❯>›●]", seen)[-1]
        if re.match(r"(\d\.)?no\b", choice):
            os.write(master, b"\x1b[B")
        elif re.match(r"(\d\.)?yes,?itrust", choice):
            os.write(master, b"\r")
            self.trusted = True

    def type_prompt(self, master, recent):
        events = read_events(self.events_path)
        listed = [e for e in events if e.get("method") == "tools/list"]
        settle = 3 if self.cli == "claude" else 15   # AGY 还要答完开场白
        started = find(events, "client")
        # 工具清单可能有缓存、不再来问，所以连上 40 秒后也算就绪
        ready = (listed and time.time() - listed[0]["t"] >= settle) or (
            started and time.time() - started["t"] >= 40)
        if not ready or self.blocked(recent):
            return
        prompt = PROMPT.format(server=SERVERS[self.cli], path=os.path.join(self.folder, "report.md"))
        os.write(master, b"\x1b[200~" + prompt.encode() + b"\x1b[201~")
        time.sleep(1)
        os.write(master, b"\r")
        self.prompt_sent = True

    @staticmethod
    def blocked(recent):
        """停在许可弹窗上。脚本从不替人回答，所以出现过就等于卡住。"""
        return "requestingpermissionfor" in plain(recent)

    def stop_reason(self, started, recent):
        if STOPPING.is_set():
            return "被中断"
        if recent is not None and self.cli == "agy" and self.blocked(recent):
            return "停在许可弹窗上，脚本不替你回答"
        events, now = read_events(self.events_path), time.time()
        first = find(events, "review_start", "first")
        if first is None:
            return "一直没有请求审阅" if now - started > START_LIMIT else None
        done = find(events, "review_result", "second")
        if done and now - done["t"] > 15:
            return "走完全程"
        if now - first["t"] > self.wait + GRACE:
            return "到时间仍没走完"
        return None

    def finish(self, pid, master):
        for number in (signal.SIGTERM, signal.SIGKILL):
            try:
                os.kill(pid, number)
            except ProcessLookupError:
                break
            limit = time.time() + 8
            while time.time() < limit:
                try:
                    if os.waitpid(pid, os.WNOHANG)[0]:
                        os.close(master)
                        return
                    if select.select([master], [], [], 0.1)[0]:
                        os.read(master, 65536)
                except ChildProcessError:
                    os.close(master)
                    return
                except OSError:
                    time.sleep(0.1)
        os.close(master)

    def judge(self, started, reason):
        events = read_events(self.events_path)
        with open(os.path.join(self.folder, "report.md"), encoding="utf-8") as handle:
            report = handle.read()
        first = find(events, "review_start", "first")
        result = find(events, "review_result", "first")
        second = find(events, "review_start", "second")
        times = [r["t"] for r in events if r["event"] in ("review_start", "waiting", "review_result")]
        gaps = [b - a for a, b in zip(times, times[1:])] if result is None or second is None else [
            b - a for a, b in zip(times, times[1:]) if b <= result["t"]]
        nudges = [k for k in self.keys if first and first["t"] < k
                  and (second is None or k < second["t"])]
        checks = {
            "请求了审阅": first is not None,
            "等满了设定时长": bool(result and result["waited"] >= self.wait - 1),
            "没有取消或重复请求": first is not None and not find(events, "review_cancelled")
            and not find(events, "review_start", "duplicate"),
            "照批注改了文件": self.code in report and ORIGINAL not in report,
            "回应批注并再次请求审阅": bool(second and second["args"].get("replies")),
            "等待期间没有人按键": not nudges,
        }
        client = find(events, "client") or {}
        return {
            "cli": self.cli, "wait": self.wait, "passed": all(checks.values()),
            "checks": checks, "ended": reason, "client": client.get("info"),
            "protocol": client.get("era"),
            "server_log": ["%s +%.0f 秒" % (e.get("method") or e["event"], e["t"] - started)
                           for e in events if e["event"] in ("server_start", "request")][:8],
            "seconds_from_result_to_next_request":
                round(second["t"] - result["t"], 1) if second and result else None,
            "longest_heartbeat_gap": round(max(gaps), 1) if gaps else None,
            "last_screen": None if second else self.last_screen(),
            "total_seconds": round(time.time() - started), "folder": self.folder,
        }


    def last_screen(self):
        """没走完时附上最后的画面，方便判断卡在哪。邮箱会遮掉。"""
        with open(os.path.join(self.folder, "screen.log"), "rb") as handle:
            data = handle.read()[-20000:]
        text = re.sub(r"[ \t]+", " ", ANSI.sub(b" ", data).decode("utf-8", "ignore"))
        return re.sub(r"\s*[\r\n]\s*", "\n", re.sub(r"\S+@\S+", "[邮箱]", text))[-800:]


def describe(summary):
    lines = ["%s 等 %d 秒：%s（%s）" % (
        summary["cli"], summary["wait"],
        "通过" if summary["passed"] else "不通过", summary["ended"])]
    for name, passed in summary["checks"].items():
        lines.append("  %s %s" % ("✓" if passed else "✗", name))
    client = summary["client"] or {}
    lines.append("  协议：%s，客户端：%s %s" % (
        summary["protocol"], client.get("name"), client.get("version")))
    lines.append("  拿到批注到再次请求：%s 秒" % summary["seconds_from_result_to_next_request"])
    if (summary["longest_heartbeat_gap"] or 0) > 60:
        lines.append("  注意：心跳中断过 %s 秒，电脑可能睡眠过" % summary["longest_heartbeat_gap"])
    lines.append("  记录：%s" % summary["folder"])
    if summary["last_screen"]:
        lines.append("  服务收到的请求：%s" % ("，".join(summary["server_log"]) or "无"))
        lines.append("  最后的画面：\n    " + summary["last_screen"].strip().replace("\n", "\n    "))
    return "\n".join(lines)


def report(text):
    """同时写到屏幕和结果文件。主目录写成 ~，方便直接发给别人看。"""
    text = text.replace(HOME, "~")
    print(text + "\n", flush=True)
    with open(RESULT, "a", encoding="utf-8") as handle:
        handle.write(text + "\n\n")


def environment():
    lines = ["环境（%s）" % time.strftime("%Y-%m-%d %H:%M %Z")]
    tools = False                          # 没装开发者工具时，运行 swift 会弹安装窗口
    for argv in (["sw_vers"], ["uname", "-m"], ["xcode-select", "-p"], ["swift", "--version"],
                 ["claude", "--version"], ["agy", "--version"]):
        found = shutil.which(argv[0])
        if not found:
            lines.append("%s：没有找到" % argv[0])
            continue
        if argv[0] == "swift" and not tools:
            lines.append("swift：没有装 Xcode 或命令行开发者工具，跳过")
            continue
        try:
            done = subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                  stderr=subprocess.STDOUT, universal_newlines=True, timeout=60)
            if argv[0] == "xcode-select":
                tools = done.returncode == 0
            output = done.stdout.strip().replace("\n", "\n    ")
        except (OSError, subprocess.TimeoutExpired) as error:
            output = repr(error)
        lines.append("%s（%s）\n    %s" % (" ".join(argv), found, output))
    return "\n".join(lines)


def run_together(jobs):
    """同时跑几个 (工具, 秒数)，全部结束后按顺序报告。"""
    # 不用 Thread.join 等：旧版 Python 在 join 时被 Control-C 打断，会误判线程已结束
    runs = [Run(cli, seconds) for cli, seconds in jobs]
    threads = [threading.Thread(target=item.execute, args=(False,)) for item in runs]
    try:
        for thread in threads:
            thread.start()
            time.sleep(2)
        while any(thread.is_alive() for thread in threads):
            time.sleep(0.5)
    except KeyboardInterrupt:
        print("\n正在收尾，请等几秒……", flush=True)
        STOPPING.set()
        while any(thread.is_alive() for thread in threads):
            time.sleep(0.2)
    for item in runs:
        if item.summary:
            report(describe(item.summary))
    return [item.summary for item in runs]


def run_attached(cli, seconds):
    item = Run(cli, seconds)
    saved = termios.tcgetattr(0)
    try:
        tty.setraw(0)
        item.execute(True)
    finally:
        termios.tcsetattr(0, termios.TCSADRAIN, saved)
    print("\n")
    report(describe(item.summary))
    return [item.summary]


def run_all(clis):
    """先各跑一次 10 秒的预检，登录或许可有问题时马上知道，不用白等 35 分钟。"""
    ready = []
    for cli in clis:
        if STOPPING.is_set():
            break
        if not shutil.which(cli):
            report("%s：没有找到，跳过" % cli)
            continue
        print("预检 %s，约 1 分钟……" % cli, flush=True)
        if run_together([(cli, 10)])[0]["passed"]:
            ready.append(cli)
        else:
            report("%s 预检没过，跳过长等待。" % cli)
    if not ready or STOPPING.is_set():
        return []
    jobs = [(cli, seconds) for cli in ready for seconds in DURATIONS]
    print("预检结果如上。15 秒后开始长等待，不想继续就按 Control-C。", flush=True)
    try:
        time.sleep(15)
    except KeyboardInterrupt:
        return []
    print("开始长等待：%s，各等 3、12、35 分钟，同时进行，大约 %s 结束。\n"
          "请插上电源、不要合上盖子，这个窗口也别关。电脑可以照常用。\n" % (
              "、".join(ready), time.strftime("%H:%M", time.localtime(time.time() + 2100 + 120))),
          flush=True)
    return run_together(jobs)


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="action")
    sub.add_parser("check")
    sub.add_parser("claude")
    sub.add_parser("agy")
    run = sub.add_parser("run")
    run.add_argument("cli", choices=["claude", "agy"])
    run.add_argument("seconds", type=int, nargs="+")
    run.add_argument("--attach", action="store_true")
    server = sub.add_parser("serve")
    server.add_argument("--wait", type=float, required=True)
    server.add_argument("--log", required=True)
    server.add_argument("--code", required=True)
    args = parser.parse_args()
    if args.action == "serve":
        serve(args)
        return 0
    if args.action == "run":
        if args.attach and len(args.seconds) > 1:
            parser.error("--attach 一次只能测一种时长")
        if not shutil.which(args.cli):
            parser.error("没有找到 %s" % args.cli)

    os.makedirs(BASE, exist_ok=True)
    if os.path.realpath(__file__) != os.path.realpath(SCRIPT):
        shutil.copyfile(os.path.realpath(__file__), SCRIPT)
    if shutil.which("caffeinate"):         # 测试期间不让 Mac 因闲置而睡眠，结束后自动失效
        subprocess.Popen(["caffeinate", "-i", "-w", str(os.getpid())])
    report("=" * 40)
    report(environment())
    if args.action == "check":
        return 0
    if args.action != "run":
        summaries = run_all([args.action] if args.action else ["claude", "agy"])
    elif args.attach:
        summaries = run_attached(args.cli, args.seconds[0])
    else:
        summaries = run_together([(args.cli, seconds) for seconds in args.seconds])
    print("结果已写入 %s" % RESULT)
    return 0 if summaries and all(s and s["passed"] for s in summaries) else 1


if __name__ == "__main__":
    sys.exit(main())
