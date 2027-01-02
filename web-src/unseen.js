// Markdown 里有、排版后却看不到的行：链接定义，还有表格里比表头多出来的格子。
import { schema } from "./schema.js";

const { nodes } = schema;
// 空行，和只有引用、列表符号的行，本来就没有内容。
const EMPTY = /^[\s>]*(?:(?:[-+*]|\d+[.)])\s*)*$/;

/** 返回 [{ line, text, before }]：第几行（从 1 开始）、原文、放在最外层第几块的前面。 */
export function unseen(doc, { lines, ranges }) {
  const shown = new Uint8Array(lines.length), extra = new Set();
  const show = (r) => { if (r) shown.fill(1, r.from, r.to); };
  doc.descendants((node) => {
    if (node.type === nodes.table) {
      show(ranges.get(node));
      node.forEach((row) => {
        const r = ranges.get(row);
        if (r && cells(lines[r.from]) > node.attrs.aligns.length) extra.add(r.from);
      });
      return false;
    }
    if (!node.isTextblock && !node.isLeaf) return true;
    show(ranges.get(node));
    return false;
  });

  const tops = [];
  doc.forEach((node) => tops.push(ranges.get(node)?.from ?? -1));
  const out = [];
  lines.forEach((text, i) => {
    if (!extra.has(i) && (shown[i] || EMPTY.test(text))) return;
    const next = tops.findIndex((from) => from > i);
    out.push({ line: i + 1, text: text.trim(), before: next < 0 ? tops.length : next });
  });
  return out;
}

/** 表格的一行写了几格。 */
function cells(line) {
  const row = line.replace(/^[\s>]*/, "").trimEnd().replace(/^\|/, "").replace(/(?<!\\)\|$/, "");
  return row.split(/(?<!\\)\|/).length;
}
