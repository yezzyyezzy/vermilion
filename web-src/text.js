// 全文文字和编辑器位置之间的换算。文字偏移是 UTF-16，和 Swift 端一致。
// 每个文字块（段落、标题、单元格、代码块）在编辑器里是连续的，图片和换行各占一个位置，所以块内只差一个常数。
export class TextMap {
  constructor(doc) {
    this.doc = doc;
    this.blocks = [];      // { node, pos, start, end }，pos 是块内第一个字的编辑器位置
    const parts = [];
    let length = 0;
    doc.descendants((node, pos) => {
      if (!node.isTextblock) return true;
      if (this.blocks.length) { parts.push("\n"); length += 1; }
      const text = node.textBetween(0, node.content.size, "", (leaf) => (leaf.type.name === "image" ? " " : "\n"));
      this.blocks.push({ node, pos: pos + 1, start: length, end: length + text.length });
      parts.push(text);
      length += text.length;
      return false;
    });
    this.text = parts.join("");
  }

  #last(test) {
    let low = 0, high = this.blocks.length;
    while (low < high) {
      const mid = (low + high) >> 1;
      if (test(this.blocks[mid])) low = mid + 1; else high = mid;
    }
    return this.blocks[low - 1];
  }

  offset(pos) {
    const b = this.#last((x) => x.pos <= pos);
    return b ? Math.min(b.start + pos - b.pos, b.end) : 0;
  }

  /** 文字范围对应的编辑器范围；空的或越界返回 null。 */
  range(start, end) {
    if (!(start < end) || end > this.text.length) return null;
    const a = this.#last((b) => b.start <= start), z = this.#last((b) => b.start < end);
    const from = a.pos + Math.min(start, a.end) - a.start, to = z.pos + Math.min(end, z.end) - z.start;
    return from < to ? { from, to } : null;
  }

  /** 文字偏移对应的编辑器位置。 */
  position(offset) {
    const b = this.#last((x) => x.start <= offset);
    return b.pos + Math.min(offset, b.end) - b.start;
  }

  blockAt(pos) { return this.#last((b) => b.pos <= pos + 1); }
}
