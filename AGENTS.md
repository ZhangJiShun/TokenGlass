# TokenGlass（有数）

独立 MIT 开源的 macOS 菜单栏 AI 用量监控工具（Python 采集器 `collector/` + SwiftPM `Tokei/`，最低 macOS 13，无 Xcode）。

## 常用命令
- 快速回归 / Swift：`scripts/test-fast.sh` / `scripts/test-fast.sh --swift`
- 全量测试：`scripts/test-fast.sh --all-parallel`（串行：`python3 -m unittest discover -s tests`）
- 编译 / 打包采集器：`swift build --package-path Tokei` / `scripts/build-collector.sh`
- 离屏截图：`Tokei --shot out.png --mode cards|quota|dashboard|news|projects|tools|settings --scheme light|dark`
- 装机 / 回退：`scripts/dev-install.sh` / `scripts/dev-install.sh --rollback`
- 合并装机：`scripts/land.sh [--dry-run] <分支>`（勿并行跑两个）
- 公开同步 / 发版：`scripts/publish-public.sh [--dry-run|--auto|--release]`

## 核心红线
- 主线 `glass-redesign` 备份到私有仓 `private`；公开仓 `origin`（`ZhangJiShun/TokenGlass`）只走 `scripts/publish-public.sh` 推干净快照，禁直接 `git push origin`，旧仓 `ZhangJiShun/tokei` 不再推。
- 验界面用离屏截图，不为验证启动完整 App；效果图放 `~/Downloads/`。
- 已与上游彻底脱钩，残留保持 0 行（`python3 scripts/upstream_residue.py --check`）；只经 `scripts/upstream_watch.py` 只读看动态，功能照行为自己实现。
- 运行时禁连上游，`Updater.updateRepo` 与 `SyncSetupService.publicRawBase` 只指向 `ZhangJiShun/TokenGlass`；保留 `Tokei/` 和 `~/.tokei` 兼容老用户升级。
- `CLAUDE.md` 是指向 `AGENTS.md` 的软链接，只改 `AGENTS.md`。

## 文档索引
- 架构地图：`docs/architecture.md` · 高危审查：`REVIEW.md` · 自动同步：`docs/upstream-auto-sync.md`
- 规格索引：`docs/collector-spec/README.md`、`docs/app-spec/README.md`
- 口径词汇：`CALCULATION.md`、`CONTEXT.md` · 贡献：`CONTRIBUTING.md`
