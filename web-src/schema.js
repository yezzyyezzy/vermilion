import { Fragment, Schema } from "prosemirror-model";

const heading = (level) => ({ tag: `h${level}`, attrs: { level } });

/** 每列的对齐方式。和格子对不上就不当表格，免得坏掉的表格进到文档里。 */
function aligns(table) {
  try {
    const list = JSON.parse(table.dataset.aligns);
    return Array.isArray(list) && [...table.rows].every((row) => row.cells.length === list.length) && list;
  } catch { return false; }
}
const tight = (list) => list.dataset.loose === undefined;

// parseDOM 里带 data- 的写法只认 Vermilion 自己复制出来的内容，见 clipboard.js。
export const schema = new Schema({
  nodes: {
    doc: { content: "front_matter? block+" },
    front_matter: { content: "text*", marks: "", code: true, defining: true, isolating: true,
      toDOM: () => ["pre", { class: "front" }, 0] },
    paragraph: { content: "inline*", group: "block", parseDOM: [{ tag: "p" }], toDOM: () => ["p", 0] },
    heading: { attrs: { level: { default: 1 }, setext: { default: false } }, content: "inline*", group: "block", defining: true,
      parseDOM: [1, 2, 3, 4, 5, 6].map(heading), toDOM: (n) => [`h${n.attrs.level}`, 0] },
    code_block: { attrs: { info: { default: "" }, fence: { default: "```" } }, content: "text*", marks: "", group: "block", code: true,
      defining: true,
      parseDOM: [{ tag: "pre", preserveWhitespace: "full", getAttrs: (d) => ({ info: d.dataset.info ?? "" }) },
        { tag: "img[data-diagram]", getAttrs: (d) => ({ info: d.dataset.info }), getContent: (d, s) => Fragment.from(s.text(d.dataset.diagram)) }],
      toDOM: () => ["pre", ["code", 0]] },
    blockquote: { content: "block+", group: "block", defining: true, parseDOM: [{ tag: "blockquote" }], toDOM: () => ["blockquote", 0] },
    bullet_list: { attrs: { bullet: { default: "-" }, tight: { default: true } }, content: "list_item+", group: "block",
      parseDOM: [{ tag: "ul", getAttrs: (d) => ({ tight: tight(d) }) }], toDOM: (n) => ["ul", { class: n.attrs.tight ? "tight" : null }, 0] },
    ordered_list: { attrs: { start: { default: 1 }, delimiter: { default: "." }, tight: { default: true } }, content: "list_item+",
      group: "block", parseDOM: [{ tag: "ol", getAttrs: (d) => ({ start: d.start || 1, tight: tight(d) }) }],
      toDOM: (n) => ["ol", { start: n.attrs.start === 1 ? null : n.attrs.start, class: n.attrs.tight ? "tight" : null }, 0] },
    list_item: { attrs: { checked: { default: null } }, content: "block+", defining: true,
      parseDOM: [{ tag: "span[data-box]", ignore: true },
        { tag: "li", getAttrs: (d) => ({ checked: d.dataset.checked ? d.dataset.checked === "true" : null }) }],
      toDOM: () => ["li", 0] },
    horizontal_rule: { attrs: { markup: { default: "---" } }, group: "block", parseDOM: [{ tag: "hr" }], toDOM: () => ["hr"] },
    table: { content: "table_row+", group: "block", isolating: true, attrs: { aligns: { default: [] } },
      parseDOM: [{ tag: "table[data-aligns]", getAttrs: (d) => aligns(d) && { aligns: aligns(d) } }],
      toDOM: () => ["div", { class: "table" }, ["table", ["tbody", 0]]] },
    table_row: { content: "table_cell+", parseDOM: [{ tag: "tr", context: "table/" }], toDOM: () => ["tr", 0] },
    table_cell: { attrs: { header: { default: false }, align: { default: null } }, content: "inline*", isolating: true,
      parseDOM: [{ tag: "th, td", context: "table_row/",
        getAttrs: (d) => ({ header: d.parentNode.rowIndex === 0, align: aligns(d.closest("table"))[d.cellIndex] ?? null }) }],
      toDOM: (n) => [n.attrs.header ? "th" : "td", { class: n.attrs.align }, 0] },
    text: { group: "inline" },
    image: { inline: true, group: "inline", attrs: { src: {}, alt: { default: "" }, title: { default: null } },
      parseDOM: [{ tag: "img[src]", getAttrs: (d) => ({ src: d.getAttribute("src"), alt: d.alt, title: d.title || null }) },
        { tag: "span[data-src][data-alt]", getAttrs: (d) => ({ src: d.dataset.src, alt: d.dataset.alt, title: d.title || null }) }],
      toDOM: (n) => ["img", { alt: n.attrs.alt }] },
    hard_break: { inline: true, group: "inline", selectable: false, attrs: { markup: { default: "  " } }, parseDOM: [{ tag: "br" }],
      toDOM: () => ["br"] },
    // 源码里的折行。中文之间不显示空格，存盘时原样折行。
    soft_break: { inline: true, group: "inline", selectable: false, attrs: { cjk: { default: false } },
      toDOM: (n) => ["span", { class: n.attrs.cjk ? "fold" : "fold space" }] },
  },
  marks: {
    link: { attrs: { href: {}, title: { default: null }, kind: { default: "" } }, inclusive: false,
      parseDOM: [{ tag: "a[href], span[data-href]",
        getAttrs: (d) => ({ href: d.dataset.href ?? d.getAttribute("href"), title: d.title || null, kind: d.dataset.kind ?? "" }) }],
      toDOM: ({ attrs: { href, title } }) => ["a", { "data-href": href, title: [title, href, "按住 ⌘ 点按打开"].filter(Boolean).join("\n") }, 0] },
    em: { attrs: { markup: { default: "*" } }, parseDOM: [{ tag: "i" }, { tag: "em" }], toDOM: () => ["em", 0] },
    strong: { attrs: { markup: { default: "**" } }, parseDOM: [{ tag: "b" }, { tag: "strong" }], toDOM: () => ["strong", 0] },
    strike: { parseDOM: [{ tag: "s" }, { tag: "del" }], toDOM: () => ["s", 0] },
    code: { inclusive: false, excludes: "_", parseDOM: [{ tag: "code" }], toDOM: () => ["code", 0] },
  },
});
