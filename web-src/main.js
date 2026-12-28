import { compare } from "./diff.js";
import { annotations, createEditor } from "./editor.js";
import { formatFor } from "./formats.js";
import { TextMap } from "./text.js";

const $ = (id) => document.getElementById(id);
const article = $("doc"), margin = $("margin"), tools = $("tools"), plus = $("plus"), outline = $("outline"), news = $("news");

let outbox = null;       // commit() 期间，消息先攒着，一起返回给 Swift
const post = (message) => (outbox ? outbox.push(message) : window.webkit.messageHandlers.vermilion.postMessage(JSON.stringify(message)));

let map;                 // TextMap，和当前正文对应
let format;              // 这份文件怎么读写，见 formats.js
let origin;              // 源码的行，以及每一块在哪几行
let generation = 0, version = 0, docId = null, mode = "read";
const canComment = () => mode === "review", canEdit = () => mode === "review" || mode === "edit";
let past = null;         // { map, difference }：上一轮看过的内容，和它到现在的改动
const places = new Map();   // 每份文件看到哪里了，切回来时接着看
let dirty = false, saveTimer = 0;
let items = [], activeId = null, commentsShown = true;
let earlier = [], client = "";   // 上一轮的批注和对方的回应，只看不改
let composer = null;     // { el, input, id, start, end, kind, original, timer, posted }
let plusBlock = null;

const el = (tag, className, text) => {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
};
const button = (text, action, className = "") => {
  const b = el("button", className, text);
  b.type = "button";
  b.addEventListener("click", (e) => { e.stopPropagation(); action(); });
  return b;
};
const decode = (s) => { try { return decodeURIComponent(s); } catch { return s; } };

