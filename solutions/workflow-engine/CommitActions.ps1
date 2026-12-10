function New-EngineApiAction {
    param([string]$Operation, [System.Collections.IDictionary]$Parameters)
    [ordered]@{
        type = 'OpenApiConnection'
        inputs = @{
            host = @{
                connectionName = 'shared_commondataserviceforapps'
                operationId = $Operation
                apiId = '/providers/Microsoft.PowerApps/apis/shared_commondataserviceforapps'
            }
            parameters = $Parameters
            authentication = '@parameters(''$authentication'')'
        }
        runAfter = @{}
    }
}

function New-EngineCommit {
    param(
        [Parameter(Mandatory)][ValidateSet('Start', 'Approve')][string]$Operation,
        [System.Collections.IDictionary]$After = @{}
    )
    $start = $Operation -eq 'Start'
    $instanceId = if ($start) { "@outputs('Start_Ids')?['instanceId']" } else { "@variables('Canonical')?['instanceId']" }
    $commitSlotId = if ($start) { "@outputs('Start_Ids')?['commitSlotId']" } else { "@variables('Canonical')?['commitSlotId']" }
    $historyId = if ($start) { $instanceId } else { $commitSlotId }
    $routeVersionId = if ($start) { "@variables('SelectedVersion')?['id']" } else { "@variables('Snapshot')?['routeVersionId']" }
    $revision = if ($start) { 1 } else { "@add(variables('Snapshot')?['revision'],1)" }
    $status = if ($start) { 920940000 } else { 920940001 }
    $operationValue = if ($start) { 920940000 } else { 920940001 }

    $instance = if ($start) {
        New-EngineApiAction 'CreateRecord' @{
            entityName = 'awe_instances'
            'item/awe_instanceid' = $instanceId
            'item/awe_name' = 'Approval workflow'
            'item/awe_classification' = "@variables('Canonical')?['classification']"
            'item/awe_externalreference' = "@variables('Canonical')?['externalReference']"
            'item/awe_status' = $status
            'item/awe_revision' = $revision
            'item/awe_commitslotid' = $commitSlotId
            'item/awe_Applicant@odata.bind' = "@concat('/systemusers(',variables('Caller'),')')"
            'item/awe_Approver@odata.bind' = "@concat('/systemusers(',variables('SelectedVersion')?['approverId'],')')"
            'item/awe_RouteVersion@odata.bind' = "@concat('/awe_routeversions(',$($routeVersionId.Substring(1)),')')"
        }
    } else {
        New-EngineApiAction 'UpdateOnlyRecord' @{
            entityName = 'awe_instances'; recordId = $instanceId
            'item/awe_status' = $status; 'item/awe_revision' = $revision
            'item/awe_commitslotid' = $commitSlotId
        }
    }
    $history = New-EngineApiAction 'CreateRecord' @{
        entityName = 'awe_histories'
        'item/awe_historyid' = $historyId
        'item/awe_name' = if ($start) { 'Workflow start' } else { 'Approval' }
        'item/awe_decision' = $operationValue
        'item/awe_status' = $status
        'item/awe_revision' = $revision
        'item/awe_Instance@odata.bind' = "@concat('/awe_instances(',$($instanceId.Substring(1)),')')"
        'item/awe_Actor@odata.bind' = "@concat('/systemusers(',variables('Caller'),')')"
        'item/awe_RouteVersion@odata.bind' = "@concat('/awe_routeversions(',$($routeVersionId.Substring(1)),')')"
    }
    $result = New-EngineApiAction 'CreateRecord' @{
        entityName = 'awe_operationresults'
        'item/awe_operationresultid' = "@variables('Canonical')?['operationId']"
        'item/awe_name' = 'Workflow operation result'
        'item/awe_Actor@odata.bind' = "@concat('/systemusers(',variables('Caller'),')')"
        'item/awe_operation' = $operationValue
        'item/awe_requestinstanceid' = if ($start) { $null } else { $instanceId }
        'item/awe_requestcommitslotid' = if ($start) { $null } else { $historyId }
        'item/awe_expectedrevision' = if ($start) { $null } else { "@variables('Canonical')?['expectedRevision']" }
        'item/awe_classification' = if ($start) { "@variables('Canonical')?['classification']" } else { $null }
        'item/awe_externalreference' = if ($start) { "@variables('Canonical')?['externalReference']" } else { $null }
        'item/awe_category' = 920940000
        'item/awe_code' = 'Applied'
        'item/awe_resultinstanceid' = $instanceId
        'item/awe_status' = $status
        'item/awe_revision' = $revision
        'item/awe_resultcommitslotid' = $commitSlotId
    }
    @{
        type = 'Changeset'
        kind = 'ODataOpenApiConnection'
        inputs = @{
            host = @{
                connectionName = 'shared_commondataserviceforapps'
                operationId = 'ExecuteChangeset'
                apiId = '/providers/Microsoft.PowerApps/apis/shared_commondataserviceforapps'
            }
            authentication = '@parameters(''$authentication'')'
        }
        actions = [ordered]@{
            "${Operation}_WriteInstance" = $instance
            "${Operation}_CreateHistory" = $history
            "${Operation}_CreateFinal" = $result
        }
        runAfter = $After
    }
}
