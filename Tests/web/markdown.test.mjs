// node --test Tests/web/markdown.test.mjs ：编辑后存盘，只有改过的地方会变。
import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { test } from "node:test";
import { EditorState } from "prosemirror-state";
import { parse } from "../../web-src/parse.js";
import { schema } from "../../web-src/schema.js";
import { index, serialize } from "../../web-src/serialize.js";

const root = new URL("../../", import.meta.url);
const sample = readFileSync(new URL("samples/示例报告.md", root), "utf8");

class Session {
  constructor(source) {
    const parsed = parse(source);
    this.origin = index(parsed.doc, parsed);
    this.state = EditorState.create({ doc: parsed.doc });
  }
  find(text) {
    let at = -1;
    this.state.doc.descendants((n, pos) => { if (at < 0 && n.isText && n.text.includes(text)) at = pos + n.text.indexOf(text); });
    assert(at >= 0, `找不到 ${text}`);
    return at;
  }
  apply(f) { this.state = this.state.apply(f(this.state.tr)); return this; }
  replace(from, to) { const at = this.find(from); return this.apply((tr) => tr.insertText(to, at, at + from.length)); }
  save() {
    const result = serialize(this.state.doc, this.origin);
    this.origin = index(this.state.doc, result);
    // 记下的行号要和重新解析一遍的结果一致
    const again = parse(result.text);
    const lines = (doc, ranges) => { const out = []; doc.descendants((n) => { if (n.isTextblock) out.push([n.textContent, ranges.get(n)?.from, ranges.get(n)?.to]); }); return out; };
    assert.deepEqual(lines(this.state.doc, result.ranges), lines(again.doc, again.ranges));
    return result.text;
  }
}

const CASES = {
  sample,
  readme: readFileSync(new URL("README.md", root), "utf8"),
  odd: `Setext\n===\n\n* 星号\n* 列表\n    * 四格缩进\n\n\n\n1) 一\n2) 二\n\n[a_b] snake_case 1 * 2 &amp; <b>x</b>\n\n| a|b |\n|:-|-:|\n|1|2\\|3|\n\n[ref]: https://example.com\n\n见 [链接][ref] 和 __粗__ _斜_。\n第二行  \n硬换行\n\n~~~js\nx\n~~~\n\n    缩进\n\n> 引用\n> - 项\n\n***\n- [ ] 任务\n- [x] 完成`,
  empty: "",
  onlyFront: "---\na: 1\n---\n",
  noNewline: "一段",
};

for (const [name, source] of Object.entries(CASES)) {
  test(`不改就一个字节都不变：${name}`, () => assert.equal(new Session(source).save(), source));
}

test("每一段各改一个字，只有那一段变", () => {
  for (const source of [sample, CASES.odd]) {
    const count = [];
    new Session(source).state.doc.descendants((n, pos) => { if (n.isTextblock && n.content.size) count.push(pos); });
    for (const pos of count) {
      const s = new Session(source).apply((tr) => tr.insertText("新", pos + 1));
      const block = s.state.doc.nodeAt(pos);
      const before = source.split("\n"), after = s.save().split("\n");
      const r = s.origin.ranges.get(block);
      const outside = [...after.slice(0, r.from), ...after.slice(r.to)];
      const tail = after.length - r.to;
      assert.deepEqual(outside, [...before.slice(0, r.from), ...before.slice(before.length - tail)], block.textContent);
    }
  }
});

