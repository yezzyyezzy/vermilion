import { DecorationSet } from "prosemirror-view";

const byPosition = (a, b) => a.from - b.from || a.to - b.to;

/**
 * 和 DecorationSet.create 结果一样，但只走一遍。
 * create 会拿每一块去比全部装饰，文档长一倍就慢四倍，1 MB 的 Markdown 光这里就要半秒。
 */
export function decorationSet(doc, list) {
  return list.length ? build(doc, 0, [...list].sort(byPosition)) : DecorationSet.empty;
}

function build(node, start, list) {
  const local = [], children = [];
  let i = 0;
  node.forEach((child, offset) => {
    if (i >= list.length) return;
    const from = start + offset, to = from + child.nodeSize, inside = [];
    for (; i < list.length && list[i].from < to; i++) {
      // 完全在这一块里面的交给它，碰到边界或跨块的留在这一层。
      (!child.isLeaf && list[i].from > from && list[i].to < to ? inside : local).push(list[i]);
    }
    if (inside.length) children.push(offset, offset + child.nodeSize, build(child, from + 1, inside));
  });
  local.push(...list.slice(i));
  return new DecorationSet(local.map((d) => d.copy(d.from - start, d.to - start)).sort(byPosition), children);
}

