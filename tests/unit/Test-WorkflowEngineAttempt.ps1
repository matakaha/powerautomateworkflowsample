$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\..\solutions\workflow-engine\AttemptActions.ps1')

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$valid = (New-EngineAttemptActions).Attempt_Valid
Assert-True ($valid.expression -match "variables\('RequestRow'\).*_createdonbehalfby_value" -and $valid.expression -match '_createdby_value') 'Response owner must derive from the persisted request'
Assert-True ($valid.expression -match '920940000,920940001,920940002,920940003' -and $valid.expression -match 'instanceId') 'Attempt must have a valid result before creation'
Assert-True ($valid.else.actions.Invalid_Attempt.inputs.runStatus -eq 'Failed') 'Invalid outcome must fail visibly'
$create = $valid.actions.Create_AttemptResult
Assert-True ($create.inputs.host.operationId -eq 'CreateRecord') 'Attempt result must be created, not updated'
Assert-True ($create.inputs.parameters['item/awe_attemptresultid'] -eq "@triggerBody()?['awe_requestid']") 'Attempt primary ID must equal RequestId'
Assert-True ($create.inputs.parameters['item/ownerid@odata.bind'] -match 'RequestRow') 'Attempt must be owned by the request actor'
$lookup = $valid.actions.Find_AttemptResult
Assert-True (($lookup.runAfter.Create_AttemptResult -join ',') -eq 'Failed,TimedOut') 'Failed creation must verify the existing result'
$existing = $valid.actions.Attempt_Found
Assert-True ($existing.actions.Attempt_Owner.expression -match '_ownerid_value') 'Existing result must belong to the same response owner'
Assert-True ($existing.actions.Attempt_Owner.else.actions.Wrong_AttemptOwner.inputs.runStatus -eq 'Failed') 'Owner mismatch must fail'
Assert-True ($existing.else.actions.Missing_Attempt.inputs.runStatus -eq 'Failed' -and
    $valid.actions.Attempt_LookupFailed.inputs.runStatus -eq 'Failed') 'Persistence or lookup failures must fail explicitly'
$json = $valid | ConvertTo-Json -Depth 40 | ConvertFrom-Json -AsHashtable
Assert-True ($json.actions.Create_AttemptResult.inputs.host.operationId -eq 'CreateRecord') 'Attempt graph must serialize correctly'
Write-Host 'PASS: immutable request-owned attempt response actions.'
