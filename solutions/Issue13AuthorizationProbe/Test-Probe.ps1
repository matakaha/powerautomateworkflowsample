[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
function Import-ProbeFunction {
    param([string]$File, [string]$Name)
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $PSScriptRoot $File), [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw "Parse errors in $File." }
    $function = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name
    }, $true)
    if ($null -eq $function) { throw "Missing $Name in $File." }
    [scriptblock]::Create($function.Extent.Text)
}

. (Import-ProbeFunction 'Setup-Probe.ps1' 'Read-UserRoleIds')
function Invoke-SetupRequest { param($Method, $Path) @{ value = $script:mockRoles } }
$script:mockRoles = @()
if (@(Read-UserRoleIds ([guid]::Empty)).Count -ne 0) { throw 'Empty role results must not create phantom null roles.' }
$script:mockRoles = @(@{ roleid = '00000000-0000-0000-0000-000000000001' })
if (@(Read-UserRoleIds ([guid]::Empty))[0] -ne $script:mockRoles[0].roleid) { throw 'An existing role must be preserved.' }
Remove-Item Function:\Invoke-SetupRequest

. (Import-ProbeFunction 'Invoke-Probe.ps1' 'New-Fixture')
. (Import-ProbeFunction '..\Probe.Client.ps1' 'Test-SameBusinessResult')
$report = @{ fixtures = [System.Collections.Generic.List[object]]::new() }
$priorFixtures = 0
$setup = @{ users = @{
    Applicant = @{ userId = '00000000-0000-0000-0000-000000000001' }
    ApproverA = @{ userId = '00000000-0000-0000-0000-000000000002' }
    ApproverB = @{ userId = '00000000-0000-0000-0000-000000000003' }
} }
$adminWho = @{ UserId = '00000000-0000-0000-0000-000000000004' }
function Save-Report {}
function Invoke-Dv { param($Method, $Path, $Body) $script:capturedFixture = $Body }
foreach ($twoStages in @($false, $true)) {
    New-Fixture 'Offline regression' -TwoStages:$twoStages | Out-Null
    $payload = $script:capturedFixture.p13_payload | ConvertFrom-Json
    $expectedCount = if ($twoStages) { 2 } else { 1 }
    if ($payload.approverIds -isnot [array] -or $payload.approverIds.Count -ne $expectedCount) {
        throw 'Fixture JSON must retain array shape for one or more approvers.'
    }
}
Remove-Item Function:\Invoke-Dv
Remove-Item Function:\Save-Report
if (-not (Test-SameBusinessResult ([ordered]@{ code = 'Accepted'; revision = 1 }) ([ordered]@{ revision = 1; code = 'Accepted' })) -or
    (Test-SameBusinessResult @{ code = 'Accepted'; revision = 1 } @{ code = 'Accepted'; revision = 2 })) {
    throw 'Immutable result comparison must ignore field order but reject changed values.'
}

. (Import-ProbeFunction 'Invoke-Probe.ps1' 'Assert-PublicHistory')
function Assert-Probe { param([bool]$Condition, [string]$Name) if (-not $Condition) { throw "History regression: $Name" } }
$stage = '00000000-0000-0000-0000-000000000005'
$storedFinal = @{
    phase = 'Final'
    request = @{ stageId = $stage; actorId = $setup.users.ApproverA.userId; decision = 'Approve'; reason = ''; operationId = 'private-operation-id' }
    result = @{ code = 'Accepted'; operationId = 'private-operation-id'; revision = 1 }
    audit = @{ receivedAt = '2026-12-07T00:00:00Z'; runId = 'private-run-id' }
    futureInternalField = 'not-for-history'
}
$storedHistory = @(@{ id = $stage; payload = $storedFinal | ConvertTo-Json -Depth 10 -Compress })
$historyPayload = $storedHistory[0].payload | ConvertFrom-Json -AsHashtable
$publicEntry = @{
    stageId = $stage; actorId = $setup.users.ApproverA.userId; decision = 'Approve'
    reason = ''; receivedAt = $historyPayload.audit.receivedAt
}
Assert-PublicHistory @($publicEntry) $storedHistory
$extraField = $publicEntry.Clone()
$extraField.operationId = 'private-operation-id'
foreach ($invalid in @($storedFinal, $extraField)) {
    $rejected = $false
    try { Assert-PublicHistory @($invalid) $storedHistory } catch {
        if (-not $_.Exception.Message.StartsWith('History regression: ')) { throw }
        $rejected = $true
    }
    if (-not $rejected) { throw 'History validation must reject the old raw Final payload and added private fields.' }
}
Remove-Item Function:\Assert-Probe

