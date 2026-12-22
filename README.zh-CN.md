<p align="center">
  <img src="docs/assets/icon.png" width="96" height="96" alt="TokenGlass 有数应用图标">
</p>

<h1 align="center">TokenGlass 有数</h1>

<p align="center">
  <strong>用 AI，心里有数——每一笔 Token 消耗清清楚楚。</strong><br>
  <sub>住在 Mac 菜单栏里的 AI 用量表：统一追踪 Claude Code、Codex、Gemini CLI、Antigravity、Cursor、Copilot 等 25+ 款工具的用量、成本与剩余额度，全程本机计算，零上报。</sub>
</p>

<p align="center">
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="README.ja.md">日本語</a>
</p>

<p align="center">
  <a href="https://github.com/ZhangJiShun/TokenGlass/releases"><img src="https://img.shields.io/github/v/release/ZhangJiShun/TokenGlass?style=flat-square&color=E07059" alt="最新版本"></a>
  <img src="https://img.shields.io/badge/macOS-13%2B-111111?style=flat-square&logo=apple&logoColor=white" alt="macOS 13+">
  <img src="https://img.shields.io/badge/Swift-5.9%2B-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 5.9+">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-2EA043?style=flat-square" alt="MIT License"></a>
  <img src="https://img.shields.io/badge/隐私-100%25%20本机零上报-0A7EA4?style=flat-square" alt="100% 本机零上报">
  <a href="https://github.com/ZhangJiShun/TokenGlass/stargazers"><img src="https://img.shields.io/github/stars/ZhangJiShun/TokenGlass?style=flat-square&color=F59E0B" alt="GitHub Stars"></a>
</p>

<p align="center">
  <a href="https://github.com/ZhangJiShun/TokenGlass/releases/latest"><strong>下载最新版 DMG</strong></a> ·
  <a href="#为什么做有数">核心亮点</a> ·
  <a href="#支持哪些工具">支持工具</a> ·
  <a href="#隐私与联网">隐私说明</a> ·
  <a href="https://github.com/ZhangJiShun/TokenGlass/stargazers">⭐ 点个 Star</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/hero-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/hero-light.png">
    <img src="docs/assets/hero-dark.png" width="100%" alt="TokenGlass 有数 macOS 菜单栏液态玻璃界面：额度表盘、模型明细与缓存命中率、隐私与多设备同步">
  </picture>
</p>

<p align="center">
  <img src="docs/assets/menubar-preview.png" width="100%" alt="TokenGlass 有数菜单栏动态额度细环（浅色与深色模式对比）">
</p>

---

## 为什么做有数？

同时用好几个 AI 编程工具时，很难说清三件事：**今天到底用了多少 Token、按官方单价折算值多少钱、订阅额度还剩几成？**

TokenGlass（有数）把这三件事安安静静放进 Mac 菜单栏：

- **25+ 款 AI 工具一站看齐** — 统一统计 Token、按官方价折算的美元成本、缓存命中率、输出速度与订阅额度重置时间。
- **100% 本机计算、零上报** — 用量和成本全部从本机各工具留下的日志里算出来，不读对话正文，没有后台服务器，不传任何使用数据。
- **原生 SwiftUI 液态玻璃** — 专为 macOS 13+ 打造的轻量菜单栏应用，额度表盘、动态细环、深浅色自适应，清爽不占内存。
- **私有 Git 多设备同步 & 自动核价** — 用你自己的私有 Git 仓库合并多台 Mac 和 Linux 服务器的用量；起始单价采自各家官方价格页并支持自定义覆盖。

## 主要功能

- **菜单栏抬眼就看**：动态图标与细环跟着当前正在用的 AI 工具切换，额度告急自动变橙、变红；也可以只留一个安静的小图标。
- **工具卡片与模型明细**：输入、输出、缓存读写、思考量、缓存命中率、美元成本和单价明细一目了然。
- **7 个时间范围**：今天、昨天、本周、上周、本月、今年、全部，随时切换。
- **统计与额度轨迹**：每日成本趋势、按周热力图、工具与模型占比、订阅额度消耗曲线。
- **项目足迹**：按文件夹看每个项目花了多少 Token 和成本。
- **Claude 多账号**：多个账号分开记账、一键切换。
- **多设备同步**：通过你自己的私有 Git 仓库，把几台电脑（含远程 Linux 服务器）的用量合在一起看。
- **年度回顾、久坐提醒与防休眠**：贴心小功能顺手内置。

## 支持哪些工具

