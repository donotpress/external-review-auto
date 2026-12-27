#!/usr/bin/env pwsh
#Requires -Version 7.0
# pwsh 7+ is required (and assumed throughout): ThreadJob orchestration and the
# adapters' Process.Kill($true) tree-kill are .NET Core 3.0+ / PS7 APIs. Enforcing
# it here fails fast with a clear message under Windows PowerShell 5.1 instead of
# silently swallowing a missing-method exception mid-dispatch.
<#
.SYNOPSIS
    Single entry point for /external-review-auto.

.DESCRIPTION
    Bundles repo files with repomix, dispatches to one or more reviewer backends
    (agy, Claude CLI, opencode, REST adapters), and writes structured output to
    .external-reviews/<TopicSlug>/round-N-*.

    Round-number reservation (parallel-safe):
        Each invocation calls Reserve-ReviewRound, which atomically creates
        round-(N+1)-claim.json via FileMode.CreateNew.  Two concurrent processes
        against the same topic get different round numbers (N and N+1).  The
        claim file is deleted on successful completion; an aborted run leaves it
        orphaned (known limitation -- delete manually if needed).

    Multi-reviewer single-process (-Reviewer gemini,deepseek):
        One round number is reserved for the whole batch; reviewers run in
        parallel ThreadJobs inside this process.

    Multi-reviewer multi-process (separate era.ps1 invocations):
        Each process reserves its own round number independently.  Spawn them
        in PS background jobs and Wait-Job for N independent notifications.
#>
[CmdletBinding()]
param(
    [string]$TopicSlug,
    [ValidateSet('spec', 'assessment')][string]$Mode = 'spec',
    # [string[]] (was [string]) so unquoted `-Reviewer gemini,deepseek` parses
    # cleanly via PowerShell's native array coercion. Quoted single-string form
    # `-Reviewer 'gemini,deepseek'` still works because of the comma-split below.
    #
    # Default = a THREE-reviewer panel across three independent backends
    # (2026-08-02): Gemini 3.6 Flash via agy, Claude Opus 5 via the claude CLI,
    # DeepSeek V4 Flash via opencode. Cross-vendor by design — round 11 had
    # Gemini 3.1 Pro (High) review the wrong subject entirely (it followed the
    # topic slug instead of the round context) while Flash found a real shipped
    # regression, so a single reviewer is a single point of failure regardless of
    # which one you pick.
    #
    # Supersedes the single 'gemini-pro-low' default from Fix 5. That note said
    # bare 'gemini' (then 3.5 Flash) was the LEAST reliable preset — 67% ok over
    # 57 runs — versus Pro (Low) at ~94%. Two things change the calculus: the
    # Flash slot is now 3.6, and with three reviewers one flaky member degrades
    # the panel instead of losing the round.
    #
    # COST: roughly $0.3/$1.2 (Flash) + $15/$75 (Opus) + $0.28/$0.42 (DeepSeek)
    # per M in/out. Opus dominates — a bare /era is now materially more expensive
    # than the old single-Flash default. Per-reviewer cap stays $2. Drop to one
    # with an explicit -Reviewer, e.g. `-Reviewer gemini`.
    #
    # Opus runs on the SUBSCRIPTION claude CLI, not opus-api: ANTHROPIC_API_KEY
    # is not set on this box, so the -api presets cannot run at all.
    #
    # This literal is only a parse-time placeholder — a param default cannot call
    # the shared helper. It is REPLACED below with Get-EraDefaultReviewer once
    # $skillRoot exists, so config/defaults.json stays the single source of truth
    # and this list can never silently disagree with resolve.ps1.
    [string[]]$Reviewer = @('gemini', 'opus', 'deepseek-flash'),
    [string]$AgyModel,
    [string]$Model,
    [string]$Provider,
    [ValidateSet('', 'update-models', 'doctor', 'list', 'exposure', 'set-default', 'review-this', 'suggest')][string]$Command = '',
    # -Doctor: preflight only. Prints a consolidated prereq/backend status report
    # (pwsh, ThreadJob, repomix, each backend CLI/API key) and exits without
    # dispatching a review. Never installs anything — it reports the fix commands.
    [switch]$Doctor,
    [switch]$Force,
    # -ForceBroadScope: consent to a repo-wide bundle that exceeds the scale
    # ceiling. Deliberately SEPARATE from -Force, which means "skip the COST
    # prompt" (SKILL.md) and which the skill's own normative dispatch line passes
    # on every call. Folding the two together would leave the scale gate inert
    # for the only caller this skill documents — an agent dispatching
    # non-interactively — which is how the 72,378-file run happened.
    # ERA_BROAD_FORCE=1 is the env equivalent for CI.
    [switch]$ForceBroadScope,
    # -ForceBundleSize: dispatch a bundle that a selected reviewer's delivery
    # channel demonstrably cannot carry. SEPARATE from -Force and from
    # -ForceBroadScope for the same reason both of those are separate from each
    # other: -Force is cost consent and the skill's normative dispatch line
    # passes it on every call, and -ForceBroadScope only ever arms on the
    # repo-wide path — all three of the rounds this gate exists to catch were
    # curated -IncludeFiles rounds, so neither existing switch was even loaded.
    # ERA_BUNDLE_FORCE=1 is the env equivalent for CI.
    [switch]$ForceBundleSize,
    # -PremiseCheck: append a premise-checking section to this round's prompt.
    # ROUND-level, not seat-level, and that is forced by the architecture rather
    # than chosen: repomix embeds the prompt INTO the bundle
    # (instructionFilePath), and the opencode seat is told its instructions live
    # inside that bundle -- so a per-seat lens would need a per-seat bundle, i.e.
    # one repomix run per reviewer. Alternating by ROUND costs nothing and
    # reproduces exactly the A/B that produced the evidence for this feature.
    [switch]$PremiseCheck,
    # -BlindSeat <preset>: give ONE reviewer the bundle with comments blanked.
    # This codebase's comments are unusually strong, which is exactly why a wrong
    # one is persuasive: the 4x-too-tight ceiling came with a confident account of
    # its own derivation, and every reviewer that read it inherited that premise.
    # A bare number invites "where did this come from?"; an explained one
    # suppresses the question. One seat reading the code without the narrative
    # attacks that directly, and because the other seats keep the normal bundle
    # the round stays an A/B rather than becoming a different round.
    [string]$BlindSeat,
    # -AllowDirtyTree: dispatch even though the working tree has uncommitted
    # changes. Deliberately SEPARATE from -Force for the same reason as
    # -ForceBroadScope: -Force means "skip the COST prompt" and the skill's own
    # normative dispatch line passes it on every call, so folding them together
    # would leave this gate inert for the only caller the skill documents.
    #
    # WHY THE GATE EXISTS. A review bundles the WORKING TREE, but the round is
    # reasoned about as "commits X..Y". When the tree is dirty those are
    # different things: the reviewer sees uncommitted edits, the author later
    # commits them, and the resulting commit was never reviewed by the round
    # that appears to cover it. That produced an unreviewed layer THREE TIMES in
    # one session, purely from ordering. ERA_ALLOW_DIRTY=1 is the env equivalent.
    # -PreflightOnly: build the bundle, run EVERY gate, then stop before
    # dispatching. Exit 0, nothing sent, nothing spent.
    #
    # THIS IS A SWITCH AND NOT ONLY AN ENV VAR, AND THAT IS THE WHOLE POINT.
    # It shipped 2026-09-04 as ERA_PREFLIGHT_ONLY alone and a WSL caller lost
    # $0.66 to it the same day: `ERA_PREFLIGHT_ONLY=1 pwsh ... era.ps1` sets a
    # LINUX env var, pwsh on a WSL PATH execs pwsh.EXE, and ERA_* is not in
    # WSLENV -- so the variable arrives EMPTY and era dispatches a real round.
    # references/troubleshooting.md has documented that boundary for weeks; the
    # guard was built on the one mechanism known not to cross it.
    #
    # The direction of the failure is what makes it serious: a dropped safety
    # flag does not refuse, it SPENDS. A switch crosses the boundary because it
    # is an argument. The env var is kept for callers already inside pwsh (the
    # test forks), and is documented as WSL-fragile.
    [switch]$PreflightOnly,
    [switch]$AllowDirtyTree,
    [string[]]$IncludeFiles,
    [string]$PromptOverrideFile,
    # 2026-06-10 hardening P2: typed channel for the calling agent's
    # conversation distillation (goal, findings, claims to refute — see
    # SKILL.md "Conversation context hand-off"). Read into the prompt, never
    # bundled, so absolute paths outside the repo are fine. Injected into
    # {{CONVERSATION_CONTEXT}} when the prompt has the placeholder; appended
    # as '## Session context' to generated/template prompts otherwise; with a
    # user-supplied -PromptOverrideFile it is honored ONLY via the
    # placeholder (else warned + ignored).
    [string]$ConversationFile,
    # NOTE: -Full was previously declared but never read by any code path.
    # Removed in 2026-05-27 cleanup. Use -Diff to opt into diff-bundling on
    # round 2+; absence of -Diff produces the full bundle (default behavior).
    # SUPERSEDED 2026-09-12 for the default: round >= 2 with a usable prior
    # goes differential automatically (see Test-EraFollowUpRound); -Diff is
    # now redundant but accepted, -FullBundle forces full.
    [switch]$Diff,
    # Differential follow-ups by default (2026-09-12): round >= 2 with a
    # usable prior round goes differential unless this forces full. This is
    # also the close-out mechanism: verdict rounds that must see everything
    # pass -FullBundle. See Test-EraFollowUpRound for the truth table.
    [switch]$FullBundle,
    # PR 4: -AutoDetect derives candidate -IncludeFiles from git status + HEAD~1.
    # Additive with -IncludeFiles: if both are passed, the resulting list is the
    # union. Intended for human callers; LLM callers should use -IncludeFiles
    # explicitly. Requires git on PATH and a git work tree.
    [switch]$AutoDetect,
    # PR 5: -SpecReview <spec_path> — one-flag spec review preset.
    # Auto-fills the spec-review prompt template, bundles the spec file, and
    # optionally auto-includes related files from the spec's frontmatter.
    # Mutually exclusive with -PromptOverrideFile.
    # Additive with -IncludeFiles (spec + related + user-extras).
    [string]$SpecReview,
    # -ChangeBase <ref>: the commit the change under review started from. A code
    # review also sends unchanged files that use a name the change touched (see
    # Get-EraAffectedFiles). Without this, "the change" is the uncommitted edits
    # to the bundled files, else the last commit.
    [string]$ChangeBase,
    # -NoAffectedFiles: send only the files that were asked for.
    [switch]$NoAffectedFiles,
    # -AllowSecretFiles <paths>: let these exact files through the secret-file
    # block. Paths and not a switch, so consent to one fixture is not consent to
    # the .env beside it. -Force does not do this.
    [string[]]$AllowSecretFiles
)
$ErrorActionPreference = 'Stop'

# 2026-06-10 hardening P5.1: accept comma-joined -IncludeFiles ("a.py,b.py").
# `pwsh -File era.ps1 -IncludeFiles @(...)` flattens the array into positional
# args (the 2nd element binds to -Mode and errors); the comma-string form is
# the portable alternative for non-PowerShell-native callers.
#
# 2026-08-09: key this off $PSBoundParameters, not truthiness. PowerShell unwraps
# a single-element array, so -IncludeFiles "" is FALSY and indistinguishable from
# omission — and omission is the documented repo-wide broad-audit mode. A caller
# whose shell handed us an empty string therefore got "bundle everything"
# (72,378 files, one crashed repomix, a 16.9 MB log). Record the raw value for
# the error message; the refusal itself lives below, after Stop-EraWithError is
# defined. Same idiom already used for -PromptOverrideFile and -Reviewer.
$script:UserSuppliedIncludeFiles = $PSBoundParameters.ContainsKey('IncludeFiles')
$script:RawIncludeFiles = if ($script:UserSuppliedIncludeFiles) { (@($IncludeFiles) -join ',') } else { '' }
if ($script:UserSuppliedIncludeFiles) {
    $IncludeFiles = @($IncludeFiles |
        ForEach-Object { "$_" -split ',' } |
        ForEach-Object { $_.Trim().Trim('"', "'") } |
        Where-Object { $_ })
}

# 2026-06-10 hardening P2: remember whether -PromptOverrideFile came from the
# USER (vs being set later by the -SpecReview generator or pending-prompt
# auto-detect) — user-supplied prompts only honor -ConversationFile via an
# explicit {{CONVERSATION_CONTEXT}} placeholder.
$script:UserSuppliedPromptOverride = $PSBoundParameters.ContainsKey('PromptOverrideFile')
# Broader than the flag above, and the one -Diff must consult: does $promptPath
# carry content the CALLER supplied, from any source? -PromptOverrideFile,
# -ConversationFile and -SpecReview all put content there; only the first sets
# the flag above. See Merge-EraDiffPrompt.
$script:PromptCarriesCallerContent = $PSBoundParameters.ContainsKey('PromptOverrideFile')

$skillRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $skillRoot 'workflow.ps1')
# Layer-2 model-hint resolver (extracted from this script in PR-D / D.0 so the
# contract test can call Resolve-ModelFromHint directly without forking pwsh).
. (Join-Path $PSScriptRoot 'resolve-model.ps1')
# Shared default-reviewer resolution — the SAME helper resolve.ps1 uses, so the
# two layers cannot drift apart (they previously carried separate defaults with
# different parsing). See runtimes/_era-defaults.ps1.
. (Join-Path $PSScriptRoot '_era-defaults.ps1')

# Normalize Git-Bash/MSYS drive paths (/c/Users/x -> C:/Users/x) in -IncludeFiles so
# callers shelling from bash on Windows don't trip the out-of-repo file check.
# (After workflow.ps1 is dot-sourced so ConvertTo-EraNativePath is available.)
if ($IncludeFiles) { $IncludeFiles = @($IncludeFiles | ForEach-Object { ConvertTo-EraNativePath $_ }) }

$AllowSecretFiles = @($AllowSecretFiles | ForEach-Object { "$_" -split ',' } |
    ForEach-Object { ($_.Trim().Trim('"', "'") -replace '\\', '/') -replace '^\./', '' } | Where-Object { $_ })

if ($Force) { $env:ERA_FORCE = '1' }

function Stop-EraWithError {
    # Clean single-line preflight error for known user mistakes (bad -IncludeFiles,
    # empty bundle) — no raw PowerShell exception/stack. era.ps1 always runs as a
    # script (never dot-sourced); tests invoke it out-of-process, so exit is safe.
    param([string]$Message)
    Write-Host "[era] ERROR: $Message"
    exit 1
}

# --- Doctor preflight: report prereq + backend status, then exit (no dispatch) ---
if ($Doctor) {
    $rawRegistry = Get-Content -Raw -LiteralPath (Join-Path $skillRoot 'backends/_registry.json') | ConvertFrom-Json
    Write-Host (Format-EraDoctorReport -Checks (Get-EraDoctorReport -Registry $rawRegistry))
    # 2026-06-10 P5.3: the /era alias SKILL.md directs callers here — verify
    # this skill root actually has the runtimes the alias promises.
    $aliasOk = (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'resolve.ps1')) -and
               (Test-Path -LiteralPath (Join-Path $skillRoot 'backends/_registry.json'))
    Write-Host ("[{0}] era-alias skill-root resolution (runtimes/resolve.ps1 + backends/_registry.json reachable from {1})" -f ($(if ($aliasOk) { ' OK ' } else { 'FAIL' })), $skillRoot)
    return
}

# --- Explicit -IncludeFiles that resolves to nothing is a caller bug ----------
# Placed after the -Doctor block so preflight still runs, and after
# Stop-EraWithError is defined. The normaliser above can MANUFACTURE this case
# from non-empty input: -IncludeFiles "," is truthy, but splitting on ',' and
# dropping blanks reduces it to @(). Note the asymmetry this repairs — zero
# files MATCHED is already fatal ("Bundle is empty" below); zero files SPECIFIED
# used to become everything.
if ($script:UserSuppliedIncludeFiles -and @($IncludeFiles).Count -eq 0) {
    Stop-EraWithError ("-IncludeFiles was supplied but resolved to zero paths (raw value: '{0}'). " -f $script:RawIncludeFiles +
        "Refusing to silently upgrade that to a repo-wide bundle. Omit -IncludeFiles entirely if you " +
        "want the documented broad audit. Common cause: in bash `&` binds looser than `&&`, so " +
        "`FILES=... && era ... &` leaves the assignment in a subshell and the next dispatch receives " +
        "an empty string — export the variable on its own line instead.")
}

# Guard the git call: under $ErrorActionPreference='Stop', `& git` throws a raw
# "term 'git' is not recognized" when git isn't on PATH (no .git in cwd). Only invoke
# git when it exists; otherwise fall back to cwd (line below). repomix still bundles
# explicit -IncludeFiles from a non-git directory.
# Initialized explicitly for the same reason $usedDefaultGlobs is (see below):
# only the success path assigns it, and the finally block reads it. Correct
# today because there is no Set-StrictMode in this repo, but both exit-2 paths
# now DEPEND on it being falsy, so leaving it unset is no longer merely untidy.
$runSucceeded = $false
$reviewRecent = $false
# Completion receipt inputs: exit code tracked explicitly (void 2 vs success
# 0 vs abort 1 -- see the exits below) and a round-start instant, so the
# finally block can write round-N-done.json on EVERY path including throws.
$eraExitCode = 1
$eraStartUtc = [datetime]::UtcNow

# .ProviderPath, NOT .Path. For a UNC working directory PowerShell's .Path is
# PROVIDER-QUALIFIED - measured 2026-09-04 in
# \\wsl.localhost\Ubuntu\home\<user>\my-repo, .Path is
# `Microsoft.PowerShell.Core\FileSystem::\\wsl.localhost\...` while
# .ProviderPath is the bare UNC path. Every .NET file API treats that prefix as
# a RELATIVE path and fails, and Reserve-ReviewRound's
# `[System.IO.File]::Open(..., CreateNew, ...)` throws a DirectoryNotFoundException
# - which derives from IOException, so its `catch [System.IO.IOException]`
# swallowed it as "another process claimed this round" and retried 50 times
# before throwing "Directory may be in an inconsistent state". It was not: no
# claim file could ever be written. This bites ONLY a repo with no drive-letter
# path, i.e. one that lives on the WSL disk, which is precisely the kind of repo
# this tool is run from. On a drive-letter cwd the two are identical (measured),
# so nothing else changes.
$repoRoot = if (Test-Path -LiteralPath ".git") { (Get-Location).ProviderPath }
            elseif (Get-Command git -ErrorAction SilentlyContinue) { $(& git rev-parse --show-toplevel 2>$null) }
            else { $null }
if (-not $repoRoot) { $repoRoot = (Get-Location).ProviderPath }

function Get-EraGitState {
    <#
    .SYNOPSIS
        HEAD sha, branch and uncommitted-file list for $RepoRoot, or $null when
        this is not a git work tree / git is unavailable.
    .DESCRIPTION
        Stamped into the round manifest so a review round is anchored to a
        COMMIT rather than to "whatever the tree happened to contain". Without
        it there is no way, after the fact, to tell which code a given round
        actually saw — and rounds are cited as evidence in commit messages.

        `--porcelain` omits ignored files, so era's own artifacts under
        .external-reviews (gitignored in every repo that uses it) do not count
        as dirt. Untracked-but-not-ignored files DO count: a new source file the
        reviewer reads and the author then commits is exactly the unreviewed
        layer this is meant to catch.

        The gitignore alone is NOT enough (2026-09-08): a freshly staged copy
        has no .gitignore, so a `-PreflightOnly` run's own .external-reviews/
        output armed the gate against the next dispatch -- era refusing on its
        own directory. Era-authored paths are therefore filtered explicitly
        here, with the same regex Compare-EraSeatContainment uses, so the gate
        AND the manifest agree on what counts.
    #>
    param([Parameter(Mandatory)][string]$RepoRoot)

    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { return $null }
    if (-not (Test-Path -LiteralPath (Join-Path $RepoRoot '.git'))) { return $null }

    $head = & git -C $RepoRoot rev-parse HEAD 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $head) { return $null }
    $branch = & git -C $RepoRoot rev-parse --abbrev-ref HEAD 2>$null
    $porcelain = @(& git -C $RepoRoot status --porcelain 2>$null | Where-Object { $_ } |
        Where-Object {
            # Porcelain is 'XY <path>' (two status chars, a space, then the
            # path, quoted when it contains a space or a non-ASCII byte;
            # renames are 'XY <old> -> <new>'). Era's own output directory is
            # never reviewed code, wherever it appears in the tree.
            $p = ($_ -replace '^..\s', '').Trim('"')
            if ($p -match ' -> ') { $p = ($p -split ' -> ')[-1].Trim('"') }
            ($p -replace '\\', '/') -notmatch '(^|/)\.external-reviews(/|$)'
        })

    return [pscustomobject]@{
        Head   = $head.Trim()
        Branch = if ($branch) { $branch.Trim() } else { '(unknown)' }
        Dirty  = $porcelain
    }
}

$eraGitState = Get-EraGitState -RepoRoot $repoRoot

function Get-SpecGlob {
    <#
    .SYNOPSIS
        Returns the glob for auto-detecting design spec files, configurable via
        ERA_SPEC_GLOB env var. Defaults to the superpowers convention.
    #>
    if ($env:ERA_SPEC_GLOB) {
        return [string]$env:ERA_SPEC_GLOB
    }
    return 'docs/superpowers/specs/*-design.md'
}

