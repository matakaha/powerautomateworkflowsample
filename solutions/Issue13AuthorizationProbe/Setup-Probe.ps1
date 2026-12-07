[CmdletBinding()]
param(
    [Parameter(Mandatory)][uri]$EnvironmentUrl,
    [Parameter(Mandatory)][string]$UserManifestPath,
    [Parameter(Mandatory)][string]$ConnectionName,
    [Parameter(Mandatory)][string]$OutputPath,
    [Parameter(Mandatory)][switch]$ConfirmedEnvironmentChange,
    [switch]$ConfirmedPlatformPrivileges,
    [switch]$ResumePreparation
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Schema.ps1')
if (-not $ConfirmedEnvironmentChange -or $EnvironmentUrl.Scheme -ne 'https') {
    throw 'Explicit approval and an HTTPS Dataverse environment are required.'
}
if (-not $ConfirmedPlatformPrivileges) {
    throw 'Explicit acceptance of the four retained SharePoint platform privileges is required.'
}
if ((Test-Path -LiteralPath $OutputPath) -and -not $ResumePreparation) {
    throw 'Setup report already exists; preserve it and choose a new OutputPath.'
}
if ($ResumePreparation -and -not (Test-Path -LiteralPath $OutputPath)) {
    throw 'Resumption requires the original incomplete setup report.'
}
$org = $EnvironmentUrl.AbsoluteUri.TrimEnd('/')
$manifest = Get-Content -LiteralPath $UserManifestPath -Raw | ConvertFrom-Json -AsHashtable
if ($manifest.environment -ne $org -or -not $manifest.licenseConfirmedByUser) {
    throw 'The private user manifest must match the approved environment and license confirmation.'
}
$aliases = @($manifest.directoryUsers.Keys)
if ($aliases.Count -lt 3 -or $aliases.Count -gt 4 -or
    @($aliases | Where-Object { $_ -notin @('Applicant', 'ApproverA', 'ApproverB', 'Unrelated') }).Count -ne 0 -or
    @(@('Applicant', 'ApproverA', 'ApproverB') | Where-Object { $_ -notin $aliases }).Count -ne 0) {
    throw 'Select three or four distinct test users with the required role aliases.'
}
$directoryIds = foreach ($alias in $aliases) {
    if (-not $manifest.directoryUsers[$alias].accountEnabled) {
        throw "The selected $alias directory account is disabled."
    }
    ([guid]$manifest.directoryUsers[$alias].objectId).ToString()
}
if (@($directoryIds | Select-Object -Unique).Count -ne $aliases.Count) {
    throw 'Test role aliases must refer to distinct directory users.'
}
$tokenJson = az account get-access-token --resource $org --output json --only-show-errors
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace(($tokenJson -join ''))) {
    throw 'Unable to obtain the setup Dataverse token.'
}
$credentials = ($tokenJson -join "`n") | ConvertFrom-Json -AsHashtable
if ([string]::IsNullOrWhiteSpace($credentials.accessToken) -or
    [string]::IsNullOrWhiteSpace($credentials.tenant)) {
    throw 'The setup token must include the authenticated tenant.'
}
$token = $credentials.accessToken
$tenantId = ([guid]$credentials.tenant).ToString()
$credentials = $null
$tokenJson = $null
$base = $org + '/api/data/v9.2/'
$headers = @{
    Authorization = "Bearer $token"; Accept = 'application/json'
    'OData-Version' = '4.0'; 'OData-MaxVersion' = '4.0'
}
$report = if ($ResumePreparation) {
    Get-Content -LiteralPath $OutputPath -Raw | ConvertFrom-Json -AsHashtable
} else { [ordered]@{
    status = 'Incomplete'
    environment = $org
    publisherId = [guid]::NewGuid().ToString()
    solutionId = [guid]::NewGuid().ToString()
    roleId = [guid]::NewGuid().ToString()
    connectionReferenceId = [guid]::NewGuid().ToString()
    entities = [ordered]@{}
    users = [ordered]@{}
    baselineDefaultPublisher = $null
} }
if ($ResumePreparation -and ($report.status -ne 'Incomplete' -or $report.environment -ne $org)) {
    throw 'Only the original incomplete preparation for this environment can be resumed.'
}
if ($ResumePreparation -and $report.tenantId -and $report.tenantId -ne $tenantId) {
    throw 'The resumed setup authenticated to a different tenant.'
}
$report.tenantId = $tenantId

