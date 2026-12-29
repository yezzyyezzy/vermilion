// 代码、JSON、YAML 这类按行看的文件。每行是一个文字块，所以全文文字就是源码本身，
// 批注定位、改动标记都和 Markdown 用同一套。
import { DOMSerializer, Fragment, Schema, Slice } from "prosemirror-model";
import { Plugin, PluginKey, TextSelection } from "prosemirror-state";
import { Decoration, DecorationSet } from "prosemirror-view";
import { colorsOf, knownColors } from "./colors.js";
import { invisibles } from "./invisible.js";

export const codeSchema = new Schema({
  nodes: {
    doc: { content: "line+", attrs: { language: { default: "" } } },
    line: { content: "text*", marks: "", code: true, parseDOM: [{ tag: "div.line", preserveWhitespace: "full" }], toDOM: () => ["div", { class: "line" }, 0] },
    text: {},
  },
});
const { line } = codeSchema.nodes;
const lineOf = (text) => line.create(null, text ? codeSchema.text(text) : null);
const linesOf = (text) => text.replace(/\r\n?/g, "\n").split("\n").map(lineOf);

// ---- 读写 ----

export const parseCode = (source, language = "") => ({ doc: codeSchema.nodes.doc.create({ language }, linesOf(source)) });

export function serializeCode(doc) {
  const lines = [];
  doc.forEach((node) => lines.push(node.textContent));
  return { text: lines.join("\n") };
}

export function indexCode(doc) {
  const ranges = new Map(), lines = [];
  doc.forEach((node) => {
    const from = lines.length;
    lines.push(...node.textContent.split("\n"));
    ranges.set(node, { from, to: lines.length });
  });
  return { lines, ranges };
}

// ---- 上色 ----

const LIMIT = 500000;   // 再长就不上色，免得打字卡
const colors = new PluginKey("colors");

const CROWDED = 2000;   // 一行里的颜色比这还多，就不给这一行上色，不然显示起来很慢
let last = null;         // 上次算好的 { language, lines: 每一行的文字 → 颜色 }

/** 整份一起认，跨行的注释和字符串才认得对，再拆到每一行。还没算好就返回 null。 */
function colorsByLine(doc) {
  const { language } = doc.attrs, { text } = serializeCode(doc);
  const spans = text.length > LIMIT ? [] : knownColors(text, language);
  if (!spans) return null;
  const out = Array.from({ length: doc.childCount }, () => []);
  const starts = [];
  let at = 0;
  doc.forEach((node) => { starts.push(at); at += node.content.size + 1; });
  for (const span of spans) {
    let low = 0, high = starts.length;
    while (low < high) { const mid = (low + high) >> 1; if (starts[mid] <= span.from) low = mid + 1; else high = mid; }
    for (let i = low - 1; i < starts.length && starts[i] < span.to; i++) {
      const from = Math.max(0, span.from - starts[i]), to = Math.min(doc.child(i).content.size, span.to - starts[i]);
      if (from < to) out[i].push({ from, to, class: span.class });
    }
  }
  last = { language, lines: new Map() };
  doc.forEach((node, _pos, i) => {
    if (out[i].length > CROWDED) out[i] = [];
    last.lines.set(node.textContent, out[i]);
  });
  return out;
}

/** 颜色还没算好时，没改过的行先用上次的，免得对方每改一处就闪一下。 */
function colorsForNow(doc) {
  const same = last?.language === doc.attrs.language ? last.lines : null, out = [];
  doc.forEach((node) => out.push(same?.get(node.textContent) ?? []));
  return out;
}

/**
 * 直接按行拼出装饰。DecorationSet.create 会拿每一行去比全部颜色，一万行就要一秒。
 * 颜色没变的行，编辑器自己比得出来，不会重画。
 */
function recolor(doc) {
  const spans = colorsByLine(doc) ?? colorsForNow(doc), children = [];
  doc.forEach((node, pos, i) => {
    const odd = invisibles(node.textContent);
    if (!spans[i].length && !odd.length) return;
    const local = [...spans[i].map((s) => Decoration.inline(s.from, s.to, { class: s.class })),
      ...odd.map((s) => Decoration.inline(s.from, s.to, { class: "odd", "data-code": s.label }))].sort((a, b) => a.from - b.from || a.to - b.to);
    children.push(pos, pos + node.nodeSize, new DecorationSet(local, []));
  });
  return new DecorationSet([], children);
}

function colorsReady(doc) {
  const { text } = serializeCode(doc);
  return text.length > LIMIT || knownColors(text, doc.attrs.language) !== undefined;
}

