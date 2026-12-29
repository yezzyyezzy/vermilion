import { baseKeymap, chainCommands, exitCode, lift, setBlockType, toggleMark, wrapIn } from "prosemirror-commands";
import { history, redo, undo } from "prosemirror-history";
import { InputRule, inputRules, textblockTypeInputRule, wrappingInputRule } from "prosemirror-inputrules";
import { keymap } from "prosemirror-keymap";
import { Slice } from "prosemirror-model";
import { liftListItem, sinkListItem, splitListItem, wrapInList } from "prosemirror-schema-list";
import { EditorState, Plugin, PluginKey, TextSelection } from "prosemirror-state";
import { Decoration, DecorationSet, EditorView } from "prosemirror-view";
import { clipboardSerializer, loadedImages, plainText, restoreParagraph, tidy } from "./clipboard.js";
import { codeKeys, codePlugins, codeSchema } from "./code.js";
import { colorsOf, knownColors } from "./colors.js";
import { decorationSet } from "./decorate.js";
import { draw, drawnDiagram, isDark, isDiagram, onThemeChange } from "./diagram.js";
import { languageName } from "./highlight.js";
import { invisibles } from "./invisible.js";
import { CJK, parse } from "./parse.js";
import { schema } from "./schema.js";

const { nodes, marks } = schema;

// ---- 批注划线：编辑器的装饰层，不进文档，位置跟着编辑走 ----

export const annotations = new PluginKey("annotations");

/** 状态是 { list: [{ id, kind, from, to }], active, hidden }，用 setMeta 更新。 */
const annotationPlugin = () => new Plugin({
  key: annotations,
  state: {
    init: () => ({ list: [], active: null, hidden: false }),
    apply(tr, value) {
      let next = value;
      if (tr.docChanged) {
        next = { ...next, list: next.list.map((a) => ({ ...a, from: tr.mapping.map(a.from, 1), to: tr.mapping.map(a.to, -1) })) };
      }
      const meta = tr.getMeta(annotations);
      return meta ? { ...next, ...meta } : next;
    },
  },
  props: {
    decorations(state) {
      const { list, active, hidden } = annotations.getState(state);
      return decorationSet(state.doc, list.filter((a) => a.from < a.to && (!hidden || a.id === "pending")).map((a) =>
        Decoration.inline(a.from, a.to, { class: `mark ${a.kind}${a.id === active || a.id === "pending" ? " active" : ""}` })));
    },
  },
});

// ---- 上一轮之后改了哪里 ----

const changes = new PluginKey("changes");
const changesPlugin = () => new Plugin({
  key: changes,
  state: {
    init: () => DecorationSet.empty,
    apply: (tr, set) => tr.getMeta(changes) ?? set.map(tr.mapping, tr.doc),
  },
  props: { decorations(state) { return this.getState(state); } },
});

function removedMark(className, text) {
  return () => {
    const dom = document.createElement(className === "gone" ? "div" : "span");
    dom.className = className;
    dom.title = `删掉了：${text}`;
    dom.contentEditable = "false";
    return dom;
  };
}

/** 列表和引用各缩进多少，和 theme.css 里的一致。改动的竖线要退回这么多，才和正文左边对齐。 */
const INDENT = { list_item: "var(--step)", blockquote: "19px" };
function indentAt(at) {
  const steps = ["0px"];
  for (let d = at.depth; d > 0; d--) steps.push(INDENT[at.node(d).type.name] ?? []);
  return `calc(${steps.flat().join(" + ")})`;
}

/** changed、gone 来自 compare()；fresh 是刚刚改的块的序号。 */
function changeSet(doc, blocks, { changed, gone }, fresh) {
  const list = [];
  for (const { index, added, removed } of changed) {
    const { pos, node } = blocks[index];
    const name = `changed${added ? "" : " whole"}${fresh.has(index) ? " fresh" : ""}`;
    list.push(Decoration.node(pos - 1, pos - 1 + node.nodeSize, { class: name, style: `--indent: ${indentAt(doc.resolve(pos - 1))}` }));
    for (const [from, to] of added ?? []) list.push(Decoration.inline(pos + from, pos + to, { class: "added" }));
    for (const { at, text } of removed ?? []) if (text.trim()) list.push(Decoration.widget(pos + at, removedMark("cut-here", text), { side: -1, key: `${at}${text}` }));
  }
  for (const { before, text } of gone) {
    // 横线只画在最外层的块之间，不插进列表和表格里。
    const at = before < blocks.length ? doc.resolve(blocks[before].pos).before(1) : doc.content.size;
    list.push(Decoration.widget(at, removedMark("gone", text), { side: -1, key: `${at}${text}` }));
  }
  return decorationSet(doc, list);
}