function Save-Setup {
    $report | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $OutputPath -Encoding utf8
}

function Invoke-SetupRequest {
    param([string]$Method, [string]$Path, [object]$Body, [switch]$InSolution)
    $h = $headers.Clone()
    if ($InSolution) { $h['MSCRM.SolutionUniqueName'] = 'Issue13AuthorizationProbe' }
    if ($Method -eq 'Get' -and ($Path.StartsWith('EntityDefinitions') -or
        $Path.Contains('Privileges') -or $Path.Contains('systemuserroles_association'))) {
        $h['Consistency'] = 'Strong'
    }
    $args = @{ Method = $Method; Uri = $base + $Path; Headers = $h }
    if ($null -ne $Body) {
        $args.ContentType = 'application/json'
        $args.Body = $Body | ConvertTo-Json -Depth 50 -Compress
    }
    Invoke-RestMethod @args
}

function Read-SelectedUser {
    param([guid]$DirectoryId)
    $rows = Invoke-SetupRequest Get (
        "systemusers?`$select=systemuserid,isdisabled,accessmode,applicationid,_businessunitid_value" +
        "&`$filter=azureactivedirectoryobjectid eq $DirectoryId"
    )
    if (@($rows.value).Count -gt 1) { throw 'Multiple users match a selected directory identity.' }
    if (@($rows.value).Count -eq 1) { return $rows.value[0] }
}

function Read-UserRoleIds {
    param([guid]$UserId)
    $rows = Invoke-SetupRequest Get (
        "systemusers($UserId)/systemuserroles_association?`$select=roleid"
    )
    $rows.value | ForEach-Object { $_.roleid }
}

