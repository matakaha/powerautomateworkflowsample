. (Join-Path $PSScriptRoot '..\Issue11ReplayProbe\FlowDefinition.ps1')

$script:AuthRequestSchema = @{
    type = 'object'
    required = @('attemptId', 'operationId', 'instanceId', 'stageId', 'expectedRevision', 'decision', 'peerAttemptId', 'synchronize')
    properties = @{
        attemptId = $script:UuidSchema; operationId = $script:UuidSchema
        instanceId = $script:UuidSchema; stageId = $script:UuidSchema; peerAttemptId = $script:UuidSchema
        expectedRevision = @{ type = 'integer'; minimum = 0 }
        decision = @{ type = 'string'; enum = @('Approve', 'Reject', 'Return', 'Resubmit', 'GetState', 'GetHistory', 'GetResult') }
        reason = @{ type = @('string', 'null'); maxLength = 1000 }
        actorId = $script:UuidSchema
        synchronize = @{ type = 'boolean' }
    }
}
$script:AuthStateSchema = @{
    type = 'object'
    required = @('instanceId', 'applicantId', 'approverIds', 'revision', 'status', 'stageId', 'stageIndex', 'cycleId', 'cycleNumber', 'historyOwnerId')
    properties = @{
        instanceId = $script:UuidSchema; applicantId = $script:UuidSchema; stageId = $script:UuidSchema
        cycleId = $script:UuidSchema; historyOwnerId = $script:UuidSchema
        approverIds = @{ type = 'array'; items = $script:UuidSchema; minItems = 1 }
        revision = @{ type = 'integer'; minimum = 0 }; stageIndex = @{ type = 'integer'; minimum = 0 }
        cycleNumber = @{ type = 'integer'; minimum = 1 }
        status = @{ type = 'string'; enum = @('Pending', 'Returned', 'Approved', 'Rejected') }
    }
}
$script:AuthCanonicalSchema = @{
    type = 'object'; required = @('operationId', 'instanceId', 'stageId', 'expectedRevision', 'decision', 'reason', 'actorId')
    properties = @{
        operationId = $script:UuidSchema; instanceId = $script:UuidSchema; stageId = $script:UuidSchema
        actorId = $script:UuidSchema
        expectedRevision = @{ type = 'integer'; minimum = 0 }
        decision = @{ type = 'string'; enum = @('Approve', 'Reject', 'Return', 'Resubmit') }
        reason = @{ type = 'string' }
    }
}
$script:AuthResultSchema = @{
    type = 'object'
    required = @('code', 'applied', 'operationId', 'instanceId', 'actorId', 'revision', 'status', 'stageId', 'cycleId', 'historyId')
    properties = @{
        code = @{ type = 'string'; enum = @('Accepted', 'Conflict') }; applied = @{ type = 'boolean' }
        operationId = $script:UuidSchema; instanceId = $script:UuidSchema; actorId = $script:UuidSchema
        revision = @{ type = 'integer'; minimum = 0 }
        status = @{ type = 'string'; enum = @('Pending', 'Returned', 'Approved', 'Rejected') }
        stageId = $script:UuidSchema; cycleId = $script:UuidSchema
        historyId = @{ type = @('string', 'null') }; reason = @{ type = 'string' }
    }
}
$script:AuthFinalSchema = @{
    type = 'object'; required = @('phase', 'request', 'result')
    properties = @{
        phase = @{ type = 'string'; enum = @('Final') }
        request = $script:AuthCanonicalSchema; result = $script:AuthResultSchema
    }
}

function New-AuthParse {
    param([object]$Content, [object]$Schema, [object]$After = @{})
    @{ type = 'ParseJson'; inputs = @{ content = $Content; schema = $Schema }; runAfter = $After }
}

function New-AuthAck {
    param([string]$Code, [string]$Reason, [object]$After = @{})
    New-Set 'Ack' @{ code = $Code; reason = $Reason; replayed = $false; newlyApplied = $false; result = $null } $After
}

function New-AuthLookup {
    param([string]$Table, [string]$IdColumn, [string]$IdExpression, [object]$After = @{})
    New-Api 'ListRecords' @{
        entityName = $Table; '$select' = 'p13_payload'
        '$filter' = "@concat('$IdColumn eq ', $IdExpression)"; '$top' = 1
    } $After
}

