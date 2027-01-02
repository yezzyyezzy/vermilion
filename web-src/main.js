import { compare } from "./diff.js";
import { annotations, createEditor } from "./editor.js";
import { formatFor } from "./formats.js";
import { TextMap } from "./text.js";
import { unseen } from "./unseen.js";

const $ = (id) => document.getElementById(id);
const article = $("doc"), margin = $("margin"), tools = $("tools"), plus = $("plus"), outline = $("outline"), news = $("news");

let outbox = null;       // commit() 期间，消息先攒着，一起返回给 Swift
const post = (message) => (outbox ? outbox.push(message) : window.webkit.messageHandlers.vermilion.postMessage(JSON.stringify(message)));

let map;                 // TextMap，和当前正文对应
let format;              // 这份文件怎么读写，见 formats.js
let origin;              // 源码的行，以及每一块在哪几行
let generation = 0, version = 0, docId = null, mode = "read";
const setApproved = (on) => { approved = on; document.body.toggleAttribute("data-approved", on); };
const canComment = () => mode === "review", canEdit = () => (mode === "review" && !approved) || mode === "edit";
let past = null;         // { map, difference }：上一轮看过的内容，和它到现在的改动
const places = new Map();   // 每份文件看到哪里了，切回来时接着看
let dirty = false, saveTimer = 0;
let items = [], activeId = null, commentsShown = true;
let earlier = [], client = "";   // 上一轮的批注和对方的回应，只看不改
let composer = null;     // { el, input, id, replyTo, start, end, kind, original, timer, posted }
let live = false, approved = false;   // 实时批注；这一份已经通过：正文锁住，还能批注
let overall = null;      // 对整篇的意见，和批注一样能来回说
let waiting = 0;         // 用户正忙着，过一会儿再换上新内容
let lockTimer = 0, locked = "";
const unsaid = new Map();   // 写了一半、还没发出的回复，按文件和批注记着
const folds = new Map();    // 用户自己点过展开或收起的卡片，true 是展开；没点过的，选中时展开
let picking = null;         // 正在哪张卡片里拖着选字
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
  onLocked: () => tell(`${client} 正在处理这一段，等它改完再动`),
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

/** 排版后看不到的行，在原处标出来。 */
let unseenKey = "[]";
function showUnseen() {
  const list = format.name === "markdown" ? unseen(view.state.doc, origin) : [], key = JSON.stringify(list);
  if (key === unseenKey) return;
  unseenKey = key;
  editor.showUnseen(list);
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
  showUnseen();
  version += 1;
  const positions = Object.fromEntries(items.filter((i) => !i.orphaned).map((i) => [i.id, [i.start, i.end]]));
  post({ type: "edited", ...report(), version, markdown: result.text, positions });
}

// ---- 划线 ----

