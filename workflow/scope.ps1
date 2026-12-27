<#
.SYNOPSIS
    Module: scope -- what must never leave the machine (secret files), and what
    a code review must not leave out (unchanged files that use a changed name).
#>

# --- Secret files ----------------------------------------------------------
#
# repomix runs with useGitignore=false, so being git-ignored does not keep a file
# out of a bundle, and its content scanner only recognises known key shapes.
# Measured 2026-12-26 with planted fakes: a git-ignored creds.json was bundled,
# and so was a .env named in -IncludeFiles; only an AWS-shaped key was caught.

function Get-EraSecretIgnorePatterns {
    <#
    .SYNOPSIS
        Paths that hold credentials by convention, in repomix's own spelling.

    .DESCRIPTION
        One list, three uses: repomix's ignore list, the manifest/diff walks (via
        Get-EraIgnoreSets) and Test-EraSecretPath. Names only -- a key pasted into
        app.py is out of reach here. Code files (credentials.py) are left out on
        purpose: they are review subjects.

        Keep '!(...)' out of new patterns. repomix 1.19.0 reads '!(js)' as "does
        not START with js", so 'creds.!(py|js)' let creds.json into a bundle. The
        .env entry is safe from that only because '.env.sample2' is no secret.
    #>
    [CmdletBinding()]
    param()
    return @(
        '**/.env', '**/.env.!(example|sample|template|dist)', '**/*.env', '**/.envrc',
        '**/.npmrc', '**/.pypirc', '**/.netrc', '**/_netrc', '**/.pgpass',
        '**/.git-credentials', '**/.htpasswd',
        '**/creds.json', '**/creds.y*ml', '**/creds.toml', '**/creds.ini', '**/creds.txt',
        '**/credentials', '**/credentials.json', '**/credentials.y*ml',
        '**/credentials.toml', '**/credentials.ini', '**/credentials.txt',
        '**/secret.json', '**/secrets.json', '**/secrets.y*ml', '**/secrets.toml',
        '**/secrets.ini', '**/secrets.txt',
        '**/client_secret*.json', '**/service-account*.json', '**/service_account*.json',
        '**/auth.json', '**/token.json', '**/cookies.json', '**/cookies.txt', '**/storageState.json',
        '**/id_rsa', '**/id_dsa', '**/id_ecdsa', '**/id_ed25519',
        '**/*.pem', '**/*.key', '**/*.p12', '**/*.pfx', '**/*.ppk', '**/*.jks',
        '**/*.keystore', '**/*.kdbx', '**/*.tfstate',
        '**/.ssh/**', '**/.aws/**', '**/.gnupg/**', '**/.kube/**'
    )
}

function ConvertTo-EraLeafRegex {
    <#
    .SYNOPSIS
        A file-name glob ('*', '?' and '!(a|b)') as an anchored regex. $null when
        the glob uses anything else, so a caller can report it as unread.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Glob)
    $sb = [System.Text.StringBuilder]::new('^')
    $rest = $Glob
    while ($rest) {
        if ($rest -match '^!\(([\w.|-]+)\)') {
            $alts = ($matches[1] -split '\|' | ForEach-Object { [regex]::Escape($_) }) -join '|'
            [void]$sb.Append("(?!(?:$alts)$)[^/]*")
            $rest = $rest.Substring($matches[0].Length)
            continue
        }
        $c = $rest[0]
        if ('{}[]()!+@'.Contains($c)) { return $null }
        [void]$sb.Append($(if ($c -eq '*') { '[^/]*' } elseif ($c -eq '?') { '[^/]' } else { [regex]::Escape("$c") }))
        $rest = $rest.Substring(1)
    }
    return [regex]::new($sb.Append('$').ToString(), 'IgnoreCase, CultureInvariant')
}

function Test-EraSecretPath {
    <#
    .SYNOPSIS
        Does this path hold credentials by convention? Case-insensitive, and works
        on absolute paths too, so an out-of-repo file can be judged before staging.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Path)
    if ($null -eq $script:EraSecretSets) {
        $script:EraSecretSets = Get-EraIgnoreSets -IgnorePatterns (Get-EraSecretIgnorePatterns)
    }
    return (Test-EraPathIgnored -RelPath $Path -Sets $script:EraSecretSets)
}

function Get-EraBundledSecretPaths {
    <#
    .SYNOPSIS
        Secret-looking files that are in a finished bundle and were not allowed.
        Last check before dispatch: it reads what repomix DID, so a path the
        ignore list missed (a case variant, say) still stops the round.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$BundleText,
        [string[]]$Allowed = @()
    )
    # Anchored: bundled content is line-numbered, so only repomix's own tags
    # start a line. A test file quoting '<file path=".env">' must not match.
    return @([regex]::Matches($BundleText, '(?m)^<file path="([^"]+)"') |
        ForEach-Object { [System.Net.WebUtility]::HtmlDecode($_.Groups[1].Value) } |
        Where-Object { (Test-EraSecretPath -Path $_) -and ($Allowed -notcontains $_) } |
        Sort-Object -Unique)
}

