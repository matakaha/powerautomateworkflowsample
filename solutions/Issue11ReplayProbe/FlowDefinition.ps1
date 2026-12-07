$script:UuidSchema = @{ type = 'string'; format = 'uuid' }
$script:CanonicalSchema = @{
    type = 'object'
    required = @('operationId', 'accountId', 'stageId', 'expectedRevision', 'decision', 'reason')
    properties = @{
        operationId = $script:UuidSchema; accountId = $script:UuidSchema; stageId = $script:UuidSchema
        expectedRevision = @{ type = 'integer'; minimum = 0 }
        decision = @{ type = 'string'; enum = @('Approve', 'Reject') }
        reason = @{ type = 'string'; maxLength = 1000 }
    }
}
$script:PayloadSchema = @{
    type = 'object'; required = @('phase', 'request', 'result')
    properties = @{
        phase = @{ type = 'string'; enum = @('Final') }
        request = $script:CanonicalSchema
        result = @{
            type = 'object'
            required = @('code', 'applied', 'operationId', 'accountId', 'requestedStageId', 'stageId', 'revision', 'status', 'historyId')
            properties = @{
                code = @{ type = 'string'; enum = @('Accepted', 'Conflict') }
                applied = @{ type = 'boolean' }
                operationId = $script:UuidSchema; accountId = $script:UuidSchema
                requestedStageId = $script:UuidSchema; stageId = $script:UuidSchema
                revision = @{ type = 'integer'; minimum = 0 }
                status = @{ type = 'string'; enum = @('Pending', 'Approved', 'Rejected') }
                historyId = @{ type = @('string', 'null') }
            }
        }
    }
}

function New-Api {
    param([string]$Operation, [object]$Parameters, [object]$After = @{})
    [ordered]@{
        type = 'OpenApiConnection'
        inputs = @{
            host = @{ connectionName = 'shared_commondataserviceforapps'; operationId = $Operation; apiId = '/providers/Microsoft.PowerApps/apis/shared_commondataserviceforapps' }
            parameters = $Parameters
            authentication = '@parameters(''$authentication'')'
        }
        runAfter = $After
    }
}

function New-Compose {
    param([object]$Value, [object]$After = @{})
    @{ type = 'Compose'; inputs = $Value; runAfter = $After }
}

function New-Set {
    param([string]$Name, [object]$Value, [object]$After = @{})
    @{ type = 'SetVariable'; inputs = @{ name = $Name; value = $Value }; runAfter = $After }
}

function New-If {
    param([object]$Expression, [object]$Actions, [object]$Else = @{}, [object]$After = @{})
    @{ type = 'If'; expression = $Expression; actions = $Actions; else = @{ actions = $Else }; runAfter = $After }
}

function New-Lookup {
    param([object]$After = @{})
    New-Api 'ListRecords' @{
        entityName = 'p11_operationresults'
        '$select' = 'p11_payload'
        '$filter' = '@concat(''p11_operationresultid eq '', outputs(''Canonical'')?[''operationId''])'
        '$top' = 1
    } $After
}

function New-Technical {
    param([string]$Reason, [object]$After = @{})
    New-Set 'Ack' @{ code = 'TechnicalError'; reason = $Reason; replayed = $false; newlyApplied = $false; result = $null } $After
}

