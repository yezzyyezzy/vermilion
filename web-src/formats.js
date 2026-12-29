// 一份文件按什么格式打开。除了 Markdown，都当成按行看的文字，原样显示。
import { indexCode, parseCode, serializeCode } from "./code.js";
import { parse } from "./parse.js";
import { index, serialize } from "./serialize.js";

const markdown = { name: "markdown", parse: (source) => parse(source), index, serialize };

// 扩展名和 highlight.js 的叫法不一样的。
const LANGUAGES = {
  bzl: "python", cfg: "ini", cjs: "javascript", conf: "ini", cts: "typescript", env: "ini", geojson: "json", gradle: "groovy", htm: "xml",
  ipynb: "json", jsonl: "json", lock: "", m: "objectivec", mjs: "javascript", mts: "typescript", ndjson: "json", proto: "protobuf",
  pyi: "python", sc: "scala", svelte: "xml", txt: "", vue: "xml", webmanifest: "json",
};
const NAMES = {
  "cmakelists.txt": "cmake", containerfile: "dockerfile", dockerfile: "dockerfile", gemfile: "ruby", gnumakefile: "makefile",
  jenkinsfile: "groovy", makefile: "makefile", podfile: "ruby", rakefile: "ruby",
  ".bash_profile": "bash", ".bashrc": "bash", ".profile": "bash", ".zprofile": "bash", ".zshrc": "bash", ".zshenv": "bash",
};

/** 按文件名判断语言。认不出的返回扩展名，上色时发现不认识就不上色。 */
export function languageOf(path) {
  const name = path.split("/").pop().toLowerCase();
  if (Object.hasOwn(NAMES, name)) return NAMES[name];
  if (/^(\.env|dockerfile)\./.test(name)) return name[0] === "." ? "ini" : "dockerfile";
  const extension = /\.([^.]+)$/.exec(name)?.[1] ?? "";
  return Object.hasOwn(LANGUAGES, extension) ? LANGUAGES[extension] : extension;
}

export function formatFor(path) {
  if (/\.(md|markdown|mdown|mkdn?|mdx)$/i.test(path)) return markdown;
  const language = languageOf(path);
  return { name: "code", parse: (source) => parseCode(source, language), index: indexCode, serialize: serializeCode };
}
