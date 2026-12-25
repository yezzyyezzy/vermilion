import { parse } from "./parse.js";
import { schema } from "./schema.js";

const { nodes } = schema;
// 从原文整行抄来的、已经带着缩进的行。外层再缩进时跳过它。
const ABSOLUTE = /^\0/;
const LISTS = [nodes.bullet_list, nodes.ordered_list];

/**
 * 只重写改过的块，其余从源码原样抄。
 * origin 是上一次的 { lines, ranges }；返回新的 { text, lines, ranges }，下次编辑以它为准。
 */
export function serialize(doc, origin) {
  const ranges = new Map();
  const lines = sequence(doc, origin, ranges, [""], block);
  return { text: lines.join("\n"), lines, ranges };
}

/**
 * 依次输出一串兄弟节点（全文的块、列表的项、表格的行）。
 * 原来相邻的，中间的空行和链接定义照抄；否则用 separator 隔开。
 */
function sequence(parent, origin, ranges, separator, write) {
  const old = originalSiblings(parent, origin);
  const slots = assignSlots(parent, old, origin);
  const whole = parent.type === nodes.doc;
  const out = [];
  const usedGaps = new Set();
  let previous = -1;

  parent.forEach((node, _offset, index) => {
    const slot = slots[index];
    if (slot >= 0 && slot === previous + 1 && (index > 0 || whole)) {
      out.push(...origin.lines.slice(slot ? old[slot - 1].to : 0, old[slot].from));
      usedGaps.add(slot);
    } else if (index > 0) out.push(...separator);
    previous = slot >= 0 ? slot : -2;

    const from = out.length;
    // 从列表或引用里移出来的段落，原来那几行带着列表符号，不能照抄。
    const known = whole && !origin.outer.has(node) ? null : origin.ranges.get(node);
    if (known && !needsRenumber(parent, node, index, origin, known)) {
      out.push(...origin.lines.slice(known.from, known.to));
      shift(node, origin.ranges, ranges, from - known.from);
    } else {
      const written = whole ? checked(node, index, parent, origin) : write(node, index, parent, origin);
      out.push(...written);
      relocate(node, out.slice(from), from, ranges, parent, index);
    }
  });
  if (!whole) return out;

  // 链接定义这类不显示的内容，跟着的块没了也要留下。
  old.forEach((r, slot) => {
    if (usedGaps.has(slot)) return;
    const kept = origin.lines.slice(slot ? old[slot - 1].to : 0, r.from).filter((l) => l.trim());
    if (kept.length) out.push("", ...kept);
  });
  const tail = origin.lines.slice(old.length ? old[old.length - 1].to : 0);
  out.push(...(old.length ? tail : [""]));
  return out;
}

/**
 * 写一个最外层的块。里面能照抄的先照抄，再解析回来核对；移动过层级、换过列表种类的，
 * 照抄会带上原来的缩进或符号，核对不上就把这一块整个重写。
 */
function checked(node, index, parent, origin) {
  const lines = block(node, index, parent, origin).map((l) => l.replace(ABSOLUTE, ""));
  if (node.isTextblock || node.isLeaf) return lines;
  const back = parse(lines.join("\n"), { frontMatter: false }).doc;
  if (back.childCount === 1 && outline(back.firstChild) === outline(node)) return lines;
  return block(node, index, parent, { lines: [], ranges: new Map() }).map((l) => l.replace(ABSOLUTE, ""));
}

/** 块的结构和文字，不管写法上的差别。 */
function outline(node) {
  if (node.isTextblock) return `${node.type.name}${node.attrs.level ?? ""}:${node.textBetween(0, node.content.size, "", " ").trim()}`;
  const inside = [];
  node.forEach((child) => inside.push(outline(child)));
  return JSON.stringify([node.type.name, node.attrs.checked, node.attrs.start, inside]);
}

