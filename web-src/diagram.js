// Mermaid 流程图。正文里有图时才启动 Worker，画好的图按源码缓存。
// 图以 <img> 显示，里面的脚本和外部地址都不起作用。

const LIMIT = 10000;   // 毫秒。画不完就放弃，免得一张图拖住整个窗口
const KEEP = 60;       // 编辑时每改一次就多一张，只留最近的
const dark = matchMedia("(prefers-color-scheme: dark)");

export const isDiagram = (node) => node.type.name === "code_block" && /^mermaid(\s|$)/i.test(node.attrs.info);

const drawn = new Map();   // 源码 → { light, dark, width, height, png, error }；error 是给人看的一句话
/** 画好了的图，没画好或画不出来就是 undefined。 */
export function drawnDiagram(source) {
  const d = drawn.get(source);
  return d && !d.error ? d : undefined;
}
export const isDark = () => dark.matches;
export const onThemeChange = (listener) => {
  dark.addEventListener("change", listener);
  return () => dark.removeEventListener("change", listener);
};

const jobs = new Map();   // 源码 → 正在画的 Promise，同一张图不重复画
/** 画一张图。浅色总要有，复制出去用它；深色只在需要时画。 */
export function draw(source) {
  const known = drawn.get(source);
  if (known && (known.error || !isDark() || known.dark)) return Promise.resolve(known);
  const key = `${isDark()}${source}`;
  if (!jobs.has(key)) jobs.set(key, make(source, known).finally(() => jobs.delete(key)));
  return jobs.get(key);
}

async function make(source, known) {
  let result = known;
  try {
    if (!result) {
      const { svg, width, height } = await ask(source, "light");
      result = { light: toURL(svg), width, height };
      result.png = await toPNG(result);
    }
    if (isDark()) result = { ...result, dark: toURL((await ask(source, "dark")).svg) };
  } catch (error) {
    result = { error: error.message };
  }
  drawn.delete(source);
  drawn.set(source, result);
  if (drawn.size > KEEP) drawn.delete(drawn.keys().next().value);
  return result;
}

// ---- Worker：一次画一张 ----

let worker = null, turn = Promise.resolve(), count = 0;
function ask(source, theme) {
  const answer = turn.then(() => new Promise((resolve, reject) => {
    worker ??= new Worker("diagram.bundle.js");
    const id = ++count;
    const stop = (text) => { worker.terminate(); worker = null; reject(new Error(text)); };
    const timer = setTimeout(() => stop("流程图太复杂，没有画出来"), LIMIT);
    worker.onerror = () => { clearTimeout(timer); stop("流程图没有画出来"); };
    worker.onmessage = ({ data }) => {
      if (data.id !== id) return;
      clearTimeout(timer);
      if (data.svg) resolve(data);
      else reject(new Error(data.line ? `流程图第 ${data.line} 行写法有误，没有画出来` : "流程图写法有误，没有画出来"));
    };
    worker.postMessage({ id, source, theme });
  }));
  turn = answer.catch(() => {});
  return answer;
}

const toURL = (svg) => `data:image/svg+xml;charset=utf-8,${encodeURIComponent(svg)}`;

/** 复制用的图：白底，两倍精度；特别大的图降低精度，不超过画布上限。画不成就返回 null，复制时退回源码。 */
async function toPNG({ light, width, height }) {
  try {
    const img = new Image();
    img.src = light;
    await img.decode();
    const scale = Math.min(2, 8000 / Math.max(width, height), Math.sqrt(16e6 / (width * height)));
    const canvas = document.createElement("canvas");
    canvas.width = Math.round(width * scale);
    canvas.height = Math.round(height * scale);
    const c = canvas.getContext("2d");
    c.fillStyle = "#fff";
    c.fillRect(0, 0, canvas.width, canvas.height);
    c.drawImage(img, 0, 0, canvas.width, canvas.height);
    return canvas.toDataURL("image/png");
  } catch { return null; }
}
