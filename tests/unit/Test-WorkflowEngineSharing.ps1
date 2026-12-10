$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\..\solutions\workflow-engine\SharingActions.ps1')

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$actions = New-EngineSharingActions
$id = $actions.Share_InstanceIdValid
Assert-True ($id.expression -match "Outcome.*instanceId" -and $id.expression -match 'length') 'The applied instance ID must be validated before lookup'
Assert-True ($id.else.actions.Share_InvalidInstanceId.inputs.value.category -eq 920940003) 'Invalid instance identity must be retryable'
$found = $id.actions.Share_InstanceFound
Assert-True ($found.expression -match 'length' -and $found.else.actions.Share_MissingInstance.inputs.value.category -eq 920940003) 'Sharing requires exactly one protected instance'
Assert-True ($id.actions.Share_ReadFailed.inputs.value.category -eq 920940003) 'Instance lookup failure must be retryable'
$participants = $found.actions.Share_ParticipantsValid
Assert-True ($participants.expression -match '_awe_applicant_value' -and $participants.expression -match '_awe_approver_value' -and $participants.expression -match "variables\('Caller'\)") 'Sharing must validate stored participants and the original actor'
Assert-True ($participants.else.actions.Share_InvalidParticipants.inputs.value.category -eq 920940003) 'Corrupt participants must not grant access'
foreach ($name in @('Applicant', 'Approver')) {
    $grant = $participants.actions["Share_Grant$name"]
    Assert-True ($grant.inputs.host.operationId -eq 'PerformUnboundAction') 'Sharing must use the Dataverse unbound action'
    Assert-True ($grant.inputs.parameters.actionName -eq 'GrantAccess') 'Sharing must grant access'
    Assert-True ($grant.inputs.parameters['item/Target'] -match 'awe_instances' -and $grant.inputs.parameters['item/Target'] -match 'Outcome') 'Sharing must target the applied instance'
    $access = $grant.inputs.parameters['item/PrincipalAccess']
    Assert-True ($access.AccessMask -eq 'ReadAccess' -and $access.Principal['@@odata.type'] -eq 'Microsoft.Dynamics.CRM.systemuser') 'Sharing must grant only user read access'
    Assert-True ($access.Principal.systemuserid -match "_awe_$($name.ToLowerInvariant())_value") 'Sharing must use the protected participant, not caller input'
    $failed = $participants.actions["Share_${name}Failed"]
    Assert-True ($failed.inputs.value.category -eq 920940003 -and ($failed.runAfter["Share_Grant$name"] -join ',') -eq 'Failed,TimedOut') 'A failed grant must not return success'
}
Assert-True (($participants.actions.Share_GrantApprover.runAfter.Share_GrantApplicant -join ',') -eq 'Succeeded') 'The second participant must only be shared after the first succeeds'
Write-Host 'PASS: protected participant sharing and retryable grant failures.'
