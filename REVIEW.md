# TokenGlass 代码审查清单

大改动（数百行以上或跨模块调整）和触碰下列高危路径的改动，提交前用全新上下文按本清单独立审一遍；只拦真实缺陷、越界与安全问题，不挑风格小建议。

## 高危路径

- **凭据与钥匙串**：`Tokei/Sources/Tokei/ProviderCredentialStore.swift`、`Tokei/Sources/GrokBotBridge/GrokBotQuotaBridge.swift`、`collector/quotas/`
- **自更新安全**：`Tokei/Sources/Tokei/Updater.swift`、`Tokei/Sources/Tokei/UpdateTransfer.swift`、`Tokei/Sources/TokeiUpdateSecurity/`
- **多设备同步事务**：`Tokei/Sources/Tokei/SyncGitTransaction.swift`、`collector/sync.py`、`install.sh`
- **打包与公开发布**：`Tokei/package.sh`、`scripts/publish-public.sh`、`scripts/hooks/pre-commit`

## 安全与隐私

- 令牌、API Key、密码只留内存或系统钥匙串，不写日志、不进 `~/.tokei/config.json`、不写进同步快照。
- 后台读取钥匙串一律禁弹授权框；只有用户在设置页主动点「授权」时允许弹框；读取失败绝不清除已有授权或密钥。
- 禁止读取其他进程的环境变量（`ps eww`、`KERN_PROCARGS`、`/proc/*/environ`）。
- 新增联网请求必须挂在隐私开关或环境变量守门下，不静默外连；运行时绝不连接上游域名或仓库。
- Shell/Markdown 同步片段里的内联 Python 必须使用 `python3 -I`（或先从 `sys.path` 剔除当前目录），防止同步仓库同名文件劫持模块导入。
- 公开仓快照严禁混入 `.env`、证书、个人邮箱、本机用户名路径、密钥特征或内部审查归档。

## 架构与平台边界

- 最低支持 macOS 13，禁止使用 macOS 14+ 独有 API（由 `tests/test_architecture_boundaries.py` 守护）。
- `TokeiCore` 与纯领域/模型文件零 SwiftUI、AppKit 导入；Swift 文件零循环依赖；`main.swift` 零反向依赖。
- 禁止 `NSApp.delegate as? AppDelegate` 反向定位；统一使用 `FSEventWatcher` / `SystemEventTap`，禁止 `try? proc.run()` 后直接 `waitUntilExit()`。
- 新增 `@AppStorage` 必须引用 `AppPreferences.<key>.name`，不新增手写字符串字面量。
- 保持 `arm64` + `x86_64` 通用二进制 `lipo` 校验、`TokeiUpdateRepo` 指向 `ZhangJiShun/TokenGlass`，以及 `scripts/upstream_residue.py --check` 0 行基线。
- 暂不引入 `windows/` 目录或非 macOS CI 工作流（相关护栏在 `tests/test_architecture_boundaries.py`）。
- 涉及 `UsageSnapshot` / `Model.swift` 解码必须走 `Usage.decode(from:)`（16 MB 栈专用线程），不直接调用 `JSONDecoder().decode`。

## 验收与收敛

- 最后一处改动后、提交前跑完 `scripts/test-fast.sh --all-parallel` 与 `python3 scripts/upstream_residue.py --check`；改界面须附离屏截图确认。
- 发现新的一类问题时，优先落成自动化守卫测试或类型约束，只在无法机械判断时补进文字规则。
