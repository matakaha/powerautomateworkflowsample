. (Join-Path $PSScriptRoot '..\Issue13AuthorizationProbe\Schema.ps1')

function Get-LifecycleSchemas {
    foreach ($schema in Get-ProbeSchemas) {
        $schema | ConvertTo-Json -Depth 30 |
            ForEach-Object { $_.Replace('p13_', 'p14_').Replace('Issue 13', 'Issue 14').Replace('authorization probe', 'lifecycle probe') } |
            ConvertFrom-Json -AsHashtable
    }
    foreach ($name in @('RouteVersion', 'RouteBinding')) {
        $attributes = @(
            (New-ProbeTextAttribute 'p14_Name' 'Configuration name' 100 -Primary),
            @{
                '@odata.type' = 'Microsoft.Dynamics.CRM.MemoAttributeMetadata'
                AttributeType = 'Memo'; AttributeTypeName = @{ Value = 'MemoType' }
                SchemaName = 'p14_Payload'; DisplayName = New-ProbeLabel 'Configuration payload'
                RequiredLevel = @{ Value = 'None' }; Format = 'TextArea'; MaxLength = 100000
            }
        )
        if ($name -eq 'RouteVersion') {
            $attributes += New-ProbeTextAttribute 'p14_RouteKey' 'Logical route identifier' 36
            $attributes += @{
                '@odata.type' = 'Microsoft.Dynamics.CRM.IntegerAttributeMetadata'
                AttributeType = 'Integer'; AttributeTypeName = @{ Value = 'IntegerType' }
                SchemaName = 'p14_VersionNumber'; DisplayName = New-ProbeLabel 'Route version number'
                RequiredLevel = @{ Value = 'None' }; Format = 'None'; MinValue = 1; MaxValue = 2147483647
            }
        } else {
            $attributes += New-ProbeTextAttribute 'p14_Classification' 'Normalized classification code' 100
            $attributes += New-ProbeTextAttribute 'p14_VersionKey' 'Selected route version identifier' 36
        }
        @{
            '@odata.type' = 'Microsoft.Dynamics.CRM.EntityMetadata'
            SchemaName = 'p14_' + $name
            DisplayName = New-ProbeLabel ('Issue 14 ' + $name)
            DisplayCollectionName = New-ProbeLabel ('Issue 14 ' + $name + ' records')
            Description = New-ProbeLabel 'Isolated lifecycle configuration; not a production engine table.'
            OwnershipType = 'OrganizationOwned'
            IsActivity = $false; HasActivities = $false; HasNotes = $false
            Attributes = $attributes
        }
    }
}