const editor = createEditor(article, {
  onTransaction(tr) {
    if (!tr.docChanged) { if (tr.selectionSet) showTools(); return; }
    const old = map;
    map = new TextMap(tr.doc);
    // 靠着某一段的卡片也跟着走。
    for (const item of [...items, ...earlier]) {
      const range = item.near && old.range(item.near.start, item.near.end);
      if (!range) continue;
      const from = tr.mapping.map(range.from, 1), to = tr.mapping.map(range.to, -1);
      item.near = { start: map.offset(from), end: map.offset(Math.max(from, to)) };
    }
    // 划线跟着编辑走，把新位置记回批注。
    const placed = new Map(annotations.getState(view.state).list.map((a) => [a.id, a]));
    const follow = (item, id) => {
      const a = placed.get(id);
      if (a) Object.assign(item, a.from < a.to ? { start: map.offset(a.from), end: map.offset(a.to) } : { start: 0, end: 0 });
    };
    for (const item of items) if (!item.orphaned) follow(item, item.id);
    if (composer) follow(composer, "pending");
    layout();
    drawOutline();
    if (!tools.hidden) showTools();
    dirty = true;
    plus.hidden = true;
    clearTimeout(saveTimer);
    saveTimer = setTimeout(autosave, 800);
  },
  onOpenLink(href) {
    if (href.startsWith("#")) scrollToHeading(decode(href.slice(1)));
    else if (/^https?:/i.test(href)) post({ type: "openLink", url: href });
  },
  imageSource(src) {
    if (/^data:image\//i.test(src)) return { url: src };
    if (/^https?:/i.test(src)) { try { return { remote: new URL(src).host }; } catch { return { remote: src }; } }
    return { url: `vermilion-app://doc/${generation}?p=${encodeURIComponent(decode(src.split(/[?#]/)[0]))}` };
  },
  loadRemote: (url) => post({ type: "loadImage", url }),
  onLayout: () => layout(),
});
const view = editor.view;
map = new TextMap(view.state.doc);

// ---- 存盘 ----

function report() {
  let last = 1;
  const blocks = map.blocks.map(({ node, start, end }) => {
    const r = origin.ranges.get(node);
    const startLine = r ? r.from + 1 : last, endLine = r ? r.to : last;
    last = startLine;
    const block = { start, end, startLine, endLine };
    if (node.type.name === "front_matter" || (node.type.name === "code_block" && node.attrs.fence)) block.codeLine = startLine + 1;
    else if (node.type.name === "code_block") block.codeLine = startLine;
    return block;
  });
  const headings = [];
  map.blocks.forEach(({ node }) => {
    if (node.type.name === "heading") headings.push({ level: node.attrs.level, text: node.textContent, anchor: `h-${headings.length}` });
  });
  return { generation, text: map.text, blocks, headings };
}

/** 输入法还在选字时先不存，不然会把拼音写进文件。 */
function autosave() {
  if (view.composing) saveTimer = setTimeout(autosave, 800); else flush();
}

/** 改过的正文交给 Swift 写盘。发任何带位置的消息之前都要先调用，两边才对得上。 */
function flush() {
  clearTimeout(saveTimer);
  if (!dirty) return;
  dirty = false;
  const before = origin.lines.join("\n");
  const result = format.serialize(view.state.doc, origin);
  origin = format.index(view.state.doc, result);
  if (result.text === before) return;
  version += 1;
  const positions = Object.fromEntries(items.filter((i) => !i.orphaned).map((i) => [i.id, [i.start, i.end]]));
  post({ type: "edited", ...report(), version, markdown: result.text, positions });
}

// ---- 划线 ----

function paint() {
  const list = [];
  for (const item of [...items, ...(composer ? [{ ...composer, id: "pending", kind: "comment" }] : [])]) {
    const range = item.orphaned ? null : map.range(item.start, item.end);
    if (range) list.push({ id: item.id, kind: item.kind, ...range });
  }
  // 上一轮的批注平时不划线，免得和这一轮的混在一起，点到卡片才标出来。
  const old = earlier.find((i) => i.id === activeId && i.near), range = old && map.range(old.near.start, old.near.end);
  if (range) list.push({ id: old.id, kind: "comment", ...range });
  // 没有变化就不碰编辑器，免得打断输入法。
  const now = annotations.getState(view.state);
  if (now.active === activeId && now.hidden === !commentsShown && JSON.stringify(now.list) === JSON.stringify(list)) return;
  view.dispatch(view.state.tr.setMeta(annotations, { list, active: activeId, hidden: !commentsShown }).setMeta("addToHistory", false));
}

/** 一段文字在窗口里的位置。 */
function boxFor({ start, end }) {
  // 那一段的字删光了，就对着它原来的位置。
  const at = start === end && map.blocks.length ? map.position(start) : null;
  const range = at === null ? map.range(start, end) : { from: at, to: at };
  if (!range) return null;
  const a = view.coordsAtPos(range.from, 1), z = view.coordsAtPos(range.to, -1);
  return { top: a.top, left: a.left, bottom: z.bottom };
}

// ---- 批注卡片 ----

const LABELS = { comment: "", replace: "替换为", delete: "删除" };
const ANSWERS = { done: "已改", partial: "改了一部分", declined: "没有改", question: "想问你" };
const HINTS = { comment: "写批注", replace: "替换成什么" };

function ago(time) {
  const minutes = Math.floor((Date.now() - time) / 60000);
  if (!time || minutes < 1) return time ? "刚刚" : "";
  if (minutes < 60) return `${minutes}分钟`;
  return minutes < 1440 ? `${Math.floor(minutes / 60)}小时` : `${Math.floor(minutes / 1440)}天`;
}
function who(when, ...more) {
  const row = el("div", "who"), avatar = el("span", "avatar", "批");
  avatar.setAttribute("aria-hidden", "true");
  row.append(avatar, el("b", "", "我"), el("span", "when", when), ...more);
  return row;
}
setInterval(() => {
  for (const card of margin.querySelectorAll(".card")) {
    const item = items.find((i) => i.id === card.dataset.id);
    if (item) card.querySelector(".when").textContent = when(item);
  }
}, 60000);
const when = (item) => [ago(item.createdAt), item.isDraft && "草稿"].filter(Boolean).join(" · ");

/** 卡片该对着哪段文字。原文改掉了就对着原来那一段，找不到是 null。 */
const spot = (item) => item.near ?? (item.orphaned ? null : item);
const find = (id) => items.find((i) => i.id === id) ?? earlier.find((i) => i.id === id);

/** 上一轮的批注，下面接着对方的回应。 */
function earlierCard(item) {
  const card = el("div", "card earlier");
  if (item.text || item.quote) {
    const actions = el("div", "actions");
    if (canComment() && item.near?.end > item.near?.start) actions.append(button("接着批", () => followUp(item)));
    card.append(who("上一轮", actions));
    if (LABELS[item.kind]) card.append(el("div", "label", LABELS[item.kind]));
    if (item.moved && item.near) card.append(el("div", "label done", "原文已改"));
    if (item.moved || item.kind === "delete") card.append(quoteOf(item));
    if (item.text) card.append(el("div", "text", item.text), el("div", "more", "展开"));
  }
  for (const { status, message } of item.replies) {
    const reply = el("div", `reply ${status}`), row = el("div", "who"), avatar = el("span", "avatar", [...client][0] ?? "");
    avatar.setAttribute("aria-hidden", "true");
    row.append(avatar, el("b", "", client), el("span", "when", ANSWERS[status]));
    reply.append(row, el("div", "said", message));
    card.append(reply);
  }
  if (!item.replies.length) card.append(el("div", "reply label", `${client} 没有回应这条`));
  return card;
}

/** 在同一个地方再写一条，算这一轮的批注。 */
function followUp(item) {
  settle();
  openComposer({ start: item.near.start, end: item.near.end });
}

function quoteOf(item) {
  const quote = item.quote.length > 60 ? item.quote.slice(0, 60) + "…" : item.quote;
  return el("div", item.kind === "delete" ? "quote cut" : "quote", quote);
}

function drawCards() {
  const focused = document.activeElement?.dataset?.id;
  for (const node of margin.querySelectorAll(".card, .orphans, .pin")) node.remove();
  const all = [...earlier, ...items], orphans = all.filter((i) => !spot(i));
  if (orphans.length) margin.append(el("div", "orphans", canComment() ? "原文已变，找不到位置" : "这些批注的原文已经改掉"));
  for (const item of [...orphans, ...all.filter(spot).sort((a, b) => spot(a).start - spot(b).start)]) {
    if (composer?.id === item.id) continue;
    const card = item.replies ? earlierCard(item) : itemCard(item);
    card.dataset.id = item.id;
    card.tabIndex = 0;
    card.classList.toggle("active", item.id === activeId);
    card.addEventListener("click", () => activate(item.id, true));
    card.addEventListener("keydown", (e) => cardKey(e, card, item));
    margin.append(card);
    if (spot(item)) {
      // 窄窗口里卡片收起，页边留一个记号，点它打开。
      const pin = button("", () => activate(item.id === activeId ? null : item.id, false), "pin");
      pin.setAttribute("aria-label", `打开批注：${item.text || item.quote || item.replies?.[0].message}`);
      pin.dataset.id = item.id;
      margin.append(pin);
    }
    if (focused === item.id) card.focus({ preventScroll: true });
  }
  layout();
}

function itemCard(item) {
  const card = el("div", "card"), actions = el("div", "actions");
  card.classList.toggle("draft", item.isDraft);
  if (canComment() && item.kind !== "delete") actions.append(button("编辑", () => edit(item)));
  if (canComment()) actions.append(button("移除", () => { flush(); post({ type: "remove", id: item.id }); }));
  card.append(who(when(item), actions));
  if (LABELS[item.kind]) card.append(el("div", "label", LABELS[item.kind]));
  if (item.near) card.append(el("div", "label done", "原文已改"));
  if (item.orphaned || item.kind === "delete") card.append(quoteOf(item));
  if (item.text) card.append(el("div", "text", item.text), el("div", "more", "展开"));
  card.addEventListener("dblclick", () => { if (canComment() && item.kind !== "delete") edit(item); });
  return card;
}

function cardKey(e, card, item) {
  if (e.target !== card || e.metaKey || e.altKey) return;
  const move = { ArrowDown: "nextElementSibling", ArrowUp: "previousElementSibling" }[e.key];
  if (move) {
    let next = card[move];
    while (next && !next.matches(".card")) next = next[move];
    if (next) { next.focus({ preventScroll: true }); activate(next.dataset.id, true); }
  } else if (e.key === "Enter" && item.replies) { if (canComment() && item.near?.end > item.near?.start) followUp(item); }
  else if (e.key === "Enter" && canComment() && item.kind !== "delete") edit(item);
  else if (e.key === "Escape") { card.blur(); activate(null, false); }
  else return;
  e.preventDefault();
}

/** 卡片和划线对齐，挤在一起时依次下移。正在写的那条保持原位，别的让它。 */
function layout() {
  const narrow = document.body.clientWidth < 880;
  document.body.classList.toggle("narrow", narrow);
  const pageTop = narrow ? -window.scrollY : margin.getBoundingClientRect().top;
  const cards = [...margin.querySelectorAll(".card, .orphans, #composer")].map((node) => {
    const target = node.id === "composer" ? composer : find(node.dataset.id);
    const box = target && spot(target) ? boxFor(spot(target)) : null;
    return { node, box, want: box ? box.top - pageTop - (node.id === "composer" || node.matches(".card") ? 14 : 0) : 0, fixed: node.id === "composer" };
  });
  if (narrow) {
    for (const { node, box } of cards) {
      node.style.top = `${(box?.bottom ?? 0) - pageTop + 8}px`;
      node.style.left = `${Math.max(16, Math.min(box?.left ?? 16, document.body.clientWidth - 320))}px`;
    }
    let below = -Infinity;
    for (const pin of margin.querySelectorAll(".pin")) {
      const box = boxFor(spot(find(pin.dataset.id)));
      below = Math.max(below + 20, (box?.top ?? 0) - pageTop + 4);
      pin.style.top = `${below}px`;
      pin.style.left = `${article.getBoundingClientRect().right + 12}px`;
    }
    return;
  }
  for (const { node } of cards) {
    const text = node.querySelector(".text");
    if (text) node.classList.toggle("long", !node.classList.contains("active") && text.scrollHeight > text.clientHeight + 2);
  }
  cards.sort((a, b) => a.want - b.want);
  for (const c of cards) { c.node.style.left = "0"; c.height = c.node.offsetHeight; }
  const pivot = cards.findIndex((c) => c.fixed);
  let y = -Infinity;
  for (const c of cards.slice(Math.max(pivot, 0))) {
    y = Math.max(y, c.want);
    c.node.style.top = `${y}px`;
    y += c.height + 8;
  }
  let limit = pivot > 0 ? cards[pivot].want : 0;
  for (let i = pivot - 1; i >= 0; i--) {
    limit = Math.min(cards[i].want, limit - cards[i].height - 8);
    cards[i].node.style.top = `${limit}px`;
  }
}

function activate(id, scroll) {
  activeId = id;
  for (const card of margin.querySelectorAll(".card")) card.classList.toggle("active", card.dataset.id === id);
  paint();
  layout();
  const item = scroll && find(id), at = item && spot(item), box = at ? boxFor(at) : null;
  if (box && (box.top < 60 || box.top > innerHeight - 120)) scrollToY(box.top - innerHeight / 3);
}

const scrollToY = (y) => window.scrollTo({ top: window.scrollY + y, behavior: "smooth" });

function showComments(shown) {
  if (shown === commentsShown) return;
  commentsShown = shown;
  paint();
  rearrange(() => document.body.classList.toggle("quiet", !shown));
}

// ---- 写批注 ----

function openComposer({ id = null, start, end, kind = "comment", text = "" }) {
  closeComposer();
  showComments(true);
  const box = el("div");
  box.id = "composer";
  const input = el("textarea");
  input.setAttribute("aria-label", "批注内容");
  input.value = text;
  const row = el("div", "row");
  input.placeholder = HINTS[kind];
  row.append(button("取消", closeComposer), button("保存", save, "save"));
  box.append(who(""), input, row);
  composer = { el: box, input, id, start, end, kind, original: text, timer: 0, posted: false };
  margin.append(box);
  tools.hidden = plus.hidden = true;
  if (id) drawCards();
  input.addEventListener("input", onInput);
  input.addEventListener("keydown", onKey);
  paint();
  fit();
  input.focus({ preventScroll: true });
  const rect = box.getBoundingClientRect();
  if (rect.bottom > innerHeight - 16) window.scrollBy({ top: rect.bottom - innerHeight + 40 });
}

function fit() {
  const { input } = composer;
  input.style.height = "auto";
  input.style.height = `${input.scrollHeight + 2}px`;
  layout();
}

function onInput() {
  fit();
  clearTimeout(composer.timer);
  composer.timer = setTimeout(() => {
    flush();
    const { id, start, end, kind, input } = composer;
    post({ type: "compose", generation, id: id ?? undefined, start, end, kind, text: input.value });
    composer.posted = true;
  }, 400);
}

function onKey(e) {
  if (e.isComposing || e.keyCode === 229) return;   // 输入法还在选字
  if (e.key === "Escape") { e.preventDefault(); settle(); view.focus(); return; }
  // 回车保存，⇧回车换行，和 Claude Docs 一样；⌘回车也保存。
  if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); save(); }
}