/** 这个容器原来的子节点在源码里的位置，按顺序。 */
function originalSiblings(parent, origin) {
  if (parent.type === nodes.doc) return origin.top ?? (origin.top = topRanges(origin));
  for (let i = 0; i < parent.childCount; i++) {
    const siblings = origin.siblings?.get(parent.child(i));
    if (siblings) return siblings;
  }
  return [];
}

function topRanges(origin) { return origin.order.map((n) => origin.ranges.get(n)); }

/** 给解析或存盘的结果补上兄弟关系。 */
export function index(doc, { lines, ranges }) {
  const siblings = new Map(), order = [];
  doc.forEach((n) => { if (ranges.has(n)) order.push(n); });
  doc.descendants((node) => {
    if (LISTS.includes(node.type) || node.type === nodes.table || node.type === nodes.blockquote) {
      const list = [];
      node.forEach((child) => { if (ranges.has(child)) list.push(ranges.get(child)); });
      if (list.length === node.childCount) node.forEach((child) => siblings.set(child, list));
    }
    return !node.isTextblock;
  });
  return { lines, ranges, siblings, order, outer: new Set(order) };
}

/** 每个子节点占原来的第几个位置。改过的节点夹在两个没动的中间、数目又对得上，就算占着原位。 */
function assignSlots(parent, old, origin) {
  const starts = new Map(old.map((r, i) => [r, i]));
  const slots = [];
  parent.forEach((node) => slots.push(starts.get(origin.ranges.get(node)) ?? -1));
  let last = -1;
  for (let i = 0; i <= slots.length; i++) {
    const at = i === slots.length ? old.length : slots[i];
    if (at < 0) continue;
    const run = [];
    for (let j = i - 1; j >= 0 && slots[j] < 0; j--) run.unshift(j);
    if (run.length && at - last - 1 === run.length) run.forEach((j, k) => { slots[j] = last + 1 + k; });
    last = at;
  }
  return slots;
}

/** 有序列表增删过项，原样抄会让编号重复，改号重写。 */
function needsRenumber(parent, node, index, origin, known) {
  if (parent.type !== nodes.ordered_list) return false;
  const old = origin.siblings?.get(node);
  return !old || old.indexOf(known) !== index || old.length !== parent.childCount;
}

function shift(node, from, to, delta) {
  const move = (n) => {
    const r = from.get(n);
    if (r) to.set(n, { from: r.from + delta, to: r.to + delta });
  };
  move(node);
  node.descendants(move);
}

/** 重写过的块再解析一遍，得到里面每一块的行号。 */
function relocate(node, lines, at, ranges, parent, index) {
  ranges.set(node, { from: at, to: at + lines.length });
  if (parent.type === nodes.table) { node.forEach((cell) => ranges.set(cell, ranges.get(node))); return; }
  const again = parse(lines.join("\n"), { frontMatter: node.type === nodes.front_matter });
  let twin = again.doc.firstChild;
  if (LISTS.includes(parent.type)) twin = twin.firstChild;
  if (!twin || !sameShape(twin, node)) {
    node.descendants((n) => { if (n.isTextblock) ranges.set(n, ranges.get(node)); });
    return;
  }
  (function walk(a, b) {
    const r = again.ranges.get(a);
    if (r) ranges.set(b, { from: r.from + at, to: r.to + at });
    if (!a.isTextblock) a.forEach((child, _o, i) => walk(child, b.child(i)));
  })(twin, node);
}

function sameShape(a, b) {
  if (a.type !== b.type) return false;
  if (a.isTextblock) return true;
  if (a.childCount !== b.childCount) return false;
  for (let i = 0; i < a.childCount; i++) if (!sameShape(a.child(i), b.child(i))) return false;
  return true;
}

// ---- 把一个块写成 Markdown，返回若干行 ----

