[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SetupReportPath,
    [Parameter(Mandatory)][string]$AuthCacheRoot,
    [Parameter(Mandatory)][string]$OutputPath,
    [string[]]$PreviousReports = @(),
    [ValidateSet('Smoke', 'All')][string]$CaseSet = 'All',
    [Parameter(Mandatory)][switch]$ConfirmedMeasurement
)

$ErrorActionPreference = 'Stop'
if (-not $ConfirmedMeasurement) { throw 'Explicit business-measurement approval is required.' }
if (Test-Path -LiteralPath $OutputPath) { throw 'Preserve the existing measurement and choose a new OutputPath.' }
$setup = Get-Content -LiteralPath $SetupReportPath -Raw | ConvertFrom-Json -AsHashtable
if ($setup.status -ne 'Completed' -or $setup.verifiedRolePrivilegeCount -ne 7 -or
    -not $setup.platformPrivilegesAcknowledged -or $setup.users.Count -ne 4) {
    throw 'This measurement requires completed, approved four-user preparation.'
}
$base = $setup.environment + '/api/data/v9.2/'
$tokens = @{}
$previousConfig = $env:AZURE_CONFIG_DIR
$script:observerId = [guid]::Empty

function Get-ActorToken {
    param([string]$Actor)
    if ($Actor -ne 'Admin' -and -not $setup.users.Contains($Actor)) { throw 'Unknown authenticated actor alias.' }
    if (-not $tokens.Contains($Actor) -or $tokens[$Actor].expiresAt -le [DateTimeOffset]::UtcNow.AddMinutes(2)) {
        $oldConfig = $env:AZURE_CONFIG_DIR
        try {
            $env:AZURE_CONFIG_DIR = if ($Actor -eq 'Admin') { $previousConfig } else { Join-Path $AuthCacheRoot $Actor }
            $json = az account get-access-token --resource $setup.environment --output json --only-show-errors
            if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace(($json -join ''))) {
                throw "Token acquisition failed for $Actor; do not substitute another actor."
            }
            $entry = ($json -join "`n") | ConvertFrom-Json -AsHashtable
            if ([string]::IsNullOrWhiteSpace($entry.accessToken) -or -not $entry.Contains('expires_on')) {
                throw "Token or UTC expiry metadata is missing for $Actor."
            }
            $expires = [DateTimeOffset]::FromUnixTimeSeconds([long]$entry.expires_on)
            if ($expires -le [DateTimeOffset]::UtcNow.AddMinutes(2)) {
                throw "The $Actor profile needs token renewal or an interactive sign-in."
            }
            $who = Invoke-RestMethod -Uri ($base + 'WhoAmI') -Headers @{ Authorization = 'Bearer ' + $entry.accessToken; Accept = 'application/json' }
            if ($Actor -eq 'Admin') {
                if ($script:observerId -ne [guid]::Empty -and [guid]$who.UserId -ne $script:observerId) {
                    throw 'The observation account changed during measurement.'
                }
                $script:observerId = [guid]$who.UserId
            } elseif ([guid]$who.UserId -ne [guid]$setup.users[$Actor].userId) {
                throw "The refreshed $Actor identity does not match the selected account."
            }
            $tokens[$Actor] = @{ value = $entry.accessToken; expiresAt = $expires }
        } finally {
            $env:AZURE_CONFIG_DIR = $oldConfig
        }
    }
    $tokens[$Actor].value
}
Get-ActorToken 'Admin' | Out-Null
foreach ($alias in $setup.users.Keys) { Get-ActorToken $alias | Out-Null }
$adminWho = Invoke-RestMethod -Uri ($base + 'WhoAmI') -Headers @{ Authorization = 'Bearer ' + (Get-ActorToken 'Admin'); Accept = 'application/json' }
$report = [ordered]@{
    status = 'Incomplete'; caseSet = $CaseSet; environment = $setup.environment
    startedAt = [DateTime]::UtcNow.ToString('o')
    fixtures = [System.Collections.Generic.List[object]]::new()
    attempts = [System.Collections.Generic.List[object]]::new()
    deniedHttp = [System.Collections.Generic.List[object]]::new()
    directCandidates = [System.Collections.Generic.List[object]]::new()
    checks = [System.Collections.Generic.List[object]]::new()
}
$priorFixtures = 0
$priorAttempts = 0
foreach ($path in $PreviousReports) {
    $prior = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
    if ($prior.environment -ne $setup.environment) { throw 'Previous measurements target another environment.' }
    $priorFixtures += @($prior.fixtures).Count
    $priorAttempts += @($prior.attempts).Count
}

