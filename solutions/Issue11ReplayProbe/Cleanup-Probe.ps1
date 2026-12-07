[CmdletBinding()]
param(
    [Parameter(Mandatory)][uri]$EnvironmentUrl,
    [Parameter(Mandatory)][string]$SetupReportPath,
    [Parameter(Mandatory)][string[]]$MeasurementReports,
    [Parameter(Mandatory)][string]$OutputPath,
    [Parameter(Mandatory)][switch]$ConfirmedEnvironmentChange
)

$ErrorActionPreference = 'Stop'
if (-not $ConfirmedEnvironmentChange -or $EnvironmentUrl.Scheme -ne 'https') { throw 'Explicit cleanup approval and HTTPS are required.' }
$org = $EnvironmentUrl.AbsoluteUri.TrimEnd('/')
$setup = Get-Content -LiteralPath $SetupReportPath -Raw | ConvertFrom-Json
if ($setup.environment -ne $org) { throw 'Setup report targets a different environment.' }
$token = az account get-access-token --resource $org --query accessToken -o tsv
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($token)) { throw 'Dataverse token acquisition failed.' }
$headers = @{ Authorization = "Bearer $token"; Accept = 'application/json'; 'OData-Version' = '4.0'; 'OData-MaxVersion' = '4.0' }
$accounts = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$contacts = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$operations = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$report = [ordered]@{ status = 'Incomplete'; deletedAccounts = 0; deletedContacts = 0; deletedOperations = 0; deletedCallbacks = 0 }
foreach ($path in $MeasurementReports) {
    $r = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    foreach ($f in $r.fixtures) {
        $accounts.Add(([guid]$f.accountId).ToString()) | Out-Null
        $contacts.Add(([guid]$f.stageId).ToString()) | Out-Null
        $contacts.Add(([guid]$f.nextStageId).ToString()) | Out-Null
    }
    foreach ($a in $r.attempts) { $contacts.Add(([guid]$a.id).ToString()) | Out-Null }
    foreach ($op in $r.operations) { $operations.Add(([guid]$op.operationId).ToString()) | Out-Null }
}

function Invoke-Cleanup {
    param([string]$Method, [string]$Path, [object]$Body, [string]$ETag)
    $h = $headers.Clone()
    if ($ETag) { $h['If-Match'] = $ETag }
    $args = @{ Method = $Method; Uri = $org + '/api/data/v9.2/' + $Path; Headers = $h }
    if ($null -ne $Body) { $args.ContentType = 'application/json'; $args.Body = $Body | ConvertTo-Json -Depth 20 -Compress }
    Invoke-RestMethod @args
}

