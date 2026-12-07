[CmdletBinding()]
param(
    [Parameter(Mandatory)][uri]$EnvironmentUrl,
    [Parameter(Mandatory)][string]$OutputPath
)

$ErrorActionPreference = 'Stop'
if ($EnvironmentUrl.Scheme -ne 'https') { throw 'HTTPS is required.' }
$base = $EnvironmentUrl.AbsoluteUri.TrimEnd('/') + '/api/data/v9.2/'
$token = az account get-access-token --resource $EnvironmentUrl.AbsoluteUri.TrimEnd('/') --query accessToken -o tsv
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($token)) { throw 'Dataverse token acquisition failed.' }
$headers = @{ Authorization = "Bearer $token"; Accept = 'application/json'; 'OData-Version' = '4.0'; 'OData-MaxVersion' = '4.0' }
if (Test-Path -LiteralPath $OutputPath) { throw 'Measurement report already exists; choose a new OutputPath to preserve evidence and cleanup IDs.' }
$report = [ordered]@{
    status = 'Incomplete'; startedAt = [DateTime]::UtcNow.ToString('o')
    fixtures = [System.Collections.Generic.List[object]]::new()
    operations = [System.Collections.Generic.List[object]]::new()
    attempts = [System.Collections.Generic.List[object]]::new()
    checks = [System.Collections.Generic.List[object]]::new()
}

function Save-Report {
    $report | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $OutputPath -Encoding utf8
}

function Invoke-Dv {
    param([string]$Method, [string]$Path, [object]$Body, [string]$ETag)
    $h = $headers.Clone()
    if ($ETag) { $h['If-Match'] = $ETag }
    $args = @{ Method = $Method; Uri = $base + $Path; Headers = $h }
    if ($null -ne $Body) { $args.ContentType = 'application/json'; $args.Body = $Body | ConvertTo-Json -Depth 50 -Compress }
    Invoke-RestMethod @args
}

function New-Fixture {
    param([string]$Name, [string]$HistoryParentId)
    $f = [ordered]@{ name = $Name; accountId = [guid]::NewGuid().ToString(); stageId = [guid]::NewGuid().ToString(); nextStageId = [guid]::NewGuid().ToString() }
    $report.fixtures.Add($f)
    Save-Report
    $parent = if ($HistoryParentId) { $HistoryParentId } else { $f.accountId }
    Invoke-Dv Post 'accounts' @{
        accountid = $f.accountId; name = "Issue11-CSP-$Name-$($f.accountId)"
        description = @{ stageId = $f.stageId; nextStageId = $f.nextStageId; historyParentId = $parent; revision = 0; status = 'Pending' } | ConvertTo-Json -Compress
    } | Out-Null
    return $f
}

function New-Operation {
    param([object]$Fixture, [string]$StageId, [int]$Revision = 0, [string]$Decision = 'Approve', [string]$Reason = '')
    $op = [ordered]@{
        operationId = [guid]::NewGuid().ToString(); accountId = $Fixture.accountId
        stageId = if ($StageId) { $StageId } else { $Fixture.stageId }
        expectedRevision = $Revision; decision = $Decision; reason = $Reason
    }
    $report.operations.Add($op)
    Save-Report
    return $op
}

function Submit-Attempt {
    param([object]$Operation, [string]$Route = 'A', [switch]$Synchronize, [string]$Id, [string]$PeerId)
    $idValue = if ($Id) { $Id } else { [guid]::NewGuid().ToString() }
    $inputData = [ordered]@{}
    foreach ($key in $Operation.Keys) { $inputData[$key] = $Operation[$key] }
    $inputData['attemptId'] = $idValue
    $inputData['peerAttemptId'] = if ($PeerId) { $PeerId } else { $idValue }
    $inputData['synchronize'] = [bool]$Synchronize
    $inputData['sentAt'] = [DateTime]::UtcNow.ToString('o')
    $a = [ordered]@{ id = $idValue; route = $Route; input = $inputData; ack = $null }
    $report.attempts.Add($a)
    Save-Report
    Invoke-Dv Post 'contacts' @{
        contactid = $idValue; firstname = 'Issue11-Request-' + $Route
        lastname = ([string]$Operation.operationId).ToLowerInvariant()
        description = $inputData | ConvertTo-Json -Depth 20 -Compress
    } | Out-Null
    return $a
}

function Read-Attempt {
    param([object]$Attempt)
    $row = Invoke-Dv Get ("contacts($($Attempt.id))?`$select=description")
    return ($row.description | ConvertFrom-Json)
}