function New-AuthStoredResult {
    param([string]$Prefix, [string]$Content, [switch]$Query)
    $stored = "body('${Prefix}_Stored')"
    $same = @()
    foreach ($field in @('operationId', 'instanceId', 'stageId', 'expectedRevision', 'decision', 'reason', 'actorId')) {
        $same += @{ equals = @("@${stored}?['request']?['$field']", "@outputs('Canonical')?['$field']") }
    }
    $owned = "@equals(${stored}?['request']?['actorId'], variables('Caller'))"
    if ($Query) {
        $owned = "@and(equals(${stored}?['request']?['actorId'], variables('Caller')), equals(${stored}?['request']?['instanceId'], outputs('Canonical')?['instanceId']))"
    }
    $return = New-Set 'Ack' @{
        code = "@${stored}?['result']?['code']"; replayed = $true; newlyApplied = $false
        result = "@${stored}?['result']"
    }
    if (-not $Query) {
        $return = New-If @{ and = $same } @{ "${Prefix}_Replay" = $return } @{
            "${Prefix}_Mismatch" = New-AuthAck 'ContentMismatch' 'OperationContentMismatch'
        }
    }
    [ordered]@{
        "${Prefix}_Stored" = New-AuthParse $Content $script:AuthFinalSchema
        "${Prefix}_Integrity" = New-If "@and(equals(${stored}?['request']?['operationId'], outputs('Canonical')?['operationId']), equals(${stored}?['request']?['operationId'], ${stored}?['result']?['operationId']), equals(${stored}?['request']?['instanceId'], ${stored}?['result']?['instanceId']), equals(${stored}?['request']?['actorId'], ${stored}?['result']?['actorId']), or(and(equals(${stored}?['result']?['code'], 'Accepted'), equals(${stored}?['result']?['applied'], true), equals(${stored}?['result']?['historyId'], ${stored}?['request']?['stageId'])), and(equals(${stored}?['result']?['code'], 'Conflict'), equals(${stored}?['result']?['applied'], false), empty(${stored}?['result']?['historyId']))))" @{
            "${Prefix}_Owner" = New-If $owned @{ "${Prefix}_Return" = $return } @{
                "${Prefix}_Forbidden" = New-AuthAck 'Forbidden' 'ResultNotAccessible'
            }
        } @{ "${Prefix}_Corrupt" = New-AuthAck 'TechnicalError' 'StoredResultIntegrityFailure' } @{
            "${Prefix}_Stored" = @('Succeeded')
        }
    }
}

