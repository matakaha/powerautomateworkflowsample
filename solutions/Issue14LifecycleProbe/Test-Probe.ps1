[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot '..\Issue13AuthorizationProbe\Test-Probe.ps1')
if (-not $?) { throw 'The inherited authorization regressions failed.' }
. (Join-Path $PSScriptRoot 'Schema.ps1')
. (Join-Path $PSScriptRoot 'FlowDefinition.ps1')
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $PSScriptRoot '..\Issue13AuthorizationProbe\Build-Probe.ps1'), [ref]$tokens, [ref]$errors)
$validator = $ast.Find({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Assert-FlowActions'
}, $true)
if ($errors.Count -or $null -eq $validator) { throw 'The shared native flow validator is unavailable.' }
. ([scriptblock]::Create($validator.Extent.Text))

function Assert-LifecycleExpressions {
    param([object]$Value, [string]$Path, [System.Collections.Generic.HashSet[string]]$Names)
    if ($Value -is [System.Collections.IDictionary]) {
        foreach ($key in $Value.Keys) { Assert-LifecycleExpressions $Value[$key] ($Path + '.' + $key) $Names }
        return
    }
    if ($Value -is [array]) {
        for ($i = 0; $i -lt $Value.Count; $i++) { Assert-LifecycleExpressions $Value[$i] ($Path + '[' + $i + ']') $Names }
        return
    }
    if ($Value -isnot [string] -or -not $Value.StartsWith('@')) { return }
    if ($Value.Length -gt 8192) { throw "Generated expression exceeds the platform length limit at $Path." }
    $depth = 0
    $quoted = $false
    for ($i = 1; $i -lt $Value.Length; $i++) {
        $character = $Value[$i]
        if ($character -eq "'") {
            if ($quoted -and $i + 1 -lt $Value.Length -and $Value[$i + 1] -eq "'") { $i++; continue }
            $quoted = -not $quoted
        } elseif (-not $quoted) {
            if ($character -eq '(') { $depth++ }
            if ($character -eq ')') { $depth--; if ($depth -lt 0) { break } }
        }
    }
    if ($quoted -or $depth -ne 0) { throw "Unbalanced generated expression at $Path." }
    foreach ($match in [regex]::Matches($Value, "(?:outputs|body|actions)\('(?<action>[^']+)'\)")) {
        if (-not $Names.Contains($match.Groups['action'].Value)) { throw "Missing generated action reference at $Path." }
    }
}

