# 采集器规格索引（`collector/`）

本目录记录 `collector/`（纯 Python 标准库采集引擎，打包为 `tokei-collector.pyz`）各模块的输入路径、去重逻辑、计价口径和额度规则。当前共注册 **30 个工具扫描键** 和 **14 个额度源**（总览见 [coverage.md](coverage.md)）。

## 核心与公共规范

| 文档 | 内容 |
|---|---|
| [coverage.md](coverage.md) | 现行工具扫描键与额度源注册表、跨模块约定 |
| [ledger.md](ledger.md) | `~/.tokei/ledger.json` 历史账本合并、高水位与备份 |
| [commands.md](commands.md) | `--dashboard`、`--daily-costs`、`--wrapped`、`--projects`、`--quota-detail` |
| [shell-sync-pricing.md](shell-sync-pricing.md) | `--json` / `--local-only` / `--write-sync` 外壳、同步快照、价格维护与 Grok Bot 导入 |
| [../automatic-pricing.md](../automatic-pricing.md) | OpenRouter 与 OpenAI 官方价格页后台核对流程及防错校验 |
| [../output-speed.md](../output-speed.md) | 各工具输出速度与首字延迟（TTFT）测速口径 |

## 工具用量规格（按扫描器）

- **主力编程助手**：[claude-code.md](claude-code.md) · [codex.md](codex.md)（含共用模型名对价规则第 6 节） · [gemini.md](gemini.md) · [grok.md](grok.md) · [grok_bot.md](grok_bot.md) · [copilot.md](copilot.md) · [devin.md](devin.md)（背景说明见 [../devin.md](../devin.md)）
- **开源与国内生态**：[opencode.md](opencode.md) · [kimicode.md](kimicode.md) · [qwencode.md](qwencode.md) · [minimax.md](minimax.md) · [deepseek_harness.md](deepseek_harness.md) · [workbuddy.md](workbuddy.md)（含 WorkBuddy / 国际版 / CodeBuddy） · [hermes.md](hermes.md) · [pi.md](pi.md) · [prime_agent.md](prime_agent.md) · [openclaw.md](openclaw.md) · [zcode.md](zcode.md) · [mimocode.md](mimocode.md) · [musecode.md](musecode.md) · [cmdcode.md](cmdcode.md) · [qoder.md](qoder.md)（Qoder Desktop / QoderWork / CLI / CN） · [doubaowork.md](doubaowork.md)（背景说明见 [../doubaowork.md](../doubaowork.md)）
- **本机独立卡片（不参与多设备同步）**：`muse`（`collector/tools/muse.py`，Muse 桌面版，默认关闭，只读本机聊天缓存的 token 与速度）· `skydive`（`collector/tools/skydive.py`，统计本机会话、任务数与时长，共享 Codex 周额度）

## 额度来源规格（14 个）

- **公共规则**：[quota-common.md](quota-common.md)
- **各来源**：[quota-antigravity.md](quota-antigravity.md) · [quota-claude.md](quota-claude.md) · [quota-codex.md](quota-codex.md) · [quota-cursor.md](quota-cursor.md) · [quota-devin.md](quota-devin.md) · [quota-grok.md](quota-grok.md) · [quota-grok-bot.md](quota-grok-bot.md) · [quota-kimi.md](quota-kimi.md) · [quota-minimax.md](quota-minimax.md) · [quota-opencode_go.md](quota-opencode_go.md) · [quota-qwenwork.md](quota-qwenwork.md) · [quota-sub2api.md](quota-sub2api.md) · [quota-zai.md](quota-zai.md) · [quota-zed.md](quota-zed.md)

## 新增 AI 工具采集器检查清单

1. 在 `collector/tools/<工具>.py` 实现 `scan(book, ranges, cache_dir=None)`，并在 `collector/tools/__init__.py` 的 `SCANNERS` 注册。
2. 如需单独数据字段，先更新 [../app-spec/model.md](../app-spec/model.md)，再同步 `Tokei/Sources/Tokei/Model.swift`、`Tokei/Sources/TokeiCore/ToolRegistry.swift` 及卡片视图。
3. 在 `tests/` 用最小合成样本补单测（禁止提交真实个人日志或绝对路径）。
4. 更新本目录索引、[coverage.md](coverage.md)、[../../CALCULATION.md](../../CALCULATION.md) 和三语 README 支持工具表。
5. 跑 `scripts/test-fast.sh --all-parallel` 与 `python3 scripts/upstream_residue.py --check`。
