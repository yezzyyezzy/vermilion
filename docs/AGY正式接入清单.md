# AGY 正式接入清单

**用户已同意，由 `scripts/install.sh` 和 `scripts/uninstall.sh` 执行。** 做完以后，在任何文件夹里运行 `agy` 都能送审，不再需要 `try-agy.sh`。

## 要改什么

| | 位置 | 改动 |
| --- | --- | --- |
| 1 | `/Applications/Zhupi.app` | 放入编译好的应用。两个 CLI 共用，已经放过就跳过 |
| 2 | `~/.gemini/config/mcp_config.json` | 在 `mcpServers` 里加 `zhupi` 一项，内容见 `integrations/agy/mcp_config.json` |
| 3 | `~/.gemini/antigravity-cli/settings.json` | 在 `permissions.allow` 里加 `"mcp(zhupi/*)"`。不加也能用，只是每次送审会先问一次 |
| 4 | `~/.gemini/config/skills/zhupi-review/` | 新建，放入 `integrations/agy/skills/zhupi-review/SKILL.md` |

第 2、3 项只加自己那一项，其他内容原样保留。文件不存在就新建；文件里有注释、解析不了时停下来问用户，不要重写。

## 怎么做

1. 退出所有 AGY 会话。它会自己改写 `settings.json`，同时改容易互相覆盖。
2. 备份：第 2、3 项的文件如果存在，各复制一份到旁边，文件名加 `.zhupi-backup-日期时间`。
3. 按上表改，改完检查两个文件都能解析，并和备份比对，确认只多了 zhupi 的内容。
4. 打开 `agy`，用 `/mcp` 确认 zhupi 在 Configured 下。
5. 不提朱批，直接让它写一份报告来审。通过标准：第一轮就能送审，并能收到批注。

## 怎么撤销

先退出 AGY，再逐项去掉。不要直接拿备份盖回去，那会丢掉备份之后的其他改动。

1. `mcp_config.json`：删掉 `mcpServers.zhupi`。
2. `settings.json`：从 `permissions.allow` 里删掉 `"mcp(zhupi/*)"`。
3. 删掉 `~/.gemini/config/skills/zhupi-review/`，以及缓存 `~/.gemini/antigravity-cli/mcp/zhupi/`（如果有）。
4. 不再用朱批时，才删 `/Applications/Zhupi.app`。批注记录在 `~/Library/Application Support/Zhupi`，要不要删由用户决定。

## 还没验证

- 等 35 分钟以上。如果不通过，改用设计文档「M0 不通过时的备用方案」第 2 条。
- 正式登记后第一轮就能看到工具，来自 issue 1989，没有实测。如果不成立，先说一句话再让它干活就行。
