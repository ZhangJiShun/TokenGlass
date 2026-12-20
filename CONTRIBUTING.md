# Contributing to TokenGlass

Thank you for your interest in **TokenGlass**! Contributions of all kinds are welcome — bug fixes, new AI tool collectors, pricing updates, localization (especially English & Japanese UI), and documentation.

## Quick Ways to Help

- **Star the repository** to help other developers discover TokenGlass.
- **Request a new AI tool** via the [Tool Request form](https://github.com/ZhangJiShun/TokenGlass/issues/new?template=tool_request.yml).
- **Report a bug** via the [Bug Report form](https://github.com/ZhangJiShun/TokenGlass/issues/new?template=bug_report.yml).
- **Join discussions** in [GitHub Discussions](https://github.com/ZhangJiShun/TokenGlass/discussions).

## Development & Verification

Requirements: macOS 13+, Swift 5.9+ (Command Line Tools), Python 3.9+ (collector uses standard library only).

```bash
# Build the macOS app
swift build --package-path Tokei

# Run fast regression tests
scripts/test-fast.sh

# Run full test suite (parallel)
scripts/test-fast.sh --all-parallel

# Check upstream independence guard
python3 scripts/upstream_residue.py --check
```

### Guidelines

- Never commit personal paths, API keys, emails, or unredacted user logs.
- Add tests for collector parsers or bug fixes using minimal synthetic fixtures.
- When updating README sync snippets, always keep `python3 -I` so scripts never import untrusted modules from a sync repo directory (`tests/test_python_cwd_guard.py` enforces this).
- By contributing, you agree that your contributions will be licensed under the [MIT License](LICENSE).