try {
    $a = Invoke-Cleanup Get "accounts?`$select=accountid,name,_primarycontactid_value&`$filter=startswith(name,'Issue11-CSP-')"
    $c = Invoke-Cleanup Get "contacts?`$select=contactid,firstname,lastname,description,_parentcustomerid_value&`$filter=firstname eq 'Issue11-Request-A' or firstname eq 'Issue11-Request-B' or lastname eq 'Issue11-Commit'"
    $op = Invoke-Cleanup Get 'p11_operationresults?$select=p11_operationresultid,p11_payload'
    foreach ($row in $a.value) {
        if (-not $accounts.Contains([string]$row.accountid) -or $row._primarycontactid_value) { throw 'Unrecorded or changed Account; refusing cleanup.' }
    }
    foreach ($row in $c.value) {
        if (-not $contacts.Contains([string]$row.contactid)) { throw 'Unrecorded Contact; refusing cleanup.' }
        if ($row.lastname -eq 'Issue11-Commit') {
            if (-not $accounts.Contains([string]$row._parentcustomerid_value)) { throw 'Commit relates to an unexpected Account.' }
        } elseif (-not $operations.Contains([string]$row.lastname)) { throw 'Request operation ID is not in measurement reports.' }
    }
    foreach ($row in $op.value) {
        if (-not $operations.Contains([string]$row.p11_operationresultid)) { throw 'Unrecorded operation result; refusing table deletion.' }
        $payload = $row.p11_payload | ConvertFrom-Json
        if ($payload.phase -ne 'Final' -or $payload.request.operationId -ne $row.p11_operationresultid) { throw 'Unexpected result payload.' }
    }
    $filter = (@($accounts | ForEach-Object { '_parentcustomerid_value eq ' + $_ })) -join ' or '
    $linked = Invoke-Cleanup Get ('contacts?$select=contactid&$filter=' + [uri]::EscapeDataString($filter))
    foreach ($row in $linked.value) { if (-not $contacts.Contains([string]$row.contactid)) { throw 'Non-probe Contact linked to a fixture.' } }
    $filter = (@($accounts) + @($contacts) | ForEach-Object { '_regardingobjectid_value eq ' + $_ }) -join ' or '
    $activities = Invoke-Cleanup Get ('activitypointers?$select=activityid&$top=1&$filter=' + [uri]::EscapeDataString($filter))
    if (@($activities.value).Count -ne 0) { throw 'Related activities exist; refusing cascade deletion.' }
    foreach ($id in @('9b573154-3f45-484e-b21f-299f6816ec41', '00be86c2-22b1-4e50-a216-f855ff92227c')) {
        $uri = "workflows($id)"
        try {
            $w = Invoke-Cleanup Get ($uri + '?$select=name,statecode')
        } catch {
            if ([int]$_.Exception.Response.StatusCode -eq 404) { continue }
            throw
        }
        if ($w.name -notin @('Issue 11 Replay Probe A', 'Issue 11 Replay Probe B')) { throw 'Unexpected workflow.' }
        $deps = Invoke-Cleanup Get "RetrieveDependenciesForDelete(ObjectId=$id,ComponentType=29)"
        if (@($deps.value).Count -ne 0) { throw 'Workflow has external deletion dependencies.' }
        if ($w.statecode -ne 0) { Invoke-Cleanup Patch $uri @{ statecode = 0 } -ETag $w.'@odata.etag' | Out-Null }
        $w = Invoke-Cleanup Get ($uri + '?$select=statecode')
        if ($w.statecode -ne 0) { throw 'Workflow did not stop.' }
        Invoke-Cleanup Delete $uri -ETag $w.'@odata.etag' | Out-Null
    }
    $filter = "startswith(name,'9b573154-3f45-484e-b21f-299f6816ec41:') or startswith(name,'00be86c2-22b1-4e50-a216-f855ff92227c:')"
    $callbacks = Invoke-Cleanup Get ('callbackregistrations?$select=callbackregistrationid,name,entityname,message,filterexpression&$filter=' + [uri]::EscapeDataString($filter))
    foreach ($row in $callbacks.value) {
        $expected = if ($row.name.StartsWith('9b573154-3f45-484e-b21f-299f6816ec41:')) { "firstname eq 'Issue11-Request-A'" } else { "firstname eq 'Issue11-Request-B'" }
        if ($row.entityname -ne 'contact' -or $row.message -ne 1 -or $row.filterexpression -ne $expected) { throw 'Unexpected callback; leaving it intact.' }
        Invoke-Cleanup Delete "callbackregistrations($($row.callbackregistrationid))" -ETag $row.'@odata.etag' | Out-Null
        $report.deletedCallbacks++
    }
    foreach ($row in $c.value) {
        Invoke-Cleanup Delete "contacts($($row.contactid))" -ETag $row.'@odata.etag' | Out-Null
        $report.deletedContacts++
    }
    foreach ($row in $op.value) {
        Invoke-Cleanup Delete "p11_operationresults($($row.p11_operationresultid))" -ETag $row.'@odata.etag' | Out-Null
        $report.deletedOperations++
    }
    foreach ($row in $a.value) {
        Invoke-Cleanup Delete "accounts($($row.accountid))" -ETag $row.'@odata.etag' | Out-Null
        $report.deletedAccounts++
    }
    $remaining = Invoke-Cleanup Get 'p11_operationresults?$select=p11_operationresultid&$top=1'
    if (@($remaining.value).Count -ne 0) { throw 'Operation rows remain; refusing metadata deletion.' }
    $refId = ([guid]$setup.connectionReferenceId).ToString()
    $deps = Invoke-Cleanup Get "RetrieveDependenciesForDelete(ObjectId=$refId,ComponentType=10169)"
    if (@($deps.value).Count -ne 0) { throw 'Reference still has consumers.' }
    $ref = Invoke-Cleanup Get "connectionreferences($refId)?`$select=connectionreferencelogicalname"
    if ($ref.connectionreferencelogicalname -ne 'p11_sharedcommondataserviceforapps_replay') { throw 'Unexpected reference.' }
    Invoke-Cleanup Delete "connectionreferences($refId)" -ETag $ref.'@odata.etag' | Out-Null
    $metaId = ([guid]$setup.entityMetadataId).ToString()
    $meta = Invoke-Cleanup Get "EntityDefinitions($metaId)?`$select=LogicalName"
    if ($meta.LogicalName -ne 'p11_operationresult') { throw 'Unexpected table metadata.' }
    $deps = Invoke-Cleanup Get "RetrieveDependenciesForDelete(ObjectId=$metaId,ComponentType=1)"
    if (@($deps.value).Count -ne 0) { throw 'Table has deletion dependencies; leaving metadata intact.' }
    Invoke-Cleanup Delete "EntityDefinitions($metaId)" | Out-Null
    $solId = ([guid]$setup.solutionId).ToString()
    $sol = Invoke-Cleanup Get "solutions($solId)?`$select=uniquename,ismanaged"
    if ($sol.uniquename -ne 'Issue11ReplayProbe' -or $sol.ismanaged) { throw 'Unexpected solution.' }
    $parts = Invoke-Cleanup Get "solutioncomponents?`$select=componenttype,objectid&`$filter=_solutionid_value eq $solId"
    if (@($parts.value).Count -ne 0) { throw 'Solution contains residual components.' }
    pac solution delete --environment $org --solution-name Issue11ReplayProbe
    if ($LASTEXITCODE -ne 0) { throw 'Solution deletion failed.' }
    $pubId = ([guid]$setup.publisherId).ToString()
    $consumers = Invoke-Cleanup Get "solutions?`$select=solutionid&`$filter=_publisherid_value eq $pubId"
    if (@($consumers.value).Count -ne 0) { throw 'Dedicated publisher has other solutions.' }
    $pub = Invoke-Cleanup Get "publishers($pubId)?`$select=uniquename"
    if ($pub.uniquename -ne 'Issue11ReplayProbePublisher') { throw 'Unexpected publisher.' }
    Invoke-Cleanup Delete "publishers($pubId)" -ETag $pub.'@odata.etag' | Out-Null
    $report.status = 'Deleted'
    $report.completedAt = [DateTime]::UtcNow.ToString('o')
    Write-Output "Deleted Accounts=$($report.deletedAccounts), Contacts=$($report.deletedContacts), operations=$($report.deletedOperations), callbacks=$($report.deletedCallbacks)."
} finally {
    $report | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $OutputPath -Encoding utf8
}
