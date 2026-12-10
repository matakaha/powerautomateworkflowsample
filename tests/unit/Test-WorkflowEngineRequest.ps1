$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\..\solutions\workflow-engine\RequestActions.ps1')

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$actions = New-EngineRequestActions
$get = $actions.Get_Request.inputs
Assert-True ($get.host.operationId -eq 'GetItem' -and $get.parameters.recordId -match 'triggerBody') 'Request must be reread by trigger ID'
Assert-True (($actions.Save_RequestRow.runAfter.Get_Request -join ',') -eq 'Succeeded' -and $actions.Mark_RequestLoaded.inputs.value) 'Trusted request data must be captured before the result is published'
foreach ($field in @('_createdby_value', '_createdonbehalfby_value', '_ownerid_value')) {
    Assert-True ($get.parameters['$select'].Contains($field)) "Request must read $field"
}
$direct = $actions.Direct_Request
Assert-True ($direct.expression -match '_createdonbehalfby_value' -and $direct.expression -match '_ownerid_value') 'Delegated or differently owned requests must be rejected'
Assert-True ($direct.else.actions.Invalid_Origin.inputs.value.category -eq 920940002) 'Invalid origin must be request-rejected'
$eligible = $direct.actions.Caller_Eligible
Assert-True ($eligible.expression -match 'isdisabled' -and $eligible.expression -match 'accessmode' -and $eligible.expression -match 'applicationid') 'Caller must be an eligible user'
$valid = $eligible.actions.Valid_Request
foreach ($field in @('awe_operationid', 'awe_instanceid', 'awe_commitslotid', 'awe_expectedrevision', 'awe_classification', 'awe_externalreference')) {
    Assert-True ($valid.expression.Contains($field)) "Request validation must cover $field"
}
Assert-True ($valid.expression -match '00000000-0000-0000-0000-000000000000') 'Zero GUIDs must be rejected'
Assert-True ($valid.else.actions.Invalid_Request.inputs.value.category -eq 920940002) 'Invalid content must not create an operation result'
Assert-True ($valid.actions.Canonical.inputs.classification -match 'toLower\(trim') 'Classification must be normalized'
Assert-True ($valid.actions.Canonical.inputs.externalReference -notmatch 'toLower|trim') 'Opaque external references must be preserved'
Assert-True (($valid.actions.Save_Canonical.runAfter.Canonical -join ',') -eq 'Succeeded' -and $valid.actions.Mark_CanonicalReady.inputs.value) 'Canonical input must be exported through a stable workflow variable'
Assert-True ($actions.Request_ReadFailed.inputs.value.category -eq 920940003) 'Request lookup failure must be retryable'
Assert-True ($direct.actions.Caller_ReadFailed.inputs.value.category -eq 920940003) 'Caller lookup failure must be retryable'
$json = $actions | ConvertTo-Json -Depth 40 | ConvertFrom-Json -AsHashtable
Assert-True ($json.Direct_Request.actions.Caller_Eligible.type -eq 'If') 'Request graph must serialize correctly'
Write-Host 'PASS: request origin, caller and canonical input action generation.'
