[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'FlowDefinition.ps1')
$output = Join-Path $PSScriptRoot 'bin'
$folder = Join-Path $output 'unpacked'
New-Item -ItemType Directory -Force -Path $folder | Out-Null
Copy-Item -Path (Join-Path $PSScriptRoot 'src\*') -Destination $folder -Recurse -Force
$workflows = Join-Path $folder 'Workflows'
New-Item -ItemType Directory -Force -Path $workflows | Out-Null
$manifestPath = Join-Path $folder 'Other\Solution.xml'
[xml]$manifest = Get-Content -LiteralPath $manifestPath -Raw
if ($manifest.ImportExportXml.SolutionManifest.Publisher.UniqueName -ne 'Issue11ReplayProbePublisher') {
    throw 'The replay probe must use its dedicated publisher, not modify the default publisher.'
}
$routes = @(
    @{ Name = 'Issue 11 Replay Probe A'; File = 'Issue11ReplayProbeA'; Id = '9b573154-3f45-484e-b21f-299f6816ec41'; Filter = "firstname eq 'Issue11-Request-A'" },
    @{ Name = 'Issue 11 Replay Probe B'; File = 'Issue11ReplayProbeB'; Id = '00be86c2-22b1-4e50-a216-f855ff92227c'; Filter = "firstname eq 'Issue11-Request-B'" }
)
foreach ($route in $routes) {
    $flow = New-FlowDefinition -RequestFilter $route.Filter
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
pac solution pack --folder $folder --zipfile (Join-Path $output 'Issue11ReplayProbe.zip') --packagetype Unmanaged
if ($LASTEXITCODE -ne 0) { throw 'Replay probe pack failed.' }
