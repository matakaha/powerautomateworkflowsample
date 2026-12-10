. (Join-Path $PSScriptRoot 'CommitActions.ps1')

function New-EngineAttemptActions {
    $owner = "toLower(coalesce(variables('RequestRow')?['_createdonbehalfby_value'],variables('RequestRow')?['_createdby_value'],''))"
    $outcome = "variables('Outcome')"
    $valid = "@and(not(empty($owner)),contains(createArray(920940000,920940001,920940002,920940003),${outcome}?['category']),not(empty(${outcome}?['code'])),if(equals(${outcome}?['category'],920940000),and(equals(${outcome}?['code'],'Applied'),not(empty(${outcome}?['instanceId'])),not(empty(${outcome}?['commitSlotId'])),greaterOrEquals(coalesce(${outcome}?['revision'],-1),1),contains(createArray(920940000,920940001),${outcome}?['status'])),not(equals(${outcome}?['code'],'Applied'))))"
    $create = New-EngineApiAction 'CreateRecord' @{
        entityName = 'awe_attemptresults'
        'item/awe_attemptresultid' = "@triggerBody()?['awe_requestid']"
        'item/awe_name' = 'Workflow attempt result'
        'item/ownerid@odata.bind' = "@concat('/systemusers(',$owner,')')"
        'item/awe_operationid' = "@toLower(coalesce(variables('RequestRow')?['awe_operationid'],''))"
        'item/awe_category' = "@${outcome}?['category']"
        'item/awe_code' = "@${outcome}?['code']"
        'item/awe_instanceid' = "@${outcome}?['instanceId']"
        'item/awe_status' = "@${outcome}?['status']"
        'item/awe_revision' = "@${outcome}?['revision']"
        'item/awe_commitslotid' = "@${outcome}?['commitSlotId']"
    }
    $find = New-EngineApiAction 'ListRecords' @{
        entityName = 'awe_attemptresults'
        '$select' = 'awe_attemptresultid,_ownerid_value'
        '$filter' = "@concat('awe_attemptresultid eq ',triggerBody()?['awe_requestid'])"
        '$top' = 1
    }
    $find.runAfter = @{ Create_AttemptResult = @('Failed', 'TimedOut') }
    $stop = {
        param([string]$Code, [string]$Message, [object]$After = @{})
        @{
            type = 'Terminate'; runAfter = $After
            inputs = @{ runStatus = 'Failed'; runError = @{ code = $Code; message = $Message } }
        }
    }
    [ordered]@{
        Attempt_Valid = @{
            type = 'If'; expression = $valid; runAfter = @{}
            actions = [ordered]@{
                Create_AttemptResult = $create
                Find_AttemptResult = $find
                Attempt_Found = @{
                    type = 'If'; runAfter = @{ Find_AttemptResult = @('Succeeded') }
                    expression = "@not(empty(outputs('Find_AttemptResult')?['body/value']))"
                    actions = @{
                        Attempt_Owner = @{
                            type = 'If'; runAfter = @{}
                            expression = "@equals(toLower(coalesce(first(outputs('Find_AttemptResult')?['body/value'])?['_ownerid_value'],'')),$owner)"
                            actions = @{
                                Existing_Attempt = @{ type = 'Compose'; runAfter = @{}; inputs = 'Existing immutable attempt result retained.' }
                            }
                            else = @{ actions = @{
                                Wrong_AttemptOwner = & $stop 'AttemptOwnerMismatch' 'Existing attempt result belongs to another principal.'
                            } }
                        }
                    }
                    else = @{ actions = @{
                        Missing_Attempt = & $stop 'AttemptPersistenceFailure' 'Attempt result creation failed and no existing result was found.'
                    } }
                }
                Attempt_LookupFailed = & $stop 'AttemptLookupFailure' 'Cannot confirm whether an attempt result exists.' @{ Find_AttemptResult = @('Failed', 'TimedOut') }
            }
            else = @{ actions = @{
                Invalid_Attempt = & $stop 'InvalidAttemptOutcome' 'No trustworthy response owner or valid result is available.'
            } }
        }
    }
}
