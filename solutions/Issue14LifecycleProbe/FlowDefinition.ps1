. (Join-Path $PSScriptRoot '..\Issue13AuthorizationProbe\FlowDefinition.ps1')

$script:LifecycleZeroId = '00000000-0000-0000-0000-000000000000'
$script:LifecycleUuidSchema = @{ type = 'string'; format = 'uuid' }
$script:LifecycleFinalSchema = $script:AuthFinalSchema | ConvertTo-Json -Depth 30 | ConvertFrom-Json -AsHashtable
foreach ($name in @('operationId', 'instanceId', 'stageId', 'actorId')) {
    $script:LifecycleFinalSchema.properties.request.properties[$name] = $script:LifecycleUuidSchema
}
$script:LifecycleFinalSchema.properties.request.properties.decision.enum += 'Start'
foreach ($name in @('cycleId', 'classification', 'applicationRef')) {
    $script:LifecycleFinalSchema.properties.request.required += $name
    $script:LifecycleFinalSchema.properties.request.properties[$name] = if ($name -eq 'cycleId') {
        $script:LifecycleUuidSchema
    } else { @{ type = 'string' } }
}
$resultSchema = $script:LifecycleFinalSchema.properties.result
$resultSchema.properties.code.enum += @('NoRoute', 'AmbiguousRoute', 'InvalidRoute')
$resultSchema.properties.status.enum += 'NotStarted'
foreach ($name in @('stageId', 'cycleId', 'routeId', 'routeVersionId')) {
    $resultSchema.properties[$name] = @{ type = @('string', 'null'); format = 'uuid' }
}
foreach ($name in @('cycleNumber', 'routeVersionNumber')) {
    $resultSchema.properties[$name] = @{ type = @('integer', 'null'); minimum = 0 }
}
$resultSchema.required += @('cycleNumber', 'routeId', 'routeVersionId', 'routeVersionNumber')

function Find-LifecycleAction {
    param([System.Collections.IDictionary]$Actions, [string]$Name)
    if ($Actions.Contains($Name)) { return $Actions[$Name] }
    foreach ($action in $Actions.Values) {
        foreach ($children in @($action.actions, $action.else.actions)) {
            if ($children) {
                $found = Find-LifecycleAction $children $Name
                if ($null -ne $found) { return $found }
            }
        }
    }
}

function Get-LifecycleAction {
    param([System.Collections.IDictionary]$Actions, [string]$Name)
    $action = Find-LifecycleAction $Actions $Name
    if ($null -eq $action) { throw "The inherited authorization graph has no $Name action." }
    return $action
}

function New-LifecycleUuidPredicate {
    param([string]$Value)
    $text = "toLower(coalesce($Value,''))"
    $hex = "replace($text,'-','')"
    $remaining = $hex
    foreach ($character in '0123456789abcdef'.ToCharArray()) { $remaining = "replace($remaining,'$character','')" }
    $checks = @("equals(length($text),36)", "equals(length($hex),32)", "empty($remaining)")
    foreach ($index in @(8, 13, 18, 23)) {
        $checks += "equals(substring(concat($text,'                                    '),$index,1),'-')"
    }
    return 'and(' + ($checks -join ',') + ')'
}

function New-LifecycleLookup {
    param([string]$Table, [string]$IdColumn, [string]$IdExpression, [object]$After = @{})
    New-Api 'ListRecords' @{
        entityName = $Table; '$select' = 'p14_payload'
        '$filter' = "@concat('$IdColumn eq ', $IdExpression)"; '$top' = 1
    } $After
}

function New-LifecycleStored {
    param([string]$Prefix, [string]$Content, [switch]$Query)
    $actions = New-AuthStoredResult $Prefix $Content -Query:$Query
    $actions["${Prefix}_Stored"].inputs.schema = $script:LifecycleFinalSchema
    $stored = "body('${Prefix}_Stored')"
    $actions["${Prefix}_Integrity"].expression = "@and(equals(${stored}?['request']?['operationId'], outputs('Canonical')?['operationId']), equals(${stored}?['request']?['operationId'], ${stored}?['result']?['operationId']), equals(${stored}?['request']?['instanceId'], ${stored}?['result']?['instanceId']), equals(${stored}?['request']?['actorId'], ${stored}?['result']?['actorId']), or(and(equals(${stored}?['result']?['code'], 'Accepted'), equals(${stored}?['result']?['applied'], true), equals(${stored}?['result']?['historyId'], ${stored}?['request']?['stageId'])), and(contains(createArray('Conflict','NoRoute','AmbiguousRoute','InvalidRoute'),${stored}?['result']?['code']), equals(${stored}?['result']?['applied'], false), empty(${stored}?['result']?['historyId']))))"
    if (-not $Query) {
        $comparison = Get-LifecycleAction $actions "${Prefix}_Return"
        foreach ($field in @('cycleId', 'classification', 'applicationRef')) {
            $comparison.expression.and += @{ equals = @("@${stored}?['request']?['$field']", "@outputs('Canonical')?['$field']") }
        }
    }
    return $actions
}

