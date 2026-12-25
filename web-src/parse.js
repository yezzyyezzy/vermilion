import MarkdownIt from "markdown-it";
import { schema } from "./schema.js";

export const CJK = /[\u2E80-\u9FFF\uF900-\uFAFF\uFF00-\uFFEF\u3000-\u303F]/;
const md = new MarkdownIt({ html: false, linkify: true });
// 不把 report.md 这样的文件名认成网址。
md.linkify.set({ fuzzyLink: false, fuzzyEmail: false });

const { nodes, marks } = schema;

/**
 * 解析 Markdown。返回 doc，以及 ranges：每个块对应源码的哪几行 { from, to }，从 0 开始，不含末行。
 * 编辑时没动过的块，节点对象不会变，存盘时就按 ranges 原样抄回源码。
 */
export function parse(source, { frontMatter = true } = {}) {
  const lines = source.split("\n");
  const ranges = new Map();
  const children = [];
  let offset = 0;
  const front = frontMatter && /^---[ \t]*\n(?:([\s\S]*?)\n)?(?:---|\.\.\.)[ \t]*(?:\n|$)/.exec(source);
  if (front && front[1]?.trim()) {
    offset = front[0].replace(/\n$/, "").split("\n").length;
    const node = nodes.front_matter.create(null, schema.text(front[1]));
    ranges.set(node, { from: 0, to: offset });
    children.push(node);
  }
  const tokens = md.parse(lines.slice(offset).join("\n"), {});
  children.push(...new Builder(tokens, lines, offset, ranges).blocks());
  if (!children.some((n) => n.type !== nodes.front_matter)) {
    // 空文件也要有一段可以打字的地方，它占最后那个空行。
    const blank = nodes.paragraph.create();
    if (lines.length > offset) ranges.set(blank, { from: lines.length - 1, to: lines.length });
    children.push(blank);
  }
  return { doc: nodes.doc.create(null, children), lines, ranges };
}

class Builder {
  constructor(tokens, lines, offset, ranges) { Object.assign(this, { tokens, lines, offset, ranges, i: 0 }); }

  range(map) {
    let from = this.offset + map[0], to = Math.min(this.offset + map[1], this.lines.length);
    while (to > from + 1 && !this.lines[to - 1].trim()) to--;
    return { from, to };
  }

  add(node, map) {
    if (map) this.ranges.set(node, this.range(map));
    return node;
  }

  /** 读到对应的 _close 为止。 */
  blocks() {
    const out = [];
    while (this.i < this.tokens.length && this.tokens[this.i].nesting !== -1) out.push(this.block());
    this.i++;
    return out;
  }

  textblock(type, attrs, map) {
    this.i++;
    const inline = this.tokens[this.i++];
    this.i++;
    return this.add(type.create(attrs, inlineNodes(inline.children)), map ?? inline.map);
  }

  block() {
    const t = this.tokens[this.i];
    switch (t.type) {
      case "paragraph_open": return this.textblock(nodes.paragraph, null, t.map);
      case "heading_open":
        return this.textblock(nodes.heading, { level: Number(t.tag[1]), setext: t.markup === "=" || t.markup === "-" }, t.map);
      case "fence": case "code_block": {
        this.i++;
        const text = t.content.replace(/\n$/, "");
        const attrs = t.type === "fence" ? { info: t.info.trim(), fence: t.markup } : { fence: "" };
        return this.add(nodes.code_block.create(attrs, text ? schema.text(text) : null), t.map);
      }
      case "hr": this.i++; return this.add(nodes.horizontal_rule.create({ markup: this.lines[this.offset + t.map[0]].trim() }), t.map);
      case "blockquote_open": this.i++; return this.add(nodes.blockquote.create(null, fill(this.blocks())), t.map);
      case "bullet_list_open": case "ordered_list_open": {
        this.i++;
        const tight = isTight(this.tokens, this.i);
        const items = this.blocks();
        return this.add(t.type === "bullet_list_open"
          ? nodes.bullet_list.create({ bullet: t.markup, tight }, items)
          : nodes.ordered_list.create({ start: Number(t.attrGet("start") ?? 1), delimiter: t.markup, tight }, items), t.map);
      }
      case "list_item_open": { this.i++; return this.add(listItem(fill(this.blocks()), this.ranges), t.map); }
      case "table_open": return this.table(t);
      default: throw new Error(`没处理的语法：${t.type}`);
    }
  }

