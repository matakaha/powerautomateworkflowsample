$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$solution = Join-Path $PSScriptRoot '..\..\solutions\workflow-engine'
$build = Join-Path $solution 'Build-WorkflowEngine.ps1'
$package = Join-Path $solution 'bin\ApprovalWorkflowEngine.zip'
$workflowId = 'dc1fd81f-3c1c-42d9-95d2-ce4aaf8a0057'
$workflowFile = "Workflows/ApprovalWorkflowEngine-$($workflowId.ToUpperInvariant()).json"

& $build
if (-not (Test-Path -LiteralPath $package -PathType Leaf)) {
    throw 'Build did not create the unmanaged solution package.'
}

Add-Type -AssemblyName System.IO.Compression.FileSystem
$archive = [System.IO.Compression.ZipFile]::OpenRead($package)
try {
    $solutionEntry = $archive.GetEntry('solution.xml')
    $customizationsEntry = $archive.GetEntry('customizations.xml')
    $workflowEntry = $archive.GetEntry($workflowFile)
    if ($null -eq $solutionEntry -or $null -eq $customizationsEntry -or $null -eq $workflowEntry) {
        throw 'Package must contain the solution manifest, customizations, and generated workflow.'
    }

    $solutionReader = [System.IO.StreamReader]::new($solutionEntry.Open())
    try { [xml]$manifest = $solutionReader.ReadToEnd() } finally { $solutionReader.Dispose() }
    $customizationsReader = [System.IO.StreamReader]::new($customizationsEntry.Open())
    try { [xml]$customizations = $customizationsReader.ReadToEnd() } finally { $customizationsReader.Dispose() }
    $workflowReader = [System.IO.StreamReader]::new($workflowEntry.Open())
    try { $workflow = $workflowReader.ReadToEnd() | ConvertFrom-Json -AsHashtable } finally { $workflowReader.Dispose() }

    $root = @($manifest.SelectNodes('/ImportExportXml/SolutionManifest/RootComponents/RootComponent'))
    if (@($root | Where-Object { $_.GetAttribute('type') -eq '29' -and $_.GetAttribute('id') -eq "{$workflowId}" }).Count -ne 1) {
        throw 'Packaged workflow ID must match its solution component.'
    }
    $roles = @($customizations.SelectNodes('/ImportExportXml/Roles/Role'))
    if (@($roles | Where-Object { $_.GetAttribute('name') -eq 'Approval Workflow Engine Caller' }).Count -ne 1 -or
        @($roles | Where-Object { $_.GetAttribute('name') -eq 'Approval Workflow Engine Execution' }).Count -ne 1) {
        throw 'Package must contain caller and execution roles.'
    }
    if (@($customizations.SelectNodes('/ImportExportXml/connectionreferences/connectionreference') |
        Where-Object { $_.GetAttribute('connectionreferencelogicalname') -eq 'awe_sharedcommondataserviceforapps_engine' }).Count -ne 1 -or
        $workflow.properties.connectionReferences.shared_commondataserviceforapps.connection.connectionReferenceLogicalName -ne 'awe_sharedcommondataserviceforapps_engine') {
        throw 'Packaged workflow must reference the declared Dataverse connection reference.'
    }
    if ($workflow.properties.definition.triggers.On_Request.inputs.parameters.'subscriptionRequest/entityname' -ne 'awe_request') {
        throw 'Packaged workflow must trigger on Request rows.'
    }
} finally {
    $archive.Dispose()
}

if ($null -eq (Get-Command pac -ErrorAction SilentlyContinue)) {
    throw 'Power Platform CLI is required for the solution unpack roundtrip.'
}
$unpacked = Join-Path $env:TEMP ('workflow-engine-unpack-' + [guid]::NewGuid().ToString('N'))
try {
    pac solution unpack --zipfile $package --folder $unpacked --packagetype Unmanaged
    if ($LASTEXITCODE -ne 0) { throw 'PAC failed to unpack the generated solution package.' }
    $unpackedWorkflows = @(Get-ChildItem (Join-Path $unpacked 'Workflows') -Filter '*.json' -File)
    if ($unpackedWorkflows.Count -ne 1) { throw 'Unpacked package must contain exactly one workflow.' }
    [xml]$metadata = Get-Content -LiteralPath ($unpackedWorkflows[0].FullName + '.data.xml') -Raw
    if ($metadata.Workflow.PrimaryEntity -ne 'awe_request' -or
        $metadata.Workflow.WorkflowId -ne "{$workflowId}" -or
        $metadata.Workflow.StateCode -ne '0' -or
        $metadata.Workflow.StatusCode -ne '1') {
        throw 'Unpacked workflow metadata must identify the inactive Request processor.'
    }
} finally {
    if (Test-Path -LiteralPath $unpacked) {
        Remove-Item -LiteralPath $unpacked -Recurse -Force
    }
}

Write-Host 'PASS: workflow-engine package contains its workflow, roles and matching connection reference.'
