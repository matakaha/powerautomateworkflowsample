[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [uri]$EnvironmentUrl,
    [Parameter(Mandatory)]
    [string]$OutputPath,
    [ValidateRange(1, 3)]
    [int]$Repetitions = 3
)

$ErrorActionPreference = 'Stop'
if ($EnvironmentUrl.Scheme -ne 'https') {
    throw 'The Dataverse environment must use HTTPS.'
}
$baseUrl = $EnvironmentUrl.AbsoluteUri.TrimEnd('/') + '/api/data/v9.2/'
$token = az account get-access-token --resource $EnvironmentUrl.AbsoluteUri.TrimEnd('/') --query accessToken -o tsv
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($token)) {
    throw 'Unable to obtain a Dataverse token.'
}
$headers = @{ Authorization = "Bearer $token"; Accept = 'application/json'; 'OData-Version' = '4.0'; 'OData-MaxVersion' = '4.0' }
$report = [ordered]@{
    status = 'Incomplete'
    startedAt = [DateTime]::UtcNow.ToString('o')
    cases = [System.Collections.Generic.List[object]]::new()
    staleRequests = [System.Collections.Generic.List[object]]::new()
}

function Save-Report {
    $report | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $OutputPath -Encoding utf8
}

function Invoke-Dataverse {
    param([string]$Method, [string]$Path, [object]$Body)
    $args = @{ Method = $Method; Uri = $baseUrl + $Path; Headers = $headers }
    if ($null -ne $Body) {
        $args.ContentType = 'application/json'
        $args.Body = $Body | ConvertTo-Json -Depth 50 -Compress
    }
    Invoke-RestMethod @args
}

function Submit-Request {
    param([object]$Case, [string]$Route, [string]$Decision, [string]$StageId, [int]$Revision, [string]$OperationId, [string]$PeerOperationId)
    $id = if ($OperationId) { $OperationId } else { [guid]::NewGuid().ToString() }
    $input = [ordered]@{
        operationId = $id
        accountId = $Case.accountId
        stageId = $StageId
        peerOperationId = if ($PeerOperationId) { $PeerOperationId } else { $id }
        expectedRevision = $Revision
        decision = $Decision
        code = 'Queued'
    }
    $request = [ordered]@{ id = $id; route = $Route; input = $input; enqueuedAt = [DateTime]::UtcNow.ToString('o'); result = $null }
    $Case.requests.Add($request)
    Save-Report
    Invoke-Dataverse -Method Post -Path 'contacts' -Body @{
        contactid = $id
        firstname = 'Issue9-Request-' + $Route
        lastname = 'Issue9-CSP-Request'
        description = $input | ConvertTo-Json -Compress
    } | Out-Null
    return $request
}

function Wait-Results {
    param([object[]]$Requests)
    $deadline = [DateTime]::UtcNow.AddSeconds(180)
    while ([DateTime]::UtcNow -lt $deadline) {
        foreach ($request in $Requests) {
            if ($null -eq $request.result) {
                $row = Invoke-Dataverse -Method Get -Path ("contacts($($request.id))?`$select=description")
                $result = $row.description | ConvertFrom-Json
                if ($result.code -in @('Accepted', 'Conflict', 'TechnicalError')) {
                    $request.result = $result
                    Save-Report
                } elseif ($result.code -notin @('Queued', 'Reading')) {
                    throw "Unexpected request result code: $($result.code)"
                }
            }
        }
        if (@($Requests | Where-Object { $null -eq $_.result }).Count -eq 0) {
            return
        }
        Start-Sleep -Seconds 2
    }
    throw 'Timed out awaiting flow results. The incomplete report retains all created IDs; inspect the flow run history.'
}

function Read-Case {
    param([object]$Case)
    $account = Invoke-Dataverse -Method Get -Path ("accounts($($Case.accountId))?`$select=description")
    $commits = Invoke-Dataverse -Method Get -Path (
        "contacts?`$select=contactid,description,_parentcustomerid_value&`$filter=_parentcustomerid_value eq $($Case.accountId) and lastname eq 'Issue9-Commit'"
    )
    return [pscustomobject]@{
        state = $account.description | ConvertFrom-Json
        accountETag = $account.'@odata.etag'
        commits = @($commits.value | ForEach-Object {
            [pscustomobject]@{ id = $_.contactid; parent = $_._parentcustomerid_value; etag = $_.'@odata.etag'; result = $_.description | ConvertFrom-Json }
        })
    }
}