// ---- 源码里有、排版后看不到的行 ----

const unseenLines = new PluginKey("unseen");
const unseenPlugin = () => new Plugin({
  key: unseenLines,
  state: {
    init: () => DecorationSet.empty,
    apply: (tr, set) => tr.getMeta(unseenLines) ?? set.map(tr.mapping, tr.doc),
  },
  props: { decorations(state) { return this.getState(state); } },
});

function unseenNote(list) {
  return () => {
    const dom = document.createElement("div"), title = document.createElement("b");
    dom.className = "unseen";
    dom.contentEditable = "false";
    title.textContent = "文件里还有这些内容，排版后不显示";
    dom.append(title);
    for (const { line, text } of list) {
      const row = document.createElement("div");
      row.textContent = `第 ${line} 行：${text}`;
      const odd = invisibles(row.textContent);
      if (odd.length) row.textContent += `（含隐藏字符 ${odd.map((s) => s.label).join("、")}）`;
      dom.append(row);
    }
    return dom;
  };
}

// ---- 对方正在处理的段落：先锁住，免得两边改到一处 ----

const locks = new PluginKey("locks");
const lockPlugin = (onLocked) => new Plugin({
  key: locks,
  state: {
    init: () => DecorationSet.empty,
    apply: (tr, set) => tr.getMeta(locks) ?? set.map(tr.mapping, tr.doc),
  },
  props: { decorations(state) { return this.getState(state); } },
  filterTransaction(tr, state) {
    if (!tr.docChanged) return true;
    const same = locks.getState(state).find().every(({ from, to }) =>
      tr.doc.slice(tr.mapping.map(from, 1), tr.mapping.map(to, -1)).eq(state.doc.slice(from, to)));
    if (!same) onLocked();
    return same;
  },
});

// ---- 装饰：代码上色、中文着重号 ----

const cache = new WeakMap();
/** 要上色的代码块用什么语言，不用上色就是空的。 */
const colorable = (node) => (node.type === nodes.code_block && node.content.size < 50000 ? node.attrs.info.split(/\s+/)[0] : "");
function spansFor(node) {
  if (cache.has(node)) return cache.get(node);
  const spans = [], lang = colorable(node);
  const ready = lang ? knownColors(node.textContent, lang) : [];
  spans.push(...(ready ?? []));
  node.forEach((child, offset) => {
    if (!child.isText) return;
    if (marks.em.isInSet(child.marks) && CJK.test(child.text)) spans.push({ from: offset, to: offset + child.nodeSize, class: "cjk" });
    for (const s of invisibles(child.text)) spans.push({ from: offset + s.from, to: offset + s.to, class: "odd", code: s.label });
  });
  if (ready) cache.set(node, spans);   // 颜色还在算的，先不记
  return spans;
}

