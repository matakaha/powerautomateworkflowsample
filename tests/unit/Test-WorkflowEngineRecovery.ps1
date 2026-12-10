$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\..\solutions\workflow-engine\RecoveryActions.ps1')

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

foreach ($operation in @('Start', 'Approve')) {
    $prefix = "${operation}_Recovery"
    $actions = New-EngineCommitRecoveryActions -Operation $operation
    $find = $actions["${prefix}_FindFinal"].inputs.parameters
    Assert-True ($find.entityName -eq 'awe_operationresults' -and $find['$filter'] -match 'operationId') 'Recovery must first lookup the immutable final'
    Assert-True ($actions["${prefix}_FinalReadFailed"].inputs.value.category -eq 920940003) 'Final lookup failure must remain retryable'
    $found = $actions["${prefix}_FinalFound"]
    Assert-True ($found.actions["${prefix}_Replay_Owner"].expression -match '_awe_actor_value') 'Recovery must verify original actor before replay'
    if ($operation -eq 'Start') {
        Assert-True ($found.else.actions["${prefix}_NoFinal"].inputs.value.category -eq 920940003) 'Unconfirmed start must not become a fixed rejection'
    } else {
        $missing = $found.else.actions
        $guard = $missing["${prefix}_FindGuard"].inputs.parameters
        Assert-True ($guard.entityName -eq 'awe_histories' -and $guard['$filter'] -match 'commitSlotId') 'Approval must look up its commit-slot guard'
        Assert-True ($missing["${prefix}_GuardReadFailed"].inputs.value.category -eq 920940003) 'Guard lookup failure must remain retryable'
        $guardFound = $missing["${prefix}_GuardFound"]
        Assert-True ($guardFound.else.actions["${prefix}_NoGuard"].inputs.value.category -eq 920940003) 'Missing guard must not become a business rejection'
        $target = $guardFound.actions["${prefix}_GuardTarget"]
        Assert-True ($target.expression -match '_awe_instance_value' -and $target.expression -match 'instanceId' -and $target.expression -match 'awe_decision' -and $target.expression -match 'awe_revision' -and $target.expression -match 'expectedRevision') 'Conflict guard must represent approval of the requested instance and revision'
        Assert-True ($target.actions["${prefix}_Conflict"].inputs.value.code -eq 'StateConflict') 'A matching claimed slot must resolve as a conflict'
        Assert-True ($target.else.actions["${prefix}_WrongGuard"].inputs.value.category -eq 920940003) 'Wrong guard identity must remain technical'
    }
    $json = $actions | ConvertTo-Json -Depth 50 | ConvertFrom-Json -AsHashtable
    Assert-True ($json["${prefix}_FinalFound"].type -eq 'If') 'Recovery graph must serialize correctly'
}
Write-Host 'PASS: failed commit recovery and competing-slot action generation.'
