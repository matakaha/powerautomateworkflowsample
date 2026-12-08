[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SetupReportPath,
    [Parameter(Mandatory)][string[]]$MeasurementReports,
    [Parameter(Mandatory)][string]$OutputPath,
    [Parameter(Mandatory)][switch]$ConfirmedEnvironmentChange
)

$ErrorActionPreference = 'Stop'
if (-not $ConfirmedEnvironmentChange) { throw 'Explicit lifecycle cleanup approval is required.' }
if (Test-Path -LiteralPath $OutputPath) { throw 'Preserve the previous lifecycle cleanup report.' }
$setup = Get-Content -LiteralPath $SetupReportPath -Raw | ConvertFrom-Json -AsHashtable
$expectedTables = @{
    p14_request = 'p14_requests'; p14_attemptresult = 'p14_attemptresults'; p14_instance = 'p14_instances'
    p14_history = 'p14_histories'; p14_operationresult = 'p14_operationresults'
    p14_routeversion = 'p14_routeversions'; p14_routebinding = 'p14_routebindings'
}
if (([uri]$setup.environment).Scheme -ne 'https' -or $setup.entities.Count -ne $expectedTables.Count -or $setup.users.Count -ne 4) {
    throw 'Cleanup requires the exact seven recorded lifecycle tables and environment.'
}
foreach ($logical in $setup.entities.Keys) {
    $metadata = $setup.entities[$logical]
    if (-not $expectedTables.Contains($logical) -or $metadata.LogicalName -ne $logical -or
        $metadata.EntitySetName -ne $expectedTables[$logical] -or $metadata.PrimaryIdAttribute -ne ($logical + 'id')) {
        throw 'Cleanup cannot operate outside the exact lifecycle namespace.'
    }
}
$token = az account get-access-token --resource $setup.environment --query accessToken -o tsv --only-show-errors
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($token)) { throw 'Lifecycle cleanup authentication failed.' }
$base = $setup.environment + '/api/data/v9.2/'
$headers = @{ Authorization = "Bearer $token"; Accept = 'application/json'; 'OData-Version' = '4.0'; 'OData-MaxVersion' = '4.0' }
$known = @{}
$fixtures = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($metadata in $setup.entities.Values) {
    $known[$metadata.EntitySetName] = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
}
foreach ($path in $MeasurementReports) {
    $r = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
    if ($r.environment -ne $setup.environment -or $r.setupSolutionId -ne $setup.solutionId) {
        throw 'A measurement report targets another lifecycle setup.'
    }
    foreach ($f in $r.fixtures) {
        $id = ([guid]$f.id).ToString()
        $fixtures.Add($id) | Out-Null
        $known.p14_instances.Add($id) | Out-Null
        $known.p14_histories.Add($id) | Out-Null
    }
    foreach ($a in $r.attempts) {
        $known.p14_requests.Add(([guid]$a.id).ToString()) | Out-Null
        $known.p14_attemptresults.Add(([guid]$a.id).ToString()) | Out-Null
        $known.p14_operationresults.Add(([guid]$a.input.operationId).ToString()) | Out-Null
        if ($a.input.stageId) { $known.p14_histories.Add(([guid]$a.input.stageId).ToString()) | Out-Null }
    }
    foreach ($row in $r.versions) { $known.p14_routeversions.Add(([guid]$row.id).ToString()) | Out-Null }
    foreach ($row in $r.bindings) { $known.p14_routebindings.Add(([guid]$row.id).ToString()) | Out-Null }
    foreach ($row in $r.sentinels) { $known.p14_histories.Add(([guid]$row.id).ToString()) | Out-Null }
    foreach ($row in $r.directCandidates) {
        if (-not $known.Contains($row.table)) { throw 'An unexpected direct-operation table was recorded.' }
        $known[$row.table].Add(([guid]$row.id).ToString()) | Out-Null
    }
}
$report = [ordered]@{
    status = 'Incomplete'; environment = $setup.environment; deletedRows = [ordered]@{}
    deletedFlows = 0; deletedCallbacks = 0; removedRoleAssignments = 0; deletedVersionKey = $false
}

function Save-LifecycleCleanup {
    $report | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $OutputPath -Encoding utf8
}

