"""把朱批接入 Claude Code 和 AGY，或者撤销。由 install.sh 和 uninstall.sh 调用。

只增删朱批自己的内容：直接在原文里插入或剪掉那一小段，其余一个字节都不动。
写之前先备份，写之前还会把结果重新解析一遍，确认除了朱批那几项没有别的变化。
任何一个文件读不懂就整个停下，这时还什么都没改。
只用标准库，要能在 Command Line Tools 自带的 Python 3.9 上运行。
"""
import copy
import filecmp
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from json.decoder import scanstring
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
HOME = Path.home()
# 测试时换个地方放应用。配置里写的始终是 integrations/ 里的路径。
APP = Path(os.environ.get("VERMILION_APPLICATIONS", "/Applications")) / "Vermilion.app"
SKILL = "vermilion-review"
STAMP = time.strftime("%Y%m%d-%H%M%S")


class Stop(Exception):
    pass


def short(path):
    return str(path).replace(str(HOME), "~", 1)


# ---- 在 JSON 原文里增删一项 ----

def skip(text, i):
    while text[i] in " \t\r\n":
        i += 1
    return i


def children(text, start):
    """start 处是 { 或 [。返回 [(键, 这一项从哪开始, 值从哪开始, 到哪结束)] 和右括号的位置。"""
    found, i, is_object = [], skip(text, start + 1), text[start] == "{"
    while text[i] not in "}]":
        begin, key = i, None
        if is_object:
            key, i = scanstring(text, i + 1)
            i = skip(text, skip(text, i) + 1)
        value = i
        _, i = json.JSONDecoder().raw_decode(text, i)
        found.append((key, begin, value, i))
        i = skip(text, i)
        if text[i] == ",":
            i = skip(text, i + 1)
    return found, i


def margin(text, i):
    """i 所在那一行开头的空白。"""
    line = text[text.rfind("\n", 0, i) + 1:i]
    return line[:len(line) - len(line.lstrip(" \t"))]


def insert(text, start, key, value):
    items, end = children(text, start)
    newline = "\r\n" if "\r\n" in text else "\n"
    top, _ = children(text, skip(text, 0))
    unit = (margin(text, top[0][1]) if top else "") or "  "
    spread = "\n" in text[start:items[0][1]] if items else ("\n" in text.strip() or not top)
    name = "" if key is None else json.dumps(key, ensure_ascii=False) + ": "
    if not spread:
        entry = name + json.dumps(value, ensure_ascii=False)
        at = items[-1][3] if items else start + 1
        return text[:at] + (", " if items else "") + entry + text[at if items else end:]
    base = margin(text, start)
    inner = margin(text, items[0][1]) if items else base + unit
    entry = name + json.dumps(value, ensure_ascii=False, indent=unit).replace("\n", newline + inner)
    if items:
        at = items[-1][3]
        return text[:at] + "," + newline + inner + entry + text[at:]
    return text[:start + 1] + newline + inner + entry + newline + base + text[end:]


def remove(text, start, index):
    items, end = children(text, start)
    if len(items) == 1:
        return text[:start + 1] + text[end:]
    if index == 0:
        return text[:items[0][1]] + text[items[1][1]:]
    return text[:items[index - 1][3]] + text[items[index][3]:]


def find(text, path):
    """沿着键往下走。返回走到的值的位置，和还没有的那几个键。"""
    at = skip(text, 0)
    for depth, key in enumerate(path):
        same = [item for item in children(text, at)[0] if item[0] == key]
        if not same:
            return at, path[depth:]
        at = same[-1][2]
    return at, []


# ---- 一个配置文件 ----

