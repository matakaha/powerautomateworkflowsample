[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SetupReportPath,
    [Parameter(Mandatory)][string]$AuthCacheRoot,
    [Parameter(Mandatory)][string]$OutputPath,
    [string[]]$PreviousReports = @(),
    [switch]$SmokeOnly,
    [Parameter(Mandatory)][switch]$ConfirmedMeasurement
)

$ErrorActionPreference = 'Stop'
if (-not $ConfirmedMeasurement) { throw 'Explicit lifecycle-measurement approval is required.' }
if (Test-Path -LiteralPath $OutputPath) { throw 'Preserve the previous lifecycle measurement.' }
$setup = Get-Content -LiteralPath $SetupReportPath -Raw | ConvertFrom-Json -AsHashtable
if ($setup.status -ne 'Completed' -or $setup.users.Count -ne 4 -or
    @($setup.callerPrivileges).Count -ne 7 -or @($setup.configurationPrivileges).Count -ne 9 -or
    $setup.routeVersionKey.EntityKeyIndexStatus -ne 'Active' -or -not $setup.platformPrivilegesAcknowledged) {
    throw 'Completed lifecycle preparation with the approved roles and Active version key is required.'
}
$base = $setup.environment + '/api/data/v9.2/'
$tokens = @{}
$previousConfig = $env:AZURE_CONFIG_DIR
$script:observerId = [guid]::Empty
. (Join-Path $PSScriptRoot '..\Probe.Client.ps1')
Get-ActorToken 'Admin' | Out-Null
foreach ($alias in $setup.users.Keys) { Get-ActorToken $alias | Out-Null }
$report = [ordered]@{
    status = 'Incomplete'; environment = $setup.environment; setupSolutionId = $setup.solutionId
    startedAt = [DateTime]::UtcNow.ToString('o'); directHttpAttempts = 0
    classificationPrefix = 'run-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '-'
    mode = if ($SmokeOnly) { 'Smoke' } else { 'Integration' }
    fixtures = [System.Collections.Generic.List[object]]::new()
    versions = [System.Collections.Generic.List[object]]::new()
    bindings = [System.Collections.Generic.List[object]]::new()
    attempts = [System.Collections.Generic.List[object]]::new()
    sentinels = [System.Collections.Generic.List[object]]::new()
    directCandidates = [System.Collections.Generic.List[object]]::new()
    deniedHttp = [System.Collections.Generic.List[object]]::new()
    checks = [System.Collections.Generic.List[object]]::new()
    races = [System.Collections.Generic.List[object]]::new()
    configurationAccessTransitions = [System.Collections.Generic.List[object]]::new()
    configurationRoleAdded = $false
}
$priorFixtures = 0
$priorAttempts = 0
$priorVersions = 0
$priorBindings = 0
$priorDirectHttpAttempts = 0
$priorSentinels = 0
foreach ($path in $PreviousReports) {
    $previous = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
    if ($previous.environment -ne $setup.environment -or $previous.setupSolutionId -ne $setup.solutionId) {
        throw 'Previous reports must belong to this lifecycle setup.'
    }
    $priorFixtures += @($previous.fixtures).Count
    $priorAttempts += @($previous.attempts).Count
    $priorVersions += @($previous.versions).Count
    $priorBindings += @($previous.bindings).Count
    $priorDirectHttpAttempts += $previous.directHttpAttempts
    $priorSentinels += @($previous.sentinels).Count
}
$zeroId = '00000000-0000-0000-0000-000000000000'

function Start-LifecycleDirectHttp {
    if ($priorDirectHttpAttempts + $report.directHttpAttempts -ge 100) { throw 'Approved cumulative direct-HTTP verification limit exceeded.' }
    $report.directHttpAttempts++
    Save-Report
}

function Set-ConfigurationAccess {
    param([bool]$Enabled)
    $started = [DateTime]::UtcNow
    $transition = [ordered]@{
        enabled = $Enabled; startedAt = $started.ToString('o'); reconciled = $false
        observations = [System.Collections.Generic.List[object]]::new()
    }
    $report.configurationAccessTransitions.Add($transition)
    $userId = $setup.users.Unrelated.userId
    $roleId = $setup.configurationRoleId
    $roles = Invoke-Dv Get "systemusers($userId)/systemuserroles_association?`$select=roleid" $null 'Admin' @{ Consistency = 'Strong' }
    $assigned = $roleId -in @($roles.value | ForEach-Object roleid)
    if ($Enabled -and -not $assigned) {
        $report.configurationRoleAdded = $true
        Save-Report
        Invoke-Dv Post "systemusers($userId)/systemuserroles_association/`$ref" @{ '@odata.id' = $base + "roles($roleId)" } | Out-Null
    } elseif (-not $Enabled -and $assigned) {
        Invoke-Dv Delete "systemusers($userId)/systemuserroles_association($roleId)/`$ref" | Out-Null
    }
    $after = Invoke-Dv Get "systemusers($userId)/systemuserroles_association?`$select=roleid" $null 'Admin' @{ Consistency = 'Strong' }
    if (($roleId -in @($after.value | ForEach-Object roleid)) -ne $Enabled) { throw 'The dedicated configuration role did not reach its requested state.' }
    $report.configurationRoleAdded = $Enabled
    Save-Report
    $configurationIds = @($setup.configurationPrivileges | Where-Object {
        $_.PrivilegeId -notin @($setup.callerPrivileges | ForEach-Object PrivilegeId)
    } | ForEach-Object PrivilegeId)
    if ($configurationIds.Count -ne 5) { throw 'The configuration privilege boundary is not the expected five isolated privileges.' }
    $deadline = $started.AddMinutes(5)
    do {
        $effective = Invoke-Dv Get "systemusers($userId)/Microsoft.Dynamics.CRM.RetrieveUserPrivileges()" $null 'Admin' @{ Consistency = 'Strong' }
        $count = @($effective.RolePrivileges | Where-Object { $_.PrivilegeId -in $configurationIds }).Count
        $expectedCount = if ($Enabled) { 5 } else { 0 }
        $observation = [ordered]@{ observedAt = [DateTime]::UtcNow.ToString('o'); effectiveCount = $count; actualReadStatus = $null }
        $transition.observations.Add($observation)
        if ($count -eq $expectedCount) {
            Start-LifecycleDirectHttp
            $status = 200
            try {
                Invoke-Dv Get 'p14_routebindings?$select=p14_routebindingid&$top=1' $null 'Unrelated' @{ Consistency = 'Strong' } | Out-Null
            } catch [Microsoft.PowerShell.Commands.HttpResponseException] {
                $status = [int]$_.Exception.Response.StatusCode
                if ($status -notin @(403, 404)) { throw }
            }
            $observation.actualReadStatus = $status
            if (($status -eq 200) -eq $Enabled) {
                $transition.reconciled = $true
                $transition.completedAt = [DateTime]::UtcNow.ToString('o')
                $transition.elapsedSeconds = ([DateTime]::UtcNow - $started).TotalSeconds
                Save-Report
                return
            }
        }
        Save-Report
        Start-Sleep -Seconds 30
    } while ([DateTime]::UtcNow -lt $deadline)
    throw 'Configuration role membership changed, but effective privileges and actual caller access did not reconcile within five minutes.'
}

