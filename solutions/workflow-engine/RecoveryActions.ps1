. (Join-Path $PSScriptRoot 'CommitActions.ps1')
. (Join-Path $PSScriptRoot 'ReplayActions.ps1')

function New-EngineCommitRecoveryActions {
    param([Parameter(Mandatory)][ValidateSet('Start', 'Approve')][string]$Operation)

    $prefix = "${Operation}_Recovery"
    $lookupName = "${prefix}_FindFinal"
    $guardName = "${prefix}_FindGuard"
    $failure = {
        param([string]$Code, [object]$After = @{})
        @{
            type = 'SetVariable'; runAfter = $After
            inputs = @{ name = 'Outcome'; value = @{ category = 920940003; code = $Code } }
        }
    }
    $lookup = New-EngineApiAction 'ListRecords' @{
        entityName = 'awe_operationresults'
        '$filter' = "@concat('awe_operationresultid eq ',variables('Canonical')?['operationId'])"
        '$top' = 1
    }
    $noFinal = if ($Operation -eq 'Start') {
        @{ "${prefix}_NoFinal" = & $failure 'StartCommitUnconfirmed' }
    } else {
        $guard = New-EngineApiAction 'ListRecords' @{
            entityName = 'awe_histories'
            '$select' = 'awe_historyid,_awe_instance_value,awe_decision,awe_revision'
            '$filter' = "@concat('awe_historyid eq ',variables('Canonical')?['commitSlotId'])"
            '$top' = 1
        }
        [ordered]@{
            $guardName = $guard
            "${prefix}_GuardReadFailed" = & $failure 'CommitGuardLookupFailed' @{ $guardName = @('Failed', 'TimedOut') }
            "${prefix}_GuardFound" = @{
                type = 'If'; runAfter = @{ $guardName = @('Succeeded') }
                expression = "@not(empty(outputs('$guardName')?['body/value']))"
                actions = @{
                    "${prefix}_GuardTarget" = @{
                        type = 'If'; runAfter = @{}
                        expression = "@and(equals(toLower(coalesce(first(outputs('$guardName')?['body/value'])?['_awe_instance_value'],'')),variables('Canonical')?['instanceId']),equals(first(outputs('$guardName')?['body/value'])?['awe_decision'],920940001),equals(first(outputs('$guardName')?['body/value'])?['awe_revision'],add(variables('Canonical')?['expectedRevision'],1)))"
                        actions = @{
                            "${prefix}_Conflict" = @{
                                type = 'SetVariable'; runAfter = @{}
                                inputs = @{ name = 'Rejection'; value = @{
                                    code = 'StateConflict'
                                    instanceId = "@variables('Canonical')?['instanceId']"
                                } }
                            }
                        }
                        else = @{ actions = @{ "${prefix}_WrongGuard" = & $failure 'CommitGuardIdentityMismatch' } }
                    }
                }
                else = @{ actions = @{ "${prefix}_NoGuard" = & $failure 'ApprovalCommitUnconfirmed' } }
            }
        }
    }
    [ordered]@{
        $lookupName = $lookup
        "${prefix}_FinalReadFailed" = & $failure 'CommitResultLookupFailed' @{ $lookupName = @('Failed', 'TimedOut') }
        "${prefix}_FinalFound" = @{
            type = 'If'; runAfter = @{ $lookupName = @('Succeeded') }
            expression = "@not(empty(outputs('$lookupName')?['body/value']))"
            actions = New-EngineReplayActions -Prefix "${prefix}_Replay" -LookupAction $lookupName
            else = @{ actions = $noFinal }
        }
    }
}
