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
        param([string]$Repo, [string[]]$EraArgs)
        Push-Location $Repo
        try {
            $out = & pwsh -NoProfile -File $script:EraPath -TopicSlug scope -Reviewer opus-api -Force -PreflightOnly @EraArgs 2>&1 | Out-String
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
            '-    log("words in a sentence")',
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
        'new_attribute', 'brand_new_call', 'added_function', 'prose_in_comment', 'sentence', 'return') {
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