class Config:
    def __init__(self, path):
        self.path = Path(os.path.realpath(path))   # 配置可能是软链接，改它指向的那份
        self.shown = short(path)
        self.old = self.path.read_bytes() if self.path.exists() else None
        try:
            whole = (self.old or b"").decode("utf-8")
            self.bom = "\ufeff" if whole.startswith("\ufeff") else ""
            self.text = whole[len(self.bom):]
            if not self.text.strip():
                self.text = "{}\n"
            self.data = json.loads(self.text)
        except ValueError as error:
            raise Stop("%s 不是标准的 JSON（可能有注释或多余的逗号），我不敢改它。\n位置：%s" % (self.shown, error))
        if not isinstance(self.data, dict):
            raise Stop("%s 最外层不是 {}，和预想的不一样。" % self.shown)
        self.want = copy.deepcopy(self.data)
        self.start = self.text

    def container(self, path, kind):
        here = self.want
        for depth, key in enumerate(path):
            last = depth == len(path) - 1
            here = here.get(key, kind() if last else {})
            if not isinstance(here, kind if last else dict):
                raise Stop("%s 里的 %s 和预想的不一样，没有改。" % (self.shown, ".".join(path)))
        return here

    def put_server(self, value):
        servers = self.container(["mcpServers"], dict)
        old = servers.get("vermilion")
        if old == value:
            return
        if old is not None:
            if not ours(old):
                raise Stop("%s 里已经有一个叫 vermilion 的服务，但不是朱批，没有改。" % self.shown)
            self.drop_server()
        at, missing = find(self.text, ["mcpServers"])
        self.text = insert(self.text, at, *(("mcpServers", {"vermilion": value}) if missing else ("vermilion", value)))
        self.want.setdefault("mcpServers", {})["vermilion"] = value

    def drop_server(self):
        servers = self.container(["mcpServers"], dict)
        if "vermilion" not in servers:
            return
        if not ours(servers["vermilion"]):
            raise Stop("%s 里叫 vermilion 的服务不是朱批，没有改。" % self.shown)
        at, _ = find(self.text, ["mcpServers"])
        keys = [item[0] for item in children(self.text, at)[0]]
        self.text = remove(self.text, at, keys.index("vermilion"))
        del self.want["mcpServers"]["vermilion"]

    def allow(self, rules):
        for rule in rules:
            if rule in self.container(["permissions", "allow"], list):
                continue
            at, missing = find(self.text, ["permissions", "allow"])
            if not missing:
                self.text = insert(self.text, at, None, rule)
            elif len(missing) == 1:
                self.text = insert(self.text, at, "allow", [rule])
            else:
                self.text = insert(self.text, at, "permissions", {"allow": [rule]})
            self.want.setdefault("permissions", {}).setdefault("allow", []).append(rule)

    def disallow(self, rules):
        for rule in rules:
            allowed = self.container(["permissions", "allow"], list)
            while rule in allowed:
                at, _ = find(self.text, ["permissions", "allow"])
                self.text = remove(self.text, at, allowed.index(rule))
                allowed.remove(rule)

    def check(self):
        if json.loads(self.text) != self.want:
            raise Stop("%s 改完的结果和预想的不一样，没有写入。请把这句话发给我。" % self.shown)

    def save(self):
        if self.text == self.start:
            print("  不用改  %s" % self.shown)
            return
        now = self.path.read_bytes() if self.path.exists() else None
        if now != self.old:
            raise Stop("%s 刚刚被别的程序改过。请退出 Claude Code 和 AGY 后再运行一次。" % self.shown)
        note = "新建"
        if self.old is not None:
            backup = Path("%s.vermilion-backup-%s" % (self.path, STAMP))
            shutil.copy2(self.path, backup)
            note = "备份在 %s" % short(backup)
        write(self.path, (self.bom + self.text).encode("utf-8"))
        if json.loads(self.path.read_bytes().decode("utf-8-sig")) != self.want:
            raise Stop("%s 写入后核对不上，%s。" % (self.shown, note))
        print("  已更新  %s（%s）" % (self.shown, note))


def ours(server):
    return isinstance(server, dict) and str(server.get("command", "")).endswith("/Vermilion.app/Contents/Helpers/vermilion")


