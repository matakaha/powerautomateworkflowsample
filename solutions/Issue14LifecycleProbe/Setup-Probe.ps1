[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$PriorSetupReportPath,
    [Parameter(Mandatory)][string]$ConnectionName,
    [Parameter(Mandatory)][string]$OutputPath,
    [Parameter(Mandatory)][switch]$ConfirmedEnvironmentChange,
    [Parameter(Mandatory)][switch]$ConfirmedPlatformPrivileges
)

$ErrorActionPreference = 'Stop'
if (-not $ConfirmedEnvironmentChange -or -not $ConfirmedPlatformPrivileges) {
    throw 'Explicit environment-change and retained-platform-privilege approval are required.'
}
if (Test-Path -LiteralPath $OutputPath) { throw 'Preserve the existing setup report.' }
. (Join-Path $PSScriptRoot 'Schema.ps1')
$prior = Get-Content -LiteralPath $PriorSetupReportPath -Raw | ConvertFrom-Json -AsHashtable
if (([uri]$prior.environment).Scheme -ne 'https' -or $prior.users.Count -ne 4 -or -not $prior.tenantId) {
    throw 'A prior private setup report with the four selected users and HTTPS environment is required.'
}
$credentialsJson = az account get-access-token --resource $prior.environment --output json --only-show-errors
if ($LASTEXITCODE -ne 0) { throw 'Setup token acquisition failed.' }
$credentials = ($credentialsJson -join "`n") | ConvertFrom-Json -AsHashtable
if ([string]::IsNullOrWhiteSpace($credentials.accessToken) -or $credentials.tenant -ne $prior.tenantId) {
    throw 'The setup identity must authenticate to the previously confirmed tenant.'
}
$base = $prior.environment + '/api/data/v9.2/'
$headers = @{
    Authorization = 'Bearer ' + $credentials.accessToken; Accept = 'application/json'
    'OData-Version' = '4.0'; 'OData-MaxVersion' = '4.0'
}
$credentials = $null
$credentialsJson = $null
$report = [ordered]@{
    status = 'Incomplete'; environment = $prior.environment; tenantId = $prior.tenantId
    publisherId = [guid]::NewGuid().ToString(); solutionId = [guid]::NewGuid().ToString()
    roleId = [guid]::NewGuid().ToString(); configurationRoleId = [guid]::NewGuid().ToString()
    connectionReferenceId = [guid]::NewGuid().ToString()
    entities = [ordered]@{}; users = [ordered]@{}; baselineDefaultPublisher = $null
    platformPrivilegesAcknowledged = $true; routeVersionKey = $null
}

function Save-LifecycleSetup {
    $report | ConvertTo-Json -Depth 40 | Set-Content -LiteralPath $OutputPath -Encoding utf8
}

function Invoke-LifecycleSetup {
    param([string]$Method, [string]$Path, [object]$Body, [switch]$InSolution)
    $h = $headers.Clone()
    if ($InSolution) { $h['MSCRM.SolutionUniqueName'] = 'Issue14LifecycleProbe' }
    if ($Method -eq 'Get') { $h.Consistency = 'Strong' }
    $args = @{ Method = $Method; Uri = $base + $Path; Headers = $h }
    if ($null -ne $Body) { $args.ContentType = 'application/json'; $args.Body = $Body | ConvertTo-Json -Depth 50 -Compress }
    Invoke-RestMethod @args
}

