// 在 Worker 里把 Mermaid 源码画成 SVG。碰不到页面；画太久时由 diagram.js 直接结束掉。
import mermaid from "mermaid";

const FONT = '-apple-system, "PingFang SC", "Noto Sans CJK SC", sans-serif';
// 和 theme.css 里的颜色一致。
const COLORS = {
  light: { background: "#FFFFFF", mainBkg: "#F6F6F5", primaryColor: "#F6F6F5", primaryTextColor: "#211F1E", primaryBorderColor: "#A9A7A3",
    secondaryColor: "#FCEFD5", tertiaryColor: "#DDF1E5", lineColor: "#6E6E6D", textColor: "#211F1E", edgeLabelBackground: "#FFFFFF" },
  dark: { darkMode: true, background: "#1F1E1D", mainBkg: "#2D2C2A", primaryColor: "#2D2C2A", primaryTextColor: "#ECEAE6", primaryBorderColor: "#77746F",
    secondaryColor: "#55451F", tertiaryColor: "#234A38", lineColor: "#A3A09A", textColor: "#ECEAE6", edgeLabelBackground: "#1F1E1D" },
};

self.onmessage = async ({ data: { id, source, theme } }) => {
  try {
    const { svg, width, height } = await mermaid.render("diagram", source, { config: {
      securityLevel: "strict", theme: "base", fontFamily: FONT, themeVariables: { ...COLORS[theme], fontFamily: FONT, fontSize: "14px" },
      output: { cssVariables: false },
    } });
    self.postMessage({ id, svg: svg.replace(/^(<svg[^>]*?) width="100%"/, `$1 width="${width}" height="${height}"`), width, height });
  } catch (error) {
    self.postMessage({ id, line: error.line ?? null, error: String(error.shortMessage ?? error.message) });
  }
};
