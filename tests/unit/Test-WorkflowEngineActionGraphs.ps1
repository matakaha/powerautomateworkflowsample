$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\..\solutions\workflow-engine\RequestActions.ps1')
. (Join-Path $PSScriptRoot '..\..\solutions\workflow-engine\RouteActions.ps1')
. (Join-Path $PSScriptRoot '..\..\solutions\workflow-engine\ApprovalActions.ps1')
. (Join-Path $PSScriptRoot '..\..\solutions\workflow-engine\RejectionActions.ps1')
. (Join-Path $PSScriptRoot '..\..\solutions\workflow-engine\AttemptActions.ps1')
. (Join-Path $PSScriptRoot '..\..\solutions\workflow-engine\RecoveryActions.ps1')
. (Join-Path $PSScriptRoot '..\..\solutions\workflow-engine\FlowDefinition.ps1')

$names = @{}
$count = 0
function Test-ExpressionLengths {
    param([object]$Value)
    if ($Value -is [string]) {
        if ($Value.StartsWith('@') -and $Value.Length -gt 8192) {
            throw "Generated Power Automate expression exceeds 8192 characters ($($Value.Length))."
        }
    } elseif ($Value -is [System.Collections.IDictionary]) {
        foreach ($child in $Value.Values) { Test-ExpressionLengths $child }
    } elseif ($Value -is [array]) {
        foreach ($child in $Value) { Test-ExpressionLengths $child }
    }
}
function Test-ActionSet {
    param([System.Collections.IDictionary]$Actions, [int]$Depth)
    foreach ($name in $Actions.Keys) {
        if ($names.ContainsKey($name)) { throw "Duplicate action name: $name." }
        $names[$name] = $true
        $script:count++
        if ($Depth -gt 8) { throw "Action nesting exceeds eight levels at $name." }
        $action = $Actions[$name]
        if (-not $action.Contains('runAfter')) { throw "Action lacks runAfter: $name." }
        foreach ($dependency in $action.runAfter.Keys) {
            if (-not $Actions.Contains($dependency) -or $dependency -eq $name) {
                throw "Action $name depends on a non-sibling or itself: $dependency."
            }
            foreach ($status in $action.runAfter[$dependency]) {
                if ($status -notin @('Succeeded', 'Failed', 'Skipped', 'TimedOut')) {
                    throw "Invalid dependency status for ${name}: $status."
                }
            }
        }
        if ($action.Contains('expression')) { Test-ExpressionLengths $action.expression }
        if ($action.Contains('inputs')) { Test-ExpressionLengths $action.inputs }
        if ($action.Contains('actions')) { Test-ActionSet $action.actions ($Depth + 1) }
        if ($action.Contains('else') -and $action.else.Contains('actions')) {
            Test-ActionSet $action.else.actions ($Depth + 1)
        }
    }
}

$fragments = @(
    (New-EngineRequestActions),
    (New-EngineRouteActions),
    (New-EngineApprovalActions),
    (New-EngineReplayActions -Prefix 'Replay' -LookupAction 'FindFinal'),
    (New-EngineRejectionActions -Prefix 'Reject'),
    (New-EngineAttemptActions),
    (New-EngineCommitRecoveryActions -Operation Start),
    (New-EngineCommitRecoveryActions -Operation Approve),
    (New-EngineSharingActions),
    @{ StartCommit = New-EngineCommit -Operation Start },
    @{ ApproveCommit = New-EngineCommit -Operation Approve }
)
foreach ($fragment in $fragments) {
    Test-ActionSet $fragment 2
}
Write-Host "PASS: $count generated actions satisfy nesting, sibling dependency, name and expression limits."

$names = @{}
$count = 0
$flow = New-EngineFlowDraft
Test-ActionSet $flow.properties.definition.actions 1
Write-Host "PASS: draft flow's $count actions satisfy nesting, sibling dependency, name and expression limits."
