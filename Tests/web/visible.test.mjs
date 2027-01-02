// node --test Tests/web/visible.test.mjs ：文件里有、排版后看不到的内容要标出来。
import assert from "node:assert/strict";
import { test } from "node:test";
import { languageOf } from "../../web-src/formats.js";
import { invisibles } from "../../web-src/invisible.js";
import { parse } from "../../web-src/parse.js";
import { index } from "../../web-src/serialize.js";
import { unseen } from "../../web-src/unseen.js";

const find = (source) => {
  const parsed = parse(source);
  return unseen(parsed.doc, index(parsed.doc, parsed)).map(({ line, text, before }) => [line, text, before]);
};

test("链接定义标在原处", () => {
  assert.deepEqual(find("# 标题\n\n[//]: # (备注)\n\n正文 [a][x]\n\n[x]: https://example.com \"说明\"\n"),
    [[3, "[//]: # (备注)", 1], [7, "[x]: https://example.com \"说明\"", 2]]);
  assert.deepEqual(find("[a]: b\n"), [[1, "[a]: b", 0]]);
  assert.deepEqual(find("---\na: 1\n---\n\n> 引用\n>\n> [a]: b\n\n- 项\n\n  [c]: d\n\n完\n"), [[7, "> [a]: b", 2], [11, "[c]: d", 3]]);
});

test("比表头多的格子标出来，正常的表格不标", () => {
  assert.deepEqual(find("| a | b |\n|---|---|\n| 1 | 2 | 3 |\n| `x \\| y` | 2 |\n| 1 |\n"), [[3, "| 1 | 2 | 3 |", 1]]);
  assert.deepEqual(find("a | b\n--|--\n1 | 2\n1 | 2 | 3\n"), [[4, "1 | 2 | 3", 1]]);
  assert.deepEqual(find("> | a |\n> |---|\n> | 1 | 2 |\n"), [[3, "> | 1 | 2 |", 1]]);
});

test("平常的写法都不标", () => {
  for (const s of ["", "\n\n", "标题\n===\n\n副题\n---\n", "- a\n-\n- [ ] b\n  - c\n\n    d\n", "1. a\n\n   ```js\n   x\n\n   y\n   ```\n", "> a\n>\n> > b\n> - c\n",
    "    缩进\n\n    代码\n", "***\n", "<b>x</b>\n<!-- 注释 -->\n", "~~~\n没有结尾\n", "- - a\n", "![a](b)\n", "a  \nb\\\nc\n"]) assert.deepEqual(find(s), [], JSON.stringify(s));
});

test("隐藏字符", () => {
  const at = (s) => invisibles(s).map((o) => [o.from, o.to, o.label]);
  assert.deepEqual(at("a\u202Eb\u2066"), [[1, 2, "U+202E"], [3, 4, "U+2066"]]);
  assert.deepEqual(at("中\u200B\u200B文"), [[1, 3, "U+200B U+200B"]]);
  assert.deepEqual(at("a\u{E0041}\u{E0042}\u{E0043}\u{E0044}"), [[1, 9, "U+E0041 U+E0042 U+E0043 等 4 个"]]);
  assert.deepEqual(at("a\u200Db"), [[1, 2, "U+200D"]]);
  for (const s of ["普通 text", "👨‍👩‍👧 ❤️ 👩🏽‍💻 🏳️‍🌈", "🏴\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}", "می‌خواهم", "क्‍ष", "葛\u{E0100}"]) assert.deepEqual(at(s), [], s);
});

test("文件名和内置属性同名", () => {
  for (const name of ["constructor", "x.constructor", "__proto__", "a.__proto__"]) assert.equal(typeof languageOf(`/a/${name}`), "string");
});
