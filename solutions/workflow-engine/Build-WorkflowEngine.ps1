[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$source = Join-Path $PSScriptRoot 'src'
$manifestPath = Join-Path $source 'Other\Solution.xml'
$customizationsPath = Join-Path $source 'Other\Customizations.xml'
$workflowId = 'dc1fd81f-3c1c-42d9-95d2-ce4aaf8a0057'
$workflowDirectory = Join-Path $source 'Workflows'
$workflowFileName = "ApprovalWorkflowEngine-$($workflowId.ToUpperInvariant()).json"
$workflowPath = Join-Path $workflowDirectory $workflowFileName
$workflowMetadataPath = "$workflowPath.data.xml"
foreach ($path in @($manifestPath, $customizationsPath)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Cannot pack the engine: missing solution source $path."
    }
}

[xml]$manifest = Get-Content -LiteralPath $manifestPath -Raw
[xml]$customizations = Get-Content -LiteralPath $customizationsPath -Raw
$solution = $manifest.ImportExportXml.SolutionManifest
if ($solution.UniqueName -ne 'ApprovalWorkflowEngine' -or
    $solution.Publisher.UniqueName -ne 'ApprovalWorkflowEnginePublisher' -or
    $solution.Publisher.CustomizationPrefix -ne 'awe') {
    throw 'Cannot pack the engine: unexpected solution identity or publisher.'
}

. (Join-Path $PSScriptRoot 'FlowDefinition.ps1')
$flow = New-EngineFlowDraft
New-Item -ItemType Directory -Force -Path $workflowDirectory | Out-Null
[System.IO.File]::WriteAllText(
    $workflowPath,
    ($flow | ConvertTo-Json -Depth 100),
    [System.Text.UTF8Encoding]::new($false)
)

$components = @($manifest.SelectNodes('/ImportExportXml/SolutionManifest/RootComponents/RootComponent'))
$entityRoot = Join-Path $source 'Entities'
$entityDirectories = @(Get-ChildItem -LiteralPath $entityRoot -Directory)
foreach ($entityDirectoryName in @('awe_Request', 'awe_AttemptResult', 'awe_Instance', 'awe_History', 'awe_OperationResult', 'awe_RouteBinding', 'awe_RouteVersion')) {
    $logicalName = $entityDirectoryName.ToLowerInvariant()
    $component = @($components | Where-Object {
        $_.GetAttribute('type') -eq '1' -and $_.GetAttribute('schemaName') -ceq $logicalName
    })
    $entityDirectory = @($entityDirectories | Where-Object { $_.Name -ceq $entityDirectoryName })
    $entityPath = if ($entityDirectory.Count -eq 1) { Join-Path $entityDirectory[0].FullName 'Entity.xml' } else { $null }
    if ($component.Count -ne 1 -or $entityDirectory.Count -ne 1 -or
        -not (Test-Path -LiteralPath $entityPath -PathType Leaf)) {
        throw "Cannot pack the engine: missing table component or source for $logicalName."
    }
}

$workflows = @($components | Where-Object { $_.GetAttribute('type') -eq '29' })
$workflowComponent = @($workflows | Where-Object { $_.GetAttribute('id') -eq "{$workflowId}" })
if ($workflows.Count -ne 1 -or $workflowComponent.Count -ne 1 -or
    -not (Test-Path -LiteralPath $workflowMetadataPath -PathType Leaf)) {
    throw 'Cannot pack the engine: expected workflow component or metadata is missing.'
}
[xml]$workflowMetadata = Get-Content -LiteralPath $workflowMetadataPath -Raw
if ($workflowMetadata.Workflow.WorkflowId -ne "{$workflowId}" -or
    $workflowMetadata.Workflow.PrimaryEntity -ne 'awe_request' -or
    $workflowMetadata.Workflow.StateCode -ne '0' -or
    $workflowMetadata.Workflow.StatusCode -ne '1') {
    throw 'Cannot pack the engine: workflow metadata identity, trigger table, or inactive state is invalid.'
}

$roleDirectory = Join-Path $source 'Roles'
if (-not (Test-Path -LiteralPath $roleDirectory -PathType Container)) {
    throw 'Cannot pack the engine: no security role source directory.'
}
$roleComponents = @($components | Where-Object { $_.GetAttribute('type') -eq '20' })
$roleFiles = @(Get-ChildItem -LiteralPath $roleDirectory -File -Filter '*.xml')
if ($roleComponents.Count -ne 2 -or $roleFiles.Count -ne 2) {
    throw 'Cannot pack the engine: caller and execution roles must both be present.'
}
foreach ($roleFile in $roleFiles) {
    [xml]$role = Get-Content -LiteralPath $roleFile.FullName -Raw
    $roleId = $role.DocumentElement.GetAttribute('id')
    if (@($roleComponents | Where-Object { $_.GetAttribute('id') -eq $roleId }).Count -ne 1) {
        throw "Cannot pack the engine: role component does not match $($roleFile.Name)."
    }
}
$connectionReferenceLogicalName = 'awe_sharedcommondataserviceforapps_engine'
$connectionReferences = @($customizations.SelectNodes('/ImportExportXml/connectionreferences/connectionreference'))
if (@($connectionReferences | Where-Object {
        $_.GetAttribute('connectionreferencelogicalname') -eq $connectionReferenceLogicalName
    }).Count -ne 1 -or
    $flow.properties.connectionReferences.shared_commondataserviceforapps.connection.connectionReferenceLogicalName -ne $connectionReferenceLogicalName) {
    throw 'Cannot pack the engine: workflow and solution connection references do not match.'
}

& (Join-Path $PSScriptRoot '..\..\tests\unit\Test-WorkflowEngineSchema.ps1')
if (-not $?) { throw 'Cannot pack the engine: schema validation failed.' }
& (Join-Path $PSScriptRoot '..\..\tests\unit\Test-WorkflowEngineActionGraphs.ps1')
if (-not $?) { throw 'Cannot pack the engine: generated workflow graph validation failed.' }

$output = Join-Path $PSScriptRoot 'bin'
New-Item -ItemType Directory -Force -Path $output | Out-Null
pac solution pack --folder $source --zipfile (Join-Path $output 'ApprovalWorkflowEngine.zip') --packagetype Unmanaged
if ($LASTEXITCODE -ne 0) { throw 'Power Platform CLI failed to pack the engine solution.' }
