. (Join-Path $PSScriptRoot 'RequestActions.ps1')

function New-EngineSharingActions {
    $failure = {
        param([string]$Code, [object]$After = @{})
        @{
            type = 'SetVariable'; runAfter = $After
            inputs = @{ name = 'Outcome'; value = @{ category = 920940003; code = $Code } }
        }
    }
    $instanceId = "toLower(coalesce(variables('Outcome')?['instanceId'],''))"
    $instanceIdValid = New-EngineGuidPredicate "variables('Outcome')?['instanceId']"
    $read = New-EngineApiAction 'ListRecords' @{
        entityName = 'awe_instances'
        '$select' = 'awe_instanceid,_awe_applicant_value,_awe_approver_value'
        '$filter' = "@concat('awe_instanceid eq ',$instanceId)"
        '$top' = 1
    }
    $row = "first(outputs('Share_ReadInstance')?['body/value'])"
    $applicant = "toLower(coalesce(${row}?['_awe_applicant_value'],''))"
    $approver = "toLower(coalesce(${row}?['_awe_approver_value'],''))"
    $applicantValid = New-EngineGuidPredicate "${row}?['_awe_applicant_value']"
    $approverValid = New-EngineGuidPredicate "${row}?['_awe_approver_value']"
    $valid = "@and(equals(toLower(coalesce(${row}?['awe_instanceid'],'')),$instanceId),$applicantValid,$approverValid,not(equals($applicant,$approver)),if(equals(variables('Canonical')?['operation'],920940000),equals($applicant,variables('Caller')),if(equals(variables('Canonical')?['operation'],920940001),equals($approver,variables('Caller')),false)))"
    $makeGrant = {
        param([string]$Principal)
        New-EngineApiAction 'PerformUnboundAction' @{
            actionName = 'GrantAccess'
            'item/Target' = "@concat('awe_instances(',$instanceId,')')"
            'item/PrincipalAccess' = @{
                AccessMask = 'ReadAccess'
                Principal = @{
                    '@@odata.type' = 'Microsoft.Dynamics.CRM.systemuser'
                    systemuserid = "@$Principal"
                }
            }
        }
    }
    $grantApplicant = & $makeGrant $applicant
    $grantApprover = & $makeGrant $approver
    $grantApprover.runAfter = @{ Share_GrantApplicant = @('Succeeded') }
    [ordered]@{
        Share_InstanceIdValid = @{
            type = 'If'; runAfter = @{}; expression = "@$instanceIdValid"
            actions = [ordered]@{
                Share_ReadInstance = $read
                Share_ReadFailed = & $failure 'ShareInstanceLookupFailed' @{ Share_ReadInstance = @('Failed', 'TimedOut') }
                Share_InstanceFound = @{
                    type = 'If'; runAfter = @{ Share_ReadInstance = @('Succeeded') }
                    expression = "@equals(length(outputs('Share_ReadInstance')?['body/value']),1)"
                    actions = @{
                        Share_ParticipantsValid = @{
                            type = 'If'; runAfter = @{}; expression = $valid
                            actions = [ordered]@{
                                Share_GrantApplicant = $grantApplicant
                                Share_ApplicantFailed = & $failure 'ApplicantSharingFailed' @{ Share_GrantApplicant = @('Failed', 'TimedOut') }
                                Share_GrantApprover = $grantApprover
                                Share_ApproverFailed = & $failure 'ApproverSharingFailed' @{ Share_GrantApprover = @('Failed', 'TimedOut') }
                            }
                            else = @{ actions = @{ Share_InvalidParticipants = & $failure 'InvalidShareParticipants' } }
                        }
                    }
                    else = @{ actions = @{ Share_MissingInstance = & $failure 'ShareInstanceMissing' } }
                }
            }
            else = @{ actions = @{ Share_InvalidInstanceId = & $failure 'InvalidShareInstanceId' } }
        }
    }
}