function block(node, _index, parent, origin) {
  switch (node.type) {
    case nodes.front_matter: return ["---", ...node.textContent.split("\n"), "---"];
    case nodes.paragraph: return inline(node, "").split("\n");
    case nodes.heading: {
      const text = inline(node, "# ");
      if (node.attrs.setext && node.attrs.level < 3) return [...text.split("\n"), (node.attrs.level === 1 ? "=" : "-").repeat(3)];
      return [`${"#".repeat(node.attrs.level)} ${text.replace(/\s*\n/g, " ")}`.trimEnd()];
    }
    case nodes.code_block: {
      const body = node.textContent.split("\n");
      if (node.attrs.fence === "") return body.map((l) => (l ? `    ${l}` : l));
      let fence = node.attrs.fence;
      while (body.some((l) => l.trimStart().startsWith(fence))) fence += fence[0];
      return [fence + node.attrs.info, ...body, fence];
    }
    case nodes.horizontal_rule: return [node.attrs.markup];
    case nodes.blockquote: return quoted(node, parent, origin).map((l) => (l ? `> ${l}` : ">"));
    case nodes.bullet_list: case nodes.ordered_list:
      return sequence(node, origin, new Map(), node.attrs.tight ? [] : [""], listItem);
    case nodes.table: {
      const rows = sequence(node, origin, new Map(), [], row);
      // 表头下面那一行跟着表头走；没能原样抄到就补上。
      if (!/^[\s|:-]+$/.test(rows[1] ?? "")) {
        rows.splice(1, 0, `| ${node.attrs.aligns.map((a) => ({ right: "---:", center: ":---:", left: ":---" })[a] ?? "---").join(" | ")} |`);
      }
      return rows;
    }
    default: throw new Error(`写不了：${node.type.name}`);
  }
}

/** 最外层的引用，去掉每行开头的「>」以后，里面没改过的块同样照抄。 */
function quoted(node, parent, origin) {
  if (parent.type !== nodes.doc) return blocks(node);
  const inner = { ...origin, lines: origin.lines.map((l) => l.replace(/^ {0,3}> ?/, "")) };
  return sequence(node, inner, new Map(), [""], block).map((l) => l.replace(ABSOLUTE, ""));
}

/** 引用和列表项里面的内容。给了 origin 时，没改过的子块从原文抄（第一块和列表符号同一行，总是重写）。 */
function blocks(parent, tight = false, origin = null) {
  const out = [];
  parent.forEach((child, _o, i) => {
    const known = i ? origin?.ranges.get(child) : null;
    // 紧跟在文字下面的空「-」会把那行文字变成标题，要隔开。
    const joins = tight && LISTS.includes(child.type) && child.firstChild.textContent.trim() !== "";
    if (i && !joins) out.push("");
    if (known) out.push(...origin.lines.slice(known.from, known.to).map((l) => `\0${l}`));
    else out.push(...block(child, i, parent, origin ?? { lines: [], ranges: new Map() }));
  });
  return out;
}

function listItem(node, index, parent, origin) {
  const marker = parent.type === nodes.bullet_list ? `${parent.attrs.bullet} ` : `${parent.attrs.start + index}${parent.attrs.delimiter} `;
  // 列表符号变宽了，里面原来的缩进就不够，不能照抄。
  const at = node.childCount > 1 ? origin.ranges.get(node.child(1)) : null;
  const siblings = at && [...origin.ranges.values()].filter((r) => r.from < at.from && r.to >= at.to);
  const old = siblings?.length ? origin.lines[Math.max(...siblings.map((r) => r.from))] : "";
  const sameWidth = /^\s*([*+-]|\d+[.)]) /.exec(old)?.[1].length === marker.length - 1;
  const body = blocks(node, parent.attrs.tight, sameWidth ? origin : null);
  if (node.attrs.checked !== null) body[0] = `[${node.attrs.checked ? "x" : " "}] ${body[0]}`;
  const indent = " ".repeat(marker.length);
  return body.map((l, i) => (i ? (l && !ABSOLUTE.test(l) ? indent + l : l) : (marker + l).trimEnd()));
}

