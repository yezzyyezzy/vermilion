// node --test Tests/web/diff.test.mjs ：标出两版之间改了哪里。
import assert from "node:assert/strict";
import { test } from "node:test";
import { compare } from "../../web-src/diff.js";
import { parse } from "../../web-src/parse.js";
import { TextMap } from "../../web-src/text.js";

const maps = (...sources) => sources.map((s) => new TextMap(parse(s).doc));
const run = (a, b) => {
  const [before, after] = maps(a, b), { match, changed, gone } = compare(before, after);
  const text = (i) => after.text.slice(after.blocks[i].start, after.blocks[i].end);
  return {
    match: [...match],
    changed: changed.map((c) => [text(c.index), c.added?.map(([s, e]) => text(c.index).slice(s, e)), c.removed?.map((r) => r.text)]),
    gone: gone.map((g) => g.text),
  };
};

test("没改", () => assert.deepEqual(run("# 一\n\n二", "# 一\n\n二"), { match: [0, 1], changed: [], gone: [] }));
test("改了几个字", () => {
  assert.deepEqual(run("一\n\n成本大约会下降，看用量。\n\n三", "一\n\n成本会下降 21%，看用量。\n\n三").changed,
    [["成本会下降 21%，看用量。", [" 21%"], ["大约"]]]);
});
test("加一段、删一段", () => {
  assert.deepEqual(run("一\n\n二\n\n三", "一\n\n新的一段\n\n二\n\n三"),
    { match: [0, -1, 1, 2], changed: [["新的一段", undefined, undefined]], gone: [] });
  assert.deepEqual(run("一\n\n二\n\n三", "一\n\n三"), { match: [0, 2], changed: [], gone: ["二"] });
  assert.deepEqual(run("一\n\n二", "一").gone, ["二"]);
});
test("整段重写不逐字标", () => assert.deepEqual(run("甲乙丙丁", "完全不同的话").changed, [["完全不同的话", undefined, undefined]]));
test("只改格式也算改", () => assert.equal(run("一段文字", "一段**文字**").changed.length, 1));
test("表格只标改的格", () => {
  const t = (x) => `| a | b |\n|---|---|\n| 1 | ${x} |`;
  assert.deepEqual(run(t("旧值"), t("旧值加")).changed.map((c) => c[0]), ["旧值加"]);
});
test("一万段也很快", () => {
  const big = Array.from({ length: 10000 }, (_, i) => `第 ${i} 段`);
  const other = big.map((l, i) => (i % 3 ? l : l + "改"));
  const [a, b] = maps(big.join("\n\n"), other.join("\n\n")), began = Date.now();
  assert.equal(compare(a, b).changed.length, 3334);
  assert(Date.now() - began < 1000);
});
test("很长的文档改相隔很远的两处，中间重复的内容不会标成改过", () => {
  const rows = Array.from({ length: 5000 }, (_, i) => (i % 3 ? "一样的一段" : `第 ${i} 段`));
  const before = rows.join("\n\n"), edited = [...rows];
  edited[1] = "改了一处"; edited[4998] = "又改一处"; edited.splice(2500, 1); edited.splice(4000, 0, "新加的");
  const { match, changed, gone } = run(before, edited.join("\n\n"));
  assert.equal(changed.length, 3);
  assert.equal(gone.length, 1);
  let last = -1;
  match.forEach((i, j) => { if (i >= 0) { assert.ok(i > last); assert.equal(rows[i], edited[j]); last = i; } });
});