try {
    foreach ($scenario in @('ApproveApprove', 'ApproveReject')) {
        for ($round = 1; $round -le $Repetitions; $round++) {
            $case = [ordered]@{
                scenario = $scenario
                round = $round
                accountId = [guid]::NewGuid().ToString()
                stageId = [guid]::NewGuid().ToString()
                nextStageId = [guid]::NewGuid().ToString()
                requests = [System.Collections.Generic.List[object]]::new()
                observation = $null
                passed = $false
            }
            $report.cases.Add($case)
            Save-Report
            $initial = @{ stageId = $case.stageId; nextStageId = $case.nextStageId; revision = 0; status = 'Pending' }
            Invoke-Dataverse -Method Post -Path 'accounts' -Body @{
                accountid = $case.accountId
                name = "Issue9-CSP-$scenario-$round-$($case.accountId)"
                description = $initial | ConvertTo-Json -Compress
            } | Out-Null
            $before = Read-Case $case
            if ($before.state.revision -ne 0 -or $before.commits.Count -ne 0) {
                throw 'Initial fixture does not match the expected state.'
            }
            $aId = [guid]::NewGuid().ToString()
            $bId = [guid]::NewGuid().ToString()
            $a = Submit-Request -Case $case -Route 'A' -Decision 'Approve' -StageId $case.stageId -Revision 0 -OperationId $aId -PeerOperationId $bId
            $decisionB = if ($scenario -eq 'ApproveApprove') { 'Approve' } else { 'Reject' }
            $b = Submit-Request -Case $case -Route 'B' -Decision $decisionB -StageId $case.stageId -Revision 0 -OperationId $bId -PeerOperationId $aId
            Wait-Results @($a, $b)
            $observed = Read-Case $case
            $case.observation = $observed
            Save-Report
            $accepted = @($case.requests | Where-Object { $_.result.code -eq 'Accepted' })
            $conflicts = @($case.requests | Where-Object { $_.result.code -eq 'Conflict' })
            if ($accepted.Count -ne 1 -or $conflicts.Count -ne 1 -or $observed.commits.Count -ne 1) {
                throw 'Expected one accepted request, one conflict and exactly one committed history row.'
            }
            foreach ($request in $case.requests) {
                if ($request.result.readState.revision -ne 0 -or $request.result.readState.status -ne 'Pending' -or
                    $request.result.readState.stageId -ne $case.stageId) {
                    throw 'Both flows did not read the same pre-update state; this trial is not concurrency evidence.'
                }
            }
            if ($a.result.flowId -eq $b.result.flowId) {
                throw 'Requests did not run through independent flow definitions.'
            }
            $latestRead = @($a.result.readAt, $b.result.readAt) | ForEach-Object { [DateTimeOffset]$_ } | Sort-Object | Select-Object -Last 1
            $earliestCompletion = @($a.result.completedAt, $b.result.completedAt) | ForEach-Object { [DateTimeOffset]$_ } | Sort-Object | Select-Object -First 1
            if ($latestRead -ge $earliestCompletion) {
                throw 'Flow execution intervals do not overlap.'
            }
            $winner = $accepted[0]
            $commit = $observed.commits[0]
            $expectedStatus = if ($winner.input.decision -eq 'Approve') { 'Pending' } else { 'Rejected' }
            $expectedStage = if ($winner.input.decision -eq 'Approve') { $case.nextStageId } else { $case.stageId }
            if ($observed.state.revision -ne 1 -or $observed.state.status -ne $expectedStatus -or
                $observed.state.stageId -ne $expectedStage -or $observed.state.operationId -ne $winner.id -or
                $commit.id -ne $case.stageId -or $commit.parent -ne $case.accountId -or
                $commit.result.operationId -ne $winner.id -or $commit.result.requestedStageId -ne $case.stageId -or
                $commit.result.code -ne 'Accepted' -or $commit.result.revision -ne 1 -or
                $commit.result.status -ne $expectedStatus -or $commit.result.decision -ne $winner.input.decision -or
                $conflicts[0].result.reason -ne 'DuplicateStageCommit') {
                throw 'State, stage advance, history, operation result or conflict reason does not match the single winner.'
            }
            $case.passed = $true
            Save-Report
            Write-Output "PASS: $scenario round $round; winner=$($winner.input.decision); one history; both snapshots revision 0; overlapping independent flows."
        }
    }

    $case = $report.cases[0]
    foreach ($scenario in @('StaleStage', 'StaleRevision')) {
        $before = Read-Case $case
        if ($before.state.status -ne 'Pending' -or $before.state.revision -ne 1) {
            throw 'Stale-operation fixture must still be pending on the next stage.'
        }
        $stage = if ($scenario -eq 'StaleStage') { $case.stageId } else { $case.nextStageId }
        $revision = if ($scenario -eq 'StaleStage') { 1 } else { 0 }
        $request = Submit-Request -Case $case -Route 'A' -Decision 'Approve' -StageId $stage -Revision $revision
        $stale = [ordered]@{ scenario = $scenario; requestId = $request.id; before = $before; after = $null; result = $null; passed = $false }
        $report.staleRequests.Add($stale)
        Save-Report
        Wait-Results @($request)
        $after = Read-Case $case
        $stale.after = $after
        $stale.result = $request.result
        if ($request.result.code -ne 'Conflict' -or $request.result.reason -ne 'StaleStageOrRevision' -or
            $after.accountETag -ne $before.accountETag -or $after.commits.Count -ne 1 -or
            $after.commits[0].etag -ne $before.commits[0].etag) {
            throw 'Stale operation was not rejected without changing state/history.'
        }
        $stale.passed = $true
        Save-Report
        Write-Output "PASS: $scenario; next stage remains pending; state and history ETags unchanged."
    }
    $report.status = 'Completed'
    $report.completedAt = [DateTime]::UtcNow.ToString('o')
} finally {
    Save-Report
}
