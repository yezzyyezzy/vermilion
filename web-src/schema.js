import { Schema } from "prosemirror-model";

const heading = (level) => ({ tag: `h${level}`, attrs: { level } });

export const schema = new Schema({
  nodes: {
    doc: { content: "front_matter? block+" },
    front_matter: { content: "text*", marks: "", code: true, defining: true, isolating: true,
      toDOM: () => ["pre", { class: "front" }, 0] },
    paragraph: { content: "inline*", group: "block", parseDOM: [{ tag: "p" }], toDOM: () => ["p", 0] },
    heading: { attrs: { level: { default: 1 }, setext: { default: false } }, content: "inline*", group: "block", defining: true,
      parseDOM: [1, 2, 3, 4, 5, 6].map(heading), toDOM: (n) => [`h${n.attrs.level}`, 0] },
    code_block: { attrs: { info: { default: "" }, fence: { default: "```" } }, content: "text*", marks: "", group: "block", code: true,
      defining: true, parseDOM: [{ tag: "pre", preserveWhitespace: "full" }], toDOM: () => ["pre", ["code", 0]] },
    blockquote: { content: "block+", group: "block", defining: true, parseDOM: [{ tag: "blockquote" }], toDOM: () => ["blockquote", 0] },
    bullet_list: { attrs: { bullet: { default: "-" }, tight: { default: true } }, content: "list_item+", group: "block",
      parseDOM: [{ tag: "ul" }], toDOM: (n) => ["ul", { class: n.attrs.tight ? "tight" : null }, 0] },
    ordered_list: { attrs: { start: { default: 1 }, delimiter: { default: "." }, tight: { default: true } }, content: "list_item+",
      group: "block", parseDOM: [{ tag: "ol", getAttrs: (d) => ({ start: d.start || 1 }) }],
      toDOM: (n) => ["ol", { start: n.attrs.start === 1 ? null : n.attrs.start, class: n.attrs.tight ? "tight" : null }, 0] },
    list_item: { attrs: { checked: { default: null } }, content: "block+", defining: true, parseDOM: [{ tag: "li" }], toDOM: () => ["li", 0] },
    horizontal_rule: { attrs: { markup: { default: "---" } }, group: "block", parseDOM: [{ tag: "hr" }], toDOM: () => ["hr"] },
    table: { content: "table_row+", group: "block", isolating: true, attrs: { aligns: { default: [] } },
      toDOM: () => ["div", { class: "table" }, ["table", ["tbody", 0]]] },
    table_row: { content: "table_cell+", toDOM: () => ["tr", 0] },
    table_cell: { attrs: { header: { default: false }, align: { default: null } }, content: "inline*", isolating: true,
      toDOM: (n) => [n.attrs.header ? "th" : "td", { class: n.attrs.align }, 0] },
    text: { group: "inline" },
    image: { inline: true, group: "inline", attrs: { src: {}, alt: { default: "" }, title: { default: null } },
      parseDOM: [{ tag: "img[src]", getAttrs: (d) => ({ src: d.getAttribute("src"), alt: d.alt, title: d.title || null }) }],
      toDOM: (n) => ["img", { alt: n.attrs.alt }] },
    hard_break: { inline: true, group: "inline", selectable: false, attrs: { markup: { default: "  " } }, parseDOM: [{ tag: "br" }],
      toDOM: () => ["br"] },
    // 源码里的折行。中文之间不显示空格，存盘时原样折行。
    soft_break: { inline: true, group: "inline", selectable: false, attrs: { cjk: { default: false } },
      toDOM: (n) => ["span", { class: n.attrs.cjk ? "fold" : "fold space" }] },
  },
  marks: {
    link: { attrs: { href: {}, title: { default: null }, kind: { default: "" } }, inclusive: false,
      parseDOM: [{ tag: "a[href]", getAttrs: (d) => ({ href: d.getAttribute("href"), title: d.title || null }) }],
      toDOM: (m) => ["a", { "data-href": m.attrs.href, title: "按住 ⌘ 点按打开" }, 0] },
    em: { attrs: { markup: { default: "*" } }, parseDOM: [{ tag: "i" }, { tag: "em" }], toDOM: () => ["em", 0] },
    strong: { attrs: { markup: { default: "**" } }, parseDOM: [{ tag: "b" }, { tag: "strong" }], toDOM: () => ["strong", 0] },
    strike: { parseDOM: [{ tag: "s" }, { tag: "del" }], toDOM: () => ["s", 0] },
    code: { inclusive: false, excludes: "_", parseDOM: [{ tag: "code" }], toDOM: () => ["code", 0] },
  },
});
