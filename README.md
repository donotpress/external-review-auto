# /external-review-auto

**/era** — Automated external code review via agy, Claude CLI, or opencode.

Bundles a curated file set via repomix and dispatches it to a reviewer backend. No manual paste step — the backend reads the bundle from disk and the response is captured automatically.

## Why it's built this way

Most AI code review stops at "ask one model, paste the answer." era treats a review as a measurement that can be wrong:

- **A panel, not one opinion.** One bundle goes to several reviewers at once (Gemini via agy, Claude, opencode models, or REST APIs), each response captured automatically with per-run cost caps.
- **Non-reviews are detected, not trusted.** A prompt echoed back, a stalled stream, or narration instead of findings is classified and retried or reported, and a round where nobody produced a readable review exits non-zero.
- **Callers come along.** A code review also bundles the unchanged files that use what the change touched. Without them, reviewers found 8 and 6 of 20 planted cross-file bugs; with them, 20 of 20 each ([method and limits](docs/assessments/2026-12-26-affected-files-ab.md)).
- **Secret files stay home.** `.env`, `.npmrc`, `credentials.json`, private keys and similar are blocked by file name, whatever `.gitignore` says.
- **Citations are checked.** `file:line` references are verified against the bundle the reviewer actually read, so fabricated line numbers are flagged.
- **Tests that can fail.** When review finds a test that would still pass against a gutted implementation, the test is rewritten or removed; several releases record exactly that.
- **It reviews itself.** Its own releases have been put through the panel, which found real defects, including a critical one; the findings are written up in [docs/release-notes.md](docs/release-notes.md).

## Prerequisites

Works on **Windows, macOS, and Linux** (PowerShell 7 is cross-platform).

**At least one of:**