const colorPlugin = () => new Plugin({
  key: colors,
  state: {
    init: (_config, { doc }) => recolor(doc),
    apply: (tr, set) => tr.getMeta(colors) ?? set.map(tr.mapping, tr.doc),
  },
  props: { decorations(state) { return this.getState(state); } },
  view(view) {
    let timer = 0, gone = false;
    const wait = (delay) => {
      clearTimeout(timer);
      timer = setTimeout(async () => {
        const { doc } = view.state, { text } = serializeCode(doc);
        if (text.length <= LIMIT) await colorsOf(text, doc.attrs.language);
        if (gone || view.state.doc !== doc) return;   // 又改了，等下一次
        if (view.composing) { wait(150); return; }    // 输入法还在选字，先不碰
        view.dispatch(view.state.tr.setMeta(colors, recolor(doc)).setMeta("addToHistory", false));
      }, delay);
    };
    if (!colorsReady(view.state.doc)) wait(0);
    return {
      update(view, before) {
        if (view.state.doc === before.doc) return;
        wait(150);
      },
      destroy() { gone = true; clearTimeout(timer); },
    };
  },
});

// ---- 复制和粘贴：只有文字 ----

class CodeSerializer extends DOMSerializer {
  serializeFragment(fragment, { document: page = document } = {}) {
    // 只有一行时不用 pre，不然插进一句话中间会多出换行。
    const code = page.createElement("code");
    code.style.fontFamily = "Menlo, Consolas, monospace";
    code.textContent = textOf(fragment);
    const out = page.createDocumentFragment();
    if (fragment.childCount > 1) out.append(page.createElement("pre")), out.firstChild.append(code);
    else out.append(code);
    return out;
  }
}
const textOf = (fragment) => fragment.textBetween(0, fragment.size, "\n");

function insertText(view, tr, text) {
  if (text) view.dispatch(tr.replaceSelection(new Slice(Fragment.from(linesOf(text)), 1, 1)).scrollIntoView());
  return true;
}

const clipboardPlugin = () => new Plugin({
  props: {
    clipboardSerializer: new CodeSerializer({}, {}),
    clipboardTextSerializer: ({ content }) => textOf(content),
    handlePaste: (view, event) => insertText(view, view.state.tr, event.clipboardData?.getData("text/plain")),
    handleDrop(view, event) {
      const at = view.posAtCoords({ left: event.clientX, top: event.clientY });
      return !at || insertText(view, view.state.tr.setSelection(TextSelection.near(view.state.doc.resolve(at.pos))), event.dataTransfer?.getData("text/plain"));
    },
    attributes: ({ doc }) => ({ style: `--digits: ${String(doc.childCount).length}` }),
  },
});

export const codePlugins = () => [colorPlugin(), clipboardPlugin()];

// ---- 键盘 ----

/** 这份文件缩进用什么：制表符，或最常见的空格数。 */
export function indentUnit(doc) {
  const votes = new Map();
  let previous = 0;
  doc.forEach((node) => {
    const text = node.textContent;
    if (!text.trim()) return;
    if (text[0] === "\t") { votes.set("\t", (votes.get("\t") ?? 0) + 1); previous = 0; return; }
    const depth = /^ */.exec(text)[0].length, step = depth - previous;
    previous = depth;
    if (step > 1 && step <= 8) votes.set(" ".repeat(step), (votes.get(" ".repeat(step)) ?? 0) + 1);
  });
  return [...votes].sort((a, b) => b[1] - a[1])[0]?.[0] ?? "  ";
}

/** 换行时接着上一行的缩进。 */
function newline({ tr, selection: { $from } }, dispatch) {
  const lead = /^[ \t]*/.exec($from.parent.textContent)[0].slice(0, $from.parentOffset);
  dispatch?.(tr.replaceSelection(new Slice(Fragment.from([lineOf(""), lineOf(lead)]), 1, 1)).scrollIntoView());
  return true;
}

function eachLine({ doc, selection: { from, to, empty } }, visit) {
  doc.nodesBetween(from, to, (node, pos) => {
    // 选区只碰到下一行开头时，不算选了那一行。
    if (node.type === line && (empty || pos + 1 < to)) visit(node, pos + 1);
  });
}

function indent(state, dispatch) {
  const { tr, selection: { $from, $to, empty } } = state, unit = indentUnit(state.doc);
  if (empty || $from.sameParent($to)) tr.insertText(unit === "\t" ? unit : " ".repeat(unit.length - ($from.parentOffset % unit.length)));
  else eachLine(state, (node, pos) => { if (node.content.size) tr.insertText(unit, tr.mapping.map(pos)); });
  dispatch?.(tr.scrollIntoView());
  return true;
}

function outdent(state, dispatch) {
  const { tr } = state, unit = indentUnit(state.doc);
  eachLine(state, (node, pos) => {
    const extra = node.textContent[0] === "\t" ? 1 : Math.min(/^ */.exec(node.textContent)[0].length, unit === "\t" ? 4 : unit.length);
    if (extra) tr.delete(tr.mapping.map(pos), tr.mapping.map(pos + extra));
  });
  dispatch?.(tr);
  return true;
}

export const codeKeys = { Enter: newline, "Shift-Enter": newline, Tab: indent, "Shift-Tab": outdent };
