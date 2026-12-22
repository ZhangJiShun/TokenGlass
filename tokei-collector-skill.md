# TokenGlass 采集器（装在远程机器上）

作用：读取这台机器上各个 AI 工具的用量记录，写进你自己的私有 Git 仓库，让 Mac 上的 TokenGlass（有数）面板能把所有机器的用量合在一起看。

> **交互式配置向导**（推荐给 Agent 使用）：见 [skills/tokenglass-setup.md](skills/tokenglass-setup.md)。

## 一键安装

对远程机器上的 Agent 说一句：

```
请安装 TokenGlass 采集器，同步仓库填 <your-sync-repo-url>，设备名填 <server-name>
```

它只需要执行这一条命令：

```bash
curl -fsSL "https://raw.githubusercontent.com/ZhangJiShun/TokenGlass/main/install.sh" \
  | bash -s -- --repo "<your-sync-repo-url>" --name "<server-name>"
```

## 装好以后的运行过程

1. 同步仓库克隆到 `~/.tokei/sync/`，采集器下载到 `~/.tokei/tokei-collector.pyz`。
2. 定时任务每 30 分钟（默认）执行 `~/.tokei/sync.sh`，扫描本机支持的工具并写入 `~/.tokei/sync/<设备名>.json`。
3. 脚本带防并发锁，并先检查同步仓库有没有本机快照以外的改动；只提交本机 `<设备名>.json`，然后 `git fetch`、`rebase`、`push`（失败自动重试 3 次）。
4. Mac 上的 TokenGlass 读取同一个私有仓库，把各设备的数据合并显示（对话正文、账号凭据和订阅额度不会写入同步仓库）。

## 会读取的本地记录

哪个工具装了就读哪个，没装的自动跳过（完整列表与环境变量覆盖见 [docs/collector-spec/README.md](docs/collector-spec/README.md)）：

- Claude Code：`~/.claude/`
- Codex：`~/.codex/`
- Gemini CLI / Antigravity：`~/.gemini/`
- Grok Build：`~/.grok/`
- Grok Bot：`~/Library/Application Support/Grok Bot/sand-client-persistence/`
- Devin：`~/.local/share/devin/cli/sessions.db`
- GitHub Copilot：`${TOKEI_COPILOT_DIR:-~/.copilot}/`
- Kimi Code：`${KIMI_CODE_HOME:-~/.kimi-code}/`（旧版 `${KIMI_SHARE_DIR:-~/.kimi}/`）
- Qwen Code：`~/.qwen/`
- OpenCode：`~/.local/share/opencode/`
- MiniMax Code：`~/.minimax/v2/`
- DeepSeek Harness：`~/.dsh/sessions/`
- WorkBuddy / WorkBuddy 国际版 / CodeBuddy：`~/.workbuddy/projects/`、`~/.workbuddy-ai/projects/`、`~/.codebuddy/projects/`
- Hermes：`~/.hermes/`
- Pi / Prime Agent：`~/.pi/agent/sessions/`（含 `~/.omp/`）、`~/.prime/agent/`
- OpenClaw：`~/.openclaw/`
- ZCode：`~/.zcode/cli/db/db.sqlite`
- MiMoCode：`~/.local/share/mimocode/` 或 `~/Library/Application Support/mimocode/`
- Muse Code：`${TOKEI_MUSE_DIR:-~/.local/share/muse}/sessions/`
- Command Code：`${TOKEI_CMDCODE_DIR:-~/.commandcode}/projects/`
- Qoder 系列：QoderWork（`~/Library/Application Support/QoderWork/data/agents.db`）、Qoder CLI（`~/.qoder/projects/`）、Qoder CN（`~/.qoder-cn/projects/`）
- 豆包工作（Doubao Work）：`~/Library/Application Support/DoubaoWork/`

> 注：Muse 桌面版（默认关闭）与 Skydive 仅统计本机，不参与多设备同步。

## 想卸载时

```bash
crontab -l 2>/dev/null | grep -Ev 'tokei/sync\.sh|tokei-sync\.sh' | crontab -
rm -rf "$HOME/.tokei"
```