| 分类 | 工具 | 能看到什么 |
|---|---|---|
| **主力编程助手** | Claude Code | token、成本、模型、项目；5 小时 / 每周额度、多账号 |
| | Codex（命令行与桌面版） | token、分档计价成本、模型、项目；订阅额度、重置卡、备用额度 |
| | Gemini CLI / Antigravity | token、思考量、成本、模型；本机 Antigravity 额度 |
| | Grok Build / Grok Bot | token、成本、模型、速度；可选查询官方额度与用量事件 |
| | GitHub Copilot | 输出 token（含推理）、高级请求次数、模型、项目（`Output only`）* |
| | Devin | token、成本、模型；每日 / 每周额度与套餐信息 |
| **开源与国内生态** | OpenCode | token、成本、模型；可选 OpenCode Go 额度 |
| | Kimi Code | token、成本、模型、项目；5 小时 / 订阅周期额度 |
| | Qwen Code | token、思考量、成本、模型 |
| | MiniMax Code | token、成本、模型、项目；填入 Key 后可查额度 |
| | DeepSeek Harness | token、分时段人民币成本、模型、项目 |
| | WorkBuddy / 国际版 / CodeBuddy | token、成本、缓存命中率 / 点数、模型、项目 |
| | Hermes、Pi、Prime Agent、OpenClaw | token、成本、模型（OpenClaw 另有任务数） |
| | ZCode、MiMoCode、Muse Code、Command Code | token、成本、模型 |
| | Qoder 系列（桌面版、QoderWork、CLI、国内版） | 调用次数、会话、时长，以及有记录时的 token / 点数 |
| | 豆包工作（Doubao Work） | Agent 会话数；可选连接账号查额度 |
| | Muse 桌面版（默认关闭、仅本机） | 本地聊天缓存里的 token 与生成速度（不同步） |
| | Skydive（仅本机） | 会话数、任务数与时长；共享 Codex 周额度（不同步） |
| **仅看额度（默认关闭）** | Cursor、Zed、Sub2API、z.ai / GLM、千问办公 | 订阅额度与账号状态（打开开关后才查） |

