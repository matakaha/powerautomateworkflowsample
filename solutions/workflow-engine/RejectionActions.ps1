. (Join-Path $PSScriptRoot 'CommitActions.ps1')
. (Join-Path $PSScriptRoot 'ReplayActions.ps1')

function New-EngineRejectionActions {
    param([Parameter(Mandatory)][ValidatePattern('^[A-Za-z][A-Za-z0-9_]*$')][string]$Prefix)

    $createName = "${Prefix}_CreateFinal"
    $lookupName = "${Prefix}_FindFinal"
    $create = New-EngineApiAction 'CreateRecord' @{
        entityName = 'awe_operationresults'
        'item/awe_operationresultid' = "@variables('Canonical')?['operationId']"
        'item/awe_name' = 'Workflow business rejection'
        'item/awe_Actor@odata.bind' = "@concat('/systemusers(',variables('Caller'),')')"
        'item/awe_operation' = "@variables('Canonical')?['operation']"
        'item/awe_requestinstanceid' = "@variables('Canonical')?['instanceId']"
        'item/awe_requestcommitslotid' = "@variables('Canonical')?['commitSlotId']"
        'item/awe_expectedrevision' = "@variables('Canonical')?['expectedRevision']"
        'item/awe_classification' = "@variables('Canonical')?['classification']"
        'item/awe_externalreference' = "@variables('Canonical')?['externalReference']"
        'item/awe_category' = 920940001
        'item/awe_code' = "@variables('Rejection')?['code']"
        'item/awe_resultinstanceid' = "@variables('Rejection')?['instanceId']"
        'item/awe_status' = "@variables('Rejection')?['status']"
        'item/awe_revision' = "@variables('Rejection')?['revision']"
        'item/awe_resultcommitslotid' = "@variables('Rejection')?['commitSlotId']"
    }
    $lookup = New-EngineApiAction 'ListRecords' @{
        entityName = 'awe_operationresults'
        '$filter' = "@concat('awe_operationresultid eq ',variables('Canonical')?['operationId'])"
        '$top' = 1
    }
    $lookup.runAfter = @{ $createName = @('Failed', 'TimedOut') }
    [ordered]@{
        $createName = $create
        "${Prefix}_Persisted" = @{
            type = 'SetVariable'; runAfter = @{ $createName = @('Succeeded') }
            inputs = @{ name = 'Outcome'; value = @{
                category = 920940001
                code = "@variables('Rejection')?['code']"
                instanceId = "@variables('Rejection')?['instanceId']"
                status = "@variables('Rejection')?['status']"
                revision = "@variables('Rejection')?['revision']"
                commitSlotId = "@variables('Rejection')?['commitSlotId']"
            } }
        }
        $lookupName = $lookup
        "${Prefix}_Found" = @{
            type = 'If'
            expression = "@not(empty(outputs('$lookupName')?['body/value']))"
            actions = New-EngineReplayActions -Prefix "${Prefix}_Race" -LookupAction $lookupName
            else = @{ actions = @{
                "${Prefix}_PersistenceFailed" = @{
                    type = 'SetVariable'; runAfter = @{}
                    inputs = @{ name = 'Outcome'; value = @{ category = 920940003; code = 'FinalRejectionPersistenceFailure' } }
                }
            } }
            runAfter = @{ $lookupName = @('Succeeded') }
        }
        "${Prefix}_LookupFailed" = @{
            type = 'SetVariable'
            inputs = @{ name = 'Outcome'; value = @{ category = 920940003; code = 'FinalRejectionLookupFailure' } }
            runAfter = @{ $lookupName = @('Failed', 'TimedOut') }
        }
    }
}
