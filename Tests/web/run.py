#!/usr/bin/python3.12
"""端到端测试：真的 WebKit、真的鼠标键盘、真的 vermilion 命令和 VermilionCore，只有 SwiftUI 外壳是替身。

  swift build && xvfb-run -s "-screen 0 1600x900x24" /usr/bin/python3.12 Tests/web/run.py [截图目录]

需要 Linux、gir1.2-webkit2-4.1、python3-gi、xdotool、fonts-noto-cjk。
"""
import json, mimetypes, os, queue, shutil, subprocess, sys, tempfile, threading, time, urllib.parse
import gi
gi.require_version("Gtk", "3.0"); gi.require_version("Gdk", "3.0"); gi.require_version("WebKit2", "4.1")
from gi.repository import Gdk, Gio, GLib, Gtk, WebKit2

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
BIN = os.path.join(ROOT, ".build/debug")
SHOTS = sys.argv[1] if len(sys.argv) > 1 else None
WORK = tempfile.mkdtemp(prefix="vermilion-web-")
ENV = dict(os.environ, VERMILION_HOME=WORK + "/home", VERMILION_OPEN=WORK + "/open.sh")
open(WORK + "/open.sh", "w").write('#!/bin/sh\nfor last; do :; done\necho "$last" >> "%s/opened"\n' % WORK)
os.chmod(WORK + "/open.sh", 0o755)