<sub>* Copilot 本地记录目前只能核实输出 token 和高级请求次数（见 [SDK issue #2834](https://github.com/github/copilot-sdk/issues/2834)），因此标为 **Output only**，不虚构输入成本。</sub>

## 安装

1. 到 [发布页](https://github.com/ZhangJiShun/TokenGlass/releases/latest) 下载最新的 `TokenGlass.dmg`（Apple 芯片 / macOS 13+）。
2. 打开后把 **TokenGlass** 拖进「应用程序」文件夹。
3. 首次打开如果被 macOS 拦截（安装包未做苹果公证），在「终端」执行下面一行再重新打开：

   ```bash
   sudo xattr -rd com.apple.quarantine /Applications/TokenGlass.app
   ```

TokenGlass 每小时检查一次 GitHub 发布页，有新版就在顶部轻提示，你点升级才会下载并用 SHA-256 校验安装。

> **从旧版 Tokei 升级？** 历史账本、设置、钥匙串密钥和多设备同步仓库会自动保留，无需重新配置。
>
> **需要 Windows 版本？** TokenGlass 目前专注把 macOS 13+ 原生体验做好；如果你希望支持 Windows，欢迎到 [GitHub Discussions](https://github.com/ZhangJiShun/TokenGlass/discussions) 或 Issues 留言点赞，我们会根据真实需求排期。

<details>
<summary><strong>从源码自己构建</strong>（macOS 13+，Swift 5.9+，不需要 Xcode）</summary>

```bash
git clone https://github.com/ZhangJiShun/TokenGlass.git
cd TokenGlass/Tokei && TOKEI_LOCAL_BUILD=1 bash package.sh && open ~/Library/Caches/tokei-package/TokenGlass.app
```

本机有开发者证书时自动用它签名（重装后钥匙串授权不掉）；没有则使用临时签名（可加 `TOKEI_CODESIGN_IDENTITY=-` 强制临时签名）。

</details>

## 多设备同步

几台电脑共用一个**你自己的私有 Git 仓库**，每台机器只提交自己那一份 JSON 快照，不含对话正文、账号凭据和额度信息。

- **Mac**：设置 → 多设备同步 → 打开开关，选好你的私有 Git 仓库目录。
- **Linux / 远程服务器**：展开下方命令一键配置。

<details>
<summary><strong>Linux / 远程服务器同步脚本</strong></summary>

```bash
git clone "<你的私有仓库>" ~/.tokei/sync
if curl -fsSL https://github.com/ZhangJiShun/TokenGlass/releases/latest/download/tokei-collector.pyz -o ~/.tokei/tokei-collector.pyz; then
printf '{"sync_dir":"~/.tokei/sync","device_id":"%s","auto_sync":true,"sync_interval":30}\n' "$(hostname -s)" > ~/.tokei/config.json
cat > ~/.tokei/tokei-sync.sh <<'TOKEI_SYNC_SCRIPT_EOF'
#! /usr/bin/env bash
# 只提交本机的快照文件；同步仓库里出现任何别的改动就停下，不上传也不覆盖。
set -o errexit -o nounset -o pipefail
tokei_home="$HOME/.tokei"
cd "$tokei_home/sync"
if command -v flock >/dev/null 2>&1; then
    exec 9>"$tokei_home/sync.lock"
    flock -n 9 || exit 0
fi
device_id=$(python3 -I -c 'import json,os;print(json.load(open(os.path.expanduser("~/.tokei/config.json"))).get("device_id",""))')
[ -n "$device_id" ] || { echo "Tokei sync: config.json 缺少 device_id" >&2; exit 1; }
device_file="$device_id.json"
stop_if_other_changes() {
    local others
    others=$(git -c core.quotePath=false status --porcelain=v1 --untracked-files=all -- . ":(exclude,literal)$device_file")
    if [ -n "$others" ]; then
        echo "Tokei sync: 同步仓库有本机快照以外的改动，已停止（未提交、未覆盖）：" >&2
        echo "$others" >&2
        exit 1
    fi
}
stop_if_other_changes
python3 "$tokei_home/tokei-collector.pyz" --json >/dev/null
[ -f "$device_file" ] || { echo "Tokei sync: 没有生成本机快照 $device_file" >&2; exit 1; }
stop_if_other_changes
git add -- ":(literal)$device_file"
git diff --cached --quiet || git commit -q --only -m "tokei sync $device_id" -- ":(literal)$device_file"
for attempt in 1 2 3
do
    git fetch -q origin main
    if ! git rebase -q origin/main; then
        git rebase --abort 2>/dev/null || true
        exit 1
    fi
    git push -q origin HEAD:main && exit 0
    sleep "$attempt"
done
echo "Tokei sync: 推送重试 3 次仍然失败" >&2
exit "1"
TOKEI_SYNC_SCRIPT_EOF
chmod 755 ~/.tokei/tokei-sync.sh
{ crontab -l 2>/dev/null | grep -v 'tokei-sync.sh' || true; echo '*/30 * * * * ~/.tokei/tokei-sync.sh >> ~/.tokei/sync.log 2>&1'; } | crontab -
else
  echo "下载采集器失败，请检查网络后重试" >&2
fi
```

</details>

## 隐私与联网

- **本机算**：token、成本与项目统计全部在本地完成，没有后端服务器，不收集也不上报任何使用数据。
- **只读数字**：只读取用量记录里的数字和模型名，不读对话正文。
- **联网都有开关**：每一处联网（查额度、核对价格、资讯页、检查更新、Git 同步）都列在 **设置 → 隐私与网络** 里，可随时开关（Kimi 实时额度可用环境变量 `TOKEI_KIMI_LIVE_QUOTA=0` 关闭）。
- **钥匙串存放**：填入的密钥（Sub2API、z.ai、MiniMax）保存在 macOS 钥匙串里；复用的本机登录态只读不改。
- **额度不进同步**：账号信息与订阅额度永远只留本机，不写入同步仓库。

## 数据来源与成本口径

简单说：**token 数 × 各家公开单价（美元 / 百万 token）**。工具自身已记成本的（Hermes、Pi、OpenCode 部分记录）直接使用原值；想自定义单价可写入 `~/.tokei/pricing_overrides.json`；历史账本 `~/.tokei/ledger.json` 会长期保留每日合计，避免旧日志清理后丢数据。

完整口径见 [CALCULATION.md](CALCULATION.md)、[CONTEXT.md](CONTEXT.md) 与 [docs/collector-spec/](docs/collector-spec/)。

## 支持与社区

如果 **TokenGlass（有数）** 帮你把 AI 花费和额度看得明明白白，**欢迎在右上角点个 ⭐ Star**，让更多 Mac 开发者看到它！

- **希望支持新的 AI 工具？** [提交适配申请 →](https://github.com/ZhangJiShun/TokenGlass/issues/new?template=tool_request.yml)
- **遇到 Bug？** [提交问题报告 →](https://github.com/ZhangJiShun/TokenGlass/issues/new?template=bug_report.yml)
- **想法、交流或提问？** [前往 Discussions →](https://github.com/ZhangJiShun/TokenGlass/discussions)
- **参与贡献？** 查看 [CONTRIBUTING.md](CONTRIBUTING.md)。

<p align="center">
  <a href="https://www.star-history.com/#ZhangJiShun/TokenGlass&Date">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=ZhangJiShun/TokenGlass&type=Date&theme=dark">
      <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/svg?repos=ZhangJiShun/TokenGlass&type=Date">
      <img alt="TokenGlass Star History 趋势图" src="https://api.star-history.com/svg?repos=ZhangJiShun/TokenGlass&type=Date" width="680">
    </picture>
  </a>
</p>

## 许可证

主体代码采用 [MIT License](LICENSE) 开源（Copyright (c) 2026 ZhangJiShun）。仓库中的第三方组件（`CZstd`、LobeHub 图标与 GitHub 商标素材）各自沿用原协议或商标规范，详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

## 致谢

TokenGlass（有数）的前身曾参考 [cclank/tokei](https://github.com/cclank/tokei) 的产品思路，当前全部源代码均已按行为独立重写。Cursor、Zed、Sub2API、z.ai 和 Antigravity 的额度查询参考了 [CodexBar](https://github.com/steipete/CodexBar) 的做法，按自己的方式重新实现。