function closeComposer() {
  if (!composer) return;
  clearTimeout(composer.timer);
  if (composer.posted) post({ type: "compose", generation, start: 0, end: 0, kind: "comment", text: "" });
  const { el: box, id } = composer;
  composer = null;
  box.remove();
  if (id) drawCards();
  paint();
}

/** 关掉输入框，发出要保存的内容；没写东西或没改动就什么都不发。 */
function finishComposer(finished) {
  if (!composer) return;
  flush();
  const { id, start, end, kind, input, original } = composer;
  const text = input.value;
  const keep = text.trim() !== "" && (text !== original || (finished && id !== null));
  const wasDraft = items.find((i) => i.id === id)?.isDraft ?? true;
  if (keep) composer.posted = false;   // 保存时 Swift 端会一并清掉正在写的那份
  closeComposer();
  if (keep) post({ type: "save", generation, id: id ?? undefined, start, end, kind, text, isDraft: finished ? false : wasDraft });
}
const save = () => finishComposer(true);
/** 按 Esc 或点了别处：写过的字存成草稿。 */
const settle = () => finishComposer(false);

function edit(item) {
  settle();
  const { start, end } = item.orphaned ? { start: 0, end: 0 } : item;
  openComposer({ id: item.id, start, end, kind: item.kind, text: item.text });
}

