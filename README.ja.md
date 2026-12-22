<p align="center">
  <img src="docs/assets/icon.png" width="96" height="96" alt="TokenGlass アプリアイコン">
</p>

<h1 align="center">TokenGlass（有数）</h1>

<p align="center">
  <strong>すべての AI トークン消費と残量を、メニューバーでひと目で。</strong><br>
  <sub>Claude Code、Codex、Gemini CLI、Antigravity、Cursor、GitHub Copilot など 25 以上の AI 開発ツールに対応した、100% ローカル・テレメトリゼロの macOS メニューバーアプリ。</sub>
</p>

<p align="center">
  <a href="README.md">English</a> · <a href="README.zh-CN.md">简体中文</a> · <strong>日本語</strong>
</p>

<p align="center">
  <a href="https://github.com/ZhangJiShun/TokenGlass/releases"><img src="https://img.shields.io/github/v/release/ZhangJiShun/TokenGlass?style=flat-square&color=E07059" alt="最新リリース"></a>
  <img src="https://img.shields.io/badge/macOS-13%2B-111111?style=flat-square&logo=apple&logoColor=white" alt="macOS 13+">
  <img src="https://img.shields.io/badge/Swift-5.9%2B-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 5.9+">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-2EA043?style=flat-square" alt="MIT License"></a>
  <img src="https://img.shields.io/badge/Privacy-100%25%20Local-0A7EA4?style=flat-square" alt="100% ローカル">
  <a href="https://github.com/ZhangJiShun/TokenGlass/stargazers"><img src="https://img.shields.io/github/stars/ZhangJiShun/TokenGlass?style=flat-square&color=F59E0B" alt="GitHub Stars"></a>
</p>

<p align="center">
  <a href="https://github.com/ZhangJiShun/TokenGlass/releases/latest"><strong>DMG をダウンロード</strong></a> ·
  <a href="#主な特徴">特徴</a> ·
  <a href="#対応ツール">対応ツール</a> ·
  <a href="#プライバシーと通信">プライバシー</a> ·
  <a href="https://github.com/ZhangJiShun/TokenGlass/stargazers">⭐ Star で応援</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/hero-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/hero-light.png">
    <img src="docs/assets/hero-dark.png" width="100%" alt="TokenGlass macOS メニューバーアプリ：クオータダイヤル、モデル別トークン内訳、キャッシュヒット率、プライバシー設定">
  </picture>
</p>

<p align="center">
  <img src="docs/assets/menubar-preview.png" width="100%" alt="TokenGlass メニューバーの動的クオータ表示（ライト・ダークモード）">
</p>

---

## 主な特徴

複数の AI コーディングツールを併用していると、**「今日どれだけトークンを使ったか」「API 料金換算でいくらか」「サブスクの残り枠はあと何%か」** が分かりにくくなります。TokenGlass はそれらを Mac のメニューバーに集約します。

- **25 以上の AI ツールに対応**：トークン数、推定コスト（USD）、キャッシュヒット率、生成速度、クオータ残量とリセット時刻をひとつのパネルに統合。
- **100% ローカル・ゼロ送信**：集計は Mac 上のローカルログのみから実行。会話本文は読まず、外部サーバーへのテレメトリ送信は一切ありません。
- **ネイティブ SwiftUI × Liquid Glass**：macOS 13+ 向けに軽量設計。動的メニューバーアイコン、クオータダイヤル、ライト／ダーク外観に自動対応。
- **プライベート Git で複数端末同期**：手持ちのプライベート Git リポジトリ経由で、複数の Mac や Linux サーバーの使用量を統合できます。

> **UI 言語について：** 現在のアプリ画面は簡体字中国語（`zh-Hans`）です。英語・日本語 UI のローカライズ対応 PR も歓迎しています。

## 対応ツール

