[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SetupReportPath,
    [Parameter(Mandatory)]
    [ValidateSet('Applicant', 'ApproverA', 'ApproverB', 'Unrelated')]
    [string]$Alias,
    [Parameter(Mandatory)][string]$AuthCachePath,
    [switch]$Login
)

$ErrorActionPreference = 'Stop'
$report = Get-Content -LiteralPath $SetupReportPath -Raw | ConvertFrom-Json -AsHashtable
if ($report.status -ne 'Completed' -or -not $report.platformPrivilegesAcknowledged -or
    -not $report.users.Contains($Alias) -or $report.users[$Alias].hasForbiddenPrivileges) {
    throw 'A completed setup with an eligible selected test user is required.'
}
$expectedUserId = [guid]$report.users[$Alias].userId
$tenantId = [guid]$report.tenantId
$org = [uri]$report.environment
if ($org.Scheme -ne 'https' -or $expectedUserId -eq [guid]::Empty -or $tenantId -eq [guid]::Empty) {
    throw 'The private report must contain the selected user, tenant and HTTPS environment.'
}
$cache = [System.IO.Path]::GetFullPath($AuthCachePath)
$repository = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
if ($cache -eq [System.IO.Path]::GetPathRoot($cache) -or
    $cache -eq $repository -or
    $cache.StartsWith($repository + [System.IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Keep native authentication caches in a private directory outside the repository.'
}
$previousConfig = $env:AZURE_CONFIG_DIR
try {
    $env:AZURE_CONFIG_DIR = $cache
    if ($Login) {
        New-Item -ItemType Directory -Force -Path $cache | Out-Null
        az config set core.enable_broker_on_windows=false --only-show-errors --output none
        if ($LASTEXITCODE -ne 0) { throw "Unable to configure the isolated $Alias sign-in profile." }
        az login --tenant $tenantId --allow-no-subscriptions --use-device-code --output none
        if ($LASTEXITCODE -ne 0) { throw "Interactive sign-in failed for $Alias." }
    }
    $token = az account get-access-token --resource $report.environment --query accessToken -o tsv --only-show-errors
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($token)) {
        throw "The isolated $Alias profile has no usable Dataverse token."
    }
    $who = Invoke-RestMethod -Uri ($report.environment + '/api/data/v9.2/WhoAmI') -Headers @{
        Authorization = "Bearer $token"; Accept = 'application/json'
        'OData-Version' = '4.0'; 'OData-MaxVersion' = '4.0'
    }
    if ([guid]$who.UserId -ne $expectedUserId) {
        throw "The signed-in user is not the configured $Alias account. Do not substitute the administrator."
    }
    [ordered]@{
        alias = $Alias
        authenticatedAsExpected = $true
        checkedAt = [DateTime]::UtcNow.ToString('o')
    } | ConvertTo-Json
} finally {
    $token = $null
    $env:AZURE_CONFIG_DIR = $previousConfig
}
