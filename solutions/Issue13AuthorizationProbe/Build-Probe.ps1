[CmdletBinding()]
param([switch]$EnableProbeSynchronization)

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
if ($manifest.ImportExportXml.SolutionManifest.Publisher.UniqueName -ne 'Issue13AuthorizationProbePublisher') {
    throw 'The authorization probe must use its dedicated publisher.'
}
$routes = @(
    @{ Name = 'Issue 13 Authorization Probe A'; File = 'Issue13AuthorizationProbeA'; Id = 'e6efd396-b9c6-4f36-96ac-7c89ee50137d'; Filter = "p13_route ne 'B' or p13_route eq null" },
    @{ Name = 'Issue 13 Authorization Probe B'; File = 'Issue13AuthorizationProbeB'; Id = 'abc65d98-01aa-4134-9aa9-fdf6d98847fe'; Filter = "p13_route eq 'B'" }
)
function Assert-FlowActions {
    param([System.Collections.IDictionary]$Actions, [int]$Depth, [System.Collections.Generic.HashSet[string]]$Seen)
    if ($Depth -gt 8) { throw 'Power Automate action nesting exceeds eight levels.' }
    foreach ($name in $Actions.Keys) {
        if (-not $Seen.Add($name)) { throw "Duplicate flow action: $name" }
        $action = $Actions[$name]
        foreach ($dependency in $action.runAfter.Keys) {
            if (-not $Actions.Contains($dependency)) { throw "Invalid sibling dependency: $name -> $dependency" }
        }
        if ($action.type -eq 'Changeset') {
            if ($action.kind -ne 'ODataOpenApiConnection' -or $action.inputs.Contains('parameters') -or
                $action.inputs.host.operationId -ne 'ExecuteChangeset') {
                throw 'Invalid native changeset definition.'
            }
            foreach ($child in $action.actions.Values) {
                if ($child.runAfter.Count) { throw 'Changeset child actions cannot depend on one another.' }
            }
        }
        if ($action.actions) { Assert-FlowActions $action.actions ($Depth + 1) $Seen }
        if ($action.else.actions) { Assert-FlowActions $action.else.actions ($Depth + 1) $Seen }
    }
}
foreach ($route in $routes) {
    $flow = New-AuthorizationFlow -RequestFilter $route.Filter -EnableSynchronization ([bool]$EnableProbeSynchronization)
    Assert-FlowActions $flow.properties.definition.actions 0 ([System.Collections.Generic.HashSet[string]]::new())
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
pac solution pack --folder $folder --zipfile (Join-Path $output 'Issue13AuthorizationProbe.zip') --packagetype Unmanaged
if ($LASTEXITCODE -ne 0) { throw 'Authorization probe pack failed.' }
