import hljs from "highlight.js/lib/common";
import cmake from "highlight.js/lib/languages/cmake";
import dart from "highlight.js/lib/languages/dart";
import dockerfile from "highlight.js/lib/languages/dockerfile";
import groovy from "highlight.js/lib/languages/groovy";
import powershell from "highlight.js/lib/languages/powershell";
import properties from "highlight.js/lib/languages/properties";
import protobuf from "highlight.js/lib/languages/protobuf";
import scala from "highlight.js/lib/languages/scala";

for (const [name, language] of Object.entries({ cmake, dart, dockerfile, groovy, powershell, properties, protobuf, scala })) {
  hljs.registerLanguage(name, language);
}

const ENTITIES = { "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": '"', "&#x27;": "'" };

export const languageName = (language) => hljs.getLanguage(language)?.name;

/** 上色的范围 [{ from, to, class }]，里层的排在外层前面。不认识的语言返回空。 */
export function highlight(text, language) {
  const spans = [];
  if (!language || !hljs.getLanguage(language)) return spans;
  // 结果里只有 span 标签和几种转义。自己拆，不交给浏览器解析，那样会吞掉开头的空白。
  const open = [];
  let at = 0;
  for (const [piece, name] of hljs.highlight(text, { language, ignoreIllegals: true }).value.matchAll(/<span class="([^"]*)">|<\/span>|&[^;]+;|[^<&]+/g)) {
    if (name !== undefined) open.push({ from: at, class: name });
    else if (piece === "</span>") { const span = open.pop(); if (at > span.from) spans.push({ ...span, to: at }); }
    else at += (ENTITIES[piece] ?? piece).length;
  }
  return spans;
}
