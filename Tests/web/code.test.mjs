// node --test Tests/web/code.test.mjs ：代码、JSON、YAML 的读写、上色和键盘。
import assert from "node:assert/strict";
import { test } from "node:test";
import { EditorState, TextSelection } from "prosemirror-state";
import { codeKeys, indentUnit } from "../../web-src/code.js";
import { compare } from "../../web-src/diff.js";
import { formatFor, languageOf } from "../../web-src/formats.js";
import { highlight } from "../../web-src/highlight.js";
import { TextMap } from "../../web-src/text.js";

const code = formatFor("/a/b.py");
const doc = (source) => code.parse(source).doc;

test("什么都不改，一个字都不变", () => {
  for (const s of ["", "\n", "a", "a\n", "\n\n a\t\n\n", '{"a": [1,\n  "<b>&amp;"]}\n', "# 标题\n- 不是 Markdown\n", "﻿x😀\n"]) {
    assert.equal(code.serialize(doc(s)).text, s);
    assert.equal(new TextMap(doc(s)).text, s);   // 全文文字就是源码，行号才对得上
  }
});

test("每一行对应源码的一行", () => {
  const d = doc("a\n\nb\n"), { lines, ranges } = code.index(d);
  assert.deepEqual(lines, ["a", "", "b", ""]);
  const at = [];
  d.forEach((n) => at.push(ranges.get(n)));
  assert.deepEqual(at, [0, 1, 2, 3].map((i) => ({ from: i, to: i + 1 })));
});

test("按文件名选格式和语言", () => {
  assert.equal(formatFor("/a/报告.MD").name, "markdown");
  for (const p of ["/a/x.json", "/a/x.yml", "/a.md/x", "/a/Dockerfile", "/a/.env"]) assert.equal(formatFor(p).name, "code");
  const cases = { "a.json": "json", "b.YML": "yml", "Dockerfile": "dockerfile", "dockerfile.dev": "dockerfile", ".env.local": "ini",
    "x.tsx": "tsx", "a.b/Makefile": "makefile", "notes.txt": "", LICENSE: "", ".zshrc": "bash" };
  for (const [path, language] of Object.entries(cases)) assert.equal(languageOf(`/p/${path}`), language, path);
});

test("上色的位置算得对", () => {
  const text = '  {"a<b": "x&y\'", "n": 1}';
  const found = highlight(text, "json").map((s) => [text.slice(s.from, s.to), s.class]);
  assert.ok(found.some(([t, c]) => t === '"a<b"' && c === "hljs-attr"), JSON.stringify(found));
  assert.ok(found.some(([t, c]) => t === '"x&y\'"' && c === "hljs-string"), JSON.stringify(found));
  for (const l of ["yml", "py", "ts", "swift", "rs", "go", "sh", "toml", "sql", "groovy", "protobuf"]) assert.ok(highlight('a = "x" # 1\n// b\n', l).length, l);
  assert.deepEqual(highlight("x", "没有这种"), []);
});

test("改动按行标", () => {
  const [a, b] = ["{\n  \"x\": 1,\n  \"y\": 2\n}", "{\n  \"x\": 10,\n  \"y\": 2,\n  \"z\": 3\n}"].map((s) => new TextMap(doc(s)));
  const { changed, gone } = compare(a, b);
  assert.deepEqual(changed.map((c) => c.index), [1, 2, 3]);
  assert.deepEqual(gone, []);
});

function press(source, key, from, to = from) {
  const d = doc(source), map = new TextMap(d);
  let state = EditorState.create({ doc: d });
  state = state.apply(state.tr.setSelection(TextSelection.create(d, map.position(from), map.position(to))));
  codeKeys[key](state, (tr) => { state = state.apply(tr); });
  return code.serialize(state.doc).text;
}
test("换行接着缩进，Tab 缩进和退回", () => {
  assert.equal(press("if x:\n    a = 1\nb", "Enter", 15), "if x:\n    a = 1\n    \nb");
  assert.equal(press("    a", "Enter", 2), "  \n    a");
  assert.equal(press("a:\n  b\nc", "Tab", 7), "a:\n  b\n  c");
  assert.equal(press("a:\n  b\n\nc\nd", "Tab", 0, 10), "  a:\n    b\n\n  c\nd");
  assert.equal(press("a:\n  b\n    c\nd", "Shift-Tab", 0, 12), "a:\nb\n  c\nd");
  assert.equal(indentUnit(doc("a\n\tb")), "\t");
  assert.equal(indentUnit(doc("a\n    b\n        c\n    d")), "    ");
});
