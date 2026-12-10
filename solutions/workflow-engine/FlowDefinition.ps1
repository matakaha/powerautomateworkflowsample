. (Join-Path $PSScriptRoot 'RequestActions.ps1')
. (Join-Path $PSScriptRoot 'RouteActions.ps1')
. (Join-Path $PSScriptRoot 'ApprovalActions.ps1')
. (Join-Path $PSScriptRoot 'RecoveryActions.ps1')
. (Join-Path $PSScriptRoot 'RejectionActions.ps1')
. (Join-Path $PSScriptRoot 'AttemptActions.ps1')
. (Join-Path $PSScriptRoot 'SharingActions.ps1')

function New-EngineFlowDraft {
    $actions = [ordered]@{
        Initialize_Engine = @{
            type = 'InitializeVariable'; runAfter = @{}
            inputs = @{ variables = @(
                @{ name = 'Caller'; type = 'string'; value = '' }
                @{ name = 'Outcome'; type = 'object'; value = @{ code = 'Unprocessed' } }
                @{ name = 'RequestRow'; type = 'object'; value = @{} }
                @{ name = 'Canonical'; type = 'object'; value = @{} }
                @{ name = 'RequestLoaded'; type = 'boolean'; value = $false }
                @{ name = 'CanonicalReady'; type = 'boolean'; value = $false }
                @{ name = 'Rejection'; type = 'object'; value = @{} }
                @{ name = 'SelectedBinding'; type = 'object'; value = @{} }
                @{ name = 'SelectedVersion'; type = 'object'; value = @{} }
                @{ name = 'Snapshot'; type = 'object'; value = @{} }
                @{ name = 'RouteReady'; type = 'boolean'; value = $false }
                @{ name = 'ApprovalReady'; type = 'boolean'; value = $false }
            ) }
        }
    }

    $lookup = New-EngineApiAction 'ListRecords' @{
        entityName = 'awe_operationresults'
        '$filter' = "@concat('awe_operationresultid eq ',variables('Canonical')?['operationId'])"
        '$top' = 1
    }
    $existing = [ordered]@{
        Find_ExistingFinal = $lookup
        ExistingFinal_ReadFailed = @{
            type = 'SetVariable'; runAfter = @{ Find_ExistingFinal = @('Failed', 'TimedOut') }
            inputs = @{ name = 'Outcome'; value = @{ category = 920940003; code = 'FinalLookupFailed' } }
        }
        ExistingFinal_Found = @{
            type = 'If'; runAfter = @{ Find_ExistingFinal = @('Succeeded') }
            expression = "@not(empty(outputs('Find_ExistingFinal')?['body/value']))"
            actions = New-EngineReplayActions -Prefix 'ExistingFinal' -LookupAction 'Find_ExistingFinal'
            else = @{ actions = @{} }
        }
    }

    $makeCommit = {
        param([string]$Operation)
        $start = $Operation -eq 'Start'
        $commitName = "${Operation}_Commit"
        $commit = New-EngineCommit -Operation $Operation
        $commitActions = [ordered]@{}
        if ($start) {
            $commitActions.Start_Ids = @{
                type = 'Compose'; runAfter = @{}
                inputs = @{ instanceId = '@guid()'; commitSlotId = '@guid()' }
            }
            $commit.runAfter = @{ Start_Ids = @('Succeeded') }
        }
        $commitActions[$commitName] = $commit
        $commitActions["${Operation}_Applied"] = @{
            type = 'SetVariable'; runAfter = @{ $commitName = @('Succeeded') }
            inputs = @{ name = 'Outcome'; value = @{
                category = 920940000
                code = 'Applied'
                instanceId = if ($start) { "@outputs('Start_Ids')?['instanceId']" } else { "@variables('Canonical')?['instanceId']" }
                status = if ($start) { 920940000 } else { 920940001 }
                revision = if ($start) { 1 } else { "@add(variables('Snapshot')?['revision'],1)" }
                commitSlotId = if ($start) { "@outputs('Start_Ids')?['commitSlotId']" } else { "@variables('Canonical')?['commitSlotId']" }
            } }
        }
        $commitActions["${Operation}_Recover"] = @{
            type = 'Scope'; runAfter = @{ $commitName = @('Failed', 'TimedOut') }
            actions = New-EngineCommitRecoveryActions -Operation $Operation
        }
        $commitActions
    }

    $request = @{
        type = 'Scope'; runAfter = @{ Initialize_Engine = @('Succeeded') }
        actions = New-EngineRequestActions
    }
    $actions.Process_Request = $request
    $previous = 'Process_Request'
    $canonical = "variables('CanonicalReady')"
    $unprocessed = "equals(variables('Outcome')?['code'],'Unprocessed')"

    $stages = @(
        @{
            Name = 'Lookup_Final'; Condition = "@and($canonical,$unprocessed)"
            Actions = $existing
        }
        @{
            Name = 'Select_Route'
            Condition = "@and($canonical,$unprocessed,equals(variables('Canonical')?['operation'],920940000))"
            Actions = New-EngineRouteActions
        }
        @{
            Name = 'Check_Approval'
            Condition = "@and($canonical,$unprocessed,equals(variables('Canonical')?['operation'],920940001))"
            Actions = New-EngineApprovalActions
        }
        @{
            Name = 'Commit_Start'
            Condition = "@and($canonical,$unprocessed,variables('RouteReady'),empty(variables('Rejection')))"
            Actions = & $makeCommit 'Start'
        }
        @{
            Name = 'Commit_Approval'
            Condition = "@and($canonical,$unprocessed,variables('ApprovalReady'),empty(variables('Rejection')))"
            Actions = & $makeCommit 'Approve'
        }
        @{
            Name = 'Persist_Rejection'
            Condition = "@and($canonical,$unprocessed,not(empty(variables('Rejection'))))"
            Actions = New-EngineRejectionActions -Prefix 'BusinessRejection'
        }
        @{
            Name = 'Verify_Shares'
            Condition = "@equals(variables('Outcome')?['category'],920940000)"
            Actions = New-EngineSharingActions
        }
    )
    foreach ($stage in $stages) {
        $failureName = "${previous}_UnexpectedFailure"
        $actions[$failureName] = @{
            type = 'If'; runAfter = @{ $previous = @('Failed', 'TimedOut') }
            expression = "@and(equals(variables('Outcome')?['code'],'Unprocessed'),empty(variables('Rejection')))"
            actions = @{ "${failureName}_Set" = @{
                type = 'SetVariable'; runAfter = @{}
                inputs = @{ name = 'Outcome'; value = @{ category = 920940003; code = 'ProcessingFailure' } }
            } }
            else = @{ actions = @{} }
        }
        $actions[$stage.Name] = @{
            type = 'If'
            runAfter = @{
                $previous = @('Succeeded', 'Failed', 'TimedOut')
                $failureName = @('Succeeded', 'Skipped')
            }
            expression = $stage.Condition
            actions = $stage.Actions
            else = @{ actions = @{} }
        }
        $previous = $stage.Name
    }
    $failureName = "${previous}_UnexpectedFailure"
    $actions[$failureName] = @{
        type = 'If'; runAfter = @{ $previous = @('Failed', 'TimedOut') }
        expression = "@and(equals(variables('Outcome')?['code'],'Unprocessed'),empty(variables('Rejection')))"
        actions = @{ "${failureName}_Set" = @{
            type = 'SetVariable'; runAfter = @{}
            inputs = @{ name = 'Outcome'; value = @{ category = 920940003; code = 'ProcessingFailure' } }
        } }
        else = @{ actions = @{} }
    }
    $actions.Publish_Attempt = @{
        type = 'If'
        runAfter = @{
            $previous = @('Succeeded', 'Failed', 'TimedOut')
            $failureName = @('Succeeded', 'Skipped')
        }
        expression = "@equals(variables('RequestLoaded'),true)"
        actions = New-EngineAttemptActions
        else = @{ actions = @{
            Stop_WithoutRequest = @{
                type = 'Terminate'; runAfter = @{}
                inputs = @{ runStatus = 'Failed'; runError = @{
                    code = 'RequestReadFailed'; message = 'Cannot identify the response owner.'
                } }
            }
        } }
    }
    @{
        properties = @{
            connectionReferences = @{
                shared_commondataserviceforapps = @{
                    runtimeSource = 'embedded'
                    connection = @{ connectionReferenceLogicalName = 'awe_sharedcommondataserviceforapps_engine' }
                    api = @{ name = 'shared_commondataserviceforapps' }
                }
            }
            definition = @{
                '$schema' = 'https://schema.management.azure.com/providers/Microsoft.Logic/schemas/2016-06-01/workflowdefinition.json#'
                contentVersion = '1.0.0.0'
                parameters = @{
                    '$connections' = @{ defaultValue = @{}; type = 'Object' }
                    '$authentication' = @{ defaultValue = @{}; type = 'SecureObject' }
                }
                triggers = @{
                    On_Request = @{
                        type = 'OpenApiConnectionWebhook'
                        inputs = @{
                            host = @{
                                connectionName = 'shared_commondataserviceforapps'
                                operationId = 'SubscribeWebhookTrigger'
                                apiId = '/providers/Microsoft.PowerApps/apis/shared_commondataserviceforapps'
                            }
                            parameters = @{
                                'subscriptionRequest/message' = 1
                                'subscriptionRequest/entityname' = 'awe_request'
                                'subscriptionRequest/scope' = 4
                            }
                            authentication = '@parameters(''$authentication'')'
                        }
                    }
                }
                actions = $actions
            }
            templateName = $null
        }
        schemaVersion = '1.0.0.0'
    }
}