const styles = new PluginKey("styles");
const stylePlugin = () => new Plugin({
  key: styles,
  view(view) {
    let timer = 0, gone = false;
    const asked = new Set();   // 正在算的代码，几段陆续算好时合起来更新一次
    const refresh = () => {
      clearTimeout(timer);
      timer = setTimeout(() => {
        if (gone) return;
        if (view.composing) { refresh(); return; }   // 输入法还在选字，先不碰
        view.dispatch(view.state.tr.setMeta(styles, style(view.state.doc)).setMeta("addToHistory", false));
      }, 30);
    };
    const ask = () => view.state.doc.descendants((node) => {
      const lang = colorable(node), text = lang && node.textContent, key = `${lang}\n${text}`;
      if (lang && !asked.has(key) && !knownColors(text, lang)) {
        asked.add(key);
        colorsOf(text, lang).then(() => { asked.delete(key); if (!gone) refresh(); });
      }
      return !node.isTextblock;
    });
    ask();
    return {
      update(_view, before) { if (view.state.doc !== before.doc) ask(); },
      destroy() { gone = true; clearTimeout(timer); },
    };
  },
  state: {
    init: (_config, state) => style(state.doc),
    apply(tr, set) {
      const ready = tr.getMeta(styles);
      if (ready) return ready;
      if (!tr.docChanged) return set;
      // 只重算碰到的块。
      let next = set.map(tr.mapping, tr.doc), from = tr.doc.content.size, to = 0;
      tr.mapping.maps.forEach((map, i) => map.forEach((_a, _b, start, end) => {
        const rest = tr.mapping.slice(i + 1);
        from = Math.min(from, rest.map(start, -1));
        to = Math.max(to, rest.map(end, 1));
      }));
      tr.doc.nodesBetween(Math.max(0, from - 1), Math.min(tr.doc.content.size, to + 1), (node, pos) => {
        if (!node.isTextblock) return true;
        next = next.remove(next.find(pos, pos + node.nodeSize).filter((d) => d.from >= pos && d.to <= pos + node.nodeSize)).add(tr.doc, decorate(node, pos));
        return false;
      });
      return next;
    },
  },
  props: { decorations(state) { return this.getState(state); } },
});

function decorate(node, pos) {
  const list = spansFor(node).map((s) => Decoration.inline(pos + 1 + s.from, pos + 1 + s.to, { class: s.class, ...(s.code && { "data-code": s.code }) }));
  const [lang, ...more] = node.type === nodes.code_block ? node.attrs.info.split(/\s+/) : [];
  if (lang) list.push(Decoration.node(pos, pos + node.nodeSize, { "data-lang": [languageName(lang) ?? lang, ...more].join(" ") }));
  return list;
}
function style(doc) {
  const all = [];
  doc.descendants((node, pos) => { if (!node.isTextblock) return true; all.push(...decorate(node, pos)); return false; });
  return decorationSet(doc, all);
}

// ---- 流程图：平时只看图，光标进到源码里时显示源码 ----

const diagrams = new PluginKey("diagrams");
const diagramPlugin = () => new Plugin({
  key: diagrams,
  state: {
    init: () => DecorationSet.empty,
    apply(tr, set) {
      if (!tr.selectionSet && !tr.docChanged) return set;
      const { from, to, empty } = tr.selection, list = [];
      tr.doc.nodesBetween(from, to, (node, pos) => {
        if (!isDiagram(node)) return !node.isTextblock;
        const start = pos + 1, end = pos + node.nodeSize - 1;
        const name = !empty && from <= start && to >= end ? "picked" : from >= start && to <= end ? "open" : null;
        if (name) list.push(Decoration.node(pos, pos + node.nodeSize, { class: name }));
        return false;
      });
      return decorationSet(tr.doc, list);
    },
  },
  props: { decorations(state) { return this.getState(state); } },
});