function New-RouteVersion {
    param([string]$Name, [object[]]$Approvers, [string]$RouteId = ([guid]::NewGuid().ToString()), [int]$Number = 1)
    if ($priorVersions + $report.versions.Count -ge 20) { throw 'Approved cumulative route-version limit exceeded.' }
    $v = [ordered]@{ id = [guid]::NewGuid().ToString(); routeId = $RouteId; number = $Number; name = $Name; approverIds = @($Approvers) }
    $report.versions.Add($v)
    Save-Report
    Invoke-Dv Post 'p14_routeversions' @{
        p14_routeversionid = $v.id; p14_name = $Name; p14_routekey = $RouteId; p14_versionnumber = $Number
        p14_payload = @{ approverIds = @($Approvers) } | ConvertTo-Json -Depth 20 -Compress
    } 'Unrelated' @{ Consistency = 'Strong' } | Out-Null
    $row = Invoke-Dv Get "p14_routeversions($($v.id))?`$select=p14_payload,p14_routekey,p14_versionnumber"
    $v.originalETag = $row.'@odata.etag'
    $v
}

function New-RouteBinding {
    param([string]$Classification, [string]$VersionId)
    if ($priorBindings + $report.bindings.Count -ge 30) { throw 'Approved cumulative route-binding limit exceeded.' }
    $b = [ordered]@{
        id = [guid]::NewGuid().ToString(); classification = $report.classificationPrefix + $Classification; versionId = $VersionId
    }
    $report.bindings.Add($b)
    Save-Report
    Invoke-Dv Post 'p14_routebindings' @{
        p14_routebindingid = $b.id; p14_name = 'Issue14-' + $Classification
        p14_classification = $b.classification; p14_versionkey = $VersionId
    } 'Unrelated' @{ Consistency = 'Strong' } | Out-Null
    $b
}

function New-Workflow {
    param([string]$Name, [string]$Classification = 'single', [string]$ApplicationRef)
    if ($priorFixtures + $report.fixtures.Count -ge 40) { throw 'Approved cumulative workflow limit exceeded.' }
    $f = [ordered]@{
        id = [guid]::NewGuid().ToString(); name = $Name
        classification = $Classification -replace '^(\s*)', ('${1}' + $report.classificationPrefix)
        applicationRef = if ($ApplicationRef) { $ApplicationRef } else { 'Issue14-' + $Name }
    }
    $report.fixtures.Add($f)
    Save-Report
    $f
}

function New-LifecycleOperation {
    param([object]$Fixture, [string]$Decision = 'Start', [object]$State, [string]$Reason = '')
    $op = [ordered]@{
        operationId = [guid]::NewGuid().ToString(); instanceId = $Fixture.id; decision = $Decision; reason = $Reason
    }
    if ($Decision -eq 'Start') {
        $op.classification = $Fixture.classification; $op.applicationRef = $Fixture.applicationRef
    } elseif ($Decision -in @('Approve', 'Reject', 'Return', 'Resubmit')) {
        if ($null -eq $State) { throw 'State-changing operations require a read state.' }
        $op.stageId = $State.stageId; $op.cycleId = $State.cycleId; $op.expectedRevision = $State.revision
    }
    $op
}

function Get-LifecycleCanonicalRequest {
    param([System.Collections.IDictionary]$InputBody, [string]$ActorId)
    @{
        operationId = $InputBody.operationId.ToLowerInvariant(); instanceId = $InputBody.instanceId.ToLowerInvariant()
        stageId = if ($InputBody.decision -eq 'Start') { $InputBody.instanceId.ToLowerInvariant() }
            elseif ($InputBody.stageId) { $InputBody.stageId.ToLowerInvariant() } else { $zeroId }
        expectedRevision = [long]$InputBody.expectedRevision
        decision = $InputBody.decision; reason = [string]$InputBody.reason; actorId = $ActorId.ToLowerInvariant()
        cycleId = if ($InputBody.cycleId) { $InputBody.cycleId.ToLowerInvariant() } else { $zeroId }
        classification = ([string]$InputBody.classification).Trim().ToLowerInvariant()
        applicationRef = [string]$InputBody.applicationRef
    }
}

function Read-Lifecycle {
    param([object]$Fixture)
    $s = Invoke-Dv Get ("p14_instances?`$select=p14_payload&`$filter=p14_instanceid eq $($Fixture.id)")
    if (@($s.value).Count -gt 1) { throw 'More than one workflow exists for a primary key.' }
    $history = Invoke-Dv Get ("p14_histories?`$select=p14_historyid,p14_payload&`$filter=p14_instancekey eq '$($Fixture.id)'")
    $all = Invoke-Dv Get 'p14_operationresults?$select=p14_operationresultid,p14_payload'
    if ($history.'@odata.nextLink' -or $all.'@odata.nextLink') { throw 'Measurement pagination is required.' }
    $results = @($all.value | Where-Object { ($_.p14_payload | ConvertFrom-Json).request.instanceId -eq $Fixture.id })
    [ordered]@{
        state = if (@($s.value).Count) { $s.value[0].p14_payload | ConvertFrom-Json -AsHashtable } else { $null }
        stateETag = if (@($s.value).Count) { $s.value[0].'@odata.etag' } else { $null }
        history = @($history.value | Sort-Object p14_historyid | ForEach-Object {
            @{ id = $_.p14_historyid; etag = $_.'@odata.etag'; payload = $_.p14_payload }
        })
        results = @($results | Sort-Object p14_operationresultid | ForEach-Object {
            @{ id = $_.p14_operationresultid; etag = $_.'@odata.etag'; payload = $_.p14_payload }
        })
    }
}

function Lifecycle-Fingerprint {
    param([object]$Snapshot)
    @(
        $Snapshot.stateETag
        @($Snapshot.history | ForEach-Object { $_.id + ':' + $_.etag + ':' + $_.payload }) -join '|'
        @($Snapshot.results | ForEach-Object { $_.id + ':' + $_.etag + ':' + $_.payload }) -join '|'
    ) -join "`n"
}