function paint() {
  const list = [];
  for (const item of [...items, ...(composer && !composer.replyTo ? [{ ...composer, id: "pending", kind: "comment" }] : [])]) {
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
  // 对整篇的意见放在最上面。
  if (!end) { const { top, left } = article.getBoundingClientRect(); return { top: top + 14, left, bottom: top }; }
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
function who(when, ...more) { return person("批", "我", when, ...more); }
function person(letter, name, when, ...more) {
  const row = el("div", "who"), avatar = el("span", "avatar", letter);
  avatar.setAttribute("aria-hidden", "true");
  row.append(avatar, el("b", "", name), el("span", "when", when), ...more);
  return row;
}
/** 对话里的一句，接在卡片下面。 */
function line({ mine, status, text }, when) {
  const node = el("div", mine ? "reply mine" : `reply ${status}`);
  node.append(mine ? who(when) : person([...client][0] ?? "", client, when), el("div", "said", text));
  return node;
}
setInterval(() => {
  for (const card of margin.querySelectorAll(".card")) {
    const item = items.find((i) => i.id === card.dataset.id);
    if (item) card.querySelector(".when").textContent = when(item);
    for (const node of card.querySelectorAll(".reply[data-at]")) node.querySelector(".when").textContent = said(JSON.parse(node.dataset.at));
  }
}, 60000);
const said = ({ at, status }) => [ANSWERS[status], ago(at)].filter(Boolean).join(" · ");
const when = (item) => [ago(item.createdAt), item.isDraft && "草稿"].filter(Boolean).join(" · ");

/** 卡片该对着哪段文字。原文改掉了就对着原来那一段，找不到是 null。 */
const spot = (item) => item.near ?? (item.orphaned ? null : item);
const find = (id) => (overall?.id === id ? overall : null) ?? items.find((i) => i.id === id) ?? earlier.find((i) => i.id === id);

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
    if (item.text) card.append(el("div", "text", item.text));
  }
  for (const { status, message } of item.replies) {
    card.append(line({ status, text: message }, ANSWERS[status]));
  }
  if (!item.replies.length) card.append(el("div", "reply label", `${client} 没有回应这条`));
  addToggle(card, item);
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

// ---- 长内容收起和展开 ----

const FOLDED = 6 * 20;   // 收起时每段最多 6 行，和 theme.css 一致
const foldKey = (id) => `${docId}\n${id}`;
const isOpen = (id) => folds.get(foldKey(id)) ?? id === activeId;

/** 展开和收起的小箭头接在最后一段文字下面。内容不长时不显示，见 layout。 */
function addToggle(card, item) {
  const toggle = button("", () => fold(item.id, !isOpen(item.id)), "more");
  toggle.innerHTML = '<svg viewBox="0 0 14 8" aria-hidden="true"><path d="M2 1.5l5 5 5-5"/></svg>';
  [...card.querySelectorAll(":scope > .text, :scope > .reply")].at(-1)?.after(toggle);
}

function fold(id, open) {
  folds.set(foldKey(id), open);
  layout();
  // 从很长的卡片底下收起，卡片会缩到视口上面去，把它带回来。
  const { top } = margin.querySelector(`.card[data-id="${CSS.escape(id)}"]`).getBoundingClientRect();
  if (!open && top < 0) window.scrollBy({ top: top - 60, behavior: "instant" });
}

/** 按收起还是展开摆好每张卡片。先全改完再量高度，卡片多时才不卡。 */
function foldCards() {
  const cards = [...margin.querySelectorAll(".card")];
  for (const card of cards) card.classList.toggle("open", isOpen(card.dataset.id));
  const long = cards.map((card) => card.querySelector(".fold") !== null || [...card.querySelectorAll(".text, .said")].some((t) => t.scrollHeight > FOLDED + 2));
  cards.forEach((card, i) => {
    const toggle = card.querySelector(".more"), open = card.classList.contains("open");
    if (!toggle) return;
    toggle.hidden = !long[i];
    toggle.title = open ? "收起" : "展开";
    toggle.setAttribute("aria-label", toggle.title);
    toggle.setAttribute("aria-expanded", open);
  });
}

// ---- 选中和复制卡片里的字 ----

const WORDS = ["text", "said", "quote"], WORDS_IN_CARD = WORDS.map((c) => `.card .${c}`).join();
const wordsAt = (node) => (node?.nodeType === Node.TEXT_NODE ? node.parentElement : node)?.closest?.(WORDS_IN_CARD);
/** 一张卡片里看得见的第一段和最后一段字。 */
function wordsOf(card) {
  const shown = [...card.querySelectorAll(WORDS_IN_CARD)].filter((w) => w.offsetHeight && w.firstChild);
  return [shown[0]?.firstChild, shown.at(-1)?.firstChild];
}

/** 卡片里选中的字，没有是 null。 */
function picked() {
  const s = getSelection();
  return s.rangeCount && !s.isCollapsed && margin.contains(s.anchorNode) && !composer?.el.contains(s.anchorNode) ? s : null;
}

/** 卡片要重画：记下选中的是哪几个字，返回的函数在新卡片上照样选中。 */
function keepPicked() {
  const s = picked();
  if (!s) return () => {};
  const mark = (node, offset) => {
    const words = wordsAt(node), card = words?.closest(".card"), name = WORDS.find((c) => words?.classList.contains(c));
    return words && { id: card.dataset.id, name, index: [...card.querySelectorAll(`.${name}`)].indexOf(words), offset: node === words && offset ? words.textContent.length : offset };
  };
  const ends = [mark(s.anchorNode, s.anchorOffset), mark(s.focusNode, s.focusOffset)];
  return () => {
    const [a, b] = ends.map((m) => m && margin.querySelector(`.card[data-id="${CSS.escape(m.id)}"]`)?.querySelectorAll(`.${m.name}`)[m.index]?.firstChild);
    if (a && b) s.setBaseAndExtent(a, Math.min(ends[0].offset, a.length), b, Math.min(ends[1].offset, b.length));
    if (picking) picking = a?.parentElement.closest(".card") ?? null;
  };
}

// 拖出卡片时只选到这张卡片的边上，不把正文和别的卡片也选进来。
// 指针在正文上时，WebKit 会把选区一直拉到卡片开头，所以按指针的位置算，不看它选到了哪里。
let pointer = { x: 0, y: 0 };
function confine() {
  const s = getSelection();
  if (!picking?.contains(s.anchorNode)) return;
  const box = picking.getBoundingClientRect(), { x, y } = pointer, [first, last] = wordsOf(picking);
  if (!first || (x > box.left + 16 && x < box.right - 16 && y > box.top && y < box.bottom)) return;
  const at = y < first.parentElement.getBoundingClientRect().top ? [first, 0]
    : y > last.parentElement.getBoundingClientRect().bottom ? [last, last.length]
    : [document.caretRangeFromPoint(Math.max(box.left + 17, Math.min(x, box.right - 17)), y)].map((r) => [r?.startContainer, r?.startOffset])[0];
  if (picking.contains(at[0]) && (s.focusNode !== at[0] || s.focusOffset !== at[1])) s.extend(...at);
}
document.addEventListener("mousemove", (e) => { pointer = { x: e.clientX, y: e.clientY }; }, true);
document.addEventListener("selectionchange", confine);
margin.addEventListener("dragstart", (e) => e.preventDefault());
margin.addEventListener("copy", (e) => {
  const s = !e.target.closest?.("#composer") && picked();
  if (!s) return;
  e.clipboardData.setData("text/plain", s.toString().trim());   // 只要字，不带卡片的字体和颜色
  e.preventDefault();
});

function drawCards() {
  const focused = document.activeElement?.dataset?.id, pickAgain = keepPicked();
  for (const node of margin.querySelectorAll(".card, .orphans, .pin")) node.remove();
  const all = [...(overall ? [overall] : []), ...earlier, ...items], orphans = all.filter((i) => !spot(i));
  if (orphans.length) margin.append(el("div", "orphans", canComment() ? "原文已变，找不到位置" : "这些批注的原文已经改掉"));
  for (const item of [...orphans, ...all.filter(spot).sort((a, b) => spot(a).start - spot(b).start)]) {
    if (composer?.id === item.id) continue;
    const card = item.replies ? earlierCard(item) : itemCard(item);
    card.dataset.id = item.id;
    card.tabIndex = 0;
    card.classList.toggle("active", item.id === activeId);
    card.addEventListener("click", (e) => {
      // 刚拖着选完字；或者正在写东西，点字多半是要双击选词，输入框留着。
      if (picked() || (composer && wordsAt(e.target))) return;
      activate(item.id, true);
    });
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
  pickAgain();
  layout();
}

function itemCard(item) {
  const card = el("div", "card"), actions = el("div", "actions");
  card.classList.toggle("draft", item.isDraft);
  const remove = () => { flush(); post({ type: "remove", id: item.id }); };
  if (canComment() && isSent(item)) {
    actions.append(button(unsaid.has(unsaidKey(item.id)) ? "接着写回复" : "回复", () => reply(item)));
    if (item.thread.canWithdraw && item !== overall) actions.append(button("收回", remove));
  } else if (canComment()) {
    if (item.kind !== "delete") actions.append(button("编辑", () => edit(item)));
    actions.append(button("移除", remove));
  }
  card.append(who(when(item), actions));
  if (item === overall) card.append(el("div", "label", "对整篇的意见"));
  if (LABELS[item.kind]) card.append(el("div", "label", LABELS[item.kind]));
  if (item.orphaned && item.near && !item.isMoving) card.append(el("div", "label done", "原文已改"));
  if (item.orphaned || item.kind === "delete") card.append(quoteOf(item));
  if (item.text) card.append(el("div", "text", item.text));
  if (item.thread) discussion(card, item);
  addToggle(card, item);
  card.addEventListener("dblclick", () => { if (canEditNote(item)) edit(item); });
  return card;
}

const isSent = (item) => item.thread?.said.length > 0;
const canEditNote = (item) => canComment() && !isSent(item) && item.kind !== "delete";
const STATES = { held: () => "还没送出", queued: () => "已送出，排队中", working: () => `${client} 正在处理`, taken: () => `${client} 已取走，还没回应`, unanswered: () => `${client} 漏掉了这条，回复一句就会再送` };

/** 三个跳动的点，表示对方正在做。 */
function dots() {
  const node = el("span", "dots");
  node.setAttribute("aria-hidden", "true");
  node.append(el("i"), el("i"), el("i"));
  return node;
}

/** 第一句就是批注本身，已经在卡片上了，这里接着放后面的来回和现在的状态。 */
function discussion(card, item) {
  const { state, said: lines } = item.thread, rest = lines.slice(1), older = rest.slice(0, -2);
  if (older.length) card.append(button(`还有 ${older.length} 句`, () => fold(item.id, true), "fold"));
  rest.forEach((l, i) => {
    const node = line(l, said(l));
    node.dataset.at = JSON.stringify({ at: l.at, status: l.status });
    node.classList.toggle("older", i < older.length);
    card.append(node);
  });
  if (STATES[state] && !item.isDraft) {
    const node = el("div", `state ${state}`, STATES[state]());
    if (state === "working") node.prepend(dots());
    card.append(node);
  }
  if (state === "answered" && rest.at(-1)?.status === "question" && canComment()) card.append(button("回答", () => reply(item), "answer"));
}

const unsaidKey = (id) => `${docId}\n${id}`;
function reportUnsaid() {
  if (live) post({ type: "unsaid", count: [...unsaid.keys()].filter((k) => k.startsWith(`${docId}\n`)).length });
}

/** 在卡片下面接着说。 */
function reply(item) {
  settle();
  activeId = item.id;
  openComposer({ replyTo: item.id, start: 0, end: 0, text: unsaid.get(unsaidKey(item.id)) ?? "" });
  for (const card of margin.querySelectorAll(".card")) card.classList.toggle("active", card.dataset.id === item.id);
  layout();
}

function cardKey(e, card, item) {
  if (e.target !== card) return;
  if ((e.metaKey || e.ctrlKey) && e.key === "a") {   // 全选只选这张卡片
    const [first, last] = wordsOf(card);
    margin.classList.add("picking");
    if (first) getSelection().setBaseAndExtent(first, 0, last, last.length);
    e.preventDefault();
    return;
  }
  if (e.metaKey || e.altKey) return;
  const move = { ArrowDown: "nextElementSibling", ArrowUp: "previousElementSibling" }[e.key];
  if (move) {
    let next = card[move];
    while (next && !next.matches(".card")) next = next[move];
    if (next) { next.focus({ preventScroll: true }); activate(next.dataset.id, true); }
  } else if (e.key === "Enter" && item.replies) { if (canComment() && item.near?.end > item.near?.start) followUp(item); }
  else if (e.key === "Enter" && isSent(item)) { if (canComment()) reply(item); }
  else if (e.key === "Enter" && canEditNote(item)) edit(item);
  else if (e.key === "Escape") { card.blur(); activate(null, false); }
  else return;
  e.preventDefault();
}

/** 卡片和划线对齐，挤在一起时依次下移。正在写的那条保持原位，别的让它。 */
function layout() {
  const narrow = document.body.clientWidth < 880;
  document.body.classList.toggle("narrow", narrow);
  const pageTop = narrow ? -window.scrollY : margin.getBoundingClientRect().top;
  // 回复框跟着它那张卡片，两个当一个排。
  const box = composer?.replyTo && composer.el, host = box && margin.querySelector(`.card[data-id="${CSS.escape(composer.replyTo)}"]`);
  foldCards();
  const cards = [...margin.querySelectorAll(".card, .orphans, #composer")].filter((node) => node !== box).map((node) => {
    const target = node.id === "composer" ? composer : find(node.dataset.id);
    const box = target && spot(target) ? boxFor(spot(target)) : null;
    return { node, box, want: box ? box.top - pageTop - (node.id === "composer" || node.matches(".card") ? 14 : 0) : 0, fixed: node.id === "composer" || node === host };
  });
  if (narrow) {
    for (const { node, box } of cards) {
      node.style.top = `${(box?.bottom ?? 0) - pageTop + 8}px`;
      node.style.left = `${Math.max(16, Math.min(box?.left ?? 16, document.body.clientWidth - 320))}px`;
    }
    if (host) {
      box.style.top = `${parseFloat(host.style.top) + host.offsetHeight + 8}px`;
      box.style.left = host.style.left;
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
  cards.sort((a, b) => a.want - b.want);
  for (const c of cards) { c.node.style.left = "0"; c.height = c.node.offsetHeight + (c.node === host ? box.offsetHeight + 8 : 0); }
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
  if (host) {
    box.style.top = `${parseFloat(host.style.top) + host.offsetHeight + 8}px`;
    box.style.left = "0";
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

function openComposer({ id = null, replyTo = null, start, end, kind = "comment", text = "" }) {
  closeComposer();
  showComments(true);
  const box = el("div");
  box.id = "composer";
  const input = el("textarea");
  input.setAttribute("aria-label", replyTo ? "回复内容" : "批注内容");
  input.value = text;
  const row = el("div", "row");
  input.placeholder = replyTo ? `回复 ${client}` : HINTS[kind];
  row.append(button("取消", cancel), button(replyTo ? "发送" : "保存", save, "save"));
  box.append(who(""), input, row);
  composer = { el: box, input, id, replyTo, start, end, kind, original: text, timer: 0, posted: false };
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
  if (composer.replyTo) return;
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

function cancel() {
  if (composer.replyTo) { unsaid.delete(unsaidKey(composer.replyTo)); reportUnsaid(); }
  closeComposer();
}

/** 发出回复。没点发送就先留着，下次打开接着写。 */
function finishReply(finished) {
  const { replyTo: id, input } = composer, text = input.value.trim();
  if (text && !finished) unsaid.set(unsaidKey(id), input.value); else unsaid.delete(unsaidKey(id));
  closeComposer();
  if (text && finished) { flush(); post({ type: "reply", id, text }); } else drawCards();
  reportUnsaid();
}

/** 关掉输入框，发出要保存的内容；没写东西或没改动就什么都不发。 */
function finishComposer(finished) {
  if (!composer) return;
  if (composer.replyTo) return finishReply(finished);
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
  if (!(canEdit() || canComment()) || empty) return null;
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
  // 展开、收起和选卡片里的字时，正在写的留着，可以边看边写、抄几个字过来。
  if (e.target.closest("#composer, #tools, #plus, #outline, .more, .fold")) return;
  const words = wordsAt(e.target);
  picking = words?.closest(".card") ?? null;
  margin.classList.toggle("picking", !!words);
  pressing = true;
  tools.hidden = true;
  if (words) return;
  settle();
  if (canEdit() && !e.shiftKey && e.target.closest("#doc p, #doc h1, #doc h2, #doc h3, #doc h4, #doc h5, #doc h6, #doc td, #doc th, #doc pre, #doc .line")) editor.focusAt(e);
}, true);
document.addEventListener("mouseup", (e) => {
  if (!pressing) return;
  pressing = false;
  if (picking) { confine(); picking = null; return; }
  setTimeout(() => {   // 等编辑器更新完选区
    showTools();
    const onDiagram = e.target.closest?.(".picture");
    if (!e.target.closest?.("#doc") || (!view.state.selection.empty && !onDiagram)) return;
    const hit = commentsShown && (onDiagram ? itemOnDiagram() : itemAt(e.clientX, e.clientY));
    if (hit) activate(hit.id, false);
    else if (activeId) activate(null, false);
  });
});

// 右键菜单打开后收不到 mouseup。
document.addEventListener("contextmenu", () => { pressing = false; picking = null; });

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
  plus.style.left = `${article.getBoundingClientRect().left - 36}px`;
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
  // 还在同一节就不碰，免得滚动时每一帧都重排目录。
  const now = outline.children[Math.max(0, low - 1)], before = outline.querySelector(".here");
  if (now === before) return;
  before?.classList.remove("here");
  now?.classList.add("here");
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

/** 重新排版前的一段文字，现在在哪。那一段改了就给整段，删了就给后面最近的一段。 */
function carry({ start, end }, before, { match, changed }) {
  const old = before.blocks.findLastIndex((b) => b.start <= start), quote = before.text.slice(start, end);
  const stayed = match.indexOf(old);
  if (stayed >= 0) {
    const by = map.blocks[stayed].start - before.blocks[old].start;
    if (map.text.slice(start + by, end + by) === quote) return { start: start + by, end: end + by };
  }
  let at = stayed >= 0 ? stayed : changed.find((c) => c.old === old)?.index ?? match.findIndex((m) => m >= old);
  if (at < 0) at = map.blocks.length - 1;
  const block = map.blocks.slice(at).find((b) => b.end > b.start) ?? map.blocks.findLast((b) => b.end > b.start);
  if (!block) return null;
  const inside = quote ? map.text.indexOf(quote, block.start) : -1;
  return inside >= 0 && inside + quote.length <= block.end ? { start: inside, end: inside + quote.length } : { start: block.start, end: block.end };
}

/** 光标在第几块的第几个字，重新排版后放回去。 */
function caret() {
  const { anchor, head } = view.state.selection;
  if (!view.hasFocus() && anchor === head) return null;
  return [anchor, head].map((pos) => {
    const block = map.blockAt(pos);
    return { index: Math.max(0, map.blocks.indexOf(block)), by: block ? pos - block.pos : 0 };
  });
}
function putCaret(spots, { match, changed }) {
  const [anchor, head] = spots.map(({ index: old, by }) => {
    let at = match.indexOf(old);
    if (at < 0) at = changed.find((c) => c.old === old)?.index ?? match.findIndex((m) => m >= old);
    const block = map.blocks[at < 0 ? map.blocks.length - 1 : at];
    return block.pos + Math.max(0, Math.min(by, block.node.content.size));
  });
  editor.select(anchor, head);
}

/** 对方正在处理的批注，它那几段先锁住。用户手上的字没存完就等一等。 */
function lock() {
  clearTimeout(lockTimer);
  if (view.composing || dirty) { lockTimer = setTimeout(lock, 300); return; }
  const ranges = canEdit() ? items.filter((i) => i.thread?.isLocked && spot(i)).map(spot) : [];
  const blocks = map.blocks.filter((b) => ranges.some((r) => b.start <= r.end && b.end >= r.start));
  const key = JSON.stringify([generation, blocks.map((b) => map.blocks.indexOf(b))]);
  if (key === locked || (!blocks.length && !article.querySelector(".locked"))) return;
  locked = key;
  editor.lock(blocks);
}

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

/** 做一件会让正文重新排版的事，正在看的那一块留在原处。 */
function rearrange(change) {
  const spot = reading();
  change();
  layout();
  keepReading(spot, map.blocks.map((_, i) => i));
}

/** 用户换了宽度、字体或字号。浮着的按钮要跟着正文挪。 */
function restyle(change) {
  rearrange(change);
  plus.hidden = true;
  if (!tools.hidden) showTools();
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
  if ((mode !== "watch" && !approved) || e.metaKey || e.ctrlKey || e.altKey || e.target.closest?.("#margin, #outline, #composer, #tools")) return;
  if (e.key.length === 1 && e.key !== " ") tell(approved ? "这份已经通过，正文锁着。选中文字就能接着批；想自己改，点右上角的「撤回通过」" : "正文锁住了，免得和对方互相覆盖。想自己改，点右上角的「自己改」");
});

/** 这份文件排不了版：清空正文，什么都不让改。 */
function giveUp() {
  clearTimeout(saveTimer);
  closeComposer();
  docId = null;
  dirty = live = false;
  mode = "read";
  setApproved(false);
  items = earlier = [];
  overall = past = activeId = null;
  tools.hidden = plus.hidden = true;
  document.body.dataset.mode = mode;
  format = formatFor("");
  const blank = format.parse("");
  origin = format.index(blank.doc, blank);
  editor.load(blank.doc, false);
  map = new TextMap(blank.doc);
  unseenKey = "[]";
  drawCards();
  drawOutline();
  tell("这份文件排不了版，没有打开。文件没有改动");
}

// ---- 给 Swift 调用的接口 ----

window.vermilion = {
  load(json) {
    const next = JSON.parse(json);
    const same = next.docId === docId;
    clearTimeout(waiting);
    // 正在打字或选字时先不换。手上的字交给 Swift 合并，它会再送一份合并好的来。
    if (same && next.isLive && (view.composing || pressing || dirty)) {
      if (!view.composing) flush();
      waiting = setTimeout(() => vermilion.load(json), 300);
      return;
    }
    const keep = same && live && next.isLive && next.mode === mode;   // 写了一半的批注和回复留在原处
    if (keep) flush(); else if (same) { settle(); flush(); } else { if (composer?.replyTo) settle(); closeComposer(); dirty = false; }
    const place = same ? reading() : null, shown = map, cursor = keep ? caret() : null, hadTools = keep && !tools.hidden;
    if (docId && !same) places.set(docId, window.scrollY);
    // 先全部读懂，再一起换上。中途出错时，不能留着上一份的正文，却当成这一份来存。
    let nextFormat, parsed, nextOrigin;
    try {
      nextFormat = formatFor(next.docId);
      parsed = nextFormat.parse(next.markdown);
      nextOrigin = nextFormat.index(parsed.doc, parsed);
      editor.load(parsed.doc, false);
    } catch (error) { giveUp(); throw error; }
    ({ docId, generation, mode, isLive: live } = next);
    setApproved(next.isApproved);
    format = nextFormat;
    origin = nextOrigin;
    document.body.dataset.mode = mode;
    document.body.dataset.format = format.name;
    version = 0;
    tools.hidden = plus.hidden = true;
    const before = same && mode !== "read" ? items : [];
    items = earlier = [];
    if (!same) overall = null;
    if (!same) activeId = null;
    editor.setEditable(canEdit());
    map = new TextMap(parsed.doc);
    unseenKey = "[]";
    showUnseen();
    const latest = same ? compare(shown, map) : null;
    // 新位置由 Swift 端算好后送回来，这之前先靠着原来那一段。
    items = before.map((i) => ({ ...i, orphaned: true, isMoving: true, near: live && spot(i) ? carry(spot(i), shown, latest) : null }));
    if (composer && !composer.replyTo) Object.assign(composer, carry(composer, shown, latest) ?? { start: 0, end: 0 });
    if (cursor && map.blocks.length) putCaret(cursor, latest);
    drawCards();
    paint();
    drawOutline();
    news.hidden = true;
    const fresh = latest?.changed.map((c) => c.index) ?? [];
    past = null;
    if (typeof next.baseline === "string") {
      const before = new TextMap(format.parse(next.baseline).doc), difference = compare(before, map);
      past = { map: before, to: map, difference };
      editor.showChanges(map.blocks, difference, new Set(fresh));
    }
    layout();
    if (same) { keepReading(place, latest.match); announce(fresh); } else window.scrollTo(0, places.get(docId) ?? 0);
    markOutline();
    if (hadTools) showTools();
    post({ type: "rendered", ...report() });
    reportUnsaid();
  },
  setItems(json) {
    const next = JSON.parse(json);
    // 送回来的路上正文又改了：已有的批注以这边的位置为准。
    const stale = dirty || next.version !== version;
    const here = new Map(items.map((i) => [i.id, i]));
    items = next.items.map((i) => (stale && here.has(i.id) && !here.get(i.id).orphaned
      ? { ...i, start: here.get(i.id).start, end: here.get(i.id).end } : i));
    client = next.client;
    if (approved !== next.isApproved) { setApproved(next.isApproved); editor.setEditable(canEdit()); }   // 又写了批注，就不算通过了
    const placed = new Map(earlier.map((i) => [i.id, i]));   // 已经摆好的留在原处，正文可能又改了
    earlier = next.earlier.map((i) => {
      const old = placed.get(i.id), found = i.end > i.start;
      if (old) return { ...i, orphaned: true, near: old.near, moved: old.moved };
      return { ...i, orphaned: true, moved: !found, near: found ? { start: i.start, end: i.end } : i.quote && !i.isElsewhere ? whereItWas(i) : null };
    });
    if (live || !canComment()) for (const item of items) if (item.orphaned) item.near = here.get(item.id)?.near ?? whereItWas(item);
    const all = next.overall;
    overall = all ? { id: "all", kind: "comment", text: all.said[0].text, createdAt: all.said[0].at, isDraft: false, thread: all, near: { start: 0, end: 0 } } : null;
    drawCards();
    paint();
    lock();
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
    const placed = [...(overall ? [overall] : []), ...earlier, ...items].filter(spot).sort((a, b) => spot(a).start - spot(b).start);
    if (!placed.length) return;
    const at = placed.findIndex((i) => i.id === activeId);
    const next = at < 0 ? (direction > 0 ? 0 : placed.length - 1) : (at + direction + placed.length) % placed.length;
    activate(placed[next].id, true);
  },
  /** 正文宽度：standard、medium、wide 或 fit，各是多宽写在 theme.css 里。 */
  setWidth(name) {
    restyle(() => { document.body.dataset.width = name; });
  },
  /** 正文字体：sans 或 serif。size 是正文字号，单位像素，标题、表格和代码按比例跟着变。 */
  setText(font, size) {
    restyle(() => {
      document.body.dataset.font = font;
      document.body.style.setProperty("--size", `${size}px`);
    });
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
