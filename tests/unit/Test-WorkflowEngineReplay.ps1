$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\..\solutions\workflow-engine\ReplayActions.ps1')

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$actions = New-EngineReplayActions -Prefix 'Existing' -LookupAction 'Find_Final'
$owner = $actions.Existing_Owner
Assert-True ($owner.expression -match "_awe_actor_value" -and $owner.expression -match "variables\('Caller'\)") 'Replay must verify the original actor first'
Assert-True ($owner.else.actions.Existing_Forbidden.inputs.value.code -eq 'Forbidden') 'Another actor must receive only a rejection'
Assert-True (-not $owner.else.actions.Existing_Forbidden.inputs.value.ContainsKey('instanceId')) 'Unauthorized replay must not disclose stored results'
$identity = $owner.actions.Existing_Identity
Assert-True ($identity.expression -match 'awe_operationresultid') 'Replay must verify stored operation identity'
$same = $identity.actions.Existing_SameRequest
foreach ($field in @('awe_operation', 'awe_requestinstanceid', 'awe_requestcommitslotid', 'awe_expectedrevision', 'awe_classification', 'awe_externalreference')) {
    Assert-True ($same.expression.Contains($field)) "Replay must compare $field"
}
Assert-True ($same.else.actions.Existing_Mismatch.inputs.value.category -eq 920940002) 'Different content must be request-rejected'
$integrity = $same.actions.Existing_Integrity
Assert-True ($integrity.expression -match '920940000,920940001' -and $integrity.expression -match 'awe_resultinstanceid') 'Only valid final outcomes may be replayed'
Assert-True ($integrity.expression -match 'add\(coalesce' -and $integrity.expression -match 'awe_requestcommitslotid') 'Approval replay must validate revision and commit-slot consistency'
Assert-True ($integrity.else.actions.Existing_Corrupt.inputs.value.category -eq 920940003) 'Corrupt final must remain a technical failure'
$replay = $integrity.actions.Existing_Replay.inputs.value
Assert-True (($replay.Keys | Sort-Object) -join ',' -eq 'category,code,commitSlotId,instanceId,revision,status') 'Replay must return only the documented result fields'
Assert-True ($replay.instanceId -match "Find_Final") 'Replay must return the original result, not the current instance state'
$json = $actions | ConvertTo-Json -Depth 40 | ConvertFrom-Json -AsHashtable
Assert-True ($json.Existing_Owner.actions.Existing_Identity.type -eq 'If') 'Replay graph must serialize correctly'
Write-Host 'PASS: owner-bound operation-result replay action generation.'