function New-LifecycleRole {
    param([string]$Id, [string]$Name, [object[]]$Grants, [guid]$BusinessUnitId)
    $privileges = @()
    foreach ($grant in $Grants) {
        $p = @($report.entities[$grant.Table].Privileges | Where-Object PrivilegeType -eq $grant.Operation)
        if ($p.Count -ne 1) { throw 'A requested isolated privilege is unavailable.' }
        $privileges += @{ PrivilegeId = $p[0].PrivilegeId; Depth = $grant.Depth; BusinessUnitId = $BusinessUnitId }
    }
    Invoke-LifecycleSetup Post 'roles' @{
        roleid = $Id; name = $Name; 'businessunitid@odata.bind' = "/businessunits($BusinessUnitId)"
    } | Out-Null
    Invoke-LifecycleSetup Post "roles($Id)/Microsoft.Dynamics.CRM.ReplacePrivilegesRole" @{ Privileges = $privileges } | Out-Null
    $expected = @($privileges) + @($script:platformPrivileges | ForEach-Object {
        @{ PrivilegeId = $_.privilegeid; Depth = 'Global' }
    })
    $actual = Invoke-LifecycleSetup Get "RetrieveRolePrivilegesRole(RoleId=$Id)"
    if (@($actual.RolePrivileges).Count -ne $expected.Count) { throw 'The isolated role has an unexpected privilege count.' }
    foreach ($p in $actual.RolePrivileges) {
        $match = @($expected | Where-Object PrivilegeId -eq $p.PrivilegeId)
        if ($match.Count -ne 1 -or $match[0].Depth -ne $p.Depth) {
            throw 'The isolated role includes an unexpected privilege or depth.'
        }
    }
    Invoke-LifecycleSetup Post 'AddSolutionComponent' @{
        ComponentId = $Id; ComponentType = 20; SolutionUniqueName = 'Issue14LifecycleProbe'
        AddRequiredComponents = $false; DoNotIncludeSubcomponents = $false
    } | Out-Null
    return @($actual.RolePrivileges)
}