def write(path, content):
    """先写到旁边再换过去，中途断电也不会留下半个文件。"""
    path.parent.mkdir(parents=True, exist_ok=True)
    mode = path.stat().st_mode & 0o777 if path.exists() else 0o600
    handle, name = tempfile.mkstemp(dir=path.parent, prefix=".vermilion-")
    try:
        with os.fdopen(handle, "wb") as out:
            out.write(content)
        os.chmod(name, mode)
        os.replace(name, path)
    except BaseException:
        os.unlink(name)
        raise


# ---- 两个命令行工具 ----

def source(*parts):
    return json.loads(ROOT.joinpath("integrations", *parts).read_text(encoding="utf-8"))


def targets():
    claude, gemini = HOME / ".claude", HOME / ".gemini"
    return [
        {"server": (HOME / ".claude.json", source("claude-code", "mcp.json")["mcpServers"]["vermilion"]),
         "allow": (claude / "settings.json", ["mcp__vermilion__request_review", "mcp__vermilion__get_review"]),
         "skill": (claude / "skills" / SKILL, ROOT / "integrations/claude-code/skills" / SKILL / "SKILL.md")},
        {"server": (gemini / "config/mcp_config.json", source("agy", "mcp_config.json")["mcpServers"]["vermilion"]),
         "allow": (gemini / "antigravity-cli/settings.json", source("agy", "settings.json")["permissions"]["allow"]),
         "skill": (gemini / "config/skills" / SKILL, ROOT / "integrations/agy/skills" / SKILL / "SKILL.md")},
    ]


def put_skill(folder, origin):
    place, content = folder / "SKILL.md", origin.read_bytes()
    if place.exists():
        if place.read_bytes() == content:
            print("  不用改  %s" % short(place))
            return
        shutil.copy2(place, "%s.vermilion-backup-%s" % (place, STAMP))
    write(place, content)
    print("  已放好  %s" % short(place))


def drop_skill(folder):
    if folder.is_symlink() or not folder.is_dir():
        return
    for file in [folder / "SKILL.md", *folder.glob("SKILL.md.vermilion-backup-*")]:
        if file.exists():
            file.unlink()
    if any(folder.iterdir()):
        print("  留下了  %s，里面还有不是朱批放的文件" % short(folder))
    else:
        folder.rmdir()
        print("  已删除  %s" % short(folder))


# ---- 正在运行的程序 ----

def running():
    lines = subprocess.run(["ps", "-axo", "pid=,command="], stdout=subprocess.PIPE).stdout.decode("utf-8", "replace")
    found = []
    for line in lines.splitlines():
        pid, _, command = line.strip().partition(" ")
        command = command.strip()
        first = command.split(" ")[0]
        if "/Vermilion.app/Contents/MacOS/Vermilion" in command:
            name = "朱批"
        elif re.search(r"/claude/versions/|/claude-code/[^ ]*(claude|cli\.js)\b", command) or os.path.basename(first) == "claude":
            name = "Claude Code"
        elif os.path.basename(first) == "agy":
            name = "AGY"
        else:
            continue
        found.append((name, pid, command))
    return found


def wait_until_quit():
    while True:
        found = running()
        if not found:
            return
        print("这些程序还开着。它们会自己改写配置，同时改容易互相覆盖，请先退出：")
        for name, pid, command in found:
            print("  %s（进程 %s）%s" % (name, pid, command[:90]))
        if not sys.stdin.isatty():
            raise Stop("退出它们以后再运行一次。")
        input("退出以后按回车继续，不想继续就按 Control-C：")
        print()


# ---- 应用 ----

def same(a, b):
    diff = filecmp.dircmp(a, b, ignore=[])
    if diff.left_only or diff.right_only or diff.funny_files or diff.common_funny:
        return False
    _, changed, errors = filecmp.cmpfiles(a, b, diff.common_files, shallow=False)
    return not changed and not errors and all(same(a / d, b / d) for d in diff.common_dirs)