// ---- 选中文字后的工具条、段落加号 ----

const selected = () => {
  const { from, to, empty } = view.state.selection;
  if (!canEdit() || empty) return null;
  const start = map.offset(from), end = map.offset(to);
  return map.text.slice(start, end).trim() ? { start, end } : null;
};

let pressing = false;
function showTools() {
  const range = pressing || composer ? null : selected();
  tools.hidden = !range;
  openMenu(null);
  if (!range) return;
  const { on, level } = editor.current();
  $("style").textContent = level ? `标题 ${level}` : "正文";
  for (const b of tools.querySelectorAll("[data-mark]")) b.setAttribute("aria-pressed", on.includes(b.dataset.mark));
  const a = view.coordsAtPos(view.state.selection.from, 1), z = view.coordsAtPos(view.state.selection.to, -1);
  tools.style.top = `${window.scrollY + (a.top > 56 ? a.top - 46 : z.bottom + 8)}px`;
  tools.style.left = `${Math.max(8, Math.min(a.left, document.body.clientWidth - tools.offsetWidth - 8))}px`;
}

/** 打开工具条上的一个菜单，null 是全部收起。 */
function openMenu(name) {
  for (const b of tools.querySelectorAll("[data-menu]")) {
    const menu = $(`menu-${b.dataset.menu}`), open = b.dataset.menu === name;
    menu.hidden = !open;
    b.setAttribute("aria-expanded", open);
    if (open) menu.style.left = `${Math.min(b.offsetLeft, document.body.clientWidth - tools.offsetLeft - menu.offsetWidth - 8)}px`;
  }
  if (name === "link") { $("href").value = editor.current().href; $("href").focus(); $("href").select(); }
}
$("href").addEventListener("keydown", (e) => {
  if (e.isComposing || e.keyCode === 229) return;
  if (e.key === "Enter") editor.link(e.target.value.trim());
  else if (e.key === "Escape") { openMenu(null); view.focus(); }
  else return;
  e.preventDefault();
});

