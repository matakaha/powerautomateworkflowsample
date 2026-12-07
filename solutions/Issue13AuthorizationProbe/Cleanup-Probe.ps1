[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SetupReportPath,
    [Parameter(Mandatory)][string[]]$MeasurementReports,
    [Parameter(Mandatory)][string]$OutputPath,
    [Parameter(Mandatory)][switch]$ConfirmedEnvironmentChange
)

$ErrorActionPreference = 'Stop'
if (-not $ConfirmedEnvironmentChange) { throw 'Explicit cleanup approval is required.' }
if (Test-Path -LiteralPath $OutputPath) { throw 'Preserve the previous cleanup report.' }
$setup = Get-Content -LiteralPath $SetupReportPath -Raw | ConvertFrom-Json -AsHashtable
$org = [uri]$setup.environment
if ($org.Scheme -ne 'https') { throw 'Cleanup requires the recorded HTTPS environment.' }
$token = az account get-access-token --resource $setup.environment --query accessToken -o tsv --only-show-errors
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($token)) { throw 'Cleanup authentication failed.' }
$base = $setup.environment + '/api/data/v9.2/'
$headers = @{ Authorization = "Bearer $token"; Accept = 'application/json'; 'OData-Version' = '4.0'; 'OData-MaxVersion' = '4.0' }
$known = @{}
foreach ($table in @('p13_requests', 'p13_attemptresults', 'p13_instances', 'p13_histories', 'p13_operationresults')) {
    $known[$table] = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
}
$fixtures = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($path in $MeasurementReports) {
    $r = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
    if ($r.environment -ne $setup.environment) { throw 'A measurement report targets another environment.' }
    foreach ($f in $r.fixtures) {
        $id = ([guid]$f.id).ToString()
        $fixtures.Add($id) | Out-Null
        $known.p13_instances.Add($id) | Out-Null
        $known.p13_histories.Add(([guid]$f.initialStageId).ToString()) | Out-Null
    }
    foreach ($a in $r.attempts) {
        $id = ([guid]$a.id).ToString()
        $known.p13_requests.Add($id) | Out-Null
        $known.p13_attemptresults.Add($id) | Out-Null
        $known.p13_histories.Add(([guid]$a.input.stageId).ToString()) | Out-Null
        $known.p13_operationresults.Add(([guid]$a.input.operationId).ToString()) | Out-Null
    }
    foreach ($candidate in $r.directCandidates) {
        if (-not $known.Contains($candidate.table)) { throw 'Unexpected direct-access candidate table.' }
        $known[$candidate.table].Add(([guid]$candidate.id).ToString()) | Out-Null
    }
}
$report = [ordered]@{
    status = 'Incomplete'; environment = $setup.environment
    deletedRows = [ordered]@{}; deletedFlows = 0; deletedCallbacks = 0; removedRoleAssignments = 0
    retainedEnvironmentUsers = $setup.users.Count
}

function Save-Cleanup {
    $report | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $OutputPath -Encoding utf8
}

function Invoke-Cleanup {
    param([string]$Method, [string]$Path, [object]$Body, [string]$ETag)
    $h = $headers.Clone()
    if ($ETag) { $h['If-Match'] = $ETag }
    if ($Path.StartsWith('EntityDefinitions') -or $Path.Contains('roles')) { $h.Consistency = 'Strong' }
    $args = @{ Method = $Method; Uri = $base + $Path; Headers = $h }
    if ($null -ne $Body) { $args.ContentType = 'application/json'; $args.Body = $Body | ConvertTo-Json -Depth 30 -Compress }
    Invoke-RestMethod @args
}

