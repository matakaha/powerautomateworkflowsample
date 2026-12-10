$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$source = Join-Path $PSScriptRoot '..\..\solutions\workflow-engine\src'

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$entities = @{}
foreach ($name in @('Request', 'AttemptResult', 'Instance', 'History', 'OperationResult', 'RouteBinding', 'RouteVersion')) {
    $path = Join-Path $source "Entities\awe_$name\Entity.xml"
    [xml]$xml = Get-Content -LiteralPath $path -Raw
    $entity = $xml.SelectSingleNode('/Entity/EntityInfo/entity')
    Assert-True ($null -ne $entity -and $entity.GetAttribute('Name') -eq "awe_$name") "Incorrect table source: $name"
    $entities[$name] = $entity
    $expectedOwner = if ($name -in @('RouteBinding', 'RouteVersion')) { 'OrgOwned' } else { 'UserOwned' }
    Assert-True ($entity.OwnershipTypeMask -eq $expectedOwner) "Incorrect ownership: $name"
    $attributes = @($entity.SelectNodes('attributes/attribute'))
    $primaryName = @($attributes | Where-Object {
        $mask = $_.SelectSingleNode('DisplayMask')
        $null -ne $mask -and $mask.InnerText -match '(^|\|)PrimaryName(\||$)'
    })
    Assert-True ($primaryName.Count -eq 1) "Expected one primary name: $name"
    $names = @($attributes | ForEach-Object { $_.Name })
    Assert-True (@($names | Select-Object -Unique).Count -eq $names.Count) "Duplicate column: $name"
    Assert-True (@($attributes | Where-Object { $_.Name -like 'awe_*' -and $_.Type -eq 'ntext' }).Count -eq 0) "JSON memo is not part of the normalized model: $name"
}

foreach ($expected in @(
    @{ Entity = 'Request'; Field = 'awe_operationid'; Type = 'nvarchar' },
    @{ Entity = 'Request'; Field = 'awe_instanceid'; Type = 'nvarchar' },
    @{ Entity = 'Request'; Field = 'awe_commitslotid'; Type = 'nvarchar' },
    @{ Entity = 'Request'; Field = 'awe_expectedrevision'; Type = 'int' },
    @{ Entity = 'OperationResult'; Field = 'awe_requestinstanceid'; Type = 'nvarchar' },
    @{ Entity = 'OperationResult'; Field = 'awe_requestcommitslotid'; Type = 'nvarchar' },
    @{ Entity = 'OperationResult'; Field = 'awe_expectedrevision'; Type = 'int' },
    @{ Entity = 'OperationResult'; Field = 'awe_classification'; Type = 'nvarchar' },
    @{ Entity = 'OperationResult'; Field = 'awe_externalreference'; Type = 'nvarchar' },
    @{ Entity = 'OperationResult'; Field = 'awe_resultinstanceid'; Type = 'nvarchar' },
    @{ Entity = 'OperationResult'; Field = 'awe_resultcommitslotid'; Type = 'nvarchar' }
)) {
    $attribute = @($entities[$expected.Entity].SelectNodes("attributes/attribute[Name='$($expected.Field)']"))
    Assert-True ($attribute.Count -eq 1 -and $attribute[0].Type -eq $expected.Type) "Missing or incorrect $($expected.Entity).$($expected.Field)"
}
foreach ($expected in @(
    @{ Entity = 'RouteBinding'; Name = 'awe_RouteBindingClassification'; Fields = 'awe_classification' },
    @{ Entity = 'RouteVersion'; Name = 'awe_RouteVersionIdentity'; Fields = 'awe_routekey,awe_versionnumber' }
)) {
    $key = @($entities[$expected.Entity].SelectNodes("EntityKeys/EntityKey[Name='$($expected.Name)']"))
    Assert-True ($key.Count -eq 1) "Missing alternate key: $($expected.Name)"
    $fields = @($key[0].SelectNodes('EntityKeyAttributes/AttributeName') | ForEach-Object InnerText)
    Assert-True (($fields -join ',') -eq $expected.Fields) "Incorrect alternate-key columns: $($expected.Name)"
}

$historyNames = @($entities.History.SelectNodes('attributes/attribute') | Where-Object { $_.Name -like 'awe_*' } | ForEach-Object Name)
$historyAllowed = @('awe_historyid', 'awe_name', 'awe_decision', 'awe_status', 'awe_revision', 'awe_instance', 'awe_actor', 'awe_routeversion')
Assert-True (@($historyNames | Where-Object { $_ -notin $historyAllowed }).Count -eq 0) 'History contains a field outside the public allowlist'
Assert-True (@($historyAllowed | Where-Object { $_ -notin $historyNames }).Count -eq 0) 'History is missing an expected public field'

$relationships = @{}
$relationshipDirectory = Join-Path $source 'Other\Relationships'
foreach ($file in Get-ChildItem -LiteralPath $relationshipDirectory -File -Filter '*.xml') {
    [xml]$xml = Get-Content -LiteralPath $file.FullName -Raw
    foreach ($relationship in $xml.SelectNodes('/EntityRelationships/EntityRelationship')) {
        $name = $relationship.GetAttribute('Name')
        Assert-True (-not $relationships.ContainsKey($name)) "Duplicate relationship: $name"
        $relationships[$name] = $relationship
    }
}
foreach ($expected in @(
    @{ Name = 'awe_systemuser_awe_OperationResult_Actor'; From = 'systemuser'; To = 'awe_OperationResult'; Field = 'awe_Actor' },
    @{ Name = 'awe_systemuser_awe_Instance_Applicant'; From = 'systemuser'; To = 'awe_Instance'; Field = 'awe_Applicant' },
    @{ Name = 'awe_systemuser_awe_Instance_Approver'; From = 'systemuser'; To = 'awe_Instance'; Field = 'awe_Approver' },
    @{ Name = 'awe_awe_RouteVersion_awe_Instance_RouteVersion'; From = 'awe_RouteVersion'; To = 'awe_Instance'; Field = 'awe_RouteVersion' },
    @{ Name = 'awe_awe_RouteVersion_awe_RouteBinding_RouteVersion'; From = 'awe_RouteVersion'; To = 'awe_RouteBinding'; Field = 'awe_RouteVersion' },
    @{ Name = 'awe_awe_Instance_awe_History_Instance'; From = 'awe_Instance'; To = 'awe_History'; Field = 'awe_Instance' }
)) {
    Assert-True ($relationships.ContainsKey($expected.Name)) "Missing relationship: $($expected.Name)"
    $rel = $relationships[$expected.Name]
    Assert-True ($rel.ReferencedEntityName -eq $expected.From -and $rel.ReferencingEntityName -eq $expected.To -and
        $rel.ReferencingAttributeName -eq $expected.Field -and $rel.CascadeDelete -eq 'Restrict') "Incorrect relationship: $($expected.Name)"
}
$historyLink = $relationships['awe_awe_Instance_awe_History_Instance']
Assert-True ($historyLink.CascadeShare -eq 'Cascade' -and $historyLink.CascadeUnshare -eq 'Cascade') 'History share/unshare must propagate from the instance'

foreach ($name in @('Request', 'OperationResult')) {
    $operation = $entities[$name].SelectSingleNode("attributes/attribute[Name='awe_operation']/optionset/options")
    $values = @($operation.SelectNodes('option') | ForEach-Object { $_.GetAttribute('value') })
    Assert-True (($values -join ',') -eq '920940000,920940001') "Operation values do not match: $name"
}
Write-Host 'PASS: solution schema ownership, columns, public history, relationships and keys.'
