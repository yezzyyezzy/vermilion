// 把矢量稿渲染成 Resources/AppIcon.iconset 里的十张 PNG。只在改图标时运行，需要 Playwright 和 Chromium：
//   node design/icon/render.cjs
// 编译应用不需要它：build-app.sh 用系统自带的 iconutil 把这十张 PNG 合成 .icns。
const { chromium } = require('playwright');
const fs = require('fs');
const path = require('path');

const out = path.join(__dirname, '../../Resources/AppIcon.iconset');
const source = px => (px === 16 ? 'AppIcon-16.svg' : px === 32 ? 'AppIcon-32.svg' : 'AppIcon.svg');

(async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage({ deviceScaleFactor: 1 });
  for (const pt of [16, 32, 128, 256, 512]) {
    for (const scale of [1, 2]) {
      const px = pt * scale;
      const svg = fs.readFileSync(path.join(__dirname, source(px)), 'utf8')
        .replace('width="1024" height="1024"', `width="${px}" height="${px}" style="display:block"`);
      await page.setViewportSize({ width: px, height: px });
      await page.setContent(`<body style="margin:0">${svg}</body>`);
      const name = `icon_${pt}x${pt}${scale === 2 ? '@2x' : ''}.png`;
      await page.screenshot({ path: path.join(out, name), omitBackground: true });
    }
  }
  await browser.close();
})();