function Invoke-LifecycleCleanup {
    param([string]$Method, [string]$Path, [object]$Body, [string]$ETag)
    $h = $headers.Clone()
    if ($ETag) { $h['If-Match'] = $ETag }
    if ($Method -eq 'Get') { $h.Consistency = 'Strong' }
    $args = @{ Method = $Method; Uri = $base + $Path; Headers = $h }
    if ($null -ne $Body) { $args.ContentType = 'application/json'; $args.Body = $Body | ConvertTo-Json -Depth 30 -Compress }
    $response = Invoke-RestMethod @args
    if ($Method -eq 'Get' -and $response.'@odata.nextLink') { throw 'Cleanup requires complete, unpaginated evidence.' }
    return $response
}

function Assert-LifecycleRoleAssignments {
    foreach ($roleId in @($setup.roleId, $setup.configurationRoleId)) {
        $allowed = if ($roleId -eq $setup.roleId) { @($setup.users.Values | ForEach-Object userId) } else { @($setup.users.Unrelated.userId) }
        foreach ($entity in @(
            @{ Set = 'systemusers'; Entity = 'systemuser'; Id = 'systemuserid'; Intersect = 'systemuserroles'; Known = $allowed },
            @{ Set = 'teams'; Entity = 'team'; Id = 'teamid'; Intersect = 'teamroles'; Known = @() }
        )) {
            $fetch = '<fetch><entity name="' + $entity.Entity + '"><attribute name="' + $entity.Id + '"/><link-entity name="' +
                $entity.Intersect + '" from="' + $entity.Id + '" to="' + $entity.Id +
                '" intersect="true"><filter><condition attribute="roleid" operator="eq" value="' + $roleId + '"/></filter></link-entity></entity></fetch>'
            $assigned = Invoke-LifecycleCleanup Get ($entity.Set + '?fetchXml=' + [uri]::EscapeDataString($fetch))
            foreach ($member in $assigned.value) {
                if ($member.($entity.Id) -notin $entity.Known) { throw 'An unexpected user or team has acquired a probe role.' }
            }
        }
    }
}

