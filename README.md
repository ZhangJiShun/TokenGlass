<p align="center">
  <img src="docs/assets/icon.png" width="96" height="96" alt="TokenGlass macOS menu bar app icon">
</p>

<h1 align="center">TokenGlass</h1>

<p align="center">
  <strong>Crystal-clear local tracking for every AI token you use.</strong><br>
  <sub>A native macOS menu bar monitor for Claude Code, Codex, Gemini CLI, Antigravity, Cursor, GitHub Copilot, and 25+ AI coding tools — 100% local, zero telemetry.</sub>
</p>

<p align="center">
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="README.ja.md">日本語</a>
</p>

<p align="center">
  <a href="https://github.com/ZhangJiShun/TokenGlass/releases"><img src="https://img.shields.io/github/v/release/ZhangJiShun/TokenGlass?style=flat-square&color=E07059" alt="Latest Release"></a>
  <img src="https://img.shields.io/badge/macOS-13%2B-111111?style=flat-square&logo=apple&logoColor=white" alt="macOS 13+">
  <img src="https://img.shields.io/badge/Swift-5.9%2B-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 5.9+">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-2EA043?style=flat-square" alt="MIT License"></a>
  <img src="https://img.shields.io/badge/Privacy-100%25%20Local-0A7EA4?style=flat-square" alt="100% Local Zero Telemetry">
  <a href="https://github.com/ZhangJiShun/TokenGlass/stargazers"><img src="https://img.shields.io/github/stars/ZhangJiShun/TokenGlass?style=flat-square&color=F59E0B" alt="GitHub Stars"></a>
</p>

<p align="center">
  <a href="https://github.com/ZhangJiShun/TokenGlass/releases/latest"><strong>Download DMG</strong></a> ·
  <a href="#why-tokenglass">Why TokenGlass</a> ·
  <a href="#supported-ai-tools">Supported Tools</a> ·
  <a href="#privacy--network">Privacy</a> ·
  <a href="https://github.com/ZhangJiShun/TokenGlass/stargazers">⭐ Star on GitHub</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/hero-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/hero-light.png">
    <img src="docs/assets/hero-dark.png" width="100%" alt="TokenGlass macOS menu bar app tracking Claude Code, Codex, Gemini, and Antigravity token usage, cache hit rates, costs, and live quota rings">
  </picture>
</p>

<p align="center">
  <img src="docs/assets/menubar-preview.png" width="100%" alt="TokenGlass live menu bar quota rings in macOS light and dark modes">
</p>

---

## Why TokenGlass?

If you switch between Claude Code, Codex, Gemini CLI, Cursor, and Copilot every day, it is hard to answer three simple questions: **how many tokens did I use, what would it cost at API rates, and how much subscription quota is left?**

TokenGlass puts all three right in your macOS menu bar:

- **25+ AI Tools in One Place** — Unified token counts, API-equivalent cost estimates, cache hit ratios, response speed, and live subscription quotas across the AI coding tools you actually use.
- **100% Local & Auditable Privacy** — Usage and cost are computed on your Mac from each tool's local logs. No login required for usage stats, no prompt content read, no telemetry server, ever.
- **Native SwiftUI Liquid Glass** — Built specifically for macOS 13+ with a live quota dial, dynamic menu bar rings, light/dark appearances, and smooth native performance — no Electron bloat.
- **Multi-Device Git Sync & Vendor Pricing** — Merge usage across Macs and remote Linux servers using your own private Git repo. Starting prices come from official vendor rate cards with optional daily verification.

> **Note on UI Language:** The current macOS app interface ships in Simplified Chinese (`zh-Hans`). English and Japanese UI localization are planned — contributions are welcome!

## Features

- **Menu Bar at a Glance** — Dynamic rings track your active AI tool and shift orange/red as quotas run low. Choose a single calm mark, active ring, or dual quota windows.
- **Tool Cards & Model Breakdown** — Input, output, cache read/write, reasoning tokens, cache hit rate, estimated cost, and per-model unit prices in one glance.
- **7 Time Ranges** — Today, Yesterday, This Week, Last Week, This Month, This Year, and All Time.
- **Analytics & Quota History** — Daily cost trends, weekly heatmaps, tool/model share breakdowns, and rolling quota consumption curves.
- **Project Footprint** — See which folders and repositories consume the most tokens and cost.
- **Claude Multi-Account** — Separate quota tracking and one-click switching when you juggle multiple Claude accounts.
- **Multi-Device Sync** — Combine usage from multiple Macs and headless Linux servers through your own private Git repository.
- **Year in Review, Sit Reminders & Keep-Awake** — Annual usage recap, gentle posture reminders, and a quick awake toggle built right in.

## Supported AI Tools