/** 源码始终在文档里，批注和编辑都针对它；收起时缩在图的左上角，划线和卡片仍能找到位置。 */
function diagramView(onLayout) {
  return (node, view, getPos) => {
    if (!isDiagram(node)) return undefined;   // 普通代码块照原样显示
    const make = (tag, className, parent) => {
      const el = document.createElement(tag);
      el.className = className;
      if (parent) parent.append(el);
      return el;
    };
    const dom = make("div", "diagram"), pre = make("pre", "", dom), contentDOM = make("code", "", pre);
    const picture = make("div", "picture", dom), note = make("div", "placeholder", dom), toggle = make("button", "toggle", dom);
    for (const el of [picture, note, toggle]) el.contentEditable = "false";
    pre.dataset.lang = "Mermaid";
    note.hidden = true;
    toggle.type = "button";
    const label = () => { toggle.textContent = dom.classList.contains("source") ? "收起源码" : "源码"; };
    label();

    let source = null, timer = 0, gone = false;
    const show = (result) => {
      if (gone) return;
      const failed = Boolean(result.error);
      dom.classList.toggle("drawn", !failed);
      note.hidden = !failed;
      if (failed) note.textContent = result.error;
      else {
        const img = document.createElement("img");
        img.alt = "流程图";
        img.draggable = false;
        img.width = result.width;
        img.height = result.height;
        img.style.minWidth = `${Math.round(result.width * 0.6)}px`;   // 太宽的图缩到六成为止，再宽就左右滚动
        img.src = (isDark() && result.dark) || result.light;
        picture.replaceChildren(img);
      }
      onLayout();
    };
    const refresh = (wait) => {
      clearTimeout(timer);
      const wanted = source;
      timer = setTimeout(() => draw(wanted).then((result) => { if (wanted === source) show(result); }), wait);
    };
    const themed = onThemeChange(() => refresh(0));
    const sync = (n, wait) => {
      if (n.textContent === source) return;
      source = n.textContent;
      const ready = drawnDiagram(source);
      if (ready && (!isDark() || ready.dark)) { clearTimeout(timer); show(ready); } else refresh(wait);   // 画过的马上放上去，页面不跳
    };
    sync(node, 0);

    picture.addEventListener("mousedown", (e) => {
      if (e.button) return;
      e.preventDefault();
      const y = window.scrollY, from = getPos() + 1;
      getSelection().selectAllChildren(contentDOM);
      if (view.editable) view.focus();
      view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, from, from + view.state.doc.nodeAt(from - 1).content.size)));
      if (window.scrollY !== y) window.scrollTo({ top: y, behavior: "instant" });
    });
    toggle.addEventListener("mousedown", (e) => e.preventDefault());
    toggle.addEventListener("click", () => { dom.classList.toggle("source"); label(); onLayout(); });

    return {
      dom, contentDOM,
      update(n) {
        if (!isDiagram(n)) return false;
        sync(n, 300);
        requestAnimationFrame(onLayout);   // 源码可能刚展开或收起
        return true;
      },
      stopEvent: (e) => !pre.contains(e.target) && e.type !== "copy" && e.type !== "cut",
      ignoreMutation: (m) => m.type !== "selection" && !contentDOM.contains(m.target),
      destroy() { gone = true; clearTimeout(timer); themed(); },
    };
  };
}

// ---- 键盘 ----

const inTable = (state) => state.selection.$from.parent.type === nodes.table_cell;

/** Tab 去下一格，在最后一格时加一行。 */
function nextCell(direction) {
  return (state, dispatch) => {
    if (!inTable(state)) return false;
    const { $from } = state.selection;
    const table = $from.node(-2), start = $from.start(-2), here = $from.before();
    const cells = [];
    table.descendants((n, pos) => { if (n.type === nodes.table_cell) cells.push(start + pos); return n.type === nodes.table_row; });
    const at = cells.indexOf(here) + direction;
    if (!dispatch) return true;
    const tr = state.tr;
    if (at < 0) return true;
    if (at >= cells.length) {
      const last = table.lastChild;
      const row = nodes.table_row.create(null, table.attrs.aligns.slice(0, last.childCount).map((align) => nodes.table_cell.create({ align })));
      tr.insert(start + table.content.size, row).setSelection(TextSelection.create(tr.doc, start + table.content.size + 2));
    } else {
      const cell = state.doc.nodeAt(cells[at]);
      tr.setSelection(TextSelection.create(tr.doc, cells[at] + 1, cells[at] + 1 + cell.content.size));
    }
    dispatch(tr.scrollIntoView());
    return true;
  };
}

/** 表格的列数不能变，不然 Markdown 写不出来。跨格删除等会弄坏表格的操作直接不做。 */
const tableGuard = new Plugin({
  filterTransaction(tr, state) {
    if (!tr.docChanged) return true;
    let ok = true;
    tr.doc.descendants((node) => {
      if (node.type !== nodes.table) return !node.isTextblock;
      node.forEach((row, _o, i) => {
        if (row.childCount !== node.attrs.aligns.length && !contains(state.doc, node)) ok = false;
        if (row.firstChild.attrs.header !== (i === 0)) ok = false;
      });
      return false;
    });
    return ok;
  },
});
function contains(doc, table) {
  let found = false;
  doc.descendants((n) => { if (n === table) found = true; return !found && !n.isTextblock; });
  return found;
}

