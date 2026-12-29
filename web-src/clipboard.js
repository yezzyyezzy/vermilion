import { DOMSerializer, Fragment, Slice } from "prosemirror-model";
import { drawnDiagram, isDiagram } from "./diagram.js";
import { schema } from "./schema.js";

const { nodes } = schema;
const isList = (node) => node.type === nodes.bullet_list || node.type === nodes.ordered_list;

// 粘贴到别的应用里用的 HTML。Vermilion 自己的显示（划线、改动标记、「按住 ⌘」的提示）不带出去；
// data- 开头的属性只给 Vermilion 自己读，粘回来时不丢信息，见 schema.js 的 parseDOM。

const MONO = "font-family: Menlo, Consolas, monospace";
const CELL = "border: 1px solid #bbb; padding: 4px 8px";
/** 相对路径和 #标题 在别处打不开，只当文字带出去。 */
const isPortable = (url) => /^(https?|mailto):/i.test(url);

/** 用户点过「加载」的网络图片。没点过的只当文字带出去，不然粘到别处，那边会自己去加载。 */
export const loadedImages = new Set();
const isShown = (src) => loadedImages.has(src) || /^data:image\//i.test(src);

/** 只选了流程图的几行源码时，那几行没有画过图，照代码复制。 */
const wholeDiagram = (node) => (isDiagram(node) ? drawnDiagram(node.textContent) : undefined);

class ClipboardSerializer extends DOMSerializer {
  serializeFragment(fragment, options, target) {
    const out = super.serializeFragment(fragment, options, target);
    if (target) return out;   // 里层的
    for (const li of out.querySelectorAll("li")) {
      if (li.dataset.checked) {
        const box = out.ownerDocument.createElement("span");
        box.dataset.box = "";
        box.textContent = li.dataset.checked === "true" ? "☑ " : "☐ ";
        (li.querySelector(":scope > p") ?? li).prepend(box);
      }
      // 紧凑的列表里不留段落，不然 Word 会在每项之间加空隙。
      if (li.parentNode.dataset?.loose === undefined) for (const p of li.querySelectorAll(":scope > p")) p.replaceWith(...p.childNodes);
    }
    // 只有一段时不带段落标签，不然插进一句话中间会多出换行。
    if (fragment.childCount === 1 && fragment.firstChild.type === nodes.paragraph) {
      const span = out.ownerDocument.createElement("span");
      span.append(...out.firstChild.childNodes);
      out.replaceChildren(span);
    }
    return out;
  }
}

export const clipboardSerializer = new ClipboardSerializer({
  ...DOMSerializer.nodesFromSchema(schema),
  front_matter: () => ["pre", ["code", { style: MONO }, 0]],
  code_block(n) {
    const diagram = wholeDiagram(n);
    if (!diagram?.png) return ["pre", { "data-info": n.attrs.info || null }, ["code", { style: MONO }, 0]];
    const { png, width, height } = diagram;
    return ["div", ["img", { src: png, width, height, alt: "流程图", "data-info": n.attrs.info, "data-diagram": n.textContent }]];
  },
  bullet_list: (n) => ["ul", { "data-loose": n.attrs.tight ? null : "" }, 0],
  ordered_list: (n) => ["ol", { start: n.attrs.start === 1 ? null : n.attrs.start, "data-loose": n.attrs.tight ? null : "" }, 0],
  list_item: (n) => (n.attrs.checked === null ? ["li", 0] : ["li", { "data-checked": String(n.attrs.checked), style: "list-style-type: none" }, 0]),
  table: (n) => ["table", { "data-aligns": JSON.stringify(n.attrs.aligns), style: "border-collapse: collapse" }, ["tbody", 0]],
  table_cell: (n) => [n.attrs.header ? "th" : "td", { style: `${CELL}; text-align: ${n.attrs.align ?? "left"}` }, 0],
  image: ({ attrs: { src, alt, title } }) => (isShown(src)
    ? ["img", { src, alt, title }]
    : ["span", { "data-src": src, "data-alt": alt, title }, `[图片：${alt || src}]`]),
  soft_break: (n) => ["span", n.attrs.cjk ? "" : " "],
}, {
  ...DOMSerializer.marksFromSchema(schema),
  link: ({ attrs: { href, title, kind } }) => [isPortable(href) ? "a" : "span",
    { [isPortable(href) ? "href" : "data-href"]: href, title, "data-kind": kind || null }, 0],
  code: () => ["code", { style: MONO }, 0],
});

/** 只有一段的内容粘回 Vermilion 时，把上面去掉的段落标签补回来。 */
export const restoreParagraph = (html) => html.replace(/<span (data-pm-slice=[\s\S]*)<\/span>/, "<p $1</p>");

// ---- 整理选中的内容 ----

