// 代码上色交给 Worker 去算，一段一段来。算出来以前先不带颜色显示，太久没算完就不上色。

const LIMIT = 2000;   // 毫秒
const KEEP = 3000;    // 记着最近这么多段。重新排版后代码大多没变，不用重新算
const NONE = [];

const known = new Map();      // 语言和内容 → [{ from, to, class }]
const waiting = new Map();    // 还没算完的 → Promise
const keyOf = (text, language) => `${language}\n${text}`;

/** 已经算好的颜色，没算过就是 undefined。 */
export const knownColors = (text, language) => known.get(keyOf(text, language));

/** 算一段的颜色。不会失败，算不出来就是空的。 */
export function colorsOf(text, language) {
  const key = keyOf(text, language), ready = known.get(key);
  if (ready) return Promise.resolve(ready);
  if (!waiting.has(key)) {
    waiting.set(key, ask(text, language).then((spans) => {
      waiting.delete(key);
      if (known.size >= KEEP) known.delete(known.keys().next().value);
      known.set(key, spans);
      return spans;
    }));
  }
  return waiting.get(key);
}

let worker = null, turn = Promise.resolve(), count = 0;
function ask(text, language) {
  turn = turn.then(() => new Promise((resolve) => {
    worker ??= new Worker("highlight.bundle.js");
    const id = ++count;
    const stop = () => { clearTimeout(timer); worker.terminate(); worker = null; resolve(NONE); };
    const timer = setTimeout(stop, LIMIT);
    worker.onerror = stop;
    worker.onmessage = ({ data }) => {
      if (data.id !== id) return;
      clearTimeout(timer);
      resolve(data.spans);
    };
    worker.postMessage({ id, text, language });
  }));
  return turn;
}
