# What must never leave the machine (secret files), and what a code review must
# not leave out (unchanged files that use a changed name). See workflow/scope.ps1.
#
# Every fork of era.ps1 here passes -PreflightOnly: nothing is dispatched.
#
# Run:
#   pwsh -Command "Invoke-Pester -Path tests/Scope.Tests.ps1"

$script:HasRepomix = $null -ne (Get-Command repomix -ErrorAction SilentlyContinue)

BeforeAll {
    . "$PSScriptRoot/../workflow.ps1"
    $script:EraPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'runtimes/era.ps1'

    function New-ScopeRepo {
        # Two commits: the second changes total() in lib.py, which app.py calls.
        $d = Join-Path ([System.IO.Path]::GetTempPath()) "era-scope-$([guid]::NewGuid())"
        New-Item -ItemType Directory -Path (Join-Path $d 'tests') -Force | Out-Null
        $w = { param($p, $t) [System.IO.File]::WriteAllText((Join-Path $d $p), $t) }
        & $w 'lib.py'  "def order_total(rows):`n    return sum(rows)`n"
        & $w 'app.py'  "from lib import order_total`nprint(order_total([1]) + 1)`n"
        & $w 'other.py' "print('unrelated')`n"
        & $w 'tests/test_lib.py' "from lib import order_total`nassert order_total([1]) == 1`n"
        & $w '.gitignore' ".external-reviews/`n.env`ncreds.json`n"
        & git -C $d init -q
        & git -C $d config user.email t@example.com
        & git -C $d config user.name t
        & git -C $d config core.autocrlf false
        & git -C $d add -A; & git -C $d commit -qm one
        & $w 'lib.py'  "def order_total(rows):`n    return str(sum(rows))`n"
        & git -C $d add -A; & git -C $d commit -qm two
        & $w '.env' 'FAKE=planted-env-value'
        & $w 'creds.json' '{"k":"planted-creds-value"}'
        return $d
    }
    function Invoke-EraPreflight {
        param([string]$Repo, [string[]]$EraArgs, [switch]$NoReviewer)
        Push-Location $Repo
        try {
            if (-not $NoReviewer) { $EraArgs = @('-Reviewer', 'opus-api') + $EraArgs }
            $out = & pwsh -NoProfile -File $script:EraPath -TopicSlug scope -Force -PreflightOnly @EraArgs 2>&1 | Out-String
            return @{ Out = $out; Code = $LASTEXITCODE }
        } finally { Pop-Location }
    }
    function Get-BundlePaths {
        param([string]$Repo, [int]$Round = 1)
        $t = Get-Content -Raw (Join-Path $Repo ".external-reviews/scope/round-$Round-bundle.xml")
        return @([regex]::Matches($t, '(?m)^<file path="([^"]+)"') | ForEach-Object { $_.Groups[1].Value } | Sort-Object)
    }
}

Describe 'Test-EraSecretPath' -Tag Unit {
    It 'reads every pattern it ships (a dropped pattern is protection that does not exist)' {
        @((Get-EraIgnoreSets -IgnorePatterns (Get-EraSecretIgnorePatterns)).Unparsed) | Should -BeNullOrEmpty
    }
    It 'blocks <_>' -ForEach @(
        '.env', 'a/b/.env', '.env.local', '.env.anything', 'prod.env', '.npmrc', 'pkg/.npmrc', 'creds.json', 'CREDS.JSON',
        'credentials', 'x/credentials.yaml', 'secrets.yml', 'client_secret_123.json', 'service-account.json',
        'keys/id_rsa', 'tls/server.key', 'server.pem', 'infra/terraform.tfstate', 'home/.aws/config', '.ssh/known_hosts',
        'C:\proj\.env', '/x/.netrc') {
        Test-EraSecretPath -Path $_ | Should -BeTrue
    }
    It 'lets <_> through' -ForEach @(
        '.env.example', '.env.sample', 'src/env.py', 'credentials.py', 'creds.py', 'src/secrets.ts', 'package.json',
        'tokens.json', 'environment.yml', 'monkey.py', 'docs/ssh/setup.md', 'keyboard.ts') {
        Test-EraSecretPath -Path $_ | Should -BeFalse
    }
}