function Save-Report {
    $report | ConvertTo-Json -Depth 60 | Set-Content -LiteralPath $OutputPath -Encoding utf8
}

function Get-Headers {
    param([string]$Actor = 'Admin', [hashtable]$Extra = @{})
    $h = @{ Accept = 'application/json'; 'OData-Version' = '4.0'; 'OData-MaxVersion' = '4.0' }
    if ($Actor -ne 'Anonymous') { $h.Authorization = 'Bearer ' + (Get-ActorToken $Actor) }
    foreach ($key in $Extra.Keys) { $h[$key] = $Extra[$key] }
    $h
}

function Invoke-Dv {
    param([string]$Method, [string]$Path, [object]$Body, [string]$Actor = 'Admin', [hashtable]$Extra = @{})
    $args = @{ Method = $Method; Uri = $base + $Path; Headers = Get-Headers $Actor $Extra }
    if ($null -ne $Body) { $args.ContentType = 'application/json'; $args.Body = $Body | ConvertTo-Json -Depth 40 -Compress }
    Invoke-RestMethod @args
}

function Assert-Probe {
    param([bool]$Condition, [string]$Name)
    if (-not $Condition) { throw "FAILED: $Name" }
    $report.checks.Add(@{ name = $Name; passed = $true })
    Save-Report
}

function Expect-Denied {
    param([string]$Name, [string]$Method, [string]$Path, [object]$Body, [string]$Actor, [hashtable]$Extra = @{}, [int[]]$Statuses = @(403, 404))
    if ($Method -eq 'Post' -and $Path -match '^p13_[a-z]+$') {
        foreach ($key in $Body.Keys) {
            if ($key -match '^p13_[a-z]+id$') {
                $report.directCandidates.Add(@{ table = $Path; id = ([guid]$Body[$key]).ToString(); name = $Body.p13_name; actor = $Actor })
            }
        }
        Save-Report
    }
    try {
        Invoke-Dv $Method $Path $Body $Actor $Extra | Out-Null
    } catch [Microsoft.PowerShell.Commands.HttpResponseException] {
        $status = [int]$_.Exception.Response.StatusCode
        if ($status -notin $Statuses) { throw }
        $code = $null
        $detail = $_.ErrorDetails.Message
        if (-not [string]::IsNullOrWhiteSpace($detail) -and $detail.TrimStart().StartsWith('{')) {
            $errorBody = $detail | ConvertFrom-Json
            $code = $errorBody.error.code
        }
        $report.deniedHttp.Add(@{ name = $Name; actor = $Actor; status = $status; code = $code })
        Save-Report
        return
    }
    throw "Unexpected access permitted: $Name"
}

function New-Fixture {
    param([string]$Name, [switch]$TwoStages, [switch]$FailHistory)
    if ($priorFixtures + $report.fixtures.Count -ge 20) { throw 'Approved cumulative fixture ceiling exceeded.' }
    $f = [ordered]@{ name = $Name; id = [guid]::NewGuid().ToString(); initialStageId = [guid]::NewGuid().ToString() }
    $f.initial = [ordered]@{
        instanceId = $f.id; applicantId = $setup.users.Applicant.userId
        approverIds = @(if ($TwoStages) { $setup.users.ApproverA.userId; $setup.users.ApproverB.userId } else { $setup.users.ApproverA.userId })
        revision = 0; status = 'Pending'; stageId = $f.initialStageId; stageIndex = 0
        cycleId = [guid]::NewGuid().ToString(); cycleNumber = 1
        historyOwnerId = if ($FailHistory) { [guid]::NewGuid().ToString() } else { $adminWho.UserId }
    }
    $report.fixtures.Add($f)
    Save-Report
    Invoke-Dv Post 'p13_instances' @{
        p13_instanceid = $f.id; p13_name = 'Issue13-' + $Name
        p13_payload = $f.initial | ConvertTo-Json -Depth 10 -Compress
    } | Out-Null
    $f
}

