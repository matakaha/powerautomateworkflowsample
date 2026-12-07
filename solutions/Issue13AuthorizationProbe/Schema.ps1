function New-ProbeLabel {
    param([string]$Text)
    @{ LocalizedLabels = @(@{ Label = $Text; LanguageCode = 1041 }) }
}

function New-ProbeTextAttribute {
    param([string]$Name, [string]$Label, [int]$Length, [switch]$Primary)
    @{
        '@odata.type' = 'Microsoft.Dynamics.CRM.StringAttributeMetadata'
        AttributeType = 'String'
        AttributeTypeName = @{ Value = 'StringType' }
        SchemaName = $Name
        DisplayName = New-ProbeLabel $Label
        IsPrimaryName = [bool]$Primary
        RequiredLevel = @{ Value = 'None' }
        FormatName = @{ Value = 'Text' }
        MaxLength = $Length
    }
}

function Get-ProbeSchemas {
    foreach ($name in @('Request', 'AttemptResult', 'Instance', 'History', 'OperationResult')) {
        $attributes = @(
            (New-ProbeTextAttribute 'p13_Name' 'Probe record name' 100 -Primary),
            @{
                '@odata.type' = 'Microsoft.Dynamics.CRM.MemoAttributeMetadata'
                AttributeType = 'Memo'
                AttributeTypeName = @{ Value = 'MemoType' }
                SchemaName = 'p13_Payload'
                DisplayName = New-ProbeLabel 'Probe payload'
                RequiredLevel = @{ Value = 'None' }
                Format = 'TextArea'
                MaxLength = 100000
            }
        )
        if ($name -eq 'Request') {
            $attributes += New-ProbeTextAttribute 'p13_Route' 'Probe handler' 1
        }
        if ($name -eq 'History') {
            $attributes += New-ProbeTextAttribute 'p13_InstanceKey' 'Workflow instance key' 36
        }
        @{
            '@odata.type' = 'Microsoft.Dynamics.CRM.EntityMetadata'
            SchemaName = 'p13_' + $name
            DisplayName = New-ProbeLabel ('Issue 13 ' + $name)
            DisplayCollectionName = New-ProbeLabel ('Issue 13 ' + $name + ' records')
            Description = New-ProbeLabel 'Isolated authorization probe; not a production engine table.'
            OwnershipType = 'UserOwned'
            IsActivity = $false
            HasActivities = $false
            HasNotes = $false
            Attributes = $attributes
        }
    }
}
