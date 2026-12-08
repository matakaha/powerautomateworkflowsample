function Get-ActorToken {
    param([string]$Actor)
    if ($Actor -ne 'Admin' -and -not $setup.users.Contains($Actor)) { throw 'Unknown authenticated actor alias.' }
    if (-not $tokens.Contains($Actor) -or $tokens[$Actor].expiresAt -le [DateTimeOffset]::UtcNow.AddMinutes(2)) {
        $oldConfig = $env:AZURE_CONFIG_DIR
        try {
            $env:AZURE_CONFIG_DIR = if ($Actor -eq 'Admin') { $previousConfig } else { Join-Path $AuthCacheRoot $Actor }
            $json = az account get-access-token --resource $setup.environment --output json --only-show-errors
            if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace(($json -join ''))) {
                throw "Token acquisition failed for $Actor; do not substitute another actor."
            }
            $entry = ($json -join "`n") | ConvertFrom-Json -AsHashtable
            if ([string]::IsNullOrWhiteSpace($entry.accessToken) -or -not $entry.Contains('expires_on')) {
                throw "Token or UTC expiry metadata is missing for $Actor."
            }
            $expires = [DateTimeOffset]::FromUnixTimeSeconds([long]$entry.expires_on)
            if ($expires -le [DateTimeOffset]::UtcNow.AddMinutes(2)) {
                throw "The $Actor profile needs token renewal or an interactive sign-in."
            }
            $who = Invoke-RestMethod -Uri ($base + 'WhoAmI') -Headers @{ Authorization = 'Bearer ' + $entry.accessToken; Accept = 'application/json' }
            if ($Actor -eq 'Admin') {
                if ($script:observerId -ne [guid]::Empty -and [guid]$who.UserId -ne $script:observerId) {
                    throw 'The observation account changed during measurement.'
                }
                $script:observerId = [guid]$who.UserId
            } elseif ([guid]$who.UserId -ne [guid]$setup.users[$Actor].userId) {
                throw "The refreshed $Actor identity does not match the selected account."
            }
            $tokens[$Actor] = @{ value = $entry.accessToken; expiresAt = $expires }
        } finally {
            $env:AZURE_CONFIG_DIR = $oldConfig
        }
    }
    $tokens[$Actor].value
}

function Get-Headers {
    param([string]$Actor = 'Admin', [hashtable]$Extra = @{})
    $h = @{ Accept = 'application/json'; 'OData-Version' = '4.0'; 'OData-MaxVersion' = '4.0' }
    if ($Actor -ne 'Anonymous') { $h.Authorization = 'Bearer ' + (Get-ActorToken $Actor) }
    foreach ($key in $Extra.Keys) { $h[$key] = $Extra[$key] }
    $h
}

function Invoke-Dv {
    param([string]$Method, [string]$Path, [object]$Body, [string]$Actor = 'Admin', [hashtable]$Extra = @{})
    $args = @{ Method = $Method; Uri = $base + $Path; Headers = Get-Headers $Actor $Extra }
    if ($null -ne $Body) { $args.ContentType = 'application/json'; $args.Body = $Body | ConvertTo-Json -Depth 40 -Compress }
    Invoke-RestMethod @args
}

function Save-Report {
    $report | ConvertTo-Json -Depth 60 | Set-Content -LiteralPath $OutputPath -Encoding utf8
}

function Assert-Probe {
    param([bool]$Condition, [string]$Name)
    if (-not $Condition) { throw "FAILED: $Name" }
    $report.checks.Add(@{ name = $Name; passed = $true })
    Save-Report
}

function Test-SameBusinessResult {
    param([System.Collections.IDictionary]$Left, [System.Collections.IDictionary]$Right)
    if ($null -eq $Left -or $null -eq $Right) { return $null -eq $Left -and $null -eq $Right }
    if ($Left.Count -ne $Right.Count) { return $false }
    foreach ($key in $Left.Keys) {
        if (-not $Right.Contains($key) -or -not [object]::Equals($Left[$key], $Right[$key])) { return $false }
    }
    return $true
}