const edits = [
  ["改正文", (s) => s.replace("具体取决于用量", "要看用量"), "，具体取决于用量。", "，要看用量。"],
  ["改加粗的字", (s) => s.replace("大约会", "会"), "**成本大约会下降**", "**成本会下降**"],
  ["改表格一格", (s) => s.replace("回退困难", "难回退"), "| 一次迁完 | 6 | 1,420 | 回退困难 |", "| 一次迁完 | 6 | 1,420 | 难回退 |"],
  ["改嵌套列表", (s) => s.replace("不包含人力", "不含人力"), "  - 不包含人力", "  - 不含人力"],
  ["改代码", (s) => s.replace("return sorted", "return list"), "return sorted", "return list"],
  ["改 YAML", (s) => s.replace("2026-12-24", "2027-01-01"), "date: 2026-12-24", "date: 2027-01-01"],
  ["改标题", (s) => s.replace("二、方案比较", "二、比较"), "## 二、方案比较", "## 二、比较"],
  ["改引用", (s) => s.replace("费用不含", "不含"), "> 费用不含", "> 不含"],
];
for (const [name, edit, from, to] of edits) {
  test(name, () => assert.equal(edit(new Session(sample)).save(), sample.replace(from, to)));
}

test("加粗、删一段、连续存两次", () => {
  const s = new Session(sample);
  const at = s.find("四次超过");
  s.apply((tr) => tr.addMark(at, at + 2, schema.marks.strong.create()));
  let want = sample.replace("四次超过", "**四次**超过");
  assert.equal(s.save(), want);
  const p = s.state.doc.resolve(s.find("第一期上线后"));
  s.apply((tr) => tr.delete(p.before(1), p.after(1)));
  want = want.replace("第一期上线后，新旧两边同时写入 14 天，每晚对账一次：\n\n", "");
  assert.equal(s.save(), want);
  assert.equal(s.replace("知识库和报表", "报表").save(), want.replace("知识库和报表", "报表"));
});

test("有序列表删一项后重新编号", () => {
  const s = new Session("1. 一\n2. 二\n3. 三\n");
  const p = s.state.doc.resolve(s.find("二"));
  s.apply((tr) => tr.delete(p.before(2), p.after(2)));
  assert.equal(s.save(), "1. 一\n2. 三\n");
});

test("打进去的特殊字符不会变成格式", () => {
  for (const typed of ["1. 不是列表", "# 不是标题", "*星号*", "- 减号", "a_b_c", "[x](y)", "`反引号`", "<b>", "&amp;", "> 引用", "| 竖线 |", "2 * 3 * 4", "---", "+ 加号", "\\*"]) {
    const s = new Session("原文\n\n后一段\n").replace("原文", typed);
    const text = s.save();
    assert.equal(parse(text).doc.firstChild.textContent, typed, text);
    assert.equal(parse(text).doc.childCount, 2, text);
    const t = new Session("| a | b |\n| --- | --- |\n| 原文 | 2 |\n").replace("原文", typed);
    assert.equal(parse(t.save()).doc.firstChild.child(1).firstChild.textContent, typed);
  }
});

test("链接定义跟着的段落删了也留下", () => {
  const s = new Session("甲 [x][r]\n\n[r]: https://example.com\n\n乙\n");
  const p = s.state.doc.resolve(s.find("乙"));
  s.apply((tr) => tr.delete(p.before(1), p.after(1)));
  assert.match(s.save(), /\[r\]: https:\/\/example\.com/);
});

test("换列表种类、移出列表、拆开嵌套项，存下来还是同样的结构", () => {
  const source = "1. 一\n2. 二\n   - 内\n\n> 引\n";
  const s = new Session(source).apply((tr) => tr.setNodeMarkup(0, schema.nodes.bullet_list, { tight: true }));
  assert.equal(s.save(), "- 一\n- 二\n  - 内\n\n> 引\n");
  const quote = s.state.doc.child(1);
  s.apply((tr) => tr.replaceWith(s.state.doc.child(0).nodeSize, s.state.doc.content.size, quote.firstChild));
  assert.equal(s.save(), "- 一\n- 二\n  - 内\n\n引\n");
  s.apply((tr) => tr.delete(s.find("内"), s.find("内") + 1));
  assert.equal(parse(s.save()).doc.firstChild.child(1).firstChild.type.name, "paragraph");
});