function row(node) {
  const cells = [];
  node.forEach((cell) => cells.push(inline(cell, "").replace(/\s*\\?\n/g, " ").replace(/(?<!\\)\|/g, "\\|")));
  return [`| ${cells.join(" | ")} |`];
}

/** 能不转义就不转义：先照字面写，解析回来一样才用；不一样再加反斜杠。 */
function inline(node, prefix) {
  const plain = write(node, (s) => s);
  if (survives(plain, node, prefix)) return plain;
  const light = write(node, (s) => s.replace(/[\\`*_~[\]<&]/g, "\\$&"));
  return light.replace(/^(\s*)([#>+-]|\d+(?=[.)]))/, (_m, space, c) => (/\d/.test(c) ? `${space}${c}\\` : `${space}\\${c}`));
}

function survives(text, node, prefix) {
  if (!text.trim()) return true;
  const { doc } = parse(prefix + text, { frontMatter: false });
  return doc.childCount === 1 && doc.firstChild.isTextblock && !doc.firstChild.type.spec.code
    && (prefix ? doc.firstChild.type === nodes.heading : doc.firstChild.type === nodes.paragraph)
    && doc.firstChild.content.eq(node.content);
}

function write(node, escape) {
  let out = "";
  const open = [];
  const children = [];
  node.forEach((n) => children.push(n));
  const close = (count) => {
    // 结尾的空格放到标记外面，不然 Markdown 不认。
    const space = /[ ]*$/.exec(out)[0];
    if (count && space) out = out.slice(0, -space.length);
    while (count--) out += closing(open.pop());
    out += space && !out.endsWith(space) ? space : "";
  };
  children.forEach((child, i) => {
    const wanted = child.marks.filter((m) => m.type.name !== "code");
    let keep = 0;
    while (keep < open.length && open[keep].isInSet(wanted)) keep++;
    if (keep < open.length) close(open.length - keep);
    const fresh = wanted.filter((m) => !m.isInSet(open)).sort((a, b) => reach(children, i, b) - reach(children, i, a));
    let text = child.isText ? child.text : "";
    if (fresh.length && /^ +/.test(text)) { out += /^ +/.exec(text)[0]; text = text.trimStart(); }
    for (const mark of fresh) { out += opening(mark); open.push(mark); }
    if (child.type === nodes.hard_break) out += `${child.attrs.markup}\n`;
    else if (child.type === nodes.soft_break) out += "\n";
    else if (child.type === nodes.image) {
      const { src, alt, title } = child.attrs;
      out += `![${escape(alt)}](${target(src, title)})`;
    } else if (schema.marks.code.isInSet(child.marks)) out += code(text);
    else out += schema.marks.link.isInSet(child.marks)?.attrs.kind ? text : escape(text);
  });
  close(open.length);
  return out;
}

function reach(children, i, mark) {
  let n = 0;
  while (i + n < children.length && mark.isInSet(children[i + n].marks)) n++;
  return n;
}

function opening(mark) {
  if (mark.type.name === "link") return { bare: "", angle: "<" }[mark.attrs.kind] ?? "[";
  return mark.type.name === "strike" ? "~~" : mark.attrs.markup;
}

function closing(mark) {
  if (mark.type.name === "link") return { bare: "", angle: ">" }[mark.attrs.kind] ?? `](${target(mark.attrs.href, mark.attrs.title)})`;
  return opening(mark);
}

function target(url, title) {
  const safe = /[\s()<>]/.test(url) ? `<${url.replace(/[<>]/g, "\\$&")}>` : url;
  return title ? `${safe} "${title.replace(/"/g, '\\"')}"` : safe;
}

function code(text) {
  let ticks = "`";
  while (text.includes(ticks)) ticks += "`";
  const pad = text.startsWith("`") || text.endsWith("`") ? " " : "";
  return ticks + pad + text + pad + ticks;
}
