$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$source = Join-Path $PSScriptRoot '..\..\solutions\workflow-engine\src'
[xml]$callerRole = Get-Content -LiteralPath (Join-Path $source 'Roles\Approval Workflow Engine Caller.xml') -Raw
[xml]$executionRole = Get-Content -LiteralPath (Join-Path $source 'Roles\Approval Workflow Engine Execution.xml') -Raw
[xml]$manifest = Get-Content -LiteralPath (Join-Path $source 'Other\Solution.xml') -Raw

$callerExpected = @(
    'prvCreateawe_Request',
    'prvReadawe_Request',
    'prvReadawe_AttemptResult',
    'prvReadawe_Instance',
    'prvReadawe_History'
)
$callerPrivileges = @($callerRole.SelectNodes('/Role/RolePrivileges/RolePrivilege'))
$callerActual = @($callerPrivileges | ForEach-Object { $_.GetAttribute('name') })
if ($callerActual.Count -ne $callerExpected.Count -or @($callerActual | Select-Object -Unique).Count -ne $callerExpected.Count -or
    @($callerExpected | Where-Object { $_ -notin $callerActual }).Count -ne 0) {
    throw 'Caller role must contain only the intended create/read privileges.'
}
if (@($callerPrivileges | Where-Object { $_.GetAttribute('level') -ne 'Basic' }).Count -ne 0) {
    throw 'Caller privileges must use Basic depth.'
}
$executionExpected = @{
    prvAppendToUser = 'Global'
    prvReadawe_Request = 'Global'
    prvReadawe_RouteBinding = 'Global'
    prvReadawe_RouteVersion = 'Global'
    prvReadCallbackRegistration = 'Local'
    prvCreateCallbackRegistration = 'Basic'
    prvWriteCallbackRegistration = 'Basic'
    prvReadUser = 'Global'
    prvCreateawe_Instance = 'Basic'
    prvWriteawe_Instance = 'Basic'
    prvShareawe_Instance = 'Basic'
    prvCreateawe_History = 'Basic'
    prvCreateawe_OperationResult = 'Basic'
    prvCreateawe_AttemptResult = 'Local'
    prvAssignawe_AttemptResult = 'Basic'
    prvReadawe_AttemptResult = 'Global'
}
$executionPrivileges = @($executionRole.SelectNodes('/Role/RolePrivileges/RolePrivilege'))
$executionActual = @{}
foreach ($privilege in $executionPrivileges) {
    $name = $privilege.GetAttribute('name')
    if ($executionActual.ContainsKey($name)) { throw "Duplicate execution privilege: $name" }
    $executionActual[$name] = $privilege.GetAttribute('level')
}
foreach ($name in $executionExpected.Keys) {
    if ($executionActual[$name] -ne $executionExpected[$name]) {
        throw "Execution role is missing required privilege or depth: $name"
    }
}
if ($executionActual.ContainsKey('prvReadSystemUser') -or
    $executionActual.ContainsKey('prvAppendToSystemUser')) {
    throw 'Execution role must use the Dataverse systemuser privilege names.'
}
if (@($executionActual.Keys | Where-Object { $_ -match '^prv(Delete|Write)(awe_Request|awe_History|awe_OperationResult|awe_RouteBinding|awe_RouteVersion)$' }).Count -ne 0) {
    throw 'Execution role must not delete or mutate requests, history, final results, or route configuration.'
}
foreach ($role in @($callerRole.DocumentElement, $executionRole.DocumentElement)) {
    $id = $role.GetAttribute('id')
    $component = @($manifest.SelectNodes('/ImportExportXml/SolutionManifest/RootComponents/RootComponent') |
        Where-Object { $_.GetAttribute('type') -eq '20' -and $_.GetAttribute('id') -eq $id })
    if ($component.Count -ne 1 -or $role.IsAutoAssigned -ne '0') {
        throw "Role must be explicitly included and not auto-assigned: $($role.GetAttribute('name'))"
    }
}
if (@($executionPrivileges | Where-Object {
        $_.GetAttribute('name') -match '^prv(Delete|Write)(awe_Request|awe_History|awe_OperationResult|awe_RouteBinding|awe_RouteVersion)$'
    }).Count -ne 0) {
    throw 'Execution role must preserve immutable operation, history, and route records.'
}
if (@($executionPrivileges | Where-Object { $_.GetAttribute('name') -match '^prvAppend(To)?awe_' }).Count -eq 0) {
    throw 'Execution role must support required lookups between engine records.'
}
if ($callerRole.DocumentElement.GetAttribute('name') -ne 'Approval Workflow Engine Caller' -or
    $executionRole.DocumentElement.GetAttribute('name') -ne 'Approval Workflow Engine Execution') {
    throw 'Caller role must be explicitly included and not auto-assigned.'
}
Write-Host 'PASS: caller and engine execution roles follow scoped access and immutable-write constraints.'
