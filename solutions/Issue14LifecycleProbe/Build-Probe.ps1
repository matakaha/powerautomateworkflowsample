[CmdletBinding()]
param([switch]$EnableProbeSynchronization)

$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'Test-Probe.ps1')
if (-not $?) { throw 'Lifecycle source validation failed.' }
. (Join-Path $PSScriptRoot 'FlowDefinition.ps1')
$source = Join-Path $PSScriptRoot 'src'
if (-not (Test-Path -LiteralPath (Join-Path $source 'Other\Solution.xml'))) {
    throw 'The actual Dataverse schema source must be exported by approved setup before packing.'
}
$output = Join-Path $PSScriptRoot 'bin'
$folder = Join-Path $output 'unpacked'
New-Item -ItemType Directory -Force -Path $folder | Out-Null
Copy-Item -Path (Join-Path $source '*') -Destination $folder -Recurse -Force
$workflows = Join-Path $folder 'Workflows'
New-Item -ItemType Directory -Force -Path $workflows | Out-Null
$manifestPath = Join-Path $folder 'Other\Solution.xml'
[xml]$manifest = Get-Content -LiteralPath $manifestPath -Raw
if ($manifest.ImportExportXml.SolutionManifest.Publisher.UniqueName -ne 'Issue14LifecycleProbePublisher') {
    throw 'Only the dedicated lifecycle publisher can be used.'
}
foreach ($route in @(
    @{ Name = 'Issue 14 Lifecycle Probe A'; File = 'Issue14LifecycleProbeA'; Id = '2dfcf26e-9f7b-4a56-a6e3-1b3a5e290b84'; Filter = "p14_route ne 'B' or p14_route eq null" },
    @{ Name = 'Issue 14 Lifecycle Probe B'; File = 'Issue14LifecycleProbeB'; Id = '73346e1d-39b1-42b9-bd7f-17b2404d87bc'; Filter = "p14_route eq 'B'" }
)) {
    $flow = New-LifecycleFlow -RequestFilter $route.Filter -EnableSynchronization ([bool]$EnableProbeSynchronization)
    $fileName = $route.File + '-' + $route.Id.ToUpperInvariant() + '.json'
    $flow | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath (Join-Path $workflows $fileName) -Encoding utf8
    $metadata = @"
<?xml version="1.0" encoding="utf-8"?>
<Workflow WorkflowId="{$($route.Id)}" Name="$($route.Name)" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
  <JsonFileName>/Workflows/$fileName</JsonFileName>
  <Type>1</Type><Subprocess>0</Subprocess><Category>5</Category><Mode>0</Mode><Scope>4</Scope>
  <OnDemand>0</OnDemand><TriggerOnCreate>0</TriggerOnCreate><TriggerOnDelete>0</TriggerOnDelete>
  <AsyncAutodelete>0</AsyncAutodelete><SyncWorkflowLogOnFailure>0</SyncWorkflowLogOnFailure>
  <StateCode>0</StateCode><StatusCode>1</StatusCode><RunAs>1</RunAs><IsTransacted>1</IsTransacted>
  <IntroducedVersion>1.0.0.0</IntroducedVersion><IsCustomizable>1</IsCustomizable>
  <BusinessProcessType>0</BusinessProcessType><IsCustomProcessingStepAllowedForOtherPublishers>1</IsCustomProcessingStepAllowedForOtherPublishers>
  <ModernFlowType>0</ModernFlowType><PrimaryEntity>none</PrimaryEntity>
  <LocalizedNames><LocalizedName languagecode="1041" description="$($route.Name)" /></LocalizedNames>
</Workflow>
"@
    [xml]$metadata | Out-Null
    $metadata | Set-Content -LiteralPath (Join-Path $workflows ($fileName + '.data.xml')) -Encoding utf8
    $component = $manifest.CreateElement('RootComponent')
    $component.SetAttribute('type', '29')
    $component.SetAttribute('id', '{' + $route.Id + '}')
    $component.SetAttribute('behavior', '0')
    $manifest.ImportExportXml.SolutionManifest.RootComponents.AppendChild($component) | Out-Null
}
$manifest.Save($manifestPath)
pac solution pack --folder $folder --zipfile (Join-Path $output 'Issue14LifecycleProbe.zip') --packagetype Unmanaged
if ($LASTEXITCODE -ne 0) { throw 'Lifecycle solution pack failed.' }