function Read-Engine {
    param([object]$Fixture)
    $state = Invoke-Dv Get ("p13_instances($($Fixture.id))?`$select=p13_payload")
    $history = Invoke-Dv Get ("p13_histories?`$select=p13_historyid,p13_payload&`$filter=p13_instancekey eq '$($Fixture.id)'")
    $allResults = Invoke-Dv Get 'p13_operationresults?$select=p13_operationresultid,p13_payload'
    if ($history.'@odata.nextLink' -or $allResults.'@odata.nextLink') { throw 'Observation pagination is required; do not report partial counts.' }
    $results = @($allResults.value | Where-Object { ($_.p13_payload | ConvertFrom-Json).request.instanceId -eq $Fixture.id })
    [ordered]@{
        state = $state.p13_payload | ConvertFrom-Json -AsHashtable
        stateETag = $state.'@odata.etag'
        history = @($history.value | Sort-Object p13_historyid | ForEach-Object {
            @{ id = $_.p13_historyid; etag = $_.'@odata.etag'; payload = $_.p13_payload }
        })
        results = @($results | Sort-Object p13_operationresultid | ForEach-Object {
            @{ id = $_.p13_operationresultid; etag = $_.'@odata.etag'; payload = $_.p13_payload }
        })
    }
}

function Engine-Fingerprint {
    param([object]$Snapshot)
    @(
        $Snapshot.stateETag
        @($Snapshot.history | ForEach-Object { $_.id + ':' + $_.etag + ':' + $_.payload }) -join '|'
        @($Snapshot.results | ForEach-Object { $_.id + ':' + $_.etag + ':' + $_.payload }) -join '|'
    ) -join "`n"
}

function Test-SameBusinessResult {
    param([System.Collections.IDictionary]$Left, [System.Collections.IDictionary]$Right)
    if ($null -eq $Left -or $null -eq $Right) { return $null -eq $Left -and $null -eq $Right }
    if ($Left.Count -ne $Right.Count) { return $false }
    foreach ($key in $Left.Keys) {
        if (-not $Right.Contains($key) -or -not [object]::Equals($Left[$key], $Right[$key])) { return $false }
    }
    return $true
}

function Assert-PublicHistory {
    param([object[]]$Entries, [object[]]$StoredHistory)
    Assert-Probe ($Entries.Count -eq $StoredHistory.Count) 'Public history contains every recorded decision exactly once'
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $Entries) {
        Assert-Probe ($entry -is [System.Collections.IDictionary]) 'Public history entries are projected business records'
        $matched = @($StoredHistory | Where-Object id -eq $entry.stageId)
        Assert-Probe ($matched.Count -eq 1 -and $seen.Add([string]$entry.stageId)) 'Public history identifies one distinct recorded stage'
        $stored = $matched[0].payload | ConvertFrom-Json -AsHashtable
        $expected = @{
            stageId = $stored.request.stageId
            actorId = $stored.request.actorId
            decision = $stored.request.decision
            reason = $stored.request.reason
            receivedAt = $stored.audit.receivedAt
        }
        Assert-Probe (Test-SameBusinessResult $entry $expected) 'History exposes only the approved business fields, never Final request/result/audit or operation IDs'
    }
}

function New-Operation {
    param([object]$Fixture, [object]$State = $Fixture.initial, [string]$Decision = 'Approve', [string]$Reason = '')
    [ordered]@{
        operationId = [guid]::NewGuid().ToString(); instanceId = $Fixture.id
        stageId = $State.stageId; expectedRevision = $State.revision
        decision = $Decision; reason = $Reason
    }
}