function New-ResolveStored {
    param([string]$Prefix, [string]$PayloadExpression)
    $payload = "body('${Prefix}_Payload')"
    $matches = @()
    foreach ($field in @('operationId', 'accountId', 'stageId', 'expectedRevision', 'decision', 'reason')) {
        $matches += @{ equals = @("@${payload}?['request']?['$field']", "@outputs('Canonical')?['$field']") }
    }
    $integrity = @{ and = @(
        @{ equals = @("@${payload}?['request']?['operationId']", "@outputs('Canonical')?['operationId']") },
        @{ equals = @("@${payload}?['result']?['operationId']", "@outputs('Canonical')?['operationId']") },
        @{ equals = @("@${payload}?['result']?['accountId']", "@${payload}?['request']?['accountId']") },
        @{ equals = @("@${payload}?['result']?['requestedStageId']", "@${payload}?['request']?['stageId']") },
        @{ or = @(
            @{ and = @(
                @{ equals = @("@${payload}?['result']?['code']", 'Accepted') },
                @{ equals = @("@${payload}?['result']?['applied']", $true) },
                @{ equals = @("@${payload}?['result']?['historyId']", "@${payload}?['request']?['stageId']") },
                @{ equals = @("@${payload}?['result']?['revision']", "@add(${payload}?['request']?['expectedRevision'], 1)") }
            ) },
            @{ and = @(
                @{ equals = @("@${payload}?['result']?['code']", 'Conflict') },
                @{ equals = @("@${payload}?['result']?['applied']", $false) },
                @{ equals = @("@${payload}?['result']?['historyId']", $null) }
            ) }
        ) }
    ) }
    [ordered]@{
        "${Prefix}_Payload" = @{
            type = 'ParseJson'; inputs = @{ content = $PayloadExpression; schema = $script:PayloadSchema }; runAfter = @{}
        }
        "${Prefix}_Integrity" = New-If $integrity @{
            "${Prefix}_Same_Request" = New-If @{ and = $matches } @{
                "${Prefix}_Replay" = New-Set 'Ack' @{
                    code = "@${payload}?['result']?['code']"; replayed = $true; newlyApplied = $false; result = "@${payload}?['result']"
                }
            } @{
                "${Prefix}_Mismatch" = New-Set 'Ack' @{
                    code = 'ContentMismatch'; replayed = $false; newlyApplied = $false
                    result = @{ code = 'ContentMismatch'; applied = $false; operationId = "@outputs('Canonical')?['operationId']" }
                }
            }
        } @{
            "${Prefix}_Invalid_Result" = New-Technical 'InvalidStoredResult'
        } @{ "${Prefix}_Payload" = @('Succeeded') }
    }
}

