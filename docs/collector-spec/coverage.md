# 采集器现行覆盖清单

本页是 `collector/` 的工具与额度注册表总览（当前共 **30 个工具扫描键** 和 **14 个额度源**）。各工具细则见 [README.md](README.md)。

## 1. 用量工具（`collector/tools/__init__.py` 的 `SCANNERS`）

| 输出键 | 采集模块 | 备注 |
|---|---|---|
| `claude` | `tools/claude.py` | 含子代理、侧调用与增量缓存（`core/memo.py` 复用） |
| `codex` | `tools/codex.py` | 含 `.zst` 归档、长上下文与服务档位（`service_tier`）分档计价（`core/memo.py` 复用） |
| `gemini` | `tools/gemini.py` | Gemini CLI 与 Antigravity（含 T3 Code、Orca 会话目录；`core/memo.py` 复用） |
| `grok` | `tools/grok.py` | Grok Build 日志与速度 |
| `qoderwork` / `qoder` / `qodercli` / `qodercli_cn` | `tools/qoder.py` | QoderWork / Qoder IDE（默认不读，需配置开关）/ CLI 国际与国内版 |
| `opencode` | `tools/opencode.py` | SQLite 及旧版 `storage/message/` |
| `copilot` | `tools/copilot.py` | 仅统计可核实输出 token 与高级请求（`Output only`） |
| `kimicode` | `tools/kimicode.py` | Kimi Code 本地记录 |
| `qwencode` | `tools/qwencode.py` | Qwen Code 本地记录 |
| `hermes` | `tools/hermes.py` | 使用工具自记成本 |
| `zcode` | `tools/zcode.py` | ZCode 本地数据库 |
| `devin` | `tools/devin.py` | CLI 会话库 `ranges`（额度由 `quotas/devin.py` 读取） |
| `minimax` | `tools/minimax.py` | 本地数据库 `ranges`（模型证据留缓存；额度由 `quotas/minimax.py` 读取） |
| `mimocode` | `tools/mimocode.py` | MiMoCode 本地目录 |
| `openclaw` | `tools/openclaw.py` | 压缩事件需 Python 3.14 `compression.zstd` 或第三方 `zstandard` |
| `pi` | `tools/pi.py` | 使用工具自记成本（`perf` 恒为空） |
| `prime_agent` | `tools/prime_agent.py` | 与 Pi 格式相同但独立统计 |
| `workbuddy` / `workbuddy_ai` / `codebuddy` | `tools/workbuddy.py` | 三款产品分开统计（`core/memo.py` 复用）；CodeBuddy 原样显示点数 |
| `grok_bot` | `tools/grok_bot.py` | 本地活动 `ranges`（额度与事件由 `quotas/grok_bot.py` 负责） |
| `doubaowork` | `tools/doubaowork.py` | IndexedDB Agent 新建会话数（哈希去重） |
| `deepseek_harness` | `tools/deepseek_harness.py` | DeepSeek 官方分时段人民币计价（解压缓存清理由 App `DeepSeekCacheSweep.swift` 每天执行） |
| `musecode` | `tools/musecode.py` | Muse Code 命令行版 |
| `muse` | `tools/muse.py` | Muse 桌面版独立卡片（默认关闭，只读本机主聊天缓存的 token 与速度，不进同步） |
| `skydive` | `tools/skydive.py` | Skydive 本机会话、任务数与时长（共享 Codex 周额度，不进同步） |
| `cmdcode` | `tools/cmdcode.py` | Command Code 本地项目记录 |

## 2. 额度来源（`collector/quotas/__init__.py` 的 `SOURCES`）

所有额度源在后台守护线程并发执行，整体限时 30 秒，失败只记入 `errors` 不影响其他来源，结果按 `PLACES` 放回对应输出字段：

`claude` · `codex` · `grok` · `qwenwork` · `kimi` · `zed` · `sub2api` · `zai` · `antigravity` · `devin` · `minimax` · `opencode_go` · `cursor` · `grok_bot`

（以及账号指纹 `quota_identity`；规则见 [quota-common.md](quota-common.md)。）

## 3. 外壳、账本与子命令

- 输出外壳、`--json` 后的同步快照、`--write-sync`、价格维护、`--import-grok-bot-usage`：见 [shell-sync-pricing.md](shell-sync-pricing.md)。App 解码时忽略 `_` 开头的元信息键。
- 账本与账号逐日表：见 [ledger.md](ledger.md)。
- 统计子命令（`--dashboard`、`--daily-costs`、`--wrapped`、`--projects`、`--quota-detail`）：见 [commands.md](commands.md)。
- 主刷新（`--json`）之后记额度周期读数和锚点、Antigravity 逐次用量：`collector/commands/refresh.py` 的 `after_refresh`，出错不影响输出。
- 整工具结果复用：`collector/core/memo.py`（接在 Claude、Codex、Gemini、WorkBuddy 系列上；键含代码指纹、价格表指纹、时区、今天、账本恢复代、输入文件签名；`TOKEI_NO_SCAN_MEMO=1` 可关闭）。
- 打包分发：Mac App 运行包内 `collector` 目录；`scripts/build-collector.sh` 生成的单文件 `tokei-collector.pyz` 随 Release 发布，供远程同步设备下载。
