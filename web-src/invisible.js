// 看不见、或者会让文字换顺序的字符。正文里标出它们的编号，免得看到的和文件里的不一样。

const ODD = /[\u00AD\u061C\u115F\u1160\u17B4\u17B5\u180E\u200B-\u200F\u202A-\u202E\u2060-\u206F\u3164\uFEFF\uFFA0\uFFF9-\uFFFB\u{E0000}-\u{E007F}]+|[\uFE00-\uFE0F\u{E0100}-\u{E01EF}]{2,}/gu;
// 表情和有些文字要靠连接符，旗帜表情要靠标签字符，那是正常写法。
const JOINER = /^[\u200C\u200D]$/;
const JOINED = /[\p{Extended_Pictographic}\p{Emoji_Modifier}\uFE0F\p{Script=Arabic}\p{Script=Devanagari}\p{Script=Bengali}\p{Script=Gurmukhi}\p{Script=Gujarati}\p{Script=Oriya}\p{Script=Tamil}\p{Script=Telugu}\p{Script=Kannada}\p{Script=Malayalam}\p{Script=Sinhala}\p{Script=Khmer}\p{Script=Mongolian}]$/u;
const FLAG = /^[\u{E0030}-\u{E0039}\u{E0061}-\u{E007A}]{1,6}\u{E007F}$/u;

const SHOWN = 3;
function label(run) {
  const codes = Array.from(run, (c) => `U+${c.codePointAt(0).toString(16).toUpperCase().padStart(4, "0")}`);
  return codes.length > SHOWN ? `${codes.slice(0, SHOWN).join(" ")} 等 ${codes.length} 个` : codes.join(" ");
}

/** 返回 [{ from, to, label }]，位置按 UTF-16 算。 */
export function invisibles(text) {
  const out = [];
  for (const { 0: run, index } of text.matchAll(ODD)) {
    const before = text.slice(Math.max(0, index - 2), index);
    if (JOINER.test(run) && JOINED.test(before)) continue;
    if (FLAG.test(run) && before === "\u{1F3F4}") continue;
    out.push({ from: index, to: index + run.length, label: label(run) });
  }
  return out;
}