function New-FlowDefinition {
    param([string]$RequestFilter)
    $canonical = [ordered]@{
        operationId = "@toLower(body('Parse_Request')?['operationId'])"
        accountId = "@toLower(body('Parse_Request')?['accountId'])"
        stageId = "@toLower(body('Parse_Request')?['stageId'])"
        expectedRevision = "@body('Parse_Request')?['expectedRevision']"
        decision = "@body('Parse_Request')?['decision']"
        reason = "@coalesce(body('Parse_Request')?['reason'], '')"
    }
    $createFinalParameters = @{
        entityName = 'p11_operationresults'
        'item/p11_operationresultid' = "@outputs('Canonical')?['operationId']"
        'item/p11_name' = "@concat('Operation ', outputs('Canonical')?['operationId'])"
        'item/p11_payload' = "@string(outputs('Accepted_Payload'))"
    }
    $businessResult = [ordered]@{
        code = 'Accepted'; applied = $true
        operationId = "@outputs('Canonical')?['operationId']"; accountId = "@outputs('Canonical')?['accountId']"
        requestedStageId = "@outputs('Canonical')?['stageId']"
        stageId = "@outputs('New_State')?['stageId']"; revision = "@outputs('New_State')?['revision']"
        status = "@outputs('New_State')?['status']"; historyId = "@outputs('Canonical')?['stageId']"
    }
    $snapshotRejection = [ordered]@{
        code = 'Conflict'; applied = $false; reason = 'StaleStageOrRevision'
        operationId = "@outputs('Canonical')?['operationId']"; accountId = "@outputs('Canonical')?['accountId']"
        requestedStageId = "@outputs('Canonical')?['stageId']"
        stageId = "@variables('Snapshot')?['stageId']"; revision = "@variables('Snapshot')?['revision']"
        status = "@variables('Snapshot')?['status']"; historyId = $null
    }
    $guardRejection = [ordered]@{
        code = 'Conflict'; applied = $false; reason = 'StageAlreadyCommitted'
        operationId = "@outputs('Canonical')?['operationId']"; accountId = "@outputs('Canonical')?['accountId']"
        requestedStageId = "@outputs('Canonical')?['stageId']"
        stageId = "@body('Guard_Payload')?['result']?['stageId']"; revision = "@body('Guard_Payload')?['result']?['revision']"
        status = "@body('Guard_Payload')?['result']?['status']"; historyId = $null
    }
    $prepareRejection = New-If "@empty(variables('Rejection'))" ([ordered]@{
        Find_Guard = New-Api 'ListRecords' @{
            entityName = 'contacts'; '$select' = 'description,_parentcustomerid_value'
            '$filter' = "@concat('contactid eq ', outputs('Canonical')?['stageId'])"; '$top' = 1
        }
        Guard_Found = New-If "@not(empty(outputs('Find_Guard')?['body/value']))" @{
            Guard_Payload = @{ type = 'ParseJson'; inputs = @{ content = "@first(outputs('Find_Guard')?['body/value'])?['description']"; schema = $script:PayloadSchema }; runAfter = @{} }
            Guard_Owned = New-If @{ equals = @("@first(outputs('Find_Guard')?['body/value'])?['_parentcustomerid_value']", "@outputs('Canonical')?['accountId']") } @{
                Guard_Same_Operation = New-If @{ equals = @("@body('Guard_Payload')?['request']?['operationId']", "@outputs('Canonical')?['operationId']") } @{
                    Await_Final = New-Set 'Ack' @{ code = 'Processing'; reason = 'AwaitingFinalResult'; replayed = $false; newlyApplied = $false; result = $null }
                } @{
                    Reject_Other_Operation = New-Set 'Rejection' $guardRejection
                }
            } @{
                Invalid_Guard = New-Technical 'StageIdentityMismatch'
            } @{ Guard_Payload = @('Succeeded') }
        } @{
            No_Guard = New-Technical 'ChangesetFailureWithoutFinalResult'
        } @{ Find_Guard = @('Succeeded') }
    })
    $persistRejection = New-If @{ and = @(
        @{ equals = @("@variables('Ack')?['code']", 'Unprocessed') },
        @{ equals = @("@empty(variables('Rejection'))", $false) }
    ) } ([ordered]@{
        Rejected_Payload = New-Compose @{
            phase = 'Final'; request = "@outputs('Canonical')"; result = "@variables('Rejection')"; audit = "@outputs('Context')"
        }
        Create_Rejection = New-Api 'CreateRecord' @{
            entityName = 'p11_operationresults'
            'item/p11_operationresultid' = "@outputs('Canonical')?['operationId']"
            'item/p11_name' = "@concat('Operation ', outputs('Canonical')?['operationId'])"
            'item/p11_payload' = "@string(outputs('Rejected_Payload'))"
        } @{ Rejected_Payload = @('Succeeded') }
        Set_Rejected = New-Set 'Ack' @{ code = 'Conflict'; replayed = $false; newlyApplied = $false; result = "@variables('Rejection')" } @{ Create_Rejection = @('Succeeded') }
        Rejection_Duplicate = New-If @{ and = @(
            @{ equals = @("@actions('Create_Rejection')?['outputs']?['body']?['error']?['code']", '0x80040237') },
            @{ or = @(
                @{ equals = @("@actions('Create_Rejection')?['outputs']?['statusCode']", 409) },
                @{ equals = @("@actions('Create_Rejection')?['outputs']?['statusCode']", 412) }
            ) }
        ) } ([ordered]@{
            Lookup_Racing_Result = New-Lookup
            Racing_Result_Found = New-If "@not(empty(outputs('Lookup_Racing_Result')?['body/value']))" (
                New-ResolveStored 'Racing' "@first(outputs('Lookup_Racing_Result')?['body/value'])?['p11_payload']"
            ) @{
                Racing_Result_Pending = New-Set 'Ack' @{ code = 'Processing'; reason = 'AwaitingFinalResult'; replayed = $false; newlyApplied = $false; result = $null }
            } @{ Lookup_Racing_Result = @('Succeeded') }
        }) @{
            Rejection_Write_Error = New-Technical 'FinalRejectionPersistenceFailure'
        } @{ Create_Rejection = @('Failed', 'TimedOut') }
    }) @{} @{ Prepare_Rejection = @('Succeeded') }
    $peer = @{
        type = 'Until'; expression = "@equals(outputs('Peer_Ready'), true)"
        limit = @{ count = 60; timeout = 'PT2M' }
        actions = [ordered]@{
            Peer_Record = New-Api 'ListRecords' @{
                entityName = 'contacts'; '$select' = 'description'
                '$filter' = "@concat('contactid eq ', body('Parse_Request')?['peerAttemptId'])"; '$top' = 1
            }
            Peer_Ready = New-Compose "@if(empty(outputs('Peer_Record')?['body/value']), false, if(contains(json(first(outputs('Peer_Record')?['body/value'])?['description']), 'readState'), and(equals(json(first(outputs('Peer_Record')?['body/value'])?['description'])?['canonical']?['accountId'], outputs('Canonical')?['accountId']), equals(json(first(outputs('Peer_Record')?['body/value'])?['description'])?['canonical']?['stageId'], outputs('Canonical')?['stageId']), equals(json(first(outputs('Peer_Record')?['body/value'])?['description'])?['readState']?['revision'], outputs('Canonical')?['expectedRevision']), equals(json(first(outputs('Peer_Record')?['body/value'])?['description'])?['readState']?['status'], 'Pending')), false))" @{ Peer_Record = @('Succeeded') }
            Pause_Peer = @{ type = 'Wait'; inputs = @{ interval = @{ count = 2; unit = 'Second' } }; runAfter = @{ Peer_Ready = @('Succeeded') } }
        }
        runAfter = @{}
    }
    $commit = [ordered]@{
        type = 'Changeset'; kind = 'ODataOpenApiConnection'
        inputs = @{
            host = @{ connectionName = 'shared_commondataserviceforapps'; operationId = 'ExecuteChangeset'; apiId = '/providers/Microsoft.PowerApps/apis/shared_commondataserviceforapps' }
            authentication = '@parameters(''$authentication'')'
        }
        actions = [ordered]@{
            Update_State = New-Api 'UpdateOnlyRecord' @{
                entityName = 'accounts'; recordId = "@outputs('Canonical')?['accountId']"
                'item/description' = "@string(outputs('New_State'))"
            }
            Create_History = New-Api 'CreateRecord' @{
                entityName = 'contacts'; 'item/contactid' = "@outputs('Canonical')?['stageId']"
                'item/lastname' = 'Issue11-Commit'
                'item/parentcustomerid_account@odata.bind' = "@concat('/accounts(', variables('Snapshot')?['historyParentId'], ')')"
                'item/description' = "@string(outputs('Accepted_Payload'))"
            }
            Create_Final = New-Api 'CreateRecord' $createFinalParameters
        }
        runAfter = @{ Enable_Resolution = @('Succeeded') }
    }
    $apply = [ordered]@{
        New_State = New-Compose @{
            stageId = "@if(and(equals(outputs('Canonical')?['decision'], 'Approve'), not(empty(variables('Snapshot')?['nextStageId']))), variables('Snapshot')?['nextStageId'], outputs('Canonical')?['stageId'])"
            nextStageId = $null; historyParentId = "@variables('Snapshot')?['historyParentId']"
            revision = "@add(outputs('Canonical')?['expectedRevision'], 1)"
            status = "@if(equals(outputs('Canonical')?['decision'], 'Approve'), if(empty(variables('Snapshot')?['nextStageId']), 'Approved', 'Pending'), 'Rejected')"
            operationId = "@outputs('Canonical')?['operationId']"
        }
        New_Result = New-Compose $businessResult @{ New_State = @('Succeeded') }
        Accepted_Payload = New-Compose @{ phase = 'Final'; request = "@outputs('Canonical')"; result = "@outputs('New_Result')"; audit = "@outputs('Context')" } @{ New_Result = @('Succeeded') }
        Mark_Reading = New-Api 'UpdateOnlyRecord' @{
            entityName = 'contacts'; recordId = "@triggerOutputs()?['body/contactid']"
            'item/description' = '@string(union(outputs(''Context''), json(''{"code":"Reading"}''), outputs(''Reading_Context'')))'
        } @{ Accepted_Payload = @('Succeeded') }
        Synchronize = New-If @{ equals = @("@body('Parse_Request')?['synchronize']", $true) } @{ Race_Window = $peer } @{} @{ Mark_Reading = @('Succeeded') }
        Enable_Resolution = New-Set 'NeedsResolution' $true @{ Synchronize = @('Succeeded') }
        Apply_Operation = $commit
        Set_Applied = New-Set 'Ack' @{ code = 'Accepted'; replayed = $false; newlyApplied = $true; result = "@outputs('New_Result')" } @{ Apply_Operation = @('Succeeded') }
        Failure_Details = New-Compose @{
            stateCode = "@actions('Update_State')?['outputs']?['body']?['error']?['code']"
            historyCode = "@actions('Create_History')?['outputs']?['body']?['error']?['code']"
            resultCode = "@actions('Create_Final')?['outputs']?['body']?['error']?['code']"
            stateStatus = "@actions('Update_State')?['outputs']?['statusCode']"
            historyStatus = "@actions('Create_History')?['outputs']?['statusCode']"
            resultStatus = "@actions('Create_Final')?['outputs']?['statusCode']"
        } @{ Apply_Operation = @('Failed', 'TimedOut') }
        Save_Failure = New-Set 'Failure' "@outputs('Failure_Details')" @{ Failure_Details = @('Succeeded') }
        Resolve_Failed_Apply = New-Set 'NeedsResolution' $true @{ Save_Failure = @('Succeeded') }
    }
    $requestSchema = @{
        type = 'object'; additionalProperties = $false
        required = @('attemptId', 'operationId', 'accountId', 'stageId', 'expectedRevision', 'decision', 'synchronize', 'peerAttemptId')
        properties = @{
            attemptId = $script:UuidSchema; operationId = $script:UuidSchema; accountId = $script:UuidSchema; stageId = $script:UuidSchema; peerAttemptId = $script:UuidSchema
            expectedRevision = @{ type = 'integer'; minimum = 0 }
            decision = @{ type = 'string'; enum = @('Approve', 'Reject') }
            reason = @{ type = @('string', 'null'); maxLength = 1000 }
            synchronize = @{ type = 'boolean' }
            sentAt = @{ type = 'string' }
        }
    }
    $process = [ordered]@{
        Find_Operation = New-Lookup
        Operation_Found = New-If "@not(empty(outputs('Find_Operation')?['body/value']))" (
            New-ResolveStored 'Early' "@first(outputs('Find_Operation')?['body/value'])?['p11_payload']"
        ) ([ordered]@{
            Get_Stage = New-Api 'GetItem' @{ entityName = 'accounts'; recordId = "@outputs('Canonical')?['accountId']"; '$select' = 'name,description' }
            Owned_Stage = New-If @{ startsWith = @("@outputs('Get_Stage')?['body/name']", 'Issue11-CSP-') } ([ordered]@{
                Read_Snapshot = New-Compose "@json(outputs('Get_Stage')?['body/description'])"
                Save_Snapshot = New-Set 'Snapshot' "@outputs('Read_Snapshot')" @{ Read_Snapshot = @('Succeeded') }
                Save_Read_Time = New-Set 'ReadAt' "@utcNow()" @{ Save_Snapshot = @('Succeeded') }
                Reading_Context = New-Compose @{ canonical = @{ accountId = "@outputs('Canonical')?['accountId']"; stageId = "@outputs('Canonical')?['stageId']" }; readState = "@variables('Snapshot')"; readAt = "@variables('ReadAt')" } @{ Save_Read_Time = @('Succeeded') }
                Current_Stage = New-If @{ and = @(
                    @{ equals = @("@variables('Snapshot')?['stageId']", "@outputs('Canonical')?['stageId']") },
                    @{ equals = @("@variables('Snapshot')?['revision']", "@outputs('Canonical')?['expectedRevision']") },
                    @{ equals = @("@variables('Snapshot')?['status']", 'Pending') }
                ) } $apply ([ordered]@{
                    Reject_Stale = New-Set 'Rejection' $snapshotRejection
                    Resolve_Stale = New-Set 'NeedsResolution' $true @{ Reject_Stale = @('Succeeded') }
                }) @{ Reading_Context = @('Succeeded') }
            }) @{ Wrong_Probe_Target = New-Technical 'InvalidProbeTarget' } @{ Get_Stage = @('Succeeded') }
        }) @{ Find_Operation = @('Succeeded') }
    }
    $actions = [ordered]@{
        Parse_Request = @{ type = 'ParseJson'; inputs = @{ content = "@triggerOutputs()?['body/description']"; schema = $requestSchema }; runAfter = @{} }
        Canonical = New-Compose $canonical @{ Parse_Request = @('Succeeded') }
        Context = New-Compose @{
            attemptId = "@toLower(body('Parse_Request')?['attemptId'])"; operationId = "@outputs('Canonical')?['operationId']"
            runId = "@workflow()?['run']?['name']"; flowId = "@workflow()?['name']"; receivedAt = "@utcNow()"
        } @{ Canonical = @('Succeeded') }
        Initialize_Result = @{
            type = 'InitializeVariable'
            inputs = @{ variables = @(
                @{ name = 'Ack'; type = 'object'; value = @{ code = 'Unprocessed' } },
                @{ name = 'NeedsResolution'; type = 'boolean'; value = $false },
                @{ name = 'Snapshot'; type = 'object'; value = @{} },
                @{ name = 'ReadAt'; type = 'string'; value = '' },
                @{ name = 'Rejection'; type = 'object'; value = @{} },
                @{ name = 'Failure'; type = 'object'; value = @{} }
            ) }
            runAfter = @{ Context = @('Succeeded') }
        }
        Process_Operation = @{ type = 'Scope'; actions = $process; runAfter = @{ Initialize_Result = @('Succeeded') } }
        Resolve_Operation = New-If @{ and = @(
            @{ equals = @("@variables('NeedsResolution')", $true) },
            @{ equals = @("@variables('Ack')?['code']", 'Unprocessed') }
        ) } ([ordered]@{
            Find_Final = New-Lookup
            Final_Found = New-If "@not(empty(outputs('Find_Final')?['body/value']))" (
                New-ResolveStored 'Final' "@first(outputs('Find_Final')?['body/value'])?['p11_payload']"
            ) ([ordered]@{ Prepare_Rejection = $prepareRejection; Persist_Rejection = $persistRejection }) @{ Find_Final = @('Succeeded') }
        }) @{} @{ Process_Operation = @('Succeeded', 'Failed', 'TimedOut') }
        Normalize_Ack = New-Compose '@if(equals(variables(''Ack'')?[''code''], ''Unprocessed''), json(''{"code":"TechnicalError","reason":"UnhandledProbeFailure","replayed":false,"newlyApplied":false,"result":null}''), variables(''Ack''))' @{ Resolve_Operation = @('Succeeded', 'Failed', 'TimedOut', 'Skipped') }
        Envelope = New-Compose @{
            attemptId = "@outputs('Context')?['attemptId']"; operationId = "@outputs('Canonical')?['operationId']"
            canonical = @{ accountId = "@outputs('Canonical')?['accountId']"; stageId = "@outputs('Canonical')?['stageId']" }
            readState = "@variables('Snapshot')"; readAt = "@variables('ReadAt')"
            runId = "@outputs('Context')?['runId']"; flowId = "@outputs('Context')?['flowId']"; completedAt = "@utcNow()"
            code = "@outputs('Normalize_Ack')?['code']"; reason = "@outputs('Normalize_Ack')?['reason']"
            replayed = "@outputs('Normalize_Ack')?['replayed']"; newlyApplied = "@outputs('Normalize_Ack')?['newlyApplied']"
            result = "@outputs('Normalize_Ack')?['result']"; failure = "@variables('Failure')"
        } @{ Normalize_Ack = @('Succeeded') }
        Check_Response_Size = New-If @{ greater = @("@length(string(outputs('Envelope')))", 2000) } @{
            Stop_Oversized_Response = @{
                type = 'Terminate'; inputs = @{ runStatus = 'Failed'; runError = @{ code = 'ProbeResponseTooLarge'; message = 'Response exceeds the existing Contact description limit; no shared column metadata was changed.' } }; runAfter = @{}
            }
        } @{} @{ Envelope = @('Succeeded') }
        Write_Response = New-Api 'UpdateOnlyRecord' @{ entityName = 'contacts'; recordId = "@triggerOutputs()?['body/contactid']"; 'item/description' = "@string(outputs('Envelope'))" } @{ Check_Response_Size = @('Succeeded') }
        Report_Technical_Error = New-If @{ equals = @("@outputs('Envelope')?['code']", 'TechnicalError') } @{
            Stop_With_Error = @{ type = 'Terminate'; inputs = @{ runStatus = 'Failed'; runError = @{ code = 'ReplayProbeError'; message = "@string(outputs('Envelope'))" } }; runAfter = @{} }
        } @{} @{ Write_Response = @('Succeeded') }
    }
    @{
        properties = @{
            connectionReferences = @{
                shared_commondataserviceforapps = @{
                    runtimeSource = 'embedded'; connection = @{ connectionReferenceLogicalName = 'p11_sharedcommondataserviceforapps_replay' }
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
                            parameters = @{ 'subscriptionRequest/message' = 1; 'subscriptionRequest/entityname' = 'contact'; 'subscriptionRequest/scope' = 4; 'subscriptionRequest/filterexpression' = $RequestFilter }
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