$schemas = @(Get-LifecycleSchemas)
if ($schemas.Count -ne 7 -or @($schemas | Where-Object OwnershipType -eq 'OrganizationOwned').Count -ne 2) {
    throw 'Lifecycle configuration must be isolated from the five protected request/engine tables.'
}
foreach ($synchronize in @($false, $true)) {
    $flow = New-LifecycleFlow -RequestFilter "p14_route eq 'A'" -EnableSynchronization $synchronize
    $names = [System.Collections.Generic.HashSet[string]]::new()
    Assert-FlowActions $flow.properties.definition.actions 0 $names
    Assert-LifecycleExpressions $flow 'flow' $names
    $actions = $flow.properties.definition.actions
    foreach ($prefix in @('Start', 'Query', 'Early', 'Recovered', 'ConflictRace')) {
        $stored = Get-LifecycleAction $actions ($prefix + '_Stored')
        if ('Start' -notin $stored.inputs.schema.properties.request.properties.decision.enum -or
            'NoRoute' -notin $stored.inputs.schema.properties.result.properties.code.enum) {
            throw 'Rejected starts must remain readable by their originator without a created instance.'
        }
        if ($prefix -ne 'Query') {
            $comparison = Get-LifecycleAction $actions ($prefix + '_Return')
            foreach ($field in @('cycleId', 'classification', 'applicationRef')) {
                if (-not ($comparison.expression | ConvertTo-Json -Depth 20 -Compress).Contains("['$field']")) {
                    throw 'Replay matching omitted a lifecycle request field.'
                }
            }
        }
    }
    $public = (Get-LifecycleAction $actions 'History_Items').inputs.select
    $expectedFields = @('stageId', 'actorId', 'decision', 'reason', 'receivedAt', 'cycleId', 'cycleNumber', 'routeVersionId')
    if ($public.Count -ne $expectedFields.Count -or @($public.Keys | Where-Object { $_ -notin $expectedFields }).Count -ne 0 -or
        @($public.Values | Where-Object { $_ -match "\['(operationId|audit)'\]$" }).Count -ne 0) {
        throw 'Public lifecycle history must not expose internal Final envelopes or operation IDs.'
    }
    $guard = (Get-LifecycleAction $actions 'Current_Stage').expression
    if (-not $guard.Contains("['cycleId']")) { throw 'A stale cycle must not advance a current stage.' }
    $advance = (Get-LifecycleAction $actions 'New_State').inputs
    foreach ($field in @('routeId', 'routeVersionId', 'routeVersionNumber', 'classification', 'applicationRef', 'approverIds')) {
        if ($advance[$field] -ne "@variables('Snapshot')?['$field']") { throw 'Progression must preserve the started route snapshot.' }
    }
    $commit = Get-LifecycleAction $actions 'Commit_Start'
    if ($commit.actions.Count -ne 3 -or $commit.type -ne 'Changeset') { throw 'Start must atomically create state, history and Final result.' }
    if ((Get-LifecycleAction $actions 'Set_Rejected').inputs.value.code -ne "@variables('Rejection')?['code']") {
        throw 'A newly persisted route rejection must return its actual route error, not the inherited Conflict constant.'
    }
    $versionGuard = Get-LifecycleAction $actions 'Parse_Binding_Version'
    $versionLookup = Get-LifecycleAction $actions 'Read_Route_Version'
    if ((Get-LifecycleAction $actions 'Binding_Has_Version').expression -ne
        ('@' + (New-LifecycleUuidPredicate "variables('SelectedBinding')?['p14_versionkey']")) -or
        'Succeeded' -notin $versionLookup.runAfter.Parse_Binding_Version -or
        -not $versionLookup.inputs.parameters.'$filter'.Contains("body('Parse_Binding_Version')")) {
        throw 'Configuration version identifiers must pass strict GUID validation before entering an OData filter.'
    }
    foreach ($name in @('Check_Request_Identifiers', 'Check_Assignment_Identifiers')) {
        $check = Get-LifecycleAction $actions $name
        if ($check.type -ne 'Select' -or $check.inputs.select -ne ('@' + (New-LifecycleUuidPredicate 'item()'))) {
            throw 'Request and configured user identifiers require native GUID predicates before database queries.'
        }
    }
    if (($flow | ConvertTo-Json -Depth 100 -Compress) -match '"pattern(?:Properties)?"\s*:') {
        throw 'OpenApiConnection flows cannot activate ParseJson schemas containing unsupported pattern properties.'
    }
    foreach ($name in @('Route_Lookup_Error', 'Route_User_Lookup_Error')) {
        if ((Get-LifecycleAction $actions $name).inputs.value.code -ne 'TechnicalError') {
            throw 'Unexpected Dataverse lookup failures must not become fixed invalid-configuration results.'
        }
    }
    if (-not (Get-LifecycleAction $actions 'Read_Instance').expression.Contains("'GetResult'") -or
        $actions.Result_Query.expression.Contains("variables('AuthorizedTarget')")) {
        throw 'An originator must be able to recover a rejected start even though no instance was created.'
    }
}
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $PSScriptRoot 'Invoke-Probe.ps1'), [ref]$tokens, [ref]$errors)
foreach ($name in @('Get-LifecycleCanonicalRequest', 'Test-SameBusinessResult', 'New-Workflow', 'New-RouteVersion', 'New-RouteBinding', 'Assert-LifecycleHistory', 'Set-ConfigurationAccess', 'Start-LifecycleDirectHttp')) {
    $inputAst = if ($name -eq 'Test-SameBusinessResult') {
        [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $PSScriptRoot '..\Probe.Client.ps1'), [ref]$tokens, [ref]$errors)
    } else { $ast }
    $function = $inputAst.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
    }, $true)
    if ($errors.Count -or $null -eq $function) { throw 'The independent lifecycle observation helper is unavailable.' }
    . ([scriptblock]::Create($function.Extent.Text))
}
$zeroId = $script:LifecycleZeroId
$request = @{
    operationId = 'AAAAAAAA-0000-0000-0000-000000000001'; instanceId = 'AAAAAAAA-0000-0000-0000-000000000002'
    decision = 'Start'; classification = '  SiNgLe  '; applicationRef = 'Opaque CASE-Sensitive Reference'
}
$canonical = Get-LifecycleCanonicalRequest $request 'AAAAAAAA-0000-0000-0000-000000000003'
$stored = @'
{"operationId":"aaaaaaaa-0000-0000-0000-000000000001","instanceId":"aaaaaaaa-0000-0000-0000-000000000002",
"stageId":"aaaaaaaa-0000-0000-0000-000000000002","actorId":"aaaaaaaa-0000-0000-0000-000000000003",
"expectedRevision":0,"decision":"Start","reason":"","cycleId":"00000000-0000-0000-0000-000000000000",
"classification":"single","applicationRef":"Opaque CASE-Sensitive Reference"}
'@ | ConvertFrom-Json -AsHashtable
if (-not (Test-SameBusinessResult $canonical $stored)) { throw 'The observation oracle does not match canonical start normalization.' }
foreach ($field in @('stageId', 'cycleId', 'reason', 'classification', 'applicationRef', 'expectedRevision')) {
    $different = $stored.Clone()
    $different[$field] = if ($field -eq 'expectedRevision') { [long]1 } else { 'different' }
    if (Test-SameBusinessResult $canonical $different) { throw 'The independent Final comparison accepted mismatched lifecycle content.' }
}
$report = @{
    classificationPrefix = 'first-run-'; fixtures = [System.Collections.Generic.List[object]]::new()
    versions = [System.Collections.Generic.List[object]]::new(); bindings = [System.Collections.Generic.List[object]]::new()
}
$priorFixtures = 0; $priorVersions = 0; $priorBindings = 0
function Save-Report {}
function Invoke-Dv {
    param($Method, $Path, $Body)
    if ($Method -eq 'Post') { $script:capturedLifecycleBody = $Body }
    if ($Method -eq 'Get') { @{ '@odata.etag' = 'synthetic-offline-etag' } }
}
function Assert-Probe { param([bool]$Condition, [string]$Name) if (-not $Condition) { throw "Lifecycle observation regression: $Name" } }
try {
    $fixture = New-Workflow 'Classification' '  SiNgLe  '
    $binding = New-RouteBinding 'single' '00000000-0000-0000-0000-000000000001'
    if ($fixture.classification.Trim().ToLowerInvariant() -cne $script:capturedLifecycleBody.p14_classification) {
        throw 'Generated requests must preserve whitespace/case testing while selecting their own run-scoped binding.'
    }
    $report.classificationPrefix = 'second-run-'
    $later = New-Workflow 'Classification' 'single'
    if ($later.classification.Trim().ToLowerInvariant() -ceq $binding.classification) {
        throw 'A repeat measurement must not accidentally match the previous run configuration.'
    }
    foreach ($case in @(
        @{ Users = @(); Count = 0 }, @{ Users = @('first'); Count = 1 },
        @{ Users = @('first', 'second'); Count = 2 }, @{ Users = @(,@('first', 'second')); Count = 1; Nested = $true }
    )) {
        New-RouteVersion 'Shape regression' $case.Users | Out-Null
        $payload = $script:capturedLifecycleBody.p14_payload | ConvertFrom-Json -AsHashtable
        if ($payload.approverIds -isnot [array] -or $payload.approverIds.Count -ne $case.Count -or
            ($case.Nested -and $payload.approverIds[0] -isnot [array])) {
            throw 'Route fixture serialization must preserve zero/one/multiple and invalid nested approver arrays.'
        }
    }
    $events = @()
    $entries = @()
    foreach ($decision in @('Start', 'Approve')) {
        $final = @{
            phase = 'Final'
            request = @{ decision = $decision; stageId = 'internal-start-or-stage'; actorId = 'actor'; reason = ''; operationId = 'private' }
            result = @{ stageId = 'first-public-stage'; cycleId = 'cycle'; cycleNumber = 1; routeVersionId = 'version' }
            audit = @{ receivedAt = 'synthetic-time'; runId = 'private-run' }
        }
        if ($decision -eq 'Approve') { $final.request.stageId = 'first-public-stage' }
        $events += @{ id = $decision; payload = $final | ConvertTo-Json -Depth 10 -Compress }
        $entries += @{
            stageId = 'first-public-stage'; actorId = 'actor'; decision = $decision; reason = ''
            receivedAt = 'synthetic-time'; cycleId = 'cycle'; cycleNumber = [long]1; routeVersionId = 'version'
        }
    }
    Assert-LifecycleHistory $entries $events
    foreach ($invalid in @($final, ($entries[0] + @{ operationId = 'private' }))) {
        $rejected = $false
        try { Assert-LifecycleHistory @($invalid) @($events[0]) } catch {
            if (-not $_.Exception.Message.StartsWith('Lifecycle observation regression: ')) { throw }
            $rejected = $true
        }
        if (-not $rejected) { throw 'Lifecycle history must reject raw Finals and extra private fields.' }
    }
} finally {
    Remove-Item Function:\Save-Report
    Remove-Item Function:\Invoke-Dv
    Remove-Item Function:\Assert-Probe
}
$setup = @{
    users = @{ Unrelated = @{ userId = 'synthetic-user' } }; configurationRoleId = 'synthetic-role'
    callerPrivileges = @(@{ PrivilegeId = 'shared-platform' })
    configurationPrivileges = @(@{ PrivilegeId = 'shared-platform' }) + @(1..5 | ForEach-Object { @{ PrivilegeId = "config-$_" } })
}
$report = @{
    configurationRoleAdded = $true; directHttpAttempts = 0
    configurationAccessTransitions = [System.Collections.Generic.List[object]]::new()
}
$priorDirectHttpAttempts = 0
$script:mockConfigurationAssigned = $true
$script:mockCallerReads = 0
function Save-Report {}
function Start-Sleep { param($Seconds) }
function Invoke-Dv {
    param($Method, $Path, $Body)
    if ($Method -eq 'Delete') { $script:mockConfigurationAssigned = $false; return }
    if ($Path.Contains('systemuserroles_association')) {
        return @{ value = $(if ($script:mockConfigurationAssigned) { @(@{ roleid = 'synthetic-role' }) } else { @() }) }
    }
    if ($Path.Contains('RetrieveUserPrivileges')) { return @{ RolePrivileges = @() } }
    if ($Path.StartsWith('p14_routebindings?')) {
        $script:mockCallerReads++
        if ($script:mockCallerReads -le 2) { return @{ value = @() } }
        throw [Microsoft.PowerShell.Commands.HttpResponseException]::new(
            'Synthetic offline permission denial', [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::Forbidden))
    }
    throw 'Unexpected offline permission-reconciliation call.'
}
try {
    Set-ConfigurationAccess $false
    if ($script:mockConfigurationAssigned -or $script:mockCallerReads -ne 3 -or $report.directHttpAttempts -ne 3 -or
        -not $report.configurationAccessTransitions[0].reconciled) {
        throw 'Role removal must wait for actual caller denial, not only association removal or effective-privilege metadata.'
    }
} finally {
    Remove-Item Function:\Save-Report
    Remove-Item Function:\Start-Sleep
    Remove-Item Function:\Invoke-Dv
}
foreach ($case in @(
    @{ File = 'Setup-Probe.ps1'; Arguments = @{ PriorSetupReportPath = 'unused'; ConnectionName = 'unused'; OutputPath = 'unused'; ConfirmedEnvironmentChange = $false; ConfirmedPlatformPrivileges = $false }; Error = 'Explicit environment-change and retained-platform-privilege approval are required.' },
    @{ File = 'Setup-Probe.ps1'; Arguments = @{ PriorSetupReportPath = 'unused'; ConnectionName = 'unused'; OutputPath = 'unused'; ConfirmedEnvironmentChange = $true; ConfirmedPlatformPrivileges = $false }; Error = 'Explicit environment-change and retained-platform-privilege approval are required.' },
    @{ File = 'Invoke-Probe.ps1'; Arguments = @{ SetupReportPath = 'unused'; AuthCacheRoot = 'unused'; OutputPath = 'unused'; ConfirmedMeasurement = $false }; Error = 'Explicit lifecycle-measurement approval is required.' },
    @{ File = 'Cleanup-Probe.ps1'; Arguments = @{ SetupReportPath = 'unused'; MeasurementReports = @('unused'); OutputPath = 'unused'; ConfirmedEnvironmentChange = $false }; Error = 'Explicit lifecycle cleanup approval is required.' }
)) {
    $rejected = $false
    $arguments = $case.Arguments
    try { & (Join-Path $PSScriptRoot $case.File) @arguments } catch {
        if ($_.Exception.Message -cne $case.Error) { throw }
        $rejected = $true
    }
    if (-not $rejected) { throw 'Lifecycle operations require their separate explicit approvals.' }
}
$original = New-AuthorizationFlow -RequestFilter "p13_route eq 'A'"
if ('Start' -in (Get-LifecycleAction $original.properties.definition.actions 'Parse_Request').inputs.schema.properties.decision.enum -or
    (Get-LifecycleAction $original.properties.definition.actions 'History_Items').inputs.select.Count -ne 5) {
    throw 'Generating the lifecycle probe must not mutate the verified Issue 13 flow.'
}
Write-Output 'PASS: lifecycle schemas, start atomicity, fixed rejection recovery, cycle/route preservation, public history and inherited authorization regressions.'