# --- Affected files --------------------------------------------------------
#
# A reviewer sees only the bundle, so when a change breaks a caller nobody
# bundled, the best it can say is "outside callers might break". Measured
# 2026-12-26 on ten planted cross-file bugs, two runs each: 8/20 (opus) and 6/20
# (muse-ember) from the changed files alone, 20/20 each once the files using the
# changed names were added. The diff and a checklist alone changed nothing.
# See docs/assessments/2026-12-26-affected-files-ab.md.

$script:EraCodeGlobs = @('py','pyi','js','jsx','mjs','cjs','ts','tsx','vue','svelte','go','rs','java','kt','kts',
    'scala','c','h','cc','cpp','cxx','hpp','cs','rb','php','swift','ps1','psm1','sh','bash','sql','html') |
    ForEach-Object { "*.$_" }

$script:EraCommonWords = [System.Collections.Generic.HashSet[string]]::new([string[]]@(
    'abstract','append','args','array','async','await','bool','boolean','break','case','catch','class','config',
    'console','const','constructor','content','continue','count','data','datetime','debug','default','delete','dict',
    'elif','else','enum','error','event','except','exception','export','exports','extends','false','filter','final',
    'finally','float','foreach','format','from','func','function','global','implements','import','index','input',
    'instanceof','interface','isinstance','items','join','kwargs','lambda','length','list','logger','logging','message',
    'module','mutable','name','namespace','none','null','number','object','open','optional','options','output','override',
    'package','param','params','parse','path','print','private','process','promise','protected','public','push','raise',
    'range','readonly','replace','request','require','response','result','results','return','self','slice','split','static',
    'status','string','struct','super','switch','this','throw','time','tostring','true','type','typeof','undefined',
    'update','using','value','values','void','while','with','yield'), [System.StringComparer]::OrdinalIgnoreCase)

function Invoke-EraGitText {
    # git's stdout as lines, decoded as UTF-8. @() on any failure.
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string[]]$Arguments)
    $prev = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
        $out = @(& git -C $RepoRoot -c core.quotepath=off @Arguments 2>$null)
        if ($LASTEXITCODE -ne 0) { return @() }
        return $out
    } catch { return @() }
    finally { try { [Console]::OutputEncoding = $prev } catch { } }
}

function Get-EraChange {
    <#
    .SYNOPSIS
        The change under review, limited to the files the caller is sending.
    .DESCRIPTION
        -Base wins. Otherwise uncommitted edits to those files, and failing that
        the last commit. $null when neither touched them, which means era does not
        know what changed -- the caller says so rather than guessing.
    .OUTPUTS
        @{ Label; Files; Lines } or $null
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Files,
        [string]$Base
    )
    $ranges = if ($Base) { @(@{ Label = "since $Base"; Args = @($Base) }) }
              else { @(@{ Label = 'uncommitted changes'; Args = @('HEAD') },
                       @{ Label = 'last commit (HEAD~1..HEAD)'; Args = @('HEAD~1', 'HEAD') }) }
    $wanted = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Files), [System.StringComparer]::OrdinalIgnoreCase)
    foreach ($r in $ranges) {
        $changed = @(Invoke-EraGitText -RepoRoot $RepoRoot -Arguments (@('diff', '--name-only', '--no-renames') + $r.Args + @('--')) |
            Where-Object { $_ -and $wanted.Contains($_) })
        if ($changed.Count -eq 0) { continue }
        # Windows caps a command line at ~32K characters.
        $specs = [System.Collections.Generic.List[string]]::new(); $len = 0
        foreach ($f in $changed) {
            $len += $f.Length + 20
            if ($len -gt 20000) { break }
            $specs.Add(":(top,literal)$f")
        }
        $lines = @(Invoke-EraGitText -RepoRoot $RepoRoot -Arguments (
            @('diff', '--no-color', '--no-ext-diff', '--no-textconv', '--no-renames', '-U3') + $r.Args + @('--') + $specs))
        if ($lines.Count -gt 0) { return @{ Label = $r.Label; Files = $changed; Lines = $lines } }
    }
    return $null
}

