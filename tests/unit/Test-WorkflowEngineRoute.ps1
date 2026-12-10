$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\..\solutions\workflow-engine\RouteActions.ps1')

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$actions = New-EngineRouteActions
Assert-True ($actions.Read_RouteBindings.inputs.parameters['$filter'] -eq 'statecode eq 0') 'Only active bindings may be selected'
$binding = $actions.Binding_Selection
Assert-True ($binding.expression -match '@odata.nextLink') 'Incomplete binding pages must not be used'
Assert-True ($binding.else.actions.Binding_PageRequired.inputs.value.category -eq 920940003) 'Incomplete lookup must be a technical failure'
Assert-True ($binding.actions.Match_Bindings.inputs.where -match 'toLower\(trim') 'Classification must be compared canonically'
Assert-True ($binding.actions.Match_BindingsFailed.inputs.value.category -eq 920940003) 'Binding filter failure must be retryable'
$unique = $binding.actions.Unique_Binding
Assert-True ($unique.expression -match "length\(body\('Match_Bindings'\)\),1") 'A single binding is required'
Assert-True ($unique.else.actions.Binding_Absent.actions.Reject_NoRoute.inputs.value.code -eq 'NoRoute') 'Absent route must be rejected'
Assert-True ($unique.else.actions.Binding_Absent.else.actions.Reject_AmbiguousRoute.inputs.value.code -eq 'AmbiguousRoute') 'Ambiguous route must be rejected'
$resolve = $actions.Resolve_RouteVersion.actions.Binding_HasVersion
Assert-True ($resolve.expression -match '00000000-0000-0000-0000-000000000000') 'Version ID must be validated'
$version = $resolve.actions.Version_Found.actions.Version_Valid
Assert-True ($version.expression -match 'statecode' -and $version.expression -match 'awe_versionnumber' -and $version.expression -match "variables\('Caller'\)") 'Version must be valid and prohibit self-approval'
Assert-True ($version.else.actions.Reject_InvalidVersion.inputs.value.code -eq 'InvalidRoute') 'Invalid version must be rejected'
$approver = $actions.Resolve_RouteApprover.actions.Approver_Found.actions.Approver_Eligible
Assert-True ($approver.expression -match 'isdisabled' -and $approver.expression -match 'accessmode' -and $approver.expression -match 'applicationid') 'Approver must be an eligible user'
Assert-True ($approver.actions.Mark_RouteReady.inputs.value -eq $true) 'Only an eligible approver can complete route selection'
Assert-True ($actions.Binding_ReadFailed.inputs.value.category -eq 920940003 -and
    $resolve.actions.Version_ReadFailed.inputs.value.category -eq 920940003 -and
    $actions.Resolve_RouteApprover.actions.Approver_ReadFailed.inputs.value.category -eq 920940003) 'Lookup failures must remain retryable'
$json = $actions | ConvertTo-Json -Depth 50 | ConvertFrom-Json -AsHashtable
Assert-True ($json.Resolve_RouteApprover.actions.Approver_Found.type -eq 'If') 'Route graph must serialize correctly'
Write-Host 'PASS: single-approver route-selection action generation.'
