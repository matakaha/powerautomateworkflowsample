. (Join-Path $PSScriptRoot 'CommitActions.ps1')

function New-EngineGuidPredicate {
    param([Parameter(Mandatory)][string]$Expression)
    $value = "toLower(coalesce($Expression,''))"
    $hex = "replace($value,'-','')"
    $remaining = $hex
    foreach ($character in '0123456789abcdef'.ToCharArray()) {
        $remaining = "replace($remaining,'$character','')"
    }
    $checks = @(
        "equals(length($value),36)",
        "equals(length($hex),32)",
        "empty($remaining)",
        "not(equals($value,'00000000-0000-0000-0000-000000000000'))"
    )
    foreach ($index in @(8, 13, 18, 23)) {
        $checks += "equals(substring(concat($value,'                                    '),$index,1),'-')"
    }
    'and(' + ($checks -join ',') + ')'
}

function New-EngineRequestActions {
    $row = "outputs('Get_Request')?['body']"
    $caller = "${row}?['_createdby_value']"
    $operation = "${row}?['awe_operation']"
    $instance = "${row}?['awe_instanceid']"
    $slot = "${row}?['awe_commitslotid']"
    $classification = "trim(coalesce(${row}?['awe_classification'],''))"
    $reference = "coalesce(${row}?['awe_externalreference'],'')"
    $operationValid = New-EngineGuidPredicate "${row}?['awe_operationid']"
    $instanceValid = New-EngineGuidPredicate $instance
    $slotValid = New-EngineGuidPredicate $slot
    $direct = "@and(not(empty($caller)),empty(${row}?['_createdonbehalfby_value']),equals(${row}?['_ownerid_value'],$caller))"
    $valid = "@and($operationValid,if(equals($operation,920940000),and(not(empty($classification)),not(empty(trim($reference))),empty($instance),empty($slot),equals(${row}?['awe_expectedrevision'],null)),if(equals($operation,920940001),and($instanceValid,$slotValid,greaterOrEquals(coalesce(${row}?['awe_expectedrevision'],-1),1),empty($classification),empty($reference)),false)))"
    $get = New-EngineApiAction 'GetItem' @{
        entityName = 'awe_requests'
        recordId = "@triggerBody()?['awe_requestid']"
        '$select' = 'awe_operationid,awe_operation,awe_instanceid,awe_commitslotid,awe_expectedrevision,awe_classification,awe_externalreference,_createdby_value,_createdonbehalfby_value,_ownerid_value'
    }
    $getCaller = New-EngineApiAction 'GetItem' @{
        entityName = 'systemusers'
        recordId = "@$caller"
        '$select' = 'isdisabled,accessmode,applicationid'
    }
    $outcome = {
        param([int]$Category, [string]$Code, [object]$After = @{})
        @{ type = 'SetVariable'; runAfter = $After; inputs = @{ name = 'Outcome'; value = @{ category = $Category; code = $Code } } }
    }
    [ordered]@{
        Get_Request = $get
        Request_ReadFailed = & $outcome 920940003 'RequestReadFailed' @{ Get_Request = @('Failed', 'TimedOut') }
        Save_RequestRow = @{
            type = 'SetVariable'; runAfter = @{ Get_Request = @('Succeeded') }
            inputs = @{ name = 'RequestRow'; value = "@outputs('Get_Request')?['body']" }
        }
        Mark_RequestLoaded = @{
            type = 'SetVariable'; runAfter = @{ Save_RequestRow = @('Succeeded') }
            inputs = @{ name = 'RequestLoaded'; value = $true }
        }
        Direct_Request = @{
            type = 'If'; expression = $direct; runAfter = @{ Mark_RequestLoaded = @('Succeeded') }
            actions = [ordered]@{
                Get_Caller = $getCaller
                Caller_ReadFailed = & $outcome 920940003 'CallerReadFailed' @{ Get_Caller = @('Failed', 'TimedOut') }
                Caller_Eligible = @{
                    type = 'If'; runAfter = @{ Get_Caller = @('Succeeded') }
                    expression = "@and(equals(outputs('Get_Caller')?['body/isdisabled'],false),equals(outputs('Get_Caller')?['body/accessmode'],0),empty(outputs('Get_Caller')?['body/applicationid']))"
                    actions = [ordered]@{
                        Set_Caller = @{
                            type = 'SetVariable'; runAfter = @{}
                            inputs = @{ name = 'Caller'; value = "@toLower($caller)" }
                        }
                        Valid_Request = @{
                            type = 'If'; expression = $valid; runAfter = @{ Set_Caller = @('Succeeded') }
                            actions = @{
                                Canonical = @{
                                    type = 'Compose'; runAfter = @{}
                                    inputs = @{
                                        operationId = "@toLower(${row}?['awe_operationid'])"
                                        operation = "@$operation"
                                        instanceId = "@if(equals($operation,920940001),toLower($instance),null)"
                                        commitSlotId = "@if(equals($operation,920940001),toLower($slot),null)"
                                        expectedRevision = "@${row}?['awe_expectedrevision']"
                                        classification = "@if(equals($operation,920940000),toLower($classification),null)"
                                        externalReference = "@if(equals($operation,920940000),$reference,null)"
                                    }
                                }
                                Save_Canonical = @{
                                        type = 'SetVariable'; runAfter = @{ Canonical = @('Succeeded') }
                                        inputs = @{ name = 'Canonical'; value = "@outputs('Canonical')" }
                                }
                                Mark_CanonicalReady = @{
                                        type = 'SetVariable'; runAfter = @{ Save_Canonical = @('Succeeded') }
                                        inputs = @{ name = 'CanonicalReady'; value = $true }
                                }
                            }
                            else = @{ actions = @{ Invalid_Request = & $outcome 920940002 'InvalidRequest' } }
                        }
                    }
                    else = @{ actions = @{ Ineligible_Caller = & $outcome 920940002 'Forbidden' } }
                }
            }
            else = @{ actions = @{ Invalid_Origin = & $outcome 920940002 'Forbidden' } }
        }
    }
}
