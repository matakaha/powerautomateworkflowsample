$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\..\solutions\workflow-engine\RejectionActions.ps1')

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$actions = New-EngineRejectionActions -Prefix 'Reject'
$create = $actions.Reject_CreateFinal
Assert-True ($create.inputs.host.operationId -eq 'CreateRecord') 'Business rejection must be created, not updated'
Assert-True ($create.inputs.parameters['item/awe_operationresultid'] -eq "@variables('Canonical')?['operationId']") 'Business rejection must use the operation ID'
Assert-True ($create.inputs.parameters['item/awe_category'] -eq 920940001) 'Only a business rejection may occupy the operation ID'
Assert-True ($create.inputs.parameters['item/awe_Actor@odata.bind'] -match "variables\('Caller'\)") 'Business rejection must retain the original actor'
foreach ($field in @('operation', 'requestinstanceid', 'requestcommitslotid', 'expectedrevision', 'classification', 'externalreference')) {
    Assert-True ($create.inputs.parameters.ContainsKey("item/awe_$field")) "Business rejection must retain canonical $field"
}
Assert-True (($actions.Reject_Persisted.runAfter.Reject_CreateFinal -join ',') -eq 'Succeeded') 'Business rejection must only be returned after persistence'
Assert-True (($actions.Reject_FindFinal.runAfter.Reject_CreateFinal -join ',') -eq 'Failed,TimedOut') 'Persistence failure must recheck the final result'
$found = $actions.Reject_Found
Assert-True ($found.actions.Reject_Race_Owner.expression -match '_awe_actor_value') 'Race recovery must verify the stored actor'
Assert-True ($found.else.actions.Reject_PersistenceFailed.inputs.value.category -eq 920940003) 'Missing final after failed persistence must be technical'
Assert-True ($actions.Reject_LookupFailed.inputs.value.category -eq 920940003) 'Lookup failure must be technical'
$json = $actions | ConvertTo-Json -Depth 50 | ConvertFrom-Json -AsHashtable
Assert-True ($json.Reject_Found.actions.Reject_Race_Owner.type -eq 'If') 'Rejection graph must serialize correctly'
Write-Host 'PASS: immutable business-rejection persistence and race recovery actions.'