function Submit-Lifecycle {
    param([object]$Operation, [string]$Actor, [string]$Route = 'A', [string]$Id, [string]$PeerId, [switch]$Synchronize)
    if ($priorAttempts + $report.attempts.Count -ge 250) { throw 'Approved cumulative transport limit exceeded.' }
    $idValue = if ($Id) { $Id } else { [guid]::NewGuid().ToString() }
    $payload = [ordered]@{}
    foreach ($key in $Operation.Keys) { $payload[$key] = $Operation[$key] }
    $payload.attemptId = $idValue; $payload.peerAttemptId = if ($PeerId) { $PeerId } else { $idValue }
    $payload.synchronize = [bool]$Synchronize
    $a = [ordered]@{ id = $idValue; actor = $Actor; route = $Route; input = $payload; ack = $null }
    $report.attempts.Add($a)
    Save-Report
    Invoke-Dv Post 'p14_requests' @{
        p14_requestid = $idValue; p14_name = 'Issue14 request'; p14_route = $Route
        p14_payload = $payload | ConvertTo-Json -Depth 20 -Compress
    } $Actor | Out-Null
    $created = Invoke-Dv Get "p14_requests($idValue)?`$select=_createdby_value,_createdonbehalfby_value"
    Assert-Probe ($created._createdby_value -eq $setup.users[$Actor].userId -and $null -eq $created._createdonbehalfby_value) 'Transport creator matches the actual selected user, without impersonation'
    $a
}

function Wait-Lifecycle {
    param([object]$Attempt, [string]$Phase = 'Completed')
    $deadline = [DateTime]::UtcNow.AddMinutes(4)
    do {
        $rows = Invoke-Dv Get (
            "p14_attemptresults?`$select=p14_payload,_ownerid_value&`$filter=p14_attemptresultid eq $($Attempt.id)"
        ) $null $Attempt.actor
        if (@($rows.value).Count -gt 1) { throw 'Duplicate protected response.' }
        if (@($rows.value).Count -eq 1) {
            if ($rows.value[0]._ownerid_value -ne $setup.users[$Attempt.actor].userId) { throw 'Response ownership differs from its real sender.' }
            $ack = $rows.value[0].p14_payload | ConvertFrom-Json -AsHashtable
            if ($ack.phase -eq $Phase) {
                if ($Phase -eq 'Completed') { $Attempt.ack = $ack }
                Save-Report
                return $ack
            }
            if ($Phase -eq 'Reading' -and $ack.phase -eq 'Completed') { throw 'Race completed before reaching its required barrier.' }
        }
        Start-Sleep -Seconds 1
    } while ([DateTime]::UtcNow -lt $deadline)
    throw 'Lifecycle response timed out; the incomplete report preserves all cleanup IDs.'
}

function Run-Lifecycle {
    param([object]$Operation, [string]$Actor = 'Applicant', [string]$Expected = 'Accepted')
    $a = Submit-Lifecycle $Operation $Actor
    $ack = Wait-Lifecycle $a
    Assert-Probe ($ack.code -eq $Expected) "$Actor receives $Expected for $($Operation.decision)"
    if ($Expected -in @('Forbidden', 'InvalidRequest', 'ContentMismatch', 'TechnicalError')) {
        Assert-Probe ($null -eq $ack.result) 'Authentication/input/technical refusal does not expose a stored result'
    }
    $a
}

function Assert-LifecycleUnchanged {
    param([object]$Fixture, [object]$Operation, [string]$Actor, [string]$Expected)
    $before = Read-Lifecycle $Fixture
    $a = Run-Lifecycle $Operation $Actor $Expected
    $after = Read-Lifecycle $Fixture
    $fixedRejection = $Expected -in @('Conflict', 'NoRoute', 'AmbiguousRoute', 'InvalidRoute') -and
        $Operation.operationId -notin @($before.results.id)
    if ($fixedRejection) {
        $new = @($after.results | Where-Object id -eq $Operation.operationId)
        $withoutNew = @{ stateETag = $after.stateETag; history = $after.history; results = @($after.results | Where-Object id -ne $Operation.operationId) }
        Assert-Probe ($new.Count -eq 1 -and $a.ack.result.applied -eq $false -and
            (Lifecycle-Fingerprint $before) -ceq (Lifecycle-Fingerprint $withoutNew)) 'A fixed business refusal creates only its own Final result'
    } else {
        Assert-Probe ((Lifecycle-Fingerprint $before) -ceq (Lifecycle-Fingerprint $after)) 'Read/refusal/replay preserves state, history and existing results'
    }
    $a
}

function Expect-LifecycleDenied {
    param([string]$Name, [string]$Method, [string]$Path, [object]$Body, [string]$Actor, [int[]]$Statuses = @(403, 404),
        [string[]]$Codes = @(), [hashtable]$Extra = @{})
    Start-LifecycleDirectHttp
    if ($Method -eq 'Post') {
        foreach ($key in $Body.Keys) {
            if ($key -match '^p14_[a-z]+id$') {
                $report.directCandidates.Add(@{ table = $Path; id = ([guid]$Body[$key]).ToString(); name = $Body.p14_name })
                Save-Report
            }
        }
    }
    try { Invoke-Dv $Method $Path $Body $Actor $Extra | Out-Null } catch [Microsoft.PowerShell.Commands.HttpResponseException] {
        $status = [int]$_.Exception.Response.StatusCode
        if ($status -notin $Statuses) { throw }
        $code = $null
        if (-not [string]::IsNullOrWhiteSpace($_.ErrorDetails.Message) -and $_.ErrorDetails.Message.TrimStart().StartsWith('{')) {
            $code = ($_.ErrorDetails.Message | ConvertFrom-Json).error.code
        }
        if ($Codes.Count -and $code -notin $Codes) { throw "The $Name rejection was not the expected constraint error." }
        $report.deniedHttp.Add(@{ name = $Name; actor = $Actor; status = $status; code = $code })
        Save-Report
        return
    }
    throw "Unexpected access permitted: $Name"
}

function Assert-LifecycleHistory {
    param([object[]]$Entries, [object[]]$Stored)
    Assert-Probe ($Entries.Count -eq $Stored.Count) 'Public lifecycle history contains every accepted event'
    $used = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($entry in $Entries) {
        $matching = @()
        foreach ($row in $Stored) {
            $p = $row.payload | ConvertFrom-Json -AsHashtable
            $expected = @{
                stageId = if ($p.request.decision -eq 'Start') { $p.result.stageId } else { $p.request.stageId }
                actorId = $p.request.actorId; decision = $p.request.decision; reason = $p.request.reason
                receivedAt = $p.audit.receivedAt; cycleId = $p.result.cycleId
                cycleNumber = $p.result.cycleNumber; routeVersionId = $p.result.routeVersionId
            }
            if ($entry -is [System.Collections.IDictionary] -and (Test-SameBusinessResult $entry $expected)) { $matching += $row.id }
        }
        Assert-Probe ($matching.Count -eq 1 -and $used.Add([string]$matching[0])) 'History exposes exactly eight approved business fields without Final requests/results or operation IDs'
    }
}

