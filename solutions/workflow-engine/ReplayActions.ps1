function New-EngineReplayActions {
    param(
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z][A-Za-z0-9_]*$')][string]$Prefix,
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z][A-Za-z0-9_]*$')][string]$LookupAction
    )

    $row = "first(outputs('$LookupAction')?['body/value'])"
    $same = @(
        "equals(${row}?['awe_operation'],variables('Canonical')?['operation'])",
        "equals(toLower(coalesce(${row}?['awe_requestinstanceid'],'')),coalesce(variables('Canonical')?['instanceId'],''))",
        "equals(toLower(coalesce(${row}?['awe_requestcommitslotid'],'')),coalesce(variables('Canonical')?['commitSlotId'],''))",
        "equals(coalesce(${row}?['awe_expectedrevision'],-1),coalesce(variables('Canonical')?['expectedRevision'],-1))",
        "equals(coalesce(${row}?['awe_classification'],''),coalesce(variables('Canonical')?['classification'],''))",
        "equals(coalesce(${row}?['awe_externalreference'],''),coalesce(variables('Canonical')?['externalReference'],''))"
    )
    $outcome = @{
        category = "@${row}?['awe_category']"
        code = "@${row}?['awe_code']"
        instanceId = "@${row}?['awe_resultinstanceid']"
        status = "@${row}?['awe_status']"
        revision = "@${row}?['awe_revision']"
        commitSlotId = "@${row}?['awe_resultcommitslotid']"
    }
    $set = {
        param([object]$Value)
        @{ type = 'SetVariable'; inputs = @{ name = 'Outcome'; value = $Value }; runAfter = @{} }
    }
    $branch = {
        param([string]$Expression, [object]$Yes, [object]$No)
        @{ type = 'If'; expression = $Expression; actions = $Yes; else = @{ actions = $No }; runAfter = @{} }
    }
    $owner = "@and(not(empty(variables('Caller'))),equals(toLower(coalesce(${row}?['_awe_actor_value'],'')),variables('Caller')))"
    $identity = "@equals(toLower(coalesce(${row}?['awe_operationresultid'],'')),variables('Canonical')?['operationId'])"
    $applied = "and(equals(${row}?['awe_code'],'Applied'),not(empty(${row}?['awe_resultinstanceid'])),not(empty(${row}?['awe_resultcommitslotid'])),if(equals(${row}?['awe_operation'],920940000),and(equals(${row}?['awe_status'],920940000),equals(${row}?['awe_revision'],1)),and(equals(${row}?['awe_status'],920940001),equals(${row}?['awe_revision'],add(coalesce(${row}?['awe_expectedrevision'],-2),1)),equals(toLower(coalesce(${row}?['awe_resultinstanceid'],'')),toLower(coalesce(${row}?['awe_requestinstanceid'],''))),equals(toLower(coalesce(${row}?['awe_resultcommitslotid'],'')),toLower(coalesce(${row}?['awe_requestcommitslotid'],''))))))"
    $integrity = "@and(contains(createArray(920940000,920940001),${row}?['awe_category']),not(empty(${row}?['awe_code'])),if(equals(${row}?['awe_category'],920940000),$applied,not(equals(${row}?['awe_code'],'Applied'))))"

    [ordered]@{
        "${Prefix}_Owner" = & $branch $owner @{
            "${Prefix}_Identity" = & $branch $identity @{
                "${Prefix}_SameRequest" = & $branch ('@and(' + ($same -join ',') + ')') @{
                    "${Prefix}_Integrity" = & $branch $integrity @{
                        "${Prefix}_Replay" = & $set $outcome
                    } @{
                        "${Prefix}_Corrupt" = & $set @{ category = 920940003; code = 'StoredResultIntegrityFailure' }
                    }
                } @{
                    "${Prefix}_Mismatch" = & $set @{ category = 920940002; code = 'OperationContentMismatch' }
                }
            } @{
                "${Prefix}_IdentityError" = & $set @{ category = 920940003; code = 'StoredResultIdentityFailure' }
            }
        } @{
            "${Prefix}_Forbidden" = & $set @{ category = 920940002; code = 'Forbidden' }
        }
    }
}
