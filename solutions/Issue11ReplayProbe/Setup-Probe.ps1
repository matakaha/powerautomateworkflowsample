[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [uri]$EnvironmentUrl,
    [Parameter(Mandatory)]
    [string]$OutputPath,
    [Parameter(Mandatory)]
    [string]$ConnectionName,
    [Parameter(Mandatory)]
    [switch]$ConfirmedEnvironmentChange
)

$ErrorActionPreference = 'Stop'
if (-not $ConfirmedEnvironmentChange -or $EnvironmentUrl.Scheme -ne 'https') {
    throw 'Explicit approval and an HTTPS Dataverse environment are required.'
}
$org = $EnvironmentUrl.AbsoluteUri.TrimEnd('/')
$base = $org + '/api/data/v9.2/'
$token = az account get-access-token --resource $org --query accessToken -o tsv
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($token)) {
    throw 'Unable to obtain a Dataverse token.'
}
$headers = @{ Authorization = "Bearer $token"; Accept = 'application/json'; 'OData-Version' = '4.0'; 'OData-MaxVersion' = '4.0' }
if (Test-Path -LiteralPath $OutputPath) { throw 'Setup report already exists; choose a new OutputPath to preserve cleanup IDs.' }
$report = [ordered]@{
    status = 'Incomplete'
    environment = $org
    publisherId = [guid]::NewGuid().ToString()
    solutionId = [guid]::NewGuid().ToString()
    connectionReferenceId = [guid]::NewGuid().ToString()
    entityMetadataId = $null
    baselineDefaultPublisher = $null
}

function Save-Setup {
    $report | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $OutputPath -Encoding utf8
}

function Invoke-SetupRequest {
    param([string]$Method, [string]$Path, [object]$Body, [switch]$InSolution)
    $h = $headers.Clone()
    if ($InSolution) { $h['MSCRM.SolutionUniqueName'] = 'Issue11ReplayProbe' }
    $args = @{ Method = $Method; Uri = $base + $Path; Headers = $h }
    if ($null -ne $Body) {
        $args.ContentType = 'application/json'
        $args.Body = $Body | ConvertTo-Json -Depth 50 -Compress
    }
    Invoke-RestMethod @args
}

try {
    foreach ($path in @(
        "publishers?`$select=publisherid&`$filter=uniquename eq 'Issue11ReplayProbePublisher' or customizationprefix eq 'p11'",
        "solutions?`$select=solutionid&`$filter=uniquename eq 'Issue11ReplayProbe'",
        "EntityDefinitions?`$select=MetadataId&`$filter=LogicalName eq 'p11_operationresult'",
        "connectionreferences?`$select=connectionreferenceid&`$filter=connectionreferencelogicalname eq 'p11_sharedcommondataserviceforapps_replay'"
    )) {
        $existing = Invoke-SetupRequest -Method Get -Path $path
        if (@($existing.value).Count -ne 0) { throw 'Probe namespace already exists; refusing to overwrite it.' }
    }
    $default = Invoke-SetupRequest -Method Get -Path "publishers?`$select=uniquename,friendlyname,description,customizationprefix,customizationoptionvalueprefix&`$filter=uniquename eq 'DefaultPublisherorg7d8b4170'"
    if (@($default.value).Count -ne 1) { throw 'Expected the existing default publisher.' }
    $report.baselineDefaultPublisher = $default.value[0]
    Save-Setup
    Invoke-SetupRequest -Method Post -Path 'publishers' -Body @{
        publisherid = $report.publisherId
        uniquename = 'Issue11ReplayProbePublisher'
        friendlyname = 'Issue 11 Replay Probe Publisher'
        customizationprefix = 'p11'
        customizationoptionvalueprefix = 11111
    } | Out-Null
    Invoke-SetupRequest -Method Post -Path 'solutions' -Body @{
        solutionid = $report.solutionId
        uniquename = 'Issue11ReplayProbe'
        friendlyname = 'Issue 11 Replay Probe'
        version = '1.0.0.0'
        'publisherid@odata.bind' = '/publishers(' + $report.publisherId + ')'
    } | Out-Null
    $schema = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'schema\OperationResult.json') -Raw | ConvertFrom-Json
    Invoke-SetupRequest -Method Post -Path 'EntityDefinitions' -Body $schema -InSolution | Out-Null
    $metadata = Invoke-SetupRequest -Method Get -Path "EntityDefinitions(LogicalName='p11_operationresult')?`$select=MetadataId,EntitySetName,PrimaryIdAttribute"
    $report.entityMetadataId = $metadata.MetadataId
    Save-Setup
    if ($metadata.EntitySetName -ne 'p11_operationresults' -or $metadata.PrimaryIdAttribute -ne 'p11_operationresultid') {
        throw 'Created table names do not match the flow contract.'
    }
    Invoke-SetupRequest -Method Post -Path 'PublishXml' -Body @{
        ParameterXml = '<importexportxml><entities><entity>p11_operationresult</entity></entities></importexportxml>'
    } | Out-Null
    Invoke-SetupRequest -Method Post -Path 'connectionreferences' -Body @{
        connectionreferenceid = $report.connectionReferenceId
        connectionreferencelogicalname = 'p11_sharedcommondataserviceforapps_replay'
        connectionreferencedisplayname = 'Microsoft Dataverse Issue11ReplayProbe'
        connectorid = '/providers/Microsoft.PowerApps/apis/shared_commondataserviceforapps'
        connectionid = $ConnectionName
    } | Out-Null
    $components = Invoke-SetupRequest -Method Get -Path (
        "solutioncomponents?`$select=componenttype,objectid&`$filter=_solutionid_value eq $($report.solutionId)"
    )
    if (-not ($components.value | Where-Object { $_.componenttype -eq 1 -and $_.objectid -eq $report.entityMetadataId })) {
        throw 'The solution header did not associate the new table with the probe.'
    }
    Invoke-SetupRequest -Method Post -Path 'AddSolutionComponent' -Body @{
        ComponentId = $report.connectionReferenceId
        ComponentType = 10169
        SolutionUniqueName = 'Issue11ReplayProbe'
        AddRequiredComponents = $false
        DoNotIncludeSubcomponents = $false
    } | Out-Null
    $output = Join-Path $PSScriptRoot 'bin'
    New-Item -ItemType Directory -Force -Path $output | Out-Null
    $zip = Join-Path $output 'schema.unmanaged.zip'
    pac solution export --environment $org --name Issue11ReplayProbe --path $zip --managed false --overwrite
    if ($LASTEXITCODE -ne 0) { throw 'Schema solution export failed.' }
    pac solution unpack --zipfile $zip --folder (Join-Path $PSScriptRoot 'src') --packagetype Unmanaged
    if ($LASTEXITCODE -ne 0) { throw 'Schema solution unpack failed.' }
    $after = Invoke-SetupRequest -Method Get -Path "publishers?`$select=uniquename,friendlyname,description,customizationprefix,customizationoptionvalueprefix&`$filter=uniquename eq 'DefaultPublisherorg7d8b4170'"
    foreach ($property in @('friendlyname', 'description', 'customizationprefix', 'customizationoptionvalueprefix')) {
        if ($after.value[0].$property -ne $report.baselineDefaultPublisher.$property) { throw 'Existing publisher metadata changed.' }
    }
    $report.status = 'Completed'
    Write-Output 'PASS: dedicated replay schema exported; default publisher preserved.'
} finally {
    Save-Setup
}