document.addEventListener("mousedown", (e) => {
  if (e.target.closest("#composer, #tools, #plus, #outline")) return;
  pressing = true;
  tools.hidden = true;
  settle();
  if (canEdit() && !e.shiftKey && e.target.closest("#doc p, #doc h1, #doc h2, #doc h3, #doc h4, #doc h5, #doc h6, #doc td, #doc th, #doc pre, #doc .line")) editor.focusAt(e);
}, true);
document.addEventListener("mouseup", (e) => {
  if (!pressing) return;
  pressing = false;
  setTimeout(() => {   // 等编辑器更新完选区
    showTools();
    const onDiagram = e.target.closest?.(".picture");
    if (!e.target.closest?.("#doc") || (!view.state.selection.empty && !onDiagram)) return;
    const hit = commentsShown && (onDiagram ? itemOnDiagram() : itemAt(e.clientX, e.clientY));
    if (hit) activate(hit.id, false);
    else if (activeId) activate(null, false);
  });
});

function itemAt(x, y) {
  const at = document.elementFromPoint(x, y)?.closest(".mark") && view.posAtCoords({ left: x, top: y });
  if (!at) return null;
  const offset = map.offset(at.pos);
  return items.filter((i) => !i.orphaned && offset >= i.start && offset <= i.end)
    .sort((a, b) => (a.end - a.start) - (b.end - b.start))[0];
}