function Get-EraChangedNames {
    <#
    .SYNOPSIS
        Identifiers a diff touches: names on changed lines, plus the functions and
        classes that enclose them. Pure.
    .DESCRIPTION
        The enclosing name matters when only a body changed: a function that now
        returns milliseconds breaks its callers without its own line changing.

        Existing callers can only depend on names that were there before, so a
        name that is on added lines alone is left out. One that was removed or
        redefined weighs 1. One that just sits on an edited line (mkdir, say)
        weighs 0.3 -- not 0, because "usage": x -> "usage": x * 100 looks the same.
    .OUTPUTS
        name -> weight
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$DiffLines)
    $defRe = [regex]'\b(?:def|function|class|func|fn|interface|struct|trait|enum|type)\s+([A-Za-z_][\w-]*)|^\s*(?:(?:public|private|protected|static|async|export|const|let|var)\s+)*([A-Za-z_]\w*)\s*(?:=\s*(?:async\s*)?\([^)]*\)\s*=>|\([^)]*\)\s*\{)'
    $defined = [System.Collections.Generic.HashSet[string]]::new()
    $removed = [System.Collections.Generic.Dictionary[string, int]]::new()
    $added   = [System.Collections.Generic.Dictionary[string, int]]::new()
    $inHeader = $true
    foreach ($line in $DiffLines) {
        if ($line.StartsWith('diff --git ')) { $inHeader = $true; continue }
        if ($line.StartsWith('@@')) {
            $inHeader = $false
            $ctx = $line -replace '^@@[^@]*@@', ''
        } elseif ($inHeader) { continue }
        elseif ($line -match '^[-+]') {
            $ctx = $line.Substring(1)
            $side = if ($line[0] -eq '-') { $removed } else { $added }
            # Prose is noise: drop comments, and strings that are not one bare word
            # (a bare word is usually a key, and a renamed key breaks its readers).
            $code = $ctx -replace '(^|\s)(#|//).*$', '' -replace '^\s*\*.*$', ''
            $code = [regex]::Replace($code, '''[^'']*''|"[^"]*"|`[^`]*`', { param($m) if ($m.Value -match '^.[\w-]+.$') { $m.Value } else { ' ' } })
            foreach ($m in [regex]::Matches($code, '[A-Za-z_]\w*(?:-[A-Za-z]\w*)*')) {
                foreach ($n in @(@($m.Value) + @($m.Value -split '-') | Select-Object -Unique)) {
                    if ($n.Length -ge 5) { $side[$n] = 1 + $(if ($side.ContainsKey($n)) { $side[$n] } else { 0 }) }
                }
            }
        } else { $ctx = $line }
        # A brand-new definition has no existing callers.
        if ($line.StartsWith('+')) { continue }
        foreach ($m in $defRe.Matches($ctx)) {
            [void]$defined.Add($(if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value }))
        }
    }
    $names = [System.Collections.Generic.Dictionary[string, double]]::new()
    foreach ($n in $defined) { if ($n.Length -ge 3) { $names[$n] = 1.0 } }
    foreach ($n in $removed.Keys) {
        if ($names.ContainsKey($n)) { continue }
        $names[$n] = if ($added.ContainsKey($n) -and $added[$n] -ge $removed[$n]) { 0.3 } else { 1.0 }
    }
    foreach ($n in @($names.Keys)) { if ($script:EraCommonWords.Contains($n)) { [void]$names.Remove($n) } }
    return $names
}

function Get-EraAffectedFiles {
    <#
    .SYNOPSIS
        Tracked files outside the bundle that use a changed name, rarest name
        first, within a file and byte budget.
    .DESCRIPTION
        A name found in more than -MaxSpread files says nothing about which of
        them matter, so it is ignored. Tests count half: they are worth sending,
        but not ahead of a caller that runs in production.
    .OUTPUTS
        @{ Files = @(@{ Path; Names }); Bytes; Dropped }
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][AllowNull()][System.Collections.Generic.Dictionary[string, double]]$Names,
        [AllowEmptyCollection()][string[]]$Exclude = @(),
        [string[]]$IgnorePatterns = @(),
        [int]$MaxFiles = 20,
        [long]$MaxBytes = 250000,
        [int]$MaxSpread = 15
    )
    $none = @{ Files = @(); Bytes = [long]0; Dropped = 0 }
    if (-not $Names -or $Names.Count -eq 0 -or $MaxBytes -le 0) { return $none }

    # One pass for every name: a git process per name is slow on a large repo.
    $patternFile = [System.IO.Path]::GetTempFileName()
    $hits = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.HashSet[string]]]::new()
    try {
        [System.IO.File]::WriteAllText($patternFile, (@($Names.Keys) -join "`n") + "`n")
        $found = Invoke-EraGitText -RepoRoot $RepoRoot -Arguments (
            @('grep', '--no-color', '-I', '-o', '-w', '-F', '-f', $patternFile, '--') + $script:EraCodeGlobs)
        foreach ($h in $found) {
            $i = $h.LastIndexOf(':')
            if ($i -lt 1) { continue }
            $word = $h.Substring($i + 1)
            if (-not $hits.ContainsKey($word)) { $hits[$word] = [System.Collections.Generic.HashSet[string]]::new() }
            [void]$hits[$word].Add($h.Substring(0, $i))
        }
    } finally { Remove-Item -LiteralPath $patternFile -Force -ErrorAction SilentlyContinue }

    $skip = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Exclude), [System.StringComparer]::OrdinalIgnoreCase)
    $sets = Get-EraIgnoreSets -IgnorePatterns $IgnorePatterns
    $score = @{}; $why = @{}
    foreach ($word in $hits.Keys) {
        $files = @($hits[$word] | Where-Object { -not $skip.Contains($_) })
        if ($files.Count -eq 0 -or $files.Count -gt $MaxSpread) { continue }
        foreach ($f in $files) {
            if (-not $score.ContainsKey($f)) { $score[$f] = 0.0; $why[$f] = [System.Collections.Generic.List[string]]::new() }
            $score[$f] += $Names[$word] / $files.Count
            $why[$f].Add($word)
        }
    }
    foreach ($f in @($score.Keys)) { if ($f -match '(?i)(^|/)(tests?|specs?|__tests__)/|[._-](test|spec|tests)\.|(^|/)test_') { $score[$f] *= 0.5 } }

    $picked = [System.Collections.Generic.List[hashtable]]::new(); $bytes = [long]0; $dropped = 0
    foreach ($f in @($score.Keys | Sort-Object @{ Expression = { $score[$_] }; Descending = $true }, @{ Expression = { $_ } })) {
        # Glob characters would make repomix read the path as a pattern.
        if ($f -match '[*?\[\]{}()!,]' -or $f -match '\.min\.' -or (Test-EraPathIgnored -RelPath $f -Sets $sets)) { continue }
        $item = Get-Item -LiteralPath (Join-Path $RepoRoot $f) -ErrorAction SilentlyContinue
        if (-not $item) { continue }
        if ($picked.Count -ge $MaxFiles -or ($bytes + $item.Length) -gt $MaxBytes) { $dropped++; continue }
        $picked.Add(@{ Path = $f; Names = @($why[$f] | Sort-Object { -$Names[$_] / $hits[$_].Count }, { $_ } | Select-Object -First 5) })
        $bytes += $item.Length
    }
    return @{ Files = $picked.ToArray(); Bytes = $bytes; Dropped = $dropped }
}

function Hide-EraDiffSecrets {
    <#
    .SYNOPSIS
        Mask credential-looking values in diff lines. Pure.
    .DESCRIPTION
        A diff also carries REMOVED lines. The commit that deletes a hardcoded key
        would otherwise send that key, which the file on disk no longer holds.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Lines)
    $named = [regex]'(?i)((?:api[_-]?key|secret|token|passw(?:or)?d|credential|private[_-]?key|bearer|authorization)[\w-]*["'']?\s*(?:[:=]>?|\s)\s*["''](?:Bearer |Basic )?)([^"''\s]{8,})'
    $random = [regex]'(?<![\w/+-])(?=[\w+/=-]*[A-Z])(?=[\w+/=-]*[a-z])(?=[\w+/=-]*\d)[\w+/=-]{28,}'
    return @($Lines | ForEach-Object {
        $random.Replace($named.Replace($_, '$1[hidden by era]'), '[hidden by era]')
    })
}

function Format-EraAffectedSection {
    <#
    .SYNOPSIS
        The prompt section that tells a reviewer what changed and which bundled
        files are there only because they use a changed name.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Change,
        [Parameter(Mandatory)][hashtable]$Affected,
        [int]$MaxDiffChars = 40000
    )
    $list = @($Affected.Files | ForEach-Object {
        $names = @($_.Names | ForEach-Object { '`' + $_ + '`' }) -join ', '
        '- `{0}` uses {1}' -f $_.Path, $names
    })
    $diff = (Hide-EraDiffSecrets -Lines $Change.Lines) -join "`n"
    $cut = ''
    if ($diff.Length -gt $MaxDiffChars) {
        $cut = "`n(The diff is cut at $MaxDiffChars characters of $($diff.Length). The changed files are complete in the bundle.)"
        $diff = $diff.Substring(0, $MaxDiffChars)
    }
    $omitted = if ($Affected.Dropped -gt 0) { "`n$($Affected.Dropped) more file(s) use these names but did not fit. Do not assume there are no other callers." } else { '' }
    $fence = '`' * 4
    return @"

---

## Unchanged files that use what changed

These files are in the bundle although the change does not touch them:

$($list -join "`n")
$omitted

For every function, field, key or return value whose name, type, unit or meaning changed, check each use of it in these files. Report the uses that break as findings of this review, and cite both places. Do not review the rest of these files.

The change under review ($($Change.Label)):

${fence}diff
$diff
${fence}$cut
"@
}