/** 表格选了一部分时补成完整的格子；只选了一格里的字，就只要那些字。有序列表从中间选起时，编号接着原来的。 */
export function tidy(slice, view) {
  const { $from } = view.state.selection;
  // 单独复制一张图时，粘回来要是一张图，不能变成段落里的一串源码。
  if (slice.content.childCount === 1 && wholeDiagram(slice.content.firstChild)) return new Slice(slice.content, 0, 0);
  const { content, openStart, openEnd } = tidyLevel(slice.content, slice.openStart, slice.openEnd, $from, 1);
  return new Slice(content, openStart, openEnd);
}

function tidyLevel(fragment, openStart, openEnd, $from, depth) {
  const out = [];
  let start = openStart, end = openEnd;
  fragment.forEach((node, _offset, i) => {
    const first = i === 0 && openStart > 0, last = i === fragment.childCount - 1 && openEnd > 0;
    if (!first && !last) { out.push(node); return; }
    if (node.type === nodes.table) {
      const inCell = first && last && node.childCount === 1 && node.firstChild.childCount === 1;
      out.push(inCell ? nodes.paragraph.create(null, node.firstChild.firstChild.content) : wholeTable(node, first, last));
      if (first) start = inCell ? 1 : 0;
      if (last) end = inCell ? 1 : 0;
      return;
    }
    if (node.isTextblock) { out.push(node); return; }
    const inner = tidyLevel(node.content, first ? openStart - 1 : 0, last ? openEnd - 1 : 0, $from, depth + 1);
    const attrs = first && node.type === nodes.ordered_list ? { ...node.attrs, start: node.attrs.start + $from.index(depth) } : node.attrs;
    out.push(node.type.create(attrs, inner.content, node.marks));
    if (first) start = inner.openStart + 1;
    if (last) end = inner.openEnd + 1;
  });
  return { content: Fragment.from(out), openStart: start, openEnd: end };
}

function wholeTable(table, first, last) {
  const { aligns } = table.attrs;
  if (first && last && table.childCount === 1) {
    const chosen = [];
    table.firstChild.forEach((cell) => chosen.push(cell.attrs.align));
    return table.type.create({ aligns: chosen }, table.content);
  }
  const rows = [];
  table.forEach((row, _offset, i) => {
    const cells = [];
    row.forEach((cell) => cells.push(cell));
    const { header } = cells[0].attrs, missing = aligns.length - cells.length;
    const blank = (align) => nodes.table_cell.create({ header, align });
    if (missing && i === 0) cells.unshift(...aligns.slice(0, missing).map(blank));
    else if (missing) cells.push(...aligns.slice(-missing).map(blank));
    rows.push(row.copy(Fragment.from(cells)));
  });
  return table.copy(Fragment.from(rows));
}

// ---- 纯文本 ----

/** 粘贴到只收纯文本的地方：没有 Markdown 符号，列表带编号，表格用制表符分列。 */
export function plainText({ content }) {
  // 只选了一项里的字，就不要项目符号。
  let only = content;
  while (only.childCount === 1 && !only.firstChild.isTextblock) only = only.firstChild.content;
  return only.childCount === 1 && only.firstChild.isTextblock ? inlineText(only.firstChild) : blocksText(content, "\n\n");
}

function blocksText(content, separator) {
  const parts = [];
  content.forEach((node) => parts.push(blockText(node)));
  return parts.join(separator);
}

function blockText(node) {
  if (node.isText) return node.text;
  if (node.isInline) return leafText(node);
  if (node.isTextblock) return inlineText(node);
  if (node.type === nodes.horizontal_rule) return "---";
  if (node.type === nodes.table) return blocksText(node.content, "\n");
  if (node.type === nodes.table_row) return blocksText(node.content, "\t");
  if (!isList(node)) return blocksText(node.content, "\n\n");
  const items = [];
  node.forEach((item, _offset, i) => {
    const { checked } = item.attrs;
    const sign = node.type === nodes.ordered_list ? `${node.attrs.start + i}. ` : checked === null ? "- " : "";
    const box = checked === null ? "" : checked ? "☑ " : "☐ ";
    const body = blocksText(item.content, node.attrs.tight ? "\n" : "\n\n");
    items.push(sign + box + body.replace(/\n(?=[^\n])/g, `\n${" ".repeat(sign.length + box.length)}`));
  });
  return items.join(node.attrs.tight ? "\n" : "\n\n");
}

const inlineText = (node) => node.textBetween(0, node.content.size, "", leafText);
function leafText({ type, attrs }) {
  if (type === nodes.hard_break) return "\n";
  if (type === nodes.soft_break) return attrs.cjk ? "" : " ";
  return type === nodes.image ? attrs.alt : "";
}
