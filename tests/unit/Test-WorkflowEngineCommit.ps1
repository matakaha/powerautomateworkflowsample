$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\..\solutions\workflow-engine\CommitActions.ps1')

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$source = Join-Path $PSScriptRoot '..\..\solutions\workflow-engine\src\Entities'
$sets = @{
    awe_instances = 'Instance'
    awe_histories = 'History'
    awe_operationresults = 'OperationResult'
}
foreach ($operation in @('Start', 'Approve')) {
    $changeset = New-EngineCommit -Operation $operation -After @{ Guard = @('Succeeded') }
    Assert-True ($changeset.type -eq 'Changeset' -and $changeset.kind -eq 'ODataOpenApiConnection') "$operation must use a Dataverse changeset"
    Assert-True ($changeset.inputs.host.operationId -eq 'ExecuteChangeset' -and -not $changeset.inputs.ContainsKey('parameters')) "$operation changeset host is invalid"
    Assert-True ($changeset.actions.Count -eq 3) "$operation must atomically write state, history and final"
    Assert-True (($changeset.runAfter.Guard -join ',') -eq 'Succeeded') "$operation commit must follow its guard"
    foreach ($action in $changeset.actions.Values) {
        Assert-True ($action.runAfter.Count -eq 0) 'Changeset children must not depend on sibling actions'
        $parameters = $action.inputs.parameters
        Assert-True ($sets.ContainsKey($parameters.entityName)) 'Unexpected changeset table'
        [xml]$xml = Get-Content -LiteralPath (Join-Path $source "awe_$($sets[$parameters.entityName])\Entity.xml") -Raw
        $attributes = @($xml.SelectNodes('/Entity/EntityInfo/entity/attributes/attribute') | ForEach-Object Name)
        foreach ($key in $parameters.Keys | Where-Object { $_ -like 'item/*' }) {
            $column = ($key -replace '^item/', '' -replace '@odata\.bind$', '').ToLowerInvariant()
            Assert-True ($column -in $attributes) "Unknown column: $($parameters.entityName).$column"
        }
    }
    $state = $changeset.actions["${operation}_WriteInstance"].inputs
    $history = $changeset.actions["${operation}_CreateHistory"].inputs
    $final = $changeset.actions["${operation}_CreateFinal"].inputs
    Assert-True ($history.host.operationId -eq 'CreateRecord' -and $final.host.operationId -eq 'CreateRecord') 'History and final must be insert-only'
    Assert-True ($final.parameters['item/awe_operationresultid'] -eq "@variables('Canonical')?['operationId']") 'Final primary ID must be the operation ID'
    Assert-True ($history.parameters['item/awe_Actor@odata.bind'] -eq $final.parameters['item/awe_Actor@odata.bind']) 'History and final actor must match'
    Assert-True ($history.parameters['item/awe_status'] -eq $state.parameters['item/awe_status'] -and
        $history.parameters['item/awe_status'] -eq $final.parameters['item/awe_status'] -and
        $history.parameters['item/awe_revision'] -eq $state.parameters['item/awe_revision'] -and
        $history.parameters['item/awe_revision'] -eq $final.parameters['item/awe_revision']) 'State, history and final must record the same outcome'
    if ($operation -eq 'Start') {
        Assert-True ($state.host.operationId -eq 'CreateRecord') 'Start must create the instance'
        Assert-True ($history.parameters['item/awe_historyid'] -eq $state.parameters['item/awe_instanceid']) 'Start history ID must guard the instance ID'
        Assert-True ($history.parameters['item/awe_historyid'] -ne $state.parameters['item/awe_commitslotid']) 'Start must leave the approval commit slot unconsumed'
        Assert-True ($state.parameters['item/awe_instanceid'] -eq $final.parameters['item/awe_resultinstanceid']) 'Start result must refer to the created instance'
        Assert-True ($state.parameters['item/awe_commitslotid'] -eq $final.parameters['item/awe_resultcommitslotid']) 'Start result must return the available approval slot'
    } else {
        Assert-True ($state.host.operationId -eq 'UpdateOnlyRecord') 'Approval must update only an existing instance'
        Assert-True ($history.parameters['item/awe_historyid'] -eq "@variables('Canonical')?['commitSlotId']") 'Approval history ID must be the expected slot'
        Assert-True ($history.parameters['item/awe_historyid'] -eq $final.parameters['item/awe_requestcommitslotid']) 'Final must retain the requested slot'
        Assert-True ($state.parameters.recordId -eq $final.parameters['item/awe_resultinstanceid']) 'Approval result must refer to the updated instance'
    }
    $roundTrip = $changeset | ConvertTo-Json -Depth 30 | ConvertFrom-Json -AsHashtable
    Assert-True ($roundTrip.actions.Count -eq 3) 'Changeset JSON must preserve all children'
}
Write-Host 'PASS: start and approval changeset action generation.'
