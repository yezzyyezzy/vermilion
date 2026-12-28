// 比较两版正文：先按文字块对齐，再在改过的块里找出增删的字。

const key = ({ node }) => `${node.type.name}|${node.attrs.level ?? ""}|${node.attrs.info ?? ""}|${node.content.toString()}`;
const words = (text) => text.match(/\p{Script=Han}|[\p{L}\p{N}_]+|\s+|[^]/gu) ?? [];
const LIMIT = 4e6;   // 逐格比较的上限，再大就按改动的多少来找
const FAR = 1500;    // 改动超过这么多处，就只按有没有出现过来判断

/** 返回 match：b 的每一项对应 a 的第几项，没有就是 -1。顺序一致。 */
function align(a, b) {
  const match = new Int32Array(b.length).fill(-1);
  let head = 0, tail = 0;
  while (head < Math.min(a.length, b.length) && a[head] === b[head]) { match[head] = head; head++; }
  while (tail < Math.min(a.length, b.length) - head && a[a.length - 1 - tail] === b[b.length - 1 - tail]) {
    tail++;
    match[b.length - tail] = a.length - tail;
  }
  const n = a.length - head - tail, m = b.length - head - tail;
  if (!n || !m) return match;
  if (n * m > LIMIT) {
    if (shortest(a.slice(head, head + n), b.slice(head, head + m), (i, j) => { match[head + j] = head + i; })) return settle(a, b, match);
    const at = new Map();
    for (let i = n - 1; i >= 0; i--) at.set(a[head + i], head + i);
    let last = head - 1;
    for (let j = head; j < head + m; j++) {
      const i = at.get(b[j]) ?? -1;
      if (i > last) match[j] = last = i;
    }
    return match;
  }
  const width = m + 1, best = new Uint16Array((n + 1) * width);
  for (let i = n - 1; i >= 0; i--) {
    for (let j = m - 1; j >= 0; j--) {
      best[i * width + j] = a[head + i] === b[head + j] ? best[(i + 1) * width + j + 1] + 1
        : Math.max(best[(i + 1) * width + j], best[i * width + j + 1]);
    }
  }
  for (let i = 0, j = 0; i < n && j < m;) {
    if (a[head + i] === b[head + j]) match[head + j++] = head + i++;
    else if (best[(i + 1) * width + j] >= best[i * width + j + 1]) i++;
    else j++;
  }
  return match;
}

/**
 * Myers 比较：耗时只和改了多少有关，长文档里改几处也很快，重复的内容不会配错。
 * 每找到一对相同的就调用 pair。改动太多时返回 false。
 */
function shortest(a, b, pair) {
  const ids = new Map(), number = (x) => ids.get(x) ?? (ids.set(x, ids.size), ids.size - 1);
  const p = Int32Array.from(a, number), q = Int32Array.from(b, number), n = p.length, m = q.length;
  const reach = new Int32Array(2 * FAR + 3), at = FAR + 1, steps = [];
  for (let d = 0; d <= FAR; d++) {
    steps.push(reach.slice(at - d - 1, at + d + 2));   // 走这一步之前，各条斜线到了哪里
    for (let k = -d; k <= d; k += 2) {
      let x = k === -d || (k !== d && reach[at + k - 1] < reach[at + k + 1]) ? reach[at + k + 1] : reach[at + k - 1] + 1;
      while (x < n && x - k < m && p[x] === q[x - k]) x++;
      reach[at + k] = x;
      if (k !== n - m || x < n) continue;
      for (let i = n, j = m; d >= 0; d--) {
        const before = steps[d], far = (l) => before[l + d + 1], l = i - j;
        const from = l === -d || (l !== d && far(l - 1) < far(l + 1)) ? l + 1 : l - 1;
        const x0 = d ? far(from) : 0, y0 = d ? x0 - from : 0;
        while (i > x0 && j > y0) pair(--i, --j);
        [i, j] = [x0, y0];
      }
      return true;
    }
  }
  return false;
}

/** 相同的几块挨着时，删掉哪一块都说得通。挑贴着新内容的那一块，两边就能配成「改了」，不是「加一块、删一块」。 */
function settle(a, b, match) {
  for (let j = 0; j + 1 < b.length; j++) {
    const first = match[j + 1];
    if (match[j] >= 0 || first < 0 || (j ? match[j - 1] : -1) !== first - 1) continue;   // 新加的，而且旧的那边没有空出来
    let end = j + 1;
    while (match[end] === first + end - j - 1 && b[end] === a[match[end] + 1] && match[end + 1] === match[end] + 1) end++;
    const spare = match[end] + 1;
    let next = end + 1;
    while (match[next] < 0) next++;
    if (spare < a.length && b[end] === a[spare] && match[next] !== spare) for (let i = j + 1; i <= end; i++) match[i]++;
  }
  return match;
}

/** 块内增删：added 是新文字里的范围，removed 是在新文字的哪个位置删了什么。差得太多返回 null，当成整块重写。 */
function within(before, after) {
  const a = words(before), b = words(after), match = align(a, b);
  const added = [], removed = [];
  let i = 0, at = 0, kept = 0;
  const cut = (to) => { if (to > i) removed.push({ at, text: a.slice(i, to).join("") }); };
  b.forEach((word, j) => {
    if (match[j] >= 0) { cut(match[j]); i = match[j] + 1; kept += word.trim().length; }
    else if (added.length && added[added.length - 1][1] === at) added[added.length - 1][1] += word.length;
    else added.push([at, at + word.length]);
    at += word.length;
  });
  cut(a.length);
  return kept < Math.max(before.length, after.length) * 0.3 ? null : { added, removed };
}

/**
 * 比较两个 TextMap。
 * match：新的每一块对应旧的第几块；changed：改过或新加的块；gone：整块删掉的，before 是它后面那一块。
 */
export function compare(before, after) {
  const match = align(before.blocks.map(key), after.blocks.map(key));
  const changed = [], gone = [];
  const slice = (map, i) => map.text.slice(map.blocks[i].start, map.blocks[i].end);
  let last = 0;   // 旧的还没处理的第一块
  for (let j = 0; j <= after.blocks.length;) {
    let end = j;
    while (end < after.blocks.length && match[end] < 0) end++;
    const until = end < after.blocks.length ? match[end] : before.blocks.length;
    // 两边都没对上的一段，挨个配对，多出来的算新加或删掉。
    for (; j < end; j++) {
      const old = last < until && before.blocks[last].node.type === after.blocks[j].node.type ? last++ : -1;
      changed.push({ index: j, old, ...(old >= 0 && within(slice(before, old), slice(after, j))) });
    }
    const lost = [];
    while (last < until) lost.push(slice(before, last++));
    if (lost.some((t) => t.trim())) gone.push({ before: end, text: lost.join("\n").trim() });
    last = until + 1;
    j = end + 1;
  }
  return { match, changed, gone };
}
