---
name: setup-coding-factory
description: Install, configure, verify, and start the GrokBot Factory on a Linux box so autonomous coding lanes (Claude Code or Codex CLI) run safely in isolated git worktrees. Use when the user asks to set up, install, bootstrap, or configure the coding factory.
---

# Setup Coding Factory

Use this skill to bootstrap the GrokBot Factory on a Linux box cleanly and safely. Keep automation gates in `observe` mode until the first dry-run and lane complete cleanly.

## 1. Check Prerequisites

Verify required binaries and authentication before cloning or configuring:

```bash
for cmd in git gh jq python3 flock; do
  command -v "$cmd" >/dev/null && echo "OK: $cmd" || echo "MISSING: $cmd"
done
command -v claude >/dev/null && echo "OK: claude" || echo "NOTE: claude CLI not found"
command -v codex  >/dev/null && echo "OK: codex"  || echo "NOTE: codex CLI not found"
gh auth status
```

- `git`, `gh` (authenticated), `jq`, `python3` (3.10+), and `flock` are required.
- At least one coding agent CLI (`claude` or `codex`) must be installed and signed in.
- If any prerequisite is missing, install or authenticate it (or ask the user to sign in) before proceeding.

### 1b. (Recommended) Install Aikido Safe Chain for Supply-Chain Protection

