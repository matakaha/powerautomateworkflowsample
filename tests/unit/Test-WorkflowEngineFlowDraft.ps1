$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\..\solutions\workflow-engine\FlowDefinition.ps1')

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$flow = New-EngineFlowDraft
$definition = $flow.properties.definition
$actions = $definition.actions
Assert-True ($definition.triggers.On_Request.inputs.parameters['subscriptionRequest/entityname'] -eq 'awe_request') 'The draft must be triggered by an engine request'
$names = @($actions.Keys)
$sequence = @('Process_Request', 'Lookup_Final', 'Select_Route', 'Check_Approval', 'Commit_Start', 'Commit_Approval', 'Persist_Rejection', 'Verify_Shares', 'Publish_Attempt')
for ($i = 1; $i -lt $sequence.Count; $i++) {
    Assert-True ([array]::IndexOf($names, $sequence[$i - 1]) -lt [array]::IndexOf($names, $sequence[$i])) 'Engine processing stages must be ordered'
}
foreach ($name in @('Lookup_Final', 'Select_Route', 'Check_Approval', 'Commit_Start', 'Commit_Approval', 'Persist_Rejection')) {
    Assert-True ($actions[$name].expression -match "CanonicalReady") "$name must require canonical input"
    Assert-True ($actions[$name].expression -match "Outcome.*Unprocessed") "$name must not process an already resolved request"
}
Assert-True ($actions.Lookup_Final.actions.ExistingFinal_Found.actions.ExistingFinal_Owner.expression -match '_awe_actor_value') 'Early replay must verify the original actor'
Assert-True ($actions.Select_Route.expression -match '920940000') 'Start route selection must be operation-specific'
Assert-True ($actions.Check_Approval.expression -match '920940001') 'Approval checks must be operation-specific'
Assert-True ($actions.Commit_Start.expression -match 'RouteReady' -and $actions.Commit_Start.actions.Start_Commit.type -eq 'Changeset') 'Start must require a validated route and a changeset'
Assert-True ($actions.Commit_Approval.expression -match 'ApprovalReady' -and $actions.Commit_Approval.actions.Approve_Commit.type -eq 'Changeset') 'Approval must require authorization, current state and a changeset'
Assert-True (($actions.Commit_Start.actions.Start_Recover.runAfter.Start_Commit -join ',') -eq 'Failed,TimedOut') 'Failed start commit must invoke recovery'
Assert-True (($actions.Commit_Approval.actions.Approve_Recover.runAfter.Approve_Commit -join ',') -eq 'Failed,TimedOut') 'Failed approval commit must invoke recovery'
$approvalConflict = $actions.Commit_Approval.actions.Approve_Recover.actions.Approve_Recovery_FinalFound.else.actions.Approve_Recovery_GuardFound.actions.Approve_Recovery_GuardTarget.actions.Approve_Recovery_Conflict
Assert-True ($approvalConflict.inputs.name -eq 'Rejection' -and $approvalConflict.inputs.value.code -eq 'StateConflict') 'A competing approval slot must set the business rejection'
Assert-True ($actions.Commit_Approval_UnexpectedFailure.expression -match 'Outcome' -and $actions.Commit_Approval_UnexpectedFailure.expression -match 'empty\(variables\(.*Rejection') 'Outer failure handling must preserve a competing-slot rejection'
Assert-True ($actions.Persist_Rejection.expression -match "equals\(variables\('Outcome'\)\?\['code'\],'Unprocessed'\)" -and $actions.Persist_Rejection.expression -match 'not\(empty\(variables\(.*Rejection') 'A preserved competing-slot rejection must reach rejection persistence'
Assert-True ($actions.Commit_Start_UnexpectedFailure.expression -match 'Outcome' -and $actions.Commit_Start_UnexpectedFailure.expression -match 'empty\(variables\(.*Rejection') 'Outer start failure handling must preserve an established rejection'
Assert-True ($actions.Persist_Rejection.expression -match 'Rejection' -and $actions.Persist_Rejection.actions.BusinessRejection_CreateFinal.inputs.parameters['item/awe_category'] -eq 920940001) 'Only an established business rejection may occupy the operation ID'
Assert-True ($actions.Persist_Rejection_UnexpectedFailure.expression -match 'Outcome') 'Successful rejection race resolution must not be overwritten'
Assert-True ($actions.Verify_Shares.expression -match '920940000' -and $actions.Verify_Shares.actions.Share_InstanceIdValid.type -eq 'If') 'Applied and replayed results must run sharing recovery'
Assert-True ($actions.Publish_Attempt.expression -match 'RequestLoaded' -and $actions.Publish_Attempt.else.actions.Stop_WithoutRequest.type -eq 'Terminate') 'Attempt publication must fail visibly without a trustworthy response owner'
Assert-True ($actions.Publish_Attempt.actions.Attempt_Valid.actions.Create_AttemptResult.inputs.parameters['item/awe_attemptresultid'] -match 'awe_requestid') 'Attempt publication must use the request ID'
Assert-True ($actions.Publish_Attempt.runAfter.Verify_Shares -contains 'Succeeded') 'Attempt result must wait for sharing and preserve successful applied outcomes'
Assert-True ($actions.Publish_Attempt.actions.Attempt_Valid.actions.Create_AttemptResult.inputs.parameters['item/awe_category'] -match 'variables') 'A successfully shared applied operation must retain its applied category'

$roundTrip = $flow | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable
Assert-True ($roundTrip.properties.definition.actions.Publish_Attempt.expression -match 'RequestLoaded') 'Request-owner gate must survive serialization'
Write-Host 'PASS: draft flow orchestration, recovery gates and post-sharing attempt publication.'
