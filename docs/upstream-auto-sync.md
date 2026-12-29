# TokenGlass 上游动态自动同步规范

本文档定义每周一「上游动态报告」产出后的自动筛选、行为重写、验证合入与结果回写规则。自动化流程只在本机与私有备份仓 `private/glass-redesign` 之间流转，绝不触碰公开仓 `origin` 或 `scripts/publish-public.sh`。

## 1. 触发与前置检查

1. 运行 `python3 scripts/upstream_watch.py pending`。
2. 若输出 `NO_PENDING_REPORT`，说明暂无新的待处理周报（或当前 `TIP` 已同步过），直接简短汇报并结束。
3. 若输出 `PENDING_REPORT`，记录输出中的 `TIP`、`REPORT_DATE`、`REPORT_PATH`、`CACHE_PATH`、`ACTIVE_TOOLS`、`ENABLED_QUOTA_FLAGS`，并完整阅读 `REPORT_PATH` 中的周报原文。

## 2. 三色分流白名单

按改动风险与是否涉及界面，把周报里建议跟进的条目分成三类：

### 绿灯（直接自实现 → 全量验收 → 自动合入并装机）
- 本机主力或活跃工具的统计精度、去重、防重算、额度误差、缓存/重置边界修复。
- 超时、慢网重试、异常容错等稳健性改进。
- 已有工具新增本地日志路径（不碰凭据、钥匙串与额度接口）。
- 无 UI 改造的纯采集器或领域逻辑中小改动。
- 需要更新模型价格时，运行自家 `scripts/build_pricing.py` 或调整价格解析规则，绝不照搬上游价格文件。

### 黄灯（自实现 + 全新上下文独立审查 → 全部通过后放行合入并装机）
- 触碰 `REVIEW.md` 定义的高危路径（凭据/钥匙串、`collector/quotas/`、自更新安全、同步事务、打包脚本）。
- 数百行以上或跨多模块的改动。
- 复用现有卡片/展示框架的新工具接入。

黄灯项必须额外派发独立只读审查子 Agent（全新上下文）按 `REVIEW.md` 审查，高危路径补安全审查；最多 3 轮审修收敛。只要全量测试与独立审查全部通过即放行自动合入并本机装机；若满 3 轮仍未收敛或存在未解缺陷，则停在独立分支并在结果摘要中写明卡点。

### 暂缓 / 红灯（不改代码，不自动合入）
- **界面暂缓**：任何涉及页面改造、页面设计、新视觉卡片/弹窗/布局调整的 UI 改动，一律不动代码，记入「待确认（需先出可交互 HTML 效果图）」。
- **红灯跳过**：Windows 专属改动、文档/官网/发版杂项、繁体/节日彩蛋、本机未安装且非主流的小众工具、上游价格文件原文照搬。

## 3. 去上游化与行为重写铁律

- 只参考上游行为逻辑，可在 `CACHE_PATH`（即 `scripts/upstream_watch.py cache-path`）中只读查看上游改动说明与差异。
- 严禁复制上游源码或注释；所有实现须以 TokenGlass 现有架构按行为独立重写。
- 合并前 `python3 scripts/upstream_residue.py --check` 必须保持 **0 行** 上游残留。

## 4. 5 道无人值守硬闸

1. **隔离开发**：先执行 `git fetch private glass-redesign`；先清理旧工作树，再基于最新 `private/glass-redesign` 在固定缓存目录 `~/Library/Caches/tokei-auto-sync/work` 创建隔离工作树和分支 `auto/upstream-YYYYMMDD`（若同名分支已存在可加后缀）。不触碰主检出里已有未提交或未跟踪文件；每项修复必须附带回归测试。
2. **零上游残留**：在隔离工作树内运行 `python3 scripts/upstream_residue.py --check`，结果必须为 0 行。
3. **编译与全量测试**：在隔离工作树内运行 `swift build --package-path Tokei --scratch-path ~/Library/Caches/tokei-land-build` 和 `scripts/test-fast.sh --all-parallel`，全部通过，不得减少已有测试数或新增无理由跳过标记。
4. **独立审查**：凡命中黄灯条件（高危路径、数百行以上、跨多模块、复用框架的新工具接入），用全新上下文按 `REVIEW.md` 独立审查（高危路径补安全审查）。审查后再改代码则原结论作废，必须复审并重跑全量测试；最多 3 轮，未收敛则停在分支。
5. **安全合入、推私有备份与验活**：
   - 先移除临时隔离工作树（保留分支 `auto/upstream-YYYYMMDD`）。
   - 优先运行 `scripts/land.sh <分支>`。
   - 若 `scripts/land.sh` 仅因主检出根目录存在无关未跟踪补丁文件（如 `.patch`）在第 1 步拦截，检查 `git status --porcelain`：只要存在**任何已修改/暂存的 tracked 文件**或 `Tokei/`、`collector/` 下的未跟踪文件，必须停止合入、停留在分支；若仅根目录存在无关未跟踪文件，不动该文件，确认主检出在 `glass-redesign` 且与 `private/glass-redesign` 同步后，依次执行：
     1. `git merge --ff-only <分支>`
     2. `git push private glass-redesign`
     3. 记录当前 Unix 时间戳并运行 `scripts/dev-install.sh`
     4. 运行 `python3 scripts/upstream_watch.py verify-live --since <装机前时间戳>`，确认进程存活且 `last_usage.json` 刷新无报错。
   - **永远禁止**：`git push origin`、`scripts/publish-public.sh`、`git reset --hard`、读写 `.env`。

## 5. 结果回写格式

将本期摘要写入 `/private/tmp/tokenglass-auto-sync-summary.md`，仅使用 `- ` 无序列表，严禁在摘要中使用 `1. **...**` 或 `建议：跟`（避免干扰 App 端待跟进计数解析）：

```markdown
- 已自动落地并装机：<条目与提交号，含关键实测变化；无则写「无」>
- 停在分支待处理：<分支名、原因与卡点；无则省略>
- 待确认（涉及界面改造）：<功能名（需先出可交互 HTML 效果图）；无则省略>
- 本期跳过：<红灯条目简述>
```

随后运行：

```bash
python3 scripts/upstream_watch.py record-sync --tip <TIP> --status <done|skipped|branch|blocked> --summary-file /private/tmp/tokenglass-auto-sync-summary.md
```

状态取值：`done`（全部可自动项已合入装机）、`skipped`（本期无须改动）、`branch`（有改动停在独立分支待处理）、`blocked`（环境/审查/验收阻塞未能落地）。