try {
    $schemas = @(Get-ProbeSchemas)
    $entityFilter = ($schemas | ForEach-Object {
        "LogicalName eq '$($_.SchemaName.ToLowerInvariant())'"
    }) -join ' or '
    $collisionPaths = @(
        "roles?`$select=roleid&`$filter=name eq 'Issue 13 Caller Probe' or roleid eq $($report.roleId)",
        "connectionreferences?`$select=connectionreferenceid&`$filter=connectionreferencelogicalname eq 'p13_sharedcommondataserviceforapps_authorization' or connectionreferenceid eq $($report.connectionReferenceId)"
    )
    $existingRole = $null
    $existingReference = $null
    if (-not $ResumePreparation) {
        $collisionPaths += @(
            "publishers?`$select=publisherid&`$filter=uniquename eq 'Issue13AuthorizationProbePublisher' or customizationprefix eq 'p13'",
            "solutions?`$select=solutionid&`$filter=uniquename eq 'Issue13AuthorizationProbe'",
            "EntityDefinitions?`$select=MetadataId&`$filter=$entityFilter"
        )
    } else {
        $collisionPaths = @()
        $roles = Invoke-SetupRequest Get (
            "roles?`$select=roleid,name&`$filter=name eq 'Issue 13 Caller Probe' or roleid eq $($report.roleId)"
        )
        if (@($roles.value).Count -gt 1 -or
            (@($roles.value).Count -eq 1 -and
                ($roles.value[0].roleid -ne $report.roleId -or $roles.value[0].name -ne 'Issue 13 Caller Probe'))) {
            throw 'Resumption does not own the expected probe role.'
        }
        if (@($roles.value).Count -eq 1) { $existingRole = $roles.value[0] }
        $references = Invoke-SetupRequest Get (
            "connectionreferences?`$select=connectionreferenceid,connectionid,connectionreferencelogicalname" +
            "&`$filter=connectionreferencelogicalname eq 'p13_sharedcommondataserviceforapps_authorization' or connectionreferenceid eq $($report.connectionReferenceId)"
        )
        if (@($references.value).Count -gt 1 -or
            (@($references.value).Count -eq 1 -and
                ($references.value[0].connectionreferenceid -ne $report.connectionReferenceId -or
                 $references.value[0].connectionreferencelogicalname -ne 'p13_sharedcommondataserviceforapps_authorization' -or
                 $references.value[0].connectionid -ne $ConnectionName))) {
            throw 'Resumption does not own the expected connection reference.'
        }
        if (@($references.value).Count -eq 1) { $existingReference = $references.value[0] }
        $publisher = Invoke-SetupRequest Get (
            "publishers?`$select=publisherid,uniquename,customizationprefix" +
            "&`$filter=uniquename eq 'Issue13AuthorizationProbePublisher' or customizationprefix eq 'p13'"
        )
        $solution = Invoke-SetupRequest Get (
            "solutions?`$select=solutionid,_publisherid_value&`$filter=uniquename eq 'Issue13AuthorizationProbe'"
        )
        if (@($publisher.value).Count -ne 1 -or $publisher.value[0].publisherid -ne $report.publisherId -or
            @($solution.value).Count -ne 1 -or $solution.value[0].solutionid -ne $report.solutionId -or
            $solution.value[0]._publisherid_value -ne $report.publisherId) {
            throw 'Resumption does not own the expected solution and publisher.'
        }
        $actual = Invoke-SetupRequest Get (
            "EntityDefinitions?`$select=LogicalName,MetadataId&`$filter=$entityFilter"
        )
        $components = Invoke-SetupRequest Get (
            "solutioncomponents?`$select=objectid&`$filter=_solutionid_value eq $($report.solutionId) and componenttype eq 1"
        )
        if (@($actual.value).Count -ne $report.entities.Count -or
            @($components.value).Count -ne $report.entities.Count) {
            throw 'Unexpected tables exist; resumption will not adopt them.'
        }
        foreach ($table in $actual.value) {
            if (-not $report.entities.Contains($table.LogicalName) -or
                $report.entities[$table.LogicalName].MetadataId -ne $table.MetadataId -or
                $table.MetadataId -notin @($components.value.objectid)) {
                throw 'Resumption requires recorded tables belonging to this solution.'
            }
        }
    }
    foreach ($path in $collisionPaths) {
        $existing = Invoke-SetupRequest Get $path
        if (@($existing.value).Count -ne 0) {
            throw 'Probe namespace already exists; refusing to overwrite it.'
        }
    }
    $who = Invoke-SetupRequest Get 'WhoAmI'
    foreach ($alias in $aliases) {
        $id = [guid]$manifest.directoryUsers[$alias].objectId
        $u = Read-SelectedUser $id
        $baseline = @()
        if ($null -ne $u) {
            if ($u.systemuserid -eq $who.UserId -or $u.isdisabled -or $u.accessmode -ne 0 -or
                $null -ne $u.applicationid -or $u._businessunitid_value -ne $who.BusinessUnitId) {
                throw "The selected $alias user is not an enabled, separate, normal user in the probe business unit."
            }
            $baseline = @(Read-UserRoleIds ([guid]$u.systemuserid))
        }
        if ($ResumePreparation) {
            $entry = $report.users[$alias]
            $allowedRoles = @($entry.baselineDirectRoleIds) + @($report.roleId)
            if ($null -eq $entry -or $entry.directoryId -ne $id.ToString() -or
                ($null -ne $u -and $null -ne $entry.userId -and $entry.userId -ne $u.systemuserid) -or
                ($null -ne $u -and $null -eq $entry.userId -and -not $entry.roleAssignmentAttempted) -or
                ($null -eq $u -and $null -ne $entry.userId) -or
                @($baseline | Where-Object { $_ -notin $allowedRoles }).Count -ne 0 -or
                @($entry.baselineDirectRoleIds | Where-Object { $_ -notin $baseline }).Count -ne 0) {
                throw "Selected $alias registration or unrelated roles changed during preparation."
            }
            if ($null -ne $u) { $entry.userId = $u.systemuserid }
        } else { $report.users[$alias] = [ordered]@{
            directoryId = $id.ToString()
            userId = if ($null -ne $u) { $u.systemuserid } else { $null }
            existedBeforeSetup = ($null -ne $u)
            baselineDirectRoleIds = $baseline
            roleAssignmentAttempted = $false
        } }
    }
    $default = Invoke-SetupRequest Get (
        "publishers?`$select=uniquename,friendlyname,description,customizationprefix,customizationoptionvalueprefix" +
        "&`$filter=uniquename eq 'DefaultPublisherorg7d8b4170'"
    )
    if (@($default.value).Count -ne 1) { throw 'Expected the existing default publisher.' }
    if ($ResumePreparation) {
        foreach ($property in @('friendlyname', 'description', 'customizationprefix', 'customizationoptionvalueprefix')) {
            if ($default.value[0].$property -ne $report.baselineDefaultPublisher.$property) {
                throw 'Shared publisher metadata changed since the original setup.'
            }
        }
    } else {
        $report.baselineDefaultPublisher = $default.value[0]
    }
    Save-Setup
    if (-not $ResumePreparation) {
        Invoke-SetupRequest Post 'publishers' @{
        publisherid = $report.publisherId
        uniquename = 'Issue13AuthorizationProbePublisher'
        friendlyname = 'Issue 13 Authorization Probe Publisher'
        customizationprefix = 'p13'
        customizationoptionvalueprefix = 13131
    } | Out-Null
        Invoke-SetupRequest Post 'solutions' @{
        solutionid = $report.solutionId
        uniquename = 'Issue13AuthorizationProbe'
        friendlyname = 'Issue 13 Authorization Probe'
        version = '1.0.0.0'
        'publisherid@odata.bind' = '/publishers(' + $report.publisherId + ')'
    } | Out-Null
    }
    foreach ($schema in $schemas) {
        $logical = $schema.SchemaName.ToLowerInvariant()
        if (-not $report.entities.Contains($logical)) {
            Invoke-SetupRequest Post 'EntityDefinitions' $schema -InSolution | Out-Null
        }
        $metadata = Invoke-SetupRequest Get (
            "EntityDefinitions(LogicalName='$logical')?`$select=LogicalName,MetadataId,EntitySetName,PrimaryIdAttribute,Privileges"
        )
        $report.entities[$logical] = $metadata
        Save-Setup
        $callerColumns = Invoke-SetupRequest Get (
            "EntityDefinitions(LogicalName='$logical')/Attributes?`$select=LogicalName,IsValidForCreate,IsValidForUpdate" +
            "&`$filter=LogicalName eq 'createdby' or LogicalName eq 'createdonbehalfby'"
        )
        if (@($callerColumns.value).Count -ne 2 -or
            @($callerColumns.value | Where-Object { $_.IsValidForCreate -or $_.IsValidForUpdate }).Count -ne 0) {
            throw 'The caller identity columns must be platform-controlled.'
        }
    }
    $entityXml = ($report.entities.Keys | ForEach-Object { "<entity>$_</entity>" }) -join ''
    Invoke-SetupRequest Post 'PublishXml' @{
        ParameterXml = '<importexportxml><entities>' + $entityXml + '</entities></importexportxml>'
    } | Out-Null
    $privileges = @()
    foreach ($grant in @(
        @{ Table = 'p13_request'; Operation = 'Create' },
        @{ Table = 'p13_request'; Operation = 'Read' },
        @{ Table = 'p13_attemptresult'; Operation = 'Read' }
    )) {
        $p = @($report.entities[$grant.Table].Privileges | Where-Object {
            $_.PrivilegeType -eq $grant.Operation
        })
        if ($p.Count -ne 1 -or -not $p[0].CanBeBasic) {
            throw 'The required user-level probe privilege is unavailable.'
        }
        $privileges += @{ PrivilegeId = $p[0].PrivilegeId; Depth = 'Basic'; BusinessUnitId = $who.BusinessUnitId }
    }
    $platformNames = @(
        'prvReadSharePointDocument', 'prvReadSharePointData',
        'prvWriteSharePointData', 'prvCreateSharePointData'
    )
    $platformFilter = ($platformNames | ForEach-Object { "name eq '$_'" }) -join ' or '
    $platform = Invoke-SetupRequest Get (
        "privileges?`$select=privilegeid,name&`$filter=$platformFilter"
    )
    if (@($platform.value).Count -ne $platformNames.Count) {
        throw 'Could not identify all four explicitly accepted platform privileges.'
    }
    $expectedPrivileges = @($privileges) + @($platform.value | ForEach-Object {
        @{ PrivilegeId = $_.privilegeid; Depth = 'Global' }
    })
    $report.retainedPlatformPrivileges = @($platform.value)
    $report.platformPrivilegesAcknowledged = $true
    Save-Setup
    if ($null -eq $existingRole) {
        Invoke-SetupRequest Post 'roles' @{
            roleid = $report.roleId
            name = 'Issue 13 Caller Probe'
            'businessunitid@odata.bind' = '/businessunits(' + $who.BusinessUnitId + ')'
        } | Out-Null
        Invoke-SetupRequest Post ("roles($($report.roleId))/Microsoft.Dynamics.CRM.ReplacePrivilegesRole") @{
            Privileges = $privileges
        } | Out-Null
    }
    $actualRole = Invoke-SetupRequest Get (
        "RetrieveRolePrivilegesRole(RoleId=$($report.roleId))"
    )
    if (@($actualRole.RolePrivileges).Count -ne $expectedPrivileges.Count) {
        throw 'The probe role does not contain exactly the seven approved privileges.'
    }
    foreach ($actual in $actualRole.RolePrivileges) {
        $expected = @($expectedPrivileges | Where-Object PrivilegeId -eq $actual.PrivilegeId)
        if ($expected.Count -ne 1 -or $actual.Depth -ne $expected[0].Depth) {
            throw 'The probe role has an unexpected privilege or depth; existing roles will not be changed.'
        }
    }
    $report.verifiedRolePrivileges = @($actualRole.RolePrivileges)
    $report.verifiedRolePrivilegeCount = $expectedPrivileges.Count
    Save-Setup
    $roleComponent = Invoke-SetupRequest Get (
        "solutioncomponents?`$select=objectid&`$filter=_solutionid_value eq $($report.solutionId)" +
        " and componenttype eq 20 and objectid eq $($report.roleId)"
    )
    if (@($roleComponent.value).Count -eq 0) {
        Invoke-SetupRequest Post 'AddSolutionComponent' @{
            ComponentId = $report.roleId; ComponentType = 20
            SolutionUniqueName = 'Issue13AuthorizationProbe'
            AddRequiredComponents = $false; DoNotIncludeSubcomponents = $false
        } | Out-Null
    }
    $delegate = Invoke-SetupRequest Get (
        "privileges?`$select=privilegeid&`$filter=name eq 'prvActOnBehalfOfAnotherUser'"
    )
    if (@($delegate.value).Count -ne 1) { throw 'Could not identify the impersonation privilege.' }
    $forbidden = @($delegate.value[0].privilegeid)
    foreach ($logical in $report.entities.Keys) {
        $forbidden += @($report.entities[$logical].Privileges | Where-Object {
            -not (($logical -eq 'p13_request' -and $_.PrivilegeType -in @('Create', 'Read')) -or
                  ($logical -eq 'p13_attemptresult' -and $_.PrivilegeType -eq 'Read'))
        } | ForEach-Object { $_.PrivilegeId })
    }
    foreach ($alias in $aliases) {
        $entry = $report.users[$alias]
        $alreadyAssigned = $false
        if ($null -ne $entry.userId) {
            $alreadyAssigned = $report.roleId -in @(Read-UserRoleIds ([guid]$entry.userId))
        }
        if (-not $alreadyAssigned) {
            $entry.roleAssignmentAttempted = $true
            Save-Setup
            $nativeOutput = @(pac admin assign-user --environment $org --user $entry.directoryId --role 'Issue 13 Caller Probe' 2>&1)
            $entry.assignmentExitCode = $LASTEXITCODE
            $entry.assignmentErrors = @($nativeOutput | ForEach-Object { $_.ToString() } |
                Where-Object { $_ -match '^Error:|^Exception:|^Unable' } | ForEach-Object {
                    [regex]::Replace([regex]::Replace($_,
                        '[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+', '<account>'),
                        '(?i)\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b', '<id>')
                })
            Save-Setup
            if ($entry.assignmentExitCode -ne 0) {
                throw ("The selected $alias user could not be assigned the probe role. " +
                    ($entry.assignmentErrors -join ' ') + " ExitCode=$($entry.assignmentExitCode)")
            }
        }
        $u = Read-SelectedUser ([guid]$entry.directoryId)
        if ($null -eq $u -or $u.isdisabled -or $u.accessmode -ne 0 -or $null -ne $u.applicationid -or
            $u.systemuserid -eq $who.UserId -or $u._businessunitid_value -ne $who.BusinessUnitId) {
            throw "The provisioned $alias account is not an eligible non-administrator test user."
        }
        $entry.userId = $u.systemuserid
        $entry.directRoleIdsAfterAssignment = @(Read-UserRoleIds ([guid]$u.systemuserid))
        if ($report.roleId -notin $entry.directRoleIdsAfterAssignment) {
            throw "The selected $alias user does not have the probe role."
        }
        $effective = Invoke-SetupRequest Get (
            "systemusers($($u.systemuserid))/Microsoft.Dynamics.CRM.RetrieveUserPrivileges()"
        )
        $entry.hasForbiddenPrivileges = @($effective.RolePrivileges | Where-Object {
            $_.PrivilegeId -in $forbidden
        }).Count -ne 0
        Save-Setup
        if ($entry.hasForbiddenPrivileges) {
            throw "Existing roles or teams give $alias forbidden privileges; no existing role will be removed automatically."
        }
        Write-Output "PASS: $alias provisioned; no impersonation or forbidden probe privileges."
    }
    if ($null -eq $existingReference) {
        Invoke-SetupRequest Post 'connectionreferences' @{
            connectionreferenceid = $report.connectionReferenceId
            connectionreferencelogicalname = 'p13_sharedcommondataserviceforapps_authorization'
            connectionreferencedisplayname = 'Microsoft Dataverse Issue13AuthorizationProbe'
            connectorid = '/providers/Microsoft.PowerApps/apis/shared_commondataserviceforapps'
            connectionid = $ConnectionName
        } | Out-Null
    }
    $referenceComponent = Invoke-SetupRequest Get (
        "solutioncomponents?`$select=objectid&`$filter=_solutionid_value eq $($report.solutionId)" +
        " and componenttype eq 10169 and objectid eq $($report.connectionReferenceId)"
    )
    if (@($referenceComponent.value).Count -eq 0) {
        Invoke-SetupRequest Post 'AddSolutionComponent' @{
            ComponentId = $report.connectionReferenceId; ComponentType = 10169
            SolutionUniqueName = 'Issue13AuthorizationProbe'
            AddRequiredComponents = $false; DoNotIncludeSubcomponents = $false
        } | Out-Null
    }
    $output = Join-Path $PSScriptRoot 'bin'
    New-Item -ItemType Directory -Force -Path $output | Out-Null
    $zip = Join-Path $output 'schema.unmanaged.zip'
    pac solution export --environment $org --name Issue13AuthorizationProbe --path $zip --managed false --overwrite
    if ($LASTEXITCODE -ne 0) { throw 'Authorization schema export failed.' }
    pac solution unpack --zipfile $zip --folder (Join-Path $PSScriptRoot 'src') --packagetype Unmanaged
    if ($LASTEXITCODE -ne 0) { throw 'Authorization schema unpack failed.' }
    $after = Invoke-SetupRequest Get (
        "publishers?`$select=friendlyname,description,customizationprefix,customizationoptionvalueprefix" +
        "&`$filter=uniquename eq 'DefaultPublisherorg7d8b4170'"
    )
    if (@($after.value).Count -ne 1) { throw 'Expected the unchanged default publisher.' }
    foreach ($property in @('friendlyname', 'description', 'customizationprefix', 'customizationoptionvalueprefix')) {
        if ($after.value[0].$property -ne $report.baselineDefaultPublisher.$property) {
            throw 'Existing publisher metadata changed.'
        }
    }
    $report.status = 'Completed'
    Write-Output 'PASS: isolated schema, role and connection reference exported; default publisher preserved.'
} finally {
    Save-Setup
}