| Category | Tools | What TokenGlass Tracks |
|---|---|---|
| **Major Coding Agents** | Claude Code | Tokens, cost, models, projects; 5h / weekly quotas & multi-account |
| | Codex (CLI & Desktop) | Tokens, cost (with service tiers), models, projects; 5h / weekly quotas, reset cards, Reserve quota |
| | Gemini CLI / Antigravity | Tokens, thinking tokens, cost, models; local Antigravity quotas |
| | Grok Build / Grok Bot | Tokens, cost, models, speed; opt-in official quota & usage events |
| | GitHub Copilot | Output tokens (incl. reasoning), premium requests, models, projects (`Output only`)* |
| | Devin | Tokens, cost, models; daily / weekly quotas & plan info |
| **Open & Regional Agents** | OpenCode | Tokens, cost, models; opt-in OpenCode Go quota |
| | Kimi Code | Tokens, cost, models, projects; 5h / cycle quotas |
| | Qwen Code | Tokens, thinking tokens, cost, models |
| | MiniMax Code | Tokens, cost, models, projects; optional API-key quota |
| | DeepSeek Harness | Tokens, peak/off-peak CNY cost, models, projects |
| | WorkBuddy / WorkBuddy AI | Tokens, cost, cache hit, models, projects |
| | CodeBuddy Code | Tokens, credits, models, projects |
| | Hermes, Pi, Prime Agent, OpenClaw | Tokens, cost, models (plus task counts for OpenClaw) |
| | ZCode, MiMoCode, Muse Code, Command Code | Tokens, cost, models |
| | Qoder (Desktop, QoderWork, CLI, CN) | Calls, sessions, duration, tokens/credits when recorded |
| | Doubao Work | Agent session counts; optional connected quota |
| | Muse Desktop (opt-in, local-only) | Cached chat tokens & speed (not synced) |
| | Skydive (local-only) | Sessions, tasks, and duration; shares Codex weekly quota (not synced) |
| **Quota-Only (Opt-In)** | Cursor, Zed, Sub2API, z.ai / GLM, QwenWork | Subscription quotas & account status (disabled by default) |

<sub>* GitHub Copilot's local logs only confirm output tokens and premium request counts reliably (see [copilot-sdk#2834](https://github.com/github/copilot-sdk/issues/2834)), so TokenGlass displays Copilot as **Output only** without guessing input costs.</sub>

## Installation