function Wait-Ack {
    param([object]$Attempt)
    $deadline = [DateTime]::UtcNow.AddSeconds(180)
    while ([DateTime]::UtcNow -lt $deadline) {
        $data = Read-Attempt $Attempt
        if ($data.completedAt -and $data.code -in @('Accepted', 'Conflict', 'ContentMismatch', 'TechnicalError', 'Processing')) {
            $Attempt.ack = $data
            Save-Report
            return $data
        }
        if ($data.code -and $data.code -ne 'Reading') { throw "Unexpected in-flight code: $($data.code)" }
        Start-Sleep -Seconds 1
    }
    throw 'Flow reply timed out; the incomplete report retains all IDs.'
}

function Read-Operation {
    param([string]$Id)
    $rows = Invoke-Dv Get ("p11_operationresults?`$select=p11_operationresultid,p11_payload&`$filter=p11_operationresultid eq $($Id.ToLowerInvariant())")
    if (@($rows.value).Count -gt 1) { throw 'Operation primary key is not unique.' }
    if (@($rows.value).Count -eq 0) { return $null }
    return [pscustomobject]@{ id = $rows.value[0].p11_operationresultid; etag = $rows.value[0].'@odata.etag'; payload = $rows.value[0].p11_payload | ConvertFrom-Json }
}

function Read-Fixture {
    param([object]$Fixture)
    $row = Invoke-Dv Get ("accounts($($Fixture.accountId))?`$select=description")
    $history = Invoke-Dv Get ("contacts?`$select=contactid,description,_parentcustomerid_value&`$filter=_parentcustomerid_value eq $($Fixture.accountId) and lastname eq 'Issue11-Commit'")
    $results = Invoke-Dv Get 'p11_operationresults?$select=p11_operationresultid,p11_payload'
    $owned = @($results.value | ForEach-Object {
        $payload = $_.p11_payload | ConvertFrom-Json
        if ($payload.request.accountId -eq $Fixture.accountId) { [pscustomobject]@{ id = $_.p11_operationresultid; etag = $_.'@odata.etag'; payload = $payload } }
    })
    return [pscustomobject]@{
        state = $row.description | ConvertFrom-Json; etag = $row.'@odata.etag'
        history = @($history.value | ForEach-Object { [pscustomobject]@{ id = $_.contactid; etag = $_.'@odata.etag'; payload = $_.description | ConvertFrom-Json } })
        results = $owned
    }
}

function Assert-SameResult {
    param([object]$Expected, [object]$Actual)
    foreach ($field in @('code', 'applied', 'operationId', 'accountId', 'requestedStageId', 'stageId', 'revision', 'status', 'historyId', 'reason')) {
        if ($Expected.$field -cne $Actual.$field) { throw "Immutable result field changed: $field" }
    }
}

function Assert-NoChange {
    param([object]$Before, [object]$After)
    if ($Before.etag -ne $After.etag -or $Before.history.Count -ne $After.history.Count -or $Before.results.Count -ne $After.results.Count) { throw 'Replay/mismatch changed business state or counts.' }
    foreach ($old in @($Before.history) + @($Before.results)) {
        $current = @(@($After.history) + @($After.results) | Where-Object { $_.id -eq $old.id })
        if ($current.Count -ne 1 -or $current[0].etag -ne $old.etag) { throw 'Existing history/result changed.' }
    }
}

function Record-Check {
    param([string]$Name, [object]$Data)
    $report.checks.Add([ordered]@{ name = $Name; passed = $true; observedAt = [DateTime]::UtcNow.ToString('o'); data = $Data })
    Save-Report
    Write-Output "PASS: $Name"
}

function Assert-Applied {
    param([object]$Fixture, [object]$Operation, [object]$Ack)
    $state = Read-Fixture $Fixture
    $stored = Read-Operation $Operation.operationId
    if ($Ack.code -ne 'Accepted' -or -not $Ack.newlyApplied -or $Ack.replayed -or $state.state.operationId -ne $Operation.operationId -or
        $state.state.revision -ne ($Operation.expectedRevision + 1) -or $stored.payload.phase -ne 'Final') { throw 'Operation was not atomically applied once.' }
    Assert-SameResult $stored.payload.result $Ack.result
    return $state
}