function Submit-Attempt {
    param([object]$Operation, [string]$Actor = 'ApproverA', [string]$Route = 'A',
        [string]$Id, [string]$PeerId, [switch]$Synchronize, [hashtable]$ExtraPayload = @{},
        [hashtable]$ExtraRecord = @{}, [int[]]$ExpectedPostRejections = @())
    if ($priorAttempts + $report.attempts.Count -ge 100) { throw 'Approved cumulative request ceiling exceeded.' }
    $attemptId = if ($Id) { $Id } else { [guid]::NewGuid().ToString() }
    $payload = [ordered]@{}
    foreach ($key in $Operation.Keys) { $payload[$key] = $Operation[$key] }
    $payload.attemptId = $attemptId; $payload.peerAttemptId = if ($PeerId) { $PeerId } else { $attemptId }
    $payload.synchronize = [bool]$Synchronize
    foreach ($key in $ExtraPayload.Keys) { $payload[$key] = $ExtraPayload[$key] }
    $a = [ordered]@{ id = $attemptId; actor = $Actor; route = $Route; input = $payload; ack = $null; transportDenied = $false }
    $report.attempts.Add($a)
    Save-Report
    $record = @{
        p13_requestid = $attemptId; p13_name = 'Issue13 request'; p13_route = $Route
        p13_payload = $payload | ConvertTo-Json -Depth 15 -Compress
    }
    foreach ($key in $ExtraRecord.Keys) { $record[$key] = $ExtraRecord[$key] }
    try {
        Invoke-Dv Post 'p13_requests' $record $Actor | Out-Null
    } catch [Microsoft.PowerShell.Commands.HttpResponseException] {
        $status = [int]$_.Exception.Response.StatusCode
        if ($status -notin $ExpectedPostRejections) { throw }
        $a.transportDenied = $true
        $a.transportStatus = $status
        Save-Report
        return $a
    }
    $stored = Invoke-Dv Get ("p13_requests($attemptId)?`$select=_createdby_value,_createdonbehalfby_value") $null 'Admin'
    Assert-Probe ($stored._createdby_value -eq $setup.users[$Actor].userId -and $null -eq $stored._createdonbehalfby_value) "Platform creator matches real $Actor token"
    $a
}

function Read-Ack {
    param([object]$Attempt)
    $rows = Invoke-Dv Get ("p13_attemptresults?`$select=p13_payload,_ownerid_value,_createdby_value&`$filter=p13_attemptresultid eq $($Attempt.id)") $null $Attempt.actor
    if (@($rows.value).Count -gt 1) { throw 'Duplicate protected transport response.' }
    if (@($rows.value).Count -eq 1) {
        if ($rows.value[0]._ownerid_value -ne $setup.users[$Attempt.actor].userId) { throw 'Protected response owner differs from sender.' }
        if ($rows.value[0]._createdby_value -eq $setup.users[$Attempt.actor].userId) { throw 'The response must be created by the protected engine principal, not the requester.' }
        return ($rows.value[0].p13_payload | ConvertFrom-Json -AsHashtable)
    }
}

function Wait-Ack {
    param([object]$Attempt, [string]$Phase = 'Completed')
    $deadline = [DateTime]::UtcNow.AddSeconds(240)
    do {
        $ack = Read-Ack $Attempt
        if ($null -ne $ack -and $ack.phase -eq $Phase) {
            if ($Phase -eq 'Completed') { $Attempt.ack = $ack }
            Save-Report
            return $ack
        }
        if ($null -ne $ack -and $ack.phase -eq 'Completed' -and $Phase -eq 'Reading') { throw 'The request completed before the required race barrier.' }
        Start-Sleep -Seconds 1
    } while ([DateTime]::UtcNow -lt $deadline)
    throw 'Protected response timeout; preserve the incomplete report and all created IDs.'
}

function Run-Request {
    param([object]$Operation, [string]$Actor = 'ApproverA', [string]$Expected = 'Accepted', [hashtable]$ExtraPayload = @{})
    $a = Submit-Attempt $Operation $Actor -ExtraPayload $ExtraPayload
    $ack = Wait-Ack $a
    Assert-Probe ($ack.code -eq $Expected) "$Actor receives $Expected for $($Operation.decision)"
    if ($Expected -in @('Forbidden', 'InvalidRequest', 'ContentMismatch')) {
        Assert-Probe ($null -eq $ack.result) 'Rejected request does not expose a stored business result'
    }
    $a
}

