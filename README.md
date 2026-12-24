# GrokBot Factory

![GrokBot Factory Architecture Overview](assets/factory-overview.png)

A deterministic, zero-LLM control plane for orchestrating parallel AI coding agents (Claude Code and Codex CLI) in isolated Git worktrees — with local preflight gates, automated review/fix/CI chaining, and exact-head auto-merge.

Built in portable Bash and Python 3 with no external daemon or database required.

---

## Why a Deterministic Control Plane?

Running autonomous coding agents at scale fails when orchestration lives inside ad-hoc prompts. GrokBot Factory separates **agent execution** from **pipeline control**:

- **Isolated Git Worktrees:** Every lane runs in its own worktree and branch under strict `MAX_LANES` and free-memory admission gates.
- **Machine-Readable Result Contracts:** Every lane emits a fixed header (`RESULT:`, `HEAD:`, `VERDICT:`, `NEXT:`) parsed deterministically by shell scripts — no LLM needed to route state transitions.
- **Local Precheck & CI Preflight:** Catch trailing whitespace, conflict markers, glued test paths, rebase conflicts, and stale PR heads locally before spending remote CI minutes.
- **Exact-Head Auto-Merge:** Pull requests merge only when review approval and CI `PASS` both match the exact 40-character commit SHA (or a verified pure rebase with identical `git patch-id`).
- **Safe Progressive Rollout (`observe` → `auto`):** Every automation gate defaults to `observe` mode (logging `WOULD` actions without mutating GitHub) and can be promoted per gate via `bin/set-mode.sh`.
- **Self-Healing Supervision:** Watchdog heartbeat monitoring, dead-lane reaping, usage-limit pause/requeue, optional Codex CLI fallback, and a SHA-256 state-fingerprint `loop-gate.sh` to eliminate no-op orchestrator wakes.

---

## Control Page

An optional read-only web control page surfaces live factory state from periodic heartbeats and snapshots — with zero secrets stored or rendered:

- **Lanes & Box Health:** Live coding lanes (model, engine, start time, last progress, and status), queued work items, supervisor heartbeat, available RAM, wake circuit-breaker status, and active merge holds.
- **Pipeline View:** Every tracked issue grouped across the 10-stage deterministic pipeline (*Intake → Plan → Design → Build → Precheck → Review → CI → Merge → Release → Verify*) with explicit blocker callouts.
- **Skills, Signals & Metrics:** Shared skill library, de-duplicated wake signals, and weekly quality trends (CI first-pass rate, lanes per PR, and repeat failure rates).

![GrokBot Factory Control Page — Live Lanes and Box Health](assets/control-dashboard.png)
*Live lanes, queue depth, and box supervisor/watchdog health (shown with sample demo data).*

![GrokBot Factory Control Page — 10-Stage Pipeline View](assets/control-detail.png)
*Pipeline view tracking every issue across stages and highlighting active blockers.*

---

## Quickstart