function New-LifecycleRejection {
    param([string]$Code, [string]$Reason, [object]$After = @{})
    New-Set 'Rejection' @{
        code = $Code; applied = $false; reason = $Reason
        operationId = "@outputs('Canonical')?['operationId']"; instanceId = "@outputs('Canonical')?['instanceId']"
        actorId = "@variables('Caller')"; revision = "@variables('Snapshot')?['revision']"
        status = "@variables('Snapshot')?['status']"
        stageId = "@if(equals(variables('Snapshot')?['status'],'NotStarted'),null,variables('Snapshot')?['stageId'])"
        cycleId = "@if(equals(variables('Snapshot')?['status'],'NotStarted'),null,variables('Snapshot')?['cycleId'])"
        cycleNumber = "@variables('Snapshot')?['cycleNumber']"
        routeId = "@variables('Snapshot')?['routeId']"; routeVersionId = "@variables('Snapshot')?['routeVersionId']"
        routeVersionNumber = "@variables('Snapshot')?['routeVersionNumber']"; historyId = $null
    } $After
}

function New-LifecycleRouteRejection {
    param([string]$Code, [string]$Reason)
    [ordered]@{
        "Reject_$Reason" = New-LifecycleRejection $Code $Reason
        "Resolve_$Reason" = New-Set 'NeedsResolution' $true @{ "Reject_$Reason" = @('Succeeded') }
    }
}

