# This repository is public. No tracked file may carry a personal marker: a real
# user name in a home-directory path, or a personal mail address.
#
# PATTERNS ONLY. Never write a real name in this file. The positive controls are
# assembled by concatenation so that the file does not match itself.
#
# Allowed spellings: C:\Users\<user>, C:\Users\Example\..., /home/<user>,
# /home/example, and lower-case stand-ins such as C:\Users\dev.

BeforeDiscovery {
    $sep = '\'
    $script:Cases = @(
        @{ name    = 'Windows profile path with a capitalised user name'
           pattern = 'Users(?:\\+|/+)(?!(?:Example|Public|Default)\b)[A-Z][A-Za-z0-9._-]*'
           planted = 'C:' + $sep + 'Users' + $sep + 'Somebody' + $sep + 'x'
           allowed = 'C:' + $sep + 'Users' + $sep + 'Example' + $sep + 'MixedCase' }
        @{ name    = 'mangled project-directory name carrying a user name'
           pattern = '-[Uu]sers-(?![Ee]xample-)[A-Za-z]+-'
           planted = '-mnt-c-' + 'Users-' + 'somebody-x'
           allowed = '-mnt-c-' + 'Users-' + 'example-x' }
        @{ name    = 'POSIX home path with a user name'
           pattern = '/home/(?!(?:user|example)\b)[A-Za-z][A-Za-z0-9._-]*'
           planted = '/home/' + 'somebody/x'
           allowed = '/home/' + '<user>/x' }
        @{ name    = 'WSL UNC home path with a user name'
           pattern = 'wsl(?:\.localhost|\$)\\+[^\\\s]+\\+home\\+(?!(?:user|example)\b)[A-Za-z]'
           planted = 'wsl.localhost' + $sep + 'Ubuntu' + $sep + 'home' + $sep + 'somebody'
           allowed = 'wsl.localhost' + $sep + 'Ubuntu' + $sep + 'home' + $sep + '<user>' }
        @{ name    = 'personal mail address'
           pattern = '[A-Za-z0-9._%+-]+@gmail\.com'
           planted = 'somebody' + '@' + 'gmail.com'
           allowed = 'noreply@anthropic.com' }
    )
}

Describe 'Tracked files carry no personal markers' -Tag Unit {
    BeforeAll {
        $root = (Resolve-Path -LiteralPath "$PSScriptRoot/..").ProviderPath
        $names = @(& git -C $root -c core.quotepath=off ls-files)
        $script:GitExit = $LASTEXITCODE
        $script:Tracked = @(foreach ($n in $names) {
                $path = Join-Path $root $n
                if (Test-Path -LiteralPath $path -PathType Leaf) {
                    @{ name = $n; lines = [System.IO.File]::ReadAllLines($path) }
                }
            })
    }

    It 'reads the tracked file list (an empty list would pass every scan below)' {
        $script:GitExit | Should -Be 0
        $script:Tracked.name | Should -Contain 'SKILL.md'
    }

    It '<name>: the pattern fires on a planted value and not on the placeholder' -ForEach $script:Cases {
        @(($planted -cmatch $pattern), ($allowed -cmatch $pattern)) -join ',' | Should -Be 'True,False'
    }

    It '<name>: no tracked file matches' -ForEach $script:Cases {
        $hits = @(foreach ($f in $script:Tracked) {
                for ($i = 0; $i -lt $f.lines.Count; $i++) {
                    if ($f.lines[$i] -cmatch $pattern) { '{0}:{1}' -f $f.name, ($i + 1) }
                }
            })
        ($hits -join "`n") | Should -BeNullOrEmpty
    }
}