# --- Crash recovery: restore agy settings.json from prior aborted run ---
# DEPRECATED (self-deprecating, keep ONE release): agy model selection no longer
# swaps settings.json -- it passes --model per-process (concurrent-safe). No new
# .era-backup files are created. This block remains for one release purely to
# restore any pre-upgrade orphaned backup left by a crash BEFORE the upgrade
# (otherwise such a user would be stuck on the wrong interactive model forever).
# Safe to delete once all installs have run a post-upgrade era at least once.
# See references/troubleshooting.md ("agy settings.json .era-backup").
$agyBackupPath = Join-Path $HOME '.gemini/antigravity-cli/settings.json.era-backup'
if (Test-Path -LiteralPath $agyBackupPath) {
    $agySettingsPath = Join-Path $HOME '.gemini/antigravity-cli/settings.json'
    try {
        Copy-Item -LiteralPath $agyBackupPath -Destination $agySettingsPath -Force
        Remove-Item -LiteralPath $agyBackupPath -Force -ErrorAction SilentlyContinue
        Write-Host "[era] Restored agy settings from prior interrupted session."
    } catch {
        # Restore FAILED -- KEEP the backup so a later run can retry. Deleting it
        # here (the old behavior) permanently lost the user's pre-crash settings
        # whenever Copy-Item failed (e.g. file lock / permissions) — round-5 fix.
        Write-Host "[era] WARNING: could not restore agy settings from backup ($($_.Exception.Message)); leaving '$agyBackupPath' in place to retry next run."
    }
}

# --- Crash recovery: restore opencode model.json from prior aborted run ---
# Mirror of the agy pattern. The opencode backend writes a disk backup to
# model.json.era-backup BEFORE mutating model.json. If a prior dispatch crashed
# (Ctrl-C, OOM, Stop-Process) before the in-memory restore could run, this
# block recovers the user's interactive opencode state at the next era launch.
$opencodeBackupPath = Join-Path $HOME '.local/state/opencode/model.json.era-backup'
if (Test-Path -LiteralPath $opencodeBackupPath) {
    $opencodeStatePath = Join-Path $HOME '.local/state/opencode/model.json'
    try {
        Copy-Item -LiteralPath $opencodeBackupPath -Destination $opencodeStatePath -Force
        Remove-Item -LiteralPath $opencodeBackupPath -Force -ErrorAction SilentlyContinue
        Write-Host "[era] Restored opencode model.json from prior interrupted session."
    } catch {
        # Restore FAILED -- KEEP the backup so a later run can retry, rather than
        # deleting the user's pre-crash model.json state (round-5 fix; mirror of agy).
        Write-Host "[era] WARNING: could not restore opencode model.json from backup ($($_.Exception.Message)); leaving '$opencodeBackupPath' in place to retry next run."
    }
}

# --- update-models command ---
if ($Command -eq 'update-models') {
    . (Join-Path $skillRoot 'runtimes/update-models.ps1')
    Invoke-UpdateModels -SkillRoot $skillRoot
    return
}

# --- doctor command (same as -Doctor switch, reachable via Command flag) ---
if ($Command -eq 'doctor') {
    $rawRegistry = Get-Content -Raw -LiteralPath (Join-Path $skillRoot 'backends/_registry.json') | ConvertFrom-Json
    Write-Host (Format-EraDoctorReport -Checks (Get-EraDoctorReport -Registry $rawRegistry))
    return
}

# --- list command: show selectable reviewers + readiness (/era models) -------
if ($Command -eq 'list') {
    $rawRegistry = Get-Content -Raw -LiteralPath (Join-Path $skillRoot 'backends/_registry.json') | ConvertFrom-Json
    $listEnvs = @($rawRegistry.PSObject.Properties | Where-Object { $_.Name -notlike '_*' } |
        ForEach-Object { $_.Value.api_key_env })
    Resolve-EraAuthJsonKeys -ApiKeyEnvs $listEnvs
    # Report what a bare /era will ACTUALLY run. `$Reviewer`'s own default is the
    # panel, and it wins unless ERA_DEFAULT_REVIEWER overrides it — so reading
    # only the env var (or only Resolve-DefaultReviewer) printed a single preset
    # while the real default was three, which reads as "my change didn't take".
    # Read the SAME source a bare /era uses, so `list` can never advertise a
    # default that differs from what actually dispatches.
    $listDefault = (Get-EraDefaultReviewer -SkillRoot $skillRoot) -join ', '
    $listRows = Get-EraReviewerList -Registry $rawRegistry -Default $listDefault
    Write-Host (Format-EraReviewerList -Rows $listRows -Default $listDefault)
    return
}

# --- exposure command: what source left this machine, to whom, when --------
if ($Command -eq 'exposure') {
    # Read-only over .external-reviews/*/round-*-manifest.json: no dispatch,
    # no round allocation, no manifest writes. Safe beside a round in flight.
    # -TopicSlug narrows to one topic when given; without it, all topics.
    $exposureRows = Get-EraExposureReport -RepoRoot $repoRoot -TopicSlug $TopicSlug
    Write-Host (Format-EraExposureReport -Rows $exposureRows)
    return
}

# --- set-default command: persist ERA_DEFAULT_REVIEWER -----------------------
if ($Command -eq 'set-default') {
    # Accepts ONE preset or a PANEL. It used to hard-error on more than one, which
    # made a multi-reviewer default un-settable through the supported path.
    $presets = @($Reviewer | ForEach-Object { $_ -split ',' } |
        ForEach-Object { $_.Trim().ToLower() } | Where-Object { $_ })
    if (-not $presets) {
        throw "set-default requires at least one reviewer preset. Got: $Reviewer"
    }
    # Validate every preset against the registry before writing anything.
    $rawRegistry = Get-Content -Raw -LiteralPath (Join-Path $skillRoot 'backends/_registry.json') | ConvertFrom-Json
    $validPresets = @($rawRegistry.PSObject.Properties | Where-Object { $_.Name -notlike '_*' } | ForEach-Object { $_.Name })
    $unknown = @($presets | Where-Object { $_ -notin $validPresets })
    if ($unknown) {
        throw "Unknown reviewer preset(s): $($unknown -join ', '). Valid presets: $($validPresets -join ', ')"
    }

    # Persist to the CONFIG FILE, not an environment variable. An env var is
    # per-process and inherited: setting it at Windows User scope leaves every
    # already-running shell (and everything they spawn) on the OLD value, and
    # PowerShell / WSL / opencode / agy each read a different store. The file is
    # located from $PSScriptRoot, so all of them see the same default.
    $written = Set-EraDefaultReviewer -SkillRoot $skillRoot -Reviewer $presets

    # A stale env var would out-rank the file we just wrote, so clear it in this
    # process and drop the persisted copy that older versions used to set.
    $env:ERA_DEFAULT_REVIEWER = $null
    if ($IsWindows -or $env:OS -eq 'Windows_NT') {
        try { [Environment]::SetEnvironmentVariable('ERA_DEFAULT_REVIEWER', $null, 'User') } catch { }
    }

    $label = if ($presets.Count -gt 1) { "panel: $($presets -join ', ')" } else { "'$($presets[0])'" }
    Write-Host "[era] Default reviewer set to $label."
    Write-Host "[era] Written to $written — read identically from Claude Code, PowerShell, WSL, opencode and agy."
    if ($presets.Count -gt 1) {
        Write-Host "[era] A bare /era will dispatch all $($presets.Count) simultaneously."
    }
    Write-Host "[era] To change: '/era set default to <name>' (or edit that file)."
    return
}

# --- review-this command: auto-detect context and dispatch --------------------
if ($Command -eq 'review-this') {
    Write-Host "[era] Detecting review context..."
    $detectedTopic = $null
    $detectedFiles = @()
    $detectedSpec = $null

    # 1. Check for newest spec file
    $specFiles = Get-ChildItem (Join-Path $repoRoot (Get-SpecGlob)) -ErrorAction SilentlyContinue
    if ($specFiles) {
        $newestSpec = $specFiles | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        $detectedSpec = $newestSpec.FullName
        $detectedTopic = $newestSpec.BaseName -replace '^\d{4}-\d{2}-\d{2}-', '' -replace '-design$', ''
        Write-Host "[era] Found spec: $($newestSpec.Name) -> topic '$detectedTopic'"
    }

    # 2. Check git for recent changes
    $gitAvailable = (Get-Command git -ErrorAction SilentlyContinue) -ne $null
    $recentFiles = @()
    if ($gitAvailable) {
        $isGitWorkTree = $null -ne (& git rev-parse --is-inside-work-tree 2>$null)
        if ($isGitWorkTree) {
            $uncommitted = @(Get-EraPorcelainPaths -RepoRoot $repoRoot)
            $recentCommit = @(& git diff --name-only HEAD~1..HEAD 2>$null | Where-Object { $_ })
            $recentFiles = @($uncommitted + $recentCommit) | Sort-Object -Unique | Where-Object { $_ -and $_.Trim() -ne '' }
            if ($recentFiles.Count -gt 0) {
                Write-Host "[era] Found $($recentFiles.Count) changed file(s) from git."
            }
        }
    }

    # 3. Decide what to do
    if ($detectedSpec) {
        Write-Host "[era] Dispatching spec review for '$detectedTopic'..."
        # Set flags and continue to normal dispatch flow
        $SpecReview = $detectedSpec
    } elseif ($recentFiles.Count -gt 0) {
        Write-Host "[era] Dispatching review of $($recentFiles.Count) changed file(s)..."
        # Same rule as -AutoDetect: a file nobody named is left out, not refused.
        $IncludeFiles = @($recentFiles | Where-Object {
            if (-not (Test-EraSecretPath -Path $_) -or $AllowSecretFiles -contains $_) { return $true }
            Write-Host "[era] Leaving out '$_' (looks like a secret file)."
            $false
        })
        if ($IncludeFiles.Count -eq 0) { Stop-EraWithError 'The only recent changes are to files that look like secrets. Nothing to review.' }
        $reviewRecent = $true
        if (-not $TopicSlug) {
            # Timestamped slug (2026-06-10 P2.3): a fixed 'review-this' slug
            # collides across unrelated sessions in .external-reviews/. NEVER
            # derive the slug from a -ConversationFile filename (temp names
            # like session.md collide even worse).
            $TopicSlug = 'review-this-' + (Get-Date -Format 'yyyyMMdd-HHmm')
        }
        $Force = $true  # auto-dispatch, no cost prompt
    } elseif ($ConversationFile) {
        # 2026-06-10 P2.3: conversation-context-only review — no spec, no git
        # changes, but the caller supplied session context. Degraded mode (no
        # source bundle) is warned per SKILL.md; the caller should normally
        # also pass -IncludeFiles.
        Write-Host "[era] WARNING: review-this with -ConversationFile but no spec/changed files — dispatching context-only (degraded: no source bundle)."
        if (-not $TopicSlug) {
            $TopicSlug = 'review-this-' + (Get-Date -Format 'yyyyMMdd-HHmm')
        }
        $Force = $true
    } else {
        Write-Host "[era] No spec files or recent git changes found."
        Write-Host "[era] Pass -TopicSlug and -IncludeFiles explicitly, or run from a repo with recent activity."
        return
    }
}

# --- suggest command: scan repo and recommend review targets ------------------
if ($Command -eq 'suggest') {
    Write-Host "[era] Scanning for review targets..."
    $suggestions = [System.Collections.Generic.List[string]]::new()

    # 1. Spec files
    $specFiles = Get-ChildItem (Join-Path $repoRoot (Get-SpecGlob)) -ErrorAction SilentlyContinue
    if ($specFiles) {
        $suggestions.Add("=== Specs (review with: /era review spec <name>) ===")
        foreach ($s in ($specFiles | Sort-Object LastWriteTime -Descending | Select-Object -First 10)) {
            $slug = $s.BaseName -replace '^\d{4}-\d{2}-\d{2}-', '' -replace '-design$', ''
            $age = [math]::Round(((Get-Date) - $s.LastWriteTime).TotalDays, 1)
            $suggestions.Add("  $slug  ($age days old)")
        }
    }

    # 2. Recent git changes
    $gitAvailable = (Get-Command git -ErrorAction SilentlyContinue) -ne $null
    if ($gitAvailable) {
        $isGitWorkTree = $null -ne (& git rev-parse --is-inside-work-tree 2>$null)
        if ($isGitWorkTree) {
            $recentFiles = @(& git diff --name-only HEAD~3..HEAD 2>$null | Where-Object { $_ })
            if ($recentFiles.Count -gt 0) {
                $suggestions.Add("")
                $suggestions.Add("=== Recent commits (review with: /era review this) ===")
                $logEntries = & git log --oneline -5 2>$null
                foreach ($entry in $logEntries) { $suggestions.Add("  $entry") }
            }
        }
    }

    # 3. Existing review topics
    $reviewDir = Join-Path $repoRoot '.external-reviews'
    if (Test-Path -LiteralPath $reviewDir) {
        $topics = Get-ChildItem -LiteralPath $reviewDir -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -ne 'test' } |
            Sort-Object LastWriteTime -Descending |
            Select-Object -First 10
        if ($topics) {
            $suggestions.Add("")
            $suggestions.Add("=== Existing review topics ===")
            foreach ($t in $topics) {
                $rounds = @(Get-ChildItem -LiteralPath $t.FullName -Filter 'round-*-response.md' -ErrorAction SilentlyContinue).Count
                $age = [math]::Round(((Get-Date) - $t.LastWriteTime).TotalDays, 1)
                $suggestions.Add("  $($t.Name)  ($rounds rounds, last: $age days ago)")
            }
        }
    }

    if ($suggestions.Count -eq 0) {
        Write-Host "[era] No review targets found. Run from a repo with specs or recent git activity."
    } else {
        Write-Host ($suggestions -join "`n")
    }
    return
}