function Assert-UnchangedRequest {
    param([object]$Fixture, [object]$Operation, [string]$Actor, [string]$Expected, [hashtable]$ExtraPayload = @{})
    $before = Read-Engine $Fixture
    $a = Run-Request $Operation $Actor $Expected $ExtraPayload
    $after = Read-Engine $Fixture
    $newConflict = $Expected -eq 'Conflict' -and $Operation.operationId -notin @($before.results.id)
    if ($newConflict) {
        $originalRows = @($after.results | Where-Object id -ne $Operation.operationId)
        $newRows = @($after.results | Where-Object id -eq $Operation.operationId)
        $withoutNewResult = @{ stateETag = $after.stateETag; history = $after.history; results = $originalRows }
        Assert-Probe ((Engine-Fingerprint $before) -ceq (Engine-Fingerprint $withoutNewResult) -and
            $newRows.Count -eq 1 -and $a.ack.result.applied -eq $false) 'Business conflict preserves state and history and stores only its new fixed rejection'
    } else {
        Assert-Probe ((Engine-Fingerprint $before) -ceq (Engine-Fingerprint $after)) 'Read/rejection/replay leaves state, history and final results unchanged'
    }
    $a
}

try {
    Save-Report
    $main = New-Fixture 'IdentityAndReplay' -TwoStages
    $stateQuery = New-Operation $main -Decision 'GetState'
    $query = Assert-UnchangedRequest $main $stateQuery 'Applicant' 'ReadAccepted'
    Assert-Probe ($query.ack.result.revision -eq 0 -and $query.ack.result.status -eq 'Pending') 'Applicant can read the initial state through the engine'
    Assert-UnchangedRequest $main $stateQuery 'Unrelated' 'Forbidden' | Out-Null
    $original = New-Operation $main
    Assert-UnchangedRequest $main $original 'Applicant' 'Forbidden' | Out-Null
    Assert-UnchangedRequest $main $original 'ApproverB' 'Forbidden' | Out-Null
    Assert-UnchangedRequest $main $original 'Unrelated' 'Forbidden' @{ actorId = $setup.users.ApproverA.userId } | Out-Null
    $accepted = Run-Request $original
    Assert-Probe ($accepted.ack.result.actorId -eq $setup.users.ApproverA.userId) 'Accepted business result binds the real approver rather than the connection owner'
    $afterFirst = Read-Engine $main
    Assert-Probe ($afterFirst.state.revision -eq 1 -and $afterFirst.history.Count -eq 1 -and $afterFirst.results.Count -eq 1) 'Three protected writes committed exactly once'
    if ($CaseSet -eq 'All') {
        $historyQuery = New-Operation $main -Decision 'GetHistory'
        foreach ($actor in @('Applicant', 'ApproverA', 'ApproverB')) {
            $h = Assert-UnchangedRequest $main $historyQuery $actor 'ReadAccepted'
            Assert-PublicHistory @($h.ack.result) $afterFirst.history
        }
        Assert-UnchangedRequest $main $historyQuery 'Unrelated' 'Forbidden' | Out-Null
        Run-Request (New-Operation $main $afterFirst.state) 'ApproverB' | Out-Null
        $beforeReplay = Read-Engine $main
        foreach ($actor in @('Applicant', 'ApproverA', 'ApproverB')) {
            $h = Assert-UnchangedRequest $main $historyQuery $actor 'ReadAccepted'
            Assert-PublicHistory @($h.ack.result) $beforeReplay.history
        }
        Assert-UnchangedRequest $main $historyQuery 'Unrelated' 'Forbidden' | Out-Null
        $replay = Assert-UnchangedRequest $main $original 'ApproverA' 'Accepted'
        Assert-Probe ($replay.ack.replayed -and -not $replay.ack.newlyApplied -and
            (Test-SameBusinessResult $replay.ack.result $accepted.ack.result)) 'Former approver receives the original result after the next stage completes'
        $getResult = New-Operation $main -Decision 'GetResult'
        $getResult.operationId = $original.operationId
        Assert-UnchangedRequest $main $getResult 'ApproverA' 'Accepted' | Out-Null
        Assert-UnchangedRequest $main $getResult 'Applicant' 'Forbidden' | Out-Null
        Assert-UnchangedRequest $main $getResult 'ApproverB' 'Forbidden' | Out-Null
        Assert-UnchangedRequest $main $getResult 'Unrelated' 'Forbidden' | Out-Null
        Assert-UnchangedRequest $main $original 'Applicant' 'Forbidden' | Out-Null
        Assert-UnchangedRequest $main $original 'ApproverB' 'Forbidden' | Out-Null
        $changed = [ordered]@{}; foreach ($key in $original.Keys) { $changed[$key] = $original[$key] }; $changed.reason = 'Different reason'
        Assert-UnchangedRequest $main $changed 'ApproverA' 'ContentMismatch' | Out-Null
        $other = New-Fixture 'OtherTarget'
        $changed.instanceId = $other.id; $changed.stageId = $other.initialStageId; $changed.reason = ''
        Assert-UnchangedRequest $other $changed 'ApproverA' 'ContentMismatch' | Out-Null
        Assert-Probe ((Engine-Fingerprint $beforeReplay) -ceq (Engine-Fingerprint (Read-Engine $main))) 'Changing the target cannot alter the original workflow or final result'

        $returned = New-Fixture 'ReturnAndResubmit'
        Assert-UnchangedRequest $returned (New-Operation $returned -Decision 'Return') 'ApproverA' 'InvalidRequest' | Out-Null
        Run-Request (New-Operation $returned -Decision 'Return' -Reason 'Please correct the synthetic request') | Out-Null
        $waiting = Read-Engine $returned
        Assert-Probe ($waiting.state.status -eq 'Returned') 'Current approver can return the workflow to its applicant'
        $resubmit = New-Operation $returned $waiting.state -Decision 'Resubmit'
        Assert-UnchangedRequest $returned $resubmit 'ApproverA' 'Forbidden' | Out-Null
        Assert-UnchangedRequest $returned $resubmit 'Unrelated' 'Forbidden' | Out-Null
        Run-Request $resubmit 'Applicant' | Out-Null
        $newCycle = Read-Engine $returned
        Assert-Probe ($newCycle.state.status -eq 'Pending' -and $newCycle.state.stageIndex -eq 0 -and $newCycle.state.cycleNumber -eq 2) 'Only the applicant starts a new first-stage cycle'
        Assert-UnchangedRequest $returned (New-Operation $returned) 'ApproverA' 'Conflict' | Out-Null
        Run-Request (New-Operation $returned $newCycle.state) | Out-Null

        $rejected = New-Fixture 'Reject'
        Assert-UnchangedRequest $rejected (New-Operation $rejected -Decision 'Reject') 'ApproverA' 'InvalidRequest' | Out-Null
        Run-Request (New-Operation $rejected -Decision 'Reject' -Reason 'Synthetic rejection') | Out-Null
        Assert-Probe ((Read-Engine $rejected).state.status -eq 'Rejected') 'Assigned approver can reject with a reason'

        $poison = New-Fixture 'UnauthorizedIdReuse'
        $sharedId = New-Operation $poison
        Assert-UnchangedRequest $poison $sharedId 'Unrelated' 'Forbidden' | Out-Null
        Run-Request $sharedId | Out-Null
        Assert-Probe ((Read-Engine $poison).results.Count -eq 1) 'Unauthorized attempt did not reserve the legitimate operation ID'

        $fault = New-Fixture 'PrecommitFailure' -FailHistory
        $faultOp = New-Operation $fault
        Run-Request $faultOp 'ApproverA' 'TechnicalError' | Out-Null
        $failed = Read-Engine $fault
        Assert-Probe ($failed.state.revision -eq 0 -and $failed.history.Count -eq 0 -and $failed.results.Count -eq 0) 'Authenticated technical failure left no partial business writes'
        $failed.state.historyOwnerId = $adminWho.UserId
        Invoke-Dv Patch ("p13_instances($($fault.id))") @{ p13_payload = $failed.state | ConvertTo-Json -Depth 15 -Compress } 'Admin' @{ 'If-Match' = $failed.stateETag } | Out-Null
        Run-Request $faultOp | Out-Null
        Assert-Probe ((Read-Engine $fault).results.Count -eq 1) 'Same authenticated operation ID succeeds after fault repair'

        foreach ($sameId in @($true, $false)) {
            foreach ($round in 1..3) {
                $f = New-Fixture ("Race-$sameId-$round")
                $opA = New-Operation $f
                $opB = if ($sameId) { $opA } else { New-Operation $f -Decision 'Reject' -Reason 'Concurrent synthetic rejection' }
                $aId = [guid]::NewGuid().ToString(); $bId = [guid]::NewGuid().ToString()
                $a = Submit-Attempt $opA 'ApproverA' 'A' -Id $aId -PeerId $bId -Synchronize
                Wait-Ack $a 'Reading' | Out-Null
                $uncommitted = Read-Engine $f
                Assert-Probe ($uncommitted.state.revision -eq 0 -and $uncommitted.history.Count -eq 0 -and $uncommitted.results.Count -eq 0) 'First authenticated race request reached the read barrier before any commit'
                $b = Submit-Attempt $opB 'ApproverA' 'B' -Id $bId -PeerId $aId -Synchronize
                $aa = Wait-Ack $a; $bb = Wait-Ack $b
                $final = Read-Engine $f
                Assert-Probe ($aa.flowId -ne $bb.flowId -and $aa.readState.revision -eq 0 -and $bb.readState.revision -eq 0 -and
                    $aa.readState.stageId -eq $bb.readState.stageId) 'Independent flows read the same authenticated stage and revision'
                Assert-Probe (-not [string]::IsNullOrWhiteSpace($aa.readAt) -and -not [string]::IsNullOrWhiteSpace($bb.readAt) -and
                    -not [string]::IsNullOrWhiteSpace($aa.completedAt) -and -not [string]::IsNullOrWhiteSpace($bb.completedAt)) 'Race timing uses recorded server timestamps'
                $end = @([datetime]$aa.completedAt, [datetime]$bb.completedAt) | Sort-Object | Select-Object -First 1
                $start = @([datetime]$aa.readAt, [datetime]$bb.readAt) | Sort-Object | Select-Object -Last 1
                Assert-Probe (($end - $start).TotalSeconds -gt 0) 'Authenticated flow execution intervals overlap'
                Assert-Probe ($final.state.revision -eq 1 -and $final.history.Count -eq 1) 'Authenticated race advances the state only once'
                if ($sameId) {
                    Assert-Probe ($aa.code -eq 'Accepted' -and $bb.code -eq 'Accepted' -and $final.results.Count -eq 1 -and
                        @(@($aa, $bb) | Where-Object newlyApplied).Count -eq 1 -and
                        (Test-SameBusinessResult $aa.result $bb.result)) 'Same-ID race returns one immutable result to both transports'
                } else {
                    Assert-Probe (@(@($aa, $bb) | Where-Object code -eq 'Accepted').Count -eq 1 -and
                        @(@($aa, $bb) | Where-Object code -eq 'Conflict').Count -eq 1 -and $final.results.Count -eq 2) 'Different-ID race stores exactly one success and one immutable conflict'
                    $loser = if ($aa.code -eq 'Conflict') { $opA } else { $opB }
                    Assert-UnchangedRequest $f $loser 'ApproverA' 'Conflict' | Out-Null
                }
            }
        }

        $directBefore = Read-Engine $main
        foreach ($actor in @('Applicant', 'ApproverA', 'ApproverB', 'Unrelated')) {
            foreach ($table in @('p13_instances', 'p13_histories', 'p13_operationresults')) {
                Expect-Denied "$actor cannot directly read $table" Get ($table + '?$top=1') $null $actor
                $idColumn = switch ($table) { 'p13_instances' { 'p13_instanceid' }; 'p13_histories' { 'p13_historyid' }; 'p13_operationresults' { 'p13_operationresultid' } }
                $body = @{ p13_name = 'Unauthorized direct creation'; p13_payload = '{}' }; $body[$idColumn] = [guid]::NewGuid().ToString()
                Expect-Denied "$actor cannot directly create $table" Post $table $body $actor
            }
        }
        foreach ($tableAndId in @(
            @{ Table = 'p13_instances'; Id = $main.id },
            @{ Table = 'p13_histories'; Id = $original.stageId },
            @{ Table = 'p13_operationresults'; Id = $original.operationId },
            @{ Table = 'p13_requests'; Id = $accepted.id },
            @{ Table = 'p13_attemptresults'; Id = $accepted.id }
        )) {
            Expect-Denied 'Sender cannot modify protected or immutable records' Patch ($tableAndId.Table + '(' + $tableAndId.Id + ')') @{ p13_payload = '{}' } 'ApproverA'
            Expect-Denied 'Sender cannot delete protected or immutable records' Delete ($tableAndId.Table + '(' + $tableAndId.Id + ')') $null 'ApproverA'
        }
        Expect-Denied 'Other user cannot read the original protected response' Get ("p13_attemptresults($($accepted.id))") $null 'Unrelated'
        Expect-Denied 'Client cannot forge a protected response' Post 'p13_attemptresults' @{
            p13_attemptresultid = [guid]::NewGuid().ToString(); p13_name = 'Forged'; p13_payload = '{"phase":"Completed","code":"Accepted"}'
        } 'Unrelated'
        foreach ($field in @('createdby@odata.bind', 'createdonbehalfby@odata.bind', 'ownerid@odata.bind')) {
            $extra = @{ $field = '/systemusers(' + $setup.users.ApproverA.userId + ')' }
            $forged = Submit-Attempt $original 'Unrelated' -ExtraRecord $extra -ExpectedPostRejections @(400, 403)
            if (-not $forged.transportDenied) {
                $forgedAck = Wait-Ack $forged
                Assert-Probe ($forgedAck.code -eq 'Forbidden' -and $null -eq $forgedAck.result) 'Supplying a platform identity or owner cannot acquire another caller authority'
            } else {
                Assert-Probe ($forged.transportStatus -in @(400, 403)) 'Platform rejects a supplied identity or owner before request admission'
            }
        }
        $badRequest = @{
            p13_requestid = [guid]::NewGuid().ToString(); p13_name = 'Denied transport'; p13_route = 'A'
            p13_payload = $accepted.input | ConvertTo-Json -Depth 15 -Compress
        }
        Expect-Denied 'Unauthenticated transport is rejected before request creation' Post 'p13_requests' $badRequest 'Anonymous' @{} @(401)
        Expect-Denied 'Nonadministrator cannot impersonate the approver' Post 'p13_requests' $badRequest 'Unrelated' @{ CallerObjectId = $setup.users.ApproverA.directoryId } @(400, 403)
        Assert-Probe ((Engine-Fingerprint $directBefore) -ceq (Engine-Fingerprint (Read-Engine $main))) 'All direct-access and forgery tests left business data unchanged'
    }
    foreach ($fixture in $report.fixtures) {
        $observed = Read-Engine $fixture
        foreach ($row in $observed.results) {
            $payload = $row.payload | ConvertFrom-Json -AsHashtable
            $matching = @($report.attempts | Where-Object {
                $setup.users[$_.actor].userId -eq $payload.request.actorId -and
                $_.input.operationId -eq $payload.request.operationId -and
                $_.input.instanceId -eq $payload.request.instanceId -and
                $_.input.stageId -eq $payload.request.stageId -and
                $_.input.expectedRevision -eq $payload.request.expectedRevision -and
                $_.input.decision -eq $payload.request.decision -and
                ($_.input.reason ?? '') -ceq $payload.request.reason
            })
            Assert-Probe ($payload.phase -eq 'Final' -and $row.id -eq $payload.request.operationId -and
                $payload.result.actorId -eq $payload.request.actorId -and $matching.Count -gt 0) 'Final payload matches a real authenticated submitted request'
            if ($payload.result.applied) {
                $history = @($observed.history | Where-Object id -eq $payload.request.stageId)
                Assert-Probe ($history.Count -eq 1 -and
                    (Test-SameBusinessResult (($history[0].payload | ConvertFrom-Json -AsHashtable).result) $payload.result)) 'Accepted final result has exactly one matching immutable history'
            }
        }
        $fixture.finalObservation = $observed
    }
    $report.status = 'Completed'
    $report.completedAt = [DateTime]::UtcNow.ToString('o')
    Write-Output "PASS: $CaseSet completed with $($report.attempts.Count) real-user requests, $($report.checks.Count) checks and $($report.deniedHttp.Count) denied direct HTTP operations."
} finally {
    Save-Report
    $tokens.Clear()
}
