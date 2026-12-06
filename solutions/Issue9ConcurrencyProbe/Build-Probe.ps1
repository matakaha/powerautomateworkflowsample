[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$output = Join-Path $PSScriptRoot 'bin'
$folder = Join-Path $output 'unpacked'
$workflows = Join-Path $folder 'Workflows'
New-Item -ItemType Directory -Force -Path $workflows | Out-Null
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'src\Other') -Destination $folder -Recurse -Force
$templatePath = Join-Path $PSScriptRoot 'templates\ConcurrencyProbe.json'
$routes = @(
    @{ Name = 'Issue 9 Concurrency Probe A'; File = 'Issue9ConcurrencyProbeA'; Id = '57ef443a-a8c2-4f36-a1ed-27c4aa763a90'; Filter = "firstname eq 'Issue9-Request-A'" },
    @{ Name = 'Issue 9 Concurrency Probe B'; File = 'Issue9ConcurrencyProbeB'; Id = 'c970d496-7128-44d3-a4d0-35bcfef7bfe5'; Filter = "firstname eq 'Issue9-Request-B'" }
)

foreach ($route in $routes) {
    $flow = Get-Content -LiteralPath $templatePath -Raw | ConvertFrom-Json
    $flow.properties.definition.triggers.On_Request.inputs.parameters.'subscriptionRequest/filterexpression' = $route.Filter
    $changeset = $flow.properties.definition.actions.Check_Stage.actions.Commit_Stage
    if ($changeset.type -ne 'Changeset' -or $changeset.kind -ne 'ODataOpenApiConnection' -or
        $changeset.inputs.host.operationId -ne 'ExecuteChangeset' -or
        $changeset.inputs.PSObject.Properties.Name -contains 'parameters') {
        throw 'Invalid changeset container.'
    }
    if ($changeset.actions.Create_Commit.inputs.parameters.'item/contactid' -ne "@body('Parse_Request')?['stageId']") {
        throw 'The shared commit ID must be the requested stage ID, not the operation ID.'
    }
    foreach ($child in $changeset.actions.PSObject.Properties) {
        if (@($child.Value.runAfter.PSObject.Properties).Count -ne 0) {
            throw 'Changeset child actions must not depend on each other.'
        }
    }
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
}

$zip = Join-Path $output 'Issue9ConcurrencyProbe.zip'
pac solution pack --folder $folder --zipfile $zip --packagetype Unmanaged
if ($LASTEXITCODE -ne 0) {
    throw 'Probe solution pack failed.'
}
Write-Output $zip
