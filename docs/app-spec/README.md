# 客户端数据与行为契约索引（`Tokei/`）

本目录记录 TokenGlass macOS 客户端的数据接口、统计口径与高危系统行为契约。修改对应代码前请先核对并同步更新相应文档，确保旧数据文件和同步快照保持向后兼容。

| 文档 | 管什么 | 对应代码 |
|---|---|---|
| [model.md](model.md) | `UsageSnapshot` JSON 解码规则、区间结构、速度合并、全局格式化（`Fmt`） | `Tokei/Sources/Tokei/Model.swift` |
| [stats.md](stats.md) | 统计页（额度 / 用量）、热力图、回顾卡片、复制汇总文字口径 | `UsageSummaryBuilder.swift`、`QuotaHistory*.swift`、`Dashboard*.swift`、`Wrapped*.swift` |
| [sync.md](sync.md) | `~/.tokei/config.json` 同步字段、跨设备合并、Git 事务安全参数 | `Tokei/Sources/Tokei/Sync*.swift` |
| [credentials.md](credentials.md) | 钥匙串密钥读写、Zed 只读凭据、Grok Bot 辅助进程安全边界（高危） | `ProviderCredentialStore.swift`、`GrokBotQuotaBridge.swift` |
| [login-item.md](login-item.md) | 开机自启双方式（系统登录项 + 自写启动项）与诊断命令 | `LoginItemManager.swift` |

> 其他跨端参考：整体架构见 [../architecture.md](../architecture.md)，采集器规格见 [../collector-spec/README.md](../collector-spec/README.md)，高危审查清单见 [../../REVIEW.md](../../REVIEW.md)。