def put_app(built):
    if APP.exists() and same(built, APP):
        print("  不用改  %s" % APP)
        return
    if APP.exists():
        info = APP / "Contents/Info.plist"
        if not info.exists() or b"io.github.yezzyyezzy.vermilion" not in info.read_bytes():
            raise Stop("%s 已经存在，但不是朱批，没有动它。" % APP)
    # 先在旁边放好、核对过，再换过去。
    try:
        work = Path(tempfile.mkdtemp(dir=APP.parent, prefix=".vermilion-"))
    except OSError as error:
        raise Stop("放不进 %s：%s" % (APP.parent, error))
    try:
        fresh = work / "Vermilion.app"
        shutil.copytree(built, fresh, symlinks=True)
        if sys.platform == "darwin":
            subprocess.run(["codesign", "--verify", "--deep", "--strict", str(fresh)], check=True)
        if APP.exists():
            os.rename(APP, work / "old.app")
        os.rename(fresh, APP)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    print("  已放好  %s" % APP)


def ask_vermilion(program):
    """像两个命令行工具那样问一遍有哪些工具。"""
    asks = [{"id": 1, "method": "initialize", "params": {
                "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "install", "version": "1"}}},
            {"method": "notifications/initialized"}, {"id": 2, "method": "tools/list"}]
    sent = "".join(json.dumps(dict(jsonrpc="2.0", **ask)) + "\n" for ask in asks)
    try:
        done = subprocess.run([str(program), "mcp"], input=sent.encode(), stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, timeout=15)
        replies = {r.get("id"): r.get("result") or {} for r in map(json.loads, done.stdout.decode().splitlines())}
        names = {tool["name"] for tool in replies.get(2, {}).get("tools", [])}
    except (OSError, ValueError, AttributeError, subprocess.TimeoutExpired) as error:
        raise Stop("朱批没有正常应答，还没有改任何配置。\n%r" % error)
    if not names >= {"request_review", "get_review"}:
        raise Stop("朱批没有列出审阅工具，还没有改任何配置。\n%s" % done.stderr.decode("utf-8", "replace"))


def install():
    built = ROOT / "build/Vermilion.app"
    if not (built / "Contents/Helpers/vermilion").exists():
        raise Stop("还没有编译。先运行 bash scripts/build-app.sh")
    wait_until_quit()
    configs = []
    for target in targets():
        path, value = target["server"]
        config = Config(path)
        config.put_server(value)
        configs.append(config)
        path, rules = target["allow"]
        config = Config(path)
        config.allow(rules)
        configs.append(config)
    for config in configs:
        config.check()
    put_app(built)
    ask_vermilion(APP / "Contents/Helpers/vermilion")
    for target in targets():
        put_skill(*target["skill"])
    for config in configs:
        config.save()
    print("\n装好了。确认的办法：")
    print("  分别打开 claude 和 agy，输入 /mcp，列表里的 vermilion 显示已连接，就是接上了")
    print("撤销：bash \"%s\"" % (ROOT / "scripts/uninstall.sh"))


def uninstall():
    wait_until_quit()
    configs = []
    for target in targets():
        config = Config(target["server"][0])
        config.drop_server()
        configs.append(config)
        path, rules = target["allow"]
        config = Config(path)
        config.disallow(rules)
        configs.append(config)
    for config in configs:
        config.check()
    for config in configs:
        config.save()
    for target in targets():
        drop_skill(target["skill"][0])
    cache = HOME / ".gemini/antigravity-cli/mcp/vermilion"   # AGY 自己记下的工具说明
    if cache.is_dir() and not cache.is_symlink():
        shutil.rmtree(cache)
        print("  已删除  %s" % short(cache))
    print("\n已撤销，Claude Code 和 AGY 都不再连接朱批。")
    print("应用还在 %s，不想要就拖进废纸篓。" % APP)
    print("批注记录还在 ~/Library/Application Support/Vermilion，要不要删由你决定。")


if __name__ == "__main__":
    try:
        {"install": install, "uninstall": uninstall}[sys.argv[1]]()
    except Stop as stop:
        sys.exit("\n停下了：%s" % stop)
    except subprocess.CalledProcessError as error:
        sys.exit("\n停下了：应用的签名核对没过，请重新编译。\n%s" % error)
    except (KeyboardInterrupt, EOFError):
        sys.exit("\n已取消。")