# --- PR 5: -SpecReview preset ---
if ($SpecReview) {
    # Mutual exclusion check
    if ($PromptOverrideFile) {
        throw "-SpecReview and -PromptOverrideFile are mutually exclusive. -SpecReview generates the prompt from a template; -PromptOverrideFile uses your prompt verbatim. Pick one."
    }
    if (-not (Test-Path -LiteralPath $SpecReview)) {
        throw "-SpecReview: spec file not found: $SpecReview"
    }
    $specReviewPath = (Resolve-Path -LiteralPath $SpecReview).Path

    # Auto-derive -TopicSlug from spec filename if not provided
    if (-not $TopicSlug) {
        $specBaseName = [System.IO.Path]::GetFileNameWithoutExtension($specReviewPath)
        $TopicSlug = $specBaseName -replace '^\d{4}-\d{2}-\d{2}-', '' -replace '-design$', ''
        Write-Host "[era] -SpecReview: derived TopicSlug '$TopicSlug' from spec filename."
    }

    # Parse frontmatter for related files (YAML `related_files:` list or `Related: ` lines)
    # Fix 8a: strip surrounding single/double quotes from EVERY parsed path. A
    # YAML-quoted entry like `- "backends/agy.ps1"` would otherwise keep its quotes
    # and fail Test-Path, crashing the dispatch. Three accepted forms below:
    #   block-list   :  related_files:\n  - a.ps1\n  - "b.ps1"
    #   inline-list  :  related_files: ["a.ps1","b.ps1"]
    #   inline Related: line anywhere in the doc:  Related: "a.ps1", 'b.ps1'
    $specContent = Get-Content -LiteralPath $specReviewPath -Raw
    $relatedFiles = @()
    # YAML frontmatter block (between --- markers)
    if ($specContent -match '^---\s*\n([\s\S]*?)\n---') {
        $yamlBlock = $matches[1]
        # Block-list form: a `related_files:` key followed by indented `- ` items.
        if ($yamlBlock -match '(?m)^related_files:\s*\n((?:\s+-\s+.+\n?)*)') {
            $listBlock = $matches[1]
            $relatedFiles += @($listBlock -split '\n' | Where-Object { $_ -match '^\s+-\s+(.+)' } | ForEach-Object { ($_ -replace '^\s+-\s+', '').Trim().Trim('"', "'") })
        }
        # Inline-list form: `related_files: ["a.ps1","b.ps1"]` (valid YAML flow seq).
        # Non-greedy [^\]]+ stops at the first closing bracket on the same line.
        if ($yamlBlock -match '(?m)^related_files:\s*\[([^\]]+)\]') {
            $inlineList = $matches[1]
            $relatedFiles += @($inlineList -split ',' | ForEach-Object { $_.Trim().Trim('"', "'") } | Where-Object { $_ })
        }
    }
    # Plain `Related: path1, path2` lines anywhere in the doc
    $specContent -split '\n' | Where-Object { $_ -match '^Related:\s+(.+)' } | ForEach-Object {
        $relatedFiles += @($matches[1] -split ',\s*' | ForEach-Object { $_.Trim().Trim('"', "'") } | Where-Object { $_ })
    }

    # Build IncludeFiles: spec + related + any user-supplied extras (additive)
    $specRelPath = $specReviewPath
    # Make relative to repoRoot if inside the repo
    if (Test-EraPathInsideRoot -Path $specReviewPath -Root $repoRoot) {
        $specRelPath = $specReviewPath.Substring($repoRoot.Length).TrimStart('\', '/') -replace '\\', '/'
    }
    $specIncludeFiles = @($specRelPath) + @($relatedFiles | Where-Object { $_ })
    $IncludeFiles = @($specIncludeFiles; $IncludeFiles) | Sort-Object -Unique | Where-Object { $_ }

    # Generate the spec-review prompt from the SKILL.md template
    $specTitle = $TopicSlug -replace '-', ' '
    $specPromptContent = @"
# External Review Prompt — $specTitle

You are reviewing a design spec. The spec is included in the bundle.

Every other file in the bundle is **existing code** the implementation will touch or that provides necessary context for the design decisions.

The spec and all source files are fully included in the bundle. Review ONLY what is in the bundle. Do NOT attempt to open, view, fetch, or read any file outside the bundle.

## What to review

Please assess the spec for the following, in priority order. **Be specific** — point to file paths, line numbers, exact functions.

### 1. Correctness — does the design actually solve the problem?
### 2. Race conditions / concurrency
### 3. Compatibility with existing code paths and conventions
### 4. Persistence / migration plumbing (only if applicable; skip if not)
### 5. Edge cases the spec missed
### 6. Testability — are the proposed tests sufficient?
### 7. Anything else wrong, missing, or under-specified.

Cite locations as file:line using the line numbers shown in the bundle; if unsure of a number, cite the function/symbol name instead of guessing.

**Mark any finding you cannot verify from the bundle alone.** You are reading code, not running it, so a claim about runtime behaviour, timing, OS/platform semantics, or a third-party library's behaviour is a HYPOTHESIS however confident it feels. Prefix each such finding with `[UNVERIFIED]` and name the one command or measurement that would settle it.

Findings about structure -- a branch that cannot be reached, a guard applied to one path and not its sibling, a test that asserts a conclusion instead of replaying the mechanism, a value that can never satisfy its own threshold -- are verifiable from the bundle. Do not tag those.

## Output format

``````
## Critical issues (must fix before implementation)
1. <file:line> — <issue> — <suggested fix>

## Important issues (should fix)
1. ...

## Minor / nits
1. ...

## Things the spec got right (briefly, so I know what's solid)
1. ...

## Open questions for the author
1. ...
``````

Be terse. Don't pad. If a section is empty, write "(none)".
"@

    # Write prompt to a temp path in the topic dir; era.ps1 will copy it to
    # the correct round-N-prompt.md via the -PromptOverrideFile path.
    $tmpTopicDir = Join-Path $repoRoot ".external-reviews/$TopicSlug"
    New-Item -ItemType Directory -Path $tmpTopicDir -Force -ErrorAction SilentlyContinue | Out-Null
    $tmpPromptPath = Join-Path $tmpTopicDir 'spec-review-generated-prompt.md'
    Set-Content -LiteralPath $tmpPromptPath -Value $specPromptContent -Encoding UTF8
    $PromptOverrideFile = $tmpPromptPath
    # NOT $script:UserSuppliedPromptOverride: that flag also controls the
    # -ConversationFile placeholder contract, which a generated spec prompt does
    # not participate in. This one only says "there is caller content here".
    $script:PromptCarriesCallerContent = $true
    Write-Host "[era] -SpecReview: generated spec-review prompt at $tmpPromptPath"
    if ($relatedFiles.Count -gt 0) {
        Write-Host "[era] -SpecReview: auto-included related files from frontmatter: $($relatedFiles -join ', ')"
    }
}

# --- Normal review workflow starts here ---
$reviewerList = @($Reviewer -split ',' | ForEach-Object { $_.Trim().ToLower() })

$registry = Get-Content -Raw -LiteralPath (Join-Path $skillRoot 'backends/_registry.json') | ConvertFrom-Json

# --- Adaptive default reviewer (only when -Reviewer was NOT explicitly passed) ---
# Don't blindly default to agy and error out if it isn't installed. Detect what's
# available live (CLI on PATH / API key set) and pick the first usable backend by
# preference. Override the order with $env:ERA_DEFAULT_REVIEWER. An explicit
# -Reviewer is always respected as-is (and still errors if its backend is missing).
if (-not $PSBoundParameters.ContainsKey('Reviewer')) {
    # Re-resolve from the shared helper (env override -> config/defaults.json ->
    # shipped panel). This is what makes the param-default literal above inert:
    # whatever the file says wins, from any shell.
    $reviewerList = @(Get-EraDefaultReviewer -SkillRoot $skillRoot)

    $defaultPref = @($reviewerList)
    # Backends to fall back through if the configured default's backend is absent.
    $defaultPref += @('gemini-pro-low', 'sonnet', 'deepseek', 'gemini-api')
    $autoReviewer = Resolve-DefaultReviewer -Registry $registry -Preference $defaultPref
    if (-not $autoReviewer) {
        throw @"
No review backend is available. /era needs at least ONE of:
  - the agy, claude, or opencode CLI on PATH (reuses your existing login), OR
  - an API key: GEMINI_API_KEY / ANTHROPIC_API_KEY / DEEPSEEK_API_KEY / MINIMAX_API_KEY.
Run 'pwsh runtimes/era.ps1 -Doctor' for a full status report with fix commands.
"@
    }
    # Only collapse to the auto-selected single reviewer when the default really
    # IS a single reviewer. The default is now a three-backend panel, and this
    # branch used to rewrite $reviewerList to @($autoReviewer) unconditionally —
    # which would silently run one reviewer while reporting a panel, the exact
    # failure mode the panel exists to avoid.
    #
    # Keeping the guard for the single-default case preserves the original
    # intent: don't hard-fail when the default's backend isn't installed.
    # A multi-reviewer default is left intact; any member whose backend is
    # missing fails loudly on its own dispatch, which is what we want to see.
    $defaultIsPanel = $reviewerList.Count -gt 1
    if ($autoReviewer -ne $reviewerList[0] -and -not $defaultIsPanel) {
        Write-Host "[era] No -Reviewer specified; auto-selected '$autoReviewer' based on what's installed. Pass -Reviewer or set `$env:ERA_DEFAULT_REVIEWER to choose; run -Doctor for status."
        $reviewerList = @($autoReviewer)
    }
    elseif ($defaultIsPanel) {
        Write-Host "[era] No -Reviewer specified; using the default panel: $($reviewerList -join ', '). Pass -Reviewer <name> for a single reviewer."
    }
}
$registryHash = @{}
$modelOverrides = @{}
$providerOverrides = @{}
$resolvedAgyHint = $null
$registry.PSObject.Properties | Where-Object { $_.Name -notlike '_*' } | ForEach-Object {
    # COPY EVERY FIELD, DO NOT ENUMERATE THEM. This was an allowlist of the keys
    # someone had needed so far, and the SAME BUG landed three times: the REST
    # fields (api_base/api_key_env) were missing until an adapter threw; the
    # delivery ceilings (max_bundle_bytes/max_bundle_tokens) were missing, which
    # made the documented "a re-measurement is data, not a code change" contract
    # dead on every real dispatch and was found by all four seats of the
    # 2026-08-31 panel; and `tmux_launch` was missing on 2026-09-06, so the tmux
    # backend threw "preset has no tmux_launch" against a registry entry that
    # plainly had one.
    #
    # Each fix added one more literal to the list, which is why it kept
    # recurring. A registry field is data: era's job is to carry it to the
    # adapter, not to know its name. Adding a field to _registry.json is now a
    # data change, as the registry's own notes have always claimed it was.
    #
    # $modelInfo = @{} + $Registry[$r] in the dispatcher is a SHALLOW copy, so
    # the values here are shared, not cloned -- fine because nothing mutates
    # them, and the same as before this change.
    $h = @{}
    foreach ($f in $_.Value.PSObject.Properties) { $h[$f.Name] = $f.Value }
    # pricing is normalised to a hashtable on purpose: Get-PerReviewerCap and the
    # cost estimator index it, and a PSCustomObject from ConvertFrom-Json would
    # work for property access but not for the hashtable operations around it.
    if ($_.Value.pricing) {
        $h['pricing'] = @{
            input_per_m  = $_.Value.pricing.input_per_m
            output_per_m = $_.Value.pricing.output_per_m
        }
    }
    $registryHash[$_.Name] = $h
}

# Opt-in: route the opencode reviewer aliases over direct HTTP instead of the TUI.
if ($env:ERA_USE_HTTP_OPENCODE) {
    $httpMap = @{ 'deepseek' = 'deepseek-http'; 'minimax' = 'minimax-http' }
    $reviewerList = @($reviewerList | ForEach-Object { if ($httpMap.ContainsKey($_)) { $httpMap[$_] } else { $_ } })
    Write-Host "[era] ERA_USE_HTTP_OPENCODE set -> using HTTP presets for opencode reviewers: $($reviewerList -join ', ')"
}
# Fill any opencode-subscription api_key_env (OPENCODE/MINIMAX/NVIDIA) from auth.json
# when not already in the process env, so the env-based REST adapter + checks work.
Resolve-EraAuthJsonKeys -ApiKeyEnvs (@($reviewerList | ForEach-Object { $registryHash[$_].api_key_env }))

Test-ReviewerListAgainstRegistry -ReviewerList $reviewerList -Registry $registryHash
# REST-only backends don't shell out to a CLI -- skip the PATH check for them.
$script:RestOnlyBackends = @('geminiapi', 'anthropic', 'openaicompat')
foreach ($r in $reviewerList) {
    $backend = $registryHash[$r].backend
    if ($backend -notin $script:RestOnlyBackends) {
        Test-BackendCliAvailable -CliName $backend
    }
}

# --- -Provider is accepted and INERT -------------------------------------
# Hoisted OUT of the -Model block. Round 8, found independently by opus
# (finding 3) and deepseek-flash (finding 3): the honesty warning was nested
# inside BOTH `if ($Model)` and `if ($resolvedModelId)` -- measured brace depth
# 2 -- so `-Provider nvidia` on its own, the natural invocation, printed
# nothing at all. The previous code at least printed a (false) confirmation
# there; the fix made it silent, which for an operator-facing flag also reads
# as success. The stated goal was "never confirm something that does nothing";
# its mirror, "always say when the flag is inert", is the half that was missing.
#
# Every adapter declares -OpencodeProvider and ignores it by name (agy.ps1,
# claude.ps1, opencode.ps1, geminiapi.ps1, anthropic.ps1, openaicompat.ps1);
# the provider comes from the resolved model id. EnvVarDocs.Tests.ps1 asserts
# that is still true, so this message cannot rot into a lie in either direction.
if ($Provider) {
    Write-Host "[era] WARNING: -Provider '$Provider' is currently INERT. Every adapter ignores it; the provider is derived from the resolved model id. Use a provider-specific -Model hint, or -Reviewer, to choose where a review runs."
}

# --- Model hint resolution ---
if ($Model) {
    # Layer-2 two-pass (exact-then-substring) resolution is now in the
    # dot-sourced Resolve-ModelFromHint (PR-D / D.0). Behavior is identical;
    # the function returns the resolved model_id + provider (or $null).
    $hintResolution = Resolve-ModelFromHint -Hint $Model -Registry $registry
    $resolvedModelId = if ($hintResolution) { $hintResolution.ModelId } else { $null }
    $resolvedProvider = if ($hintResolution) { $hintResolution.Provider } else { $null }

    if ($resolvedModelId) {
        # Track which reviewers actually accepted the override and which were
        # skipped. Previously this loop silently ate cross-backend mismatches
        # (e.g. -Reviewer deepseek -Model "gemini 3.5 flash" resolves to provider
        # 'agy' which deepseek's opencode backend can't accept, and the override
        # was silently dropped while the success line still printed).
        $appliedTo  = @()
        $skippedFor = @()
        foreach ($r in $reviewerList) {
            $backend = $registryHash[$r].backend
            if ($backend -eq $resolvedProvider -or ($resolvedProvider -eq 'agy' -and $backend -eq 'agy') -or ($backend -eq 'opencode' -and $resolvedProvider -ne 'claude' -and $resolvedProvider -ne 'agy')) {
                $modelOverrides[$r] = $resolvedModelId
                $appliedTo += $r
                if ($resolvedProvider -eq 'agy') {
                    $resolvedAgyHint = $resolvedModelId
                } elseif ($resolvedProvider -eq 'nvidia' -or $resolvedProvider -eq 'minimax' -or $resolvedProvider -eq 'opencode-go') {
                    $providerOverrides[$r] = $resolvedProvider
                }
            } else {
                $skippedFor += "$r(backend=$backend)"
            }
        }
        if ($appliedTo.Count -gt 0 -and $skippedFor.Count -eq 0) {
            Write-Host "[era] Model hint '$Model' -> resolved to '$resolvedModelId' (provider: $resolvedProvider); applied to: $($appliedTo -join ', ')"
        } elseif ($appliedTo.Count -gt 0 -and $skippedFor.Count -gt 0) {
            Write-Host "[era] Model hint '$Model' -> resolved to '$resolvedModelId' (provider: $resolvedProvider); applied to: $($appliedTo -join ', '); SKIPPED for $($skippedFor -join ', ') (backend mismatch -- those reviewers run with their registry defaults)."
        } else {
            Write-Host "[era] WARNING: Model hint '$Model' resolved to '$resolvedModelId' (provider: $resolvedProvider) but NO reviewer in [$($reviewerList -join ', ')] uses a compatible backend. Override IGNORED -- all reviewers will run with their registry defaults. Skipped for: $($skippedFor -join ', '). To force the resolved model, either change `-Reviewer` to one whose backend matches '$resolvedProvider', or use a more provider-specific hint (e.g. include the provider slug)."
        }
        if ($Provider) {
            $providerOverrides[$reviewerList[0]] = $Provider
            # The WARNING for this now lives outside the -Model block (see the
            # hoist above); only the override assignment stays here, because
            # $reviewerList is not resolved earlier. Round 8, opus/deepseek
            # finding 3: the warning was unreachable without -Model.
            #
            # Kept for the record. Every adapter declares
            # -OpencodeProvider and every one of them ignores it by name
            # ("Accepted-and-ignored", "ignored -- provider is in ModelInfo"):
            # agy.ps1:520, claude.ps1:97, opencode.ps1:169, geminiapi.ps1:33,
            # anthropic.ps1:33, openaicompat.ps1:35. The provider is derived
            # from the model_id / ModelInfo since the stateless refactor, so
            # this override reaches the dispatcher, is passed to the adapter,
            # and is dropped there.
            #
            # It used to print "[era] Provider override: X" here, which told the
            # user it had taken effect (interim round, deepseek-flash F1). The
            # replacement warning is NOT printed here any more -- it would fire
            # twice for `-Model x -Provider y`, and it has to fire for
            # `-Provider y` alone, which this branch never sees.
            #
            # Kept accepted rather than deleted: removing a shipped flag and the
            # $providerOverrides plumbing changes the dispatcher signature, which
            # is a larger change than this defect warrants.
        }
    } else {
        Write-Host "[era] WARNING: Model hint '$Model' did not resolve to a known model."
    }
}

if (-not $TopicSlug) {
    $specFiles = Get-ChildItem (Join-Path $repoRoot (Get-SpecGlob)) -ErrorAction SilentlyContinue
    if ($specFiles) {
        $spec = $specFiles | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        $TopicSlug = $spec.BaseName -replace '^\d{4}-\d{2}-\d{2}-', '' -replace '-design$', ''
    } else {
        if (Get-ForceMode) {
            throw "No TopicSlug provided and no spec file auto-detected. In non-interactive mode, pass -TopicSlug explicitly."
        }
        $TopicSlug = Read-Host "No spec found. Enter a topic slug for this review"
        if (-not $TopicSlug) { throw "No topic slug provided." }
    }
}
# Sanitize slug: strip path separators, parent-refs, and special chars
$TopicSlug = $TopicSlug -replace '[/\\]', '-' -replace '\.\.', '' -replace '[^a-zA-Z0-9_-]', ''
if (-not $TopicSlug) { throw "Topic slug is empty after sanitization. Use a valid slug (letters, numbers, hyphens, underscores)." }
# --- Dirty-working-tree gate (2026-08-10) ---------------------------------
# A review bundles the WORKING TREE but is reasoned about, cited and
# committed as "round N covers commits X..Y". On a dirty tree those are
# different things, and the gap is invisible afterwards: the reviewer reads
# uncommitted edits, the author commits them, and the commit that lands was
# never covered by the round whose findings its message quotes. That created
# an unreviewed layer three times in a single session, purely from ordering.
#
# Refusal, not a warning: a warning printed into a non-interactive agent's
# stdout is not a decision point. -Force does NOT bypass this (see
# -AllowDirtyTree). Skipped entirely outside a git work tree.
if ($eraGitState -and $eraGitState.Dirty.Count -gt 0) {
    $dirtyAllowed = $AllowDirtyTree.IsPresent -or ($env:ERA_ALLOW_DIRTY -eq '1')
    $preview = ($eraGitState.Dirty | Select-Object -First 15) -join "`n           "
    if (-not $dirtyAllowed) {
        Write-Host ""
        Write-Host "[era] REFUSING TO DISPATCH — the working tree has uncommitted changes." -ForegroundColor Red
        Write-Host "[era]   branch : $($eraGitState.Branch)"
        Write-Host "[era]   HEAD   : $($eraGitState.Head)"
        Write-Host "[era]   dirty  : $($eraGitState.Dirty.Count) path(s)"
        Write-Host "           $preview"
        Write-Host ""
        Write-Host "[era] The bundle would contain code that is not in any commit, so the round"
        Write-Host "[era] cannot be anchored to the range it will be cited as covering."
        Write-Host "[era] Commit (or stash) first, or pass -AllowDirtyTree / ERA_ALLOW_DIRTY=1"
        Write-Host "[era] if you deliberately want the uncommitted state reviewed."
        exit 1
    }
    $dirtyMsg = "[era] WARNING: dispatching over a DIRTY tree ($($eraGitState.Dirty.Count) path(s)); " +
                "the manifest records them, but this round covers no single commit."
    Write-Host $dirtyMsg -ForegroundColor Yellow
}

$reviewDir = Join-Path $repoRoot ".external-reviews/$TopicSlug"
New-Item -ItemType Directory -Path $reviewDir -Force -ErrorAction SilentlyContinue | Out-Null

# Auto-detect pending-prompt.md in the topic dir if the user didn't pass
# -PromptOverrideFile explicitly. The file naming convention strongly suggests
# auto-pickup; previously it was silently ignored unless the path was passed
# via -PromptOverrideFile. If both are provided, the explicit arg wins.
if (-not $PromptOverrideFile) {
    $pendingPromptPath = Join-Path $reviewDir 'pending-prompt.md'
    if (Test-Path -LiteralPath $pendingPromptPath) {
        $PromptOverrideFile = $pendingPromptPath
        # Pre-written prompt = user-authored for -ConversationFile purposes
        # (honored only via {{CONVERSATION_CONTEXT}} placeholder).
        $script:UserSuppliedPromptOverride = $true
        $script:PromptCarriesCallerContent = $true
        Write-Host "[era] Auto-detected pending-prompt.md in topic dir; using it as prompt override."
    }
}

$round = Reserve-ReviewRound -ReviewDir $reviewDir -Reviewer ($reviewerList -join ',')
$claimPath = Join-Path $reviewDir "round-$round-claim.json"
try {

    $promptPath = Join-Path $reviewDir "round-$round-prompt.md"
    $bundlePath = Join-Path $reviewDir "round-$round-bundle.xml"
    $configPath = Join-Path $reviewDir "round-$round-config.json"

    # A round refused before dispatch gives its number to the next run. Its prompt
    # must not go along: it holds that run's diff, session context and previous
    # reviews, and every step below would add to it. A caller that hands the file
    # back on purpose (-PromptOverrideFile), or edited it after the refusal, keeps
    # it. The old prompt is renamed, never deleted: someone may have written it.
    $donePath = Join-Path $reviewDir "round-$round-done.json"
    if ((Test-Path -LiteralPath $donePath) -and (Test-Path -LiteralPath $promptPath)) {
        $handedBack = $PromptOverrideFile -and (Test-Path -LiteralPath $PromptOverrideFile) -and
            ((Resolve-Path -LiteralPath $PromptOverrideFile).ProviderPath -eq (Resolve-Path -LiteralPath $promptPath).ProviderPath)
        $edited = (Get-Item -LiteralPath $promptPath).LastWriteTimeUtc -gt (Get-Item -LiteralPath $donePath).LastWriteTimeUtc
        if (-not $handedBack -and -not $edited) {
            $refusedPath = Join-Path $reviewDir "round-$round-prompt.refused.md"
            try { Move-Item -LiteralPath $promptPath -Destination $refusedPath -Force -ErrorAction Stop }
            catch { Stop-EraWithError "The prompt of the refused round $round could not be moved aside ($($_.Exception.Message)). Close whatever has '$promptPath' open and re-run. Nothing was dispatched and nothing was spent." }
            Write-Host "[era] Round $round ended before dispatch last time; its prompt was moved to round-$round-prompt.refused.md and a new one is written."
        }
    }

    $specFile = $null
    $specFile = Get-ChildItem (Join-Path $repoRoot (Get-SpecGlob)) -ErrorAction SilentlyContinue |
        Where-Object { $_.BaseName -match $TopicSlug } | Select-Object -First 1

    $promptTitle = if ($specFile) { $specFile.BaseName -replace '^\d{4}-\d{2}-\d{2}-', '' -replace '-design$', '' } else { $TopicSlug }

    $promptTemplate = if ($Mode -eq 'assessment') {
        @"
# External Review - {{TOPIC_TITLE}}

You are reviewing {{TOPIC_TITLE}}.

## Context

The bundle contains the subject under review along with surrounding context files.

All source files are fully included in the bundle. Review ONLY what is in the bundle. Do NOT attempt to open, view, fetch, or read any file outside the bundle.

## What to review

1. **Correctness** -- are the claims / implementation accurate?
2. **Completeness** -- what's missing?
3. **Edge cases** -- what could break?
4. **Actionability** -- are the suggestions well-targeted?

Cite locations as file:line using the line numbers shown in the bundle; if unsure of a number, cite the function/symbol name instead of guessing.

**Mark any finding you cannot verify from the bundle alone.** You are reading code, not running it, so a claim about runtime behaviour, timing, OS/platform semantics, or a third-party library's behaviour is a HYPOTHESIS however confident it feels. Prefix each such finding with `[UNVERIFIED]` and name the one command or measurement that would settle it.

Findings about structure -- a branch that cannot be reached, a guard applied to one path and not its sibling, a test that asserts a conclusion instead of replaying the mechanism, a value that can never satisfy its own threshold -- are verifiable from the bundle. Do not tag those.

## Output format

```
## Critical issues
1. ...

## What is correct
1. ...

## What's missing or under-weighted
1. ...

## Suggestions
1. ...

## Final verdict
<one sentence>
```

Be terse. If a section is empty, write "(none)".
"@
    } else {
        @"
# External Review Prompt - {{TOPIC_TITLE}}

You are reviewing the attached codebase bundle. Provide structured feedback.

All source files are fully included in the bundle. Review ONLY what is in the bundle. Do NOT attempt to open, view, fetch, or read any file outside the bundle.

Cite locations as file:line using the line numbers shown in the bundle; if unsure of a number, cite the function/symbol name instead of guessing.

**Mark any finding you cannot verify from the bundle alone.** You are reading code, not running it, so a claim about runtime behaviour, timing, OS/platform semantics, or a third-party library's behaviour is a HYPOTHESIS however confident it feels. Prefix each such finding with `[UNVERIFIED]` and name the one command or measurement that would settle it.

Findings about structure -- a branch that cannot be reached, a guard applied to one path and not its sibling, a test that asserts a conclusion instead of replaying the mechanism, a value that can never satisfy its own threshold -- are verifiable from the bundle. Do not tag those.

## Output format

```
## Critical issues
1. ...

## Important issues
1. ...

## Minor / nits
1. ...

## What looks good
1. ...

## Open questions
1. ...
```

Be terse. If a section is empty, write "(none)".
"@
    }

    if ($PromptOverrideFile) {
        if (-not (Test-Path -LiteralPath $PromptOverrideFile)) { throw "Prompt override file not found: $PromptOverrideFile" }
        $srcResolved = (Resolve-Path -LiteralPath $PromptOverrideFile).Path
        $dstResolved = if (Test-Path -LiteralPath $promptPath) { (Resolve-Path -LiteralPath $promptPath).Path } else { $null }
        if ($null -ne $dstResolved -and $srcResolved -eq $dstResolved) {
            Write-Host "[era] Prompt already at target path, skipping copy"
        } else {
            Copy-Item -LiteralPath $PromptOverrideFile -Destination $promptPath -Force
            Write-Host "[era] Using pre-written prompt from $PromptOverrideFile"
        }
    } elseif (-not (Test-Path -LiteralPath $promptPath)) {
        # [regex]::Replace + MatchEvaluator, NOT -replace: PowerShell's -replace
        # treats the replacement as a regex substitution string, so '$&', "$'"
        # and '$`' in the title are EXPANDED rather than inserted literally.
        # $promptTitle comes from a spec FILENAME here ($TopicSlug is sanitised
        # to [a-zA-Z0-9_-] at line 721, so it cannot carry them), and '$' is
        # legal in a filename. Measured on the raw form:
        #   title 'a$&b'  -> 'a{{TOPIC_TITLE}}b'   (token reinserted)
        #   title "a$'b"  -> splices the whole SUFFIX of the prompt in
        #   title 'a$`b'  -> splices the whole PREFIX of the prompt in
        # The last two duplicate real instruction text into the title position.
        # workflow.ps1's {{PREVIOUS_ROUND}} substitution already documents this
        # as "the only safe approach"; this call site had not followed it.
        $rendered = [regex]::Replace($promptTemplate, [regex]::Escape('{{TOPIC_TITLE}}'),
            [System.Text.RegularExpressions.MatchEvaluator]{ param($m) $promptTitle })
        $rendered | Set-Content -LiteralPath $promptPath -Encoding utf8
    }

    # --- -ConversationFile injection (2026-06-10 hardening P2) ---
    # Runs on the FINALIZED prompt file, BEFORE {{PREVIOUS_ROUND}} substitution
    # so '## Session context' precedes the previous-round block (stable context
    # first, then the delta the reviewer must react to).
    if ($ConversationFile) {
        if (-not (Test-Path -LiteralPath $ConversationFile)) { throw "Conversation file not found: $ConversationFile" }
        $convText = (Get-Content -Raw -LiteralPath $ConversationFile).TrimEnd()
        $promptText = Get-Content -Raw -LiteralPath $promptPath
        if ($promptText -match '\{\{CONVERSATION_CONTEXT\}\}') {
            # .Replace = literal (no regex metacharacter surprises in $convText)
            $promptText = $promptText.Replace('{{CONVERSATION_CONTEXT}}', $convText)
            Set-Content -LiteralPath $promptPath -Value $promptText -Encoding utf8
            $script:PromptCarriesCallerContent = $true
            Write-Host "[era] -ConversationFile: injected into {{CONVERSATION_CONTEXT}} placeholder."
        } elseif ($script:UserSuppliedPromptOverride) {
            # Hard error (smoke-review round 1): silently dropping session
            # context recreates the folklore problem -ConversationFile exists
            # to fix. Add {{CONVERSATION_CONTEXT}} to the override, or drop
            # one of the two flags.
            throw "-ConversationFile was passed but the supplied -PromptOverrideFile has no {{CONVERSATION_CONTEXT}} placeholder. Add the placeholder or omit one flag."
        } else {
            $section = "## Session context`n`n$convText`n`n"
            $marker = '## Output format'
            $idx = $promptText.IndexOf($marker)
            if ($idx -ge 0) {
                # Insert before the Output-format heading (string surgery, no
                # regex — the marker text also appears in template literals).
                $promptText = $promptText.Substring(0, $idx) + $section + $promptText.Substring($idx)
            } else {
                $promptText = $promptText.TrimEnd() + "`n`n" + $section
            }
            Set-Content -LiteralPath $promptPath -Value $promptText -Encoding utf8
            $script:PromptCarriesCallerContent = $true
            Write-Host "[era] -ConversationFile: appended as '## Session context'."
        }
    } else {
        # Degraded mode (P2.2): a dangling placeholder must not reach the
        # reviewer verbatim.
        $promptText = Get-Content -Raw -LiteralPath $promptPath
        if ($promptText -match '\{\{CONVERSATION_CONTEXT\}\}') {
            Write-Host "[era] WARNING: prompt has {{CONVERSATION_CONTEXT}} but no -ConversationFile was passed (degraded mode — see SKILL.md conversation hand-off)."
            $promptText = $promptText.Replace('{{CONVERSATION_CONTEXT}}', '(none provided)')
            Set-Content -LiteralPath $promptPath -Value $promptText -Encoding utf8
        }
    }

    # --- Response contract capture (P1) --------------------------------------
    # Read here, from the finalized prompt, and BEFORE the {{PREVIOUS_ROUND}}
    # substitution below. It used to be read at application time, downstream of
    # that substitution -- so the file it parsed already contained the previous
    # round's REVIEW TEXT, and Get-EraResponseContract takes the first -match.
    # A reviewer that merely QUOTED an `<!-- era-require: ... -->` marker
    # installed the contract for round N+1: reviewer-controlled text became
    # control plane.
    #
    # Reachable precisely because no shipped prompt carries a marker -- with no
    # real marker to win the race, ANY marker a reviewer quotes becomes the
    # contract, every reviewer then fails it, and that also triggers the
    # billable fallback dispatch. Not hypothetical for this repo: it reviews
    # itself, and its own round-1/2 responses under .external-reviews/era-grade/
    # quote era-require markers verbatim.
    #
    # Placed after the prompt is finalized so a -PromptOverrideFile /
    # -ConversationFile contract is still picked up: the contract travels WITH
    # the prompt, it just must be read before untrusted text is spliced in.
    $contractRequired = @(Get-EraResponseContract -PromptText (Get-Content -Raw -LiteralPath $promptPath -ErrorAction SilentlyContinue))

    # --- {{PREVIOUS_ROUND}} template token substitution (PR 3) ---
    # If the finalized prompt contains {{PREVIOUS_ROUND}}, replace it with the
    # prior round's response text. Must run AFTER the prompt file is finalized
    # and BEFORE repomix (which reads the prompt via instructionFilePath).
    #
    # The RETURN VALUE answers "does the prompt now carry the previous round?",
    # which the -Diff block downstream uses to avoid carrying the whole panel a
    # second time (see Get-EraDiffPreviousReviewBlock).
    #
    # This used to be a SEPARATE -match against '\{\{PREVIOUS_ROUND\}\}' run just
    # above the call. Two regexes answering one question, and they disagreed:
    # the substituting one skips BACKTICKED mentions on purpose, this one did
    # not. A prompt that merely mentioned the token in an inline code span --
    # the shape this repo's own meta-review prompts take -- therefore set the
    # flag $true while nothing was substituted, and the -Diff block was
    # suppressed: a follow-up round dispatched with NO prior review, silently.
    # Round-7 blocker 1, a regression from ab17ea0. One rule, one definition.
    $script:PromptHadPreviousRoundToken =
        Invoke-PromptTokenSubstitution -PromptFile $promptPath -ReviewDir $reviewDir -RoundN $round

    # --- PR 4: -AutoDetect — derive candidate files from git status + HEAD~1 ---
    if ($AutoDetect.IsPresent) {
        $gitAvailable = (Get-Command git -ErrorAction SilentlyContinue) -ne $null
        if (-not $gitAvailable) {
            throw "ERROR: -AutoDetect requires git on PATH. Pass -IncludeFiles explicitly instead."
        }
        $isGitWorkTree = $null -ne (& git rev-parse --is-inside-work-tree 2>$null)
        if (-not $isGitWorkTree) {
            throw "ERROR: -AutoDetect requires a git work tree. The current directory ($((Get-Location).Path)) is not inside a git repository. Pass -IncludeFiles explicitly instead."
        }

        # Uncommitted changes (both staged and unstaged)
        $uncommitted = @(Get-EraPorcelainPaths -RepoRoot $repoRoot)

        # Files changed in the most-recent commit (HEAD~1..HEAD).
        # Use HEAD~1 only (not HEAD~5) — narrower window avoids pulling in unrelated work.
        $recentCommit = @(& git diff --name-only HEAD~1..HEAD 2>$null |
            Where-Object { $_ })

        # Drop era's OWN artifact tree (2026-08-09). Round reservation writes
        # .external-reviews/<slug>/round-N-claim.json and -prompt.md BEFORE this
        # block runs, so `git status --porcelain` reports '.external-reviews/' as
        # untracked and it became a candidate — on a clean tree, the ONLY
        # candidate. era then proposed its own review history for review.
        $autoCandidates = @($uncommitted + $recentCommit) |
            Sort-Object -Unique |
            Where-Object { $_ -and $_.Trim() -ne '' } |
            Where-Object { ($_ -replace '\\', '/') -notmatch '(^|/)\.external-reviews(/|$)' } |
            Where-Object {
                if (-not (Test-EraSecretPath -Path $_) -or $AllowSecretFiles -contains $_) { return $true }
                Write-Host "[era] -AutoDetect: leaving out '$_' (looks like a secret file)."
                $false
            }

        if ($autoCandidates.Count -eq 0) {
            # 2026-08-09: this used to print an advisory and fall through — onto
            # the same repo-wide default globs the empty -IncludeFiles bug hit.
            # -AutoDetect is an explicit "review what I changed"; answering it
            # with "review everything" is the same silent widening. Refuse, but
            # ONLY when we would actually land on the broad path: an explicit
            # -IncludeFiles or a spec-mode spec file still narrows the run, and
            # those branches are chosen below at "Determine effective include".
            # Filter before counting: with -IncludeFiles omitted the param is
            # $null, and @($null).Count is 1, not 0 — which reads as "an include
            # list exists" and silently disarms this guard.
            $narrowingIncludes = @($IncludeFiles | Where-Object { $_ })
            $wouldFallBackToBroad = ($narrowingIncludes.Count -eq 0) -and
                                    -not ($Mode -eq 'spec' -and $specFile)
            if ($wouldFallBackToBroad) {
                Stop-EraWithError ("-AutoDetect found no uncommitted or recent-commit files, and nothing " +
                    "else narrows this run. Refusing to fall back to a repo-wide bundle — pass " +
                    "-IncludeFiles explicitly, or omit -AutoDetect to request the broad audit deliberately.")
            }
            Write-Host "[era] -AutoDetect: no uncommitted or recent-commit files found; continuing with the existing include list."
        } else {
            if (-not (Get-ForceMode) -and -not $Force) {
                Write-Host "[era] -AutoDetect candidate files:"
                $autoCandidates | ForEach-Object { Write-Host "  $_" }
                $confirm = Read-Host "Proceed with these files? [y/N]"
                if ($confirm -notmatch '^[Yy]$') {
                    throw "Aborted by user at -AutoDetect confirmation."
                }
            }
            # Additive with any explicit -IncludeFiles
            $IncludeFiles = @($IncludeFiles; $autoCandidates) | Sort-Object -Unique | Where-Object { $_ }
        }
    }

    # --- Expand comma-strings in -IncludeFiles BEFORE building effective include ---
    # Fix (PR 2 D): Passing -IncludeFiles "a,b,c" (a single quoted string with commas)
    # is the natural result of Windows command-line parsing on Windows via the Bash
    # tool. Split any element containing a comma into separate paths.
    if ($IncludeFiles -and $IncludeFiles.Count -gt 0) {
        $expanded = @(
            $IncludeFiles | ForEach-Object {
                if ($_ -match ',') {
                    @($_ -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                } else { $_ }
            }
        )
        if ($expanded.Count -gt $IncludeFiles.Count) {
            Write-Host "[era] -IncludeFiles: expanded $($IncludeFiles.Count) element(s) with embedded commas into $($expanded.Count) path(s)."
            $IncludeFiles = $expanded
        }
    }

    # --- Secret files are refused by name, before anything is staged or bundled ---
    $secretIncludes = @($IncludeFiles | Where-Object { $_ -and $_ -notmatch '[*?]' -and (Test-EraSecretPath -Path $_) -and
        ($AllowSecretFiles -notcontains (("$_" -replace '\\', '/') -replace '^\./', '')) })
    if ($secretIncludes.Count -gt 0) {
        Stop-EraWithError ("-IncludeFiles names $($secretIncludes.Count) file(s) that look like secrets: $($secretIncludes -join ', '). " +
            "A bundle goes to outside companies. Drop them, or if the owner of the files agrees, pass " +
            "-AllowSecretFiles with those exact paths. -Force does NOT bypass this. Nothing was dispatched and nothing was spent.")
    }
    # An allowed file cannot be carved out of repomix's ignore list, so allowing
    # one drops the name patterns; the check on the finished bundle still refuses
    # every secret file that was not named.
    $staticIgnore = @(Get-EraVendorIgnorePatterns)
    if ($AllowSecretFiles.Count -eq 0) { $staticIgnore += Get-EraSecretIgnorePatterns }

    # --- Determine effective include list ---
    $effectiveInclude = @()
    # Initialized explicitly (A6): only the else-branch below assigns it, and the
    # gate reads it. Correct today because there is no Set-StrictMode in this
    # repo, but that is a tripwire for whoever adds one.
    $usedDefaultGlobs = $false
    if ($IncludeFiles) { $effectiveInclude = [array]$IncludeFiles }
    elseif ($Mode -eq 'spec' -and $specFile) {
        $relativeSpecPath = $specFile.FullName.Substring($repoRoot.Length).TrimStart('\', '/') -replace '\\', '/'
        $effectiveInclude = @($relativeSpecPath)
    } else {
        # Default globs: configurable via ERA_DEFAULT_GLOBS (comma-separated).
        # When unset, ships with a broad default covering scripts, config, docs,
        # and common compiled-lang source so the skill works out of the box on
        # most repos without -IncludeFiles. Narrow with the env var if the
        # default is too broad for your repo.
        $defaultGlobs = if ($env:ERA_DEFAULT_GLOBS) {
            @($env:ERA_DEFAULT_GLOBS -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        } else {
            @(
                '**/*.md', '**/*.yaml', '**/*.yml', '**/*.json', '**/*.toml', '**/*.cfg', '**/*.ini',
                '**/*.ps1', '**/*.psm1', '**/*.psd1',
                '**/*.py', '**/*.pyi',
                '**/*.ts', '**/*.tsx', '**/*.js', '**/*.jsx', '**/*.mjs', '**/*.cjs',
                '**/*.go',
                '**/*.rs',
                '**/*.java', '**/*.kt', '**/*.kts',
                '**/*.c', '**/*.h', '**/*.cpp', '**/*.hpp', '**/*.cc', '**/*.cxx',
                '**/*.rb',
                '**/*.php',
                '**/*.swift',
                '**/*.scala', '**/*.sc',
                '**/*.sh', '**/*.bash', '**/*.zsh',
                '**/*.sql',
                '**/*.tf', '**/*.tfvars',
                '**/Dockerfile', '**/Makefile', '**/CMakeLists.txt',
                '**/*.graphql', '**/*.gql',
                '**/*.proto'
            )
        }
        $effectiveInclude = $defaultGlobs
        # This — and only this — is the broad repo-wide path. The consent gate
        # below keys off it; the spec-file and explicit -IncludeFiles branches
        # above are already narrow by construction.
        $usedDefaultGlobs = $true
    }

    # --- Diff mode for round 2+ ---
    $priorRound = $round - 1
    # Fix (PR 2 B): $Diff is a [switch] param. Never assign a local variable named
    # $diff (case-insensitive in PS) — assigning a hashtable to $diff would try to
    # coerce a System.Collections.Hashtable into the [switch] param type, producing
    # "Cannot convert 'System.Collections.Hashtable' to 'SwitchParameter'".
    # Use $diffResult for the local to preserve the param binding.
    $isFollowUp = Test-EraFollowUpRound -Round $round `
        -FullBundlePresent $FullBundle.IsPresent `
        -PriorUsable (Test-EraPriorRoundUsable -ReviewDir $reviewDir -PriorRound $priorRound)
    # Does this round stage out-of-repo subjects? Needed BEFORE the -Diff branch,
    # because the deletions-only early return below is the very case where a
    # previous round's staged subjects silently vanish, and it returns before the
    # ignore patterns are ever built. One definition, in Test-EraStagingInPlay.
    $stagingInPlay = Test-EraStagingInPlay -IncludeFiles $IncludeFiles -RepoRoot $repoRoot

    if ($isFollowUp) {
        Write-Host "[era] Round $round (diff against round $priorRound)..."
        $diffResult = Get-ReviewDiff -ReviewDir $reviewDir -PriorRound $priorRound -CurrentFiles $effectiveInclude -RepoRoot $repoRoot -IgnorePatterns $staticIgnore
        # Deletions do NOT justify a bundle. This used to require Deleted to be
        # empty as well, so a deletions-only round proceeded with
        # $effectiveInclude = @() -- and repomix reads an empty include array as
        # NO FILTER, i.e. the whole tree. Verified against repomix directly:
        # include:[] bundled 6 files from a 5-file tree. Meanwhile
        # Measure-EraBroadScope, measuring that same empty list, reported
        # "files: 0" and the scale gate waved it through: a full-repo upload
        # with the consent gate reporting zero.
        #
        # 70093f3 manufactures the trigger -- a manifest written before the
        # ignore filter existed holds node_modules paths that the filtered walk
        # now skips, so they all classify as Deleted.
        if ($diffResult -and $diffResult.BundleFiles.Count -eq 0) {
            if ($diffResult.Deleted.Count -gt 0) {
                Write-Host "[era] Only deletions since round $priorRound ($($diffResult.Deleted.Count) path(s)); nothing to review."
                Write-Host ("[era]   " + (@($diffResult.Deleted) | Select-Object -First 20) -join ', ')
                # THIS is the case that reads as a mystery: a round whose only
                # change was a staged out-of-repo subject stops here with
                # "nothing to review" and no hint that the subject was excluded
                # rather than actually deleted.
                $stagedWarning = Get-EraStagedSubjectWarning -DeletedPaths @($diffResult.Deleted) -StagingInPlay $stagingInPlay
                if ($stagedWarning) { Write-Host $stagedWarning }
            }
            Write-Host "[era] No files changed since round $priorRound. Pass -FullBundle to force a full re-bundle."
            return
        }
        if ($diffResult) {
            $fullIncludeForFallback = $effectiveInclude
            $effectiveInclude = [array]$diffResult.BundleFiles
            # Every reviewer, not just the promoted one. This used to read the
            # canonical alone, so a -Diff follow-up on the shipped three-model
            # panel carried one review and silently dropped two -- flagged in
            # round 4, still open at round 5. Get-EraPreviousRoundText is the
            # same aggregation {{PREVIOUS_ROUND}} uses, so the two cannot drift:
            # it is in-flight-aware, skips demoted *.rejected.md answers, and
            # honours ERA_PREVIOUS_ROUND_MAX_CHARS.
            # Criticals-truncation guard: a differential round that cannot
            # carry the prior round's critical findings would review blind
            # (truncated findings read as converged). Fail closed to a full
            # bundle -- fetched once here and reused below, so no double read
            # and no duplicate truncation line.
            $critDropped = $false
            $priorResponseForDiff = Get-EraPreviousRoundText -ReviewDir $reviewDir `
                -PreviousRound $priorRound -CriticalsDropped ([ref]$critDropped)
            if ($critDropped) {
                Write-Host "[era] Prior-round criticals exceed the carry cap; falling back to a full bundle for round $round."
                $diffResult = $null
                $effectiveInclude = $fullIncludeForFallback
            }
        }
        if ($diffResult) {
            $priorResponse = $priorResponseForDiff
            # Empty when the caller's own {{PREVIOUS_ROUND}} already put the panel
            # in the prompt -- otherwise Merge-EraDiffPrompt concatenates panel
            # onto panel, up to 160 KB of duplicated prior-round text per reviewer.
            $previousReviewBlock = Get-EraDiffPreviousReviewBlock -PreviousText $priorResponse `
                -AlreadyInPrompt $script:PromptHadPreviousRoundToken
            $changesSummary = @()
            if ($diffResult.Added) { $changesSummary += "Added: $($diffResult.Added -join ', ')" }
            if ($diffResult.Changed) { $changesSummary += "Changed: $($diffResult.Changed -join ', ')" }
            if ($diffResult.Deleted) { $changesSummary += "Deleted: $($diffResult.Deleted -join ', ')" }
            $diffPrompt = @"
# Follow-up Review - $TopicSlug, Round $round

$($previousReviewBlock)
## What changed since round $priorRound

$($changesSummary -join "`n")

The changed files are attached below.

## What to review

1. Whether the changes correctly address the prior review's feedback.
2. New issues introduced by the changes.
3. Any remaining issues.

Cite locations as file:line using the line numbers shown in the bundle; if unsure of a number, cite the function/symbol name instead of guessing.

**Mark any finding you cannot verify from the bundle alone.** You are reading code, not running it, so a claim about runtime behaviour, timing, OS/platform semantics, or a third-party library's behaviour is a HYPOTHESIS however confident it feels. Prefix each such finding with `[UNVERIFIED]` and name the one command or measurement that would settle it.

Findings about structure -- a branch that cannot be reached, a guard applied to one path and not its sibling, a test that asserts a conclusion instead of replaying the mechanism, a value that can never satisfy its own threshold -- are verifiable from the bundle. Do not tag those.

## Output format

```
## Critical issues (must fix)
...

## Important issues (should fix)
...

## Minor / nits
...

## Things the fix got right (briefly)
...
```

Be terse. If a section is empty, write "(none)".
"@
            # Do NOT clobber caller-supplied prompt content. This used to
            # overwrite $promptPath outright, so -Diff silently discarded
            # -PromptOverrideFile, -ConversationFile injection, AND any
            # <!-- era-require --> marker — turning the response contract off
            # exactly when a follow-up round most needs it.
            #
            # The first fix (round 4) gated preservation on
            # $script:UserSuppliedPromptOverride, which only answers "did the
            # caller pass -PromptOverrideFile?". The round-5 panel found the two
            # cases that leaves out — -ConversationFile and -SpecReview — i.e.
            # two of the three sources this very comment claims to protect.
            # $script:PromptCarriesCallerContent is the question that was
            # actually meant. See Merge-EraDiffPrompt for why this is not simply
            # "always prepend".
            $existingPrompt = Get-Content -Raw -LiteralPath $promptPath -ErrorAction SilentlyContinue
            (Merge-EraDiffPrompt -DiffPrompt $diffPrompt -ExistingPrompt $existingPrompt `
                -ExistingCarriesCallerContent $script:PromptCarriesCallerContent) |
                Set-Content -LiteralPath $promptPath -Encoding utf8
            Write-Host "[era] Diff bundle: $($diffResult.BundleFiles.Count) changed, $($diffResult.Deleted.Count) deleted"
        }
    }

    # --- AgyModel hint resolution (supplements -Model flag; does not reset it) ---
    if ($AgyModel) {
        $hint = $AgyModel.Trim()
        $hintNorm = $hint.ToLower() -replace '[^\w\s]', '' -replace '\s+', ' '
        # A hint that normalises to EMPTY must not match. '-match ""' is true for
        # every string, so '-Model ".*"' (or any punctuation-only hint) silently
        # matched the FIRST candidate instead of failing. Measured:
        #   hint '.*' -> norm '' -> 'gemini 36 flash high' -match '' = True
        # Silently dispatching an arbitrary model is worse than not resolving.
        # ABORT resolution, do not merely null the pattern. Setting $hintNorm to
        # $null and falling through reached '$displayNorm -match $hintNorm'
        # below, and PowerShell measures '-match $null' as TRUE for EVERY string
        # -- so every candidate matched, the highest tier rank won, and the hint
        # silently selected an arbitrary model: exactly the outcome the comment
        # above says must not happen.
        #
        # agy.ps1's Find-AgyModelFromHint got this right ('return $null') and
        # this copy got it wrong. Round-7 (opus) listed these two as one of the
        # four rules with two definitions and named this very patch as the
        # evidence they drift; the interim round found the half that drifted.
        $hintUsable = [bool]$hintNorm.Trim()
        $agyMap = @{}
        if ($registry._agy_model_map) {
            $registry._agy_model_map.PSObject.Properties | ForEach-Object {
                $agyMap[$_.Name] = $_.Value
            }
        }

        # SORTED, and tie-broken explicitly. v2.4.1 made agy hint resolution
        # deterministic -- in runtimes/resolve-model.ps1, and only there. This is a
        # SECOND, independent implementation of the same rule (the -AgyModel path),
        # and it kept the exact defect that release claimed to fix: `.Keys` on a
        # hashtable has no defined enumeration order, and Sort-Object is STABLE, so
        # a tie on TierRank silently inherited it. Two families at the same tier
        # resolved to different models between runs.
        #
        # Found by the 2026-09-01 audit panel, which is also the shape it kept
        # flagging elsewhere: one rule, two implementations, only one of them
        # fixed. The real repair is to collapse these two loops; this is the
        # narrow one, so the fix does not exceed the finding.
        $candidates = @()
        foreach ($familyKey in ($agyMap.Keys | Sort-Object)) {
            $family = $agyMap[$familyKey]
            foreach ($tierKey in $family.PSObject.Properties.Name) {
                $entry = $family.$tierKey
                $displayNorm = $entry.display.ToLower() -replace '[^\w\s]', '' -replace '\s+', ' '
                if ($hintUsable -and ($displayNorm -match $hintNorm -or $hintNorm -match $displayNorm)) {
                    $tierRank = if ($tierKey -eq 'high') { 3 } elseif ($tierKey -eq 'medium') { 2 } else { 1 }
                    $candidates += @{ Display = $entry.display; SettingsValue = $entry.settings_value; TierKey = $tierKey; TierRank = $tierRank }
                }
            }
        }
        if ($candidates.Count -gt 0) {
            # TIE-BROKEN ON THE SAME KEY AS runtimes/resolve-model.ps1. Both copies
            # of this rule were made deterministic (v2.4.1, then v2.7.1) and
            # neither release asked whether they were deterministic the SAME way:
            # one ranked on SettingsValue and this one on Display, so a TierRank
            # tie could resolve to different models depending on which resolver
            # was asked. Measured against the shipped registry they do not
            # currently diverge -- latent, not live -- and the next registry entry
            # is what decides whether it stays that way. See
            # tests/AgyTieBreakParity.Tests.ps1.
            $best = $candidates |
                Sort-Object @{ Expression = 'TierRank'; Descending = $true }, @{ Expression = 'SettingsValue'; Descending = $false } |
                Select-Object -First 1
            $resolvedAgyHint = $best.Display
            if (@($candidates | Where-Object { $_.TierRank -eq $best.TierRank }).Count -gt 1) {
                $tied = @($candidates | Where-Object { $_.TierRank -eq $best.TierRank } | ForEach-Object { $_.Display } | Sort-Object)
                Write-Host "[era] WARNING: AgyModel hint '$hint' matches $($tied.Count) models at the same tier ($($tied -join ', ')); taking '$resolvedAgyHint'. Give a more specific hint to pin it."
            }
            Write-Host "[era] AgyModel hint '$hint' -> resolved to '$resolvedAgyHint' (tier: $($best.TierKey))"
        } else {
            Write-Host "[era] WARNING: AgyModel hint '$hint' did not resolve. Using current agy model."
        }
    }

    # --- Keep era's own review artifacts out of the bundle (2026-08-09) --------
    # .external-reviews/ was never excluded, so on the default-glob path every
    # prior round's prompt/response/manifest (Stderr included) and every staged
    # ~/.claude copy was re-uploaded to the reviewer API. See
    # Get-EraReviewArtifactIgnorePatterns in workflow.ps1.
    #
    # repomix's ignore beats its include, so the blanket pattern would also drop
    # the P6 staged files below (:1089) — which are exactly what the caller asked
    # to review. Detect that case here, using the same test the staging block
    # applies, and ask for the carve-out shape instead.
    # $stagingInPlay is computed ONCE, above the -Diff branch (see there), because
    # the early-return path needs the same answer this does. Test-EraStagingInPlay
    # owns the rule.
    # A -Diff round that cannot see the subjects a previous round staged should
    # say so rather than quietly reviewing nothing. $stagingInPlay reads
    # -IncludeFiles, which a -Diff caller typically does not re-pass, so the
    # blanket ignore applies and the prior round's staged paths read as Deleted.
    # Measured (interim round, gemini blocker 2). See Get-EraStagedSubjectWarning
    # for why auto-enabling the carve-out would be the wrong fix.
    if ($isFollowUp -and $diffResult) {
        $stagedWarning = Get-EraStagedSubjectWarning -DeletedPaths @($diffResult.Deleted) -StagingInPlay $stagingInPlay
        if ($stagedWarning) { Write-Host $stagedWarning }
    }

    $artifactIgnore = Get-EraReviewArtifactIgnorePatterns -RepoRoot $repoRoot `
        -TopicSlug $TopicSlug -Round $round -AllowStaging:$stagingInPlay
    # Hoisted so the broad-scope gate below can measure against the SAME ignore
    # set repomix will use, while the config itself is built after staging.
    # '**/' prefixes because a bare '<dir>/**' is ROOT-ANCHORED in repomix
    # (measured 1.12.0: 'node_modules/**' still bundles
    # packages/p/node_modules/d/a.md). repomix's own defaults spell these the
    # same way. Only node_modules changes real output; the other two are aligned
    # so sibling patterns that look alike behave alike.
    # NOTE: '.external-reviews/**' arrives via $artifactIgnore and stays
    # deliberately ROOT-anchored -- era's artifact dir is always at the repo
    # root, and the staging carve-out enumerates root-relative siblings.
    $repomixIgnorePatterns = $staticIgnore + $artifactIgnore


    # --- Broad-bundle consent gate (2026-08-09) -------------------------------
    # The broad path never announced its scope and had no ceiling, so a repo-wide
    # run on a big tree became an 18-minute repomix crash instead of an immediate
    # "that's 72,378 files, are you sure?". Enumerate what the globs actually
    # resolve to — bounded, and NOT via `git ls-files`, since useGitignore=$false
    # makes the include set a superset of tracked files — then print it and
    # refuse above the ceiling unless -Force.
    if ($usedDefaultGlobs) {
        $broadLimit = 5000
        # TryParse, not a hard cast: ERA_BROAD_MAX_FILES=none is a natural attempt
        # to disable the ceiling and used to produce a raw PowerShell cast error
        # instead of era's clean single-line preflight shape.
        $broadMaxFiles = 1000
        if ($env:ERA_BROAD_MAX_FILES) {
            $parsedFiles = 0
            if ([int]::TryParse($env:ERA_BROAD_MAX_FILES, [ref]$parsedFiles)) { $broadMaxFiles = $parsedFiles }
            else { Write-Host "[era] WARNING: ERA_BROAD_MAX_FILES='$($env:ERA_BROAD_MAX_FILES)' is not a number; using $broadMaxFiles." }
        }
        $broadMaxBytes = [long]10MB
        if ($env:ERA_BROAD_MAX_BYTES) {
            $parsedBytes = [long]0
            if ([long]::TryParse($env:ERA_BROAD_MAX_BYTES, [ref]$parsedBytes)) { $broadMaxBytes = $parsedBytes }
            else { Write-Host "[era] WARNING: ERA_BROAD_MAX_BYTES='$($env:ERA_BROAD_MAX_BYTES)' is not a number; using $broadMaxBytes." }
        }
        $broadScope = Measure-EraBroadScope -RepoRoot $repoRoot -Include $effectiveInclude `
            -IgnorePatterns $repomixIgnorePatterns -Limit $broadLimit
        Write-Host (Format-EraBroadScopeNotice -Scope $broadScope -RepoRoot $repoRoot `
            -Reviewers $reviewerList -Limit $broadLimit)
        # NOT $Force: that is cost consent, and the documented dispatch line always
        # passes it. Scale consent needs its own deliberate signal.
        $broadForce = $ForceBroadScope.IsPresent -or ($env:ERA_BROAD_FORCE -eq '1')
        if (-not (Test-EraBroadScopeAllowed -Scope $broadScope -MaxFiles $broadMaxFiles `
                    -MaxBytes $broadMaxBytes -Force:$broadForce)) {
            Stop-EraWithError ("Refusing this broad bundle: it exceeds the ceiling of $broadMaxFiles files / " +
                "$([Math]::Round($broadMaxBytes / 1MB, 1)) MB (raise with ERA_BROAD_MAX_FILES / " +
                "ERA_BROAD_MAX_BYTES). Pass -IncludeFiles to scope the review, or -ForceBroadScope " +
                "(or ERA_BROAD_FORCE=1) to send it anyway. Note -Force does NOT bypass this — it only " +
                "skips the cost prompt.")
        }
    }

    # --- 2026-06-10 hardening P6: out-of-repo -IncludeFiles staging ----------
    # repomix can only bundle under repoRoot. An ABSOLUTE path outside the repo
    # is explicit caller intent (e.g. skill sources under ~/.claude), so stage
    # a copy into the round's artifact dir, mirroring the source path so bundle
    # citations still identify the real file:
    #   C:\Users\<you>\.claude\skills\era\SKILL.md
    #     -> .external-reviews/<slug>/round-N-external/HOME/.claude/skills/era/SKILL.md
    # Staged copies persist as round artifacts (same reproducibility contract
    # as round-N-bundle.xml). RELATIVE traversal (..\..) stays blocked below —
    # that shape is accidental, not intent. Files only; out-of-repo dirs/globs
    # throw (pass individual files).
    $includeRewrites = @{}
    if ($IncludeFiles -and $IncludeFiles.Count -gt 0) {
        $IncludeFiles = @($IncludeFiles | ForEach-Object {
            $entry = "$_"
            if ($entry -match '[*?\[\]]') { return $entry }   # globs are in-repo by definition
            if (-not [System.IO.Path]::IsPathRooted($entry)) { return $entry }
            $full = [System.IO.Path]::GetFullPath($entry)
            if (Test-EraPathInsideRoot -Path $full -Root $repoRoot) {
                # Absolute but inside the repo — relativize for repomix.
                $relIn = ($full.Substring($repoRoot.Length).TrimStart('\', '/') -replace '\\', '/')
                # Same reason as the staged case below: $effectiveInclude must
                # learn about this rewrite or repomix keeps the absolute path.
                $includeRewrites[$entry] = $relIn
                return $relIn
            }
            if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
                Stop-EraWithError "out-of-repo -IncludeFiles entry must be an existing FILE (dirs/globs unsupported): $entry"
            }
            # Privacy: bundles are sent to external reviewer APIs - never
            # embed the user's home path (Users/<name>). Home-rooted files
            # mirror under 'HOME/'; non-home paths keep the drive-stripped
            # mirror.
            $homeFull = [System.IO.Path]::GetFullPath($HOME)
            if (Test-EraPathInsideRoot -Path $full -Root $homeFull) {
                $mirror = 'HOME/' + (($full.Substring($homeFull.Length).TrimStart('\', '/')) -replace '\\', '/')
            } else {
                $mirror = (($full -replace ':', '') -replace '\\', '/').TrimStart('/')
            }
            $stagedAbs = Join-Path $reviewDir "round-$round-external/$mirror"
            New-Item -ItemType Directory -Path (Split-Path -Parent $stagedAbs) -Force | Out-Null
            Copy-Item -LiteralPath $full -Destination $stagedAbs -Force
            $stagedRel = ($stagedAbs.Substring($repoRoot.Length).TrimStart('\', '/') -replace '\\', '/')
            Write-Host "[era] Staged out-of-repo file for bundling: $full -> $stagedRel"
            $includeRewrites[$entry] = $stagedRel
            return $stagedRel
        })
    }

    # --- Carry the staging rewrite into the repomix include list (2026-08-09) ---
    # This block rebinds $IncludeFiles, but repomix reads $effectiveInclude, which
    # was frozen from $IncludeFiles further up. So the config still named the raw
    # ABSOLUTE out-of-repo path, which matches nothing under the repo root: era
    # staged the file, printed "Staged out-of-repo file for bundling", passed path
    # validation and recorded it in the manifest -- and the bundle never contained
    # it. Measured, not inferred. The empty-bundle guard cannot catch it, because
    # the bundle is not empty whenever any other file was requested.
    #
    # Remap entry-by-entry rather than reassigning $effectiveInclude wholesale, so
    # diff mode (which replaces it with the changed-file list) and spec mode are
    # left alone.
    if ($includeRewrites.Count -gt 0) {
        $effectiveInclude = @($effectiveInclude | ForEach-Object {
            if ($includeRewrites.ContainsKey("$_")) { $includeRewrites["$_"] } else { $_ }
        })
    }

    # --- repomix config (built AFTER staging, see above) ----------------------
    # An EMPTY include list is not "no files" to repomix -- it is "no filter",
    # i.e. the entire repository. Nothing downstream distinguishes the two, and
    # the scale gate measures the same empty list and reports zero. Fail loudly
    # here rather than silently uploading the tree.
    if (@($effectiveInclude).Count -eq 0) {
        Stop-EraWithError ("The include list resolved to zero paths, which repomix would read as " +
            "NO FILTER (the whole repository) rather than as an empty bundle. Refusing. " +
            "On a -Diff round this means nothing changed; omit -Diff for a full re-bundle.")
    }

    # --- Affected files: unchanged code that uses a name the change touched ----
    # A code review only: a spec round names its own context, and the broad path
    # already sends the repo. After the empty-include refusal above and BEFORE
    # repomix, which embeds the prompt this appends to.
    $affectedPaths = @()
    # Only a caller that passed an earlier round's own prompt file back has one.
    $leftover = Get-Content -Raw -LiteralPath $promptPath -ErrorAction SilentlyContinue
    if ($leftover -and $leftover.Contains($script:EraAffectedBegin)) {
        Remove-EraAffectedSection -Prompt $leftover | Set-Content -LiteralPath $promptPath -Encoding utf8 -NoNewline
    }
    $wantAffected = -not $NoAffectedFiles -and -not $usedDefaultGlobs -and
        ($ChangeBase -or (-not $SpecReview -and ($Mode -eq 'assessment' -or $AutoDetect -or $reviewRecent)))
    if ($ChangeBase) {
        if (-not $eraGitState) { Stop-EraWithError "-ChangeBase needs a git repository with a commit. Nothing was dispatched and nothing was spent." }
        if ($ChangeBase -notmatch '^-') { $null = & git -C $repoRoot rev-parse --verify --quiet "$ChangeBase^{commit}" 2>$null }
        if ($ChangeBase -match '^-' -or $LASTEXITCODE -ne 0) {
            Stop-EraWithError "-ChangeBase '$ChangeBase' is not a commit in $repoRoot. Nothing was dispatched and nothing was spent."
        }
        if (-not $wantAffected) { Write-Host "[era] NOTE: -ChangeBase has no effect with $(if ($NoAffectedFiles) { '-NoAffectedFiles' } else { 'a repo-wide bundle' })." }
    }
    if ($wantAffected -and $eraGitState) {
        # A follow-up round reviews what changed since the round before it.
        $changeStart = $ChangeBase
        if (-not $changeStart -and $isFollowUp -and $diffResult) {
            try {
                $priorHead = (Get-Content -Raw -LiteralPath (Join-Path $reviewDir "round-$priorRound-manifest.json") | ConvertFrom-Json).git_head
                if ($priorHead -and $priorHead -ne $eraGitState.Head) {
                    $null = & git -C $repoRoot rev-parse --verify --quiet "$priorHead^{commit}" 2>$null
                    if ($LASTEXITCODE -eq 0) { $changeStart = $priorHead }
                }
            } catch { }
        }
        # The secret names apply here even when -AllowSecretFiles relaxed them for
        # repomix: nobody asked for these files, and a diff is not a named file.
        $scopeIgnore = @($repomixIgnorePatterns) + @(Get-EraSecretIgnorePatterns)
        $scopeSets = Get-EraIgnoreSets -IgnorePatterns $scopeIgnore
        $sentBytes = [long]0
        $sentFiles = @($effectiveInclude | ForEach-Object { Expand-EraIncludePath -Entry $_ -RepoRoot $repoRoot } |
            ForEach-Object { [System.IO.Path]::GetFullPath($_) } |
            Where-Object { Test-EraPathInsideRoot -Path $_ -Root $repoRoot } | ForEach-Object {
                $rel = $_.Substring([System.IO.Path]::GetFullPath($repoRoot).Length).TrimStart('\', '/') -replace '\\', '/'
                if (-not (Test-EraPathIgnored -RelPath $rel -Sets $scopeSets)) {
                    $sentBytes += (Get-Item -LiteralPath $_ -Force -ErrorAction SilentlyContinue).Length
                    $rel
                }
            })
        $change = Get-EraChange -RepoRoot $repoRoot -Files $sentFiles -Base $changeStart
        if (-not $change) {
            Write-Host "[era] Affected files: none added. $(if ($changeStart) { "No bundled file changed since $changeStart." } else { 'The bundled files have no uncommitted edits and are not in the last commit; pass -ChangeBase <ref> to say where the change starts.' })"
        } else {
            # Extra context must not get a round refused. Stay at 70% of the
            # tightest selected channel: line numbers, tags and the prompt come on
            # top of source bytes. 1 MB stands in for seats with no byte limit.
            $seatPlan = Get-EraBundleDeliveryPlan -ReviewerList $reviewerList -Registry $registryHash -BundleBytes ([long]1048576) -BundleTokens 1
            $channel = @([long]1048576) + @($seatPlan.Seats | Where-Object { $null -ne $_.LimitBytes } | ForEach-Object { [long]$_.LimitBytes }) +
                @($seatPlan.Seats | Where-Object { $null -ne $_.LimitTokens } | ForEach-Object { [long]$_.LimitTokens * 3 }) | Measure-Object -Minimum
            $room = [Math]::Min([long]250000, [long]($channel.Minimum * 0.7) - $sentBytes - 40000)
            # Names come from the MASKED diff: a removed password is one bare word,
            # and would otherwise be searched for, printed, and lead to whatever
            # file still holds it.
            $masked = @(Hide-EraDiffSecrets -Lines $change.Lines | ForEach-Object { $_.Replace('[hidden by era]', ' ') })
            $affected = Get-EraAffectedFiles -RepoRoot $repoRoot -Names (Get-EraChangedNames -DiffLines $masked) `
                -Exclude $sentFiles -IgnorePatterns $scopeIgnore -MaxBytes $room
            $affectedPaths = @($affected.Files | ForEach-Object { $_.Path })
            $left = @(
                if ($affected.Dropped) { "$($affected.Dropped) more did not fit" }
                if ($affected.TooCommon.Count) { "too widely used to follow: $(@($affected.TooCommon | Select-Object -First 10) -join ', ')" }
            ) -join '; '
            if ($affectedPaths.Count -gt 0 -or $left) {
                Add-Content -LiteralPath $promptPath -Value (Format-EraAffectedSection -Change $change -Affected $affected -NoComments:([bool]$BlindSeat)) -Encoding utf8
            }
            if ($affectedPaths.Count -gt 0) {
                Write-Host "[era] Affected files: added $($affectedPaths.Count), $([Math]::Round($affected.Bytes / 1KB)) KB, that use names from the change ($($change.Label))$(if ($left) { "; $left" }). -NoAffectedFiles turns this off."
                foreach ($a in $affected.Files) { Write-Host "[era]   $($a.Path)  ($($a.Names -join ', '))" }
            } elseif ($room -le 0) {
                Write-Host '[era] Affected files: none added; no room for them within the size limit of a selected reviewer.'
            } else {
                Write-Host "[era] Affected files: none added; $(if ($left) { $left } else { "no other tracked code file uses the names from the change ($($change.Label))" })."
            }
            if ($change.NotSent.Count -gt 0) {
                Write-Host "[era] NOTE: the same change touched $($change.NotSent.Count) file(s) that are not review subjects here: $(@($change.NotSent | Select-Object -First 10) -join ', ')$(if ($change.NotSent.Count -gt 10) { ', ...' })"
            }
        }
    }

    $configData = @{
        # showLineNumbers (2026-06-10 hardening P4): reviewers fabricate
        # bundle-relative line numbers on large bundles — observed on BOTH
        # correct and incorrect claims. True per-file numbers in the bundle +
        # the citation instruction in the prompt templates kill the artifact.
        output = @{ filePath = $bundlePath; style = 'xml'; showLineNumbers = $true; instructionFilePath = $promptPath; headerText = if ($isFollowUp -and $diffResult) { "Diff bundle for $TopicSlug round $round (delta from round $priorRound)" } else { "Full bundle for $TopicSlug round $round" } }
        include = @($effectiveInclude) + $affectedPaths
        ignore = @{
            useGitignore = $false
            useDefaultPatterns = $false
            customPatterns = $repomixIgnorePatterns
        }
    }
    $configJson = $configData | ConvertTo-Json -Depth 10
    $configJson | Set-Content -LiteralPath $configPath -Encoding utf8

    # Fix (PR 2 C): Validate -IncludeFiles paths against Test-Path BEFORE invoking
    # repomix. repomix runs 3+ seconds before returning an empty bundle for typo'd
    # or out-of-repo paths. Validate relative to repoRoot (same root repomix uses).
    # SECURITY: Also block path traversal (e.g. ../../../../.ssh/id_rsa) that would
    # cause repomix to bundle out-of-repo sensitive files and send them to APIs.
    if ($IncludeFiles -and $IncludeFiles.Count -gt 0) {
        Push-Location -LiteralPath $repoRoot
        try {
            # Literal-OR-glob. An entry may legitimately be either, and the two
            # need opposite parameters: '[' and ']' are wildcard metacharacters,
            # so Test-Path -Path reports a real file like 'src/app/[id]/page.tsx'
            # (any Next.js dynamic route) as missing, while -LiteralPath reports
            # a genuine glob like 'src/**/*.ts' as missing. Accepting either
            # keeps both shapes working and can only ever be more permissive
            # than the old single -Path check, never less.
            $missing = @($IncludeFiles | Where-Object {
                -not (Test-Path -LiteralPath $_) -and -not (Test-Path -Path $_)
            })
            if ($missing) {
                Stop-EraWithError "-IncludeFiles paths not found relative to repo root ($repoRoot): $($missing -join ', ')"
            }
            # Path traversal guard: every resolved path must stay inside repoRoot.
            # Skip GENUINE globs (* and ?) only — those match inside the repo
            # tree by definition, and Resolve-Path on a wildcard returns a
            # collection rather than a single PathInfo.
            #
            # '[' and ']' are NOT globs here and are no longer exempt. They are
            # ordinary characters in real filenames (every Next.js dynamic route
            # has them), and exempting them let a bracketed RELATIVE traversal
            # skip this check completely. Measured before the fix:
            #     ../secret.md      -> traversal blocked? True
            #     ../secret[1].md   -> traversal blocked? False
            # Absolute out-of-repo paths are a different, deliberate flow (P6
            # staging rewrites them above); relative traversal is what this
            # guard still exists to stop, and that was the hole.
            #
            # -LiteralPath so a bracketed name resolves to itself instead of
            # being read as a character class and silently resolving to nothing
            # (which would return $false here — fail-open, the wrong direction).
            # A GLOB used to be waved through here ('if ($_ -match "[*?]") {
            # return $false }'), because Resolve-Path cannot resolve one. That
            # was fail-OPEN on exactly the entries the guard could not evaluate.
            # Measured (interim round, gemini blocker 1): '../*.md' was NOT
            # blocked, and repomix bundled the sibling directory's file --
            # verified end to end, the marker text landed in the bundle. Since
            # Write-ReviewManifest filters out-of-root paths OUT of
            # source_hashes, the round uploaded content it did not record, under
            # a message claiming traversal was blocked.
            #
            # Test-EraIncludeEntryEscapesRoot judges a glob by its LITERAL
            # PREFIX, which is a real path even when the pattern matches nothing.
            $traversal = @($IncludeFiles | Where-Object {
                if ($_ -match '[*?]') { return (Test-EraIncludeEntryEscapesRoot -Entry $_ -Root $repoRoot) }
                $resolved = (Resolve-Path -LiteralPath $_ -ErrorAction SilentlyContinue).Path
                if (-not $resolved) { return $false }
                -not (Test-EraPathInsideRoot -Path $resolved -Root $repoRoot)
            })
            if ($traversal) {
                Stop-EraWithError "-IncludeFiles paths escape the repo root (path traversal blocked): $($traversal -join ', ')"
            }
        } finally {
            Pop-Location
        }
    }

    # Convergence: slug-per-round anti-pattern detection (pre-dispatch)
    $externalReviewsDir = Join-Path $repoRoot '.external-reviews'
    $slugWarning = Test-SlugPerRoundPattern -ExternalReviewsDir $externalReviewsDir -TopicSlug $TopicSlug
    if ($slugWarning) { Write-Host $slugWarning }

    Write-Host "Running repomix..."
    # --- Premise check (2026-09-01) ------------------------------------------
    # WHY THIS EXISTS. era is good at finding defects in code as written and
    # weak on defects in premises never checked -- a constant nobody measured, a
    # registry key nobody copied, a buffer nobody flushed. None of those look
    # wrong when read, so a "find the defects" prompt walks past them.
    #
    # The evidence is a direct A/B on this codebase: the same 4-seat panel, on the
    # same code, found none of four premise defects with a normal review prompt,
    # and all four seats independently found a dead registry override when the
    # prompt asked whether the gate could be wrong in BOTH directions.
    #
    # Deliberately additive, and deliberately not a third prompt family to
    # maintain: it appends to whatever prompt the caller already wrote.
    #
    # Runs BEFORE repomix (which embeds the prompt into the bundle) and AFTER the
    # -Diff merge, and the ORDER RELATIVE TO -Diff IS THE WHOLE POINT.
    #
    # It first sat above the merge, where Merge-EraDiffPrompt's
    # `if (-not $ExistingCarriesCallerContent) { return $DiffPrompt }` threw the
    # section away on every -Diff round that did not also pass a prompt override
    # -- while this function's own log line said "appended". A silent no-op that
    # reported success, in the feature built to ask what nobody had checked.
    # Found by the first panel ever pointed at this code.
    if ($PremiseCheck) {
        $premiseSection = @'

---

## Premise check (required — answer before the review)

The findings above are about what the code DOES. This section is about what it
ASSUMES. Answer briefly and concretely; `[UNVERIFIED]` is a valid answer and a
better one than a guess.

1. **Which numbers here were never measured?** For each threshold, constant or
   limit you can see: is it a measurement, a derivation from something else, or a
   policy choice? Say which, and say how you can tell from the code.
2. **Which documented claims are not exercised by any code path you can see?** A
   comment or doc asserting behaviour is a claim. Name any you cannot trace to
   code that would fail if the claim were false.
3. **Which tests would still pass if the thing they cover were broken?** Name any
   that assert on source text rather than behaviour, or that call past the layer
   the defect would live in.
4. **What is the most load-bearing assumption here that nobody has stated?**

Do not pad this section. Three grounded answers beat twelve speculative ones.
'@
        Add-Content -LiteralPath $promptPath -Value $premiseSection -Encoding utf8
        Write-Host "[era] Premise check appended to this round's prompt (-PremiseCheck). Round-level: every seat sees it."
    }

    $repomixTimeoutSec = 300
    # Run repomix under a handle we can TREE-KILL. This was Start-ThreadJob +
    # Wait-Job + Stop-Job, which ends the THREAD but not the native node process
    # repomix spawns — so a timeout left it running, burning CPU and disk. The
    # adapters have always used Process.Kill($true) for exactly this problem, an
    # invariant tests/ProcessTreeKill.Tests.ps1 asserts across agy/claude/
    # opencode; repomix was the one place that did not, because npm resolves it
    # to a .ps1 shim that CreateProcess cannot execute. Resolve-EraRepomixCommand
    # handles that by preferring the sibling .cmd.
    #
    # Output is redirected to files, so partial output SURVIVES a timeout. The
    # Receive-Job drain this replaces could never return anything: the ThreadJob
    # body buffered everything into a local until completion.
    $repomixStartUtc = [datetime]::UtcNow
    $repomixRun = Invoke-EraRepomix -ConfigPath $configPath -RepoRoot $repoRoot -TimeoutSec $repomixTimeoutSec
    if ($repomixRun.TimedOut) {
        # Adopt-or-retry (2026-09-11): a repomix that printed its completion
        # banner but never exited did the WORK -- adopt the bundle it wrote
        # rather than failing the round for a stuck EXIT. Anything else gets
        # exactly ONE retry, then the honest failure below.
        $adopted = Test-EraRepomixCompleted -PartialOutput $repomixRun.Output `
            -BundlePath $bundlePath -SinceUtc $repomixStartUtc
        if ($adopted) {
            Write-Host "[era] repomix timed out AFTER packing completed; adopting the bundle at '$bundlePath'."
            $repomixRun = @{ TimedOut = $false; Output = $repomixRun.Output; Error = $null; ExitCode = 0 }
        }
        else {
            Write-Host "[era] repomix timed out with no usable bundle; retrying once."
            $repomixStartUtc = [datetime]::UtcNow
            $repomixRun = Invoke-EraRepomix -ConfigPath $configPath -RepoRoot $repoRoot -TimeoutSec $repomixTimeoutSec
            if ($repomixRun.TimedOut -and (Test-EraRepomixCompleted -PartialOutput $repomixRun.Output `
                    -BundlePath $bundlePath -SinceUtc $repomixStartUtc)) {
                Write-Host "[era] repomix timed out AFTER packing completed on retry; adopting the bundle at '$bundlePath'."
                $repomixRun = @{ TimedOut = $false; Output = $repomixRun.Output; Error = $null; ExitCode = 0 }
            }
        }
    }
    if ($repomixRun.TimedOut) {
        $partialText = Get-EraTruncatedText -Text $repomixRun.Output -MaxChars 4000
        throw ("repomix timed out after ${repomixTimeoutSec}s (process tree killed)." +
            $(if ($partialText) { " Partial output:`n$partialText" } else { " No output was captured before the timeout." }))
    }
    if ($repomixRun.Error) { throw $repomixRun.Error }
    $repomixResult = $repomixRun.Output
    $repomixExitCode = $repomixRun.ExitCode
    if ($repomixExitCode -ne 0) {
        # A PERMISSION ABORT NEEDS ITS OWN MESSAGE (2026-09-01). repomix aborts the
        # WHOLE run on one unreadable directory -- measured against 1.12.0 with a
        # headful Chrome running: a locked <profile>/CertificateRevocation/<n>
        # killed the round at exit 1, and the raw repomix text gives no hint that
        # the fix is an ignore PATTERN rather than a permissions change.
        #
        # It cannot be fixed from the reviewed repo. repomix passes .repomixignore
        # to globby as `ignoreFiles` ('**/.repomixignore', fileSearch.js
        # getIgnoreFilePatterns, verified in 1.12.0), and globby must GLOB for
        # that file before it can read it -- so the locked directory is walked
        # while looking for the very file that would have excluded it. Only
        # globby's `ignore` (era's customPatterns, i.e.
        # Get-EraVendorIgnorePatterns) prunes traversal. A repo that added
        # .repomixignore to fix this kept crashing on the next round. A narrow
        # -IncludeFiles does not help either: the full-tree walk happens
        # regardless, hunting for ignore files.
        #
        # era cannot make globby skip unreadable directories -- that abort is
        # inside repomix's own catch. What it can do is stop the operator losing
        # an hour to the wrong theory.
        if ($repomixResult -match '(?i)PermissionError|Permission denied while scanning') {
            $hint = ''
            $reported = ''
            if ($repomixResult -match '(?im)path:\s*(.+)$') {
                $reported = $matches[1].Trim()
                $hint = "  reported path : $reported`n"
            }

            # A UNC / WSL-NATIVE REPO IS A DIFFERENT FAULT WITH THE SAME ERROR,
            # and the two need OPPOSITE fixes. era runs as WINDOWS pwsh (there is
            # no native Linux build on this box -- `pwsh` in WSL is a shim that
            # execs pwsh.exe), and a Windows process CANNOT hold a UNC path as
            # its working directory. Given `\wsl.localhost\...` it silently
            # falls back to C:\Windows, and repomix then scans THAT and aborts
            # on the first unreadable directory it meets.
            #
            # So `reported path : C:\Windows` on a repo that is not under a
            # drive letter is not a locked application at all -- nothing is
            # holding C:\Windows. Telling the operator to add an ignore pattern
            # sends them to fix a directory they never asked era to read.
            # Mapping a drive does not help either: PowerShell's ProviderPath
            # normalises `W:\...` back to the UNC form.
            #
            # Reported by a peer session on 2026-09-06, which measured it twice
            # and correctly identified the misdiagnosis before I did.
            $rootIsUnc = $repoRoot -match '^\\\\' -or $repoRoot -match '(?i)wsl\.localhost|wsl\$'
            if ($rootIsUnc -or $reported -match '(?i)^C:\\Windows\\?$') {
                # PRINT THE RECIPE, DO NOT RUN IT. era could stage these files
                # itself -- it knows the include set, and mktemp/copy/init/dispatch
                # is mechanical. It deliberately does not, and the reason is
                # PROVENANCE, not taste: Write-ReviewManifest records git_head,
                # git_branch and git_clean as the round's anchor. A staged copy is
                # a fresh `git init`, so the manifest would anchor the round to a
                # SHA THAT EXISTS NOWHERE, and every later citation of that round
                # would point at a commit nobody can resolve. era's dirty-tree gate
                # already refuses rather than stash for exactly this reason -- "the
                # round cannot be anchored to the range it will be cited as
                # covering" -- and auto-staging would break that same invariant on
                # every run instead of once.
                #
                # So the caller stages, and therefore owns what was reviewed and
                # what its provenance means. era's job here is to make that one
                # paste long, not to be clever. (Shape proposed by a peer session
                # 2026-09-06, which reached the same conclusion independently and
                # asked first.)
                $files = if ($IncludeFiles) { ($IncludeFiles -join ' ') } else { '<your-files>' }
                $incl  = if ($IncludeFiles) { ($IncludeFiles -join ',') } else { '<your-files>' }
                $slug  = if ($TopicSlug) { $TopicSlug } else { '<slug>' }
                $recipe =
                    "  recipe       : run these from the repo, then copy .external-reviews back if you want the artifacts kept:`n" +
                    "      S=`$(mktemp -d /mnt/c/Users/`$USER/AppData/Local/Temp/era-XXXXXX)`n" +
                    "      O=`$(git rev-parse --show-toplevel); H=`$(git rev-parse HEAD)`n" +
                    "      B=`$(git rev-parse --abbrev-ref HEAD); D=`$(git status --porcelain | wc -l)`n" +
                    "      cp --parents $files `"`$S/`" && cd `"`$S`" && git init -q`n" +
                    "      printf '.external-reviews/`nera-run.log`n.era-origin`n' > .gitignore  # else era's own output trips its dirty-tree gate on the next run`n" +
                    "      printf 'origin_repo: %s`norigin_head: %s`norigin_branch: %s`norigin_dirty: %s`n' " +
                    "`"`$O`" `"`$H`" `"`$B`" `"`$D`" > .era-origin`n" +
                    "      git add -A && git -c user.email=era@local -c user.name=era commit -qm `"stage from `$H`"`n" +
                    "      pwsh '$PSCommandPath' -TopicSlug $slug -IncludeFiles `"$incl`" -Force`n"
                Stop-EraWithError ("repomix could not scan the tree, and the repo root is not on a Windows drive.`n" +
                    $hint +
                    "  repo root    : $repoRoot`n" +
                    "  what happened: era runs as WINDOWS pwsh, and a Windows process cannot hold a UNC path as its working directory. " +
                    "It falls back to C:\Windows, so repomix scanned that instead of your repo and aborted on the first unreadable directory.`n" +
                    "  NOT the cause: a locked application, and NOT an ignore-pattern problem. Nothing is holding C:\Windows.`n" +
                    "  NOT a fix    : mapping a drive (net use W: \\wsl.localhost\Ubuntu). PowerShell normalises W:\... back to the UNC form.`n" +
                    "  the fix      : stage the files on a Windows drive and run era there. Verified 2026-09-06: the identical file that " +
                    "fails under /home passes every gate under /mnt/c.`n" +
                    $recipe +
                    "Nothing was dispatched and nothing was spent.")
            }

            Stop-EraWithError ("repomix could not scan the tree: a directory is locked or unreadable, and repomix aborts the whole run on it.`n" +
                $hint +
                "  usual cause  : a LIVE application holding its own data directory — a running Chrome/puppeteer profile is the common one.`n" +
                "  the fix      : add an ignore PATTERN to Get-EraVendorIgnorePatterns in workflow.ps1 (browser-profile dirs are already there).`n" +
                "  NOT the fix  : a .repomixignore in the reviewed repo. repomix hands that file to globby as an ignoreFile, so globby walks the " +
                "locked directory while searching for it. Only the ignore-pattern list prunes traversal. Narrowing -IncludeFiles does not help either.`n" +
                "  quickest unblock: close the application holding the directory, then re-run.`n" +
                "Nothing was dispatched and nothing was spent.")
        }
        # Truncate: this interpolated the entire capture, which was 16.9 MB on
        # the run that started collecting 72,378 files.
        throw ("repomix failed with exit code $repomixExitCode`:`n" + (Get-EraTruncatedText -Text $repomixResult -MaxChars 4000))
    }

    $tokenCount = 0
    # THE SAME FAIL-OPEN THIS RELEASE DELETED FROM TWO ADAPTERS, in the copy that
    # matters most. `catch {}` left this at 0, which skips the byte-based token
    # fallback below AND the warning that goes with it -- so the fix that made
    # the token gate fail CLOSED had a silent fail-OPEN fallback sitting under
    # it. Raised by the opus seat of the twin-sweep panel, which also pointed out
    # that "it is guarded upstream today" is exactly the argument this release
    # rejected for backends/agy.ps1.
    #
    # $null, not 0: "I could not measure it" and "it measured zero" are different
    # facts and only one of them may disarm a gate.
    $bundleBytesForEstimate = $null
    try { $bundleBytesForEstimate = [long](Get-Item -LiteralPath $bundlePath -ErrorAction Stop).Length }
    catch { Write-Host "[era] WARNING: could not size the bundle at '$bundlePath' ($($_.Exception.Message))." }
    $repomixText = $repomixResult
    if ($repomixText -match 'Total Tokens:\s*([0-9,]+)') {
        $tokenCount = [int]($matches[1] -replace ',', '')
    } elseif ($repomixText -match '([0-9,]+)\s*tokens') {
        $tokenCount = [int]($matches[1] -replace ',', '')
    }
    # FAIL CLOSED, not open. $tokenCount starts at 0 and is set only if one of the
    # two regexes matches repomix's stdout. It is the ONLY thing bounding the
    # token-limited seats (claude has LimitBytes=$null), so a repomix output-format
    # change silently disarms the gate for exactly the bundle it was built to
    # catch -- the 711,253-token round that returned "Prompt is too long".
    # Estimated from bytes so the gate still bites; 3.369 B/token is measured on a
    # real repomix XML bundle (2,396,233 B / 711,253 tok).
    if ($tokenCount -le 0 -and $null -ne $bundleBytesForEstimate -and $bundleBytesForEstimate -gt 0) {
        $tokenCount = [int][Math]::Ceiling($bundleBytesForEstimate / 3.369)
        Write-Host "[era] WARNING: could not parse a token count from repomix output; estimating $tokenCount tokens from $bundleBytesForEstimate bundle bytes (3.369 B/token, measured). Cost estimates and the delivery gate use this figure."
    }
    Write-Host "Bundle ready. Tokens: $tokenCount"

    # Validate the bundle actually contains files. repomix produces a structurally
    # valid XML even when no files matched (e.g. -IncludeFiles with paths outside
    # the repo root, or a typo in the glob) -- in that case the model receives
    # an empty <files> section and responds with "no files to review", wasting
    # the dispatch round. Count <file ... > opening tags (note trailing space to
    # avoid matching the outer <files> wrapper).
    $bundleContent = if (Test-Path -LiteralPath $bundlePath) { Get-Content -Raw -LiteralPath $bundlePath -ErrorAction SilentlyContinue } else { '' }
    $fileTagCount = ([regex]::Matches($bundleContent, '<file\s+[^>]*>')).Count
    # repomix's own scanner leaves a file out when its CONTENT looks like a key,
    # and exits 0. The round would then be recorded as covering a file no reviewer
    # saw. Say so by name, and keep it out of the manifest so the next round does
    # not take it for reviewed. repomix prints the list, which covers globs; the
    # second half catches a named file that is missing for any other reason.
    $bundledNow = @(Get-EraBundledPaths -BundleText "$bundleContent")
    $notBundled = @(@(Get-EraScannerDropped -RepomixOutput "$repomixResult") + @(@($effectiveInclude) + $affectedPaths |
        Where-Object { $_ -and $_ -notmatch '[*?]' } | ForEach-Object { ($_ -replace '\\', '/') -replace '^\./', '' } |
        Where-Object { $bundledNow -notcontains $_ -and (Test-Path -LiteralPath (Join-Path $repoRoot $_) -PathType Leaf) }) | Sort-Object -Unique)
    if ($notBundled.Count -gt 0) {
        Write-Host "[era] WARNING: $($notBundled.Count) file(s) are NOT in the bundle, so nobody reviews them this round: $($notBundled -join ', ')"
        Write-Host '[era]   The usual cause is repomix finding something that looks like a key inside the file. An ignore pattern can also do it.'
        if (@($bundledNow | Where-Object { $affectedPaths -notcontains $_ }).Count -eq 0) {
            Stop-EraWithError "None of the files to review could be bundled (see the warning above). Nothing was dispatched and nothing was spent."
        }
    }
    if ($fileTagCount -eq 0) {
        $includeHint = if ($IncludeFiles -and $IncludeFiles.Count -gt 0) {
            "`n`nYou passed -IncludeFiles: $($IncludeFiles -join ', ')`nrepomix only includes files INSIDE the repo root ($repoRoot). Absolute paths outside the repo, tilde-prefixed paths that didn't expand, and typo'd globs all silently produce an empty bundle.`n`nFix: use paths relative to '$repoRoot', or run `/era` from a directory whose repo root contains the files you want to bundle."
        } else {
            "`n`nNo -IncludeFiles was passed, so this is unusual. Check that the repo root ($repoRoot) actually contains files matching repomix's default globs, or pass -IncludeFiles explicitly."
        }
        Stop-EraWithError "Bundle is empty -- repomix matched 0 files.$includeHint"
    }

    # Staged files are bundled under their mirror path, so an allowed absolute
    # path has to be compared in that spelling.
    $allowedSecrets = @($AllowSecretFiles) + @($includeRewrites.Keys | Where-Object { $AllowSecretFiles -contains ($_ -replace '\\', '/') } |
        ForEach-Object { $includeRewrites[$_] })
    $bundledSecrets = @(Get-EraBundledSecretPaths -BundleText "$bundleContent" -Allowed $allowedSecrets)
    if ($bundledSecrets.Count -gt 0) {
        Remove-Item -LiteralPath $bundlePath -Force -ErrorAction SilentlyContinue
        Stop-EraWithError ("The bundle contained $($bundledSecrets.Count) file(s) that look like secrets: $($bundledSecrets -join ', '). " +
            "It was deleted. Narrow -IncludeFiles, or if the owner of the files agrees, pass -AllowSecretFiles with those exact paths. " +
            "Nothing was dispatched and nothing was spent.")
    }

    # Tell the reviewers too: the prompt says every file is included.
    if ($notBundled.Count -gt 0) {
        $affectedPaths = @($affectedPaths | Where-Object { $notBundled -notcontains $_ })
        $gapNote = "`n`n## Files missing from this bundle`n`nThese were requested but could not be included, even where the text above lists them: $(@($notBundled | ForEach-Object { '`' + $_ + '`' }) -join ', '). Do not report on their contents, and say in your review that they were not covered.`n"
        $at = $bundleContent.LastIndexOf('</instruction>', [System.StringComparison]::Ordinal)
        if ($at -ge 0) {
            Add-Content -LiteralPath $promptPath -Value $gapNote -Encoding utf8
            $bundleContent = $bundleContent.Insert($at, $gapNote)
            [System.IO.File]::WriteAllText($bundlePath, $bundleContent, [System.Text.UTF8Encoding]::new($false))
            if ($null -ne $bundleBytesForEstimate) { $bundleBytesForEstimate = [long](Get-Item -LiteralPath $bundlePath).Length }
        }
    }

    # FAIL CLOSED. This was `... else { 0 }`, and 0 is the value that makes EVERY
    # seat fit: it is the sole input to Get-EraBundleDeliveryPlan below and to
    # Write-ReviewMetadata -BundleBytes. The bundle demonstrably exists at this
    # point (the file-tag check above read it), so a failure here is a real read
    # error and must refuse rather than wave the whole panel through. Nothing has
    # been dispatched yet.
    $bundleBytes = if ($null -ne $bundleBytesForEstimate) { $bundleBytesForEstimate } else {
        try { [long](Get-Item -LiteralPath $bundlePath -ErrorAction Stop).Length }
        catch {
            Stop-EraWithError ("The bundle at '$bundlePath' was written and read, but its size cannot be measured ($($_.Exception.Message)).`n" +
                "Every per-seat delivery check is measured against that number, and a zero would report that the bundle FITS every channel -- " +
                "including the opencode attach cap, above which the bundle is silently truncated.`n" +
                "Nothing was dispatched and nothing was spent.")
        }
    }

    # --- Per-backend delivery preflight (2026-08-31) -------------------------
    # $bundleBytes was computed here and then never read. The one thing era knew
    # about the artifact it was about to upload, it threw away.
    #
    # Three consecutive 4-seat panels delivered 2 seats, for two independent
    # reasons that are the same defect: a bundle bigger than the seat's delivery
    # channel. opus's bundle is INLINED via stdin and 2,396,233 bytes came back
    # "Prompt is too long"; opencode ATTACHES via -f and silently truncates at
    # 51,200 bytes, above which the model is told to read the bundle from disk
    # instead (verified to 668,389 bytes; see backends/opencode.ps1).
    #
    # The only scale gate that existed measured PRE-BUNDLE SOURCE bytes against a
    # 10 MB ceiling — ~200x looser than the tightest channel era dispatches to —
    # and armed only when no -IncludeFiles was passed. All three failing rounds
    # were curated rounds, so it never even ran.
    #
    # Runs BEFORE the cost report and the cost prompt: a refusal here has spent
    # nothing, and exit 1 (Stop-EraWithError) is era's documented "preflight
    # refusal, re-runnable for free" code, as against exit 2 for a void round
    # that already cost money.
    $deliveryPlan = Get-EraBundleDeliveryPlan -ReviewerList $reviewerList `
        -Registry $registryHash -BundleBytes ([long]$bundleBytes) -BundleTokens $tokenCount
    foreach ($line in $deliveryPlan.Lines) { Write-Host $line }
    # Defined unconditionally: the agy-fallback delivery check below also reads it,
    # and an undefined variable there would silently mean "not forced".
    $bundleForce = $ForceBundleSize.IsPresent -or ($env:ERA_BUNDLE_FORCE -eq '1')
    if ($deliveryPlan.OverCount -gt 0) {
        $doomed = @($deliveryPlan.Seats | Where-Object { -not $_.Ok })
        $detail = ($doomed | ForEach-Object { "$($_.Preset) ($($_.Backend), $($_.Mode)): $($_.Reason) — $($_.Basis)" }) -join "; "
        if ($bundleForce) {
            # Loud, per seat, and it still says the seat is expected to fail —
            # so a degraded panel that follows reads as the predicted outcome it
            # is, rather than as bad luck.
            Write-Host "[era] WARNING: $($doomed.Count) of $(@($reviewerList).Count) reviewer(s) CANNOT receive this bundle, and -ForceBundleSize/ERA_BUNDLE_FORCE=1 is dispatching them anyway."
            foreach ($d in $doomed) {
                Write-Host "[era]   $($d.Preset): $($d.Reason). $($d.Basis). Expect this seat to fail or to review only part of the bundle."
            }
        }
        else {
            # WHY THE WHOLE ROUND, AND NOT JUST THE DOOMED SEATS.
            #
            # The plan already knows exactly which seats are fine, so era COULD
            # drop the ones that cannot carry the bundle and dispatch the rest --
            # a reviewer argued for precisely that, and pointed at era's own
            # position ~250 lines below, where a panel that loses a seat AT RUNTIME
            # proceeds with a warning rather than failing.
            #
            # It is deliberately not what happens, and the two cases are not the
            # same one. A runtime loss has already been paid for and cannot be
            # undone; continuing is the best outcome still available. A preflight
            # refusal has spent NOTHING, so the cheaper option is still open: the
            # caller can curate the bundle and get the panel they actually asked
            # for. Silently dispatching a smaller panel would spend money on a
            # different round from the requested one, and "3 of 4 reviewed this"
            # is a materially weaker result that the caller never agreed to.
            #
            # So the choice stays with the caller, and the message names all three
            # ways forward (curate / drop the seats / -ForceBundleSize). If this is
            # ever revisited, the thing to add is an explicit opt-in -- not a
            # change to the default, which would make a degraded panel the silent
            # outcome of a full-panel request.
            $tightest = if ($null -ne $deliveryPlan.TightestBytes) { "$('{0:N0}' -f [long]$deliveryPlan.TightestBytes) bytes" } else { 'n/a' }
            Stop-EraWithError ("Refusing this round: $($doomed.Count) of $(@($reviewerList).Count) requested reviewer(s) cannot receive a " +
                "$('{0:N0}' -f $bundleBytes)-byte / $('{0:N0}' -f $tokenCount)-token bundle. $detail. " +
                "The tightest byte limit across the selected panel is $tightest. " +
                "Curate the bundle with -IncludeFiles, drop the seats that cannot carry it, or pass -ForceBundleSize " +
                "(or ERA_BUNDLE_FORCE=1) to dispatch them anyway. Nothing was dispatched and nothing was spent — " +
                "-Force does NOT bypass this, it only skips the cost prompt.")
        }
    }
    # preset -> delivery mode, carried into the round summary and the metadata so
    # a future reader can tell WHY a seat failed without reading backend source.
    $deliveryModes = Get-EraDeliveryModeMap -Plan $deliveryPlan

    $perReviewerCosts = @{}
    $perReviewerCaps = @{}
    foreach ($r in $reviewerList) {
        $pricing = $registryHash[$r].pricing
        $estOutputTokens = [int][Math]::Min([Math]::Ceiling($tokenCount * 0.3), 50000)
        $perReviewerCosts[$r] = [Math]::Round(($tokenCount / 1000000.0) * $pricing.input_per_m + ($estOutputTokens / 1000000.0) * $pricing.output_per_m, 4)
        $perReviewerCaps[$r] = Get-PerReviewerCap -Pricing $pricing
    }
    $aggregateCost = ($perReviewerCosts.Values | Measure-Object -Sum).Sum
    # Report the estimate UNCONDITIONALLY. Invoke-CostPrompt below returns early
    # under -Force (and under any non-interactive host), so anything that only
    # happens inside it never happens in the way era is actually used.
    $costReport = Get-EraCostReport -ReviewerList $reviewerList -PerReviewerCosts $perReviewerCosts `
        -PerReviewerCaps $perReviewerCaps -AggregateCost $aggregateCost -AggregateCap 15.0
    foreach ($line in $costReport.Lines)    { Write-Host $line }
    foreach ($warn in $costReport.Warnings) { Write-Host $warn }

    $approvedList = Invoke-CostPrompt -ReviewerList $reviewerList -PerReviewerCosts $perReviewerCosts -PerReviewerCaps $perReviewerCaps -AggregateCost $aggregateCost -AggregateCap 15.0

    Write-ReviewManifest -ReviewDir $reviewDir -Round $round -TopicSlug $TopicSlug -PreviousRound $(if ($isFollowUp -and $diffResult) { $priorRound } else { $null }) -Files @($bundlePath, $promptPath) -SourceFiles $effectiveInclude -RepoRoot $repoRoot -GitState $eraGitState -IgnorePatterns (@($repomixIgnorePatterns) + $notBundled) -ReviewersRequested $reviewerList -AffectedFiles $affectedPaths

    Write-Host "Round $round. Reviewer(s): $($approvedList -join ', ')."

    # Say a staged anchor out loud. The manifest just written is the same
    # receipt -Command exposure reads; re-read it rather than recomputing.
    # Display-only and defensive: a receipt that cannot be read must never
    # break a dispatch.
    try {
        $stagedManifest = Get-Content -Raw -LiteralPath (Join-Path $reviewDir "round-$round-manifest.json") -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($stagedManifest.staged) {
            if ($stagedManifest.staged_from_resolvable -eq $false) {
                Write-Host "[era] staged round: origin $($stagedManifest.staged_from_head) NOT RESOLVABLE in $($stagedManifest.staged_from_repo) -- the staging was wrong or the origin has since been rewritten." -ForegroundColor Red
            } else {
                $dirtyNote = ''
                if ($stagedManifest.staged_from_dirty -and $stagedManifest.staged_from_dirty -ne '0') {
                    $dirtyNote = " (origin had $($stagedManifest.staged_from_dirty) uncommitted file(s) -- this round covers no reproducible range)"
                }
                Write-Host "[era] staged round: anchored to $($stagedManifest.staged_from_head) in $($stagedManifest.staged_from_repo)$dirtyNote"
            }
        }
    } catch {}

    # --- Default agy --model token (R2-C1 + R4-Gemini-C1; per-reviewer fix) ---
    # The default agy --model token is now resolved PER REVIEWER inside
    # Invoke-ReviewerDispatch from each reviewer's own agy_model_family/tier, so
    # a heterogeneous agy batch (e.g. gemini,gemini-pro-low) keeps distinct
    # --model tokens instead of collapsing to the first agy reviewer's model
    # (spec §4 Fix 1). We hand the dispatcher the _agy_model_map (hashtable form)
    # to do that lookup. An explicit -Model hint that resolved to an agy token
    # still wins via -AgyModelHint, so $resolvedAgyHint flows through unchanged.
    $agyModelMap = @{}
    if ($registry._agy_model_map) {
        $registry._agy_model_map.PSObject.Properties | ForEach-Object {
            $agyModelMap[$_.Name] = $_.Value
        }
    }

    # --- Nobody left to dispatch (2026-08-10) --------------------------------
    # Invoke-ReviewerDispatch declares [Parameter(Mandatory)][string[]]$ReviewerList,
    # and PowerShell refuses to bind an EMPTY array to a Mandatory parameter.
    # Measured: "Cannot bind argument to parameter 'ReviewerList' because it is
    # an empty array." So dropping every reviewer at the cost prompt threw a raw
    # binding error HERE -- upstream of the void gate below, where the honest
    # message and exit 2 live. That made Get-EraVoidRoundReport's
    # empty-Results branch dead code and handed the user a PowerShell stack and
    # exit 1 instead. Flagged as still-open across several rounds of the graded
    # panel; it only became load-bearing once the void gate started promising a
    # specific message for exactly this case.
    #
    # Same report and same exit code as any other void round -- a caller must not
    # be able to tell them apart by accident -- but with its own line making
    # clear this one was the user's own choice and cost nothing.
    #
    # $runSucceeded is deliberately left unset here too, so the finally block
    # keeps the repomix config as a receipt.
    if (@($approvedList).Count -eq 0) {
        $voidReport = Get-EraVoidRoundReport -ReviewDir $reviewDir -Round $round `
            -Results @{} -RequestedCount @($reviewerList).Count
        Write-Host "[era] ERROR: round $round produced no usable review."
        foreach ($line in $voidReport.Lines) { Write-Host $line }
        Write-Host "Artifacts kept in $reviewDir for diagnosis."
        $eraExitCode = 2
        exit 2
    }

    # --- Comment-stripped seat (2026-09-01) ----------------------------------
    # Built AFTER repomix, from the finished bundle, so the stripped copy is
    # byte-comparable to what every other seat sees. Line numbers are preserved by
    # Remove-EraBundleComments -- deleting comment lines would shift every line
    # after them and era now validates file:line citations against the bundle, so
    # a stripped seat would have all of its citations flagged as fabricated.
    $bundleOverrides = @{}
    if ($BlindSeat) {
        if ($approvedList -notcontains $BlindSeat) {
            Write-Host "[era] WARNING: -BlindSeat '$BlindSeat' is not in this round's reviewer list ($($approvedList -join ', ')); no seat will be blinded."
        } else {
            $blindPath = Join-Path $reviewDir "round-$round-bundle-blind.xml"
            $bundleOverrides[$BlindSeat] = Remove-EraBundleComments -BundlePath $bundlePath -OutputPath $blindPath
            Write-Host "[era] '$BlindSeat' reviews the comment-stripped bundle; the other seat(s) review the normal one."
        }
    }

    # --- ERA_PREFLIGHT_ONLY: everything except the spend -------------------
    # Build the bundle, run every gate (broad scope, dirty tree, delivery
    # ceilings, cost estimate, blind-seat strip) and then STOP, without
    # dispatching a single reviewer.
    #
    # WHY THIS EXISTS. tests/BroadScopeGate.Tests.ps1 and
    # tests/AutoDetect.Tests.ps1 fork a real era.ps1 to observe behaviour that
    # happens BEFORE dispatch -- a bad ceiling env var must not throw a raw cast
    # error, -AutoDetect must pick a subject. Several of those forks passed no
    # -IncludeFiles and no -Reviewer, so era did exactly what it is supposed to
    # do and dispatched the full default panel. Measured 2026-09-04: a suite run
    # spawned a real `opencode run` (traced from the process tree of the holder
    # of Global\era-opencode-run-mutex), which is why BroadScopeGate is the
    # second-slowest file at 216.78s, why `tests/README.md`'s "no network or live
    # backend spawning" was false, and why a full suite BLOCKED a concurrent real
    # round for 476s on that mutex.
    #
    # The gate under test sits at Test-EraBroadScopeAllowed, well after reviewer
    # validation, so pointing the tests at a bogus -Reviewer would exit before the
    # thing they exercise. A stop AFTER the gates is the only placement that keeps
    # the tests honest, and it is worth having on its own merits: it answers
    # "what would this round cost and would every seat fit?" for free.
    if ($PreflightOnly -or $env:ERA_PREFLIGHT_ONLY -eq '1') {
        $how = if ($PreflightOnly) { '-PreflightOnly' } else { 'ERA_PREFLIGHT_ONLY=1' }
        Write-Host "[era] $how -- bundle built and every gate passed; stopping BEFORE dispatch. Nothing was sent and nothing was spent."
        Write-Host "[era] Round $round artifacts are on disk under $reviewDir (bundle, prompt, manifest); no metadata is written because no reviewer ran."
        $runSucceeded = $true
        $eraExitCode = 0
        exit 0
    }

    $results = Invoke-ReviewerDispatch -ReviewerList $approvedList `
        -Registry $registryHash -BundlePath $bundlePath -PromptPath $promptPath `
        -ReviewDir $reviewDir -Round $round -AgyModelHint $resolvedAgyHint `
        -AgyModelMap $agyModelMap `
        -ModelOverrides $modelOverrides -ProviderOverrides $providerOverrides `
        -BundleOverrides $bundleOverrides `
        -BundleTokens $tokenCount -RepoRoot $repoRoot

    # --- Response contract (P1) ---------------------------------------------
    # Nothing verified that an answer matched the request: adapters check
    # non-empty text plus a finish reason, then return ExitCode=0, and
    # Copy-PrimaryResponseAlias promotes on ExitCode alone. A reviewer returned
    # zero of ten requested verdicts three times, each recorded as a success --
    # and the promoted file feeds Invoke-PromptTokenSubstitution into round N+1,
    # so a bad round poisons the next one.
    #
    # A failure is marked exactly the way opencode marks a bad agentic capture
    # (ExitCode=-1 + ContentOk=$false), so every existing consumer already does
    # the right thing: the alias skips it, the metadata writer records
    # content_ok=false, and the agy fallback below re-dispatches. The response
    # file stays on disk -- it is evidence, not garbage; only its promotion to
    # canonical is withheld.
    #
    # Runs BEFORE the fallback block so a contract failure can trigger it. It is
    # applied AGAIN after that block (see below) — otherwise the fallback's own
    # answer is never checked.
    # $contractRequired was captured from the finalized prompt BEFORE the
    # {{PREVIOUS_ROUND}} substitution -- see the comment at the capture site.
    # Do NOT re-read it from $promptPath here: by this point the file contains
    # the previous round's reviewer text, which would reopen the injection hole.
    if ($contractRequired.Count -gt 0) {
        Write-Host "[era] Response contract: $($contractRequired -join ', ')"
        $null = Assert-EraResponseContract -Results $results -Required $contractRequired
    }

    # --- Item #1 (v1.10): agy auto-fallback on capture failure ---
    # When an agy reviewer fails to produce a usable review (ExitCode != 0) even after
    # its in-adapter retry, re-dispatch to a non-agy fallback so a flaky default
    # reviewer doesn't yield an empty round. Triggers ONLY on an actual agy failure
    # (healthy runs are byte-identical). Disable with ERA_FALLBACK_PRESET=off
    # (ERA_AGY_FALLBACK=off still works as the legacy spelling).
    $fallbackOverride = Get-EraFallbackPresetOverride
    if ($fallbackOverride -ne 'off' -and $fallbackOverride -ne '0') {
        # Recoverable = a flaky agy capture (the original case) OR an HONEST
        # CAPTURE FAILURE on any backend: the call completed and what came back
        # was not a review. See Get-EraRecoverableFailures for the full list and
        # for why a free-text adapter exception (network, bad model id, auth) is
        # deliberately excluded.
        #
        # WIDENED 2026-08-10. The previous trigger was agy-or-'response-contract'.
        # Its stated intent was that "a REST or opencode reviewer that returned
        # off-contract output" should recover — but no shipped prompt carries an
        # era-require marker (the contract is deliberately opt-in), so
        # 'response-contract' never fires on a default run and the only live
        # trigger was backend -eq 'agy'. Every other honest failure spent the
        # round unrecovered, including case (b) of the 2026-08-09 void round:
        # deepseek-flash failed after reading the bundle and nothing re-dispatched.
        #
        # Still bounded to ONE fallback dispatch, still priced against the
        # per-reviewer cap below, and the fallback's own answer is still
        # contract-checked afterwards.
        $failedRecoverable = @(Get-EraRecoverableFailures -ReviewerList $approvedList `
            -Results $results -Registry $registryHash)
        # Recover only when the round would otherwise be EMPTY. UsableCount is
        # the artifact-grounded count from the void report, so "usable" means the
        # same thing here as it does at the gate that decides exit 2.
        #
        # WHY THIS CALL IS SAFE BEFORE Copy-PrimaryResponseAlias, whose docstring
        # says to call it AFTER (round-7 opus, finding 9 -- a real violation of a
        # documented invariant, with no current consequence, one refactor away
        # from having one):
        #
        # The invariant exists so that DEMOTED answers (*.rejected.md) are not
        # counted as usable. Every path that leaves an un-demoted file on disk
        # also carries ExitCode = -1 -- agy's 'agy-process-exit', a contract
        # failure via Assert-EraResponseContract -- and Test-EraReviewerArtifact
        # is gated on ExitCode -eq 0 inside Get-EraVoidRoundReport. So a
        # not-yet-demoted reject cannot reach UsableCount from here.
        #
        # That reasoning is load-bearing: if the ExitCode gate in
        # Get-EraVoidRoundReport is ever relaxed, this call site must move below
        # Copy-PrimaryResponseAlias.
        $usableSoFar = (Get-EraVoidRoundReport -ReviewDir $reviewDir -Round $round `
            -Results $results -RequestedCount @($reviewerList).Count).UsableCount
        # Dead-transport counts as a map (see Test-EraDeadTransportFallback):
        # the fourth code already strained per-code plumbing.
        $deadCodes = @('agy-stream-interrupted', 'opencode-no-output', 'agy-quota-exhausted', 'claude-no-output')
        $deadTransport = @{}
        foreach ($code in $deadCodes) {
            $deadTransport[$code] = @($failedRecoverable | Where-Object { $results[$_].Error -eq $code }).Count
        }
        $standardFire = Test-EraFallbackNeeded -RecoverableCount $failedRecoverable.Count -UsableCount $usableSoFar
        $streamFire = Test-EraDeadTransportFallback -DeadTransport $deadTransport -UsableCount $usableSoFar
        if (-not ($standardFire -or $streamFire)) {
            if ($failedRecoverable.Count -gt 0) {
                Write-Host ("[era] {0} reviewer(s) failed recoverably ({1}), but the round already has {2} usable review(s); skipping the fallback." -f `
                    $failedRecoverable.Count, ($failedRecoverable -join ', '), $usableSoFar)
            }
        }
        elseif ($failedRecoverable.Count -gt 0) {
            # Hydrate subscription keys so opencode/nvidia fallbacks register as available.
            Resolve-EraAuthJsonKeys -ApiKeyEnvs @($registryHash.Keys | ForEach-Object { $registryHash[$_].api_key_env })
            # Exclude the FULL requested list, not just the approved one. A
            # reviewer the user dropped at the cost prompt is absent from
            # $approvedList, so excluding only that list let the fallback
            # resurrect the very reviewer they had just declined to pay for.
            $fallbackExclude = @(@($reviewerList) + @($approvedList) | Sort-Object -Unique)
            $fallbackPreset = Resolve-EraAgyFallback -Registry $registryHash -Override $fallbackOverride -Exclude $fallbackExclude
            if ($fallbackPreset) {
                # Price it. The fallback used to be dispatched with no costing at
                # all: it never went through Invoke-CostPrompt, so it was an
                # unbudgeted full-bundle upload that no cap could stop. Named by
                # all three reviewers across rounds 2-4.
                $fbPricing = $registryHash[$fallbackPreset].pricing
                $fbEstOut  = [int][Math]::Min([Math]::Ceiling($tokenCount * 0.3), 50000)
                $fbCost    = [Math]::Round(($tokenCount / 1000000.0) * $fbPricing.input_per_m +
                                           ($fbEstOut / 1000000.0) * $fbPricing.output_per_m, 4)
                $fbCap     = Get-PerReviewerCap -Pricing $fbPricing
                if ($fbCost -gt $fbCap) {
                    # One argument, not three: Write-Host's -Object has
                    # ValueFromRemainingArguments, so `Write-Host (...) + "..."`
                    # printed a literal ' +' and a line break in the middle of
                    # the message a user sees when a fallback is refused on cost.
                    # Build the string first. `Write-Host (...) + "..."` printed a
                    # literal ' +' mid-message, because -Object has
                    # ValueFromRemainingArguments and took three positional args.
                    # Relying on -f binding tighter than + would work but is not
                    # worth making a reader verify.
                    $capMsg = "[era] Fallback '{0}' would cost ~`${1}, over its `${2} cap — skipping. " -f $fallbackPreset, $fbCost, $fbCap
                    Write-Host ($capMsg + "The round keeps its honest failure telemetry.")
                    $fallbackPreset = $null
                } else {
                    Write-Host ("[era] Fallback '{0}' estimated ~`${1} (cap `${2})." -f $fallbackPreset, $fbCost, $fbCap)
                }
            }
            if ($fallbackPreset) {
                # Name the actual cause per reviewer rather than guessing at a
                # single label -- the trigger set now spans several failure kinds.
                # In stream mode only the dead-transport seats are being
                # replaced (the standard gate owns the void round, and the two
                # gates are mutually exclusive), so name that subset.
                $replacing = if ($streamFire) { @($failedRecoverable | Where-Object { $deadCodes -contains $results[$_].Error } | Sort-Object -Unique) } else { $failedRecoverable }
                $why = @($replacing | ForEach-Object {
                    $e = if ($results[$_].Error) { $results[$_].Error } else { "exit $($results[$_].ExitCode)" }
                    "$_ ($e)"
                }) -join ', '
                if ($streamFire) {
                    Write-Host "[era] dead transport for $why; round already has $usableSoFar usable review(s) -> falling back to '$fallbackPreset' to keep the panel whole."
                } else {
                    Write-Host "[era] no usable review from $why -> falling back to '$fallbackPreset'."
                }
                # DELIVERY-CHECK THE FALLBACK (2026-08-31 panel, opus finding 2).
                # The plan ran once, over $reviewerList, before the cost prompt.
                # This re-dispatch was priced and contract-checked but never
                # delivery-checked -- and the standard mode fires only when EVERY
                # seat failed, plausibly BECAUSE of delivery, so the response to
                # a delivery failure was one more unchecked full-bundle upload
                # to a channel nobody had measured this bundle against. (Stream
                # mode fires with usable seats present, but the check is the
                # same: never send a bundle down a channel it cannot fit.)
                $fbPlan = Get-EraBundleDeliveryPlan -ReviewerList @($fallbackPreset) `
                    -Registry $registryHash -BundleBytes ([long]$bundleBytes) -BundleTokens $tokenCount
                if ($fbPlan.OverCount -gt 0 -and -not $bundleForce) {
                    $fbWhy = @($fbPlan.Seats | Where-Object { -not $_.Ok } | ForEach-Object { $_.Reason }) -join '; '
                    Write-Host "[era] SKIPPING the fallback: '$fallbackPreset' cannot receive this bundle either ($fbWhy). Re-sending it would spend again on a seat that cannot succeed. Curate the bundle, or pass -ForceBundleSize to try anyway."
                    $fallbackPreset = $null
                }
            }
            if ($fallbackPreset) {
                # RE-KEY, do not pass through. $bundleOverrides is keyed by preset
                # and $fallbackPreset is excluded from every seat in this round by
                # construction, so handing the map over unchanged (which is what
                # v2.7 did, calling it a fix) left the lookup with no key to find
                # and the blinded seat's replacement still reading the sighted
                # bundle. See Get-EraFallbackBundleOverrides.
                $fbOverride = Get-EraFallbackBundleOverrides -BundleOverrides $bundleOverrides `
                    -FallbackPreset $fallbackPreset -BlindSeat $BlindSeat -Replacing $replacing
                if ($fbOverride.Note) { Write-Host $fbOverride.Note }
                # Adopt it for the rest of the round so Write-ReviewMetadata
                # records the fallback seat's arm too. The round map is not read
                # for dispatch again after this point.
                $bundleOverrides = $fbOverride.Overrides
                # The fallback's delivery mode belongs in the round's telemetry
                # too. $deliveryModes is keyed by the ORIGINAL seats, so the
                # fallback's metadata row read delivery_mode = null -- unfulfilling
                # the stated principle ("a post-mortem can answer how the bundle
                # reached this seat from the round's own telemetry") for exactly
                # the seat that had already failed once. $fbPlan was computed
                # above; use it. Raised by the deepseek-flash seat of this
                # change's panel.
                foreach ($kv in (Get-EraDeliveryModeMap -Plan $fbPlan).GetEnumerator()) { $deliveryModes[$kv.Key] = $kv.Value }
                $fbResults = Invoke-ReviewerDispatch -ReviewerList @($fallbackPreset) `
                    -SuffixReviewerList @($approvedList + $fallbackPreset) `
                    -Registry $registryHash -BundlePath $bundlePath -PromptPath $promptPath `
                    -BundleOverrides $fbOverride.Overrides `
                    -ReviewDir $reviewDir -Round $round -AgyModelMap $agyModelMap `
                    -ModelOverrides $modelOverrides -ProviderOverrides $providerOverrides `
                    -BundleTokens $tokenCount -RepoRoot $repoRoot
                # Add the fallback under its OWN preset key (correct backend/pricing in
                # metadata); keep the failed agy entry for honest failure telemetry.
                foreach ($k in $fbResults.Keys) { $results[$k] = $fbResults[$k] }
                $approvedList = @($approvedList + $fallbackPreset)
            } else {
                $blocker = Get-EraFallbackBlocker -Registry $registryHash -Exclude $fallbackExclude
                Write-Host "[era] recoverable failure(s) ($($failedRecoverable -join ', ')) but no fallback reviewer is available; leaving the result as-is. To unlock one: $blocker."
            }
        }
    }

    # Re-apply the contract to anything the fallback just added. Measured
    # 2026-08-09: a failing agy reviewer triggered a re-dispatch to gemini-api,
    # and that fallback's answer went straight to round-1-response.md with
    # content_ok=true while missing the required token — the very failure this
    # feature exists to catch, inside the feature itself. Assert- is idempotent
    # (already-failed results are skipped), so this is free when nothing changed.
    if ($contractRequired.Count -gt 0) {
        $null = Assert-EraResponseContract -Results $results -Required $contractRequired
    }

    # Unified response alias (Fix 4 / R3-Gemini-C4): copy the FIRST SUCCESSFUL
    # reviewer's response to round-N-response.md UNCONDITIONALLY. The old
    # `if ($results['gemini'])` gate broke under the non-gemini default
    # (gemini-pro-low) since that key is null. Copy-PrimaryResponseAlias picks
    # the primary by preference order (gemini > *gemini* > first successful).
    Copy-PrimaryResponseAlias -ReviewDir $reviewDir -Round $round `
        -ReviewerList $approvedList -Results $results

    # Convergence: compute warnings + metadata enrichment
    # Filter on ExitCode, not ContentOk: only agy and opencode ever set that key,
    # so a REST-only run selected nothing. And no adapter sets ResponseChars at
    # all -- the length is computed later in the metadata writer -- so this was
    # always 0 and two of the three convergence signals could never fire.
    # A contract-failed reviewer is ExitCode=-1, so it is correctly excluded.
    $primaryResult = @($results.Values) | Where-Object { $_.ExitCode -eq 0 } | Select-Object -First 1
    $currentResponseChars = if ($primaryResult -and $primaryResult.Response) { $primaryResult.Response.Length } else { 0 }
    $convergenceWarnings = @(Test-ConvergenceDivergence -ReviewDir $reviewDir -Round $round -CurrentResponseChars $currentResponseChars)
    if ($slugWarning) { $convergenceWarnings = @($slugWarning) + $convergenceWarnings }
    foreach ($w in ($convergenceWarnings | Where-Object { $_ -and $_ -ne $slugWarning })) { Write-Host $w }

    $topicRoundCount = @(Get-ChildItem -LiteralPath $reviewDir -Filter 'round-*-metadata.json' -ErrorAction SilentlyContinue).Count + 1
    $bundleFileCount = 0
    $manifestPath = Join-Path $reviewDir "round-$round-manifest.json"
    if (Test-Path -LiteralPath $manifestPath) {
        try {
            $mf = Get-Content -Raw -LiteralPath $manifestPath | ConvertFrom-Json
            $bundleFileCount = @($mf.sources).Count + @($mf.affected_files | Where-Object { $_ }).Count
        } catch {}
    }

    # --- Backend health streaks (circuit breaker) ---------------------------
    # Fold this round's FINAL results (fallback seats included) into the
    # machine-scoped streak file: fatal seats increment their backend,
    # anything else resets it. Best-effort inside (telemetry never fails a
    # round); failures surface nowhere because there is nothing actionable --
    # the next round simply re-reads whatever persisted.
    Update-EraBackendHealth -Results $results -Registry $registryHash

    # --- Citation grounding (2026-09-01) -------------------------------------
    # A reviewer was measured citing line 5,891 of a 2,834-line file, twice, in
    # separate rounds. The bundle is on disk and line-numbered, so era can check
    # this instead of asking every reader to. Advisory: a bad citation does not
    # fail the round -- the finding it decorates was repeatedly real.
    # Runs BEFORE Write-ReviewMetadata, so the warnings reach the round's own
    # telemetry. It used to run after it, which made the only durable record of a
    # reviewer inventing line numbers a console line nobody keeps.
    #
    # A SEAT IS CHECKED AGAINST THE BUNDLE IT ACTUALLY READ, and against BOTH
    # coordinate frames.
    #
    # The per-seat part is HARDENING, not a live-defect fix, and saying otherwise
    # was the claim the v2.8.2 panel's opus seat took apart: Remove-EraBundleComments
    # emits exactly one output line per input line on every branch and keeps the
    # `  <n>:` prefix, so the blind and sighted bundles have IDENTICAL spans and
    # counts and no seat's classification changes today. It is correct to check a
    # seat against its own artifact, and it costs nothing; it is not currently
    # fixing anything, and a comment that implies otherwise is the shape this
    # repository keeps auditing itself for.
    #
    # A read-tool seat opens the bundle with its own Read tool,
    # which reports BUNDLE-ABSOLUTE line numbers rather than the per-file ones
    # printed inside it. Measured over 62 archived seat-responses: 83% of every citation
    # this checker has ever flagged was the second frame, pointing at the right
    # code -- and a further 12.9% of all citations sit where the two frames
    # OVERLAP and cannot be told apart at all. See Get-EraBundleFileSpans.
    $citationWarnings = @()
    $citCache = @{}
    foreach ($preset in (@($results.Keys) | Sort-Object)) {
        $rr = $results[$preset]
        if (-not $rr -or -not $rr.Response) { continue }
        $seatBundlePath = Get-EraSeatBundle -Preset $preset -BundleOverrides $bundleOverrides -BundlePath $bundlePath
        if (-not $citCache.ContainsKey($seatBundlePath)) {
            $citCache[$seatBundlePath] = @{
                Counts = Get-EraBundleLineCounts -BundlePath $seatBundlePath
                Spans  = Get-EraBundleFileSpans  -BundlePath $seatBundlePath
            }
        }
        $lc = $citCache[$seatBundlePath].Counts
        if ($lc.Count -eq 0) { continue }
        $cit = Test-EraResponseCitations -Response $rr.Response -LineCounts $lc -FileSpans $citCache[$seatBundlePath].Spans
        if ($cit.BundleCoordinate.Count -gt 0) {
            Write-Host "[era] NOTE: $preset cited BUNDLE line numbers rather than the file's own — resolvable, not invented."
            $citationWarnings += "$preset used bundle-absolute line numbers for $($cit.BundleCoordinate.Count) of $($cit.Checked) checkable citations (translated, not fabricated): $($cit.BundleCoordinate -join '; ')"
        }
        if ($cit.OutOfRange.Count -gt 0) {
            Write-Host "[era] WARNING: $preset cited line numbers that do not exist in the bundled files, in either coordinate frame."
            $citationWarnings += "$preset cited $($cit.OutOfRange.Count) of $($cit.Checked) checkable line numbers past the end of the named file: $($cit.OutOfRange -join '; ')"
        }
        foreach ($cl in $cit.Lines) { Write-Host $cl }
    }

    # --- Seat containment: the second half of the dirty-tree gate ------------
    # The gate above (search -AllowDirtyTree) reads the tree BEFORE dispatch and
    # never looks again, so era has a precondition and no postcondition. That
    # asymmetry only became visible once the seats were measured, 2026-09-05:
    #
    #   grep -n '\.WorkingDirectory' backends/*.ps1 workflow.ps1 runtimes/era.ps1
    #     -> no matches. ProcessStartInfo with an empty WorkingDirectory means
    #        the child inherits [Environment]::CurrentDirectory, and $repoRoot is
    #        derived from exactly that (see its assignment above). So every seat
    #        runs INSIDE the repo under review.
    #   backends/claude.ps1:150   --allow-dangerously-skip-permissions
    #   backends/agy.ps1:466      --dangerously-skip-permissions
    #   ~/.config/opencode/opencode.json -> edit/bash/external_directory = allow
    #
    # A live probe settled what that permits: `opencode run` in a scratch
    # directory ran bash, printed its cwd, and read a file that was in no bundle
    # -- with no era flag asking for any of it. backends/agy.ps1:369 records the
    # same thing from the other direction, that "review the code at <path>"
    # invited that seat "to go exploring the repository".
    #
    # So the containment is PROMPT TEXT. This does not add a boundary -- moving
    # the seats out of the repo is a larger change with its own design -- it
    # makes the existing boundary checkable, and it is the instrument that any
    # later boundary would have to be verified against.
    #
    # PLACED AFTER THE AGY FALLBACK, NOT AFTER THE PANEL. The tighter window --
    # snapshot the moment Invoke-ReviewerDispatch returns -- is the one this was
    # first written with, and it is wrong: the fallback block above dispatches a
    # SECOND live reviewer, so a check that closed before it would have reported
    # 'contained' for a seat it never watched. That is the failure this whole
    # function exists to refuse, reintroduced by its own call site. Everything
    # era itself writes between the two reads lands under .external-reviews,
    # which Compare-EraSeatContainment filters.
    $eraGitStateAfter = Get-EraGitState -RepoRoot $repoRoot
    $seatContainment  = Compare-EraSeatContainment -Before $eraGitState -After $eraGitStateAfter
    if ($seatContainment.Verdict -eq 'breached') {
        Write-Host "[era] WARNING: the working tree CHANGED while the reviewers were running." -ForegroundColor Yellow
        Write-Host "[era]   Seats run inside this repo with permissions bypassed; they are asked, not prevented, to leave it alone." -ForegroundColor Yellow
        if ($seatContainment.HeadMoved) {
            Write-Host "[era]   HEAD moved: $($seatContainment.BeforeHead) -> $($seatContainment.AfterHead)" -ForegroundColor Yellow
        }
        foreach ($p in $seatContainment.NewDirty) { Write-Host "[era]   changed: $p" -ForegroundColor Yellow }
        Write-Host "[era]   Recorded as seat_containment in round-$round-metadata.json. Inspect before trusting this round." -ForegroundColor Yellow
    } elseif ($seatContainment.Verdict -eq 'unmeasured') {
        Write-Host "[era] Seat containment: not checked ($($seatContainment.Reason))"
    }

    Write-ReviewMetadata -ReviewDir $reviewDir -Round $round -TopicSlug $TopicSlug `
        -Mode $Mode -Results $results -Registry $registryHash -BundleTokens $tokenCount `
        -ModelOverrides $modelOverrides -ConvergenceWarnings $convergenceWarnings `
        -CostWarnings $costReport.Warnings -CitationWarnings $citationWarnings -IncludeFilesList @($IncludeFiles) -BundleFileCount $bundleFileCount `
        -TopicRoundCount $topicRoundCount -DeliveryModes $deliveryModes -BundleBytes ([long]$bundleBytes) `
        -BundleOverrides $bundleOverrides -SeatContainment $seatContainment

    # --- Void-round gate (2026-08-10) ----------------------------------------
    # A round could burn the whole budget, write artifacts, and still exit 0
    # having produced NOTHING a caller can read. Measured 2026-08-09 on the
    # shipped three-model panel, all three void in one run: opus exceeded its
    # slice of the budget, deepseek-flash failed after reading the bundle, and
    # gemini-pro-high truncated at its output cap with its answer (the prompt,
    # echoed back) demoted to *.rejected.md. era exited 0. On a single-reviewer
    # dispatch that reads as "reviewed, no findings" when nothing was reviewed.
    #
    # Deliberately AFTER Write-ReviewMetadata: the round's telemetry and every
    # artifact must survive the non-zero exit so the failure can be diagnosed.
    #
    # Exit 2, NOT 1. Every exit 1 in this script is a preflight refusal that
    # spent nothing and can be re-run for free (Stop-EraWithError). A void round
    # already cost real money, so a caller must be able to tell the two apart
    # before deciding to retry. SKILL.md documents both.
    #
    # $runSucceeded is deliberately left unset so the finally block keeps the
    # repomix config as a receipt for the failed run.
    $voidReport = Get-EraVoidRoundReport -ReviewDir $reviewDir -Round $round `
        -Results $results -RequestedCount @($reviewerList).Count -DeliveryModes $deliveryModes
    if ($voidReport.IsVoid) {
        Write-Host "[era] ERROR: round $round produced no usable review."
        foreach ($line in $voidReport.Lines) { Write-Host $line }
        Write-Host "Artifacts kept in $reviewDir for diagnosis."
        $eraExitCode = 2
        exit 2
    }
    elseif ($voidReport.UsableCount -lt @($reviewerList).Count) {
        # A PARTIAL PANEL IS STILL A DEGRADED PANEL, AND IT USED TO BE SILENT.
        #
        # `IsVoid` only covers "every reviewer failed". A 4-model panel that
        # returns 3 exited 0 and printed nothing about the 4th, so the caller
        # read a degraded round as a healthy one -- and the whole argument for a
        # panel is that one member failing is survivable BECAUSE you still know
        # it happened. Same failure shape as the void round this sits next to,
        # one notch less severe.
        #
        # Exit code stays 0 on purpose: the round IS usable, and turning a
        # survivable degradation into a failure would make callers retry (and
        # re-spend) over a reviewer that is simply down. `Lines` already carries
        # a per-reviewer reason -- it was only ever printed on the void path.
        Write-Host ("[era] WARNING: only {0} of {1} requested reviewer(s) produced a usable review." -f $voidReport.UsableCount, @($reviewerList).Count)
        foreach ($line in $voidReport.Lines) { Write-Host $line }
        Write-Host "The round is usable, but it is a smaller panel than you asked for."
    }

    $summaryLine = Format-EraRoundSummary -Results $results -TokenCount $tokenCount
    if ($summaryLine) {
        Write-Host $summaryLine
    }
    # Additive round-health line (one line joining per-seat state, usable
    # count, and any fallback that ran). The assembled log lines above stay;
    # this joins them for scanners. A fallback counts as ran when its preset
    # key is present in the final results map.
    $fbRan = if ($fallbackPreset -and $results.ContainsKey($fallbackPreset)) { $fallbackPreset } else { $null }
    Write-Host (Format-EraRoundHealth -Results $results -ReviewerList @($reviewerList) -FallbackPreset $fbRan)

    # Reached only on a clean run. The finally block below keeps the repomix
    # config when this is not set, so a failed run leaves a receipt.
    $runSucceeded = $true
    $eraExitCode = 0

} finally {
    # Completion signal: one machine-readable receipt on EVERY exit path
    # (usable, void, preflight refusal, abort) so callers -- human or watcher
    # -- never poll a log to learn a round ended. Best-effort inside (a
    # receipt must never fail a round); with no review dir there is nowhere
    # to write, so early pre-round exits skip quietly.
    try {
        if ($reviewDir -and $round) {
            $eraSecs = ([datetime]::UtcNow - $eraStartUtc).TotalSeconds
            Write-EraCompletionReceipt -ReviewDir $reviewDir -Round $round -TopicSlug $TopicSlug `
                -Results $results -ExitCode $eraExitCode -DurationSec ([math]::Round($eraSecs, 1))
        }
    } catch { }
    try { Send-EraCompletionPing -Round $round -ExitCode $eraExitCode } catch { }
    # Clean up the round-claim file regardless of dispatch outcome. Previously
    # this delete lived inside the try block at the end, so if Invoke-ReviewerDispatch
    # or any earlier step threw, the claim file persisted and permanently
    # blocked that round number. The claim is per-process state -- once this
    # process is done with it (success or failure), it shouldn't be a tombstone
    # for future runs. Pro 4-7 validation finding.
    if ($claimPath -and (Test-Path -LiteralPath $claimPath)) { Remove-Item -LiteralPath $claimPath -Force -ErrorAction SilentlyContinue }
    # configPath may not be defined if we threw before it was assigned (e.g. in
    # Reserve-ReviewRound), so guard the removal.
    #
    # Deleted ONLY on success. era used to delete it either way (PowerShell
    # unwinds `exit` through `finally`), and the manifest that would replace it
    # is written only after repomix succeeds -- so a failed run left no bundle,
    # no manifest and no config, and nothing to diagnose from. The claim-file
    # delete above stays unconditional: that one really is per-process state.
    if ($runSucceeded) {
        if ($configPath -and (Test-Path -LiteralPath $configPath)) { Remove-Item -LiteralPath $configPath -Force -ErrorAction SilentlyContinue }
    } elseif ($configPath -and (Test-Path -LiteralPath $configPath)) {
        Write-Host "[era] Retained repomix config for diagnosis: $configPath"
    }
}