function New-LifecycleStartActions {
    param([object]$StateSchema, [bool]$EnableSynchronization)
    $eligible = "@and(variables('PrepareStart'),equals(variables('Ack')?['code'],'Unprocessed'),empty(variables('Rejection')))"
    $shapeSchema = @{
        type = 'object'; required = @('approverIds')
        properties = @{ approverIds = @{ type = 'array'; minItems = 1; items = $script:LifecycleUuidSchema } }
    }
    $versionSchema = @{
        type = 'object'; required = @('routeId', 'routeVersionId', 'versionNumber')
        properties = @{
            routeId = $script:LifecycleUuidSchema; routeVersionId = $script:LifecycleUuidSchema
            versionNumber = @{ type = 'integer'; minimum = 1 }
        }
    }
    $startResult = @{
        code = 'Accepted'; applied = $true; operationId = "@outputs('Canonical')?['operationId']"
        instanceId = "@outputs('Canonical')?['instanceId']"; actorId = "@variables('Caller')"
        revision = 1; status = 'Pending'; stageId = "@outputs('Start_Identifiers')?['stageId']"
        cycleId = "@outputs('Start_Identifiers')?['cycleId']"; cycleNumber = 1
        routeId = "@variables('SelectedVersion')?['routeId']"; routeVersionId = "@variables('SelectedVersion')?['routeVersionId']"
        routeVersionNumber = "@variables('SelectedVersion')?['versionNumber']"; historyId = "@outputs('Canonical')?['stageId']"
    }
    [ordered]@{
        Start_Operation = New-If "@and(not(empty(variables('Caller'))),equals(variables('Ack')?['code'],'Unprocessed'),equals(variables('Request')?['decision'],'Start'))" ([ordered]@{
            Start_Find_Final = New-LifecycleLookup 'p14_operationresults' 'p14_operationresultid' "outputs('Canonical')?['operationId']"
            Start_Final_Found = New-If "@not(empty(outputs('Start_Find_Final')?['body/value']))" (
                New-LifecycleStored 'Start' "@first(outputs('Start_Find_Final')?['body/value'])?['p14_payload']"
            ) ([ordered]@{
                Start_Find_Instance = New-LifecycleLookup 'p14_instances' 'p14_instanceid' "outputs('Canonical')?['instanceId']"
                Start_Instance_Exists = New-If "@not(empty(outputs('Start_Find_Instance')?['body/value']))" ([ordered]@{
                    Existing_Start_State = New-AuthParse "@first(outputs('Start_Find_Instance')?['body/value'])?['p14_payload']" $StateSchema
                    Existing_Start_Applicant = New-If "@equals(body('Existing_Start_State')?['applicantId'],variables('Caller'))" ([ordered]@{
                        Existing_Start_Snapshot = New-Set 'Snapshot' "@body('Existing_Start_State')"
                        Reject_Existing_Start = New-LifecycleRejection 'Conflict' 'AlreadyStarted' @{ Existing_Start_Snapshot = @('Succeeded') }
                        Resolve_Existing_Start = New-Set 'NeedsResolution' $true @{ Reject_Existing_Start = @('Succeeded') }
                    }) @{ Existing_Start_Forbidden = New-AuthAck 'Forbidden' 'TargetNotAccessible' } @{ Existing_Start_State = @('Succeeded') }
                }) ([ordered]@{
                    Not_Started_Snapshot = New-Set 'Snapshot' @{
                        instanceId = "@outputs('Canonical')?['instanceId']"; applicantId = "@variables('Caller')"
                        classification = "@outputs('Canonical')?['classification']"; applicationRef = "@outputs('Canonical')?['applicationRef']"
                        revision = 0; status = 'NotStarted'; stageId = "@outputs('Canonical')?['stageId']"
                        cycleId = $script:LifecycleZeroId; cycleNumber = 0; approverIds = @(); stageIndex = 0
                        routeId = $null; routeVersionId = $null; routeVersionNumber = $null
                    }
                    Enable_Start_Preparation = New-Set 'PrepareStart' $true @{ Not_Started_Snapshot = @('Succeeded') }
                }) @{ Start_Find_Instance = @('Succeeded') }
            }) @{ Start_Find_Final = @('Succeeded') }
        }) @{} @{ Process_Operation = @('Succeeded', 'Failed', 'TimedOut') }
        Resolve_Start_Route = New-If $eligible ([ordered]@{
            Read_Active_Bindings = New-Api 'ListRecords' @{
                entityName = 'p14_routebindings'; '$select' = 'p14_classification,p14_versionkey'
                '$filter' = 'statecode eq 0'
            }
            Binding_Page_Complete = New-If "@empty(outputs('Read_Active_Bindings')?['body']?['@odata.nextLink'])" ([ordered]@{
                Match_Classification = @{
                    type = 'Query'
                    inputs = @{
                        from = "@outputs('Read_Active_Bindings')?['body/value']"
                        where = "@equals(toLower(trim(coalesce(item()?['p14_classification'],''))),outputs('Canonical')?['classification'])"
                    }
                    runAfter = @{}
                }
                Unique_Classification = New-If "@equals(length(body('Match_Classification')),1)" @{
                    Save_Binding = New-Set 'SelectedBinding' "@first(body('Match_Classification'))"
                } @{
                    No_Classification = New-If "@empty(body('Match_Classification'))" (
                        New-LifecycleRouteRejection 'NoRoute' 'ClassificationHasNoActiveRoute'
                    ) (New-LifecycleRouteRejection 'AmbiguousRoute' 'ClassificationHasMultipleActiveRoutes')
                } @{ Match_Classification = @('Succeeded') }
            }) @{ Binding_Pagination = New-AuthAck 'TechnicalError' 'RouteBindingPaginationRequired' } @{ Read_Active_Bindings = @('Succeeded') }
        }) @{} @{ Start_Operation = @('Succeeded', 'Failed', 'TimedOut') }
        Resolve_Start_Version = New-If "@and($($eligible.Substring(1)),not(empty(variables('SelectedBinding'))))" @{
            Binding_Has_Version = New-If ('@' + (New-LifecycleUuidPredicate "variables('SelectedBinding')?['p14_versionkey']")) ([ordered]@{
                Parse_Binding_Version = New-AuthParse @{ versionId = "@variables('SelectedBinding')?['p14_versionkey']" } @{
                    type = 'object'; required = @('versionId'); properties = @{ versionId = $script:LifecycleUuidSchema }
                }
                Read_Route_Version = New-Api 'ListRecords' @{
                    entityName = 'p14_routeversions'; '$select' = 'p14_routeversionid,p14_routekey,p14_versionnumber,p14_payload'
                    '$filter' = "@concat('p14_routeversionid eq ',body('Parse_Binding_Version')?['versionId'])"; '$top' = 1
                } @{ Parse_Binding_Version = @('Succeeded') }
                Invalid_Binding_Version = @{
                    type = 'Scope'; actions = New-LifecycleRouteRejection 'InvalidRoute' 'InvalidRouteVersionIdentifier'
                    runAfter = @{ Parse_Binding_Version = @('Failed', 'TimedOut') }
                }
                Route_Version_Found = New-If "@not(empty(outputs('Read_Route_Version')?['body/value']))" ([ordered]@{
                    Parse_Route_Body = New-AuthParse "@first(outputs('Read_Route_Version')?['body/value'])?['p14_payload']" $shapeSchema
                    Route_Columns = New-Compose @{
                        routeId = "@first(outputs('Read_Route_Version')?['body/value'])?['p14_routekey']"
                        routeVersionId = "@first(outputs('Read_Route_Version')?['body/value'])?['p14_routeversionid']"
                        versionNumber = "@first(outputs('Read_Route_Version')?['body/value'])?['p14_versionnumber']"
                    } @{ Parse_Route_Body = @('Succeeded') }
                    Parse_Route_Columns = New-AuthParse "@outputs('Route_Columns')" $versionSchema @{ Route_Columns = @('Succeeded') }
                    Valid_Route_Identity = New-If (
                        '@and(' + (New-LifecycleUuidPredicate "body('Parse_Route_Columns')?['routeId']") + ',' +
                        (New-LifecycleUuidPredicate "body('Parse_Route_Columns')?['routeVersionId']") + ')'
                    ) ([ordered]@{
                        Normalize_Route_Users = @{
                            type = 'Select'; inputs = @{ from = "@body('Parse_Route_Body')?['approverIds']"; select = '@toLower(item())' }
                            runAfter = @{}
                        }
                        Save_Selected_Version = New-Set 'SelectedVersion' @{
                            routeId = "@toLower(body('Parse_Route_Columns')?['routeId'])"
                            routeVersionId = "@toLower(body('Parse_Route_Columns')?['routeVersionId'])"
                            versionNumber = "@body('Parse_Route_Columns')?['versionNumber']"
                            approverIds = "@body('Normalize_Route_Users')"
                        } @{ Normalize_Route_Users = @('Succeeded') }
                    }) (New-LifecycleRouteRejection 'InvalidRoute' 'InvalidRouteIdentity') @{ Parse_Route_Columns = @('Succeeded') }
                    Invalid_Route_Body = @{
                        type = 'Scope'; actions = New-LifecycleRouteRejection 'InvalidRoute' 'InvalidRouteBody'
                        runAfter = @{ Parse_Route_Body = @('Failed', 'TimedOut') }
                    }
                    Invalid_Route_Columns = @{
                        type = 'Scope'; actions = New-LifecycleRouteRejection 'InvalidRoute' 'InvalidRouteMetadata'
                        runAfter = @{ Parse_Route_Columns = @('Failed', 'TimedOut') }
                    }
                }) (New-LifecycleRouteRejection 'InvalidRoute' 'SelectedRouteVersionMissing') @{ Read_Route_Version = @('Succeeded') }
                Route_Lookup_Error = New-AuthAck 'TechnicalError' 'RouteVersionLookupFailed' @{ Read_Route_Version = @('Failed', 'TimedOut') }
            }) (New-LifecycleRouteRejection 'InvalidRoute' 'InvalidRouteVersionReference')
        } @{} @{ Resolve_Start_Route = @('Succeeded', 'Failed', 'TimedOut') }
        Validate_Start_Assignments = New-If "@and($($eligible.Substring(1)),not(empty(variables('SelectedVersion'))))" ([ordered]@{
            Check_Assignment_Identifiers = @{
                type = 'Select'; runAfter = @{}
                inputs = @{
                    from = "@variables('SelectedVersion')?['approverIds']"
                    select = '@' + (New-LifecycleUuidPredicate 'item()')
                }
            }
            Unique_Nonself_Approvers = New-If "@and(not(contains(body('Check_Assignment_Identifiers'),false)),not(contains(variables('SelectedVersion')?['approverIds'],variables('Caller'))),equals(length(union(variables('SelectedVersion')?['approverIds'],variables('SelectedVersion')?['approverIds'])),length(variables('SelectedVersion')?['approverIds'])))" ([ordered]@{
                Enable_Valid_Route = New-Set 'RouteValid' $true
                Check_Route_Users = @{
                    type = 'Foreach'; foreach = "@variables('SelectedVersion')?['approverIds']"
                    operationOptions = 'Sequential'; runAfter = @{ Enable_Valid_Route = @('Succeeded') }
                    actions = [ordered]@{
                        Find_Route_User = New-Api 'ListRecords' @{
                            entityName = 'systemusers'; '$select' = 'isdisabled,accessmode,applicationid'
                            '$filter' = "@concat('systemuserid eq ',item())"; '$top' = 1
                        }
                        Route_User_Eligible = New-If "@if(empty(outputs('Find_Route_User')?['body/value']),false,and(equals(first(outputs('Find_Route_User')?['body/value'])?['isdisabled'],false),equals(first(outputs('Find_Route_User')?['body/value'])?['accessmode'],0),empty(first(outputs('Find_Route_User')?['body/value'])?['applicationid'])))" @{} @{
                            Reject_Route_User = New-Set 'RouteValid' $false
                        } @{ Find_Route_User = @('Succeeded') }
                        Route_User_Lookup_Error = New-AuthAck 'TechnicalError' 'RouteUserLookupFailed' @{ Find_Route_User = @('Failed', 'TimedOut') }
                    }
                }
                All_Route_Users_Valid = New-If "@or(variables('RouteValid'),not(equals(variables('Ack')?['code'],'Unprocessed')))" @{} (
                    New-LifecycleRouteRejection 'InvalidRoute' 'RouteApproverNotEligible'
                ) @{ Check_Route_Users = @('Succeeded', 'Failed', 'TimedOut') }
            }) (New-LifecycleRouteRejection 'InvalidRoute' 'InvalidApproverAssignment') @{ Check_Assignment_Identifiers = @('Succeeded') }
        }) @{} @{ Resolve_Start_Version = @('Succeeded', 'Failed', 'TimedOut') }
        Apply_Start = New-If "@and($($eligible.Substring(1)),variables('RouteValid'))" ([ordered]@{
            Start_Identifiers = New-Compose @{ stageId = '@guid()'; cycleId = '@guid()' }
            Start_New_State = New-Compose @{
                instanceId = "@outputs('Canonical')?['instanceId']"; applicantId = "@variables('Caller')"
                classification = "@outputs('Canonical')?['classification']"; applicationRef = "@outputs('Canonical')?['applicationRef']"
                revision = 1; status = 'Pending'; stageId = "@outputs('Start_Identifiers')?['stageId']"
                cycleId = "@outputs('Start_Identifiers')?['cycleId']"; cycleNumber = 1; stageIndex = 0
                routeId = "@variables('SelectedVersion')?['routeId']"; routeVersionId = "@variables('SelectedVersion')?['routeVersionId']"
                routeVersionNumber = "@variables('SelectedVersion')?['versionNumber']"; approverIds = "@variables('SelectedVersion')?['approverIds']"
            } @{ Start_Identifiers = @('Succeeded') }
            Start_New_Result = New-Compose $startResult @{ Start_New_State = @('Succeeded') }
            Start_Accepted_Payload = New-Compose @{
                phase = 'Final'; request = "@outputs('Canonical')"; result = "@outputs('Start_New_Result')"; audit = "@outputs('Context')"
            } @{ Start_New_Result = @('Succeeded') }
            Start_Read_Time = New-Set 'ReadAt' '@utcNow()' @{ Start_Accepted_Payload = @('Succeeded') }
            Start_Mark_Reading = New-Api 'CreateRecord' @{
                entityName = 'p14_attemptresults'; 'item/p14_attemptresultid' = "@triggerBody()?['p14_requestid']"
                'item/p14_name' = 'Reading'; 'item/ownerid@odata.bind' = "@concat('/systemusers(',variables('ResponseOwner'),')')"
                'item/p14_payload' = "@string(union(outputs('Context'),addProperty(addProperty(json('{}'),'readState',variables('Snapshot')),'readAt',variables('ReadAt')),json('{`"phase`":`"Reading`",`"code`":`"Reading`"}')))"
            } @{ Start_Read_Time = @('Succeeded') }
            Synchronize_Start = New-If @{ and = @(
                @{ equals = @($EnableSynchronization, $true) }, @{ equals = @("@body('Parse_Request')?['synchronize']", $true) }
            ) } @{
                Start_Race_Window = @{
                    type = 'Until'; expression = "@equals(outputs('Start_Peer_Ready'),true)"
                    limit = @{ count = 60; timeout = 'PT2M' }; runAfter = @{}
                    actions = [ordered]@{
                        Start_Peer_Record = New-LifecycleLookup 'p14_attemptresults' 'p14_attemptresultid' "body('Parse_Request')?['peerAttemptId']"
                        Start_Peer_Ready = New-Compose "@if(empty(outputs('Start_Peer_Record')?['body/value']),false,and(equals(json(first(outputs('Start_Peer_Record')?['body/value'])?['p14_payload'])?['readState']?['instanceId'],outputs('Canonical')?['instanceId']),equals(json(first(outputs('Start_Peer_Record')?['body/value'])?['p14_payload'])?['readState']?['revision'],0)))" @{ Start_Peer_Record = @('Succeeded') }
                        Pause_Start_Peer = @{ type = 'Wait'; inputs = @{ interval = @{ count = 2; unit = 'Second' } }; runAfter = @{ Start_Peer_Ready = @('Succeeded') } }
                    }
                }
            } @{} @{ Start_Mark_Reading = @('Succeeded') }
            Enable_Start_Resolution = New-Set 'NeedsResolution' $true @{ Synchronize_Start = @('Succeeded') }
            Commit_Start = @{
                type = 'Changeset'; kind = 'ODataOpenApiConnection'
                inputs = @{
                    host = @{ connectionName = 'shared_commondataserviceforapps'; operationId = 'ExecuteChangeset'; apiId = '/providers/Microsoft.PowerApps/apis/shared_commondataserviceforapps' }
                    authentication = '@parameters(''$authentication'')'
                }
                actions = [ordered]@{
                    Create_Instance = New-Api 'CreateRecord' @{
                        entityName = 'p14_instances'; 'item/p14_instanceid' = "@outputs('Canonical')?['instanceId']"
                        'item/p14_name' = 'Issue14 instance'; 'item/p14_payload' = "@string(outputs('Start_New_State'))"
                    }
                    Create_Start_History = New-Api 'CreateRecord' @{
                        entityName = 'p14_histories'; 'item/p14_historyid' = "@outputs('Canonical')?['stageId']"
                        'item/p14_instancekey' = "@outputs('Canonical')?['instanceId']"
                        'item/p14_name' = 'Workflow start'; 'item/p14_payload' = "@string(outputs('Start_Accepted_Payload'))"
                    }
                    Create_Start_Final = New-Api 'CreateRecord' @{
                        entityName = 'p14_operationresults'; 'item/p14_operationresultid' = "@outputs('Canonical')?['operationId']"
                        'item/p14_name' = "@concat('Operation ',outputs('Canonical')?['operationId'])"
                        'item/p14_payload' = "@string(outputs('Start_Accepted_Payload'))"
                    }
                }
                runAfter = @{ Enable_Start_Resolution = @('Succeeded') }
            }
            Set_Start_Applied = New-Set 'Ack' @{ code = 'Accepted'; replayed = $false; newlyApplied = $true; result = "@outputs('Start_New_Result')" } @{ Commit_Start = @('Succeeded') }
            Start_Failure_Details = New-Set 'Failure' @{
                stateCode = "@actions('Create_Instance')?['outputs']?['body']?['error']?['code']"
                historyCode = "@actions('Create_Start_History')?['outputs']?['body']?['error']?['code']"
                resultCode = "@actions('Create_Start_Final')?['outputs']?['body']?['error']?['code']"
                historyStatus = "@actions('Create_Start_History')?['outputs']?['statusCode']"
            } @{ Commit_Start = @('Failed', 'TimedOut') }
        }) @{} @{ Validate_Start_Assignments = @('Succeeded', 'Failed', 'TimedOut') }
    }
}

function New-LifecycleFlow {
    param([string]$RequestFilter, [bool]$EnableSynchronization = $false)
    $inherited = New-AuthorizationFlow -RequestFilter $RequestFilter -EnableSynchronization $EnableSynchronization
    $flow = ($inherited | ConvertTo-Json -Depth 100).Replace('p13_', 'p14_') | ConvertFrom-Json -AsHashtable
    $flow.properties.connectionReferences.shared_commondataserviceforapps.connection.connectionReferenceLogicalName = 'p14_sharedcommondataserviceforapps_lifecycle'
    $actions = $flow.properties.definition.actions
    $variables = $actions.Initialize_Result.inputs.variables
    $variables += @(
        @{ name = 'PrepareStart'; type = 'boolean'; value = $false },
        @{ name = 'SelectedBinding'; type = 'object'; value = @{} },
        @{ name = 'SelectedVersion'; type = 'object'; value = @{} },
        @{ name = 'RouteValid'; type = 'boolean'; value = $false }
    )
    $actions.Initialize_Result.inputs.variables = $variables

    $requestSchema = Get-LifecycleAction $actions 'Parse_Request'
    $requestSchema.inputs.schema.required = @('attemptId', 'operationId', 'instanceId', 'decision', 'peerAttemptId', 'synchronize')
    $requestSchema.inputs.schema.additionalProperties = $false
    $requestSchema.inputs.schema.properties.decision.enum += 'Start'
    foreach ($field in @('attemptId', 'operationId', 'instanceId', 'stageId', 'peerAttemptId', 'actorId', 'cycleId')) {
        $requestSchema.inputs.schema.properties[$field] = $script:LifecycleUuidSchema
    }
    foreach ($field in @('classification', 'applicationRef')) {
        $requestSchema.inputs.schema.properties[$field] = @{ type = 'string'; maxLength = 100 }
    }
    $valid = Get-LifecycleAction $actions 'Valid_Envelope'
    $valid.expression = "@and(equals(toLower(body('Parse_Request')?['attemptId']), toLower(triggerBody()?['p14_requestid'])), or(empty(body('Parse_Request')?['actorId']), equals(toLower(body('Parse_Request')?['actorId']), variables('Caller'))), if(equals(body('Parse_Request')?['decision'],'Start'), and(not(empty(trim(coalesce(body('Parse_Request')?['classification'],'')))),not(empty(trim(coalesce(body('Parse_Request')?['applicationRef'],'')))),not(contains(body('Parse_Request'),'stageId')),not(contains(body('Parse_Request'),'cycleId')),not(contains(body('Parse_Request'),'expectedRevision'))), if(contains(createArray('Approve','Reject','Return','Resubmit'),body('Parse_Request')?['decision']),and(not(empty(body('Parse_Request')?['stageId'])),not(empty(body('Parse_Request')?['cycleId'])),contains(body('Parse_Request'),'expectedRevision')),true)))"
    $identifiers = foreach ($field in @('attemptId', 'operationId', 'instanceId', 'peerAttemptId', 'stageId', 'actorId', 'cycleId')) {
        "coalesce(body('Parse_Request')?['$field'],'$script:LifecycleZeroId')"
    }
    (Get-LifecycleAction $actions 'Read_Input').actions.Check_Request_Identifiers = @{
        type = 'Select'; runAfter = @{ Parse_Request = @('Succeeded') }
        inputs = @{ from = '@createArray(' + ($identifiers -join ',') + ')'; select = '@' + (New-LifecycleUuidPredicate 'item()') }
    }
    $valid.expression = "@and(not(contains(body('Check_Request_Identifiers'),false)),$($valid.expression.Substring(1)))"
    $valid.runAfter = @{ Check_Request_Identifiers = @('Succeeded') }
    $canonical = Get-LifecycleAction $actions 'Canonical'
    $canonical.inputs.stageId = "@if(equals(body('Parse_Request')?['decision'],'Start'),toLower(body('Parse_Request')?['instanceId']),toLower(coalesce(body('Parse_Request')?['stageId'],'$script:LifecycleZeroId')))"
    $canonical.inputs.expectedRevision = "@coalesce(body('Parse_Request')?['expectedRevision'],0)"
    $canonical.inputs.cycleId = "@toLower(coalesce(body('Parse_Request')?['cycleId'],'$script:LifecycleZeroId'))"
    $canonical.inputs.classification = "@toLower(trim(coalesce(body('Parse_Request')?['classification'],'')))"
    $canonical.inputs.applicationRef = "@coalesce(body('Parse_Request')?['applicationRef'],'')"

    $stateSchema = Get-LifecycleAction $actions 'Instance_State'
    $stateSchema.inputs.schema.required = @($stateSchema.inputs.schema.required | Where-Object { $_ -ne 'historyOwnerId' })
    $stateSchema.inputs.schema.properties.Remove('historyOwnerId') | Out-Null
    foreach ($field in @('instanceId', 'applicantId', 'stageId', 'cycleId', 'routeId', 'routeVersionId')) {
        $stateSchema.inputs.schema.properties[$field] = $script:LifecycleUuidSchema
    }
    $stateSchema.inputs.schema.properties.approverIds.items = $script:LifecycleUuidSchema
    $stateSchema.inputs.schema.properties.routeVersionNumber = @{ type = 'integer'; minimum = 1 }
    foreach ($field in @('classification', 'applicationRef')) {
        $stateSchema.inputs.schema.properties[$field] = @{ type = 'string' }
    }
    $stateSchema.inputs.schema.required += @('routeId', 'routeVersionId', 'routeVersionNumber', 'classification', 'applicationRef')
    foreach ($name in @('Read_Instance', 'Check_Participant')) {
        (Get-LifecycleAction $actions $name).expression = "@and(equals(variables('Ack')?['code'],'Unprocessed'),not(contains(createArray('Start','GetResult'),variables('Request')?['decision'])))"
    }
    $actions.Result_Query.expression = "@and(not(empty(variables('Caller'))),equals(variables('Ack')?['code'],'Unprocessed'),equals(variables('Request')?['decision'],'GetResult'))"
    foreach ($resolver in @(
        @{ Action = 'Query_Result_Found'; Prefix = 'Query'; Source = 'Lookup_Query_Result'; Query = $true },
        @{ Action = 'Existing_Operation'; Prefix = 'Early'; Source = 'Lookup_Operation'; Query = $false },
        @{ Action = 'Final_Found'; Prefix = 'Recovered'; Source = 'Find_Final'; Query = $false },
        @{ Action = 'Racing_Result_Found'; Prefix = 'ConflictRace'; Source = 'Lookup_Racing_Result'; Query = $false }
    )) {
        (Get-LifecycleAction $actions $resolver.Action).actions = New-LifecycleStored $resolver.Prefix (
            "@first(outputs('$($resolver.Source)')?['body/value'])?['p14_payload']"
        ) -Query:([bool]$resolver.Query)
    }
    (Get-LifecycleAction $actions 'Guard_Payload').inputs.schema = $script:LifecycleFinalSchema
    $current = Get-LifecycleAction $actions 'Current_Stage'
    $current.expression = "@and(equals(variables('Snapshot')?['stageId'],outputs('Canonical')?['stageId']),equals(variables('Snapshot')?['cycleId'],outputs('Canonical')?['cycleId']),equals(variables('Snapshot')?['revision'],outputs('Canonical')?['expectedRevision']),if(equals(outputs('Canonical')?['decision'],'Resubmit'),equals(variables('Snapshot')?['status'],'Returned'),equals(variables('Snapshot')?['status'],'Pending')))"
    foreach ($name in @('Reject_Stale', 'Reject_Competition')) {
        $rejection = Get-LifecycleAction $actions $name
        $rejection.inputs.value = (New-LifecycleRejection 'Conflict' 'StageCycleRevisionOrTerminalConflict').inputs.value
    }
    (Get-LifecycleAction $actions 'Set_Rejected').inputs.value.code = "@variables('Rejection')?['code']"
    $newState = Get-LifecycleAction $actions 'New_State'
    $newState.inputs.Remove('historyOwnerId') | Out-Null
    foreach ($field in @('routeId', 'routeVersionId', 'routeVersionNumber', 'classification', 'applicationRef')) {
        $newState.inputs[$field] = "@variables('Snapshot')?['$field']"
    }
    (Get-LifecycleAction $actions 'Create_History').inputs.parameters.Remove('item/ownerid@odata.bind') | Out-Null
    foreach ($field in @('cycleNumber', 'routeId', 'routeVersionId', 'routeVersionNumber')) {
        (Get-LifecycleAction $actions 'New_Result').inputs[$field] = "@outputs('New_State')?['$field']"
    }
    $public = (Get-LifecycleAction $actions 'History_Items').inputs.select
    $public.stageId = "@if(equals(json(item()?['p14_payload'])?['request']?['decision'],'Start'),json(item()?['p14_payload'])?['result']?['stageId'],json(item()?['p14_payload'])?['request']?['stageId'])"
    foreach ($field in @('cycleId', 'cycleNumber', 'routeVersionId')) {
        $public[$field] = "@json(item()?['p14_payload'])?['result']?['$field']"
    }

    $startActions = New-LifecycleStartActions -StateSchema $stateSchema.inputs.schema -EnableSynchronization $EnableSynchronization
    $actions.Process_Operation.runAfter = @{ Initialize_Result = @('Succeeded') }
    $ordered = [ordered]@{}
    foreach ($name in $actions.Keys) {
        $ordered[$name] = $actions[$name]
        if ($name -eq 'Process_Operation') {
            foreach ($key in $startActions.Keys) { $ordered[$key] = $startActions[$key] }
        }
    }
    $ordered.State_Query.runAfter = @{ Apply_Start = @('Succeeded', 'Failed', 'TimedOut') }
    $flow.properties.definition.actions = $ordered
    return $flow
}
