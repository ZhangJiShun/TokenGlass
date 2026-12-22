# TokenGlass 架构总览

TokenGlass（有数）是独立按行为重写的 MIT 开源 macOS 13+ 菜单栏 AI 用量监控工具（本地优先、零遥测）。本文说明重写后的目录结构、数据流、双仓库发布模型和自动守门测试。

## 目录职责

| 目录 / 文件 | 职责 |
|---|---|
| `collector/` | 纯 Python 标准库采集内核（无第三方强依赖）。经 `scripts/build-collector.sh` 打包为单文件 `tokei-collector.pyz` 随 Release 发布，供远程同步设备下载。 |
| `collector/core/` | 路径发现、增量缓存、整工具结果复用（`memo.py`）、价格表与预定调价、历史账本（`ledger.py`）、账号逐日表、zstd 解压封装。 |
| `collector/tools/` | 30 个工具扫描键（如 `claude`、`codex`、`gemini`、`qoder*`、`workbuddy*`、`muse`、`skydive` 等），按工具各自增量解析并汇总。 |
| `collector/quotas/` | 14 个并发额度源（整体限时 30 秒），各自受开关守门，失败互不影响。 |
| `collector/commands/` | 统计面板、每日成本、年度回顾、项目足迹、额度轨迹等按需子命令。 |
| `collector/shell.py`、`sync.py`、`pricing_update.py` | `--json` / `--local-only` / `--write-sync` 输出外壳、同步快照生成、后台官方价格核对。 |
| `Tokei/` | SwiftPM macOS 13+ 客户端工程（无 Xcode 依赖）。 |
| `Tokei/Sources/Tokei/` | 原生 SwiftUI 液态玻璃菜单栏 UI、状态管理、数据加载、多设备同步事务、自更新与皮肤系统。 |
| `Tokei/Sources/TokeiCore/` | 零 UI 依赖的纯领域核心（路径、偏好键、工具注册表、策略、子进程、唤醒逻辑等）。 |
| `Tokei/Sources/TokeiUpdateSecurity/` | 自更新仓库白名单、校验和、换包脚本与采集器安装安全原语。 |
| `Tokei/Sources/GrokBotBridge/`、`TokeiGrokBotHelper/` | 独立签名的 Grok Bot 钥匙串与额度辅助进程。 |
| `Tokei/Sources/CZstd/` | 第三方 Meta zstd C 解压库（BSD 协议）。 |
| `docs/` | 活契约与设计规范：[app-spec](app-spec/README.md)、[collector-spec](collector-spec/README.md)、价格核对、速度口径等。 |
| `skills/`、`install.sh`、`tokei-collector-skill.md` | 远程 Linux/macOS 设备接入私有 Git 多设备同步的脚本与向导。 |
| `scripts/` | 测试分流、并行全量测试、本地装机（`dev-install.sh`）、合并装机（`land.sh`）、公开快照发布（`publish-public.sh`）、上游残留检查（`upstream_residue.py`）和只读上游周报（`upstream_watch.py`）。 |
| `tests/` | Python 单测、Swift 集成测试（复用 `tests/_swift_harness.py`）及架构/安全/发布守门测试。 |

## 数据流

1. **采集与去重**：`collector/` 读取各 AI 工具留在本机的 JSONL、SQLite 或 `.zst` 归档，只提取 token、模型、时间、项目等元数据，不读对话正文；通过文件签名与偏移缓存实现增量解析。
2. **历史账本对账**：`~/.tokei/ledger.json` 保存每个工具每天的合计与来源快照，日志轮转清理后历史不丢失（旁边留最近 3 份备份）。
3. **输出与解码**：App 调用 `collector` 的 `--json`（及首屏 `--local-only`、统计类子命令）拿到 JSON，通过 `Usage.decode(from:)`（16 MB 栈专用线程）解成 `UsageSnapshot`（字段契约见 [app-spec/model.md](app-spec/model.md)）。
4. **本地展示与多设备同步**：界面、额度轨迹、项目足迹与菜单栏动态细环全部读取 `UsageSnapshot` 与本地历史文件；开启多设备同步时，每台设备只向用户自己的私有 Git 仓库写入 `<device_id>.json` 用量快照，不包含对话正文、账号凭据和订阅额度。
5. **命名兼容**：产品名已升级为 **TokenGlass（有数）**，但刻意保留 `Tokei/` 源码目录名、`~/.tokei` 数据目录和原有偏好/钥匙串兼容，确保旧版用户升级零数据丢失。

## 双仓库与发布模型

- **开发主线**：本地分支 `glass-redesign`，完整历史备份到私有仓 `private`（`ZhangJiShun/tokei-glass`）。
- **公开发布**：公开仓 `origin`（`ZhangJiShun/TokenGlass`，`main` 分支）是非 fork 的全新历史，**只能**经 `scripts/publish-public.sh` 推送干净快照（自动排除上游历史及私有归档 `docs/features-2026-10/`、`docs/review-2026-10/`，并扫描邮箱、密钥与本机路径）。
- **旧仓已归档**：原 fork 仓库 `ZhangJiShun/tokei` 已发迁移过渡版 `v2.0.2` 并归档，不再推送。
- **上游只看不合**：每周一定时任务跑 `scripts/upstream_watch.py`，把上游代码拉到独立缓存 `~/Library/Caches/tokei-upstream-watch/`，中文周报存 `~/.tokei/upstream-watch/`；值得跟进的功能一律照行为自己重新实现。

## 关键守门测试

| 测试文件 | 守护的不变量 |
|---|---|
| `tests/test_architecture_boundaries.py` | Swift 零循环依赖、`TokeiCore` 零 UI 导入、macOS 13 兼容、禁跨进程读环境变量、禁 `windows/` 目录与非 macOS CI、Shell 变量花括号等。 |
| `tests/test_upstream_independence.py` | 运行时代码与脚本零上游地址；`scripts/upstream_residue.py --check` 保持 0 行残留。 |
| `tests/test_project_rules.py` | `CLAUDE.md -> AGENTS.md` 软链接、`AGENTS.md` / `REVIEW.md` 零断链、40 行 / 2560 字节预算、`pre-commit` 钩子有效。 |
| `tests/test_packaging.py` | 通用二进制 `lipo` 合并、会话同步脚本随包分发、`TokeiUpdateRepo` 指向 `ZhangJiShun/TokenGlass`、公开发布脚本所有防呆闸。 |
| `tests/test_python_cwd_guard.py` | 安装脚本、README 和 `skills/*.md` 中的内联 Python 必须使用 `python3 -I`（或先剔除当前目录）。 |

## 延伸阅读

- [REVIEW.md](../REVIEW.md) — 高危路径与审查清单
- [docs/collector-spec/README.md](collector-spec/README.md) — 采集器工具与额度规格索引
- [docs/app-spec/README.md](app-spec/README.md) — 客户端数据模型与行为契约索引
- [CALCULATION.md](../CALCULATION.md) & [CONTEXT.md](../CONTEXT.md) — 计算口径与名词表