function New-AuthorizationFlow {
    param([string]$RequestFilter, [bool]$EnableSynchronization = $false)
    $lookup = { param($after) New-AuthLookup 'p13_operationresults' 'p13_operationresultid' "outputs('Canonical')?['operationId']" $after }
    $conflict = @{
        code = 'Conflict'; applied = $false; operationId = "@outputs('Canonical')?['operationId']"
        instanceId = "@outputs('Canonical')?['instanceId']"; actorId = "@variables('Caller')"
        revision = "@variables('Snapshot')?['revision']"; status = "@variables('Snapshot')?['status']"
        stageId = "@variables('Snapshot')?['stageId']"; cycleId = "@variables('Snapshot')?['cycleId']"
        historyId = $null; reason = 'StageOrRevisionConflict'
    }
    $createFinal = @{
        entityName = 'p13_operationresults'
        'item/p13_operationresultid' = "@outputs('Canonical')?['operationId']"
        'item/p13_name' = "@concat('Operation ', outputs('Canonical')?['operationId'])"
        'item/p13_payload' = "@string(outputs('Accepted_Payload'))"
    }
    $persistConflict = [ordered]@{
        Rejected_Payload = New-Compose @{ phase = 'Final'; request = "@outputs('Canonical')"; result = "@variables('Rejection')"; audit = "@outputs('Context')" }
        Create_Rejection = New-Api 'CreateRecord' @{
            entityName = 'p13_operationresults'
            'item/p13_operationresultid' = "@outputs('Canonical')?['operationId']"
            'item/p13_name' = "@concat('Rejected ', outputs('Canonical')?['operationId'])"
            'item/p13_payload' = "@string(outputs('Rejected_Payload'))"
        } @{ Rejected_Payload = @('Succeeded') }
        Set_Rejected = New-Set 'Ack' @{ code = 'Conflict'; replayed = $false; newlyApplied = $false; result = "@variables('Rejection')" } @{ Create_Rejection = @('Succeeded') }
        Rejection_Race = @{
            type = 'Scope'; runAfter = @{ Create_Rejection = @('Failed', 'TimedOut') }
            actions = [ordered]@{
                Lookup_Racing_Result = & $lookup @{}
                Racing_Result_Found = New-If "@not(empty(outputs('Lookup_Racing_Result')?['body/value']))" (
                    New-AuthStoredResult 'ConflictRace' "@first(outputs('Lookup_Racing_Result')?['body/value'])?['p13_payload']"
                ) @{ Rejection_Error = New-AuthAck 'TechnicalError' 'FinalRejectionPersistenceFailure' } @{ Lookup_Racing_Result = @('Succeeded') }
            }
        }
    }
    $prepareConflict = New-If "@empty(variables('Rejection'))" ([ordered]@{
        Find_Guard = New-AuthLookup 'p13_histories' 'p13_historyid' "outputs('Canonical')?['stageId']"
        Guard_Found = New-If "@not(empty(outputs('Find_Guard')?['body/value']))" ([ordered]@{
            Guard_Payload = New-AuthParse "@first(outputs('Find_Guard')?['body/value'])?['p13_payload']" $script:AuthFinalSchema
            Guard_Target = New-If "@equals(body('Guard_Payload')?['request']?['instanceId'], outputs('Canonical')?['instanceId'])" @{
                Guard_Other_Operation = New-If "@not(equals(body('Guard_Payload')?['request']?['operationId'], outputs('Canonical')?['operationId']))" @{
                    Reject_Competition = New-Set 'Rejection' $conflict
                } @{ Await_Final = New-AuthAck 'Processing' 'AwaitingFinalResult' }
            } @{ Wrong_Guard = New-AuthAck 'TechnicalError' 'StageIdentityMismatch' } @{ Guard_Payload = @('Succeeded') }
        }) @{ No_Guard = New-AuthAck 'TechnicalError' 'ChangesetFailureWithoutFinalResult' } @{ Find_Guard = @('Succeeded') }
    })
    $peer = @{
        type = 'Until'; expression = "@equals(outputs('Peer_Ready'), true)"
        limit = @{ count = 60; timeout = 'PT2M' }; runAfter = @{}
        actions = [ordered]@{
            Peer_Record = New-AuthLookup 'p13_attemptresults' 'p13_attemptresultid' "body('Parse_Request')?['peerAttemptId']"
            Peer_Ready = New-Compose "@if(empty(outputs('Peer_Record')?['body/value']), false, and(equals(json(first(outputs('Peer_Record')?['body/value'])?['p13_payload'])?['readState']?['instanceId'], outputs('Canonical')?['instanceId']), equals(json(first(outputs('Peer_Record')?['body/value'])?['p13_payload'])?['readState']?['stageId'], outputs('Canonical')?['stageId']), equals(json(first(outputs('Peer_Record')?['body/value'])?['p13_payload'])?['readState']?['revision'], outputs('Canonical')?['expectedRevision'])))" @{ Peer_Record = @('Succeeded') }
            Pause_Peer = @{ type = 'Wait'; inputs = @{ interval = @{ count = 2; unit = 'Second' } }; runAfter = @{ Peer_Ready = @('Succeeded') } }
        }
    }
    $apply = [ordered]@{
        New_Identifiers = New-Compose @{ stageId = '@guid()'; cycleId = '@guid()' }
        New_State = New-Compose @{
            instanceId = "@variables('Snapshot')?['instanceId']"; applicantId = "@variables('Snapshot')?['applicantId']"
            approverIds = "@variables('Snapshot')?['approverIds']"; historyOwnerId = "@variables('Snapshot')?['historyOwnerId']"
            revision = "@add(variables('Snapshot')?['revision'], 1)"
            stageId = "@outputs('New_Identifiers')?['stageId']"
            cycleId = "@if(equals(outputs('Canonical')?['decision'], 'Resubmit'), outputs('New_Identifiers')?['cycleId'], variables('Snapshot')?['cycleId'])"
            cycleNumber = "@if(equals(outputs('Canonical')?['decision'], 'Resubmit'), add(variables('Snapshot')?['cycleNumber'], 1), variables('Snapshot')?['cycleNumber'])"
            stageIndex = "@if(equals(outputs('Canonical')?['decision'], 'Resubmit'), 0, if(and(equals(outputs('Canonical')?['decision'], 'Approve'), less(add(variables('Snapshot')?['stageIndex'], 1), length(variables('Snapshot')?['approverIds']))), add(variables('Snapshot')?['stageIndex'], 1), variables('Snapshot')?['stageIndex']))"
            status = "@if(equals(outputs('Canonical')?['decision'], 'Return'), 'Returned', if(equals(outputs('Canonical')?['decision'], 'Reject'), 'Rejected', if(and(equals(outputs('Canonical')?['decision'], 'Approve'), equals(add(variables('Snapshot')?['stageIndex'], 1), length(variables('Snapshot')?['approverIds']))), 'Approved', 'Pending')))"
        } @{ New_Identifiers = @('Succeeded') }
        New_Result = New-Compose @{
            code = 'Accepted'; applied = $true; operationId = "@outputs('Canonical')?['operationId']"
            instanceId = "@outputs('Canonical')?['instanceId']"; actorId = "@variables('Caller')"
            revision = "@outputs('New_State')?['revision']"; status = "@outputs('New_State')?['status']"
            stageId = "@outputs('New_State')?['stageId']"; cycleId = "@outputs('New_State')?['cycleId']"
            historyId = "@outputs('Canonical')?['stageId']"
        } @{ New_State = @('Succeeded') }
        Accepted_Payload = New-Compose @{ phase = 'Final'; request = "@outputs('Canonical')"; result = "@outputs('New_Result')"; audit = "@outputs('Context')" } @{ New_Result = @('Succeeded') }
        Mark_Reading = New-Api 'CreateRecord' @{
            entityName = 'p13_attemptresults'; 'item/p13_attemptresultid' = "@triggerBody()?['p13_requestid']"
            'item/p13_name' = 'Reading'; 'item/ownerid@odata.bind' = "@concat('/systemusers(', variables('ResponseOwner'), ')')"
            'item/p13_payload' = '@string(union(outputs(''Context''), outputs(''Reading_Context''), json(''{"phase":"Reading","code":"Reading"}'')))'
        } @{ Accepted_Payload = @('Succeeded') }
        Synchronize = New-If @{ and = @(
            @{ equals = @($EnableSynchronization, $true) },
            @{ equals = @("@body('Parse_Request')?['synchronize']", $true) }
        ) } @{ Race_Window = $peer } @{} @{ Mark_Reading = @('Succeeded') }
        Enable_Resolution = New-Set 'NeedsResolution' $true @{ Synchronize = @('Succeeded') }
        Apply_Operation = @{
            type = 'Changeset'; kind = 'ODataOpenApiConnection'
            inputs = @{
                host = @{ connectionName = 'shared_commondataserviceforapps'; operationId = 'ExecuteChangeset'; apiId = '/providers/Microsoft.PowerApps/apis/shared_commondataserviceforapps' }
                authentication = '@parameters(''$authentication'')'
            }
            actions = [ordered]@{
                Update_State = New-Api 'UpdateOnlyRecord' @{
                    entityName = 'p13_instances'; recordId = "@outputs('Canonical')?['instanceId']"
                    'item/p13_payload' = "@string(outputs('New_State'))"
                }
                Create_History = New-Api 'CreateRecord' @{
                    entityName = 'p13_histories'; 'item/p13_historyid' = "@outputs('Canonical')?['stageId']"
                    'item/p13_name' = 'Stage decision'; 'item/p13_instancekey' = "@outputs('Canonical')?['instanceId']"
                    'item/ownerid@odata.bind' = "@concat('/systemusers(', variables('Snapshot')?['historyOwnerId'], ')')"
                    'item/p13_payload' = "@string(outputs('Accepted_Payload'))"
                }
                Create_Final = New-Api 'CreateRecord' $createFinal
            }
            runAfter = @{ Enable_Resolution = @('Succeeded') }
        }
        Set_Applied = New-Set 'Ack' @{ code = 'Accepted'; replayed = $false; newlyApplied = $true; result = "@outputs('New_Result')" } @{ Apply_Operation = @('Succeeded') }
        Failure_Details = New-Set 'Failure' @{
            stateCode = "@actions('Update_State')?['outputs']?['body']?['error']?['code']"
            historyCode = "@actions('Create_History')?['outputs']?['body']?['error']?['code']"
            resultCode = "@actions('Create_Final')?['outputs']?['body']?['error']?['code']"
            historyStatus = "@actions('Create_History')?['outputs']?['statusCode']"
        } @{ Apply_Operation = @('Failed', 'TimedOut') }
    }
    $newOperation = New-If "@if(equals(outputs('Canonical')?['decision'], 'Resubmit'), equals(variables('Caller'), variables('Snapshot')?['applicantId']), and(not(equals(variables('Caller'), variables('Snapshot')?['applicantId'])), equals(variables('Caller'), variables('Snapshot')?['approverIds'][variables('Snapshot')?['stageIndex']])))" @{
        Reason_Valid = New-If "@or(not(contains(createArray('Reject','Return'), outputs('Canonical')?['decision'])), not(empty(trim(outputs('Canonical')?['reason']))))" @{
            Current_Stage = New-If "@and(equals(variables('Snapshot')?['stageId'], outputs('Canonical')?['stageId']), equals(variables('Snapshot')?['revision'], outputs('Canonical')?['expectedRevision']), if(equals(outputs('Canonical')?['decision'], 'Resubmit'), equals(variables('Snapshot')?['status'], 'Returned'), equals(variables('Snapshot')?['status'], 'Pending')))" $apply ([ordered]@{
                Reject_Stale = New-Set 'Rejection' $conflict
                Resolve_Stale = New-Set 'NeedsResolution' $true @{ Reject_Stale = @('Succeeded') }
            })
        } @{ Missing_Reason = New-AuthAck 'InvalidRequest' 'ReasonRequired' }
    } @{ Forbidden_Operation = New-AuthAck 'Forbidden' 'OperationNotAuthorized' }
    $canonical = @{
        operationId = "@toLower(body('Parse_Request')?['operationId'])"; instanceId = "@toLower(body('Parse_Request')?['instanceId'])"
        stageId = "@toLower(body('Parse_Request')?['stageId'])"; expectedRevision = "@body('Parse_Request')?['expectedRevision']"
        decision = "@body('Parse_Request')?['decision']"; reason = "@coalesce(body('Parse_Request')?['reason'], '')"
        actorId = "@variables('Caller')"
    }
    $actions = [ordered]@{
        Initialize_Result = @{
            type = 'InitializeVariable'; runAfter = @{}
            inputs = @{ variables = @(
                @{ name = 'Ack'; type = 'object'; value = @{ code = 'Unprocessed' } },
                @{ name = 'NeedsResolution'; type = 'boolean'; value = $false },
                @{ name = 'Snapshot'; type = 'object'; value = @{} },
                @{ name = 'Rejection'; type = 'object'; value = @{} },
                @{ name = 'Failure'; type = 'object'; value = @{} },
                @{ name = 'Caller'; type = 'string'; value = '' },
                @{ name = 'ReadAt'; type = 'string'; value = '' },
                @{ name = 'ResponseOwner'; type = 'string'; value = '' },
                @{ name = 'Request'; type = 'object'; value = @{} },
                @{ name = 'AuthorizedTarget'; type = 'boolean'; value = $false }
            ) }
        }
        Process_Operation = @{
            type = 'Scope'; runAfter = @{ Initialize_Result = @('Succeeded') }
            actions = [ordered]@{
                Get_Request = New-Api 'GetItem' @{
                    entityName = 'p13_requests'; recordId = "@triggerBody()?['p13_requestid']"
                    '$select' = 'p13_payload,p13_route,_createdby_value,_createdonbehalfby_value,_ownerid_value'
                }
                Save_Response_Owner = New-Set 'ResponseOwner' "@toLower(coalesce(outputs('Get_Request')?['body/_createdonbehalfby_value'], outputs('Get_Request')?['body/_createdby_value']))" @{ Get_Request = @('Succeeded') }
                Direct_Request = New-If "@and(empty(outputs('Get_Request')?['body/_createdonbehalfby_value']), not(empty(outputs('Get_Request')?['body/_createdby_value'])), equals(outputs('Get_Request')?['body/_ownerid_value'], outputs('Get_Request')?['body/_createdby_value']), contains(createArray('A','B'), outputs('Get_Request')?['body/p13_route']))" @{} @{
                    Invalid_Origin = New-AuthAck 'Forbidden' 'DirectUserRequestRequired'
                } @{ Save_Response_Owner = @('Succeeded') }
                Read_Caller = New-If "@equals(variables('Ack')?['code'],'Unprocessed')" ([ordered]@{
                    Get_Caller = New-Api 'GetItem' @{ entityName = 'systemusers'; recordId = "@outputs('Get_Request')?['body/_createdby_value']"; '$select' = 'isdisabled,accessmode,applicationid' }
                    Normal_Caller = New-If "@and(equals(outputs('Get_Caller')?['body/isdisabled'], false), equals(outputs('Get_Caller')?['body/accessmode'], 0), empty(outputs('Get_Caller')?['body/applicationid']))" @{
                        Save_Caller = New-Set 'Caller' "@toLower(outputs('Get_Request')?['body/_createdby_value'])"
                    } @{ Disabled_Caller = New-AuthAck 'Forbidden' 'CallerNotEligible' } @{ Get_Caller = @('Succeeded') }
                }) @{} @{ Direct_Request = @('Succeeded') }
                Read_Input = New-If "@equals(variables('Ack')?['code'],'Unprocessed')" ([ordered]@{
                    Parse_Request = New-AuthParse "@outputs('Get_Request')?['body/p13_payload']" $script:AuthRequestSchema
                    Valid_Envelope = New-If "@and(equals(toLower(body('Parse_Request')?['attemptId']), toLower(triggerBody()?['p13_requestid'])), or(empty(body('Parse_Request')?['actorId']), equals(toLower(body('Parse_Request')?['actorId']), variables('Caller'))))" ([ordered]@{
                        Canonical = New-Compose $canonical
                        Context = New-Compose @{
                            attemptId = "@toLower(triggerBody()?['p13_requestid'])"; operationId = "@outputs('Canonical')?['operationId']"
                            instanceId = "@outputs('Canonical')?['instanceId']"; runId = "@workflow()?['run']?['name']"
                            flowId = "@workflow()?['name']"; receivedAt = '@utcNow()'
                        } @{ Canonical = @('Succeeded') }
                        Save_Request = New-Set 'Request' "@outputs('Canonical')" @{ Context = @('Succeeded') }
                    }) @{ Invalid_Envelope = New-AuthAck 'Forbidden' 'CallerOrEnvelopeMismatch' } @{ Parse_Request = @('Succeeded') }
                }) @{} @{ Read_Caller = @('Succeeded') }
                Read_Instance = New-If "@equals(variables('Ack')?['code'],'Unprocessed')" ([ordered]@{
                    Find_Instance = New-AuthLookup 'p13_instances' 'p13_instanceid' "outputs('Canonical')?['instanceId']"
                    Instance_Found = New-If "@not(empty(outputs('Find_Instance')?['body/value']))" ([ordered]@{
                        Instance_State = New-AuthParse "@first(outputs('Find_Instance')?['body/value'])?['p13_payload']" $script:AuthStateSchema
                        State_Valid = New-If "@and(equals(body('Instance_State')?['instanceId'], outputs('Canonical')?['instanceId']), less(body('Instance_State')?['stageIndex'], length(body('Instance_State')?['approverIds'])), not(contains(body('Instance_State')?['approverIds'], body('Instance_State')?['applicantId'])), equals(length(union(body('Instance_State')?['approverIds'],body('Instance_State')?['approverIds'])), length(body('Instance_State')?['approverIds'])))" @{} @{
                            Invalid_State = New-AuthAck 'TechnicalError' 'InvalidProtectedState'
                        } @{ Instance_State = @('Succeeded') }
                    }) @{ Missing_Target = New-AuthAck 'Forbidden' 'TargetNotAccessible' } @{ Find_Instance = @('Succeeded') }
                }) @{} @{ Read_Input = @('Succeeded') }
                Check_Participant = New-If "@equals(variables('Ack')?['code'],'Unprocessed')" @{
                    Participant = New-If "@or(equals(variables('Caller'), body('Instance_State')?['applicantId']), contains(body('Instance_State')?['approverIds'], variables('Caller')))" ([ordered]@{
                        Save_Snapshot = New-Set 'Snapshot' "@body('Instance_State')"
                        Reading_Context = New-Compose @{ readState = "@variables('Snapshot')"; readAt = '@utcNow()' } @{ Save_Snapshot = @('Succeeded') }
                        Save_Read_Time = New-Set 'ReadAt' "@outputs('Reading_Context')?['readAt']" @{ Reading_Context = @('Succeeded') }
                        Authorize_Target = New-Set 'AuthorizedTarget' $true @{ Save_Read_Time = @('Succeeded') }
                    }) @{ Forbidden_Target = New-AuthAck 'Forbidden' 'TargetNotAccessible' }
                } @{} @{ Read_Instance = @('Succeeded') }
            }
        }
        State_Query = New-If "@and(variables('AuthorizedTarget'),equals(variables('Ack')?['code'],'Unprocessed'),equals(variables('Request')?['decision'],'GetState'))" @{
            Return_State = New-Set 'Ack' @{ code = 'ReadAccepted'; replayed = $false; newlyApplied = $false; result = "@variables('Snapshot')" }
        } @{} @{ Process_Operation = @('Succeeded', 'Failed', 'TimedOut') }
        History_Query = New-If "@and(variables('AuthorizedTarget'),equals(variables('Ack')?['code'],'Unprocessed'),equals(variables('Request')?['decision'],'GetHistory'))" ([ordered]@{
            Get_History = New-Api 'ListRecords' @{
                entityName = 'p13_histories'; '$select' = 'p13_payload'
                '$filter' = "@concat('p13_instancekey eq ''', outputs('Canonical')?['instanceId'], '''')"
            }
            History_Complete = New-If "@empty(outputs('Get_History')?['body']?['@odata.nextLink'])" ([ordered]@{
                History_Items = @{
                    type = 'Select'
                    inputs = @{
                        from = "@outputs('Get_History')?['body/value']"
                        select = @{
                            stageId = "@json(item()?['p13_payload'])?['request']?['stageId']"
                            actorId = "@json(item()?['p13_payload'])?['request']?['actorId']"
                            decision = "@json(item()?['p13_payload'])?['request']?['decision']"
                            reason = "@json(item()?['p13_payload'])?['request']?['reason']"
                            receivedAt = "@json(item()?['p13_payload'])?['audit']?['receivedAt']"
                        }
                    }
                    runAfter = @{}
                }
                Return_History = New-Set 'Ack' @{ code = 'ReadAccepted'; replayed = $false; newlyApplied = $false; result = "@body('History_Items')" } @{ History_Items = @('Succeeded') }
            }) @{ History_Too_Large = New-AuthAck 'TechnicalError' 'HistoryPaginationRequired' } @{ Get_History = @('Succeeded') }
        }) @{} @{ State_Query = @('Succeeded', 'Failed', 'TimedOut') }
        Result_Query = New-If "@and(variables('AuthorizedTarget'),equals(variables('Ack')?['code'],'Unprocessed'),equals(variables('Request')?['decision'],'GetResult'))" ([ordered]@{
            Lookup_Query_Result = & $lookup @{}
            Query_Result_Found = New-If "@not(empty(outputs('Lookup_Query_Result')?['body/value']))" (
                New-AuthStoredResult 'Query' "@first(outputs('Lookup_Query_Result')?['body/value'])?['p13_payload']" -Query
            ) @{ Missing_Result = New-AuthAck 'Forbidden' 'ResultNotAccessible' } @{ Lookup_Query_Result = @('Succeeded') }
        }) @{} @{ History_Query = @('Succeeded', 'Failed', 'TimedOut') }
        Execute_Operation = New-If "@and(variables('AuthorizedTarget'),equals(variables('Ack')?['code'],'Unprocessed'),contains(createArray('Approve','Reject','Return','Resubmit'),variables('Request')?['decision']))" ([ordered]@{
            Lookup_Operation = & $lookup @{}
            Existing_Operation = New-If "@not(empty(outputs('Lookup_Operation')?['body/value']))" (
                New-AuthStoredResult 'Early' "@first(outputs('Lookup_Operation')?['body/value'])?['p13_payload']"
            ) @{ New_Operation = $newOperation } @{ Lookup_Operation = @('Succeeded') }
        }) @{} @{ Result_Query = @('Succeeded', 'Failed', 'TimedOut') }
        Resolve_Operation = New-If "@and(variables('NeedsResolution'), equals(variables('Ack')?['code'], 'Unprocessed'))" ([ordered]@{
            Find_Final = & $lookup @{}
            Final_Found = New-If "@not(empty(outputs('Find_Final')?['body/value']))" (
                New-AuthStoredResult 'Recovered' "@first(outputs('Find_Final')?['body/value'])?['p13_payload']"
            ) ([ordered]@{
                Prepare_Rejection = $prepareConflict
                Persist_Rejection = New-If "@and(equals(variables('Ack')?['code'], 'Unprocessed'), not(empty(variables('Rejection'))))" $persistConflict @{} @{ Prepare_Rejection = @('Succeeded') }
            }) @{ Find_Final = @('Succeeded') }
        }) @{} @{ Execute_Operation = @('Succeeded', 'Failed', 'TimedOut') }
        Normalize_Ack = New-Compose '@if(equals(variables(''Ack'')?[''code''], ''Unprocessed''), json(''{"code":"TechnicalError","reason":"UnhandledProbeFailure","replayed":false,"newlyApplied":false,"result":null}''), variables(''Ack''))' @{ Resolve_Operation = @('Succeeded', 'Failed', 'TimedOut', 'Skipped') }
        Envelope = New-Compose @{
            phase = 'Completed'; attemptId = "@toLower(triggerBody()?['p13_requestid'])"
            code = "@outputs('Normalize_Ack')?['code']"; reason = "@outputs('Normalize_Ack')?['reason']"
            replayed = "@outputs('Normalize_Ack')?['replayed']"; newlyApplied = "@outputs('Normalize_Ack')?['newlyApplied']"
            result = "@outputs('Normalize_Ack')?['result']"; readState = "@variables('Snapshot')"
            readAt = "@variables('ReadAt')"
            failure = "@variables('Failure')"; runId = "@workflow()?['run']?['name']"
            flowId = "@workflow()?['name']"; completedAt = '@utcNow()'
        } @{ Normalize_Ack = @('Succeeded') }
        Response_Allowed = New-If "@and(not(empty(variables('ResponseOwner'))), lessOrEquals(length(string(outputs('Envelope'))),100000))" ([ordered]@{
            Find_Response = New-Api 'ListRecords' @{
                entityName = 'p13_attemptresults'; '$select' = '_ownerid_value'
                '$filter' = "@concat('p13_attemptresultid eq ', triggerBody()?['p13_requestid'])"; '$top' = 1
            }
            Response_Exists = New-If "@not(empty(outputs('Find_Response')?['body/value']))" @{
                Response_Owner = New-If "@equals(first(outputs('Find_Response')?['body/value'])?['_ownerid_value'], variables('ResponseOwner'))" @{
                    Update_Response = New-Api 'UpdateOnlyRecord' @{
                        entityName = 'p13_attemptresults'; recordId = "@triggerBody()?['p13_requestid']"
                        'item/p13_payload' = "@string(outputs('Envelope'))"; 'item/p13_name' = 'Completed'
                    }
                } @{ Stop_Owner_Mismatch = @{ type = 'Terminate'; inputs = @{ runStatus = 'Failed'; runError = @{ code = 'ResponseOwnerMismatch'; message = 'Protected response belongs to another principal.' } }; runAfter = @{} } }
            } @{
                Create_Response = New-Api 'CreateRecord' @{
                    entityName = 'p13_attemptresults'; 'item/p13_attemptresultid' = "@triggerBody()?['p13_requestid']"
                    'item/ownerid@odata.bind' = "@concat('/systemusers(', variables('ResponseOwner'), ')')"
                    'item/p13_name' = 'Completed'; 'item/p13_payload' = "@string(outputs('Envelope'))"
                }
            } @{ Find_Response = @('Succeeded') }
        }) @{ Stop_Invalid_Response = @{ type = 'Terminate'; inputs = @{ runStatus = 'Failed'; runError = @{ code = 'InvalidProbeResponse'; message = 'No trustworthy response owner or response exceeds the dedicated column limit.' } }; runAfter = @{} } } @{ Envelope = @('Succeeded') }
        Report_Technical_Error = New-If "@equals(outputs('Envelope')?['code'],'TechnicalError')" @{
            Stop_With_Error = @{ type = 'Terminate'; inputs = @{ runStatus = 'Failed'; runError = @{ code = 'AuthorizationProbeError'; message = 'Technical failure recorded in the protected response.' } }; runAfter = @{} }
        } @{} @{ Response_Allowed = @('Succeeded') }
    }
    @{
        properties = @{
            connectionReferences = @{
                shared_commondataserviceforapps = @{
                    runtimeSource = 'embedded'; connection = @{ connectionReferenceLogicalName = 'p13_sharedcommondataserviceforapps_authorization' }
                    api = @{ name = 'shared_commondataserviceforapps' }
                }
            }
            definition = @{
                '$schema' = 'https://schema.management.azure.com/providers/Microsoft.Logic/schemas/2016-06-01/workflowdefinition.json#'
                contentVersion = '1.0.0.0'
                parameters = @{ '$connections' = @{ defaultValue = @{}; type = 'Object' }; '$authentication' = @{ defaultValue = @{}; type = 'SecureObject' } }
                triggers = @{
                    On_Request = @{
                        type = 'OpenApiConnectionWebhook'
                        inputs = @{
                            host = @{ connectionName = 'shared_commondataserviceforapps'; operationId = 'SubscribeWebhookTrigger'; apiId = '/providers/Microsoft.PowerApps/apis/shared_commondataserviceforapps' }
                            parameters = @{ 'subscriptionRequest/message' = 1; 'subscriptionRequest/entityname' = 'p13_request'; 'subscriptionRequest/scope' = 4; 'subscriptionRequest/filterexpression' = $RequestFilter }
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
