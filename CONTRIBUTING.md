# Contributing to TokenGlass

Thank you for your interest in **TokenGlass**! Contributions of all kinds are welcome — bug fixes, new AI tool collectors, pricing updates, localization (especially English & Japanese UI), and documentation.

## Quick Ways to Help

- **Star the repository** to help other developers discover TokenGlass.
- **Request a new AI tool** via the [Tool Request form](https://github.com/ZhangJiShun/TokenGlass/issues/new?template=tool_request.yml).
- **Report a bug** via the [Bug Report form](https://github.com/ZhangJiShun/TokenGlass/issues/new?template=bug_report.yml).
- **Join discussions** (including Windows demand feedback) in [GitHub Discussions](https://github.com/ZhangJiShun/TokenGlass/discussions).

## Where to Start Reading

- Architecture & repo layout: [docs/architecture.md](docs/architecture.md)
- High-risk paths & review checklist: [REVIEW.md](REVIEW.md)
- Collector tool & quota specs: [docs/collector-spec/README.md](docs/collector-spec/README.md)
- Client JSON contract & behavior specs: [docs/app-spec/README.md](docs/app-spec/README.md)
- Calculation methodology & glossary: [CALCULATION.md](CALCULATION.md), [CONTEXT.md](CONTEXT.md)

## Development & Verification

Requirements: macOS 13+, Swift 5.9+ (Command Line Tools, no Xcode required), Python 3.9+ (collector uses standard library only).

```bash
# Build the macOS app
swift build --package-path Tokei

# Build the standalone collector (.pyz)
scripts/build-collector.sh

# Run fast regression tests / Swift integration tests
scripts/test-fast.sh
scripts/test-fast.sh --swift

# Run full test suite (parallel)
scripts/test-fast.sh --all-parallel

# Check upstream independence guard (must stay at 0 lines)
python3 scripts/upstream_residue.py --check
```

For UI changes, verify with offscreen rendering instead of launching the full app:

```bash
Tokei/.build/debug/Tokei --shot out.png --mode cards|quota|dashboard|news|projects|tools|settings --scheme light|dark
```

### Adding a New AI Tool Collector

See the checklist in [docs/collector-spec/README.md](docs/collector-spec/README.md): add a module under `collector/tools/`, register it in `collector/tools/__init__.py`, update [docs/app-spec/model.md](docs/app-spec/model.md) and `Tokei/Sources/Tokei/Model.swift` if new fields are needed, add minimal synthetic tests in `tests/`, and update `CALCULATION.md` and the README tables.

### Guidelines

- Never commit personal paths, API keys, emails, or unredacted user logs.
- Keep `CLAUDE.md` as a symlink to `AGENTS.md` and keep `AGENTS.md` concise (`tests/test_project_rules.py` enforces this).
- Respect macOS 13+ compatibility and `TokeiCore` zero-UI boundaries (`tests/test_architecture_boundaries.py` enforces this).
- When updating README, `install.sh`, or `skills/*.md` sync snippets, always keep `python3 -I` so scripts never import untrusted modules from a sync repo directory (`tests/test_python_cwd_guard.py` enforces this).
- By contributing, you agree that your contributions will be licensed under the [MIT License](LICENSE).