function Add-HistoryCollision {
    param([object]$Fixture, [string]$StageId, [object]$ForeignFinal)
    if ($priorSentinels + $report.sentinels.Count -ge 6) { throw 'Approved cumulative synthetic-collision limit exceeded.' }
    $s = [ordered]@{ id = $StageId; targetInstanceId = $Fixture.id; deleted = $false }
    $report.sentinels.Add($s)
    Save-Report
    Invoke-Dv Post 'p14_histories' @{
        p14_historyid = $StageId; p14_name = 'Issue14 fault sentinel'
        p14_instancekey = $ForeignFinal.request.instanceId
        p14_payload = $ForeignFinal | ConvertTo-Json -Depth 30 -Compress
    } | Out-Null
    $s.etag = (Invoke-Dv Get "p14_histories($StageId)?`$select=p14_payload").'@odata.etag'
    Save-Report
    $s
}

function Remove-HistoryCollision {
    param([object]$Sentinel)
    $current = Invoke-Dv Get "p14_histories($($Sentinel.id))?`$select=p14_name"
    if ($current.p14_name -ne 'Issue14 fault sentinel' -or $current.'@odata.etag' -ne $Sentinel.etag) {
        throw 'The fault sentinel changed; it will not be deleted.'
    }
    Invoke-Dv Delete "p14_histories($($Sentinel.id))" $null 'Admin' @{ 'If-Match' = $Sentinel.etag } | Out-Null
    $Sentinel.deleted = $true
    Save-Report
}

function Run-LifecycleRace {
    param([string]$Decision, [bool]$SameId)
    $f = New-Workflow ("Race-$Decision-$SameId")
    $state = $null
    $actor = 'Applicant'
    if ($Decision -ne 'Start') {
        Run-Lifecycle (New-LifecycleOperation $f) | Out-Null
        $state = (Read-Lifecycle $f).state
        $actor = 'ApproverA'
        if ($Decision -eq 'Resubmit') {
            Run-Lifecycle (New-LifecycleOperation $f 'Return' $state 'Synthetic correction required') 'ApproverA' | Out-Null
            $state = (Read-Lifecycle $f).state
            $actor = 'Applicant'
        }
    }
    $aOp = New-LifecycleOperation $f $Decision $state 'Synthetic concurrent operation'
    $bOp = if ($SameId) { $aOp } else {
        $otherDecision = if ($Decision -in @('Approve', 'Return')) { 'Reject' } else { $Decision }
        New-LifecycleOperation $f $otherDecision $state 'Synthetic concurrent operation'
    }
    $aId = [guid]::NewGuid().ToString()
    $bId = [guid]::NewGuid().ToString()
    $before = Read-Lifecycle $f
    $a = Submit-Lifecycle $aOp $actor 'A' -Id $aId -PeerId $bId -Synchronize
    Wait-Lifecycle $a 'Reading' | Out-Null
    Assert-Probe ((Lifecycle-Fingerprint $before) -ceq (Lifecycle-Fingerprint (Read-Lifecycle $f))) 'A race barrier is not a business commit'
    $b = Submit-Lifecycle $bOp $actor 'B' -Id $bId -PeerId $aId -Synchronize
    $aa = Wait-Lifecycle $a
    $bb = Wait-Lifecycle $b
    $after = Read-Lifecycle $f
    $priorRevision = if ($null -eq $state) { 0 } else { $state.revision }
    Assert-Probe ($aa.flowId -ne $bb.flowId -and $aa.readState.revision -eq $priorRevision -and
        $bb.readState.revision -eq $priorRevision -and $aa.readState.stageId -eq $bb.readState.stageId -and
        $aa.readState.cycleId -eq $bb.readState.cycleId) 'Independent lifecycle flows read the same stage, cycle and revision'
    $end = @([datetime]$aa.completedAt, [datetime]$bb.completedAt) | Sort-Object | Select-Object -First 1
    $start = @([datetime]$aa.readAt, [datetime]$bb.readAt) | Sort-Object | Select-Object -Last 1
    $overlap = ($end - $start).TotalSeconds
    Assert-Probe ($overlap -gt 0 -and $after.state.revision -eq $priorRevision + 1 -and
        $after.history.Count -eq $before.history.Count + 1) 'Concurrent lifecycle requests apply exactly one transition with positive overlap'
    if ($SameId) {
        Assert-Probe ($aa.code -eq 'Accepted' -and $bb.code -eq 'Accepted' -and
            @(@($aa, $bb) | Where-Object newlyApplied).Count -eq 1 -and
            (Test-SameBusinessResult $aa.result $bb.result) -and $after.results.Count -eq $before.results.Count + 1) 'Same-ID lifecycle sends recover one immutable result'
    } else {
        Assert-Probe (@(@($aa, $bb) | Where-Object code -eq 'Accepted').Count -eq 1 -and
            @(@($aa, $bb) | Where-Object code -eq 'Conflict').Count -eq 1 -and
            $after.results.Count -eq $before.results.Count + 2) 'Different-ID lifecycle sends fix one success and one conflict'
        $loser = if ($aa.code -eq 'Conflict') { $aOp } else { $bOp }
        $replay = Assert-LifecycleUnchanged $f $loser $actor 'Conflict'
        Assert-Probe $replay.ack.replayed 'A losing lifecycle request keeps its original refusal'
    }
    $report.races.Add(@{ decision = $Decision; sameId = $SameId; overlapSeconds = $overlap; a = $a.id; b = $b.id })
    Save-Report
}

