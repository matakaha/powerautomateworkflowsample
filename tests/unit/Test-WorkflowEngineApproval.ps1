$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\..\solutions\workflow-engine\ApprovalActions.ps1')

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$actions = New-EngineApprovalActions
$read = $actions.Read_ApprovalInstance.inputs.parameters
Assert-True ($read.entityName -eq 'awe_instances' -and $read['$filter'] -match 'Canonical') 'Approval must read the requested instance'
foreach ($field in @('_awe_applicant_value', '_awe_approver_value', '_awe_routeversion_value', 'awe_status', 'awe_revision', 'awe_commitslotid')) {
    Assert-True ($read['$select'].Contains($field)) "Approval must read $field"
}
Assert-True ($actions.Instance_ReadFailed.inputs.value.category -eq 920940003) 'Read failure must be retryable'
Assert-True ($actions.Instance_Found.else.actions.Missing_ApprovalInstance.inputs.value.code -eq 'Forbidden') 'Missing instances must not disclose access information'
$auth = $actions.Instance_Found.actions.Approval_Authorized
Assert-True ($auth.expression -match '_awe_approver_value' -and $auth.expression -match '_awe_applicant_value' -and $auth.expression -match "variables\('Caller'\)") 'Approval must require the assigned non-applicant actor'
Assert-True ($auth.else.actions.Forbidden_Approval.inputs.value.category -eq 920940002) 'Unauthorized actor must be request-rejected'
$state = $auth.actions.Approval_StateValid
Assert-True ($state.expression -match '_awe_routeversion_value' -and $state.expression -match '2147483647') 'Protected state and revision bounds must be validated'
Assert-True ($state.else.actions.Invalid_ApprovalState.inputs.value.category -eq 920940003) 'Invalid protected state must be technical'
$current = $state.actions.Approval_Current
foreach ($field in @('awe_status', 'awe_revision', 'awe_commitslotid')) {
    Assert-True ($current.expression.Contains($field)) "Approval must check current $field"
}
Assert-True ($current.else.actions.Reject_StateConflict.inputs.value.code -eq 'StateConflict') 'Stale or terminal approval must be a business conflict'
Assert-True ($current.actions.Mark_ApprovalReady.inputs.value -eq $true -and
    $current.actions.Save_ApprovalSnapshot.inputs.value.ContainsKey('routeVersionId')) 'Valid approval must preserve the selected route'
$json = $actions | ConvertTo-Json -Depth 50 | ConvertFrom-Json -AsHashtable
Assert-True ($json.Instance_Found.actions.Approval_Authorized.type -eq 'If') 'Approval graph must serialize correctly'
Write-Host 'PASS: assigned approver and current-state action generation.'