/** 点图时整张图会选中，批在它源码上的第一条就是要找的。 */
function itemOnDiagram() {
  const { from, to } = view.state.selection, start = map.offset(from), end = map.offset(to);
  return items.find((i) => !i.orphaned && i.start < end && i.end > start);
}

tools.addEventListener("mousedown", (e) => { if (e.target.id !== "href") e.preventDefault(); });
tools.addEventListener("click", (e) => {
  const { kind, mark, menu, block } = e.target.closest("button")?.dataset ?? {};
  if (menu) { openMenu($(`menu-${menu}`).hidden ? menu : null); return; }
  const range = selected();
  if (!range) return;
  if (mark) { editor.toggle(mark); showTools(); }
  else if (block) { editor.block(block); showTools(); }
  else if (kind === "delete") {
    flush();
    tools.hidden = true;
    post({ type: "save", generation, ...range, kind, text: "", isDraft: false });
  } else if (kind) {
    openComposer({ ...range, kind, text: kind === "replace" ? map.text.slice(range.start, range.end).trim() : "" });
    composer.input.select();
  }
});

document.addEventListener("mousemove", (e) => {
  if (!canComment() || composer || pressing || e.target === plus) return;
  const at = e.target.closest?.("#doc") && view.posAtCoords({ left: e.clientX, top: e.clientY });
  const block = at && map.blockAt(at.pos);
  if (!block || block.start === block.end) {
    // 往左边空白处移动时留着加号，好让鼠标点得到。
    const box = plus.getBoundingClientRect();
    if (e.clientY < box.top - 8 || e.clientY > box.bottom + 8) plus.hidden = true;
    return;
  }
  plusBlock = block;
  plus.hidden = false;
  plus.style.top = `${window.scrollY + view.coordsAtPos(block.pos, 1).top - 2}px`;
  plus.style.left = `${article.getBoundingClientRect().left - 30}px`;
});
plus.addEventListener("click", () => {
  if (plusBlock && map.blocks.includes(plusBlock)) openComposer({ start: plusBlock.start, end: plusBlock.end });
});

// ---- 左侧目录 ----

let headings = [], outlineKey = "";
function drawOutline() {
  headings = map.blocks.filter((b) => b.node.type.name === "heading" && b.node.attrs.level <= 3);
  const key = JSON.stringify(headings.map((h) => [h.node.attrs.level, h.node.textContent]));
  if (key !== outlineKey) {
    outlineKey = key;
    outline.replaceChildren(...headings.map(({ node }, i) => {
      const b = button("", () => scrollToY(view.coordsAtPos(headings[i].pos, 1).top - 32), `l${node.attrs.level}`);
      b.append(el("i"), el("span", "", node.textContent || "（空标题）"));
      return b;
    }));
    outline.hidden = headings.length < 2;
  }
  markOutline();
}
/** 标出正在看的那一节。 */
function markOutline() {
  let low = 0, high = headings.length;
  while (low < high) {
    const mid = (low + high) >> 1;
    if (view.coordsAtPos(headings[mid].pos, 1).top < innerHeight / 3) low = mid + 1; else high = mid;
  }
  outline.querySelector(".here")?.classList.remove("here");
  outline.children[Math.max(0, low - 1)]?.classList.add("here");
}
let scrolling = false;
window.addEventListener("scroll", () => {
  if (scrolling) return;
  scrolling = true;
  requestAnimationFrame(() => { scrolling = false; markOutline(); });
}, { passive: true });

