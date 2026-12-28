# 朱批 M0 实测

应用当时叫 zhupi，后来改名 vermilion。这里是当时的脚本和记录，名字不改。

Claude Code 和 AGY 都已在 Mac 上测完，3、12、35 分钟全部通过。CLI 大版本更新后想重测，运行：

    python3 docs/m0/zhupi_m0.py agy

- **时间**：约 40 分钟。先花两三分钟预检，然后同时各等 3、12、35 分钟。
- **期间**：插上电源，不要合盖，不要关这个终端窗口。电脑可以照常用。
- **结果**：`~/Projects/zhupi/m0/结果.txt`。每次的详细记录在同一文件夹的 `runs/` 里。
- **中断**：按 `Control-C`，会自己收尾。

不安装软件，不改 `~/.claude` 或 `~/.gemini` 里的设置。两个工具会照常保存会话记录，
并记住「信任这个测试文件夹」。会用掉一点模型额度。

某个工具预检没过时，可以自己看着跑一次，照平时那样回答它的提示：

    python3 ~/Projects/zhupi/m0/zhupi_m0.py run agy 10 --attach

`tests/` 是开发用的：`python3 -m unittest discover tests` 测假服务，
`mock_model.py` 是假模型接口，让 Claude Code 在没有账号的机器上跑完流程。
