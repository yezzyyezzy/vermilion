// 在 Worker 里给代码上色。算得太久时由 colors.js 直接结束掉，正文照常能用。
import { highlight } from "./highlight.js";

self.onmessage = ({ data: { id, text, language } }) => {
  let spans = [];
  try { spans = highlight(text, language); } catch { /* 当作不认识，不上色 */ }
  self.postMessage({ id, spans });
};