| Backend | What you need |
|---------|--------------|
| **agy** (Gemini) | [Antigravity CLI](https://antigravity.google/download#antigravity-cli) installed and signed in |
| **Claude CLI** | [Claude Code](https://code.claude.com/docs) installed and signed in |
| **opencode** | [opencode](https://github.com/anomalyco/opencode) installed with at least one provider configured |
| **REST** (Gemini / Anthropic / DeepSeek / MiniMax) | An API key from the provider's console |

`/era doctor` checks everything — PowerShell 7, repomix, ThreadJob, backends — and reports exactly what's missing with install commands. If something needs installing, your TUI can do it for you.

## Install

Tell your TUI:

```
Clone https://github.com/donotpress/external-review-auto and set it up as a skill, then run /era doctor
```

The TUI will clone it to the right location for your platform and run the preflight check. Then follow the `/era doctor` output to install prerequisites and pick a backend.

### Platform-specific clone paths

If you prefer to clone manually:

| Platform | Clone to |
|----------|----------|
| **Claude Code** | `~/.claude/skills/external-review-auto/` |
| **opencode** | `~/.config/opencode/skills/external-review-auto/` |
| **agy** | `~/.claude/skills/external-review-auto/` + symlink `~/.gemini/skills/era` |
| **Standalone** | `~/external-review-auto` |

### Claude Code

```bash
git clone https://github.com/donotpress/external-review-auto ~/.claude/skills/external-review-auto
```

Then add to `~/.claude/CLAUDE.md`:

```
- **era** (`~/.claude/skills/external-review-auto/SKILL.md`) - external code review. Trigger: `/era`
```

### opencode

```bash
git clone https://github.com/donotpress/external-review-auto ~/.config/opencode/skills/external-review-auto
```

See [`runtimes/opencode.md`](runtimes/opencode.md) for the `command.era` entry to add to `opencode.json`.

### Antigravity (agy)

```bash
git clone https://github.com/donotpress/external-review-auto ~/.claude/skills/external-review-auto
ln -s ~/.claude/skills/external-review-auto ~/.gemini/skills/era
```

### Standalone shell

```bash
git clone https://github.com/donotpress/external-review-auto ~/external-review-auto
```

See [`runtimes/shell.md`](runtimes/shell.md) for PATH/shim setup.

## Quick start

In a TUI (Claude Code, opencode, etc.), just type:

```
/era                          # review current work with default reviewer
/era Gemini 3.1 Pro           # use Gemini 3.1 Pro (High)
/era Opus 4.8                 # use Claude Opus
/era deepseek v4 pro          # use DeepSeek V4 Pro
/era deepseek                 # bare family name -> DeepSeek V4.1 Flash, the family default
/era deepseek pro             # ...name the tier to get V4 Pro instead
/era my-feature with sonnet   # review topic "my-feature" with Claude Sonnet
/era my-feature use sonnet    # same — 'use', 'with', and 'via' all split topic from reviewer
/era multi gemini,opus        # dispatch to multiple reviewers in parallel
/era review this              # auto-detect context and review (spec or git changes)
/era review this with opus    # same, with an explicit reviewer
/era what should I review     # scan repo for review targets (specs, commits, topics)
/era doctor                   # check prerequisites + backend status
/era set default to opus      # change your default reviewer (persists)
/era update models            # refresh model registry from connected providers
```

Everything — setup, configuration, reviews — works as natural language. No manual env vars, no shell config files.

### First time on a new machine?

In a TUI, just type:

```
/era doctor
```

(or `/era setup`, `/era check`, `/era init` — all do the same thing)

This runs a full preflight: checks PowerShell 7, ThreadJob, repomix, git, and every backend CLI/API key. Shows `[OK]` / `[MISS]` status with the exact install command for each missing piece. No guessing.

**You do NOT need to restart your TUI after installing prerequisites.** `/era doctor` checks live state each time — if you just installed repomix or signed into a CLI, run `/era doctor` again to confirm, then start reviewing.

**Minimum to get running:**

```bash
# 1. PowerShell 7+ (skip if already installed)
winget install Microsoft.PowerShell      # Windows
brew install powershell                   # macOS

# 2. repomix
npm install -g repomix

# 3. ThreadJob module (PS 7.4+ ships it as Microsoft.PowerShell.ThreadJob)
Install-Module -Name Microsoft.PowerShell.ThreadJob -Force -Scope CurrentUser

# 4. At least one backend — the easiest options:
#    - Install the agy CLI and sign in (reuses your Google login), OR
#    - Install the claude CLI and sign in, OR
#    - Set an API key: $env:GEMINI_API_KEY / $env:ANTHROPIC_API_KEY / $env:DEEPSEEK_API_KEY
```

On first run with no `-Reviewer`, `/era` auto-detects what you have installed and picks the first usable backend. You don't need to configure anything — just have one CLI signed in or one API key set.

### Standalone (no TUI)

```bash
pwsh runtimes/era.ps1                                                  # default
pwsh runtimes/era.ps1 -TopicSlug my-design -Reviewer gemini-pro-high   # explicit
pwsh runtimes/era.ps1 -TopicSlug my-topic -IncludeFiles src/main.py,tests/test_main.py -PromptOverrideFile prompt.md
```

**Session context (`-ConversationFile`):** agent callers should distill the
conversation (goal, findings, claims to scrutinize, open questions) into a
file and pass it — it is injected into the prompt (never bundled), so any
absolute path works:

```bash
pwsh runtimes/era.ps1 -TopicSlug my-design -ConversationFile /tmp/session-context.md -IncludeFiles src/main.py
```

**Out-of-repo files:** absolute `-IncludeFiles` paths outside the repo are
staged into the round's artifact dir and bundled, with home-rooted paths
mirrored under `HOME/` so the bundle never embeds your username. Relative
`../` traversal is still blocked.
```bash
pwsh runtimes/era.ps1 -TopicSlug skill-review -IncludeFiles ~/.claude/skills/era/SKILL.md
```

## Set your default reviewer

**A bare `/era` dispatches a two-model PANEL simultaneously** — Claude Opus 5.6
(`opus`, claude CLI) and Muse Ember 1.1 (`muse-ember`, opencode). Cross-vendor on
purpose: a single reviewer is a single point of failure, and in practice each
model catches defects the others miss.

To **pin a personal default**, just say so in your TUI — one preset or a panel:

```
/era set default to gemini pro high
/era default opus
/era set default opus,muse-ember
```

This writes `config/defaults.json` inside the skill (v1.12 — previously an
environment variable). A file is read identically from Claude Code, PowerShell,
WSL, opencode and agy, because it is located from the script's own path rather
than from the environment. Takes effect immediately, everywhere, with no restart.

> **Why not an env var?** It is per-process and inherited, so it drifts: a value
> set at Windows User scope is invisible to already-running shells, which keep
> handing their *startup* copy to every child. Measured on one box: a variable
> cleared from User scope, Machine scope and `HKCU\Environment` still arrived in
> every new shell for days, because the owning terminal window predated the
> change — silently collapsing a multi-reviewer panel to one. `config/defaults.json`
> therefore takes precedence over `ERA_DEFAULT_REVIEWER`, and a losing env
> override is reported on stderr instead of being applied silently.

Any valid preset works (`haiku`, `sonnet`, `gemini-pro-high`, `deepseek`, `gemini-api`, …). A per-run `-Reviewer` always overrides it.

To check your current setup:

```
/era doctor
```

### Manual override

If you prefer to set the env var directly:

```powershell
# Windows (persistent, per-user):
[Environment]::SetEnvironmentVariable('ERA_DEFAULT_REVIEWER', 'gemini-pro-high', 'User')
$env:ERA_DEFAULT_REVIEWER = 'gemini-pro-high'  # current session
```
```bash
# macOS / Linux — add to ~/.bashrc or ~/.zshrc:
export ERA_DEFAULT_REVIEWER='gemini-pro-high'
```

## Supported backends

### CLI-based (uses your existing CLI auth — no API key needed)

| Backend | Presets | How it works |
|---------|---------|-------------|
| **agy** | `gemini-pro-low`, `gemini-pro-high`, `gemini` | Bundle read on-disk; response captured from the agy session transcript, correlated by a per-dispatch **Run-ID GUID** (concurrent-safe). Model selected per-process via `--model`. |
| **Claude CLI** | `opus` (**default panel**), `sonnet`, `haiku` | Bundle piped via stdin → `claude --print`. Direct stdout capture — the most robust path. The bundle *is* the prompt, so it must fit the CLI's window (**measured ~600k tokens**, appreciably less than the model's 1M API window). |
| **opencode** | `muse-ember` (**default panel**), `deepseek`, `minimax` | Bundle **attached via `opencode run -f <file>` at or under 51,200 bytes; above that the model reads it from disk** (attaching truncates silently at exactly 50 KiB). Model + variant via `-m`/`--variant` — **stateless** (no `state.json` swap / mutex). |

All CLI adapters launch their binary in a **private hidden console** (`ProcessStartInfo.CreateNoWindow=$true`), scrub agent-context env vars (`CLAUDECODE`, `AI_AGENT`, etc.) from the child's env block to avoid recursion-guard fast-exits, **tree-kill** (`Kill($true)`) on stall/timeout so no child process is orphaned, and route through a try/catch wrapper in the dispatcher so a failing adapter can't silently zero out metadata.

### Robustness

Release-by-release findings (what each panel round caught, what was fixed, what is still unknown) are in [docs/release-notes.md](docs/release-notes.md).

- **The cost estimate is always reported (v1.17)** — the `$2`/`$10` per-reviewer and `$15` aggregate caps are enforced *through the cost prompt*, and `Invoke-CostPrompt` returns early whenever `Get-ForceMode` is true — which covers `-Force` (which SKILL.md tells the driving LLM to always pass) and any non-interactive host. So in agent usage the caps never fired. Measured across 43 recorded rounds nothing ever came close — worst round $1.76 against the $15 cap, worst single reviewer $1.71 against its $10 cap, zero breaches — so era now **reports and warns rather than blocks**: every round prints its per-reviewer estimate and total, a cap breach prints a `WARNING`, and both land in `cost_warnings` in the round metadata. Caps remain advisory under `-Force` by design.
- **Honest metadata** — every run records `content_ok`, `capture_strategy`, `retry_count`, and per-attempt cost. A non-review (an agentic tool-narration or "I can't read the bundle" refusal that still exits 0) is detected and recorded as a failure, never a silent success.
- **`content_ok` means "there is a review on disk" (v1.17)** — it used to be read off the adapter's own flag, which only agy and opencode ever set, so for REST backends it meant "the HTTP call worked". Worse, agy's clean-capture return sets it `$true` while passing the agy *process* exit code straight through, so a capture that read fine but whose process was killed at the deadline reported `content_ok=true, error=null` with its answer already demoted to `*.rejected.md`. It is now true only when that reviewer's response file is actually present under a readable name; a downgrade is named in `warnings`.
- **The non-review detector runs on every backend (v1.17)** — it used to be dot-sourced by only the two agentic adapters (`agy`, `opencode`), so `claude`, `anthropic`, `geminiapi` and `openaicompat` accepted any non-empty string as a review. A two-character answer from `opus` — a shipped default panel member — was recorded `content_ok=true`, promoted to canonical, and fed into round N+1. All six adapters now route their capture through the shared detector before returning success, and a hit is an honest `ExitCode=-1` / `ContentOk=$false` that writes no artifact. The detector runs on the model's own text, *before* any truncation banner is prepended, so the banner cannot push a short non-answer over the length floor.
- **A prompt echoed back is not a review (v1.17)** — measured 2026-08-09: gemini-pro-high hit its output cap and what landed on disk was the prompt, handed back. Nothing caught it — the narration detector's branches are all gated on the response having no markdown heading (an era prompt is full of them), and a response contract cannot help because the prompt necessarily contains the tokens it requires (measured: an echoed prompt passes with `missing=[]`). All six adapters now run `Test-EraPromptEcho`. Threshold picked by measurement, not taste: across 69 real prompt→response pairs in the local corpus the overlap metric reads **0.000** — including 85 KB round-2 prompts that embed prior reviews — while a quarter-echo reads 0.225. Full table in `docs/assessments/2026-08-10-prompt-echo-threshold.md`.
- **A void round exits 2 (v1.17)** — a round where every reviewer failed to produce a readable review no longer exits 0. Measured 2026-08-09: all three panel members went void in one run (opus over budget, deepseek-flash failed post-bundle, gemini-pro-high truncated and rejected) and era reported success. Exit **2** is distinct from the preflight **exit 1** on purpose — exit 1 spent nothing and re-running is free, exit 2 already cost real money, so **never silently re-dispatch on 2**. era prints a per-reviewer breakdown and keeps every artifact for diagnosis.
- **Self-healing (agy)** — a stall/timeout, an empty capture, or a narration capture triggers one in-adapter retry within the same budget.
- **agy auto-fallback (v1.10)** — if agy still fails after that retry, era re-dispatches to a non-agy reviewer (`$env:ERA_AGY_FALLBACK`, default auto / `off` to disable) so the round still produces a review instead of an empty result.
- **Cross-shell paths (v1.10)** — `-IncludeFiles /c/Users/…` (Git-Bash/MSYS) is normalized to `C:/Users/…` on Windows; running outside a git repo without git no longer raw-errors; known `-IncludeFiles`/empty-bundle mistakes print a clean `[era] ERROR:` line (exit 1) instead of a PowerShell stack.
- **claude WSL credential fallback (v1.15)** — Windows `claude.exe` and a `claude` running inside WSL read **separate** credential stores that expire independently. When the Windows one fails for a reason a different store would fix (auth / workspace-trust), the adapter retries once via `wsl.exe -e <linux claude>` and records the switch in `warnings`. Other failures (bad model id, network, rate limit, context overflow) are **not** retried. ⚠️ **A working interactive agent is no evidence that this backend works** — it authenticates against a different store. Measured 2026-08-04: `opus` went 115/119 lifetime → 0/4 in one day on an expired Windows token while the agent kept working.
- **The WSL retry fits inside the GLOBAL budget (v1.16)** — the v1.15 fallback runs a *second* full attempt, but the dispatcher waits only `TimeoutSec + 30` for the whole adapter, so two attempts each budgeted `TimeoutSec` could overrun it and the ThreadJob was killed mid-retry, recorded as a bare "Timed out after N seconds (global)" with no cause. The retry now receives the REMAINING budget (floored at 60 s). ⚠️ Observed only on a loaded box with three concurrent dispatches — **a single unloaded verification run cannot surface this class of defect**.
- **The claude adapter reports the CLI's real error (v1.15)** — it threw with `$stderr` while the CLI prints fatal reasons to **stdout**, so failures recorded a *blank* cause; four sessions read the empty string and concluded the model was unreliable. It now carries whichever stream actually spoke.
- **Concurrency-safe** — agy uses per-process `--model` + Run-ID capture; opencode is stateless; multiple dispatches against one topic reserve distinct round numbers atomically.
- **Adaptive default** — a bare `/era` (no `-Reviewer`) live-detects which backends you have (CLI on PATH / API key set) and picks the first usable one by preference instead of erroring; override with `$env:ERA_DEFAULT_REVIEWER`. `era.ps1 -Doctor` prints the full status.
- **Line-numbered bundles** — repomix emits true per-file line numbers and every prompt template instructs `file:line` citation from them, sharply reducing fabricated line citations (verify per the SKILL.md conductor protocol regardless).
- **pwsh 7+** is required (enforced via `#Requires`).

### Direct REST (uses an API key — pure HTTPS, no subprocess, no TTY)

| Backend | Presets | Auth env var |
|---------|---------|-------------|
| **geminiapi** | `gemini-api`, `gemini-api-pro` | `GEMINI_API_KEY` |
| **anthropic** | `opus-api`, `sonnet-api`, `haiku-api` | `ANTHROPIC_API_KEY` |
| **openaicompat** | `deepseek-api`, `deepseek-reasoner-api`, `minimax-api` (extensible to Groq / Together / OpenRouter via registry edit) | per-preset (`DEEPSEEK_API_KEY`, `MINIMAX_API_KEY`, …) |

REST adapters are simpler (~150 LOC each vs ~300 for CLI adapters), have no console/TTY exposure, and return real token counts + costs in the metadata. They coexist with CLI adapters — use whichever fits your auth setup.

### opencode over HTTP + NVIDIA NIM (v1.8)

The opencode-go models are plain HTTP APIs, so they can be reached **directly** through the `openaicompat` adapter — no opencode **TUI**, and none of the headless-driver watchdog / console-pollution / narration-capture failure class. Same opencode-go subscription, same cost.

| Preset | Model | Endpoint | Key |
|---|---|---|---|
| `deepseek-http` | deepseek-v4-pro | `opencode.ai/zen/go/v1` | `OPENCODE_API_KEY` |
| `glm-http` | glm-5.3 | `opencode.ai/zen/go/v1` | `OPENCODE_API_KEY` |
| `minimax-http` | minimax-m3 | `opencode.ai/zen/go/v1` | `OPENCODE_API_KEY` |
| `kimi-http` | kimi-k3 | `opencode.ai/zen/go/v1` | `OPENCODE_API_KEY` |
| `nvidia` | llama-3.1-70b-instruct (free NIM tier) | NVIDIA NIM | `NVIDIA_API_KEY` |

- **Keys auto-resolve from opencode's `auth.json`.** If `OPENCODE_API_KEY` / `MINIMAX_API_KEY` / `NVIDIA_API_KEY` isn't in your environment, era sources it from `~/.local/share/opencode/auth.json` (subscription `type:api` entries) at dispatch — no manual key setup if you already use opencode.
- **Opt-in flag:** set `ERA_USE_HTTP_OPENCODE=1` to transparently route the `deepseek` / `minimax` reviewer aliases over HTTP instead of the TUI. Default off — existing behavior unchanged.
- **Reasoning models** (deepseek) are handled: the adapter falls back to `reasoning_content` and honors a per-preset `max_tokens`, so reviews are never silently blank.
- Not reachable this way: **Gemini 3.1 Pro** (Antigravity-only → keep `agy`) and **Claude** (no HTTP route without an Anthropic key / Zen balance → keep the `claude` CLI).

### cmdc (Command Code CLI)

`cmdc` is a process-spawn, headless backend (`backends/cmdc.ps1`) running on the
Command Code subscription — **no API key**. It reaches vendor families era has no
other subscription route to. It is **WSL-only on this box**, so it crosses the WSL
boundary; see `references/wsl-argument-boundary.md`.

Rates are per Mtok (input / output), from two independent sources dated
2026-09-06: the model-routing table embedded in the cmdc 1.50.0 bundle, and
<https://commandcode.ai/docs/plans/goat>. That table was validated against seven
registry entries priced from other sources and matched all seven exactly.

| Preset | Model | $/Mtok in / out | `--effort` |
|---|---|---|---|
| `longcat` | meituan/longcat-2.0:free | **0 / 0** (free) | — |
| `laguna-free` | poolside/laguna-s-2.1-free | **0 / 0** (free) | — |
| `qwen-flash` | qwen/qwen3.7-flash | 0.03 / 0.13 | — |
| `glm-flash` | z-ai/glm-5.3-flash | 0.15 / 0.5 | low\|high\|max |
| `minimax-m3` | minimaxai/minimax-m3 | 0.3 / 1.2 | — |
| `glm` | zai-org/glm-5.3 | 1.4 / 4.4 | low\|high\|max |
| `grok` | xai/grok-4.6 | 2.0 / 6.0 | low\|medium\|high\|xhigh |
| `qwen-max` | qwen/qwen3.8-max | 2.0 / 6.0 | — |
| `kimi` | moonshotai/kimi-k3 | 3.0 / 15.0 | low\|high\|max |

- **Two free seats.** `longcat` and `laguna-free` are genuinely $0/$0, so either can
  join a panel without moving the cost estimate. `laguna-free` was verified live
  2026-09-06 (exit 0); `longcat` was verified earlier through era end to end.
- **Three of these prices are promotional and can revert** (source read 2026-09-06):
  `longcat` is "Free while it lasts", `laguna-free` is "Free while capacity lasts",
  and `minimax-m3` is 50% off — undiscounted it is $0.60/$2.40, so a lapse *doubles*
  that seat's real cost. The two free seats have no published post-promotion rate at
  all. Re-check the source before trusting a cost estimate on any of the three.
- **`kimi` is the expensive one** — $3/$15 is Opus-class output pricing, 100x
  `qwen-flash`'s output rate. Do not add it to a default panel by accident.
- **`cmdc_effort` is safe to set**, unlike opencode's `--variant`: cmdc *validates*
  `--effort` and refuses an unsupported level, which the adapter surfaces as a named
  preset bug rather than silently running at default effort. Levels above are read
  from cmdc's own effort map; a model absent from that map takes no `--effort` at all.
- **All nine seats verified live 2026-09-06**, each in era's own seat shape
  (`cmdc -m <model> [--effort X] -p --tools-all`, stdin closed, cwd a staging dir):
  every one read a file from disk, returned the planted canary, correctly named a
  planted bug, and exited 0. Every `cmdc_effort` value above was confirmed by cmdc
  on that run.

## Architecture

```
LLM reads SKILL.md → parses natural-language input → delegates to era.ps1
                                                          ↓
                                              workflow.ps1 core (lock, dispatch, ThreadJobs)
                                                          ↓
                                              backend adapter (CLI or REST)
```

Single entry point. All deterministic work (repomix, dispatch, cost calculation) is handled by PowerShell. The SKILL.md provides structured workflow guidance (9-step checklist, decision trees, convergence loop) so any driving model follows the same invocation flow without inferring steps.

## Natural-language input

LLMs invoking `/era` should parse free-form input (e.g. `/era use gemini 3.1 pro`, `/era deepseek v4 flash`) into typed flags before dispatching. The resolver rules are in [SKILL.md](SKILL.md) — filler-word stripping, pattern matching against the registry, highest-tier-wins defaults, topic-slug vs reviewer-spec disambiguation.

## Documentation

See **[SKILL.md](SKILL.md)** for full usage — includes a quick-reference card, invocation workflow (9-step checklist + dot-graph), mode selection and file curation decision trees, round 2+ convergence protocol, pitfalls table, flags, prompt templates, resolver rules, and the normative **conductor protocol** (claim triage + validation duty, per-claim dispositions, iteration stop rules including confabulation detection) with the **conversation-context hand-off** template for `-ConversationFile`.

## Troubleshooting

If invocation fails, see **[references/troubleshooting.md](references/troubleshooting.md)** for edge cases and known errors with fixes.

## Tests

Pester 5 unit tests live in `tests/`. Run before merging changes to `backends/`, `workflow.ps1`, or `runtimes/era.ps1`:

```powershell
Install-Module Pester -MinimumVersion 5.0 -Force -SkipPublisherCheck   # one-time
Invoke-Pester -Path tests/                                              # several minutes, no network
```

Coverage (1,532 tests across 96 files, counted by a full Pester run on 2026-12-26), including: `Get-AgyTranscriptResponse` (the highest-risk function), the agy retry loop + non-review detector, the cross-adapter process-tree-kill and shareable-sink invariants, the natural-language resolver (incl. the with/via clause acceptance table), empty-bundle/ANSI regexes, registry integrity, env-scrub blocks, and out-of-repo staging (incl. the username-absence privacy assertion). See `tests/README.md` for the full list and when to add tests.

## Releasing

**Tag when something changed for a user of the skill, not on a cadence.** As of
2026-09-04 this repo had **35 tags across 155 commits** — and the last six were
1, 1, 1, 3 and 2 commits apart, i.e. a release per commit. That is ceremony: every
tag carries an annotated body summarising what was found and what is still unknown,
which is genuinely valuable, and writing one for a two-line docs fix devalues the
ones that matter.

Tag when: behaviour a caller depends on changed (a default seat, an exit code, a
delivery ceiling, a refusal), or a finding is significant enough that someone
should be able to `git show` it standing alone.

Do not tag: docs-only corrections, comment fixes, test-only additions, or the
follow-up commit that fixes the last one. Let those accumulate and name them in the
next real release body.

The annotated-tag convention itself stays: body states what was found, what
changed, and what is still unknown, then `gh release create --verify-tag`.

## License

MIT — see [LICENSE](LICENSE).