try {
    Save-Report
    if ($SmokeOnly) {
        Set-ConfigurationAccess $true
        $version = New-RouteVersion 'Smoke v1' @($setup.users.ApproverA.userId)
        New-RouteBinding 'smoke' $version.id | Out-Null
        Set-ConfigurationAccess $false
        $fixture = New-Workflow 'Smoke' 'smoke'
        $start = Run-Lifecycle (New-LifecycleOperation $fixture)
        $observed = Read-Lifecycle $fixture
        Assert-Probe ($observed.state.revision -eq 1 -and $observed.state.routeVersionId -eq $version.id -and
            $observed.history.Count -eq 1 -and $observed.results.Count -eq 1) 'Smoke start creates one state/history/Final on its configured route'
        $external = Assert-LifecycleUnchanged $fixture (New-LifecycleOperation $fixture 'GetState') 'Applicant' 'ReadAccepted'
        Assert-Probe ($external.ack.result.Count -eq $observed.state.Count) 'External state and independent state have the same shape'
        foreach ($field in $observed.state.Keys) {
            $same = if ($field -eq 'approverIds') {
                (@($external.ack.result[$field]) -join ',') -ceq (@($observed.state[$field]) -join ',')
            } else { [object]::Equals($external.ack.result[$field], $observed.state[$field]) }
            Assert-Probe $same 'External state matches its independent persisted observation'
        }
        $public = Assert-LifecycleUnchanged $fixture (New-LifecycleOperation $fixture 'GetHistory') 'Applicant' 'ReadAccepted'
        Assert-LifecycleHistory @($public.ack.result) $observed.history
        $final = $observed.results[0].payload | ConvertFrom-Json -AsHashtable
        Assert-Probe (Test-SameBusinessResult $start.ack.result $final.result) 'Smoke response matches its independently read Final result'
        $fixture.finalObservation = $observed
        $report.status = 'SmokeCompleted'
        $report.completedAt = [DateTime]::UtcNow.ToString('o')
        Write-Output 'PASS: authenticated start/state/public-history smoke only; full integration scenarios remain unmeasured.'
        return
    }
    Set-ConfigurationAccess $true
    $aUser = $setup.users.ApproverA.userId
    $bUser = $setup.users.ApproverB.userId
    $single = New-RouteVersion 'Single v1' @($aUser)
    $sequential = New-RouteVersion 'Sequential v1' @($aUser, $bUser)
    New-RouteBinding 'single' $single.id | Out-Null
    $sequentialBinding = New-RouteBinding 'sequential' $sequential.id
    New-RouteBinding 'ambiguous' $single.id | Out-Null
    New-RouteBinding 'ambiguous' $sequential.id | Out-Null
    New-RouteBinding 'missing-version' ([guid]::NewGuid().ToString()) | Out-Null
    New-RouteBinding 'malformed-version' 'null or true' | Out-Null
    New-RouteBinding 'empty-reference' '' | Out-Null
    $inactive = New-RouteBinding 'inactive' $single.id
    Invoke-Dv Patch "p14_routebindings($($inactive.id))" @{ statecode = 1; statuscode = 2 } 'Unrelated' @{ Consistency = 'Strong' } | Out-Null
    foreach ($bad in @(
        @{ Name = 'empty'; Users = @() },
        @{ Name = 'self'; Users = @($setup.users.Applicant.userId) },
        @{ Name = 'duplicate'; Users = @($aUser, $aUser.ToUpperInvariant()) },
        @{ Name = 'missing-user'; Users = @([guid]::NewGuid().ToString()) },
        @{ Name = 'malformed-user'; Users = @('not-a-guid') },
        @{ Name = 'multiple-per-stage'; Users = @(,@($aUser, $bUser)) }
    )) {
        $v = New-RouteVersion ('Invalid ' + $bad.Name) $bad.Users
        New-RouteBinding $bad.Name $v.id | Out-Null
    }
    Expect-LifecycleDenied 'Configuration cannot overwrite a registered version' Patch "p14_routeversions($($single.id))" @{ p14_payload = '{}' } 'Unrelated' -Extra @{ Consistency = 'Strong' }
    Expect-LifecycleDenied 'Configuration cannot delete a registered version' Delete "p14_routeversions($($single.id))" $null 'Unrelated' -Extra @{ Consistency = 'Strong' }
    Expect-LifecycleDenied 'A route/version number cannot be registered twice' Post 'p14_routeversions' @{
        p14_routeversionid = [guid]::NewGuid().ToString(); p14_name = 'Duplicate version test'
        p14_routekey = $single.routeId; p14_versionnumber = 1; p14_payload = '{"approverIds":[]}'
    } 'Unrelated' @(400, 409, 412) @('0x80060892', '0x80040237') @{ Consistency = 'Strong' }
    Set-ConfigurationAccess $false
    Expect-LifecycleDenied 'Ordinary callers cannot change route selection' Patch "p14_routebindings($($sequentialBinding.id))" @{ p14_versionkey = $single.id } 'Unrelated' -Extra @{ Consistency = 'Strong' }

    $rejectedStarts = @{}
    foreach ($case in @(
        @{ Classification = 'no-route'; Code = 'NoRoute' }, @{ Classification = 'ambiguous'; Code = 'AmbiguousRoute' },
        @{ Classification = 'missing-version'; Code = 'InvalidRoute' }, @{ Classification = 'empty'; Code = 'InvalidRoute' },
        @{ Classification = 'malformed-version'; Code = 'InvalidRoute' }, @{ Classification = 'malformed-user'; Code = 'InvalidRoute' },
        @{ Classification = 'empty-reference'; Code = 'InvalidRoute' }, @{ Classification = 'inactive'; Code = 'NoRoute' },
        @{ Classification = 'self'; Code = 'InvalidRoute' }, @{ Classification = 'duplicate'; Code = 'InvalidRoute' },
        @{ Classification = 'missing-user'; Code = 'InvalidRoute' }, @{ Classification = 'multiple-per-stage'; Code = 'InvalidRoute' }
    )) {
        $f = New-Workflow ('Invalid-' + $case.Classification) $case.Classification
        $op = New-LifecycleOperation $f
        $first = Assert-LifecycleUnchanged $f $op 'Applicant' $case.Code
        $replay = Assert-LifecycleUnchanged $f $op 'Applicant' $case.Code
        Assert-Probe ($replay.ack.replayed -and (Test-SameBusinessResult $first.ack.result $replay.ack.result)) 'A rejected start has an immutable owner-bound Final result'
        Assert-Probe ($first.ack.result.code -eq $case.Code -and $first.ack.result.status -eq 'NotStarted' -and
            $null -eq $first.ack.result.stageId -and $null -eq $first.ack.result.cycleId) 'An unstarted workflow has no public stage or cycle identity'
        Assert-Probe ($null -eq (Read-Lifecycle $f).state) 'Invalid or ambiguous routing creates no workflow'
        $rejectedStarts[$case.Classification] = @{ fixture = $f; operation = $op; response = $first }
    }
    $noRoute = $rejectedStarts['no-route']
    $queryRejected = New-LifecycleOperation $noRoute.fixture 'GetResult'
    $queryRejected.operationId = $noRoute.operation.operationId
    Assert-LifecycleUnchanged $noRoute.fixture $queryRejected 'Applicant' 'NoRoute' | Out-Null
    Assert-LifecycleUnchanged $noRoute.fixture $queryRejected 'ApproverA' 'Forbidden' | Out-Null
    Set-ConfigurationAccess $true
    New-RouteBinding 'no-route' $single.id | Out-Null
    Set-ConfigurationAccess $false
    Assert-LifecycleUnchanged $noRoute.fixture $noRoute.operation 'Applicant' 'NoRoute' | Out-Null
    Run-Lifecycle (New-LifecycleOperation $noRoute.fixture) | Out-Null
    Assert-Probe ((Read-Lifecycle $noRoute.fixture).state.revision -eq 1) 'A repaired route starts with a new operation ID, not by changing a fixed refusal'

    $one = New-Workflow 'Single' '  SiNgLe  '
    $startOne = New-LifecycleOperation $one
    $forgedStart = [ordered]@{}
    foreach ($key in $startOne.Keys) { $forgedStart[$key] = $startOne[$key] }
    $forgedStart.actorId = $setup.users.Applicant.userId
    Assert-LifecycleUnchanged $one $forgedStart 'Unrelated' 'Forbidden' | Out-Null
    $oneStart = Run-Lifecycle $startOne
    $pending = Read-Lifecycle $one
    Assert-Probe ($pending.state.revision -eq 1 -and $pending.state.cycleNumber -eq 1 -and
        $pending.state.routeVersionId -eq $single.id -and
        $pending.state.classification -eq ($report.classificationPrefix + 'single')) 'Start resolves normalized classification and creates the first cycle/revision'
    Assert-LifecycleUnchanged $one (New-LifecycleOperation $one 'Approve' $pending.state) 'Applicant' 'Forbidden' | Out-Null
    Run-Lifecycle (New-LifecycleOperation $one 'Approve' $pending.state) 'ApproverA' | Out-Null
    $done = Read-Lifecycle $one
    Assert-Probe ($done.state.status -eq 'Approved' -and $done.state.revision -eq 2) 'A single approval reaches its terminal result'
    Assert-LifecycleUnchanged $one (New-LifecycleOperation $one 'Approve' $done.state) 'ApproverA' 'Conflict' | Out-Null
    Assert-LifecycleUnchanged $one (New-LifecycleOperation $one 'Resubmit' $done.state) 'Applicant' 'Conflict' | Out-Null
    Assert-LifecycleUnchanged $one (New-LifecycleOperation $one) 'Applicant' 'Conflict' | Out-Null
    $originalStart = Assert-LifecycleUnchanged $one $startOne 'Applicant' 'Accepted'
    Assert-Probe ($originalStart.ack.replayed -and (Test-SameBusinessResult $originalStart.ack.result $oneStart.ack.result)) 'A completed workflow still returns its original start result'
    $changedStart = [ordered]@{}
    foreach ($key in $startOne.Keys) { $changedStart[$key] = $startOne[$key] }
    $changedStart.applicationRef += '-changed'
    Assert-LifecycleUnchanged $one $changedStart 'Applicant' 'ContentMismatch' | Out-Null
    $changedStart.applicationRef = $startOne.applicationRef
    $changedStart.classification = $report.classificationPrefix + 'sequential'
    Assert-LifecycleUnchanged $one $changedStart 'Applicant' 'ContentMismatch' | Out-Null
    $changedStart.classification = $one.classification.Trim().ToLowerInvariant()
    $normalizedReplay = Assert-LifecycleUnchanged $one $changedStart 'Applicant' 'Accepted'
    Assert-Probe $normalizedReplay.ack.replayed 'Classification normalization preserves the same logical start'

    $oldRoute = New-Workflow 'PinnedRoute' 'sequential'
    Run-Lifecycle (New-LifecycleOperation $oldRoute) | Out-Null
    $firstState = (Read-Lifecycle $oldRoute).state
    $firstApproval = New-LifecycleOperation $oldRoute 'Approve' $firstState
    Run-Lifecycle $firstApproval 'ApproverA' | Out-Null
    $secondState = (Read-Lifecycle $oldRoute).state
    Assert-Probe ($secondState.status -eq 'Pending' -and $secondState.stageIndex -eq 1) 'Sequential approval selects the next configured stage'
    Set-ConfigurationAccess $true
    $newVersion = New-RouteVersion 'Sequential v2' @($bUser, $aUser) $sequential.routeId 2
    Invoke-Dv Patch "p14_routebindings($($sequentialBinding.id))" @{ p14_versionkey = $newVersion.id } 'Unrelated' @{ Consistency = 'Strong' } | Out-Null
    $sequentialBinding.versionId = $newVersion.id
    Save-Report
    Expect-LifecycleDenied 'A used version remains immutable for configuration writers' Patch "p14_routeversions($($sequential.id))" @{ p14_versionnumber = 3 } 'Unrelated' -Extra @{ Consistency = 'Strong' }
    Set-ConfigurationAccess $false
    Assert-LifecycleUnchanged $oldRoute (New-LifecycleOperation $oldRoute 'Return' $secondState 'Correction required') 'ApproverA' 'Forbidden' | Out-Null
    Assert-LifecycleUnchanged $oldRoute (New-LifecycleOperation $oldRoute 'Return' $secondState) 'ApproverB' 'InvalidRequest' | Out-Null
    Run-Lifecycle (New-LifecycleOperation $oldRoute 'Return' $secondState 'Correction required') 'ApproverB' | Out-Null
    $returned = (Read-Lifecycle $oldRoute).state
    Assert-Probe ($returned.status -eq 'Returned') 'A later-stage approver returns the workflow to its applicant'
    $resubmit = New-LifecycleOperation $oldRoute 'Resubmit' $returned
    Assert-LifecycleUnchanged $oldRoute $resubmit 'ApproverB' 'Forbidden' | Out-Null
    Assert-LifecycleUnchanged $oldRoute $resubmit 'Unrelated' 'Forbidden' | Out-Null
    Run-Lifecycle $resubmit | Out-Null
    $restarted = Read-Lifecycle $oldRoute
    Assert-Probe ($restarted.state.cycleNumber -eq 2 -and $restarted.state.cycleId -ne $returned.cycleId -and
        $restarted.state.stageIndex -eq 0 -and $restarted.state.routeVersionId -eq $sequential.id -and
        $restarted.state.approverIds[0] -eq $aUser -and $restarted.history.Count -eq 4) 'Resubmission keeps old history and the started route but creates a fresh first-stage cycle'
    $wrongCycle = New-LifecycleOperation $oldRoute 'Approve' $restarted.state
    $wrongCycle.cycleId = $returned.cycleId
    Assert-LifecycleUnchanged $oldRoute $wrongCycle 'ApproverA' 'Conflict' | Out-Null
    Assert-LifecycleUnchanged $oldRoute (New-LifecycleOperation $oldRoute 'Approve' $firstState) 'ApproverA' 'Conflict' | Out-Null
    $priorApproval = Assert-LifecycleUnchanged $oldRoute $firstApproval 'ApproverA' 'Accepted'
    Assert-Probe ($priorApproval.ack.replayed -and $priorApproval.ack.result.cycleNumber -eq 1) 'Old-cycle replay recovers its result instead of counting as a new-cycle approval'
    $changedCycle = [ordered]@{}
    foreach ($key in $firstApproval.Keys) { $changedCycle[$key] = $firstApproval[$key] }
    $changedCycle.cycleId = $restarted.state.cycleId
    Assert-LifecycleUnchanged $oldRoute $changedCycle 'ApproverA' 'ContentMismatch' | Out-Null
    Run-Lifecycle (New-LifecycleOperation $oldRoute 'Approve' $restarted.state) 'ApproverA' | Out-Null
    Run-Lifecycle (New-LifecycleOperation $oldRoute 'Approve' (Read-Lifecycle $oldRoute).state) 'ApproverB' | Out-Null
    $pinnedDone = Read-Lifecycle $oldRoute
    Assert-Probe ($pinnedDone.state.status -eq 'Approved' -and $pinnedDone.state.routeVersionId -eq $sequential.id -and
        $pinnedDone.state.routeVersionNumber -eq 1) 'The old workflow completes on version1 after the binding switches to version2'

    $newRoute = New-Workflow 'NewRoute' 'sequential'
    Run-Lifecycle (New-LifecycleOperation $newRoute) | Out-Null
    $newState = (Read-Lifecycle $newRoute).state
    Assert-Probe ($newState.routeVersionId -eq $newVersion.id -and $newState.routeVersionNumber -eq 2 -and
        $newState.approverIds[0] -eq $bUser) 'A new workflow selects the newly published route version'
    Assert-LifecycleUnchanged $newRoute (New-LifecycleOperation $newRoute 'Approve' $newState) 'ApproverA' 'Forbidden' | Out-Null
    Run-Lifecycle (New-LifecycleOperation $newRoute 'Approve' $newState) 'ApproverB' | Out-Null
    Run-Lifecycle (New-LifecycleOperation $newRoute 'Approve' (Read-Lifecycle $newRoute).state) 'ApproverA' | Out-Null
    Assert-Probe ((Read-Lifecycle $newRoute).state.status -eq 'Approved') 'The new route follows its own configured order to completion'

    foreach ($actor in @('Applicant', 'ApproverA', 'ApproverB')) {
        $history = Assert-LifecycleUnchanged $oldRoute (New-LifecycleOperation $oldRoute 'GetHistory') $actor 'ReadAccepted'
        Assert-LifecycleHistory @($history.ack.result) $pinnedDone.history
    }
    Assert-LifecycleUnchanged $oldRoute (New-LifecycleOperation $oldRoute 'GetHistory') 'Unrelated' 'Forbidden' | Out-Null
    $getPrior = New-LifecycleOperation $oldRoute 'GetResult'
    $getPrior.operationId = $firstApproval.operationId
    Assert-LifecycleUnchanged $oldRoute $getPrior 'ApproverA' 'Accepted' | Out-Null
    foreach ($actor in @('Applicant', 'ApproverB', 'Unrelated')) {
        Assert-LifecycleUnchanged $oldRoute $getPrior $actor 'Forbidden' | Out-Null
    }

    $reject = New-Workflow 'Rejected'
    Run-Lifecycle (New-LifecycleOperation $reject) | Out-Null
    $rejectState = (Read-Lifecycle $reject).state
    Assert-LifecycleUnchanged $reject (New-LifecycleOperation $reject 'Reject' $rejectState) 'ApproverA' 'InvalidRequest' | Out-Null
    Run-Lifecycle (New-LifecycleOperation $reject 'Reject' $rejectState 'Synthetic rejection') 'ApproverA' | Out-Null
    $terminal = (Read-Lifecycle $reject).state
    Assert-Probe ($terminal.status -eq 'Rejected') 'Rejection is a terminal result, not a return-for-correction state'
    Assert-LifecycleUnchanged $reject (New-LifecycleOperation $reject 'Resubmit' $terminal) 'Applicant' 'Conflict' | Out-Null
    Assert-LifecycleUnchanged $reject (New-LifecycleOperation $reject 'Approve' $terminal) 'ApproverA' 'Conflict' | Out-Null
    $resubmittedAsNew = New-Workflow 'NewAfterRejection' 'single' $reject.applicationRef
    Run-Lifecycle (New-LifecycleOperation $resubmittedAsNew) | Out-Null
    Assert-Probe ($resubmittedAsNew.id -ne $reject.id -and (Read-Lifecycle $reject).state.status -eq 'Rejected') 'Re-presentation after rejection creates a different workflow'

    $fault = New-Workflow 'FaultRecovery'
    $foreignRow = @((Read-Lifecycle $one).results | Where-Object id -eq $startOne.operationId)[0].payload | ConvertFrom-Json -AsHashtable
    foreach ($decision in @('Start', 'Return', 'Resubmit')) {
        $before = Read-Lifecycle $fault
        $state = $before.state
        $actor = if ($decision -eq 'Return') { 'ApproverA' } else { 'Applicant' }
        $op = New-LifecycleOperation $fault $decision $state 'Synthetic fault recovery'
        $guard = if ($decision -eq 'Start') { $fault.id } else { $state.stageId }
        $sentinel = Add-HistoryCollision $fault $guard $foreignRow
        Run-Lifecycle $op $actor 'TechnicalError' | Out-Null
        $afterFailure = Read-Lifecycle $fault
        Assert-Probe ((Lifecycle-Fingerprint $before) -ceq (Lifecycle-Fingerprint $afterFailure)) 'A new transition failure leaves no state/history/Final partial commit'
        Remove-HistoryCollision $sentinel
        Run-Lifecycle $op $actor | Out-Null
        $repaired = Read-Lifecycle $fault
        Assert-Probe ($repaired.history.Count -eq $before.history.Count + 1 -and
            $repaired.results.Count -eq $before.results.Count + 1) 'The same ID/content succeeds exactly once after removing only the synthetic collision'
    }

    $lost = New-Workflow 'LostStartResponse'
    $lostOp = New-LifecycleOperation $lost
    $unusedResponse = Submit-Lifecycle $lostOp 'Applicant'
    $deadline = [DateTime]::UtcNow.AddMinutes(4)
    do {
        $saved = Read-Lifecycle $lost
        if (@($saved.results | Where-Object id -eq $lostOp.operationId).Count -eq 1) { break }
        Start-Sleep -Seconds 1
    } while ([DateTime]::UtcNow -lt $deadline)
    Assert-Probe (@($saved.results | Where-Object id -eq $lostOp.operationId).Count -eq 1) 'A start commits before its original response is consumed'
    $recovered = Assert-LifecycleUnchanged $lost $lostOp 'Applicant' 'Accepted'
    Assert-Probe ($recovered.ack.replayed -and -not $recovered.ack.newlyApplied) 'Unconsumed start response is recovered without another workflow'
    Wait-Lifecycle $unusedResponse | Out-Null

    foreach ($decision in @('Start', 'Return', 'Resubmit', 'Approve')) {
        foreach ($sameId in @($true, $false)) { Run-LifecycleRace $decision $sameId }
    }

    foreach ($actor in @('Applicant', 'ApproverA', 'ApproverB', 'Unrelated')) {
        foreach ($table in @('p14_instances', 'p14_histories', 'p14_operationresults', 'p14_routeversions', 'p14_routebindings')) {
            Expect-LifecycleDenied 'Ordinary users cannot directly read internal data/configuration' Get ($table + '?$top=1') $null $actor
        }
    }
    foreach ($logical in @('instance', 'history', 'operationresult', 'attemptresult', 'routeversion', 'routebinding')) {
        $metadata = $setup.entities['p14_' + $logical]
        $body = @{ p14_name = 'Denied direct creation'; p14_payload = '{}' }
        $body[$metadata.PrimaryIdAttribute] = [guid]::NewGuid().ToString()
        Expect-LifecycleDenied 'An ordinary user cannot bypass the engine with direct creation' Post $metadata.EntitySetName $body 'Unrelated'
    }
    foreach ($item in @(
        @{ Table = 'p14_instances'; Id = $one.id }, @{ Table = 'p14_histories'; Id = $one.id },
        @{ Table = 'p14_operationresults'; Id = $startOne.operationId },
        @{ Table = 'p14_requests'; Id = $oneStart.id }, @{ Table = 'p14_attemptresults'; Id = $oneStart.id }
    )) {
        Expect-LifecycleDenied 'Sender cannot rewrite protected or immutable rows' Patch ($item.Table + '(' + $item.Id + ')') @{ p14_payload = '{}' } 'Applicant'
        Expect-LifecycleDenied 'Sender cannot delete protected or immutable rows' Delete ($item.Table + '(' + $item.Id + ')') $null 'Applicant'
    }
    Expect-LifecycleDenied 'Another sender cannot read the protected start response' Get "p14_attemptresults($($oneStart.id))" $null 'Unrelated'
    $anonymous = @{
        p14_requestid = [guid]::NewGuid().ToString(); p14_name = 'Denied anonymous request'; p14_route = 'A'
        p14_payload = '{}'
    }
    Expect-LifecycleDenied 'Anonymous caller cannot submit an operation' Post 'p14_requests' $anonymous 'Anonymous' @(401)
    Expect-LifecycleDenied 'Unrelated caller cannot impersonate the applicant' Post 'p14_requests' $anonymous 'Unrelated' @(400, 403) @() @{ CallerObjectId = $setup.users.Applicant.directoryId }

    foreach ($v in $report.versions) {
        $actual = Invoke-Dv Get "p14_routeversions($($v.id))?`$select=p14_payload,p14_routekey,p14_versionnumber"
        Assert-Probe ($actual.'@odata.etag' -eq $v.originalETag) 'All registered route versions remain byte-for-byte unchanged after use and cutover'
    }
    foreach ($f in $report.fixtures) {
        $actual = Read-Lifecycle $f
        $applied = @($actual.results | Where-Object { ($_.payload | ConvertFrom-Json).result.applied })
        foreach ($row in $actual.results) {
            $p = $row.payload | ConvertFrom-Json -AsHashtable
            $matching = @($report.attempts | Where-Object {
                $canonical = Get-LifecycleCanonicalRequest $_.input $setup.users[$_.actor].userId
                Test-SameBusinessResult $canonical $p.request
            })
            Assert-Probe ($p.phase -eq 'Final' -and $row.id -eq $p.request.operationId -and
                $p.result.operationId -eq $p.request.operationId -and $p.result.instanceId -eq $p.request.instanceId -and
                $p.result.actorId -eq $p.request.actorId -and $matching.Count -gt 0) 'Every Final result matches the entire canonical request of an authenticated operation'
            $origin = @($matching | Where-Object id -eq $p.audit.attemptId)
            Assert-Probe ($origin.Count -eq 1 -and $origin[0].ack.flowId -eq $p.audit.flowId -and
                $origin[0].ack.runId -eq $p.audit.runId -and
                (Test-SameBusinessResult $origin[0].ack.result $p.result)) 'The persisted Final audit and result match their originating external response'
            if ($p.result.applied) {
                $history = @($actual.history | Where-Object id -eq $p.request.stageId)
                $event = if ($history.Count -eq 1) { $history[0].payload | ConvertFrom-Json -AsHashtable } else { $null }
                Assert-Probe ($history.Count -eq 1 -and (Test-SameBusinessResult $event.request $p.request) -and
                    (Test-SameBusinessResult $event.result $p.result) -and
                    (Test-SameBusinessResult $event.audit $p.audit)) 'Every accepted transition has exactly one history with the same request, result and audit'
            }
        }
        if ($null -ne $actual.state) {
            $versions = @($applied | ForEach-Object { ($_.payload | ConvertFrom-Json).result.routeVersionId } | Select-Object -Unique)
            Assert-Probe ($actual.state.revision -eq $actual.history.Count -and $actual.history.Count -eq $applied.Count -and
                $versions.Count -eq 1 -and $versions[0] -eq $actual.state.routeVersionId) 'All state revisions correspond to one accepted event on the original route version'
        } else {
            Assert-Probe ($actual.history.Count -eq 0 -and $applied.Count -eq 0) 'Rejected starts leave no workflow or accepted history'
        }
        $f.finalObservation = $actual
    }
    $report.status = 'Completed'
    $report.completedAt = [DateTime]::UtcNow.ToString('o')
    Write-Output "PASS: lifecycle integration completed with $($report.fixtures.Count) target workflows, $($report.attempts.Count) sends, $($report.checks.Count) checks and $($report.deniedHttp.Count) denied HTTP operations."
} catch {
    $report.failure = @{ message = $_.Exception.Message; recordedAt = [DateTime]::UtcNow.ToString('o') }
    throw
} finally {
    try {
        if ($report.configurationRoleAdded) { Set-ConfigurationAccess $false }
    } finally {
        Save-Report
        $tokens.Clear()
    }
}