function scrollToHeading(name) {
  const slug = (text) => text.trim().toLowerCase().replace(/[^\p{L}\p{N}\s_-]/gu, "").replace(/\s/g, "-");
  const headings = map.blocks.filter((b) => b.node.type.name === "heading");
  const target = headings.find((b, i) => `h-${i}` === name || slug(b.node.textContent) === name.toLowerCase());
  if (target) scrollToY(view.coordsAtPos(target.pos, 1).top - 32);
}

// ---- 看着对方改 ----

/** 批注的原文被改掉以后，卡片还留在原来那一段旁边。返回那一段在新正文里的位置。 */
function whereItWas({ quote, prefix }) {
  if (!past) return null;
  if (past.to !== map) past = { map: past.map, to: map, difference: compare(past.map, map) };
  const { map: before, difference: { match, changed } } = past;
  let at = before.text.indexOf(prefix + quote);
  at = at < 0 ? before.text.indexOf(quote) : at + prefix.length;
  if (at < 0) return null;
  const old = before.blocks.findLastIndex((b) => b.start <= at);
  const now = changed.find((c) => c.old === old)?.index ?? match.findIndex((m) => m >= old);
  return now < 0 ? null : { start: map.blocks[now].start, end: map.blocks[now].end };
}

/** 视口里最上面的那一块，和它离顶端多远。 */
function reading() {
  if (!map.blocks.length || !window.scrollY) return null;
  let low = 0, high = map.blocks.length - 1;
  while (low < high) {
    const mid = (low + high) >> 1;
    if (view.coordsAtPos(map.blocks[mid].pos, 1).bottom < 0) low = mid + 1; else high = mid;
  }
  return { index: low, top: view.coordsAtPos(map.blocks[low].pos, 1).top };
}

/** 重新排版后，让刚才在看的那一块留在原处。它被改掉了，就用后面最近的一块。 */
function keepReading(spot, match) {
  if (!spot) return;
  let at = match.findIndex((old) => old >= spot.index);
  if (at < 0) at = map.blocks.length - 1;
  window.scrollBy({ top: view.coordsAtPos(map.blocks[at].pos, 1).top - spot.top, behavior: "instant" });
}

/** 做一件会改变正文宽度的事，正在看的那一块留在原处。 */
function rearrange(change) {
  const spot = reading();
  change();
  layout();
  keepReading(spot, map.blocks.map((_, i) => i));
}

let newsAt = null, newsTimer = 0;
function tell(text, block = null) {
  clearTimeout(newsTimer);
  news.textContent = text;
  news.hidden = false;
  newsAt = block;
  newsTimer = setTimeout(() => { news.hidden = true; }, block ? 15000 : 4000);
}
/** 改动在视口外面时，底下出一个提示，点它跳过去。不会自己滚动。 */
function announce(changed) {
  if (!changed.length) return;
  const tops = changed.map((i) => view.coordsAtPos(map.blocks[i].pos, 1).top);
  if (tops.some((t) => t > 0 && t < innerHeight - 40)) { news.hidden = true; return; }
  const below = tops.findIndex((t) => t > 0);
  tell(`${below < 0 ? "↑ 上面" : "↓ 下面"}刚改了 ${changed.length} 处`, map.blocks[changed[Math.max(below, 0)]]);
}
news.addEventListener("click", () => {
  if (newsAt && map.blocks.includes(newsAt)) scrollToY(view.coordsAtPos(newsAt.pos, 1).top - innerHeight / 3);
  news.hidden = true;
});
document.addEventListener("keydown", (e) => {
  if (mode !== "watch" || e.metaKey || e.ctrlKey || e.altKey || e.target.closest?.("#margin, #outline")) return;
  if (e.key.length === 1 && e.key !== " ") tell("正文锁住了，免得和对方互相覆盖。想自己改，点右上角的「自己改」");
});