  table(open) {
    const rows = [], aligns = [];
    let cells = [];
    for (this.i++; this.tokens[this.i].type !== "table_close"; this.i++) {
      const t = this.tokens[this.i];
      if (t.type === "tr_open") cells = [];
      if (t.type === "th_open" || t.type === "td_open") {
        const align = /text-align:\s*(left|right|center)/.exec(t.attrGet("style") ?? "")?.[1] ?? null;
        if (t.type === "th_open") aligns.push(align);
        cells.push(nodes.table_cell.create({ header: t.type === "th_open", align }, inlineNodes(this.tokens[this.i + 1].children)));
      }
      if (t.type === "tr_close") {
        const line = open.map[0] + (rows.length ? rows.length + 1 : 0);
        const row = this.add(nodes.table_row.create(null, cells), [line, line + 1]);
        row.forEach((cell) => this.ranges.set(cell, this.ranges.get(row)));
        rows.push(row);
      }
    }
    this.i++;
    return this.add(nodes.table.create({ aligns }, rows), open.map);
  }
}

const fill = (content) => (content.length ? content : [nodes.paragraph.create()]);

function isTight(tokens, start) {
  for (let i = start, depth = 0; depth >= 0; i++) {
    const t = tokens[i];
    if (t.type === "paragraph_open" && depth === 1) return t.hidden;
    depth += t.nesting;
  }
  return true;
}

/** 「[ ] 」开头的是任务项。 */
function listItem(content, ranges) {
  const first = content[0], text = first.firstChild;
  const match = first.type === nodes.paragraph && text?.isText && !text.marks.length && /^\[([ xX])\] /.exec(text.text);
  if (!match) return nodes.list_item.create(null, content);
  const paragraph = first.copy(first.content.cut(4));
  if (ranges.has(first)) ranges.set(paragraph, ranges.get(first));
  return nodes.list_item.create({ checked: match[1] !== " " }, [paragraph, ...content.slice(1)]);
}

function inlineNodes(tokens) {
  const out = [];
  let active = [];
  const text = (value, extra = active) => {
    if (!value) return;
    const last = out[out.length - 1];
    const node = schema.text(value, extra);
    if (last?.isText && last.sameMarkup(node)) out[out.length - 1] = last.withText(last.text + value);
    else out.push(node);
  };
  tokens.forEach((t, i) => {
    switch (t.type) {
      case "text": case "text_special": text(t.content); break;
      case "code_inline": text(t.content, marks.code.create().addToSet(active)); break;
      case "softbreak": {
        const before = tokens[i - 1]?.content?.slice(-1) ?? "", after = tokens[i + 1]?.content?.[0] ?? "";
        out.push(nodes.soft_break.create({ cjk: CJK.test(before) && CJK.test(after) }, null, active));
        break;
      }
      case "hardbreak": out.push(nodes.hard_break.create({ markup: t.markup === "\\" ? "\\" : "  " }, null, active)); break;
      case "image": out.push(nodes.image.create({ src: t.attrGet("src"), alt: t.content, title: t.attrGet("title") }, null, active)); break;
      case "em_open": active = marks.em.create({ markup: t.markup }).addToSet(active); break;
      case "strong_open": active = marks.strong.create({ markup: t.markup }).addToSet(active); break;
      case "s_open": active = marks.strike.create().addToSet(active); break;
      case "link_open":
        active = marks.link.create({ href: t.attrGet("href"), title: t.attrGet("title"),
          kind: t.markup === "linkify" ? "bare" : t.markup === "autolink" ? "angle" : "" }).addToSet(active);
        break;
      case "em_close": active = marks.em.removeFromSet(active); break;
      case "strong_close": active = marks.strong.removeFromSet(active); break;
      case "s_close": active = marks.strike.removeFromSet(active); break;
      case "link_close": active = marks.link.removeFromSet(active); break;
      default: text(t.content);
    }
  });
  return out;
}