class App:
    def __init__(self, width=1180):
        self.core = subprocess.Popen([BIN + "/vermilion-harness"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=ENV, text=True)
        self.log, self.errors, self.doc = [], [], None
        context = WebKit2.WebContext.new_ephemeral()
        context.register_uri_scheme("vermilion-app", self.serve)
        manager = WebKit2.UserContentManager()
        manager.register_script_message_handler("vermilion")
        manager.connect("script-message-received::vermilion", self.on_message)
        self.view = WebKit2.WebView(web_context=context, user_content_manager=manager)
        self.view.get_settings().set_enable_write_console_messages_to_stdout(True)
        self.window = Gtk.Window(type=Gtk.WindowType.POPUP)
        self.window.set_default_size(width, 860)
        self.window.add(self.view)
        self.window.show_all()
        self.window.move(0, 0)
        self.view.grab_focus()
        self.session = None

    def serve(self, request):
        uri = urllib.parse.urlparse(request.get_uri())
        if uri.netloc == "web":
            path = os.path.join(ROOT, "Resources/web", os.path.basename(uri.path))
        else:
            path = os.path.join(os.path.dirname(self.doc), urllib.parse.parse_qs(uri.query)["p"][0])
        if not os.path.isfile(path):
            request.finish_error(GLib.Error("not found")); return
        data = open(path, "rb").read()
        request.finish(Gio.MemoryInputStream.new_from_bytes(GLib.Bytes.new(data)), len(data),
                       mimetypes.guess_type(path)[0] or "application/octet-stream")

    def on_message(self, _, result):
        text = result.get_js_value().to_string()
        message = json.loads(text)
        self.log.append(message)
        self.send({"open": self.session} if message["type"] == "ready" else {"message": text})

    def send(self, command):
        self.core.stdin.write(json.dumps(command) + "\n"); self.core.stdin.flush()
        reply = json.loads(self.core.stdout.readline())
        if "error" in reply: self.errors.append(reply["error"])
        if "function" in reply:
            self.js("vermilion.%s(%s)" % (reply["function"], json.dumps(reply["argument"])), wait=False)

    def start(self, session, doc):
        self.session, self.doc = session, doc
        self.view.load_uri("vermilion-app://web/index.html")
        self.until(lambda: any(m["type"] == "rendered" for m in self.log), "排版")
        self.pump(.3)

    def pump(self, seconds):
        end = time.time() + seconds
        while time.time() < end:
            while Gtk.events_pending(): Gtk.main_iteration()
            time.sleep(.005)

    def until(self, check, what, limit=10):
        end = time.time() + limit
        while not check():
            if time.time() > end: raise AssertionError("等不到：" + what)
            self.pump(.02)

    def js(self, code, wait=True):
        box = []
        def done(view, result):
            try: box.append(json.loads(view.evaluate_javascript_finish(result).to_string()))
            except Exception as e: box.append(e)
        if not wait:
            self.view.evaluate_javascript(code, -1, None, None, None, None); return
        self.view.evaluate_javascript("JSON.stringify((() => { %s })() ?? null)" % code, -1, None, None, None, done)
        self.until(lambda: box, code[:80])
        if isinstance(box[0], Exception): raise box[0]
        return box[0]

    def rect(self, quote, nth=0):
        """某段文字在窗口里的首尾坐标。"""
        return self.js("""
            const w = document.createTreeWalker(document.getElementById('doc'), NodeFilter.SHOW_TEXT);
            const nodes = []; let all = '';
            for (let n = w.nextNode(); n; n = w.nextNode()) { nodes.push([n, all.length]); all += n.data; }
            let i = -1; for (let k = 0; k <= %d; k++) i = all.indexOf(%s, i + 1);
            if (i < 0) return null;
            const j = i + %d, r = document.createRange();
            const [n1, o1] = nodes.findLast(([, o]) => o <= i), [n2, o2] = nodes.findLast(([, o]) => o < j);
            r.setStart(n1, i - o1); r.setEnd(n2, j - o2);
            const y = r.getBoundingClientRect().top;
            if (y > innerHeight - 200 || y < 60) scrollBy(0, y - 300);
            const q = [...r.getClientRects()], a = q[0], b = q[q.length - 1];
            return [a.left, (a.top + a.bottom) / 2, b.right, (b.top + b.bottom) / 2];
            """ % (nth, json.dumps(quote), len(quote.encode("utf-16-le")) // 2))

    def x(self, *args):
        subprocess.run(["xdotool", *map(str, args)], check=True); self.pump(.06)

    def drag(self, start, end=None, nth=0):
        a = self.rect(start, nth); b = self.rect(end) if end else a
        if end: a = self.rect(start, nth)
        self.x("mousemove", int(a[0]) + 1, int(a[1])); self.x("mousedown", 1)
        self.x("mousemove", int((a[0] + b[2]) / 2), int((a[1] + b[3]) / 2)); self.x("mousemove", int(b[2]), int(b[3]))
        self.x("mouseup", 1); self.pump(.15)

    def click(self, selector):
        p = self.js("const r = [...document.querySelectorAll(%s)].pop().getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]" % json.dumps(selector))
        self.x("mousemove", int(p[0]), int(p[1])); self.x("click", 1); self.pump(.15)

    def type(self, text): self.x("type", "--delay", 15, text); self.pump(.1)

    def note(self, text):
        # 文档很大时，松开鼠标后工具条要等一会儿才出来。
        self.until(lambda: self.js("return !document.getElementById('tools').hidden"), "工具条")
        self.click("#tools [data-kind=comment]")
        self.until(lambda: self.js("return document.activeElement.matches('#composer textarea')"), "输入框")
        self.type(text)

    def commit(self): self.send({"messages": self.js("return vermilion.commit()")})

    def draft(self): return json.load(open("%s/home/sessions/%s/draft.json" % (WORK, self.session)))

    def shot(self, name):
        if not SHOTS: return
        os.makedirs(SHOTS, exist_ok=True); self.pump(.2)
        w = self.window.get_window()
        Gdk.pixbuf_get_from_window(w, 0, 0, w.get_width(), w.get_height()).savev("%s/%s.png" % (SHOTS, name), "png", [], [])

    def close(self):
        self.window.destroy(); self.core.stdin.close(); self.core.wait()


def begin(name, text=None, more=(), previous=None):
    path = os.path.join(WORK, name)
    if previous: pass
    elif text is None: shutil.copy(os.path.join(ROOT, "samples/示例报告.md"), path)
    else: open(path, "w").write(text)
    before = len(open(WORK + "/opened").readlines()) if os.path.exists(WORK + "/opened") else 0
    cli = subprocess.Popen([BIN + "/vermilion", "review", path, *more, "--note", "请重点看第三节", *(["--previous", previous] if previous else [])], env=ENV, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    while not os.path.exists(WORK + "/opened") or len(open(WORK + "/opened").readlines()) <= before: time.sleep(.02)
    return path, cli, open(WORK + "/opened").readlines()[-1].strip().rsplit("/", 1)[1]


def line_of(path, needle): return next(i for i, l in enumerate(open(path), 1) if needle in l)


def test_round_trip():
    """M1 的通过标准：命令行等着，批三处，点完成，终端打印正确的行号和文字。"""
    path, cli, session = begin("report.md")
    app = App(); app.start(session, path)
    app.shot("1-打开")

    app.drag("成本大约会下降")
    assert app.js("return !document.getElementById('tools').hidden"), "没有出现工具条"
    app.shot("2-选中")
    app.note("give numbers")
    app.until(lambda: app.js("return document.querySelector('#composer textarea').value") == "give numbers", "打完字")   # 机器忙时字到得晚
    app.shot("3-写批注")
    app.click("#composer .save")
    app.drag("一次迁完"); app.click("#tools [data-kind=replace]"); app.x("key", "ctrl+a"); app.type("big bang"); app.click("#composer .save")
    app.drag("new = {t.id: t.hash"); app.click("#tools [data-kind=delete]")
    app.until(lambda: len(app.js("return [...document.querySelectorAll('.card')].map(c => c.dataset.id)")) == 3, "三张卡片")
    app.x("mousemove", 5, 5)
    app.shot("4-三条批注")
    assert app.js("return [...document.querySelectorAll('.card')].map(c => c.dataset.id)") == ["a2", "a1", "a3"]
    assert cli.poll() is None, "命令行提前退出了"
    app.send({"finish": "changes_requested", "comment": "整体可以"})
    out = cli.communicate(timeout=5)[0]
    print(out)
    assert cli.returncode == 0
    assert "需要修改（3 条批注）" in out and "总体意见：整体可以" in out
    assert "[a2] 第 %d 行 · 替换\n原文：一次迁完\n替换为：big bang" % line_of(path, "一次迁完") in out
    assert "[a1] 第 %d 行 · 意见\n原文：成本大约会下降\n批注：give numbers" % line_of(path, "成本大约") in out
    assert "[a3] 第 %d 行 · 删除\n原文：new = {t.id: t.hash" % line_of(path, "new = ") in out
    assert not app.errors, app.errors
    app.close()


TRICKY = """---
a: 1
b: 2
---
# 标题

重复的句子。重复的句子。

重复的句子。

- 一级
  - 二级 **加粗** 文字
  - [ ] 任务项

  松散段落
> 引用里的话
> 第二行

| 左 | 右 |
|---|--:|
| 单元格 `code` | 42 |

中文 English 🎉 混排 *强调* 与 *italic*

<script>window.pwned = 1</script> [坏链接](javascript:alert(1)) <img src=x onerror="window.pwned=1">

```js
const a = 1;

const b = 2;
```

    缩进代码

![本地](pic.svg) ![外面](https://example.com/x.png) ![没有](../no.png)

第一行
接着第二行  
硬换行

见 report.md 和 https://example.com/page
"""


def test_line_numbers():
    """每个文字块的行号都和源码对得上。"""
    path, cli, session = begin("tricky.md", TRICKY)
    open(WORK + "/pic.svg", "w").write('<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20"><rect width="40" height="20"/></svg>')
    app = App(); app.start(session, path)
    r = [m for m in app.log if m["type"] == "rendered"][-1]
    units = r["text"].encode("utf-16-le")
    blocks = [(units[b["start"] * 2:b["end"] * 2].decode("utf-16-le"), b["startLine"], b["endLine"]) for b in r["blocks"]]
    for b in blocks: print("  ", b)
    lines = TRICKY.split("\n")
    def check(text, first, last=None):
        want = (lines.index(first) + 1, lines.index(last or first) + 1)
        assert (text, *want) in blocks, (text, want)
    assert blocks[0] == ("a: 1\nb: 2", 1, 4), blocks[0]
    check("标题", "# 标题")
    check("一级", "- 一级"); check("二级 加粗 文字", "  - 二级 **加粗** 文字"); check("任务项", "  - [ ] 任务项")
    check("松散段落", "  松散段落")
    check("引用里的话\n第二行", "> 引用里的话", "> 第二行")
    check("右", "| 左 | 右 |"); check("单元格 code", "| 单元格 `code` | 42 |"); check("42", "| 单元格 `code` | 42 |")
    check("中文 English 🎉 混排 强调 与 italic", "中文 English 🎉 混排 *强调* 与 *italic*")
    check("const a = 1;\n\nconst b = 2;", "```js", "```")
    check("第一行\n接着第二行\n硬换行", "第一行", "硬换行")
    assert app.js("return window.pwned ?? null") is None
    assert app.js("return document.querySelectorAll('#doc script, #doc [onerror], #doc a[href^=javascript]').length") == 0
    assert app.js("return [...document.querySelectorAll('#doc a')].map(a => a.dataset.href)") == ["https://example.com/page"]
    assert app.js("return document.querySelectorAll('em .cjk, em.cjk, .cjk em').length") == 1
    app.until(lambda: app.js("return document.querySelector('.image img')?.naturalWidth") == 40, "本地图片")
    texts = app.js("return [...document.querySelectorAll('.placeholder')].map(p => p.textContent)")
    assert texts == ["网络图片：外面（example.com） 加载", "图片打不开：没有"], texts
    assert app.js("return document.querySelector('td.right') !== null")
    app.shot("5-杂项")

    # 同一段里重复的句子，第二处；第二行代码
    app.drag("重复的句子", nth=1); app.note("second"); app.click("#composer .save")
    app.drag(" b "); app.note("code"); app.click("#composer .save")
    got = {i["annotation"]["body"]: i["annotation"] for i in app.draft()["items"]}
    assert got["second"]["prefix"].endswith("重复的句子。"), got["second"]
    assert got["code"]["startLine"] == got["code"]["endLine"] == lines.index("const b = 2;") + 1
    # 跨段落
    app.drag("重复的句子", "二级 "); app.note("cross"); app.click("#composer .save")
    cross = [i["annotation"] for i in app.draft()["items"] if i["annotation"]["body"] == "cross"][0]
    assert (cross["startLine"], cross["endLine"]) == (7, 12), cross
    assert not app.errors, app.errors
    app.close(); cli.terminate(); cli.wait()


def test_drafts_and_file_change():
    path, cli, session = begin("change.md")
    app = App(); app.start(session, path)
    app.drag("成本大约会下降"); app.note("keep me"); app.click("#composer .save")
    app.drag("历史工单"); app.note("half"); app.pump(.6)
    assert app.draft()["composing"]["item"]["annotation"]["body"] == "half", "没有边写边存"
    app.x("key", "Escape")
    app.until(lambda: len(app.draft()["items"]) == 2, "Esc 存草稿")
    assert app.draft()["items"][1]["isDraft"] and app.draft().get("composing") is None

    # 正在写的时候文件被改：写了一半的字留下，位置跟着走，改没了的那条进「原文已变」
    app.drag("费用不含"); app.note("typing")
    text = open(path).read().replace("## 一、背景", "## 新的一节\n\n插进来的一段。\n\n## 一、背景").replace("**成本大约会下降**", "**费用会减少**")
    open(path, "w").write(text)
    app.send({"poll": True})
    app.until(lambda: len(app.draft()["items"]) == 3 and app.draft()["items"][0]["annotation"]["orphaned"], "重新定位")
    items = {i["annotation"]["body"]: i for i in app.draft()["items"]}
    assert items["half"]["annotation"]["startLine"] == line_of(path, "历史工单")
    assert items["typing"]["isDraft"] and items["typing"]["annotation"]["startLine"] == line_of(path, "费用不含")
    app.pump(.3)
    assert app.js("return document.querySelector('.orphans')?.textContent") == "原文已变，找不到位置"
    app.js("scrollTo(0, 0)"); app.shot("6-原文已变")

    # 点划线激活卡片；编辑；移除；复制
    r = app.rect("历史工单"); app.x("mousemove", int(r[0]) + 10, int(r[1])); app.x("click", 1); app.pump(.1)
    assert app.js("return document.querySelector('.card.active .text')?.textContent") == "half"
    app.click(".card.active .actions button:first-child"); app.x("key", "End"); app.type(" done"); app.click("#composer .save")
    app.until(lambda: any(i["annotation"]["body"] == "half done" and not i["isDraft"] for i in app.draft()["items"]), "编辑")
    app.click(".card.active .actions button:last-child")
    app.until(lambda: len(app.draft()["items"]) == 2, "移除")
    app.drag("插进来的一段"); app.x("key", "ctrl+c"); app.pump(.2)
    clip = Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD).wait_for_text()
    assert clip == "插进来的一段", clip
    assert not app.errors, app.errors

    # 正在写时直接点完成
    app.drag("插进来的一段"); app.note("last")
    app.commit()
    assert app.draft()["items"][-1]["annotation"]["body"] == "last"
    app.close()
    cli.send_signal(2); assert cli.wait(5) == 130
    assert json.load(open("%s/home/sessions/%s/waiter.json" % (WORK, session)))["waiting"] is False


def test_like_claude_docs():
    """回车保存、⇧回车换行、方向键在卡片间走、长批注折叠、隐藏批注、⌘⌥M。"""
    path, cli, session = begin("keys.md")
    app = App(); app.start(session, path)
    app.drag("一次迁完"); app.note("one"); app.x("key", "shift+Return"); app.type("two"); app.x("key", "Return")
    app.until(lambda: app.js("return document.querySelector('.card .text')?.textContent") == "one\ntwo", "回车保存")
    app.drag("成本大约会下降"); app.js("vermilion.comment()")
    assert app.js("return document.querySelector('#composer') !== null"), "⌘⌥M 没有打开输入框"
    app.js("document.querySelector('#composer textarea').value = Array(30).fill('line').join('\\n')"); app.type("x"); app.x("key", "Return")
    app.until(lambda: len(app.js("return [...document.querySelectorAll('.card')]")) == 2, "第二条")
    assert app.js("return document.querySelectorAll('.card .more:not([hidden])').length") == 1
    tall = app.js("return document.querySelector('.card:has(.more:not([hidden]))').offsetHeight")
    app.shot("8-长批注")
    app.js("document.querySelector('.card').focus()"); app.x("key", "Down")
    assert app.js("return document.activeElement.dataset.id") == "a2"
    assert app.js("return document.querySelector('.card.active').offsetHeight") > tall, "激活后没有展开"
    app.x("key", "Up"); app.x("key", "Return"); app.pump(.1)
    assert app.js("return document.querySelector('#composer textarea').value") == "one\ntwo"
    app.type("!"); app.x("key", "Return")
    app.until(lambda: app.draft()["items"][0]["annotation"]["body"].endswith("!"), "键盘编辑")
    app.js("vermilion.toggleComments()")
    assert app.js("return document.querySelector('.card').offsetHeight + document.querySelectorAll('.mark').length") == 0
    app.js("vermilion.step(1)")
    assert app.js("return document.querySelector('.card').offsetHeight") > 0
    assert not app.errors, app.errors
    app.close(); cli.terminate(); cli.wait()


def test_edit():
    """直接改正文：存盘只动那一行，批注跟着走，撤销，格式，表格，文件冲突不丢字。"""
    source = open(os.path.join(ROOT, "samples/示例报告.md")).read()
    path, cli, session = begin("edit.md")
    os.chmod(path, 0o640)
    open(path, "w", newline="").write(source.replace("\n", "\r\n"))
    app = App(); app.start(session, path)
    read = lambda: open(path, newline="").read()
    def changed():
        old, new = source.split("\n"), read().split("\r\n")
        return [(i, b) for i, (a, b) in enumerate(zip(old, new), 1) if a != b] if len(old) == len(new) else (len(old), len(new))
    app.pump(1); assert changed() == [], "没改就写了文件"

    app.drag("成本大约会下降"); app.note("n"); app.click("#composer .save")
    r = app.rect("成本大约会下降"); app.x("mousemove", int(r[0]) + 1, int(r[1])); app.x("click", 1)
    app.x("key", "Home"); app.type("ABC ")
    app.until(lambda: "ABC " in read(), "存盘"); app.pump(.2)
    diff = changed(); print("  ", diff)
    assert len(diff) == 1 and diff[0][1].startswith("ABC ") and "\n" not in read().replace("\r\n", "")
    assert os.stat(path).st_mode & 0o777 == 0o640
    a = app.draft()["items"][0]["annotation"]
    assert a["quote"] == "成本大约会下降" and a["startLine"] == diff[0][0] and "ABC" in a["prefix"], a
    assert app.js("return [...document.querySelectorAll('.mark')].map(m => m.textContent).join('')") == "成本大约会下降"
    app.shot("10-编辑")

    for _ in range(4): app.x("key", "ctrl+z")
    app.until(lambda: changed() == [], "撤销")
    app.drag("历史工单"); app.shot("11-工具条"); app.click("#tools [data-mark=strong]")
    app.until(lambda: "**历史工单**" in read(), "加粗")
    r = app.rect("团队的要求"); app.x("mousemove", int(r[0]), int(r[1])); app.x("click", 1)   # 先取消选中
    app.drag("历史工单"); app.type("WORD");               # 选中后打字是改正文
    app.until(lambda: "**WORD**" in read(), "替换选中的字")
    assert len(app.draft()["items"]) == 1

    # 改完马上批注：没等自动存盘，位置也对
    app.drag("一次迁完"); app.type("XY"); app.x("key", "shift+Left", "shift+Left"); app.js("vermilion.comment()"); app.type("quick"); app.x("key", "Return")
    app.until(lambda: len(app.draft()["items"]) == 2, "改完就批注")
    a = [i["annotation"] for i in app.draft()["items"] if i["annotation"]["body"] == "quick"][0]
    assert a["quote"] == "XY" and a["startLine"] == line_of(path, "XY"), a
    assert not app.errors, app.errors

    # 用户打字时文件在别处被改：改的不是一处，两边都留下
    app.drag("WORD"); app.type("MINE")
    theirs = read().replace("一、背景", "一、别人改的"); open(path, "w", newline="").write(theirs)
    app.send({"poll": True})
    app.until(lambda: "MINE" in read(), "合并"); app.pump(.3)
    assert read() == theirs.replace("WORD", "MINE") and not app.errors, app.errors
    assert app.js("const t = document.getElementById('doc').textContent; return t.includes('别人改的') && t.includes('MINE')")

    # 改的是同一处：不覆盖，另存一份，再载入新内容
    app.drag("MINE"); app.type("AGAIN")
    theirs = read().replace("MINE", "THEIRS"); open(path, "w", newline="").write(theirs)
    app.send({"poll": True})
    app.until(lambda: app.errors, "冲突提示"); app.pump(.3)
    assert read() == theirs, "覆盖了别人的改动"
    kept = app.errors.pop().rsplit(" ", 1)[1]
    assert "AGAIN" in open(kept).read() and not app.errors
    assert app.js("return document.getElementById('doc').textContent.includes('THEIRS')")

    app.drag("别人改的"); app.type("END"); app.commit()     # 直接点完成也不丢
    assert "一、END" in read()
    app.send({"finish": "approved", "comment": ""})
    out = cli.communicate(timeout=5)[0]; print(out)
    assert "改" in out and not app.errors, app.errors
    app.close()


def test_edit_structure():
    """列表、标题、任务框、表格、代码、中文输入。"""
    path, cli, session = begin("s.md", "para\n\n- [ ] todo\n- two\n\n| a | b |\n|---|---|\n| c | dd |\n\n```js\nlet x\n```\n\nlast\n")
    app = App(); app.start(session, path)
    read = lambda: open(path).read()
    def at(text, key="End"):
        r = app.rect(text); app.x("mousemove", int(r[0]) + 2, int(r[1])); app.x("click", 1); app.x("key", key)
    app.click(".box")
    app.until(lambda: "- [x] todo" in read(), "勾任务框")
    at("two"); app.x("key", "Return"); app.type("three"); app.x("key", "Tab"); app.commit()
    assert "- two\n  - three\n" in read(), read()
    at("dd"); app.x("key", "Return"); app.x("key", "Tab"); app.type("e|f"); app.x("key", "Tab"); app.type("g"); app.commit()
    assert "| c | dd |\n| e\\|f | g |\n" in read(), read()
    at("let x"); app.x("key", "Return"); app.type("y"); app.commit()
    assert "```js\nlet x\ny\n```" in read(), read()
    at("last"); app.x("key", "Return"); app.type("## head"); app.x("key", "Return"); app.type("a*b_c"); app.commit()
    print(read())
    assert read().startswith("para\n\n- [x] todo\n- two\n") and "last\n\n## head\n\na*b_c\n" in read()
    # 工具条：标题、列表、链接、目录
    app.drag("para"); app.click("[data-menu=style]"); app.click("[data-block='2']")
    assert app.js("return document.getElementById('style').textContent") == "标题 2"
    app.click("[data-menu=link]")
    app.until(lambda: app.js("return document.activeElement.id") == "href", "链接输入框"); app.type("https://e.com/x"); app.shot("12-链接"); app.x("key", "Return")
    app.until(lambda: app.js("return document.querySelector('#doc a')?.dataset.href") == "https://e.com/x", "加上链接"); app.commit()
    assert read().startswith("## [para](https://e.com/x)\n"), read()
    app.drag("last"); app.click("[data-menu=list]"); app.shot("13-菜单"); app.click("[data-block=ordered_list]"); app.commit()
    assert "\n1. last\n" in read(), read()
    app.click("[data-menu=list]"); app.click("[data-block=bullet_list]"); app.commit(); assert "\n- last\n" in read(), read()
    app.click("[data-menu=list]"); app.click("[data-block=bullet_list]"); app.commit(); assert "\n\nlast\n" in read(), read()
    assert app.js("return [...document.querySelectorAll('#outline span')].map(s => s.textContent)") == ["para", "head"]
    # 从表格外拖到表格里再删，表格不能坏
    app.drag("three", "e|f"); app.x("key", "BackSpace"); app.commit()
    assert "|---|---|" in read() or "a | b" not in read(), read()
    assert not app.errors, app.errors
    app.close(); cli.terminate(); cli.wait()


def test_look():
    """和 Claude Docs 的截图对照用。"""
    path, cli, session = begin("look.md")
    app = App(width=1023); app.start(session, path)
    app.drag("成本大约会下降"); app.note("give numbers"); app.x("key", "Return")
    app.drag("费用不含"); app.note("right below the previous one"); app.x("key", "Return")
    app.drag("一次迁完"); app.click("#tools [data-kind=replace]"); app.type("big bang"); app.x("key", "Return")
    app.drag("超过 30 分钟的故障"); app.shot("20-对照")
    app.x("mousemove", 12, 430); app.pump(.2); app.shot("21-目录")
    app.drag("一条都不能丢"); app.note("w"); app.shot("22-写")
    app.view.get_settings(); Gtk.Settings.get_default().set_property("gtk-application-prefer-dark-theme", True); app.pump(.5); app.shot("23-深色")
    assert not app.errors, app.errors
    app.close(); cli.terminate(); cli.wait()


def test_watch_revision():
    """点完成后页面留着，文件一变就刷新、标出改动、不乱滚；再送审时原地接上。"""
    path, cli, session = begin("watch.md")
    app = App(); app.start(session, path)
    read = lambda: open(path).read()
    def write(text): open(path, "w").write(text); app.send({"poll": True}); app.pump(.4)
    shown = lambda: app.js("return document.getElementById('doc').textContent")
    app.drag("成本大约会下降"); app.note("give numbers"); app.x("key", "Return")
    app.until(lambda: app.draft()["items"] and not app.draft()["items"][0]["isDraft"], "保存批注")
    app.send({"finish": "changes_requested", "comment": ""}); app.pump(.4)
    assert "give numbers" in cli.communicate(timeout=5)[0]
    assert "客服系统迁移评估" in shown() and app.js("return document.querySelectorAll('.card').length") == 1
    app.shot("30-送回后")

    # 锁住：打字、批注都不行，但会说明原因
    r = app.rect("具体取决于用量"); app.x("mousemove", int(r[0]) + 5, int(r[1])); app.x("click", 1); app.x("key", "z"); app.pump(1)
    assert "zz" not in read() and app.js("return document.getElementById('news').textContent").startswith("正文锁住了")
    app.drag("具体取决于用量"); assert app.js("return document.getElementById('tools').hidden")
    assert app.js("return document.querySelectorAll('.actions button').length") == 0

    # 对方在上面插一段、改一句：正在看的地方不动，改动标出来
    r = app.rect("具体取决于用量")
    before = app.js("return [...document.querySelectorAll('#doc p')].find(p => p.textContent.startsWith('采用新方案后')).getBoundingClientRect().top")
    write(read().replace("## 一、背景", "## 新的一节\n\n插进来的一段。\n\n## 一、背景"))
    after = app.js("return [...document.querySelectorAll('#doc p')].find(p => p.textContent.startsWith('采用新方案后')).getBoundingClientRect().top")
    assert abs(after - before) < 2, (before, after)
    assert app.js("return document.getElementById('news').textContent") == "↑ 上面刚改了 2 处"
    app.shot("31-上面改了")
    write(read().replace("**成本大约会下降**", "**成本会下降约 21%**").replace("> 费用不含一次性的迁移工时。\n\n", ""))
    assert app.js("return [...document.querySelectorAll('.added')].map(e => e.textContent).join('')") == "约 21%"
    assert app.js("return document.querySelectorAll('.gone').length") == 1 and app.js("return document.querySelector('.cut-here').title") == "删掉了：大约"
    assert app.js("return document.querySelectorAll('.changed').length") == 3
    assert app.js("return document.querySelector('.card .done').textContent") == "原文已改"
    app.shot("32-改动标记")
    # 改动的竖线都在正文最左边，列表和引用里也一样
    text = read(); write(text + "\n- 甲\n  1. 乙\n\n- [ ] 丙\n\n> - 丁\n")
    bars = app.js("""const left = document.getElementById('doc').getBoundingClientRect().left;
        return [...document.querySelectorAll('li .changed')].map(e => Math.round(e.getBoundingClientRect().left + parseFloat(getComputedStyle(e, '::after').left) - left))""")
    assert bars == [-12] * 4, bars
    write(text)
    app.js("scrollTo(0, 0)"); app.pump(.2)
    write(read().replace("一次迁完", "一次全部迁完"))
    app.click("#news"); app.pump(2)
    top = app.js("return document.querySelector('.fresh').getBoundingClientRect().top"); assert 0 < top < 860, top

    # 自己改：解锁后能打字，不能批注
    app.send({"unlock": True}); app.pump(.4)
    app.drag("一次全部迁完"); assert app.js("return document.querySelector('#tools [data-kind=comment]').offsetWidth") == 0
    app.type("MINE"); app.shot("35-自己改"); app.pump(1.2); assert "MINE" in read(), read()

    # 对方再次送审：同一个页面，位置不变，改动还标着，批注重新开始
    path, cli, session = begin("watch.md", previous=session)
    y = app.js("return scrollY"); app.session = session; app.send({"open": session}); app.pump(.5)
    assert abs(app.js("return scrollY") - y) < 2
    # 只剩上一轮的那条，这一轮还没有批注
    assert app.js("return [...document.querySelectorAll('.card')].map(c => c.className)") == ["card earlier"]
    assert app.js("return document.querySelectorAll('.changed').length") >= 3
    app.drag("具体取决于用量"); app.note("second"); app.x("key", "Return")
    app.until(lambda: len(app.draft()["items"]) == 1, "第二轮批注"); app.shot("33-第二轮")
    app.send({"finish": "approved", "comment": ""}); assert "通过" in cli.communicate(timeout=5)[0]
    assert not app.errors, app.errors
    app.close()


def test_several_files():
    """一次审两份：来回切换，批注和位置都在，一起送回。"""
    other = os.path.join(WORK, "second.md"); open(other, "w").write("# second\n\n" + "\n\n".join("para %d" % i for i in range(60)) + "\n")
    path, cli, session = begin("first.md", more=[other])
    app = App(); app.start(session, path)
    app.drag("成本大约会下降"); app.note("one"); app.x("key", "Return"); app.pump(.3)
    y = app.js("return scrollY"); assert y > 0
    app.commit(); app.send({"file": 1}); app.pump(.4)
    assert app.js("return [scrollY, document.querySelectorAll('.card').length]") == [0, 0]
    app.drag("para 3"); app.note("two"); app.x("key", "Return"); app.pump(.2)
    app.commit(); app.send({"file": 0}); app.pump(.4)
    assert app.js("return scrollY") == y and app.js("return document.querySelector('.card .text').textContent") == "one"
    app.send({"finish": "changes_requested", "comment": ""})
    out = cli.communicate(timeout=5)[0]; print(out)
    assert "== 文件 2/2：" + other in out and "[a1] 第 30 行" in out and "[b1] 第 9 行" in out
    assert not app.errors, app.errors
    app.close()


class Agent:
    """代替 Claude Code：起一个真的 vermilion mcp，走一样的协议。"""
    def __init__(self, *paths):
        self.server = subprocess.Popen([BIN + "/vermilion", "mcp"], env=ENV, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1)
        self.lines, self.number = queue.Queue(), 0
        threading.Thread(target=lambda: [self.lines.put(json.loads(l)) for l in self.server.stdout], daemon=True).start()
        self.request("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "claude-code", "version": "1"}})
        self.lines.get(timeout=5)
        self.server.stdin.write('{"jsonrpc":"2.0","method":"notifications/initialized"}\n')
        before = len(open(WORK + "/opened").readlines()) if os.path.exists(WORK + "/opened") else 0
        self.call("request_review", {"paths": list(paths)})
        while not os.path.exists(WORK + "/opened") or len(open(WORK + "/opened").readlines()) <= before: time.sleep(.02)
        self.session = open(WORK + "/opened").readlines()[-1].strip().rsplit("/", 1)[1]

    def request(self, method, params):
        self.number += 1
        self.server.stdin.write(json.dumps({"jsonrpc": "2.0", "id": self.number, "method": method, "params": params}) + "\n")

    def call(self, tool, arguments): self.request("tools/call", {"name": tool, "arguments": arguments})

    def reply(self, *replies):
        """回应几条，接着等下一条。"""
        self.call("reply_and_wait", {"session_id": self.session, "replies": [dict(annotation_id=i, status=s, message=m) for i, s, m in replies]})

    def receive(self, app):
        """等到下一批批注，返回工具给出的文字。"""
        box = []
        def arrived():
            while not self.lines.empty():
                message = self.lines.get()
                if message.get("id") == self.number: box.append(message["result"]["content"][0]["text"])
            return box
        app.until(arrived, "批注送到"); app.send({"poll": True}); app.pump(.3)
        return box[0]

    def close(self): self.server.stdin.close(); self.server.wait(5)


def test_live():
    """写完就送，对方改一条回一条；来回说几句；正在写、正在打字都不打断。"""
    path = os.path.join(WORK, "live.md"); shutil.copy(os.path.join(ROOT, "samples/示例报告.md"), path)
    read = lambda: open(path).read()
    ai = Agent(path); app = App(); app.start(ai.session, path)
    poll = lambda wait=.4: (app.send({"poll": True}), app.pump(wait))
    states = lambda: app.js("return [...document.querySelectorAll('.card')].map(c => c.querySelector('.state')?.textContent ?? '')")
    def write(old, new): text = read(); assert old in text, old; open(path, "w").write(text.replace(old, new))
    app.drag("成本大约会下降"); app.note("give numbers"); app.x("key", "Return")
    got = ai.receive(app); assert "[a1]" in got and "批注：give numbers" in got, got
    assert states() == ["Claude Code 正在处理"], states()
    assert app.js("return document.querySelectorAll('.card .state.working .dots i').length") == 3
    assert app.js("return [...document.querySelectorAll('.card .actions button')].map(b => b.textContent)") == ["回复"]
    app.shot("40-正在处理")

    # 正在处理的那一段锁住，别的段落照样能改
    r = app.rect("成本大约会下降"); app.x("mousemove", int(r[0]) + 5, int(r[1])); app.x("click", 1); app.x("key", "z"); app.pump(1)
    assert "z成本" not in read() and "成z本" not in read() and app.js("return document.getElementById('news').textContent") == "Claude Code 正在处理这一段，等它改完再动"

    # 用户写着第二条，对方改好第一条：输入框、焦点和写了一半的字都在
    app.drag("一次迁完"); app.note("why ")
    write("**成本大约会下降**", "**成本会下降约 21%**"); write("## 一、背景", "新加的一段。\n\n## 一、背景")
    ai.reply(("a1", "done", "按去年用量算的，约 21%。")); app.pump(.6); poll()
    app.type("now")
    assert app.js("return document.querySelector('#composer textarea').value") == "why now"
    assert app.js("return document.querySelector('.mark.active').textContent") == "一次迁完"
    card = app.js("return document.querySelector('.card').textContent"); assert "按去年用量算的" in card and "已改" in card and "原文已改" in card, card
    app.shot("41-边写边改")
    app.x("key", "Return"); got = ai.receive(app)
    assert "[a2] 第 %d 行" % line_of(path, "一次迁完") in got and "why now" in got, got

    # 用户在别处打字，对方同时存盘：两边都留下，光标不跳
    r = app.rect("历史工单"); app.x("mousemove", int(r[0]) + 1, int(r[1])); app.x("click", 1); app.type("AB")
    write("一次迁完", "分两批迁完"); poll(.1); app.type("CD"); app.pump(.5); poll(); app.type("EF"); app.pump(1.3); poll()
    assert "ABCDEF历史工单" in read() and "分两批迁完" in read(), read()
    assert "ABCDEF历史" in app.js("return document.getElementById('doc').textContent") and "分两批迁完" in app.js("return document.getElementById('doc').textContent")
    assert not any("ABCDEF" in t for t in app.js("return [...document.querySelectorAll('.added')].map(e => e.textContent)")), "自己改的不该标绿"

    # 对方反问，用户接着说；没发出的回复会留着
    ai.reply(("a2", "question", "两批之间隔多久？")); app.pump(.6); poll(); assert app.js("return document.querySelector('.answer').textContent") == "回答"
    app.click(".answer"); app.type("two "); app.shot("42-回复"); app.click("h1")
    assert app.js("return document.getElementById('composer')") is None and app.log[-1] == {"type": "unsaid", "count": 1}, app.log[-1]
    app.click(".answer"); app.type("weeks"); app.x("key", "Return")
    got = ai.receive(app); assert "接着这条往下说" in got and "批注：two weeks" in got, got
    assert app.log[-1] == {"type": "unsaid", "count": 0}
    ai.reply(("a2", "done", "写进去了。")); app.pump(.6); poll()

    # 攒着：写好先不送，点了送出才一起到；没被取走的能收回
    app.send({"hold": True})
    for quote, note in (("历史工单", "one"), ("费用不含", "two")): app.drag(quote); app.note(note); app.x("key", "Return"); app.pump(.2)
    assert states().count("还没送出") == 2, states()
    app.send({"send": "shorter please"}); got = ai.receive(app)
    assert "新批注 3 条" in got and "总体意见" in got and "[a3]" in got and "[a4]" in got, got
    assert app.js("return document.querySelector('.card .label').textContent") == "对整篇的意见"
    app.js("scrollTo(0, 0)"); app.shot("43-整篇意见")
    app.drag("具体取决于用量"); app.note("oops"); app.x("key", "Return"); app.send({"send": ""}); app.pump(.2)
    assert "已送出，排队中" in states(), states()
    app.js("[...document.querySelectorAll('.card')].find(c => c.textContent.includes('oops')).querySelector('.actions button:last-child').click()")
    app.until(lambda: len(app.draft()["items"]) == 4, "收回")
    app.commit(); app.send({"finish": "approved", "comment": ""}); app.pump(.4)
    ai.reply(("a3", "done", "好")); assert "审阅结束：通过" in ai.receive(app)
    assert not app.errors, app.errors
    app.close(); ai.close()


def test_live_files():
    """一次交三份：批完送出一份、通过一份，其余照样能批。"""
    paths = [os.path.join(WORK, "part%d.md" % i) for i in range(3)]
    for i, p in enumerate(paths): open(p, "w").write("# file %d\n\nhello part %d here\n\nlast line\n" % (i, i))
    ai = Agent(*paths); app = App(); app.start(ai.session, paths[0]); app.send({"hold": True})
    def show(file): app.commit(); app.send({"file": file}); app.pump(.4)
    app.drag("hello part 0"); app.note("one"); app.x("key", "Return"); app.pump(.2)
    show(1); app.drag("hello part 1"); app.note("two"); app.x("key", "Return"); app.pump(.2)
    show(0); app.send({"send": ""}); got = ai.receive(app); assert "one" in got and "two" not in got, got
    ai.reply(("a1", "done", "ok")); app.pump(.6); app.send({"approve": 0}); app.pump(.4)
    # 通过以后正文锁住，工具条只剩批注那几个
    app.drag("last line"); app.x("key", "z")
    assert app.js("return document.getElementById('news').textContent").startswith("这份已经通过")
    assert open(paths[0]).read().endswith("last line\n")
    shown = app.js("return [...document.querySelectorAll('#tools > button')].filter(b => b.offsetWidth).map(b => b.dataset.kind).join()")
    assert shown == "replace,delete,comment", shown
    app.shot("44-通过一份")
    show(1); app.send({"send": ""}); got = ai.receive(app); assert "two" in got and "已经通过这几份" in got and paths[0] in got, got
    show(2); app.drag("hello part 2"); app.note("three"); app.x("key", "Return"); app.send({"send": ""})
    ai.reply(("b1", "done", "ok")); assert "three" in ai.receive(app); ai.reply(("c1", "done", "ok")); app.pump(.6)
    app.send({"approve": 1}); app.send({"approve": 2}); app.pump(1)
    # 全部通过以后对方还在等。再写一条，这份就改回没通过，正文也能改了
    app.send({"hold": False}); app.drag("last line"); app.note("four"); app.x("key", "Return"); app.pump(.3)
    got = ai.receive(app); assert "four" in got and paths[2] not in got.split("不要再改：")[1].split("\n")[0], got
    ai.reply(("c2", "done", "ok")); app.pump(.6)
    assert app.js("return !document.body.hasAttribute('data-approved') && document.querySelector('.ProseMirror').isContentEditable")
    app.shot("45-通过后补意见")
    app.send({"approve": 2}); app.pump(.4); app.send({"end": True}); assert "审阅结束：通过" in ai.receive(app)
    assert not app.errors, app.errors
    app.close(); ai.close()


def test_width():
    """正文宽度可选：各档的宽度、批注栏、换宽度后还停在原来那一段。"""
    path, cli, session = begin("width.md")
    app = App(width=1600); app.start(session, path)
    doc = lambda: app.js("return Math.round(document.getElementById('doc').getBoundingClientRect().width)")
    overflow = lambda: app.js("return document.documentElement.scrollWidth - innerWidth")
    pick = lambda name: (app.js("vermilion.setWidth('%s')" % name), app.pump(.1))
    assert doc() == 626
    for name, width in [("medium", 780), ("wide", 960), ("standard", 626)]:
        pick(name); assert doc() == width and overflow() <= 0, (name, doc())
    pick("fit"); app.shot("30-自适应")
    full = app.js("return document.body.clientWidth") - 64 - 24
    assert doc() == full - 45 - 282 and overflow() <= 0, doc()
    app.drag("成本大约会下降"); app.note("n"); app.x("key", "Return")
    gap = app.js("return document.querySelector('.card').getBoundingClientRect().top - document.querySelector('.mark').getBoundingClientRect().top")
    assert abs(gap) < 30, gap
    app.js("vermilion.toggleComments()"); assert doc() == full, doc()
    app.js("vermilion.toggleComments()"); assert doc() == full - 45 - 282, doc()
    # 换宽度后，视口最上面那一块不动
    top = """const b = [...document.querySelectorAll('#doc .ProseMirror > *')];
        const i = %s; return [i, b[i].getBoundingClientRect().top]"""
    app.js("scrollTo(0, 500)"); app.pump(.1)
    i, before = app.js(top % "b.findIndex((n) => n.getBoundingClientRect().bottom > 0)")
    pick("standard"); after = app.js(top % i)[1]
    assert app.js("return scrollY") > 0 and abs(after - before) < 30, (before, after)
    assert not app.errors, app.errors
    app.close()
    app = App(width=700); app.start(session, path); pick("fit")
    assert doc() == app.js("return document.body.clientWidth") - 64 - 48 and overflow() <= 0, doc()
    app.close(); cli.terminate(); cli.wait()


def test_text():
    """字体和字号可选：正文、标题、代码按比例变，默认的样子不变，换了还停在原来那一段。"""
    path, cli, session = begin("text.md")
    app = App(); app.start(session, path)
    css = lambda selector, name: app.js("return getComputedStyle(document.querySelector('%s')).%s" % (selector, name))
    pick = lambda font, size: (app.js("vermilion.setText('%s', %d)" % (font, size)), app.pump(.1))
    sizes = lambda: [css(s, "fontSize") for s in ["#doc p", "#doc h1", "#doc h2", "#doc pre", "#doc table"]]
    before = sizes(), css("#doc p", "lineHeight"), app.js("return document.getElementById('doc').offsetHeight")
    assert before[:2] == (["16px", "32px", "22px", "14px", "15px"], "24px"), before
    pick("sans", 16); assert (sizes(), css("#doc p", "lineHeight"), app.js("return document.getElementById('doc').offsetHeight")) == before
    app.drag("成本大约会下降"); app.note("n"); app.x("key", "Return")
    card, margin = css(".card", "fontSize"), css("#margin", "width")
    top = """const b = [...document.querySelectorAll('#doc .ProseMirror > *')];
        const i = %s; return [i, b[i].getBoundingClientRect().top]"""
    app.js("scrollTo(0, 500)"); app.pump(.1)
    i, was = app.js(top % "b.findIndex((n) => n.getBoundingClientRect().bottom > 0)")
    pick("serif", 21); now = app.js(top % i)[1]
    assert app.js("return scrollY") > 0 and abs(now - was) < 30, (was, now)
    assert sizes() == ["21px", "42px", "28.875px", "18.375px", "19.6875px"], sizes()
    assert "Songti SC" in css("#doc p", "fontFamily") and "Songti SC" not in css("#doc pre", "fontFamily") + css(".card", "fontFamily")
    assert (css(".card", "fontSize"), css("#margin", "width")) == (card, margin)
    gap = app.js("return document.querySelector('.card').getBoundingClientRect().top - document.querySelector('.mark').getBoundingClientRect().top")
    assert abs(gap) < 30 and app.js("return document.documentElement.scrollWidth - innerWidth") <= 0, gap
    app.js("scrollTo(0, 0)"); app.shot("31-宋体大字")
    assert not app.errors, app.errors
    app.close(); cli.terminate(); cli.wait()
    # 改动竖线在大字号的列表里也要和正文左边对齐
    path, cli, session = begin("text-list.md", "- 甲\n  - 乙\n\n> 丙\n")
    app = App(); app.start(session, path); app.js("vermilion.setText('sans', 21)")
    app.commit(); app.send({"finish": "changes_requested", "comment": "x"}); cli.wait(10)
    open(path, "w").write("- 甲一\n  - 乙一\n\n> 丙一\n"); app.send({"poll": True}); app.pump(.4)
    bars = app.js("""const left = document.getElementById('doc').getBoundingClientRect().left;
        return [...document.querySelectorAll('.changed')].map((n) => Math.round(n.getBoundingClientRect().left + parseFloat(getComputedStyle(n, '::after').left) - left))""")
    assert bars == [-12, -12, -12], bars
    app.shot("32-大字号竖线"); app.close()
    path, cli, session = begin("text.json", '{\n  "a": 1\n}\n')
    app = App(); app.start(session, path)
    look = lambda: app.js("const s = getComputedStyle(document.querySelector('.line')); return [s.fontSize, s.lineHeight, s.fontFamily]")
    small = look(); assert small[:2] == ["13px", "20px"], small
    app.js("vermilion.setText('serif', 21)"); big = look()
    assert big[0] == "17.0625px" and big[2] == small[2], big
    assert not app.errors, app.errors
    app.close(); cli.terminate(); cli.wait()


def test_fold_and_copy_cards():
    """长批注和长回应能收起、展开，点过的一直记着；卡片里的字能选中复制，对方改文件、自己写回复都不打断。"""
    path = os.path.join(WORK, "fold.md"); shutil.copy(os.path.join(ROOT, "samples/示例报告.md"), path)
    ai = Agent(path); app = App(); app.start(ai.session, path)
    clipboard = Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)
    def copy(): clipboard.set_text("旧", -1); app.x("key", "ctrl+c"); app.pump(.2); return clipboard.wait_for_text()
    def go(x, y): app.x("mousemove", int(x), int(y))
    toggle = lambda i="a1": app.js("const b = document.querySelector('.card[data-id=%s] .more'); return b.hidden ? null : b.title" % i)
    height = lambda i="a1": app.js("return document.querySelector('.card[data-id=%s]').offsetHeight" % i)
    box = lambda s: app.js("const r = document.querySelector(%s).getBoundingClientRect(); return [r.left, r.top, r.right, r.bottom]" % json.dumps(s))
    app.drag("一次迁完"); app.note("short"); app.x("key", "Return"); ai.receive(app)
    ai.reply(("a1", "done", "\n".join("第 %d 行，说明为什么这样改。" % i for i in range(1, 31)))); app.pump(.6); app.send({"poll": True}); app.pump(.3)
    app.drag("成本大约会下降"); app.note("second"); app.x("key", "Return"); ai.receive(app)
    assert toggle("a2") is None, "短的不该有展开"

    # 没选中时收起，点「展开」不用先选中；选了别的卡片也不会自己收回去
    app.js("vermilion.step(1)"); app.js("document.querySelector('.card[data-id=a2]').click()"); app.pump(.2)
    folded = height(); assert toggle() == "展开" and folded < 300, (toggle(), folded)
    app.shot("50-收起")
    app.click(".card[data-id=a1] .more"); assert toggle() == "收起" and height() > folded + 400
    app.shot("51-展开")
    app.js("document.querySelector('.card[data-id=a2]').click()"); assert toggle() == "收起"
    # 选中的卡片也能收起，再点它还是收起的
    app.js("document.querySelector('.card[data-id=a1]').click()"); app.click(".card[data-id=a1] .more")
    assert toggle() == "展开" and height() == folded
    app.js("document.querySelector('.card[data-id=a1]').click()"); assert toggle() == "展开"

    # 拖着选字：拖出卡片左边也只选到卡片里的字；选完不触发别的
    said = box(".card[data-id=a1] .said")
    go(said[0] + 1, said[1] + 10); app.x("mousedown", 1); go(said[0] + 60, said[1] + 30); go(said[0] - 150, said[1] + 50); go(said[0] - 151, said[1] + 50); app.x("mouseup", 1); app.pump(.2)
    app.shot("52-选字")
    assert copy() == "第 1 行，说明为什么这样改。\n第 2 行，说明为什么这样改。", clipboard.wait_for_text()
    assert app.js("return document.getElementById('tools').hidden")
    # 从批注拖到回应，中间的名字和时间不带上
    text = box(".card[data-id=a1] .text")
    go(text[0] + 1, text[1] + 10); app.x("mousedown", 1); go(text[0] + 40, text[1] + 12); go(said[2] - 5, said[1] + 10); go(said[2] - 6, said[1] + 10); app.x("mouseup", 1); app.pump(.2)
    got = copy(); assert got.split() == ["short", "第", "1", "行，说明为什么这样改。"], got
    # 对方这时改了文件，卡片重画，选中的还在
    text = open(path).read(); open(path, "w").write(text.replace("## 一、背景", "新的一段。\n\n## 一、背景")); app.send({"poll": True}); app.pump(.5)
    assert "新的一段" in app.js("return document.getElementById('doc').textContent") and copy() == got, clipboard.wait_for_text()
    # 拖到一半卡片重画，接着拖还能选
    said = box(".card[data-id=a1] .said"); go(said[0] + 1, said[1] + 10); app.x("mousedown", 1); go(said[0] + 60, said[1] + 12)
    ai.reply(("a2", "done", "ok")); app.pump(.4); app.send({"poll": True}); app.pump(.3); assert "ok" in app.js("return document.querySelector('.card[data-id=a2]').textContent")
    go(said[2] - 5, said[1] + 30); go(said[2] - 6, said[1] + 30); app.x("mouseup", 1); app.pump(.2)
    assert copy() == "第 1 行，说明为什么这样改。\n第 2 行，说明为什么这样改。", clipboard.wait_for_text()
    # 点一下字，选中的取消，⌘A 只选这张卡片
    app.click(".card[data-id=a2] .text"); assert app.js("return getSelection().isCollapsed") and app.js("return document.querySelector('.card.active').dataset.id") == "a2"
    app.x("key", "ctrl+a"); assert copy().split() == ["second", "ok"], clipboard.wait_for_text()

    # 正在写回复时，展开和选字都不关掉输入框
    app.js("[...document.querySelectorAll('.card[data-id=a1] .actions button')].find(b => b.textContent === '回复').click()"); app.type("half")
    app.click(".card[data-id=a1] .more"); assert toggle() == "收起"
    said = box(".card[data-id=a1] .said"); go(said[0] + 1, said[1] + 10); app.x("click", "--repeat", 3, "--delay", 60, 1); app.pump(.2)
    assert copy() == "第 1 行，说明为什么这样改。" and app.js("return document.querySelector('#composer textarea').value") == "half"
    # 从很长的卡片底下收起，卡片还在眼前
    app.js("document.querySelector('.card[data-id=a1] .said').textContent += '\\n行'.repeat(80); dispatchEvent(new Event('resize')); scrollBy(0, 900)"); app.pump(.3)
    more = box(".card[data-id=a1] .more"); assert 0 < more[1] and more[3] <= 861, more
    app.shot("53-很长时收起贴底")
    app.click(".card[data-id=a1] .more"); top = box(".card[data-id=a1]")[1]; assert 0 <= top < 860, top
    assert not app.errors, app.errors
    app.close(); ai.close()


def test_narrow():
    path, cli, session = begin("narrow.md")
    app = App(width=700); app.start(session, path)
    app.drag("成本大约会下降"); app.note("note"); app.shot("7-窄窗口"); app.click("#composer .save")
    r = app.rect("成本大约会下降"); app.x("mousemove", int(r[0]) + 10, int(r[1])); app.x("click", 1); app.pump(.2)
    box = app.js("const r = document.querySelector('.card.active').getBoundingClientRect(); return [r.top, r.left, r.right]")
    app.shot("9-窄窗口记号")
    app.click(".pin"); assert app.js("return document.querySelector('.card.active')") is None
    app.click(".pin"); assert app.js("return document.querySelector('.card.active') !== null")
    assert 0 < box[0] - r[1] < 60 and box[1] >= 0 and box[2] <= 700, (box, r)
    assert not app.errors, app.errors
    app.close(); cli.terminate(); cli.wait()


COPY = """# 标题

有 **加粗**、[链接](https://example.com)、[内链](#a) 和 ![图](a.png)
second line
third line

3. 甲
4. 乙
   - 子项
5. 丙

- [x] 做完
- [ ] 没做

| 名 | 数 | 注 |
| --- | ---: | --- |
| a1 | b1 | c1 |
| a2 | b2 | c2 |

```python
x = 1
```

终点
"""

def test_copy():
    path, cli, session = begin("copy.md", COPY)
    app = App(); app.start(session, path)
    clipboard = Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)
    def copy(start, end=None):
        clipboard.set_text("旧", -1)
        r = app.rect("终点"); app.x("mousemove", int(r[2]) + 40, int(r[1])); app.x("click", 1)   # 先取消上次的选中
        app.drag(start, end); app.x("key", "ctrl+c"); app.pump(.2)
        html = clipboard.wait_for_contents(Gdk.Atom.intern("text/html", False)).get_data().decode()
        return clipboard.wait_for_text(), html
    # 批注的划线不带出去
    app.drag("加粗"); app.note("x"); app.click("#composer .save")
    text, html = copy("加粗")
    assert text == "加粗" and html.startswith("<span") and "<strong>加粗</strong>" in html and "mark" not in html, html
    # 表格：一格里的字只是字，跨格的补成完整的行
    text, html = copy("b1"); assert text == "b1" and "<t" not in html, html
    text, html = copy("b1", "a2"); assert text == "\tb1\tc1\na2\t\t" and "<table" in html, (text, html)
    # 列表从中间选起，编号接着原来的
    text, html = copy("乙", "丙"); assert text == "4. 乙\n   - 子项\n5. 丙" and 'start="4"' in html, (text, html)
    # 全文
    text, html = copy("标题", "终点")
    assert text == ("标题\n\n有 加粗、链接、内链 和 图 second line third line\n\n3. 甲\n4. 乙\n   - 子项\n5. 丙\n\n☑ 做完\n☐ 没做\n\n"
                    "名\t数\t注\na1\tb1\tc1\na2\tb2\tc2\n\nx = 1\n\n终点"), text
    for part in ("<h1", 'href="https://example.com', "border: 1px solid", "[图片：图]", "☑", "<pre"): assert part in html, (part, html)
    for part in ("按住", "mark", "contenteditable", '<a href="#a"', "<img"): assert part not in html, (part, html)
    # 粘回 Vermilion，格式不丢
    app.x("key", "ctrl+v"); app.pump(.2); app.type("z")
    want = COPY.replace(" 和 ![图](a.png)\nsecond line\nthird", " 和 ![图](a.png) second line third").replace("终点", "终点z")
    app.until(lambda: open(path).read() == want, "粘贴后存盘")
    assert not app.errors, app.errors
    app.close(); cli.terminate(); cli.wait()


FLOW = "flowchart LR\n  A[写初稿] --> B{要改吗}\n  B -->|是| C[逐条批注]\n  C --> A\n  B -->|否| D((定稿))"
DIAGRAMS = f"""# 流程图

开头一段

```mermaid
{FLOW}
```

中间一段

```mermaid
sequenceDiagram
  participant U as 用户
  participant Z as Vermilion
  U->>Z: 批注
  Z-->>U: 结果
```

```mermaid
flowchart LR
  A --> B[[
```

终点
"""

def test_diagram():
    path, cli, session = begin("diagram.md", DIAGRAMS)
    app = App(); app.start(session, path)
    app.until(lambda: app.js("return document.querySelectorAll('.diagram.drawn').length") == 2, "画图")
    app.pump(.3); app.shot("diagram")
    state = lambda: app.js("return [...document.querySelectorAll('.diagram')].map((d) => [d.querySelector('pre').offsetHeight > 20, d.querySelector('img')?.naturalWidth > 100])")
    assert state() == [[False, True], [False, True], [True, False]], state()   # 画不出来的照样显示源码
    assert "第 2 行" in app.js("return document.querySelector('.diagram .placeholder:not([hidden])').textContent")
    clipboard = Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)
    first = "h1 + p + .diagram .picture"
    def copied():
        clipboard.set_text("旧", -1); app.x("key", "ctrl+c"); app.pump(.2)
        return clipboard.wait_for_text(), clipboard.wait_for_contents(Gdk.Atom.intern("text/html", False)).get_data().decode()
    # 点图选中整张，复制出去是图片，纯文本处是源码
    app.click(first); app.shot("diagram-picked")
    text, html = copied()
    assert text == FLOW and html.count("data:image/png;base64,") == 1 and "<pre" not in html, (text, html[:300])
    # 批注落在图的源码上，再点图就打开那一条
    app.click(first); app.note("x"); app.shot("diagram-note"); app.click("#composer .save")
    mark = app.draft()["items"][0]["annotation"]
    assert mark["quote"] == FLOW and mark["startLine"] == 6, mark
    app.click("h1"); assert app.js("return document.querySelectorAll('.card.active').length") == 0
    app.click(first); assert app.js("return document.querySelectorAll('.card.active').length") == 1
    app.shot("diagram-marked")
    # 从上文拖到下文，图夹在中间
    app.click("h1"); app.drag("开头一段", "中间一段")
    text, html = copied()
    assert text == f"开头一段\n\n{FLOW}\n\n中间一段" and html.count("<img") == 1, (text, html[:300])
    # 看源码、改源码，图跟着变；只选源码里的几个字时，复制的是字
    app.js("document.querySelector('.toggle').click()"); assert state()[0] == [True, True]
    app.click("h1"); app.drag("写初稿"); app.shot("diagram-source"); text, html = copied(); assert text == "写初稿" and "<img" not in html, html
    before = app.js("return document.querySelector('.picture img').src"); app.click("h1"); app.drag("写初稿"); app.type("draft")
    app.until(lambda: app.js("return document.querySelector('.picture img').src") != before, "重画")
    app.until(lambda: "A[draft]" in open(path).read(), "存盘")
    # 粘回 Vermilion 还是一张图
    app.js("document.querySelector('.toggle').click()"); app.click("h1"); app.click(first); copied()
    r = app.rect("终点"); app.x("mousemove", int(r[2]) + 40, int(r[1])); app.x("click", 1); app.x("key", "ctrl+v")
    app.until(lambda: open(path).read().count("A[draft]") == 2 and open(path).read().count("```mermaid") == 4, "粘贴后存盘")
    assert not app.errors, app.errors
    app.close(); cli.terminate(); cli.wait()


def test_one_megabyte():
    sample = open(os.path.join(ROOT, "samples/示例报告.md")).read().split("---\n", 2)[2]
    count = 1024 * 1024 // len(sample.encode()) + 1
    path, cli, session = begin("big.md", "".join(sample.replace("采用新方案后", "第%d组采用新方案后" % i) for i in range(count)))
    app = App(); began = time.time(); app.start(session, path)
    opened = time.time() - began - .3
    app.drag("成本大约会下降", nth=300); app.note("x"); app.type("y"); began = time.time(); app.type("z"); typed = time.time() - began
    app.click("#composer .save"); app.until(lambda: app.draft()["items"] and not app.draft()["items"][0]["isDraft"], "保存批注")
    assert app.draft()["items"][0]["annotation"]["startLine"] > 10000
    r = app.rect("成本大约会下降", 301); app.x("mousemove", int(r[0]) + 5, int(r[1])); app.x("click", 1)
    app.until(lambda: app.js("return document.activeElement.matches('.ProseMirror') && getSelection().anchorNode.parentElement.closest('p')?.textContent.startsWith('第301组')"), "光标放好"); app.type("a")
    began = time.time(); app.type("b"); edited = time.time() - began
    app.until(lambda: "ab" in open(path).read().split("---\n")[-1], "存盘")
    # 点完成，看着对方改：只算重新排版的时间
    app.pump(.5); app.send({"finish": "changes_requested", "comment": ""}); app.pump(1)
    app.js("const load = vermilion.load; vermilion.load = (json) => { const t = performance.now(); load(json); window.took = performance.now() - t; }")
    text = open(path).read(); open(path, "w").write(text.replace("第200组", "改过的第200组")); app.send({"poll": True})
    app.until(lambda: app.js("return window.took"), "换上新内容"); revised = app.js("return took") / 1000
    assert app.js("return [...document.querySelectorAll('.added')].map(e => e.textContent)").count("改过的") == 1
    print("1 MB：打开 %.1f 秒，批注打一个字 %.2f 秒，正文打一个字 %.2f 秒，对方改一处 %.2f 秒，%d 块" % (opened, typed, edited, revised, len(app.log[1]["blocks"])))
    assert opened < 10 and typed < 1 and edited < 1 and revised < 3
    assert not app.errors, app.errors
    app.close(); cli.terminate(); cli.wait()


CODE = """import json


def load(path):
    \"\"\"读配置。
    # 这里不是注释\"\"\"
    with open(path) as f:
        return json.load(f)


def save(path, data):
    with open(path, "w") as f:
        json.dump(data, f)
"""


def test_code():
    """代码按行显示：行号对得上，能按行批注，直接改字只动那一行，对方改过的行有标记。"""
    path, cli, session = begin("load.py", CODE)
    app = App(); app.start(session, path)
    assert app.js("return document.querySelectorAll('.line').length") == 13 + 1
    assert app.js("return [...document.querySelectorAll('.line')].map(l => l.textContent).join('\\n')") == CODE
    app.x("mousemove", 5, 5); app.shot("30-代码")
    # 跨行的字符串两行都要上色
    app.until(lambda: app.js("return [...document.querySelectorAll('.line')][5].querySelector('.hljs-string') !== null"), "上色")
    app.drag("json.load(f)")
    assert app.js("return [...document.querySelectorAll('#tools > button')].filter(b => b.offsetWidth).map(b => b.textContent.trim() || b.dataset.kind)") == ["替换", "删除", "comment"]
    app.note("check errors"); app.click("#composer .save")
    app.drag("with open(path, ", "json.dump"); app.note("atomic"); app.click("#composer .save")
    # 行首的加号批注整行
    a = app.rect("def save"); app.x("mousemove", int(a[0]) + 5, int(a[1])); app.pump(.1)
    app.click("#plus"); app.type("whole line"); app.click("#composer .save")
    app.x("mousemove", 5, 5); app.shot("31-代码批注")
    got = {i["annotation"]["body"]: i["annotation"] for i in app.draft()["items"]}
    assert (got["check errors"]["startLine"], got["check errors"]["endLine"]) == (8, 8), got
    assert (got["atomic"]["startLine"], got["atomic"]["endLine"]) == (12, 13), got["atomic"]
    assert got["whole line"]["quote"] == "def save(path, data):" and got["whole line"]["startLine"] == 11
    # 直接改：行尾换行接着缩进，Tab 不跳走
    a = app.rect("return json.load(f)"); app.x("mousemove", int(a[2]) - 2, int(a[3])); app.x("click", 1); app.x("key", "End"); app.x("key", "Return")
    app.type("# <done>"); app.x("key", "Tab"); app.x("key", "BackSpace")
    want = CODE.replace("json.load(f)\n", "json.load(f)\n        # <done>   \n", 1)
    app.until(lambda: open(path).read() == want, "存盘"); app.pump(.4)
    got = {i["annotation"]["body"]: i["annotation"] for i in app.draft()["items"]}
    assert got["atomic"]["startLine"] == 13, "批注没跟着往下走"
    app.until(lambda: app.js("return [...document.querySelectorAll('.line')][8].querySelector('.hljs-comment')?.textContent.trim()") == "# <done>", "新打的字上色")
    # 点完成，看着对方改
    app.send({"finish": "changes_requested", "comment": ""}); out = cli.communicate(timeout=5)[0]
    assert "第 13–14 行 · 意见" in out, out
    text = open(path).read().replace("json.load(f)", "json.load(f) or {}").replace("def save", "def helper():\n    pass\n\n\ndef save")
    open(path, "w").write(text); app.send({"poll": True}); app.pump(.5)
    app.shot("32-代码改动")
    assert app.js("return document.querySelectorAll('.line.changed').length") >= 4
    assert app.js("return [...document.querySelectorAll('.added')].map(a => a.textContent).join('')").startswith(" or {}")
    assert not app.errors, app.errors
    app.close()


def test_json_and_yaml():
    """JSON 不重新排版；很长的行折下来，不撑宽页面。"""
    data = json.dumps({"name": "Vermilion", "count": 3, "ok": True, "note": None, "list": [1, 2, {"deep": "x" * 300}]}, ensure_ascii=False, indent=2)
    yaml = "# 部署\nservice:\n  name: web\n  replicas: 3\n  env:\n    - KEY: value\n    - &a DEBUG: false\n---\nother: |\n  多行\n  文字\n"
    path, cli, session = begin("a.json", data); other = os.path.join(WORK, "b.yaml"); open(other, "w").write(yaml)
    app = App(); app.start(session, path)
    app.x("mousemove", 5, 5); app.shot("33-JSON")
    assert app.js("return document.documentElement.scrollWidth <= innerWidth")
    app.until(lambda: app.js("return document.querySelector('.hljs-attr')?.textContent") == '"name"', "上色")
    app.drag('"count": 3'); app.note("why 3"); app.click("#composer .save")
    assert app.draft()["items"][0]["annotation"]["startLine"] == 3
    assert open(path).read() == data and not app.errors, app.errors
    app.close(); cli.terminate(); cli.wait()
    path, cli, session = begin("b.yaml", yaml)
    app = App(900); app.start(session, path); app.x("mousemove", 5, 5); app.shot("34-YAML")
    assert app.js("return document.querySelectorAll('hr, ul').length") == 0
    app.close(); cli.terminate(); cli.wait()


def test_live_code():
    """代码也能写完就送：锁住批的那一行，对方改完，手上打的字还在。"""
    path = os.path.join(WORK, "live.py"); open(path, "w").write(CODE)
    ai = Agent(path); app = App(); app.start(ai.session, path)
    app.drag("json.load(f)"); app.note("check errors"); app.x("key", "Return")
    got = ai.receive(app); assert "[a1] 第 8 行" in got and "check errors" in got, got
    assert app.js("return [...document.querySelectorAll('.line.locked')].map(l => l.textContent)") == ["        return json.load(f)"]
    a = app.rect("json.load(f)"); app.x("mousemove", int(a[0]) + 5, int(a[1])); app.x("click", 1); app.x("key", "z"); app.pump(.3)
    assert "正在处理这一段" in app.js("return document.getElementById('news').textContent")
    a = app.rect("json.dump"); app.x("mousemove", int(a[0]) + 1, int(a[1])); app.x("click", 1); app.type("AB")
    open(path, "w").write(CODE.replace("json.load(f)", "json.load(f) or {}")); app.send({"poll": True}); app.pump(.1); app.type("CD"); app.pump(1.3)
    app.send({"poll": True}); app.pump(.4)
    want = CODE.replace("json.load(f)", "json.load(f) or {}").replace("json.dump", "ABCDjson.dump")
    assert open(path).read() == want, open(path).read()
    ai.reply(("a1", "done", "加了默认值。")); app.pump(.6); app.send({"poll": True}); app.pump(.4)
    assert app.js("return document.querySelectorAll('.locked').length") == 0
    assert app.js("return [...document.querySelectorAll('.line')].map(l => l.textContent).join('\\n')") == want
    app.shot("35-实时批注代码")
    assert not app.errors, app.errors
    app.close(); ai.close()


def test_big_code():
    text = "".join("def f%d(a, b):\n    return {'k%d': a + b}  # 说明 %d\n\n" % (i, i, i) for i in range(4000))
    path, cli, session = begin("big.py", text)
    began = time.time(); app = App(); app.start(session, path); opened = time.time() - began
    a = app.rect("return {'k9'"); app.x("mousemove", int(a[0]) + 3, int(a[1])); app.x("click", 1)
    began = time.time(); app.type("b"); edited = time.time() - began
    began = time.time(); app.type("cdefghijkl"); burst = time.time() - began
    app.until(lambda: open(path).read() != text, "存盘")
    print("%d KB、12000 行代码：打开 %.1f 秒，打一个字 %.2f 秒，连打十个字 %.2f 秒" % (len(text.encode()) // 1024, opened, edited, burst))
    assert opened < 10 and edited < 1 and not app.errors, app.errors
    app.close(); cli.terminate(); cli.wait()


def test_slow_highlight():
    """上色算得太久就不上色，正文照常能用；别的代码不受影响。"""
    text = "x = 1\n" + "a." * 80000 + "\n"
    path, cli, session = begin("slow.ini", text)
    began = time.time(); app = App(); app.start(session, path); opened = time.time() - began
    app.pump(3)
    began = time.time(); app.js("return 1"); assert time.time() - began < .5, "页面还卡着"
    a = app.rect("x = 1"); app.x("mousemove", int(a[2]) - 2, int(a[3])); app.x("click", 1); app.x("key", "End"); app.type("2")
    app.until(lambda: open(path).read() == text.replace("x = 1", "x = 12"), "存盘")
    print("160 KB 的一行：打开 %.1f 秒" % opened)
    assert opened < 5 and not app.errors, app.errors
    app.close(); cli.terminate(); cli.wait()
    path, cli, session = begin("mixed.md", "# 标题\n\n```ini\n" + "a." * 24000 + "\n```\n\n```js\nconst a = 1;\n```\n")
    app = App(); app.start(session, path)
    app.until(lambda: app.js("return [...document.querySelectorAll('.hljs-keyword')].map(k => k.textContent)") == ["const"], "后面的代码上色")
    app.close(); cli.terminate(); cli.wait()


def test_failed_load():
    """新的一份排不了版时，正文清空、不能改，不会把上一份存进来；之后还能照常打开。"""
    path, cli, session = begin("first.md", "第一份的内容\n")
    app = App(); app.start(session, path)
    app.js("try { vermilion.load(JSON.stringify({ docId: '/second.md', generation: 999, mode: 'review', markdown: null, isLive: false, isApproved: false })) } catch { return 1 }")
    app.pump(.2); before = len(app.log)
    app.x("mousemove", 400, 60); app.x("click", 1); app.type("zzz"); app.pump(1.2)
    assert app.js("return document.getElementById('doc').innerText.trim()") == ""
    assert "排不了版" in app.js("return document.getElementById('news').textContent")
    assert not [m for m in app.log[before:] if m["type"] == "edited"]
    assert open(path).read() == "第一份的内容\n"
    app.send({"open": session}); app.pump(.4)
    a = app.rect("第一份的内容"); app.x("mousemove", int(a[2]) - 2, int(a[3])); app.x("click", 1); app.x("key", "End"); app.type("z")
    app.until(lambda: open(path).read() == "第一份的内容z\n", "存盘")
    assert not app.errors, app.errors
    app.close(); cli.terminate(); cli.wait()


HIDDEN = """# 标题

第一段 [官网](https://example.com/page "说明") 完

[//]: # (备注一)

第二段 a\u200bb

```js title=x
const s = "\u202e abc";
```

| 甲 | 乙 |
|---|---|
| 1 | 2 | 3 |

最后一段 ![图](https://example.com/x.png)
"""


def test_visible():
    """文件里有、排版后看不到的内容都标出来，不影响批注的位置，也不写进文件。"""
    path, cli, session = begin("hidden.md", HIDDEN)
    app = App(); app.start(session, path)
    notes = lambda: app.js("return [...document.querySelectorAll('.unseen')].map(u => [...u.querySelectorAll('div')].map(d => d.textContent))")
    assert notes() == [["第 5 行：[//]: # (备注一)"], ["第 15 行：| 1 | 2 | 3 |"]], notes()
    assert app.js("return [...document.querySelectorAll('.odd')].map(o => o.dataset.code)") == ["U+200B", "U+202E"]
    assert app.js("return document.querySelector('#doc a').title") == "说明\nhttps://example.com/page\n按住 ⌘ 点按打开"
    assert app.js("return document.querySelector('pre[data-lang]').dataset.lang") == "JavaScript title=x"
    app.until(lambda: app.js("return document.querySelector('.hljs-keyword')?.textContent") == "const", "上色")
    assert app.js("return document.querySelectorAll('.odd').length") == 2
    app.shot("36-看不到的内容")
    app.drag("最后一段"); app.note("x"); app.click("#composer .save")
    assert app.draft()["items"][0]["annotation"]["startLine"] == 17
    a = app.rect("第二段"); app.x("mousemove", int(a[0]) + 1, int(a[1])); app.x("click", 1); app.x("key", "Home"); app.type("Z")
    app.until(lambda: open(path).read() == HIDDEN.replace("第二段", "Z第二段"), "存盘")
    assert len(notes()) == 2
    # 没加载过的网络图片，复制时只带文字
    clipboard = Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD); clipboard.set_text("旧", -1)
    app.x("key", "ctrl+a"); app.x("key", "ctrl+c"); app.pump(.3)
    html = clipboard.wait_for_contents(Gdk.Atom.intern("text/html", False)).get_data().decode()
    assert "<img" not in html and "[图片：图]" in html and "备注一" not in html, html
    assert not app.errors, app.errors
    app.close(); cli.terminate(); cli.wait()


failed = 0
only = os.environ.get("ONLY")
try:
    for name, test in [(n, f) for n, f in list(globals().items()) if n.startswith("test_") and (not only or only in n)]:
        try: test(); print("✓", name)
        except Exception as e:
            failed += 1; import traceback; traceback.print_exc(); print("✗", name)
finally:
    shutil.rmtree(WORK, ignore_errors=True)
sys.stdout.flush()
os._exit(1 if failed else 0)