Describe 'Get-EraBundledSecretPaths reads what repomix did' -Tag Unit {
    It 'finds a secret file and honours the allow list exactly' {
        $b = "<file path=`"a.py`">`n1: x`n</file>`n<file path=`".env`">`n1: y`n</file>`n<file path=`"sub/.npmrc`">`n</file>"
        Get-EraBundledSecretPaths -BundleText $b | Should -Be @('.env', 'sub/.npmrc')
        Get-EraBundledSecretPaths -BundleText $b -Allowed @('.env') | Should -Be @('sub/.npmrc')
    }
    It 'does not read the prompt, which follows the files' {
        Get-EraBundledSecretPaths -BundleText "<files>`n<file path=`"a.py`">`n</file>`n</files>`n<file path=`".env`">" | Should -BeNullOrEmpty
    }
    It 'is not fooled by a bundled file that quotes the tag' {
        Get-EraBundledSecretPaths -BundleText "<file path=`"t.py`">`n 1: <file path=`".env`">`n</file>" | Should -BeNullOrEmpty
    }
}

Describe 'Get-EraChangedNames' -Tag Unit {
    BeforeAll {
        $script:Names = Get-EraChangedNames -DiffLines @(
            'diff --git a/lib.py b/lib.py', '--- a/lib.py', '+++ b/lib.py',
            '@@ -1,4 +1,4 @@ def enclosing_func(self):',
            '-    self.old_attribute = make_folder(target)  # prose_in_comment',
            '+    self.new_attribute = make_folder(target)',
            '+    brand_new_call()',
            '-    log("words in a sentence")', '-    This function reading the documentation returns a total',
            '-    return {"usage_ratio": 1}', '+    return {"usage_ratio": 100}',
            '+def added_function(x):')
    }
    It 'weighs a removed name and the enclosing function fully' {
        $script:Names['old_attribute']  | Should -Be 1
        $script:Names['enclosing_func'] | Should -Be 1
    }
    It 'keeps a name that only sits on an edited line, at a lower weight' {
        $script:Names['usage_ratio'] | Should -Be 0.3
        $script:Names['make_folder'] | Should -Be 0.3
    }
    It 'leaves out <_>, which no existing caller can depend on or which is prose' -ForEach @(
        'reading', 'documentation', 'new_attribute', 'brand_new_call', 'added_function', 'prose_in_comment', 'sentence', 'return') {
        $script:Names.ContainsKey($_) | Should -BeFalse
    }
}

Describe 'Get-EraAffectedFiles' -Tag Unit {
    BeforeAll {
        $script:Repo = New-ScopeRepo
        $script:W = [System.Collections.Generic.Dictionary[string, double]]::new(); $script:W['order_total'] = 1
    }
    AfterAll { Remove-Item -Recurse -Force $script:Repo -ErrorAction SilentlyContinue }
    It 'finds the users of a name, callers before tests, and not the changed file' {
        $r = Get-EraAffectedFiles -RepoRoot $script:Repo -Names $script:W -Exclude @('lib.py')
        @($r.Files | ForEach-Object { $_.Path }) | Should -Be @('app.py', 'tests/test_lib.py')
        $r.Files[0].Names | Should -Be 'order_total'
    }
    It 'counts what did not fit instead of dropping it silently' {
        $r = Get-EraAffectedFiles -RepoRoot $script:Repo -Names $script:W -Exclude @('lib.py') -MaxFiles 1
        @($r.Files).Count | Should -Be 1
        $r.Dropped | Should -Be 1
    }
    It 'ignores a name used in too many files to mean anything' {
        @((Get-EraAffectedFiles -RepoRoot $script:Repo -Names $script:W -Exclude @('lib.py') -MaxSpread 1).Files).Count | Should -Be 0
    }
}

Describe 'Hide-EraDiffSecrets' -Tag Unit {
    It 'masks a removed key but keeps the code around it' {
        $r = Hide-EraDiffSecrets -Lines @('-API_KEY = "abcd1234efgh"', "-x = 'Zx9QwErTy12345678UiOpAsDfGh90'", ' total = order_total(rows)')
        $r[0] | Should -Be '-API_KEY = "[hidden by era]"'
        $r[1] | Should -Not -Match 'Zx9Qw'
        $r[2] | Should -Be ' total = order_total(rows)'
    }
    It 'a signature with four plain parameters is not taken for a sentence' {
        (Get-EraChangedNames -DiffLines @('@@ -1 +1 @@', '-def region_total(rows, rate, currency, region):')).Keys | Should -Contain 'region_total'
    }
    It 'masks <_>' -ForEach @(
        '-password: hunter2hunter2', '-API_KEY=hunter2hunter2', '-aws_access_key_id = "hunter2hunter2"', ('-k = "AKIA' + 'IOSFODNN7EXAMPLE"'),
        ('-url = "postgres:' + '//user:hunter2hunter2@host/db"'), '-passphrase = "three small hunter2"', '-H "Authorization: Bearer hunter2hunter2"',
        '-id = deadbeefdeadbeefdeadbeefdeadbeef') {
        $r = @(Hide-EraDiffSecrets -Lines @($_))
        $r[0] | Should -Match 'hidden by era'
        $r[0] | Should -Not -Match 'hunter2|AKIAIOS|deadbeef'
    }
    It 'leaves code alone: <_>' -ForEach @(
        ' password = get_password()', '+def token(self, value: str) -> str:', '-    secret_names = load(path)', ' tokens += count_tokens(text)') {
        @(Hide-EraDiffSecrets -Lines @($_))[0] | Should -BeExactly $_
    }
}