Install [Aikido Safe Chain](https://github.com/AikidoSec/safe-chain) in `--ci` shim mode so non-interactive coding lanes automatically scan `npm`, `npx`, `yarn`, `pnpm`, `pnpx`, `bun`, `bunx`, `rush`, `rushx`, `pip`, `pip3`, `uv`, `uvx`, `poetry`, `pipx`, and `pdm` installs for malware and packages newer than 48 hours:

```bash
# Check if already installed
command -v safe-chain >/dev/null && safe-chain --version || {
  curl -fsSL https://github.com/AikidoSec/safe-chain/releases/download/1.5.32/install-safe-chain.sh -o /tmp/install-safe-chain.sh \
    && echo "9da16bee83aa9210d96f6dd3f85e7580ff1315ac2445c74a0839b2b8fe56ba29  /tmp/install-safe-chain.sh" | sha256sum -c - \
    && sh /tmp/install-safe-chain.sh --ci \
    && rm /tmp/install-safe-chain.sh
}

# Verify shims in a non-interactive PATH
export PATH="$HOME/.safe-chain/shims:$HOME/.safe-chain/bin:$PATH"
safe-chain --version
npm safe-chain-verify   # or: pip safe-chain-verify / uv safe-chain-verify -> "OK: Safe-chain works!"
```

- `--ci` mode runs non-interactively and exits `1` on malware with no interactive prompts.
- `grokbot-factory` automatically prepends Safe Chain shims (preferring `~/.safe-chain/factory-shims` — package-manager-only shims omitting `python`/`python3` so factory Python scripts aren't wrapped — and falling back to `~/.safe-chain/shims`) plus `~/.safe-chain/bin` to `PATH` in every lane when present (`SAFE_CHAIN_AUTO_PATH=1`).
- To make Safe Chain mandatory for all lanes and preflight checks, set `REQUIRE_SAFE_CHAIN=1` in `.env`; use `SAFE_CHAIN_DISABLE=1` as a temporary escape hatch when needed.
- Check the [Aikido Safe Chain releases](https://github.com/AikidoSec/safe-chain/releases) page if you want a newer pinned release.

### 1c. (Recommended) Install betterleaks for Secret-Leak Scanning

`bin/claude-precheck.sh` scans each lane branch (`merge-base..HEAD`) with [betterleaks](https://github.com/betterleaks/betterleaks) and blocks PRs that contain secrets (output is always redacted):

```bash
command -v betterleaks >/dev/null && betterleaks --version || {
  curl -fsSL https://github.com/betterleaks/betterleaks/releases/download/v2.0.3/betterleaks_2.0.3_linux_x64.tar.gz -o /tmp/betterleaks.tar.gz \
    && echo "08300905d9c526a19712779ba05084a734ed9fdcc633da72a8ec4a708a6ba2ac  /tmp/betterleaks.tar.gz" | sha256sum -c - \
    && mkdir -p "$HOME/.local/bin" && tar -xzf /tmp/betterleaks.tar.gz -C "$HOME/.local/bin" betterleaks \
    && rm /tmp/betterleaks.tar.gz
}
betterleaks --version
./bin/secret-scan.sh . origin/main   # expect: PASS
```

- Missing betterleaks fails the precheck (fail-closed); `BETTERLEAKS_DISABLE=1` or `claude-precheck.sh --skip-secrets` is the explicit opt-out.

### 1d. Dependency CVE scanning, SAST, and security review skills

`bin/security-scan.sh` (run by `bin/claude-precheck.sh`) uses [osv-scanner](https://github.com/google/osv-scanner) on changed lockfiles and [opengrep](https://github.com/opengrep/opengrep) on changed source files; both must be on `PATH` or in `~/.local/bin`:

```bash
# Download the binaries for your platform from the official releases, verify the checksums, then:
#   https://github.com/google/osv-scanner/releases  -> ~/.local/bin/osv-scanner
#   https://github.com/opengrep/opengrep/releases   -> ~/.local/bin/opengrep
chmod +x "$HOME/.local/bin/osv-scanner" "$HOME/.local/bin/opengrep"
osv-scanner --version && opengrep --version
./bin/security-scan.sh . origin/main   # expect: PASS or "skipped (no ... changes)"
```

- A missing scanner fails the precheck (fail-closed); `OSV_SCAN_DISABLE=1` / `OPENGREP_DISABLE=1` or `claude-precheck.sh --skip-osv` / `--skip-sast` / `--skip-security-scan` are the explicit opt-outs, `OPENGREP_CONFIG` sets local rules (default `auto`).
- Optional LLM security review skills for the review lane: `npx skills add trailofbits/skills` (`differential-review`, `fp-check`, `insecure-defaults`; CC-BY-SA-4.0) and `npx skills add getsentry/skills` (`security-review`; Apache-2.0).

## 2. Clone the Repository

Clone into a durable directory (avoid ephemeral cache/build folders):

```bash
git clone <REPO_URL> ~/grokbot-factory
cd ~/grokbot-factory
```

## 3. Configure `config/factory.env` (or `.env`)

Copy the template and fill in the user's target organization, repositories, paths, and capacity limits:

```bash
cp config/factory.env.example .env
```

Set at minimum:
- `FACTORY_HOME` — base working directory (e.g. `$HOME/grokbot-factory-runtime`)
- `REPOS_DIR` — directory containing local clones of target repos
- `BRIEFS_DIR` — directory for lane queue, briefs, results, reviews, and logs
- `TARGET_ORG` — default GitHub owner or organization
- `TARGET_REPOS` — space- or comma-separated list of managed repos
- `DEFAULT_BASE_BRANCH` / `REPO_BASE_BRANCHES` — base branch per repo
- `MAX_LANES` and `MIN_FREE_MEM_MB` — concurrency and RAM admission limits
- `LANE_ENGINE` — `claude`, `codex`, or `auto`
- `FACTORY_DEFAULT_MODE=observe` — keep `observe` during initial setup

Never commit `.env` or `config/factory.env`, and never echo secret values in logs or chat.

## 4. Run the Offline Test Suite

Confirm the installation works end-to-end before touching any target repository:

```bash
./tests/run-all.sh
```

All test suites must exit `0` with zero failures.

## 5. Initialize Runtime Directories & Target Clones

Create the briefs/queue directory tree and ensure each target repository is cloned under `$REPOS_DIR`:

```bash
source lib/config.sh
factory_ensure_dirs
./bin/set-mode.sh --init
```

Verify each repo in `TARGET_REPOS` exists at `$REPOS_DIR/<short>` with a clean working tree and up-to-date `origin` remote:

```bash
for r in $(factory_repo_list); do
  dir=$(factory_repo_dir "$r")
  slug=$(factory_repo_slug "$r")
  [[ -d "$dir/.git" ]] || git clone "https://github.com/$slug.git" "$dir"
done
```

## 6. Verify Dry-Run & Precheck

Run safe read-only checks before starting background loops:

```bash
./bin/auto-chain.sh --dry-run
./bin/auto-merge.sh --dry-run
./bin/lane-events.sh --scan
./bin/loop-gate.sh --mark
```

Confirm `auto-chain.sh --dry-run` and `auto-merge.sh --dry-run` report expected `WOULD` lines (in `observe` mode) with zero errors.

## 7. Queue a First Test Lane

1. Copy a brief template from `templates/build-brief.md` (or `templates/review-brief.md`) into `$BRIEFS_DIR/`, filling in the issue/PR details and an isolated worktree path.
2. Drop a corresponding `.lane` file into `$QUEUE_DIR/`.
3. Run a single supervisor tick or start the supervisor to confirm the lane executes, passes `bin/claude-precheck.sh`, and writes a valid `RESULT / HEAD / NEXT` file.

## 8. Start the Supervisor & Watchdog

Start the supervisor and cron-free watchdog idempotently:

```bash
./bin/lane-supervisor-ensure.sh
```

Verify health:
- Check `$QUEUE_DIR/.supervisor.pid` and `$QUEUE_DIR/.supervisor.heartbeat`.
- Inspect `$LOG_DIR/lane-supervisor.log`.

Once a full `build -> review -> ci` cycle succeeds in `observe` mode, promote individual gates to `auto` as desired:

```bash
./bin/set-mode.sh ci-preflight auto "verified on first cycle"
./bin/set-mode.sh auto-chain-review auto "verified on first cycle"
```

## 9. Optional: Wire Up Webhooks & Periodic Routines

- **Webhook alerts:** set `FACTORY_WEBHOOK_URL` (and optionally `FACTORY_WEBHOOK_SECRET`) in `.env`, then verify with `./bin/notify-webhook.sh --status`.
- **Periodic orchestrator loop:** run `./bin/loop-gate.sh` at the start of any scheduled routine; exit early when it prints `GATE SKIP`, and call `./bin/loop-gate.sh --mark` after a full run (or `--idle-ok` before `--mark` when no startable work is queued).