| カテゴリ | ツール | 取得できる情報 |
|---|---|---|
| **主要ツール** | Claude Code | トークン、コスト、モデル、プロジェクト；5時間 / 週間クオータ、複数アカウント |
| | Codex（CLI / Desktop） | トークン、サービスティア別コスト、モデル、プロジェクト；クオータ、リセットカード、Reserve |
| | Gemini CLI / Antigravity | トークン、思考トークン、コスト、モデル；ローカル Antigravity クオータ |
| | Grok Build / Grok Bot | トークン、コスト、モデル、速度；任意の公式クオータ・イベント取得 |
| | GitHub Copilot | 出力トークン（推論含む）、プレミアムリクエスト数、モデル、プロジェクト（`Output only`）* |
| | Devin | トークン、コスト、モデル；日次 / 週次クオータ |
| **その他エージェント** | OpenCode, Kimi Code, Qwen Code, MiniMax Code, DeepSeek Harness, WorkBuddy / AI, CodeBuddy Code | トークン、コスト、モデル、一部クオータ |
| | Hermes, Pi, Prime Agent, OpenClaw, ZCode, MiMoCode, Muse Code, Command Code, Qoder, Doubao Work | トークン、コスト、モデル、セッション数など |
| | Muse Desktop（初期オフ・ローカルのみ） / Skydive（ローカルのみ） | トークン・速度（Muse）、セッション・タスク・時間（Skydive、同期対象外） |
| **クオータのみ（初期オフ）** | Cursor, Zed, Sub2API, z.ai / GLM, QwenWork | サブスク残量・アカウント状態 |

<sub>* Copilot のローカルログは出力トークンとリクエスト数のみ信頼できるため、`Output only` として表示します。</sub>

## インストール

1. [Releases](https://github.com/ZhangJiShun/TokenGlass/releases/latest) から最新の `TokenGlass.dmg` をダウンロード（Apple Silicon / macOS 13+）。
2. **TokenGlass** を **アプリケーション** フォルダへドラッグ。
3. 未公証アプリのため初回起動がブロックされる場合は、ターミナルで以下を実行してから開いてください：

   ```bash
   sudo xattr -rd com.apple.quarantine /Applications/TokenGlass.app
   ```

旧版の **Tokei** からアップデートする場合も、履歴台帳・設定・キーチェーンのキー・同期設定はそのまま引き継がれます。

> **Windows 版をお探しの方へ：** 現在は macOS 13+ のネイティブ体験に集中しています。Windows 版をご希望の方は [GitHub Discussions](https://github.com/ZhangJiShun/TokenGlass/discussions) または Issue でお知らせください。要望に応じて検討します。

<details>
<summary><strong>ソースコードからビルド</strong>（macOS 13+ / Swift 5.9+）</summary>

```bash
git clone https://github.com/ZhangJiShun/TokenGlass.git
cd TokenGlass/Tokei && TOKEI_LOCAL_BUILD=1 bash package.sh && open ~/Library/Caches/tokei-package/TokenGlass.app
```

</details>

## プライバシーと通信

- トークン数・コスト・プロジェクト統計はすべてローカルで計算されます。
- すべての外部通信（クオータ照会、価格表更新、ニュース、更新確認、Git 同期）は **設定 → プライバシーとネットワーク** から個別にオン／オフできます。
- 入力した API キーは macOS キーチェーンに保存され、クオータ情報やアカウント情報は Git 同期リポジトリには書き込まれません。

詳しくは [CALCULATION.md](CALCULATION.md)、[CONTEXT.md](CONTEXT.md)、[docs/collector-spec/](docs/collector-spec/) を参照してください（Linux 同期スクリプトは [README.md](README.md#multi-device-sync) に記載）。

## コミュニティ・応援

TokenGlass が日々の AI 開発に役立ったら、**⭐ Star を押していただけると励みになります！**

- **新しいツールの対応リクエスト**：[Tool Request を送る →](https://github.com/ZhangJiShun/TokenGlass/issues/new?template=tool_request.yml)
- **不具合報告**：[Bug Report を送る →](https://github.com/ZhangJiShun/TokenGlass/issues/new?template=bug_report.yml)
- **質問・アイデア交換**：[GitHub Discussions →](https://github.com/ZhangJiShun/TokenGlass/discussions)
- **コントリビュート**：[CONTRIBUTING.md](CONTRIBUTING.md)

## ライセンス

[MIT License](LICENSE)（Copyright (c) 2026 ZhangJiShun）。サードパーティコンポーネント（`CZstd`、LobeHub アイコン、GitHub ロゴ）はそれぞれのライセンスおよびガイドラインに従います（[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)）。

## 謝辞

TokenGlass は [cclank/tokei](https://github.com/cclank/tokei) のコンセプトを着想元に、振る舞いをベースとして独自にゼロから再実装されました。Cursor / Zed / Sub2API / z.ai / Antigravity のクオータ取得設計は [CodexBar](https://github.com/steipete/CodexBar) を参考にしています。
