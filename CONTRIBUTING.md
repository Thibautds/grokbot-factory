# Contributing to Lunta Coding Factory

Thank you for your interest in contributing!

## Principles
- **Zero-LLM control plane:** Orchestration scripts in `bin/` and `lib/` must stay deterministic, fast, and shell/Python-only.
- **Portable by default:** Never hardcode machine-specific paths, personal usernames, private repo names, or credentials. All paths and targets must flow through `lib/config.sh`.
- **Safe defaults:** New automation actions should default to `observe` mode and support `--dry-run`.

## Running Tests
Every change must pass the full offline test suite before opening a pull request:

```bash
./tests/run-all.sh
```

Tests must be 100% self-contained:
- Use temporary directories (`mktemp -d` with `trap 'rm -rf "$TMP"' EXIT`).
- Build temporary Git fixture repos rather than referencing external checkouts.
- Mock `gh` or external binaries so CI runs completely offline.

## Code Quality Checks
- Run `bash -n` on modified shell scripts.
- Run `python3 -m py_compile` on modified Python modules.
- Ensure no secrets, tokens, or personal environment files (`.env`) are staged before committing.

## License
By contributing, you agree that your contributions will be licensed under the [MIT License](LICENSE).
