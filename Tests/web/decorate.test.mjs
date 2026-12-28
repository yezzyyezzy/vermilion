// node --test Tests/web/decorate.test.mjs ：自己拼的装饰要和编辑器的 DecorationSet.create 一样。
import assert from "node:assert/strict";
import { test } from "node:test";
import { Decoration, DecorationSet } from "prosemirror-view";
import { decorationSet } from "../../web-src/decorate.js";
import { parse } from "../../web-src/parse.js";

const source = "# 一\n\n两个**字**\n\n- 甲\n  1. 乙乙\n- 丙\n\n> 引用\n>\n> - 里面\n\n| a | b |\n|---|---|\n| c | d |\n\n---\n\n```js\nlet a = 1;\n```\n\n末尾\n";

test("和 DecorationSet.create 一样", () => {
  const { doc } = parse(source), size = doc.content.size;
  let seed = 7;
  const random = (n) => (seed = (seed * 48271) % 2147483647) % n;
  const blocks = [];
  doc.descendants((node, pos) => { if (!node.isText) blocks.push([pos, pos + node.nodeSize]); });
  for (let round = 0; round < 300; round++) {
    const list = Array.from({ length: random(12) }, (_, i) => {
      const from = random(size), to = from + 1 + random(size - from), spec = { class: `c${i}` };
      if (i % 3 === 0) return Decoration.node(...blocks[random(blocks.length)], spec);
      return i % 3 === 1 ? Decoration.inline(from, i % 2 ? to : Math.min(size, from + 2), spec) : Decoration.widget(from, () => null, { key: `${i}` });
    });
    const mine = decorationSet(doc, list), theirs = DecorationSet.create(doc, [...list]);
    const flat = (set) => set.find().map((d) => [d.from, d.to, d.type.attrs?.class ?? d.spec.key]).sort((a, b) => a[0] - b[0] || a[1] - b[1] || (a[2] < b[2] ? -1 : 1));
    assert.deepEqual(flat(mine), flat(theirs));
    const shape = (set) => [set.local.length, ...set.children.map((c) => (typeof c === "number" ? c : shape(c)))];
    assert.deepEqual(shape(mine), shape(theirs));
  }
});