1. Download the latest `TokenGlass.dmg` from [GitHub Releases](https://github.com/ZhangJiShun/TokenGlass/releases/latest) (Apple Silicon / `arm64`, macOS 13+).
2. Open the disk image and drag **TokenGlass** into **Applications**.
3. On first launch, macOS may warn that the app is not notarized. Clear the quarantine flag in Terminal and reopen:

   ```bash
   sudo xattr -rd com.apple.quarantine /Applications/TokenGlass.app
   ```

TokenGlass checks GitHub Releases once per hour and shows a subtle prompt when a newer version is available — updates only download and install when you click **Upgrade**, verified with SHA-256 checksums.

> **Upgrading from Tokei?** Your existing history ledger, settings, Keychain credentials, and multi-device sync repository carry over automatically. No data is lost.
>
> **Looking for Windows?** TokenGlass currently focuses on delivering the best native macOS 13+ experience. If you would like a Windows version, please let us know in [GitHub Discussions](https://github.com/ZhangJiShun/TokenGlass/discussions) or open an issue — we prioritize based on real demand.

<details>
<summary><strong>Build from source</strong> (macOS 13+, Swift 5.9+, no Xcode required)</summary>

```bash
git clone https://github.com/ZhangJiShun/TokenGlass.git
cd TokenGlass/Tokei && TOKEI_LOCAL_BUILD=1 bash package.sh && open ~/Library/Caches/tokei-package/TokenGlass.app
```

When a local signing certificate exists, `package.sh` uses it so Keychain items stay accessible across rebuilds; otherwise it falls back to ad-hoc signing (`TOKEI_CODESIGN_IDENTITY=-` to force ad-hoc). Release DMGs on GitHub are ad-hoc signed.

</details>

## Multi-Device Sync

Sync multiple Macs and remote Linux servers using **your own private Git repository**. Each machine writes only its own JSON usage snapshot — no conversation logs, no credentials, no quotas ever leave your machine.

- **On Mac:** Go to **Settings → Multi-Device Sync**, turn it on, and select your private Git repo folder.
- **On Linux / remote servers:** Expand the setup snippet below.

<details>
<summary><strong>Linux / headless server setup script</strong></summary>

```bash
git clone "<your-private-sync-repo>" ~/.tokei/sync
# Stops immediately if downloading the collector fails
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
  echo "Failed to download collector. Check your network and retry." >&2
fi
```

</details>

## Privacy & Network

- **Computed Locally:** Token counts, costs, and project stats run 100% on your Mac. TokenGlass has no backend server and sends zero telemetry.
- **Metadata Only:** Reads only numeric usage fields from local tool records — never your chat prompts or code.
- **Every Call Has a Switch:** All outbound requests (quota checks, pricing refresh, news feed, update check, Git sync) are listed clearly in **Settings → Privacy & Network** with individual toggles. (Kimi live quota can be disabled via `TOKEI_KIMI_LIVE_QUOTA=0`.)
- **Opt-In Credentials:** API keys you enter (Sub2API, z.ai, MiniMax) are stored in the macOS Keychain, never plain config files. Reused logins (Cursor, Zed, Codex, Kimi) are strictly read-only.
- **Quotas Stay Local:** Account details and subscription quotas are never written to your multi-device sync repository.

## Data Sources & Cost Calculation

TokenGlass multiplies local token counts (input, output, cache read, cache write) by public API rates per million tokens. Tools that record their own cost (such as Hermes, Pi, and parts of OpenCode) use those exact values.

- Starting prices are built by `scripts/build_pricing.py` from official OpenAI, Anthropic, Google, xAI, DeepSeek, and MiniMax pricing pages, with OpenRouter catalog fallback.
- Override any model rate locally in `~/.tokei/pricing_overrides.json`.
- A persistent daily ledger (`~/.tokei/ledger.json`) preserves history even after tools prune old local logs.

For full methodology and field definitions, see [CALCULATION.md](CALCULATION.md), [CONTEXT.md](CONTEXT.md), and [docs/collector-spec/](docs/collector-spec/).

<details>
<summary><strong>Where TokenGlass reads local usage records</strong> (local tool paths)</summary>

| Tool | Local Record Location |
|---|---|
| Claude Code | `~/.claude/projects/` (including subagents) |
| Codex | `~/.codex/sessions/` and `~/.codex/archived_sessions/` |
| Gemini CLI / Antigravity | `~/.gemini/` client `conversations/` databases |
| Grok Build | `~/.grok/logs/unified.jsonl` and `~/.grok/sessions/` |
| Grok Bot | `~/Library/Application Support/Grok Bot/sand-client-persistence/` |
| Kimi Code | `~/.kimi-code/` (legacy `~/.kimi/`) |
| Qwen Code | `~/.qwen/` |
| OpenCode | `~/.local/share/opencode/` database (legacy `storage/message/`) |
| GitHub Copilot | `~/.copilot/` session logs and database |
| Devin | `~/.local/share/devin/cli/sessions.db` |
| MiniMax Code | `~/.minimax/v2/sqlite/runtime-state.sqlite` |
| DeepSeek Harness | `~/.dsh/sessions/` |
| WorkBuddy / AI / CodeBuddy | `~/.workbuddy/projects/`, `~/.workbuddy-ai/projects/`, `~/.codebuddy/projects/` |
| Hermes | `~/.hermes/state.db` and profile databases |
| Pi / Prime Agent | `~/.pi/agent/sessions/` (incl. `~/.omp/`), `~/.prime/agent/` |
| OpenClaw | `~/.openclaw/state/openclaw.sqlite` |
| ZCode | `~/.zcode/cli/db/db.sqlite` |
| MiMoCode | `~/.local/share/mimocode/` or `~/Library/Application Support/mimocode/` |
| Muse Code | `~/.local/share/muse/sessions/` |
| Command Code | `~/.commandcode/projects/` |
| Qoder Suite | QoderWork: `~/Library/Application Support/QoderWork/data/agents.db`; CLI: `~/.qoder/projects/`, CN: `~/.qoder-cn/projects/` |
| Doubao Work | `~/Library/Application Support/DoubaoWork/` |
| Muse Desktop | `~/Library/Caches/com.meta.endo/HatchEmbedDurableCache/chat-main-transcript.json` (opt-in) |
| Skydive | `~/Library/Application Support/com.openai.sky.dive/Tasks/` |

Most paths can be overridden with `TOKEI_*` environment variables — see [docs/collector-spec/](docs/collector-spec/).

</details>

## Support & Community

If TokenGlass helps you keep track of your AI coding spend and quotas, **giving the repo a ⭐ Star** is the best way to help more developers discover it.

- **Missing an AI tool?** [Request tool support →](https://github.com/ZhangJiShun/TokenGlass/issues/new?template=tool_request.yml)
- **Found a bug?** [Open a bug report →](https://github.com/ZhangJiShun/TokenGlass/issues/new?template=bug_report.yml)
- **Ideas, feedback, or questions?** [Join GitHub Discussions →](https://github.com/ZhangJiShun/TokenGlass/discussions)
- **Want to contribute?** Read [CONTRIBUTING.md](CONTRIBUTING.md).

<p align="center">
  <a href="https://www.star-history.com/#ZhangJiShun/TokenGlass&Date">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=ZhangJiShun/TokenGlass&type=Date&theme=dark">
      <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/svg?repos=ZhangJiShun/TokenGlass&type=Date">
      <img alt="TokenGlass GitHub Star History Chart" src="https://api.star-history.com/svg?repos=ZhangJiShun/TokenGlass&type=Date" width="680">
    </picture>
  </a>
</p>

## License

TokenGlass is open-source software licensed under the [MIT License](LICENSE) — Copyright (c) 2026 ZhangJiShun. Third-party components (`CZstd`, LobeHub icons, GitHub trademark mark) remain under their respective licenses or guidelines; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## Acknowledgments

TokenGlass was originally inspired by [cclank/tokei](https://github.com/cclank/tokei) and independently rewritten from scratch by behavior. Quota polling patterns for Cursor, Zed, Sub2API, z.ai, and Antigravity drew inspiration from [CodexBar](https://github.com/steipete/CodexBar).
