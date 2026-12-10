. (Join-Path $PSScriptRoot 'RequestActions.ps1')

function New-EngineApprovalActions {
    $read = New-EngineApiAction 'ListRecords' @{
        entityName = 'awe_instances'
        '$select' = 'awe_instanceid,_awe_applicant_value,_awe_approver_value,_awe_routeversion_value,awe_status,awe_revision,awe_commitslotid'
        '$filter' = "@concat('awe_instanceid eq ',variables('Canonical')?['instanceId'])"
        '$top' = 1
    }
    $row = "first(outputs('Read_ApprovalInstance')?['body/value'])"
    $applicant = "toLower(coalesce(${row}?['_awe_applicant_value'],''))"
    $approver = "toLower(coalesce(${row}?['_awe_approver_value'],''))"
    $routeVersion = "coalesce(${row}?['_awe_routeversion_value'],'')"
    $slot = "coalesce(${row}?['awe_commitslotid'],'')"
    $applicantValid = New-EngineGuidPredicate "${row}?['_awe_applicant_value']"
    $approverValid = New-EngineGuidPredicate "${row}?['_awe_approver_value']"
    $routeValid = New-EngineGuidPredicate "${row}?['_awe_routeversion_value']"
    $slotValid = New-EngineGuidPredicate "${row}?['awe_commitslotid']"
    $authorized = "@and(equals($approver,variables('Caller')),not(equals($applicant,variables('Caller'))))"
    $valid = "@and($applicantValid,$approverValid,$routeValid,$slotValid,not(equals($applicant,$approver)),equals(toLower(coalesce(${row}?['awe_instanceid'],'')),variables('Canonical')?['instanceId']),contains(createArray(920940000,920940001),${row}?['awe_status']),greaterOrEquals(coalesce(${row}?['awe_revision'],-1),1),less(coalesce(${row}?['awe_revision'],2147483647),2147483647))"
    $current = "@and(equals(${row}?['awe_status'],920940000),equals(${row}?['awe_revision'],variables('Canonical')?['expectedRevision']),equals(toLower($slot),variables('Canonical')?['commitSlotId']))"
    $fail = {
        param([int]$Category, [string]$Code, [object]$After = @{})
        @{ type = 'SetVariable'; runAfter = $After; inputs = @{ name = 'Outcome'; value = @{ category = $Category; code = $Code } } }
    }
    [ordered]@{
        Read_ApprovalInstance = $read
        Instance_ReadFailed = & $fail 920940003 'InstanceLookupFailed' @{ Read_ApprovalInstance = @('Failed', 'TimedOut') }
        Instance_Found = @{
            type = 'If'; runAfter = @{ Read_ApprovalInstance = @('Succeeded') }
            expression = "@not(empty(outputs('Read_ApprovalInstance')?['body/value']))"
            actions = @{
                Approval_Authorized = @{
                    type = 'If'; runAfter = @{}; expression = $authorized
                    actions = @{
                        Approval_StateValid = @{
                            type = 'If'; runAfter = @{}; expression = $valid
                            actions = @{
                                Approval_Current = @{
                                    type = 'If'; runAfter = @{}; expression = $current
                                    actions = [ordered]@{
                                        Save_ApprovalSnapshot = @{
                                            type = 'SetVariable'; runAfter = @{}
                                            inputs = @{ name = 'Snapshot'; value = @{
                                                routeVersionId = "@toLower($routeVersion)"
                                                revision = "@${row}?['awe_revision']"
                                            } }
                                        }
                                        Mark_ApprovalReady = @{
                                            type = 'SetVariable'; runAfter = @{ Save_ApprovalSnapshot = @('Succeeded') }
                                            inputs = @{ name = 'ApprovalReady'; value = $true }
                                        }
                                    }
                                    else = @{ actions = @{
                                        Reject_StateConflict = @{
                                            type = 'SetVariable'; runAfter = @{}
                                            inputs = @{ name = 'Rejection'; value = @{
                                                code = 'StateConflict'
                                                instanceId = "@variables('Canonical')?['instanceId']"
                                                status = "@${row}?['awe_status']"
                                                revision = "@${row}?['awe_revision']"
                                                commitSlotId = "@toLower($slot)"
                                            } }
                                        }
                                    } }
                                }
                            }
                            else = @{ actions = @{ Invalid_ApprovalState = & $fail 920940003 'InvalidProtectedState' } }
                        }
                    }
                    else = @{ actions = @{ Forbidden_Approval = & $fail 920940002 'Forbidden' } }
                }
            }
            else = @{ actions = @{ Missing_ApprovalInstance = & $fail 920940002 'Forbidden' } }
        }
    }
}