### Prerequisites
- Linux / macOS with `bash` (4+), `git`, `jq`, `python3` (3.10+), and `flock`
- GitHub CLI (`gh`) authenticated for your target repositories
- [Claude Code CLI](https://docs.anthropic.com/en/docs/claude-code) and/or Codex CLI installed

### 1. Clone & Configure

```bash
git clone https://github.com/Thibautds/grokbot-factory.git
cd grokbot-factory
cp config/factory.env.example .env
# Edit .env with your TARGET_ORG, TARGET_REPOS, paths, and MAX_LANES
```

### 2. Run the Offline Test Suite

```bash
./tests/run-all.sh
```

All tests run 100% offline in isolated temporary directories with mocked `gh` binaries and temporary Git repositories.

### 3. Initialize Runtime Directories & Verify Dry-Run

```bash
source lib/config.sh
factory_ensure_dirs
./bin/set-mode.sh --init

# Safe read-only checks (defaults to observe mode)
./bin/auto-chain.sh --dry-run
./bin/auto-merge.sh --dry-run
```

### 4. Start the Supervisor & Watchdog

```bash
./bin/lane-supervisor-ensure.sh
```

To promote a gate from `observe` to `auto` once verified:

```bash
./bin/set-mode.sh ci-preflight auto "verified"
./bin/set-mode.sh auto-chain-review auto "verified"
```

---

## Security

Autonomous lanes run third-party tooling and push commits without a human at the keyboard, so the factory layers deterministic, zero-LLM guards around them. Every lane also works in its own isolated git worktree, so a misbehaving lane cannot touch other branches or the main checkout.

### Supply-Chain Protection (Aikido Safe Chain)

Autonomous coding lanes regularly install or run Node.js and Python tooling. You can protect every lane against malicious packages with [Aikido Safe Chain](https://github.com/AikidoSec/safe-chain) (free, open-source, tokenless):

- **Protected package managers:** `npm`, `npx`, `yarn`, `pnpm`, `pnpx`, `rush`, `rushx`, `bun`, `bunx`, `pip`, `pip3`, `uv`, `uvx`, `poetry`, `pipx`, and `pdm`.
- **What it blocks:** real-time malware detection via Aikido Intel plus a default 48-hour minimum package age check on npm and PyPI.

Install Safe Chain with `--ci` so it runs non-interactively (exiting `1` on malware with no interactive prompts) and creates executable shims in `~/.safe-chain/shims` (required for non-interactive lane shells, where interactive shell aliases do not load; see the [Aikido Safe Chain releases](https://github.com/AikidoSec/safe-chain/releases) page for newer versions):

```bash
curl -fsSL https://github.com/AikidoSec/safe-chain/releases/download/1.5.32/install-safe-chain.sh -o /tmp/install-safe-chain.sh \
  && echo "9da16bee83aa9210d96f6dd3f85e7580ff1315ac2445c74a0839b2b8fe56ba29  /tmp/install-safe-chain.sh" | sha256sum -c - \
  && sh /tmp/install-safe-chain.sh --ci \
  && rm /tmp/install-safe-chain.sh

# Verify shims work in non-interactive shells
export PATH="$HOME/.safe-chain/shims:$HOME/.safe-chain/bin:$PATH"
safe-chain --version
npm safe-chain-verify   # prints: OK: Safe-chain works!
```

**Automatic lane activation:** Whenever `lib/config.sh` is sourced (by the supervisor, lane prelude, and preflight scripts), `grokbot-factory` automatically prepends `$SAFE_CHAIN_SHIMS_DIR` and `$SAFE_CHAIN_BIN_DIR` to `PATH` if present (`SAFE_CHAIN_AUTO_PATH=1`). If `~/.safe-chain/factory-shims` exists (package-manager-only shims omitting `python`/`python3` so factory Python scripts are not wrapped), it is preferred automatically over `~/.safe-chain/shims`. If Safe Chain is not installed, the factory fails open by default; set `REQUIRE_SAFE_CHAIN=1` in `.env` to fail fast when missing, or `SAFE_CHAIN_DISABLE=1` as a clean escape hatch.


### Secret-Leak Scanning (betterleaks)

[betterleaks](https://github.com/betterleaks/betterleaks) (free, open-source) stops lanes from committing API keys, tokens, or credentials. `bin/claude-precheck.sh` runs `bin/secret-scan.sh` before every PR is opened or updated:

- **Branch-diff only:** scans just the new commits on the lane branch (`merge-base <base>..HEAD`); a branch with no new commits passes immediately.
- **Never prints secrets:** runs `betterleaks git --redact --confidence medium` and reports only `[confidence] rule_id  path:line  (commit sha)` lines. Any finding fails the precheck.
- **Fail-closed when missing:** if betterleaks is not installed the secrets scan cannot run, so the precheck fails. Opt out explicitly with `BETTERLEAKS_DISABLE=1` or `claude-precheck.sh --skip-secrets`.

Install the pinned Linux x64 release (see [betterleaks releases](https://github.com/betterleaks/betterleaks/releases) for other platforms and newer versions):

```bash
curl -fsSL https://github.com/betterleaks/betterleaks/releases/download/v2.0.3/betterleaks_2.0.3_linux_x64.tar.gz -o /tmp/betterleaks.tar.gz \
  && echo "08300905d9c526a19712779ba05084a734ed9fdcc633da72a8ec4a708a6ba2ac  /tmp/betterleaks.tar.gz" | sha256sum -c - \
  && mkdir -p "$HOME/.local/bin" && tar -xzf /tmp/betterleaks.tar.gz -C "$HOME/.local/bin" betterleaks \
  && rm /tmp/betterleaks.tar.gz
betterleaks --version          # 2.0.3
./bin/secret-scan.sh . origin/main   # manual scan of the current branch
```

### Dependency CVEs and Diff-Scoped SAST (osv-scanner, opengrep)

`bin/claude-precheck.sh` also runs `bin/security-scan.sh` (skip with `--skip-osv`, `--skip-sast`, or `--skip-security-scan` for both). Both tools are auto-detected on `PATH` (or `~/.local/bin`) and only look at files changed in `merge-base <base>..HEAD`. If a scanner is not installed, the scan cannot run and the precheck fails (fail-closed); opt out explicitly with `OSV_SCAN_DISABLE=1` / `OPENGREP_DISABLE=1` or the matching `--skip-*` flag:

- **[OSV-Scanner](https://github.com/google/osv-scanner)** (Apache-2.0, no API key): runs only when a lockfile changed (`package-lock.json`, `yarn.lock`, `pnpm-lock.yaml`, `bun.lock`, `Cargo.lock`, `go.mod`/`go.sum`, `poetry.lock`, `uv.lock`, `Pipfile.lock`, `requirements*.txt`, `Gemfile.lock`, `composer.lock`, ...) and fails the precheck on known vulnerabilities. `OSV_SCAN_DISABLE=1` (or `--skip-osv`) skips it.
- **[Opengrep](https://github.com/opengrep/opengrep)** (LGPL-2.1, open-source Semgrep fork with free cross-file taint tracking): scans only changed source files with `opengrep scan --config "$OPENGREP_CONFIG" --error` (default `auto`; point it at a local rules file or directory for offline, reproducible rules). `OPENGREP_DISABLE=1` (or `--skip-sast`) skips it.

Install from the official releases ([osv-scanner releases](https://github.com/google/osv-scanner/releases), [opengrep releases](https://github.com/opengrep/opengrep/releases)) into `~/.local/bin`, verify the published checksums, then run `./bin/security-scan.sh . origin/main`.

### Two-Layer Security Model

| Layer | What runs | Cost |
| --- | --- | --- |
| **1. Deterministic (zero-LLM)** | Aikido Safe Chain (malicious packages), betterleaks (secrets), osv-scanner (lockfile CVEs), opengrep (diff-scoped SAST); a missing scanner fails the precheck unless explicitly skipped | $0, runs locally in the lane; no GitHub Actions minutes |
| **2. LLM PR review** | The **Security PR Review** rubric in `templates/review-brief.md` (diff-only reporting, >80% exploitability bar, explicit Do-Not-Flag list, escalation cue). Review lanes are told to read that rubric and the installed security skills (`security-review`, and for escalated PRs `differential-review` and `fp-check`) from disk, and to report which files they read | Review-lane tokens only |

Recommended security review skills for the review lane:

- **Trail of Bits**: [trailofbits/skills](https://github.com/trailofbits/skills) with `differential-review`, `fp-check`, `insecure-defaults`. Licensed CC-BY-SA-4.0, so install it rather than copying it into your repo: `npx skills add trailofbits/skills`. Use it for PRs the rubric escalates (auth, permissions, tenant scoping, billing, SQL/migrations, webhooks).
- **Sentry**: [getsentry/skills](https://github.com/getsentry/skills) with `security-review` (Apache-2.0). Install with `npx skills add getsentry/skills`.
- **Anthropic**: [anthropics/claude-code-security-review](https://github.com/anthropics/claude-code-security-review) (MIT), the diff-focused review and false-positive filtering approach the built-in rubric follows.

---

## Set up with Grok Bot

This repository includes a ready-to-use setup skill at [`skills/setup-coding-factory/SKILL.md`](skills/setup-coding-factory/SKILL.md).

Point any Grok Bot at that skill to automatically check prerequisites, clone the repo, configure `.env`, run `./tests/run-all.sh`, initialize the queue and target clones, verify dry-run output, start the supervisor/watchdog, and optionally wire up webhooks or a periodic `loop-gate.sh` routine.

---

## Directory Layout

```text
.
├── assets/                     # Architecture overview, control page screenshots & social preview
├── bin/                        # Executable factory control-plane scripts
│   ├── lane-supervisor.sh      # Main queue -> isolated worktree lane supervisor
│   ├── lane-supervisor-ensure.sh # Idempotent supervisor health & restart helper
│   ├── supervisor-watchdog.sh  # Cron-free liveness watchdog loop
│   ├── run-claude-lane.sh      # Single coding-lane execution wrapper
│   ├── lane-events.sh          # Event pump: scans results, drives chaining & alerts
│   ├── auto-chain.sh           # Deterministic review -> fix -> CI state machine
│   ├── auto-merge.sh           # Exact-head PASS merge gate with hold & kill-switch
│   ├── ci-preflight.sh         # Pre-CI rebase-conflict, stale-head & PR-state gate
│   ├── claude-precheck.sh      # Local pre-PR diff, whitespace, test & policy checks
│   ├── harness-lint.sh         # Versioned issue harness contract linter
│   ├── reuse-check.sh          # Offline existing-code reuse checker
│   ├── loop-gate.sh            # SHA-256 fingerprint skip/run gate for scheduled loops
│   ├── claim-pr.sh             # Atomic PR ownership leases (chat > routine > script)
│   ├── merge-hold.sh           # Per-PR merge holds
│   ├── lease-push.sh           # Safe leased git push helper
│   ├── ci-rebase-push.sh       # Rebase & push helper for CI lanes
│   ├── set-mode.sh             # Switch gates between observe and auto
│   ├── briefs-archive.sh       # Archive completed lane artifacts safely
│   └── notify-webhook.sh       # Optional coalesced webhook notifier + circuit breaker
├── config/
│   └── factory.env.example     # Documented configuration template
├── lib/
│   ├── config.sh               # Central configuration loader & repo helpers
│   ├── lane-lib.sh             # Result contract parser & pure-rebase verifier
│   ├── claude-lane-prelude.sh  # Lane runtime guardrails & environment setup
│   ├── codex-lane-lib.sh       # Optional Codex CLI fallback engine helpers
│   ├── gh-rest.py              # Lightweight GitHub REST helper (avoids GraphQL caps)
│   ├── claude-precheck.py      # Pre-PR static validation engine
│   ├── harness-lint.py         # Harness linter engine
│   └── reuse-check.py          # Reuse scanner engine
├── skills/
│   └── setup-coding-factory/
│       └── SKILL.md            # Ready-to-use Grok Bot installation & setup skill
├── templates/                  # Generic build, fix, review & CI lane brief templates
└── tests/                      # 100% offline test suite (./tests/run-all.sh)
```

---

## Configuration Reference

All scripts source [`lib/config.sh`](lib/config.sh). Precedence is: **process environment > `.env` / `config/factory.env` > built-in defaults**.

| Variable | Default | Description |
|---|---|---|
| `FACTORY_HOME` | repo root | Base directory for runtime state and repo checkouts |
| `REPOS_DIR` | `$FACTORY_HOME/repos` | Directory holding local Git clones of managed repos |
| `BRIEFS_DIR` | `$FACTORY_HOME/briefs` | Runtime queue, briefs, reviews, CI results, and logs |
| `TARGET_ORG` | `your-org` | Default GitHub owner/org for short names in `TARGET_REPOS` |
| `TARGET_REPOS` | `app` | Space- or comma-separated list of managed repositories |
| `DEFAULT_BASE_BRANCH` | `main` | Default target branch for PRs and rebases |
| `REPO_BASE_BRANCHES` | *(empty)* | Per-repo base overrides (e.g. `core=release/2.0,web=main`) |
| `MAX_LANES` | `4` | Maximum concurrent coding lanes |
| `MIN_FREE_MEM_MB` | `3000` | Minimum available RAM (MB) required to launch a new lane |
| `LANE_TIMEOUT_MIN` | `45` | Wall-clock limit per lane in minutes |
| `LANE_ENGINE` | `claude` | Agent CLI engine: `claude`, `codex`, or `auto` |
| `FACTORY_DEFAULT_MODE` | `observe` | Default gate mode (`observe` or `auto`) |
| `FACTORY_WEBHOOK_URL` | *(empty)* | Optional webhook endpoint for coalesced wake alerts |
| `FACTORY_WEBHOOK_SECRET` | *(empty)* | Optional shared secret sent in `X-Factory-Secret` header |
| `SAFE_CHAIN_AUTO_PATH` | `1` | Auto-prepend `$SAFE_CHAIN_SHIMS_DIR` and `$SAFE_CHAIN_BIN_DIR` to `PATH` when present |
| `REQUIRE_SAFE_CHAIN` | `0` | Fail fast in preflight and lane launchers if Aikido Safe Chain is missing (`1` = strict) |
| `SAFE_CHAIN_DISABLE` | `0` | Escape hatch (`1`) to bypass Safe Chain `PATH` injection and `REQUIRE_SAFE_CHAIN` |
| `SAFE_CHAIN_SHIMS_DIR` | `factory-shims` or `shims` under `$SAFE_CHAIN_DIR` | Directory containing Aikido Safe Chain executable shims (`--ci` mode) |
| `BETTERLEAKS_BIN` | `command -v betterleaks`, then `$HOME/.local/bin/betterleaks` | Path to the betterleaks binary |
| `BETTERLEAKS_CONFIDENCE` | `medium` | Minimum finding confidence (`low`, `medium`, `high`) |
| `REQUIRE_BETTERLEAKS` | `0` | Kept for compatibility; a missing betterleaks now always fails the precheck unless `BETTERLEAKS_DISABLE=1` or `--skip-secrets` |
| `BETTERLEAKS_DISABLE` | `0` | Escape hatch (`1`) to skip the secret scan |

See [`config/factory.env.example`](config/factory.env.example) for the complete list.

---

## Contributing

Contributions are welcome! See [`CONTRIBUTING.md`](CONTRIBUTING.md) for guidelines on running the offline test suite and submitting changes.

## License

MIT License — Copyright (c) 2026 Lunta. See [`LICENSE`](LICENSE).
