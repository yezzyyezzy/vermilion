# 朱批

在 Mac 上批注 AI 写的 Markdown。设计和决定见 [docs/设计文档.md](docs/设计文档.md)，目前能读、能批，也能直接改正文。点完成后窗口留着，看着 AI 改；一次可以审几份文件。`zhupi mcp` 已经写好，还没有登记到 Claude Code。

## 编译和试用

需要 macOS 14 以上和 Command Line Tools，不需要完整的 Xcode，不需要 Node。

    bash scripts/build-app.sh
    bash scripts/try.sh          # 不用账号，由脚本假装 AI 修改
    bash scripts/try-claude.sh   # 用真的 Claude Code，只对这一次有效，不改 ~/.claude
    bash scripts/try-agy.sh      # 用真的 AGY，同样只对这一次有效，不改 ~/.gemini 里的设置

`zhupi` 命令在 `build/Zhupi.app/Contents/Helpers/zhupi`，不带参数运行会显示用法。
会话和批注存在 `~/Library/Application Support/Zhupi/sessions`。

## 目录

- `Sources/ZhupiCore`：会话、定位、结果文本。只依赖 Foundation，在 Linux 上也能编译和测试
- `Sources/zhupi`：命令行
- `Sources/ZhupiApp`：界面。不能用 `@State`：macOS 27 SDK 里它是宏，只装 Command Line Tools 时编译不了
- `integrations/claude-code`：给 Claude Code 的技能和服务配置
- `integrations/agy`：给 AGY 的技能、服务配置和许可
- `web-src`：编辑器（ProseMirror）、划线和批注卡片。`parse.js` 和 `serialize.js` 负责读写 Markdown，没改的行原样保留。改完运行 `npm ci && npm run build`，生成 `Resources/web/renderer.bundle.js`
- `Sources/zhupi-harness`、`Tests/web`：在 Linux 上用真的 WebKit 跑整条流程，说明在 `Tests/web/run.py` 开头

## 测试

    swift test
    node --test Tests/web/*.test.mjs
