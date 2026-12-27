BeforeAll {
    . "$PSScriptRoot/../backends/openaicompat.ps1"
    $script:bundle = New-TemporaryFile; 'BUNDLE' | Set-Content $script:bundle
    $script:prompt = New-TemporaryFile; 'PROMPT' | Set-Content $script:prompt
    $script:resp   = New-TemporaryFile
    $env:FAKE_KEY  = 'x'
}
Describe 'openaicompat reasoning_content fallback' {
    It 'uses reasoning_content when content is empty' {
        Mock -CommandName Invoke-RestMethod -MockWith {
            [pscustomobject]@{
                choices = @([pscustomobject]@{ message = [pscustomobject]@{ content = ''; reasoning_content = 'REVIEW FROM REASONING' }; finish_reason = 'stop' })
                usage   = [pscustomobject]@{ prompt_tokens = 1; completion_tokens = 2 }
            }
        }
        $info = @{ api_base = 'https://example.test/v1'; api_key_env = 'FAKE_KEY'; model_id = 'm'; max_tokens = 4242 }
        $r = Invoke-OpenaicompatReview -BundlePath $script:bundle -PromptPath $script:prompt -ResponsePath $script:resp -ModelInfo $info
        $r.Response | Should -Match 'REVIEW FROM REASONING'
    }
    It 'honors per-preset max_tokens in the request body' {
        $script:capturedBody = $null
        Mock -CommandName Invoke-RestMethod -MockWith {
            $script:capturedBody = $Body
            [pscustomobject]@{ choices = @([pscustomobject]@{ message = [pscustomobject]@{ content = 'ok' }; finish_reason = 'stop' }); usage = [pscustomobject]@{ prompt_tokens = 1; completion_tokens = 1 } }
        }
        $info = @{ api_base = 'https://example.test/v1'; api_key_env = 'FAKE_KEY'; model_id = 'm'; max_tokens = 4242 }
        Invoke-OpenaicompatReview -BundlePath $script:bundle -PromptPath $script:prompt -ResponsePath $script:resp -ModelInfo $info | Out-Null
        $script:capturedBody | Should -Match '4242'
    }
}
Describe 'openaicompat session header' {
    BeforeEach {
        $script:sent = $null
        Mock -CommandName Invoke-RestMethod -MockWith {
            $script:sent = $Headers
            [pscustomobject]@{ choices = @([pscustomobject]@{ message = [pscustomobject]@{ content = 'ok' }; finish_reason = 'stop' }) }
        }
    }
    It 'sends a per-review id in the header the preset names' {
        # Measured 2026-12-26: opencode.ai answers MissingSessionID without it.
        $info = @{ api_base = 'https://example.test/v1'; api_key_env = 'FAKE_KEY'; model_id = 'm'; session_header = 'x-opencode-session' }
        Invoke-OpenaicompatReview -BundlePath $script:bundle -PromptPath $script:prompt -ResponsePath $script:resp -ModelInfo $info | Out-Null
        $script:sent['x-opencode-session'] | Should -Match '^era-[0-9a-f]{32}$'
    }
    It 'sends none to a provider that did not ask' {
        $info = @{ api_base = 'https://example.test/v1'; api_key_env = 'FAKE_KEY'; model_id = 'm' }
        Invoke-OpenaicompatReview -BundlePath $script:bundle -PromptPath $script:prompt -ResponsePath $script:resp -ModelInfo $info | Out-Null
        $script:sent.Keys | Should -Not -Contain 'x-opencode-session'
    }
    It 'every opencode.ai preset names the header' {
        $reg = Get-Content -Raw "$PSScriptRoot/../backends/_registry.json" | ConvertFrom-Json
        $go = @($reg.PSObject.Properties | Where-Object { "$($_.Value.api_base)" -match 'opencode\.ai' })
        $go.Count | Should -BeGreaterThan 0
        @($go | Where-Object { $_.Value.session_header -ne 'x-opencode-session' }).Name | Should -BeNullOrEmpty
    }
}