. (Import-ProbeFunction '..\Probe.Client.ps1' 'Get-ActorToken')
$tokens = @{}
$previousConfig = $env:AZURE_CONFIG_DIR
$base = 'https://invalid.example/api/data/v9.2/'
$setup.environment = 'https://invalid.example'
$AuthCacheRoot = Join-Path $PSScriptRoot 'bin\unused-offline-auth'
$script:acquisitions = 0
$script:whoId = $setup.users.ApproverA.userId
function az {
    $global:LASTEXITCODE = 0
    $script:acquisitions++
    @{ accessToken = 'synthetic-offline-value'; expires_on = [DateTimeOffset]::UtcNow.AddHours(1).ToUnixTimeSeconds() } |
        ConvertTo-Json -Compress
}
function Invoke-RestMethod { param($Uri, $Headers) @{ UserId = $script:whoId } }
try {
    Get-ActorToken 'ApproverA' | Out-Null
    Get-ActorToken 'ApproverA' | Out-Null
    if ($script:acquisitions -ne 1) { throw 'An unexpired token should be reused.' }
    $tokens.ApproverA.expiresAt = [DateTimeOffset]::UtcNow.AddSeconds(30)
    Get-ActorToken 'ApproverA' | Out-Null
    if ($script:acquisitions -ne 2) { throw 'A near-expiry token must be reacquired.' }
    $tokens.ApproverA.expiresAt = [DateTimeOffset]::UtcNow.AddSeconds(30)
    $script:whoId = $setup.users.ApproverB.userId
    $rejected = $false
    try { Get-ActorToken 'ApproverA' | Out-Null } catch {
        if ($_.Exception.Message -ne 'The refreshed ApproverA identity does not match the selected account.') { throw }
        $rejected = $true
    }
    if (-not $rejected) { throw 'Token renewal must reject a different caller.' }
    if ($env:AZURE_CONFIG_DIR -ne $previousConfig) { throw 'The existing authentication profile must be restored.' }
} finally {
    Remove-Item Function:\az
    Remove-Item Function:\Invoke-RestMethod
    $env:AZURE_CONFIG_DIR = $previousConfig
    $tokens.Clear()
}

. (Join-Path $PSScriptRoot 'FlowDefinition.ps1')
. (Import-ProbeFunction 'Build-Probe.ps1' 'Assert-FlowActions')
foreach ($synchronize in @($false, $true)) {
    $flow = New-AuthorizationFlow -RequestFilter "p13_route eq 'A'" -EnableSynchronization $synchronize
    Assert-FlowActions $flow.properties.definition.actions 0 ([System.Collections.Generic.HashSet[string]]::new())
    $select = $flow.properties.definition.actions.History_Query.actions.History_Complete.actions.History_Items.inputs.select
    if ($select -isnot [System.Collections.IDictionary]) { throw 'Generated history must project fields, not return the raw payload.' }
    $projected = @{}
    foreach ($key in $select.Keys) {
        if ($select[$key] -notmatch "^@json\(item\(\)\?\['p13_payload'\]\)\?\['(?<section>request|audit)'\]\?\['(?<field>[A-Za-z]+)'\]$") {
            throw 'Unexpected public-history projection expression.'
        }
        $projected[$key] = $historyPayload[$Matches.section][$Matches.field]
    }
    if (-not (Test-SameBusinessResult $projected $publicEntry)) {
        throw 'Generated history leaked or lost fields when projecting an internal Final payload.'
    }
}
foreach ($case in @(
    @{ File = 'Setup-Probe.ps1'; Arguments = @{ EnvironmentUrl = 'https://invalid.example'; UserManifestPath = 'unused'; ConnectionName = 'unused'; OutputPath = 'unused'; ConfirmedEnvironmentChange = $false }; Error = 'Explicit approval and an HTTPS Dataverse environment are required.' },
    @{ File = 'Setup-Probe.ps1'; Arguments = @{ EnvironmentUrl = 'https://invalid.example'; UserManifestPath = 'unused'; ConnectionName = 'unused'; OutputPath = 'unused'; ConfirmedEnvironmentChange = $true }; Error = 'Explicit acceptance of the four retained SharePoint platform privileges is required.' },
    @{ File = 'Invoke-Probe.ps1'; Arguments = @{ SetupReportPath = 'unused'; AuthCacheRoot = 'unused'; OutputPath = 'unused'; ConfirmedMeasurement = $false }; Error = 'Explicit business-measurement approval is required.' },
    @{ File = 'Cleanup-Probe.ps1'; Arguments = @{ SetupReportPath = 'unused'; MeasurementReports = @('unused'); OutputPath = 'unused'; ConfirmedEnvironmentChange = $false }; Error = 'Explicit cleanup approval is required.' }
)) {
    $rejected = $false
    $arguments = $case.Arguments
    try { & (Join-Path $PSScriptRoot $case.File) @arguments } catch {
        if ($_.Exception.Message -ne $case.Error) { throw }
        $rejected = $true
    }
    if (-not $rejected) { throw 'An unapproved operation was not rejected.' }
}
Write-Output 'PASS: offline role, fixture, immutable-result, public-history, token-renewal, flow-structure and approval-gate regression checks.'
