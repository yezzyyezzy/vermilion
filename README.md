# Vermilion

在 Mac 上批注 AI 写的 Markdown、代码、JSON 和 YAML。名字的意思是朱红，取自用红笔批阅。

Claude Code 或 AGY（Google Antigravity 的命令行工具）写完一份长文档，Vermilion 自己弹出来。你像批作业一样划线、写意见，也可以直接改正文，写完一条，它马上在下面回应并改好，你看着文字一处处变，有疑问就接着说。也可以攒几条一起送。几份文件可以分开送、分开通过，直到你都点了「通过」。通过以后它还在后台待命，又想到什么接着批就行，点「结束审阅」才算完；这期间命令行里的会话照常能用。

![审一份报告：右边是批注和 Claude Code 的回应，绿色是它刚改的地方](docs/images/review.png)

- **批注不写进文件。** 原文保持干净，批注存在你自己的 Mac 上。
- **不联网，不用账号，不收集数据。** 文档里的网络图片也要你点了才加载。详见[隐私](#隐私)。
- **一次可以审几份文件。**
- **代码、JSON、YAML 按行批。** 带行号和颜色，原样显示。写完代码不会自动弹出，跟 AI 说「给我审一下 config.json」就行。
- **看着舒服。** 顶部的「显示设置」里可以选深浅色、黑体或宋体、字号和正文宽度。

*Vermilion is a native macOS app for reviewing Markdown, code, JSON and YAML written by AI coding agents (Claude Code and AGY, the Google Antigravity CLI). Select text, leave comments or edit directly, and the agent revises while you watch. The interface is in Chinese only for now.*

## 更多截图

代码按行显示，可以批到具体一处：

![批注一份 Python 文件](docs/images/code.png)

Mermaid 流程图直接画出来：

![流程图和时序图](docs/images/diagram.png)

深色：

![深色主题](docs/images/dark.png)

图里的文档、批注和对话都是示例。

## 安装

需要 macOS 14 或更新的版本。

### 从源码安装（推荐）

需要 Apple 的命令行开发工具，不需要完整的 Xcode。没有的话先运行 `xcode-select --install`。然后：

    git clone https://github.com/yezzyyezzy/vermilion.git && bash vermilion/scripts/install.sh

它在你的 Mac 上编译，放进「应用程序」文件夹，然后打开，要一两分钟。更新时在 `vermilion` 文件夹里运行：

    git pull && bash scripts/install.sh

目前没有现成的安装包。应用没有经过 Apple 公证，在自己的 Mac 上编译就不会被系统拦下。

## 接入 Claude Code 和 AGY

第一次打开 Vermilion 时会显示「接入命令行工具」，平时在菜单「Vermilion > 接入命令行工具…」。

1. 点「接入」，看一眼它要改哪些文件，确认。正在运行的 `claude` 和 `agy` 不用退出。
2. 新开一个 `claude` 或 `agy`，输入 `/mcp`，看到 vermilion 已连接就行。已经开着的会话要重新打开才能用。

以后让它们写报告、方案这类长文档，写完会自己送审。也可以直接说「用 Vermilion 给我审」。

它会改的地方，都只加 Vermilion 自己的内容，改配置前先备份在旁边：

| | Claude Code | AGY |
| --- | --- | --- |
| 登记服务 | `~/.claude.json` | `~/.gemini/config/mcp_config.json` |
| 允许调用三个工具和 `vermilion wait` 这一条命令 | `~/.claude/settings.json` | `~/.gemini/antigravity-cli/settings.json` |
| 技能说明 | `~/.claude/skills/vermilion-review/` | `~/.gemini/config/skills/vermilion-review/` |

喜欢终端的话，`/Applications/Vermilion.app/Contents/Helpers/vermilion setup connect` 做同样的事。

用 `CLAUDE_CONFIG_DIR` 另开了一份 Claude Code 的（例如 `~/.claude-work`），接入窗口里会多列一行，单独点「接入」。它的登记、许可和技能说明都写在那个目录里，不影响默认的那份。目录要直接放在用户文件夹里，名字以点开头。在终端里写 `vermilion setup connect ~/.claude-work`。

如果启动它的脚本带了 `--strict-mcp-config`，Claude Code 不会看那个目录里的登记。先接入，再在脚本里那个参数后面加上 `--mcp-config="$HOME/.claude-work/.claude.json"`。等号不能换成空格，不然后面跟着的提示词会被当成另一个配置文件。撤销后这一段留着也不影响启动。

## 不接入也能用

    /Applications/Vermilion.app/Contents/Helpers/vermilion review 报告.md

它会等你批完，把结果打印出来。不带参数运行显示全部用法。

## 卸载

1. 在「接入命令行工具」里点「撤销」。只去掉 Vermilion 自己的内容，你之后做的其他改动都保留。
2. 把「应用程序」里的 Vermilion 拖进废纸篓。
3. 批注记录在 `~/Library/Application Support/Vermilion`，不想要就删掉。

## 隐私

- **应用自己不发送任何内容。** 唯一的联网是你点「加载」时去取那张网络图片。点文档里的链接，会用你的默认浏览器打开。
- **批注和文档会在本机留一份。** 每次审阅，文档的副本、批注和对话都存在 `~/Library/Application Support/Vermilion`，只有你的账户能读。审完的留 30 天，过后在下一次新的送审时删掉；没审完的一直留着。
- **会读两个工具的会话标题。** 用来在左侧分组，只读 `~/.claude`（或另开的那个配置目录）和 `~/.gemini` 里的会话记录，只存在本机。
- **批注会交给 AI。** 你送出的批注会回到 Claude Code 或 AGY，它们怎么处理文档和批注，按各自的条款。

## 限制

- 只支持 macOS 14 或更新的版本，界面只有中文。
- 只接了 Claude Code 和 AGY。其他工具可以用 `vermilion review` 或 `vermilion mcp` 自己接，没有测过。
- 会话标题读的是两个工具的内部文件，它们更新后可能读不到，那时左侧显示项目文件夹的名字，不影响送审。

## 常见问题

**写完文档没有弹出来。** 输入 `/mcp` 看 vermilion 是否已连接。没有就重新打开命令行工具。AGY 刚启动时可能还没连上，回它一句「继续」。还不行就直接说「用 Vermilion 给我审」。

**顶部写着「没有在等了」或「已断开」。** 你按 Esc 停掉了等待，或者关了终端。写的意见都存着，回到那个会话说「继续审阅」就能接上。会话找不到了，就点「复制接上的话」，贴到新开的会话里。

**接好以后又显示「需要更新」。** 更新过应用，或者 AGY 保存设置时把 Vermilion 的许可换掉了。点一下「更新」就好。

**提示配置文件看不懂。** 里面有注释或多余的逗号。Vermilion 不会去猜，什么都没有改。改成标准的 JSON 后再试。

**系统问能不能访问桌面、文稿或下载文件夹。** 文档放在那里时会问，允许才能打开。从源码更新后可能会再问一次。

**能等多久？** 登记的时限是 24 小时。中途断开也不要紧，批注随写随存。Claude Code 和 AGY 都在 Mac 上实测过，安静等 35 分钟后仍会自动接着改。

## 开发

设计和每个决定的理由见 [docs/设计文档.md](docs/设计文档.md)。

- `Sources/VermilionCore`：会话、定位、结果文本、接入。只依赖 Foundation，在 Linux 上也能编译和测试
- `Sources/vermilion`：命令行和 MCP 服务
- `Sources/VermilionApp`：界面。不能用 `@State`：macOS 27 SDK 里它是宏，只装命令行开发工具时编译不了
- `integrations`：两个工具的登记内容、许可和技能
- `web-src`：编辑器（ProseMirror）、划线和批注卡片。`parse.js` 和 `serialize.js` 负责读写 Markdown，没改的行原样保留。`code.js` 管代码、JSON、YAML，`formats.js` 按文件名选用哪一种。改完运行 `npm ci && npm run build`，生成 `Resources/web` 里的两个 `.bundle.js`。`diagram-worker.js` 用 Mermaid 画流程图
- `Sources/vermilion-harness`、`Tests/web`：在 Linux 上用真的 WebKit 跑整条流程，说明在 `Tests/web/run.py` 开头

试用，不改任何配置：

    bash scripts/build-app.sh    # 编译到 build/Vermilion.app
    bash scripts/try.sh          # 不用账号，由脚本假装 AI 修改
    bash scripts/try-claude.sh   # 用真的 Claude Code
    bash scripts/try-agy.sh      # 用真的 AGY
    bash scripts/build-dmg.sh    # 做成 DMG，没有公证，别的 Mac 第一次打开会被拦下

测试：

    swift test
    node --test Tests/web/*.test.mjs

## 许可

Vermilion 用 [MIT 许可](LICENSE)。用到的开源组件和它们的许可在 [Resources/THIRD-PARTY-LICENSES.txt](Resources/THIRD-PARTY-LICENSES.txt)。