try {
    Save-Cleanup
    $sol = Invoke-Cleanup Get ("solutions($($setup.solutionId))?`$select=uniquename,ismanaged,_publisherid_value")
    if ($sol.uniquename -ne 'Issue13AuthorizationProbe' -or $sol.ismanaged -or $sol._publisherid_value -ne $setup.publisherId) {
        throw 'Refusing cleanup of an unexpected solution.'
    }
    $parts = Invoke-Cleanup Get ("solutioncomponents?`$select=componenttype,objectid&`$filter=_solutionid_value eq $($setup.solutionId)")
    $flowDefinitions = @(
        @{ Id = 'e6efd396-b9c6-4f36-96ac-7c89ee50137d'; Name = 'Issue 13 Authorization Probe A'; Filter = "p13_route ne 'B' or p13_route eq null" },
        @{ Id = 'abc65d98-01aa-4134-9aa9-fdf6d98847fe'; Name = 'Issue 13 Authorization Probe B'; Filter = "p13_route eq 'B'" }
    )
    foreach ($flow in $flowDefinitions) {
        $rows = Invoke-Cleanup Get ("workflows?`$select=workflowid,name,statecode&`$filter=workflowid eq $($flow.Id)")
        if (@($rows.value).Count -eq 0) { continue }
        if (@($rows.value).Count -ne 1 -or $rows.value[0].name -ne $flow.Name -or
            $flow.Id -notin @($parts.value | Where-Object componenttype -eq 29 | ForEach-Object objectid)) {
            throw 'The workflow is not the recorded probe component.'
        }
        if ($rows.value[0].statecode -ne 0) {
            Invoke-Cleanup Patch ("workflows($($flow.Id))") @{ statecode = 0 } $rows.value[0].'@odata.etag' | Out-Null
        }
    }
    $allRows = @{}
    foreach ($logical in $setup.entities.Keys) {
        $meta = $setup.entities[$logical]
        $set = $meta.EntitySetName
        $idColumn = $meta.PrimaryIdAttribute
        $rows = Invoke-Cleanup Get ($set + '?$select=' + $idColumn + ',p13_name,p13_payload')
        if ($rows.'@odata.nextLink') { throw 'Cleanup pagination is required; no partial deletion will begin.' }
        $allRows[$set] = @($rows.value)
        foreach ($row in $rows.value) {
            if (-not $known[$set].Contains([string]$row.$idColumn)) {
                throw 'Unrecorded probe data exists; it will not be deleted.'
            }
            if ($set -in @('p13_histories', 'p13_operationresults') -and $row.p13_name -notin @('Unauthorized direct creation', 'Forged')) {
                $payload = $row.p13_payload | ConvertFrom-Json -AsHashtable
                if ($payload.phase -ne 'Final' -or -not $fixtures.Contains([string]$payload.request.instanceId)) {
                    throw 'A protected payload does not belong to a recorded fixture.'
                }
            }
        }
    }
    foreach ($request in $allRows.p13_requests) {
        $responses = @($allRows.p13_attemptresults | Where-Object p13_attemptresultid -eq $request.p13_requestid)
        if ($responses.Count -ne 1 -or ($responses[0].p13_payload | ConvertFrom-Json).phase -ne 'Completed') {
            throw 'A request has not reached its final protected response; verify runs before cleanup.'
        }
    }
    foreach ($flow in $flowDefinitions) {
        $rows = Invoke-Cleanup Get ("workflows?`$select=workflowid,name,statecode&`$filter=workflowid eq $($flow.Id)")
        if (@($rows.value).Count -eq 0) { continue }
        if ($rows.value[0].statecode -ne 0) { throw 'A workflow did not stop.' }
        $deps = Invoke-Cleanup Get ("RetrieveDependenciesForDelete(ObjectId=$($flow.Id),ComponentType=29)")
        if (@($deps.value).Count) { throw 'Workflow has external deletion dependencies.' }
        Invoke-Cleanup Delete ("workflows($($flow.Id))") $null $rows.value[0].'@odata.etag' | Out-Null
        $report.deletedFlows++
    }
    foreach ($flow in $flowDefinitions) {
        $callbacks = Invoke-Cleanup Get (
            "callbackregistrations?`$select=callbackregistrationid,name,entityname,message,filterexpression" +
            "&`$filter=startswith(name,'$($flow.Id):')"
        )
        foreach ($callback in $callbacks.value) {
            if ($callback.entityname -ne 'p13_request' -or $callback.message -ne 1 -or $callback.filterexpression -ne $flow.Filter) {
                throw 'An unexpected callback will not be deleted.'
            }
            Invoke-Cleanup Delete ("callbackregistrations($($callback.callbackregistrationid))") $null $callback.'@odata.etag' | Out-Null
            $report.deletedCallbacks++
        }
    }
    foreach ($table in @('p13_requests', 'p13_attemptresults', 'p13_histories', 'p13_operationresults', 'p13_instances')) {
        $logical = @($setup.entities.Keys | Where-Object { $setup.entities[$_].EntitySetName -eq $table })
        if ($logical.Count -ne 1) { throw 'Cleanup table metadata is not unique.' }
        $idColumn = $setup.entities[$logical[0]].PrimaryIdAttribute
        $report.deletedRows[$table] = 0
        foreach ($row in $allRows[$table]) {
            Invoke-Cleanup Delete ($table + '(' + $row.$idColumn + ')') $null $row.'@odata.etag' | Out-Null
            $report.deletedRows[$table]++
        }
        $remaining = Invoke-Cleanup Get ($table + '?$select=' + $idColumn + '&$top=1')
        if (@($remaining.value).Count) { throw 'Data remains; metadata deletion is forbidden.' }
    }
    $userFetch = '<fetch><entity name="systemuser"><attribute name="systemuserid"/><link-entity name="systemuserroles" from="systemuserid" to="systemuserid" intersect="true"><filter><condition attribute="roleid" operator="eq" value="' + $setup.roleId + '"/></filter></link-entity></entity></fetch>'
    $roleUsers = Invoke-Cleanup Get ('systemusers?fetchXml=' + [uri]::EscapeDataString($userFetch))
    foreach ($user in $roleUsers.value) {
        if ($user.systemuserid -notin @($setup.users.Values | ForEach-Object userId)) {
            throw 'An external user now has the dedicated role; it will not be deleted.'
        }
    }
    $teamFetch = '<fetch><entity name="team"><attribute name="teamid"/><link-entity name="teamroles" from="teamid" to="teamid" intersect="true"><filter><condition attribute="roleid" operator="eq" value="' + $setup.roleId + '"/></filter></link-entity></entity></fetch>'
    $teams = Invoke-Cleanup Get ('teams?fetchXml=' + [uri]::EscapeDataString($teamFetch))
    if (@($teams.value).Count) { throw 'A team now has the dedicated role; it will not be deleted.' }
    foreach ($alias in $setup.users.Keys) {
        $u = $setup.users[$alias]
        $roles = Invoke-Cleanup Get ("systemusers($($u.userId))/systemuserroles_association?`$select=roleid")
        $preservedRoles = @($roles.value | Where-Object roleid -ne $setup.roleId | ForEach-Object roleid)
        if ($setup.roleId -in @($roles.value | ForEach-Object roleid)) {
            Invoke-Cleanup Delete ("systemusers($($u.userId))/systemuserroles_association($($setup.roleId))/`$ref") | Out-Null
            $report.removedRoleAssignments++
        }
        $after = Invoke-Cleanup Get ("systemusers($($u.userId))/systemuserroles_association?`$select=roleid")
        $report[$alias + 'RemainingRoleIds'] = @($after.value | ForEach-Object roleid)
        if ($setup.roleId -in $report[$alias + 'RemainingRoleIds']) { throw 'The probe role assignment remains.' }
        if ((@($preservedRoles | Sort-Object) -join ',') -ne
            (@($report[$alias + 'RemainingRoleIds'] | Sort-Object) -join ',')) {
            throw 'Unrelated user roles changed during cleanup; they will not be restored automatically.'
        }
    }
    $role = Invoke-Cleanup Get ("roles($($setup.roleId))?`$select=name")
    if ($role.name -ne 'Issue 13 Caller Probe') { throw 'Unexpected role identity.' }
    Invoke-Cleanup Delete ("roles($($setup.roleId))") $null $role.'@odata.etag' | Out-Null
    $ref = Invoke-Cleanup Get ("connectionreferences($($setup.connectionReferenceId))?`$select=connectionreferencelogicalname")
    if ($ref.connectionreferencelogicalname -ne 'p13_sharedcommondataserviceforapps_authorization') { throw 'Unexpected connection reference.' }
    $deps = Invoke-Cleanup Get ("RetrieveDependenciesForDelete(ObjectId=$($setup.connectionReferenceId),ComponentType=10169)")
    if (@($deps.value).Count) { throw 'Connection reference still has consumers.' }
    Invoke-Cleanup Delete ("connectionreferences($($setup.connectionReferenceId))") $null $ref.'@odata.etag' | Out-Null
    foreach ($logical in $setup.entities.Keys) {
        $metaId = $setup.entities[$logical].MetadataId
        $meta = Invoke-Cleanup Get ("EntityDefinitions($metaId)?`$select=LogicalName")
        if ($meta.LogicalName -ne $logical) { throw 'Unexpected table identity.' }
        $deps = Invoke-Cleanup Get ("RetrieveDependenciesForDelete(ObjectId=$metaId,ComponentType=1)")
        if (@($deps.value).Count) { throw 'Table has deletion dependencies; it will not be deleted.' }
        Invoke-Cleanup Delete ("EntityDefinitions($metaId)") | Out-Null
    }
    $remaining = Invoke-Cleanup Get ("solutioncomponents?`$select=componenttype,objectid&`$filter=_solutionid_value eq $($setup.solutionId)")
    if (@($remaining.value).Count) { throw 'Unexpected components remain in the dedicated solution.' }
    pac solution delete --environment $setup.environment --solution-name Issue13AuthorizationProbe
    if ($LASTEXITCODE -ne 0) { throw 'Dedicated solution deletion failed.' }
    $consumers = Invoke-Cleanup Get ("solutions?`$select=solutionid&`$filter=_publisherid_value eq $($setup.publisherId)")
    if (@($consumers.value).Count) { throw 'Dedicated publisher has other consumers.' }
    $pub = Invoke-Cleanup Get ("publishers($($setup.publisherId))?`$select=uniquename")
    if ($pub.uniquename -ne 'Issue13AuthorizationProbePublisher') { throw 'Unexpected publisher identity.' }
    Invoke-Cleanup Delete ("publishers($($setup.publisherId))") $null $pub.'@odata.etag' | Out-Null
    $report.status = 'Deleted'
    $report.completedAt = [DateTime]::UtcNow.ToString('o')
    Write-Output 'PASS: recorded probe rows and dedicated configuration deleted; environment users and their unrelated roles retained.'
} finally {
    Save-Cleanup
}