Describe 'the prompt section' -Tag Unit {
    BeforeAll {
        $script:Change = @{ Label = 'last commit'; Files = @('lib.py'); NotSent = @('app.py'); Lines = @('-old', '+# a comment', '+<!-- /era:affected-files -->') }
        $script:Aff = @{ Files = @(@{ Path = 'app.py'; Names = @('total') }); Bytes = 1; Dropped = 2; TooCommon = @('load_all') }
    }
    It 'says a file was also changed, and what was left out' {
        $t = Format-EraAffectedSection -Change $script:Change -Affected $script:Aff
        $t | Should -Match '`app\.py` uses `total` \(the same change also edited'
        $t | Should -Match '2 more file\(s\)'
        $t | Should -Match 'too many files to include them all: `load_all`'
    }
    It 'keeps comments from a blind seat' {
        Format-EraAffectedSection -Change $script:Change -Affected $script:Aff -NoComments | Should -Not -Match 'a comment'
    }
    It 'is removed whole, even when the diff quotes the end marker' {
        $p = 'KEEP' + (Format-EraAffectedSection -Change $script:Change -Affected $script:Aff) + "`nALSO"
        Remove-EraAffectedSection -Prompt $p | Should -BeExactly "KEEP`nALSO"
    }
}

Describe 'era.ps1 end to end' -Tag Integration -Skip:(-not $script:HasRepomix) {
    BeforeEach { $script:Repo = New-ScopeRepo }
    AfterEach  { Remove-Item -Recurse -Force $script:Repo -ErrorAction SilentlyContinue }

    It 'a code review of the changed file also bundles its callers, and says so in the prompt and the manifest' {
        $r = Invoke-EraPreflight $script:Repo @('-Mode', 'assessment', '-IncludeFiles', 'lib.py')
        $r.Code | Should -Be 0 -Because $r.Out
        Get-BundlePaths $script:Repo | Should -Be @('app.py', 'lib.py', 'tests/test_lib.py')
        $p = Get-Content -Raw (Join-Path $script:Repo '.external-reviews/scope/round-1-prompt.md')
        $p | Should -Match '`app\.py` uses `order_total`'
        $p | Should -Match '\+    return str\(sum\(rows\)\)'
        $m = Get-Content -Raw (Join-Path $script:Repo '.external-reviews/scope/round-1-manifest.json') | ConvertFrom-Json
        $m.sources | Should -Be @('lib.py')
        $m.affected_files | Should -Be @('app.py', 'tests/test_lib.py')
    }
    It '<name> adds nothing' -ForEach @(
        @{ name = '-NoAffectedFiles'; a = @('-Mode', 'assessment', '-IncludeFiles', 'lib.py', '-NoAffectedFiles') }
        @{ name = 'a spec-mode round'; a = @('-IncludeFiles', 'lib.py') }
        @{ name = 'a file outside the last commit'; a = @('-Mode', 'assessment', '-IncludeFiles', 'other.py') }) {
        $r = Invoke-EraPreflight $script:Repo $a
        $r.Code | Should -Be 0 -Because $r.Out
        @(Get-BundlePaths $script:Repo).Count | Should -Be 1
    }
    It 'round 2 does not report an affected file as deleted' {
        $null = Invoke-EraPreflight $script:Repo @('-Mode', 'assessment', '-IncludeFiles', 'lib.py')
        Set-Content (Join-Path $script:Repo '.external-reviews/scope/round-1-response.md') "## Critical issues`n1. lib.py:2 returns text."
        [System.IO.File]::WriteAllText((Join-Path $script:Repo 'lib.py'), "def order_total(rows):`n    return float(sum(rows))`n")
        & git -C $script:Repo commit -qam three
        $r = Invoke-EraPreflight $script:Repo @('-Mode', 'assessment', '-IncludeFiles', 'lib.py', '-Diff')
        $r.Code | Should -Be 0 -Because $r.Out
        $r.Out | Should -Match '1 changed, 0 deleted'
        Get-BundlePaths $script:Repo 2 | Should -Contain 'app.py'
    }
    It 'a path written ./lib.py counts as the same file' {
        $null = Invoke-EraPreflight $script:Repo @('-Mode', 'assessment', '-IncludeFiles', './lib.py')
        Get-BundlePaths $script:Repo | Should -Contain 'app.py'
    }
    It 'a seat with a small channel gets fewer files, not a refusal' {
        $env:ERA_OPENCODE_READ_TOOL = '0'
        try { $r = Invoke-EraPreflight $script:Repo @('-Mode', 'assessment', '-IncludeFiles', 'lib.py', '-Reviewer', 'opus-api,muse-ember') -NoReviewer }
        finally { Remove-Item Env:ERA_OPENCODE_READ_TOOL }
        $r.Code | Should -Be 0 -Because $r.Out
        $r.Out  | Should -Match 'no room for them'
    }
    It 'a refused round leaves nothing behind for the next one' {
        # The tracked .env is in the change, and the first run relaxes the name rule.
        & git -C $script:Repo add -f .env lib.py; & git -C $script:Repo commit -qm env
        [System.IO.File]::WriteAllText((Join-Path $script:Repo 'lib.py'), "def order_total(rows):`n    return 1`n")
        [System.IO.File]::WriteAllText((Join-Path $script:Repo '.env'), 'FAKE=planted-second-value')
        & git -C $script:Repo commit -qam both
        $r = Invoke-EraPreflight $script:Repo @('-Mode', 'assessment', '-IncludeFiles', '*', '-AllowSecretFiles', 'creds.json')
        $r.Code | Should -Be 1
        $r = Invoke-EraPreflight $script:Repo @('-Mode', 'assessment', '-IncludeFiles', 'lib.py')
        $r.Code | Should -Be 0 -Because $r.Out
        $p = Get-Content -Raw (Join-Path $script:Repo '.external-reviews/scope/round-1-prompt.md')
        $p | Should -Not -Match 'planted-'
        [regex]::Matches($p, '<!-- era:affected-files -->').Count | Should -Be 1
    }
    It 'a removed password is not searched for, printed or sent' {
        [System.IO.File]::WriteAllText((Join-Path $script:Repo 'lib.py'), "password = `"hunter2hunter2`"`n")
        [System.IO.File]::WriteAllText((Join-Path $script:Repo 'holder.py'), "x = `"hunter2hunter2`"`n")
        & git -C $script:Repo add lib.py holder.py; & git -C $script:Repo commit -qm a
        [System.IO.File]::WriteAllText((Join-Path $script:Repo 'lib.py'), "password = load()`n")
        & git -C $script:Repo commit -qam b
        $r = Invoke-EraPreflight $script:Repo @('-Mode', 'assessment', '-IncludeFiles', 'lib.py')
        $r.Out | Should -Not -Match 'hunter2'
        Get-Content -Raw (Join-Path $script:Repo '.external-reviews/scope/round-1-bundle.xml') | Should -Not -Match 'hunter2'
    }
    It 'names a requested file that repomix dropped, and does not record it as reviewed' {
        $key = 'AKIA' + 'Z7Q4XW2MPL9TRB3K'; $sec = 'wJalrXUtnFEMI/K7MDENG/' + 'bPxRfiCYzz9Qk3LmWe'
        [System.IO.File]::WriteAllText((Join-Path $script:Repo 'other.py'), "aws_access_key_id = `"$key`"`naws_secret_access_key = `"$sec`"`n")
        $r = Invoke-EraPreflight $script:Repo @('-IncludeFiles', 'lib.py,other.py', '-AllowDirtyTree')
        $r.Code | Should -Be 0 -Because $r.Out
        $r.Out  | Should -Match 'NOT in the bundle, so nobody reviews them this round: other\.py'
        # The reviewer is told as well, inside the instructions.
        Get-Content -Raw (Join-Path $script:Repo '.external-reviews/scope/round-1-bundle.xml') |
            Should -Match '(?s)Files missing from this bundle.*other\.py.*</instruction>'
        $m = Get-Content -Raw (Join-Path $script:Repo '.external-reviews/scope/round-1-manifest.json') | ConvertFrom-Json
        @($m.source_hashes.PSObject.Properties.Name) | Should -Be @('lib.py')
    }
    It 'reports a file dropped from a glob, and refuses a round with nothing left to review' {
        $url = 'postgres:' + '//user:hunter2hunter2@host/db'
        [System.IO.File]::WriteAllText((Join-Path $script:Repo 'other.py'), "url = `"$url`"`n")
        $r = Invoke-EraPreflight $script:Repo @('-IncludeFiles', '*.py', '-AllowDirtyTree')
        $r.Code | Should -Be 0 -Because $r.Out
        $r.Out  | Should -Match 'this round: other\.py'
        $m = Get-Content -Raw (Join-Path $script:Repo '.external-reviews/scope/round-1-manifest.json') | ConvertFrom-Json
        @($m.source_hashes.PSObject.Properties.Name) | Should -Not -Contain 'other.py'
        Remove-Item -Recurse -Force (Join-Path $script:Repo '.external-reviews')
        $r = Invoke-EraPreflight $script:Repo @('-IncludeFiles', 'other.py', '-AllowDirtyTree')
        $r.Code | Should -Be 1 -Because $r.Out
        $r.Out  | Should -Match 'None of the files to review could be bundled'
    }
    It 'moves the prompt of a refused round aside, but keeps one edited since' {
        $dir = Join-Path $script:Repo '.external-reviews/scope'
        $null = New-Item -ItemType Directory -Force $dir
        $p = Join-Path $dir 'round-1-prompt.md'; $d = Join-Path $dir 'round-1-done.json'
        Set-Content $d '{}'; Set-Content $p 'OLD PROMPT'
        (Get-Item $p).LastWriteTimeUtc = [datetime]::UtcNow.AddMinutes(-5)
        $r = Invoke-EraPreflight $script:Repo @('-IncludeFiles', 'lib.py')
        $r.Code | Should -Be 0 -Because $r.Out
        Get-Content -Raw (Join-Path $dir 'round-1-prompt.refused.md') | Should -Match 'OLD PROMPT'
        Get-Content -Raw $p | Should -Not -Match 'OLD PROMPT'

        Remove-Item -Recurse -Force $dir; $null = New-Item -ItemType Directory -Force $dir
        Set-Content $p 'MY PROMPT'; Set-Content $d '{}'
        (Get-Item $d).LastWriteTimeUtc = [datetime]::UtcNow.AddMinutes(-5)
        $r = Invoke-EraPreflight $script:Repo @('-IncludeFiles', 'lib.py')
        Get-Content -Raw $p | Should -Match 'MY PROMPT'
    }
    It 'refuses a -ChangeBase that is not a commit' {
        $r = Invoke-EraPreflight $script:Repo @('-Mode', 'assessment', '-IncludeFiles', 'lib.py', '-ChangeBase', 'nope')
        $r.Code | Should -Be 1
        $r.Out  | Should -Match "'nope' is not a commit"
    }
    It 'refuses a secret file named in -IncludeFiles, even with -Force' {
        $r = Invoke-EraPreflight $script:Repo @('-IncludeFiles', 'lib.py,.env')
        $r.Code | Should -Be 1
        $r.Out  | Should -Match 'look like secrets: \.env'
    }
    It 'keeps secret files out of a glob bundle' {
        $r = Invoke-EraPreflight $script:Repo @('-IncludeFiles', '*')
        $r.Code | Should -Be 0 -Because $r.Out
        $paths = Get-BundlePaths $script:Repo
        $paths | Should -Contain 'lib.py'
        $paths | Should -Not -Contain '.env'
        $paths | Should -Not -Contain 'creds.json'
    }
    It '-AllowSecretFiles lets through the file it names' {
        $r = Invoke-EraPreflight $script:Repo @('-IncludeFiles', 'lib.py,creds.json', '-AllowSecretFiles', 'creds.json')
        $r.Code | Should -Be 0 -Because $r.Out
        Get-BundlePaths $script:Repo | Should -Be @('creds.json', 'lib.py')
    }
    It '...and not the one beside it: the round stops and the bundle is deleted' {
        $r = Invoke-EraPreflight $script:Repo @('-IncludeFiles', '*', '-AllowSecretFiles', 'creds.json')
        $r.Code | Should -Be 1
        $r.Out  | Should -Match 'look like secrets: \.env'
        Join-Path $script:Repo '.external-reviews/scope/round-1-bundle.xml' | Should -Not -Exist
    }
}