// ---- 给 Swift 调用的接口 ----

window.vermilion = {
  load(json) {
    const next = JSON.parse(json);
    const same = next.docId === docId;
    if (same) { settle(); flush(); } else { closeComposer(); dirty = false; }
    const spot = same ? reading() : null, shown = map;
    if (docId && !same) places.set(docId, window.scrollY);
    ({ docId, generation, mode } = next);
    format = formatFor(docId);
    document.body.dataset.mode = mode;
    document.body.dataset.format = format.name;
    version = 0;
    tools.hidden = plus.hidden = true;
    const parsed = format.parse(next.markdown);
    origin = format.index(parsed.doc, parsed);
    items = same && mode !== "read" ? items.map((i) => ({ ...i, orphaned: true, near: null })) : [];   // 新位置由 Swift 端算好后送回来
    earlier = [];
    if (!same) activeId = null;
    editor.load(parsed.doc, canEdit());
    map = new TextMap(parsed.doc);
    drawCards();
    drawOutline();
    news.hidden = true;
    const latest = same ? compare(shown, map) : null, fresh = latest?.changed.map((c) => c.index) ?? [];
    past = null;
    if (typeof next.baseline === "string") {
      const before = new TextMap(format.parse(next.baseline).doc), difference = compare(before, map);
      past = { map: before, to: map, difference };
      editor.showChanges(map.blocks, difference, new Set(fresh));
    }
    layout();
    if (same) { keepReading(spot, latest.match); announce(fresh); } else window.scrollTo(0, places.get(docId) ?? 0);
    markOutline();
    post({ type: "rendered", ...report() });
  },
  setItems(json) {
    const next = JSON.parse(json);
    // 送回来的路上正文又改了：已有的批注以这边的位置为准。
    const stale = dirty || next.version !== version;
    const here = new Map(items.map((i) => [i.id, i]));
    items = next.items.map((i) => (stale && here.has(i.id) && !here.get(i.id).orphaned
      ? { ...i, start: here.get(i.id).start, end: here.get(i.id).end } : i));
    client = next.client;
    const placed = new Map(earlier.map((i) => [i.id, i]));   // 已经摆好的留在原处，正文可能又改了
    earlier = next.earlier.map((i) => {
      const old = placed.get(i.id), found = i.end > i.start;
      if (old) return { ...i, orphaned: true, near: old.near, moved: old.moved };
      return { ...i, orphaned: true, moved: !found, near: found ? { start: i.start, end: i.end } : i.quote && !i.isElsewhere ? whereItWas(i) : null };
    });
    if (!canComment()) for (const item of items) if (item.orphaned) item.near = whereItWas(item);
    drawCards();
    paint();
  },
  /** 收好正在写的批注和没存的正文，返回该处理的消息。 */
  commit() {
    outbox = [];
    settle();
    flush();
    const messages = outbox;
    outbox = null;
    return JSON.stringify(messages);
  },
  /** ⌘⌥M：批注选中的文字。 */
  comment() {
    const range = selected();
    if (range && canComment() && !composer) openComposer(range);
  },
  toggleComments() {
    settle();
    showComments(!commentsShown);
  },
  step(direction) {
    settle();
    showComments(true);
    const placed = [...earlier, ...items].filter(spot).sort((a, b) => spot(a).start - spot(b).start);
    if (!placed.length) return;
    const at = placed.findIndex((i) => i.id === activeId);
    const next = at < 0 ? (direction > 0 ? 0 : placed.length - 1) : (at + direction + placed.length) % placed.length;
    activate(placed[next].id, true);
  },
  /** 正文宽度：standard、medium、wide 或 fit，各是多宽写在 theme.css 里。 */
  setWidth(name) {
    rearrange(() => { document.body.dataset.width = name; });
    plus.hidden = true;
    if (!tools.hidden) showTools();
  },
  scrollTo: scrollToHeading,
  setImage(source, dataURL) {
    for (const node of article.querySelectorAll(".image")) {
      if (node.dataset.src === source) node.dispatchEvent(new CustomEvent("loaded", { detail: dataURL }));
    }
  },
};

window.addEventListener("resize", layout);
document.fonts?.ready.then(layout);
post({ type: "ready" });