try {
    Save-LifecycleCleanup
    $solution = Invoke-LifecycleCleanup Get "solutions($($setup.solutionId))?`$select=uniquename,ismanaged,_publisherid_value"
    if ($solution.uniquename -ne 'Issue14LifecycleProbe' -or $solution.ismanaged -or $solution._publisherid_value -ne $setup.publisherId) {
        throw 'Refusing deletion of an unexpected solution.'
    }
    $parts = Invoke-LifecycleCleanup Get "solutioncomponents?`$select=componenttype,objectid&`$filter=_solutionid_value eq $($setup.solutionId)"
    foreach ($logical in $setup.entities.Keys) {
        $metadata = $setup.entities[$logical]
        $actual = Invoke-LifecycleCleanup Get "EntityDefinitions($($metadata.MetadataId))?`$select=LogicalName,EntitySetName"
        if ($actual.LogicalName -ne $logical -or $actual.EntitySetName -ne $metadata.EntitySetName -or
            $metadata.MetadataId -notin @($parts.value | Where-Object componenttype -eq 1 | ForEach-Object objectid)) {
            throw 'The table is not the recorded lifecycle solution component.'
        }
    }
    Assert-LifecycleRoleAssignments
    $flows = @(
        @{ Id = '2dfcf26e-9f7b-4a56-a6e3-1b3a5e290b84'; Name = 'Issue 14 Lifecycle Probe A'; Filter = "p14_route ne 'B' or p14_route eq null" },
        @{ Id = '73346e1d-39b1-42b9-bd7f-17b2404d87bc'; Name = 'Issue 14 Lifecycle Probe B'; Filter = "p14_route eq 'B'" }
    )
    foreach ($flow in $flows) {
        $w = Invoke-LifecycleCleanup Get "workflows($($flow.Id))?`$select=name,statecode"
        if ($w.name -ne $flow.Name -or $flow.Id -notin @($parts.value | Where-Object componenttype -eq 29 | ForEach-Object objectid)) {
            throw 'The workflow is not part of the recorded probe.'
        }
        if ($w.statecode -ne 0) { Invoke-LifecycleCleanup Patch "workflows($($flow.Id))" @{ statecode = 0 } $w.'@odata.etag' | Out-Null }
    }
    $rows = @{}
    foreach ($metadata in $setup.entities.Values) {
        $set = $metadata.EntitySetName
        $idColumn = $metadata.PrimaryIdAttribute
        $data = Invoke-LifecycleCleanup Get ($set + '?$select=' + $idColumn + ',p14_name,p14_payload')
        if ($data.'@odata.nextLink') { throw 'Cleanup requires pagination; no partial deletion will begin.' }
        $rows[$set] = @($data.value)
        foreach ($row in $data.value) {
            if (-not $known[$set].Contains([string]$row.$idColumn)) { throw 'Unrecorded data exists in the dedicated table.' }
            if ($set -in @('p14_histories', 'p14_operationresults') -and $row.p14_name -ne 'Denied direct creation') {
                $payload = $row.p14_payload | ConvertFrom-Json -AsHashtable
                if ($payload.phase -ne 'Final' -or -not $fixtures.Contains([string]$payload.request.instanceId)) {
                    throw 'A protected record does not belong to a measured workflow.'
                }
            }
        }
    }
    foreach ($request in $rows.p14_requests) {
        $response = @($rows.p14_attemptresults | Where-Object p14_attemptresultid -eq $request.p14_requestid)
        if ($response.Count -ne 1 -or ($response[0].p14_payload | ConvertFrom-Json).phase -ne 'Completed') {
            throw 'An operation has no completed response; inspect its run before cleanup.'
        }
    }
    foreach ($flow in $flows) {
        $w = Invoke-LifecycleCleanup Get "workflows($($flow.Id))?`$select=name,statecode"
        if ($w.statecode -ne 0) { throw 'A probe workflow did not stop.' }
        $dependencies = Invoke-LifecycleCleanup Get "RetrieveDependenciesForDelete(ObjectId=$($flow.Id),ComponentType=29)"
        if (@($dependencies.value).Count) { throw 'The workflow has deletion dependencies.' }
        Invoke-LifecycleCleanup Delete "workflows($($flow.Id))" $null $w.'@odata.etag' | Out-Null
        $report.deletedFlows++
        $callbacks = Invoke-LifecycleCleanup Get (
            "callbackregistrations?`$select=callbackregistrationid,name,entityname,message,filterexpression" +
            "&`$filter=startswith(name,'$($flow.Id):')"
        )
        foreach ($callback in $callbacks.value) {
            if ($callback.entityname -ne 'p14_request' -or $callback.message -ne 1 -or $callback.filterexpression -ne $flow.Filter) {
                throw 'An unexpected callback will not be deleted.'
            }
            Invoke-LifecycleCleanup Delete "callbackregistrations($($callback.callbackregistrationid))" $null $callback.'@odata.etag' | Out-Null
            $report.deletedCallbacks++
        }
    }
    foreach ($metadata in $setup.entities.Values) {
        $set = $metadata.EntitySetName
        $idColumn = $metadata.PrimaryIdAttribute
        $report.deletedRows[$set] = 0
        foreach ($row in $rows[$set]) {
            Invoke-LifecycleCleanup Delete ($set + '(' + $row.$idColumn + ')') $null $row.'@odata.etag' | Out-Null
            $report.deletedRows[$set]++
        }
        $remaining = Invoke-LifecycleCleanup Get ($set + '?$select=' + $idColumn + '&$top=1')
        if (@($remaining.value).Count) { throw 'Data remains; metadata deletion is forbidden.' }
    }
    Assert-LifecycleRoleAssignments
    foreach ($alias in $setup.users.Keys) {
        $user = $setup.users[$alias]
        $before = Invoke-LifecycleCleanup Get "systemusers($($user.userId))/systemuserroles_association?`$select=roleid"
        $otherRoles = @($before.value | Where-Object { $_.roleid -notin @($setup.roleId, $setup.configurationRoleId) } | ForEach-Object roleid)
        foreach ($roleId in @($setup.roleId, $setup.configurationRoleId)) {
            if ($roleId -in @($before.value | ForEach-Object roleid)) {
                Invoke-LifecycleCleanup Delete "systemusers($($user.userId))/systemuserroles_association($roleId)/`$ref" | Out-Null
                $report.removedRoleAssignments++
            }
        }
        $after = Invoke-LifecycleCleanup Get "systemusers($($user.userId))/systemuserroles_association?`$select=roleid"
        if ((@($after.value | ForEach-Object roleid | Sort-Object) -join ',') -ne (@($otherRoles | Sort-Object) -join ',')) {
            throw 'Unrelated roles changed during cleanup; they will not be restored automatically.'
        }
        $report[$alias + 'RemainingRoleIds'] = @($after.value | ForEach-Object roleid)
    }
    foreach ($metadata in $setup.entities.Values) {
        $remaining = Invoke-LifecycleCleanup Get ($metadata.EntitySetName + '?$select=' + $metadata.PrimaryIdAttribute + '&$top=1')
        if (@($remaining.value).Count) { throw 'New data appeared before metadata deletion; inspect instead of deleting the table.' }
    }
    foreach ($role in @(
        @{ Id = $setup.roleId; Name = 'Issue 14 Caller Probe' },
        @{ Id = $setup.configurationRoleId; Name = 'Issue 14 Configuration Probe' }
    )) {
        $actual = Invoke-LifecycleCleanup Get "roles($($role.Id))?`$select=name"
        if ($actual.name -ne $role.Name) { throw 'Unexpected role identity.' }
        Invoke-LifecycleCleanup Delete "roles($($role.Id))" $null $actual.'@odata.etag' | Out-Null
    }
    $reference = Invoke-LifecycleCleanup Get "connectionreferences($($setup.connectionReferenceId))?`$select=connectionreferencelogicalname"
    if ($reference.connectionreferencelogicalname -ne 'p14_sharedcommondataserviceforapps_lifecycle') { throw 'Unexpected connection reference.' }
    $dependencies = Invoke-LifecycleCleanup Get "RetrieveDependenciesForDelete(ObjectId=$($setup.connectionReferenceId),ComponentType=10169)"
    if (@($dependencies.value).Count) { throw 'The dedicated connection reference still has consumers.' }
    Invoke-LifecycleCleanup Delete "connectionreferences($($setup.connectionReferenceId))" $null $reference.'@odata.etag' | Out-Null
    $keyId = $setup.routeVersionKey.MetadataId
    $key = Invoke-LifecycleCleanup Get "EntityDefinitions(LogicalName='p14_routeversion')/Keys($keyId)?`$select=SchemaName,KeyAttributes"
    if ($key.SchemaName -ne 'p14_RouteVersionIdentity' -or
        (@($key.KeyAttributes | Sort-Object) -join ',') -ne 'p14_routekey,p14_versionnumber') {
        throw 'The route-version key does not match the recorded dedicated definition.'
    }
    Invoke-LifecycleCleanup Delete "EntityDefinitions(LogicalName='p14_routeversion')/Keys($keyId)" | Out-Null
    $report.deletedVersionKey = $true
    foreach ($logical in $setup.entities.Keys) {
        $id = $setup.entities[$logical].MetadataId
        $actual = Invoke-LifecycleCleanup Get "EntityDefinitions($id)?`$select=LogicalName"
        if ($actual.LogicalName -ne $logical) { throw 'Unexpected table identity.' }
        $dependencies = Invoke-LifecycleCleanup Get "RetrieveDependenciesForDelete(ObjectId=$id,ComponentType=1)"
        if (@($dependencies.value).Count) { throw 'A table still has external deletion dependencies.' }
        Invoke-LifecycleCleanup Delete "EntityDefinitions($id)" | Out-Null
    }
    $remainingParts = Invoke-LifecycleCleanup Get "solutioncomponents?`$select=componenttype,objectid&`$filter=_solutionid_value eq $($setup.solutionId)"
    if (@($remainingParts.value).Count) { throw 'The dedicated solution still has components.' }
    pac solution delete --environment $setup.environment --solution-name Issue14LifecycleProbe
    if ($LASTEXITCODE -ne 0) { throw 'Lifecycle solution deletion failed.' }
    $consumers = Invoke-LifecycleCleanup Get "solutions?`$select=solutionid&`$filter=_publisherid_value eq $($setup.publisherId)"
    if (@($consumers.value).Count) { throw 'The dedicated publisher has other consumers.' }
    $publisher = Invoke-LifecycleCleanup Get "publishers($($setup.publisherId))?`$select=uniquename"
    if ($publisher.uniquename -ne 'Issue14LifecycleProbePublisher') { throw 'Unexpected publisher identity.' }
    Invoke-LifecycleCleanup Delete "publishers($($setup.publisherId))" $null $publisher.'@odata.etag' | Out-Null
    $report.status = 'Deleted'
    $report.completedAt = [DateTime]::UtcNow.ToString('o')
    Write-Output 'PASS: recorded lifecycle rows, owned roles/key/schema/flows deleted; user accounts and unrelated configuration retained.'
} finally {
    Save-LifecycleCleanup
}