try {
    $schemas = @(Get-LifecycleSchemas)
    $filter = ($schemas | ForEach-Object { "LogicalName eq '$($_.SchemaName.ToLowerInvariant())'" }) -join ' or '
    foreach ($path in @(
        "publishers?`$select=publisherid&`$filter=uniquename eq 'Issue14LifecycleProbePublisher' or customizationprefix eq 'p14'",
        "solutions?`$select=solutionid&`$filter=uniquename eq 'Issue14LifecycleProbe'",
        "roles?`$select=roleid&`$filter=name eq 'Issue 14 Caller Probe' or name eq 'Issue 14 Configuration Probe'",
        "connectionreferences?`$select=connectionreferenceid&`$filter=connectionreferencelogicalname eq 'p14_sharedcommondataserviceforapps_lifecycle'",
        "workflows?`$select=workflowid&`$filter=workflowid eq 2dfcf26e-9f7b-4a56-a6e3-1b3a5e290b84 or workflowid eq 73346e1d-39b1-42b9-bd7f-17b2404d87bc",
        "EntityDefinitions?`$select=MetadataId&`$filter=$filter"
    )) {
        $existing = Invoke-LifecycleSetup Get $path
        if (@($existing.value).Count) { throw 'Lifecycle probe namespace already exists; inspect partial setup instead of overwriting.' }
    }
    $who = Invoke-LifecycleSetup Get 'WhoAmI'
    foreach ($alias in @('Applicant', 'ApproverA', 'ApproverB', 'Unrelated')) {
        $previousUser = $prior.users[$alias]
        $id = ([guid]$previousUser.userId).ToString()
        $u = Invoke-LifecycleSetup Get (
            "systemusers($id)?`$select=systemuserid,isdisabled,accessmode,applicationid,azureactivedirectoryobjectid,_businessunitid_value"
        )
        if ($u.isdisabled -or $u.accessmode -ne 0 -or $null -ne $u.applicationid -or
            $u.systemuserid -eq $who.UserId -or $u._businessunitid_value -ne $who.BusinessUnitId -or
            [guid]$u.azureactivedirectoryobjectid -ne [guid]$previousUser.directoryId) {
            throw "The selected $alias account is not an eligible, separate retained test user."
        }
        $roles = Invoke-LifecycleSetup Get "systemusers($id)/systemuserroles_association?`$select=roleid"
        $report.users[$alias] = [ordered]@{
            userId = $id; directoryId = $previousUser.directoryId
            baselineDirectRoleIds = @($roles.value | ForEach-Object roleid)
            callerAssignmentAttempted = $false; configurationAssignmentAttempted = $false
            hasForbiddenPrivileges = $null
        }
    }
    $defaultName = $prior.baselineDefaultPublisher.uniquename
    if ([string]::IsNullOrWhiteSpace($defaultName) -or $defaultName -match "'") { throw 'The prior publisher baseline is invalid.' }
    $default = Invoke-LifecycleSetup Get (
        "publishers?`$select=uniquename,friendlyname,description,customizationprefix,customizationoptionvalueprefix" +
        "&`$filter=uniquename eq '$defaultName'"
    )
    if (@($default.value).Count -ne 1) { throw 'Could not establish the shared publisher baseline.' }
    $report.baselineDefaultPublisher = $default.value[0]
    Save-LifecycleSetup
    Invoke-LifecycleSetup Post 'publishers' @{
        publisherid = $report.publisherId; uniquename = 'Issue14LifecycleProbePublisher'
        friendlyname = 'Issue 14 Lifecycle Probe Publisher'; customizationprefix = 'p14'; customizationoptionvalueprefix = 14141
    } | Out-Null
    Invoke-LifecycleSetup Post 'solutions' @{
        solutionid = $report.solutionId; uniquename = 'Issue14LifecycleProbe'
        friendlyname = 'Issue 14 Lifecycle Probe'; version = '1.0.0.0'
        'publisherid@odata.bind' = '/publishers(' + $report.publisherId + ')'
    } | Out-Null
    foreach ($schema in $schemas) {
        Invoke-LifecycleSetup Post 'EntityDefinitions' $schema -InSolution | Out-Null
        $logical = $schema.SchemaName.ToLowerInvariant()
        $report.entities[$logical] = Invoke-LifecycleSetup Get (
            "EntityDefinitions(LogicalName='$logical')?`$select=LogicalName,MetadataId,EntitySetName,PrimaryIdAttribute,Privileges"
        )
        Save-LifecycleSetup
    }
    $xml = ($report.entities.Keys | ForEach-Object { "<entity>$_</entity>" }) -join ''
    Invoke-LifecycleSetup Post 'PublishXml' @{
        ParameterXml = '<importexportxml><entities>' + $xml + '</entities></importexportxml>'
    } | Out-Null
    Invoke-LifecycleSetup Post "EntityDefinitions(LogicalName='p14_routeversion')/Keys" @{
        '@odata.type' = 'Microsoft.Dynamics.CRM.EntityKeyMetadata'
        SchemaName = 'p14_RouteVersionIdentity'; DisplayName = New-ProbeLabel 'Logical route and version'
        KeyAttributes = @('p14_routekey', 'p14_versionnumber')
    } -InSolution | Out-Null
    $deadline = [DateTime]::UtcNow.AddMinutes(3)
    do {
        $keys = Invoke-LifecycleSetup Get (
            "EntityDefinitions(LogicalName='p14_routeversion')/Keys?`$select=MetadataId,SchemaName,KeyAttributes,EntityKeyIndexStatus"
        )
        $key = @($keys.value | Where-Object SchemaName -eq 'p14_RouteVersionIdentity')
        if ($key.Count -ne 1 -or $key[0].EntityKeyIndexStatus -eq 'Failed') { throw 'Route-version uniqueness index creation failed.' }
        $report.routeVersionKey = $key[0]
        Save-LifecycleSetup
        if ($key[0].EntityKeyIndexStatus -eq 'Active') { break }
        Start-Sleep -Seconds 2
    } while ([DateTime]::UtcNow -lt $deadline)
    if ($report.routeVersionKey.EntityKeyIndexStatus -ne 'Active') { throw 'The route-version uniqueness index is not Active.' }
    $names = @('prvReadSharePointDocument', 'prvReadSharePointData', 'prvWriteSharePointData', 'prvCreateSharePointData')
    $filter = ($names | ForEach-Object { "name eq '$_'" }) -join ' or '
    $platform = Invoke-LifecycleSetup Get "privileges?`$select=privilegeid,name&`$filter=$filter"
    if (@($platform.value).Count -ne 4) { throw 'Cannot identify the acknowledged platform privileges.' }
    $script:platformPrivileges = @($platform.value)
    $report.callerPrivileges = @(New-LifecycleRole $report.roleId 'Issue 14 Caller Probe' @(
        @{ Table = 'p14_request'; Operation = 'Create'; Depth = 'Basic' },
        @{ Table = 'p14_request'; Operation = 'Read'; Depth = 'Basic' },
        @{ Table = 'p14_attemptresult'; Operation = 'Read'; Depth = 'Basic' }
    ) $who.BusinessUnitId)
    $report.configurationPrivileges = @(New-LifecycleRole $report.configurationRoleId 'Issue 14 Configuration Probe' @(
        @{ Table = 'p14_routeversion'; Operation = 'Create'; Depth = 'Global' },
        @{ Table = 'p14_routeversion'; Operation = 'Read'; Depth = 'Global' },
        @{ Table = 'p14_routebinding'; Operation = 'Create'; Depth = 'Global' },
        @{ Table = 'p14_routebinding'; Operation = 'Read'; Depth = 'Global' },
        @{ Table = 'p14_routebinding'; Operation = 'Write'; Depth = 'Global' }
    ) $who.BusinessUnitId)
    Save-LifecycleSetup
    $delegate = Invoke-LifecycleSetup Get "privileges?`$select=privilegeid&`$filter=name eq 'prvActOnBehalfOfAnotherUser'"
    if (@($delegate.value).Count -ne 1) { throw 'Cannot resolve the impersonation privilege.' }
    $forbidden = @($delegate.value[0].privilegeid)
    foreach ($logical in $report.entities.Keys) {
        $forbidden += @($report.entities[$logical].Privileges | Where-Object {
            -not (($logical -eq 'p14_request' -and $_.PrivilegeType -in @('Create', 'Read')) -or
                  ($logical -eq 'p14_attemptresult' -and $_.PrivilegeType -eq 'Read'))
        } | ForEach-Object PrivilegeId)
    }
    foreach ($alias in $report.users.Keys) {
        $u = $report.users[$alias]
        $u.callerAssignmentAttempted = $true
        Save-LifecycleSetup
        Invoke-LifecycleSetup Post "systemusers($($u.userId))/systemuserroles_association/`$ref" @{
            '@odata.id' = $base + "roles($($report.roleId))"
        } | Out-Null
        $effective = Invoke-LifecycleSetup Get "systemusers($($u.userId))/Microsoft.Dynamics.CRM.RetrieveUserPrivileges()"
        $u.hasForbiddenPrivileges = @($effective.RolePrivileges | Where-Object { $_.PrivilegeId -in $forbidden }).Count -ne 0
        Save-LifecycleSetup
        if ($u.hasForbiddenPrivileges) { throw "Existing roles or teams give $alias forbidden privileges; no existing roles will be removed." }
    }
    Invoke-LifecycleSetup Post 'connectionreferences' @{
        connectionreferenceid = $report.connectionReferenceId
        connectionreferencelogicalname = 'p14_sharedcommondataserviceforapps_lifecycle'
        connectionreferencedisplayname = 'Microsoft Dataverse Issue14LifecycleProbe'
        connectorid = '/providers/Microsoft.PowerApps/apis/shared_commondataserviceforapps'
        connectionid = $ConnectionName
    } | Out-Null
    Invoke-LifecycleSetup Post 'AddSolutionComponent' @{
        ComponentId = $report.connectionReferenceId; ComponentType = 10169
        SolutionUniqueName = 'Issue14LifecycleProbe'; AddRequiredComponents = $false; DoNotIncludeSubcomponents = $false
    } | Out-Null
    $bin = Join-Path $PSScriptRoot 'bin'
    New-Item -ItemType Directory -Force -Path $bin | Out-Null
    pac solution export --environment $report.environment --name Issue14LifecycleProbe --path (Join-Path $bin 'schema.unmanaged.zip') --managed false --overwrite
    if ($LASTEXITCODE -ne 0) { throw 'Lifecycle schema export failed.' }
    pac solution unpack --zipfile (Join-Path $bin 'schema.unmanaged.zip') --folder (Join-Path $PSScriptRoot 'src') --packagetype Unmanaged
    if ($LASTEXITCODE -ne 0) { throw 'Lifecycle schema unpack failed.' }
    $after = Invoke-LifecycleSetup Get (
        "publishers?`$select=friendlyname,description,customizationprefix,customizationoptionvalueprefix&`$filter=uniquename eq '$defaultName'"
    )
    foreach ($field in @('friendlyname', 'description', 'customizationprefix', 'customizationoptionvalueprefix')) {
        if (@($after.value).Count -ne 1 -or $after.value[0].$field -ne $report.baselineDefaultPublisher.$field) {
            throw 'The shared publisher metadata changed.'
        }
    }
    $report.status = 'Completed'
    Write-Output 'PASS: lifecycle schema, Active version key, exact caller/configuration roles and reference prepared; configuration role remains unassigned.'
} finally {
    Save-LifecycleSetup
}