try {
    $main = New-Fixture 'Sequential'
    $op = New-Operation $main
    $first = Submit-Attempt $op
    $firstAck = Wait-Ack $first
    $state = Assert-Applied $main $op $firstAck
    if ($state.history.Count -ne 1 -or $state.results.Count -ne 1) { throw 'Initial state/history/result counts are wrong.' }
    Record-Check 'initial atomic application' $state
    foreach ($variant in @('same content', 'reordered JSON, uppercase GUIDs, null reason')) {
        $before = Read-Fixture $main
        $request = if ($variant -eq 'same content') { $op } else {
            [ordered]@{ reason = $null; decision = $op.decision; expectedRevision = $op.expectedRevision; stageId = $op.stageId.ToUpperInvariant(); accountId = $op.accountId.ToUpperInvariant(); operationId = $op.operationId.ToUpperInvariant() }
        }
        $attempt = Submit-Attempt $request -Route 'B'
        $ack = Wait-Ack $attempt
        if ($ack.code -ne 'Accepted' -or -not $ack.replayed -or $ack.newlyApplied) { throw 'Same logical request was not replayed.' }
        Assert-SameResult $firstAck.result $ack.result
        Assert-NoChange $before (Read-Fixture $main)
        Record-Check "sequential replay: $variant" $ack
    }
    $next = New-Operation $main -StageId $main.nextStageId -Revision 1
    $nextAttempt = Submit-Attempt $next
    $nextAck = Wait-Ack $nextAttempt
    $state = Assert-Applied $main $next $nextAck
    if ($state.state.status -ne 'Approved' -or $state.history.Count -ne 2) { throw 'Subsequent legitimate stage did not complete.' }
    $before = Read-Fixture $main
    $old = Submit-Attempt $op -Route 'B'
    $ack = Wait-Ack $old
    Assert-SameResult $firstAck.result $ack.result
    if ($ack.code -ne 'Accepted' -or -not $ack.replayed -or $ack.result.revision -ne 1 -or $before.state.revision -ne 2) { throw 'Old result was replaced by latest state or a stale rejection.' }
    Assert-NoChange $before (Read-Fixture $main)
    Record-Check 'original result recovered after later stage completion' $ack
    $other = New-Fixture 'MismatchTarget'
    foreach ($kind in @('decision', 'account', 'stage', 'revision', 'reason')) {
        $changed = [ordered]@{}
        foreach ($key in $op.Keys) { $changed[$key] = $op[$key] }
        switch ($kind) {
            'decision' { $changed.decision = 'Reject'; $changed.reason = 'Synthetic changed decision' }
            'account' { $changed.accountId = $other.accountId; $changed.stageId = $other.stageId }
            'stage' { $changed.stageId = $main.nextStageId }
            'revision' { $changed.expectedRevision = 1 }
            'reason' { $changed.reason = ' ' }
        }
        $before = Read-Fixture $main; $beforeOther = Read-Fixture $other
        $attempt = Submit-Attempt $changed
        $ack = Wait-Ack $attempt
        if ($ack.code -ne 'ContentMismatch' -or $ack.newlyApplied) { throw 'Changed payload was not identified as a mismatch.' }
        Assert-NoChange $before (Read-Fixture $main)
        Assert-NoChange $beforeOther (Read-Fixture $other)
        Record-Check "payload mismatch: $kind" $ack
    }
    $rejected = New-Operation $main
    $attempt = Submit-Attempt $rejected
    $rejectedAck = Wait-Ack $attempt
    if ($rejectedAck.code -ne 'Conflict' -or $rejectedAck.newlyApplied) { throw 'Stale request was not finalized as a rejection.' }
    $before = Read-Fixture $main
    $again = Submit-Attempt $rejected -Route 'B'
    $ack = Wait-Ack $again
    Assert-SameResult $rejectedAck.result $ack.result
    if ($ack.code -ne 'Conflict' -or -not $ack.replayed) { throw 'Final rejection was not replayed.' }
    Assert-NoChange $before (Read-Fixture $main)
    Record-Check 'final rejection replay' $ack

    foreach ($mode in @('SameId', 'DifferentId')) {
        for ($round = 1; $round -le 3; $round++) {
            $f = New-Fixture "$mode-$round"
            $aOp = New-Operation $f
            $bOp = if ($mode -eq 'SameId') { $aOp } else { New-Operation $f -Decision 'Reject' -Reason 'Synthetic concurrent rejection' }
            $aId = [guid]::NewGuid().ToString(); $bId = [guid]::NewGuid().ToString()
            $a = Submit-Attempt $aOp -Route 'A' -Synchronize -Id $aId -PeerId $bId
            $deadline = [DateTime]::UtcNow.AddSeconds(120)
            do {
                $reading = Read-Attempt $a
                if ($reading.code -eq 'Reading') { break }
                if ($reading.completedAt) { throw 'First request finalized before its peer was submitted.' }
                Start-Sleep -Seconds 1
            } while ([DateTime]::UtcNow -lt $deadline)
            if ($reading.code -ne 'Reading') { throw 'First flow did not reach its controlled in-flight state.' }
            $pending = Read-Fixture $f
            if ($pending.state.revision -ne 0 -or $pending.history.Count -ne 0 -or $pending.results.Count -ne 0) { throw 'In-flight request was falsely finalized.' }
            $b = Submit-Attempt $bOp -Route 'B' -Synchronize -Id $bId -PeerId $aId
            $aAck = Wait-Ack $a; $bAck = Wait-Ack $b
            $after = Read-Fixture $f
            foreach ($reply in @($aAck, $bAck)) {
                if ($reply.readState.revision -ne 0 -or $reply.readState.status -ne 'Pending' -or $reply.readState.stageId -ne $f.stageId) { throw 'Both requests did not share the same pre-update state.' }
            }
            $latestRead = @($aAck.readAt, $bAck.readAt) | ForEach-Object { [DateTimeOffset]$_ } | Sort-Object | Select-Object -Last 1
            $firstCompletion = @($aAck.completedAt, $bAck.completedAt) | ForEach-Object { [DateTimeOffset]$_ } | Sort-Object | Select-Object -First 1
            if ($latestRead -ge $firstCompletion -or $aAck.flowId -eq $bAck.flowId -or $after.state.revision -ne 1 -or $after.history.Count -ne 1) { throw 'Concurrent execution or single state/history application was not demonstrated.' }
            if ($mode -eq 'SameId') {
                if ($aAck.code -ne 'Accepted' -or $bAck.code -ne 'Accepted' -or $after.results.Count -ne 1 -or
                    @(@($aAck, $bAck) | Where-Object { $_.newlyApplied }).Count -ne 1 -or @(@($aAck, $bAck) | Where-Object { $_.replayed }).Count -ne 1) { throw 'Same-ID requests did not converge on one final result.' }
                Assert-SameResult $aAck.result $bAck.result
                Assert-SameResult $after.results[0].payload.result $aAck.result
            } else {
                $winner = @(@($aAck, $bAck) | Where-Object { $_.code -eq 'Accepted' })
                $loser = @(@($aAck, $bAck) | Where-Object { $_.code -eq 'Conflict' })
                if ($winner.Count -ne 1 -or $loser.Count -ne 1 -or $after.results.Count -ne 2 -or $after.state.operationId -ne $winner[0].result.operationId -or
                    @($after.results | Where-Object { $_.payload.result.applied }).Count -ne 1 -or $loser[0].result.applied) { throw 'Different-ID stage conflict regression failed.' }
                Assert-SameResult $after.history[0].payload.result $winner[0].result
            }
            Record-Check "$mode concurrent round $round" @{ a = $aAck; b = $bAck; state = $after; overlapSeconds = ($firstCompletion - $latestRead).TotalSeconds; inFlight = $pending }
        }
    }

    $lost = New-Fixture 'LostResponse'
    $lostOp = New-Operation $lost
    $ignoredAttempt = Submit-Attempt $lostOp
    $deadline = [DateTime]::UtcNow.AddSeconds(180)
    do {
        $committed = Read-Operation $lostOp.operationId
        if ($committed) { break }
        Start-Sleep -Seconds 1
    } while ([DateTime]::UtcNow -lt $deadline)
    if (-not $committed -or $committed.payload.phase -ne 'Final') { throw 'Lost-response fixture did not commit.' }
    $before = Read-Fixture $lost
    $retry = Submit-Attempt $lostOp -Route 'B'
    $ack = Wait-Ack $retry
    if ($ack.code -ne 'Accepted' -or -not $ack.replayed -or $ack.newlyApplied) { throw 'Lost response led to reapplication or an incorrect rejection.' }
    Assert-SameResult $committed.payload.result $ack.result
    Assert-NoChange $before (Read-Fixture $lost)
    Record-Check 'lost response recovered without reading first attempt reply' $ack

    $missingParent = [guid]::NewGuid().ToString()
    $fault = New-Fixture 'PrecommitFailure' -HistoryParentId $missingParent
    $faultOp = New-Operation $fault
    $failed = Submit-Attempt $faultOp
    $failedAck = Wait-Ack $failed
    $uncommitted = Read-Fixture $fault
    if ($failedAck.code -ne 'TechnicalError' -or $failedAck.newlyApplied -or $uncommitted.state.revision -ne 0 -or
        $uncommitted.history.Count -ne 0 -or $uncommitted.results.Count -ne 0) { throw 'Technical failure left partial state or a poisoned logical operation record.' }
    $repaired = $uncommitted.state
    $repaired.historyParentId = $fault.accountId
    Invoke-Dv Patch ("accounts($($fault.accountId))") @{ description = $repaired | ConvertTo-Json -Compress } -ETag $uncommitted.etag | Out-Null
    $retry = Submit-Attempt $faultOp -Route 'B'
    $ack = Wait-Ack $retry
    $after = Assert-Applied $fault $faultOp $ack
    if ($after.history.Count -ne 1 -or $after.results.Count -ne 1) { throw 'Same-ID retry after repair did not finalize exactly once.' }
    Record-Check 'precommit failure and same-ID retry after fixture reference repair' @{ failed = $failedAck; beforeRepair = $uncommitted; after = $after; ack = $ack }
    $report.status = 'Completed'
    $report.completedAt = [DateTime]::UtcNow.ToString('o')
} finally {
    Save-Report
}