const lineBreak = chainCommands(exitCode, (state, dispatch) => {
  if (inTable(state)) return true;
  dispatch?.(state.tr.replaceSelectionWith(nodes.hard_break.create()).scrollIntoView());
  return true;
});

const historyKeys = { "Mod-z": undo, "Mod-Shift-z": redo, "Mod-y": redo };
const keys = {
  "Mod-b": toggleMark(marks.strong), "Mod-i": toggleMark(marks.em), "Mod-e": toggleMark(marks.code),
  "Mod-Shift-x": toggleMark(marks.strike), "Mod-Shift-s": toggleMark(marks.strike),
  "Mod-Alt-0": setBlock("paragraph"),
  "Shift-Enter": lineBreak,
  Enter: chainCommands((state) => inTable(state), splitListItem(nodes.list_item, { checked: null })),
  Tab: chainCommands(nextCell(1), sinkListItem(nodes.list_item), () => true),
  "Shift-Tab": chainCommands(nextCell(-1), liftListItem(nodes.list_item), () => true),
};
for (const level of [1, 2, 3, 4, 5, 6]) keys[`Mod-Alt-${level}`] = setBlock(String(level));

const rules = inputRules({ rules: [
  textblockTypeInputRule(/^(#{1,6})\s$/, nodes.heading, (m) => ({ level: m[1].length })),
  textblockTypeInputRule(/^```$/, nodes.code_block),
  wrappingInputRule(/^\s*([-+*])\s$/, nodes.bullet_list, (m) => ({ bullet: m[1] })),
  wrappingInputRule(/^(\d+)\.\s$/, nodes.ordered_list, (m) => ({ start: Number(m[1]) }), (m, node) => node.childCount + node.attrs.start === Number(m[1])),
  wrappingInputRule(/^\s*>\s$/, nodes.blockquote),
  new InputRule(/^(?:---)$/, (state, _m, start, end) => state.doc.resolve(start).parent.type === nodes.paragraph
    ? state.tr.replaceRangeWith(start - 1, end + 1, nodes.horizontal_rule.create()).insert(start, nodes.paragraph.create()) : null),
] });

// ---- 有自己显示方式的节点 ----

function listItemView(node, view, getPos) {
  const dom = document.createElement("li");
  if (node.attrs.checked === null) return { dom, contentDOM: dom, update: (n) => n.type === node.type && n.attrs.checked === null };
  dom.className = node.attrs.checked ? "task done" : "task";
  const box = document.createElement("button");
  box.type = "button";
  box.className = "box";
  box.contentEditable = "false";
  box.textContent = node.attrs.checked ? "☑" : "☐";
  box.setAttribute("aria-label", node.attrs.checked ? "已完成" : "未完成");
  box.addEventListener("mousedown", (e) => {
    e.preventDefault();
    if (view.editable) view.dispatch(view.state.tr.setNodeMarkup(getPos(), null, { checked: !node.attrs.checked }));
  });
  const contentDOM = document.createElement("div");
  dom.append(box, contentDOM);
  return { dom, contentDOM, update: (n) => n.type === node.type && n.attrs.checked === node.attrs.checked,
    ignoreMutation: (m) => !contentDOM.contains(m.target) };
}

function frontMatterView() {
  const dom = document.createElement("details"), summary = document.createElement("summary"), contentDOM = document.createElement("pre");
  dom.className = "front";
  summary.textContent = "文档信息";
  summary.contentEditable = "false";
  dom.append(summary, contentDOM);
  return { dom, contentDOM, ignoreMutation: (m) => m.type === "attributes" || !contentDOM.contains(m.target) };
}

/** imageSource(src) 返回 { url } 或 { remote: 主机名 }；加载网络图片由 loadRemote(src) 发起。 */
function imageView({ imageSource, loadRemote, onLayout }) {
  return (node) => {
    const dom = document.createElement("span");
    dom.className = "image";
    const { src, alt, title } = node.attrs;
    const placeholder = (text) => {
      const box = document.createElement("span");
      box.className = "placeholder";
      box.textContent = text;
      dom.replaceChildren(box);
      return box;
    };
    const show = (url) => {
      const img = document.createElement("img");
      img.alt = alt;
      img.addEventListener("error", () => placeholder(`图片打不开：${alt || src}`));
      img.addEventListener("load", onLayout);
      img.src = url;
      img.title = [alt, title, src.slice(0, 300)].filter(Boolean).join("\n");
      dom.replaceChildren(img);
    };
    const source = imageSource(src);
    if (source.url) show(source.url);
    else {
      const box = placeholder(alt ? `网络图片：${alt}（${source.remote}） ` : `网络图片：${source.remote} `);
      const load = document.createElement("button");
      load.type = "button";
      load.textContent = "加载";
      load.addEventListener("mousedown", (e) => { e.preventDefault(); e.stopPropagation(); loadRemote(src); });
      box.append(load);
      dom.addEventListener("loaded", (e) => {
        if (!e.detail) { box.firstChild.data = "图片加载失败 "; return; }
        loadedImages.add(src);
        show(e.detail);
      });
    }
    dom.dataset.src = src;
    return { dom, ignoreMutation: () => true, stopEvent: (e) => e.type !== "dragstart", update: (n) => n.type === node.type && n.attrs.src === src && n.attrs.alt === alt && n.attrs.title === title };
  };
}

// ---- 工具条上的段落样式 ----

/** 列表和引用再点一次就取消；在另一种列表里就换成这一种。 */
function setBlock(name) {
  const command = blockCommand(name);
  // 任务项里放不下标题和引用，Markdown 写不出来。
  return (state, dispatch) => {
    const { $from } = state.selection;
    const inTask = $from.depth > 1 && $from.node(-1).type === nodes.list_item && $from.node(-1).attrs.checked !== null;
    return inTask && !name.endsWith("_list") && name !== "paragraph" ? false : command(state, dispatch);
  };
}

function blockCommand(name) {
  if (name === "paragraph") return setBlockType(nodes.paragraph);
  if (nodes[name] === undefined) return setBlockType(nodes.heading, { level: Number(name) });
  if (name === "blockquote") {
    return (state, dispatch) => {
      const { $from } = state.selection;
      for (let d = $from.depth; d > 0; d--) if ($from.node(d).type === nodes.blockquote) return lift(state, dispatch);
      return wrapIn(nodes.blockquote)(state, dispatch);
    };
  }
  return (state, dispatch) => {
    const { $from } = state.selection;
    for (let d = $from.depth; d > 0; d--) {
      const node = $from.node(d);
      if (node.type === nodes[name]) return liftListItem(nodes.list_item)(state, dispatch);
      if (node.type === nodes.bullet_list || node.type === nodes.ordered_list) {
        dispatch?.(state.tr.setNodeMarkup($from.before(d), nodes[name], { tight: node.attrs.tight }));
        return true;
      }
    }
    return wrapInList(nodes[name])(state, dispatch);
  };
}

const markdownClipboard = new Plugin({
  props: {
    transformCopied: tidy,
    clipboardSerializer,
    clipboardTextSerializer: plainText,
    transformPastedHTML: restoreParagraph,
    clipboardTextParser: (text) => {
      const { doc } = parse(text, { frontMatter: false });
      return new Slice(doc.content, 1, 1);
    },
  },
});

export function createEditor(place, { onTransaction, onOpenLink, onLocked, ...images }) {
  const plugins = (kind) => [annotationPlugin(), changesPlugin(), unseenPlugin(), lockPlugin(onLocked), ...(kind === codeSchema ? [...codePlugins(), keymap(codeKeys)]
    : [stylePlugin(), diagramPlugin(), markdownClipboard, tableGuard, rules, keymap(keys)]), history(), keymap(historyKeys), keymap(baseKeymap)];
  let editable = false;
  const view = new EditorView(place, {
    state: EditorState.create({ schema, plugins: plugins(schema) }),
    editable: () => editable,
    attributes: { spellcheck: "false", autocorrect: "off", "aria-label": "正文" },
    nodeViews: { code_block: diagramView(images.onLayout), image: imageView(images), list_item: listItemView, front_matter: frontMatterView },
    handleDOMEvents: { dragstart: (_v, e) => { e.preventDefault(); return true; } },
    handleClick(_view, _pos, event) {
      const link = event.target.closest?.("a[data-href]");
      if (!link || (editable && !event.metaKey)) return false;
      onOpenLink(link.dataset.href);
      return true;
    },
    dispatchTransaction(tr) {
      const { state, transactions } = view.state.applyTransaction(tr);
      view.updateState(state);
      if (transactions.length) onTransaction(tr);   // 不许改的地方，编辑器会把这次改动丢掉
    },
  });
  return {
    view,
    load(doc, canEdit) {
      editable = canEdit;
      view.updateState(EditorState.create({ doc, plugins: plugins(doc.type.schema) }));
    },
    setEditable(canEdit) {
      editable = canEdit;
      view.setProps({});   // 让编辑器重新看一遍能不能改
    },
    showChanges(blocks, difference, fresh) {
      const { tr, doc } = view.state;
      view.dispatch(tr.setMeta(changes, changeSet(doc, blocks, difference, fresh)).setMeta("addToHistory", false));
    },
    /** list 来自 unseen()。同一处的几行放在一起。 */
    showUnseen(list) {
      const { tr, doc } = view.state, starts = [], groups = new Map();
      doc.forEach((_node, pos) => starts.push(pos));
      for (const item of list) groups.set(item.before, [...(groups.get(item.before) ?? []), item]);
      const set = decorationSet(doc, [...groups].map(([before, lines]) =>
        Decoration.widget(starts[before] ?? doc.content.size, unseenNote(lines), { side: -1, key: JSON.stringify(lines), ignoreSelection: true })));
      view.dispatch(tr.setMeta(unseenLines, set).setMeta("addToHistory", false));
    },
    /** 锁住这几块，之前锁的放开。 */
    lock(blocks) {
      const { tr, doc } = view.state;
      const set = decorationSet(doc, blocks.map(({ pos, node }) => Decoration.node(pos - 1, pos - 1 + node.nodeSize, { class: "locked" })));
      view.dispatch(tr.setMeta(locks, set).setMeta("addToHistory", false));
    },
    select(anchor, head) {
      const { tr, doc } = view.state;
      view.dispatch(tr.setSelection(TextSelection.between(doc.resolve(anchor), doc.resolve(head))));
    },
    /** 编辑器得到焦点时，WebKit 会滚到光标处。先把光标放到要点的地方，页面就不会跳走。 */
    focusAt({ clientX: left, clientY: top }) {
      const at = view.posAtCoords({ left, top }), y = window.scrollY;
      if (!at || view.hasFocus()) return;
      // 先放 DOM 里的光标再要焦点，顺序反过来就会跳到文首。
      const { node, offset } = view.domAtPos(at.pos);
      getSelection().collapse(node, offset);
      view.focus();
      view.dispatch(view.state.tr.setSelection(TextSelection.near(view.state.doc.resolve(at.pos))));
      if (window.scrollY !== y) window.scrollTo({ top: y, behavior: "instant" });
    },
    toggle: (name) => { toggleMark(marks[name])(view.state, view.dispatch); view.focus(); },
    block: (name) => { setBlock(name)(view.state, view.dispatch); view.focus(); },
    /** 给选中的文字加链接，地址留空就去掉链接。 */
    link(href) {
      const { from, to } = view.state.selection;
      const tr = view.state.tr.removeMark(from, to, marks.link);
      view.dispatch(href ? tr.addMark(from, to, marks.link.create({ href })) : tr);
      view.focus();
    },
    /** 选中的文字现在是什么样式。 */
    current() {
      const { from, to, $from } = view.state.selection;
      const on = Object.keys(marks).filter((name) => view.state.doc.rangeHasMark(from, to, marks[name]));
      let href = "";
      view.state.doc.nodesBetween(from, to, (n) => { href ||= marks.link.isInSet(n.marks)?.attrs.href ?? ""; });
      return { on, href, level: $from.parent.type === nodes.heading ? $from.parent.attrs.level : 0 };
    },
  };
}
