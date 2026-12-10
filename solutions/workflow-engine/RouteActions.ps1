. (Join-Path $PSScriptRoot 'RequestActions.ps1')

function New-EngineRouteActions {
    $failure = {
        param([string]$Code, [object]$After = @{})
        @{ type = 'SetVariable'; runAfter = $After; inputs = @{ name = 'Outcome'; value = @{ category = 920940003; code = $Code } } }
    }
    $reject = {
        param([string]$Code)
        @{ type = 'SetVariable'; runAfter = @{}; inputs = @{ name = 'Rejection'; value = @{ code = $Code } } }
    }
    $readBindings = New-EngineApiAction 'ListRecords' @{
        entityName = 'awe_routebindings'
        '$select' = 'awe_classification,_awe_routeversion_value'
        '$filter' = 'statecode eq 0'
    }
    $readVersion = New-EngineApiAction 'ListRecords' @{
        entityName = 'awe_routeversions'
        '$select' = 'awe_routeversionid,awe_routekey,awe_versionnumber,_awe_approver_value,statecode'
        '$filter' = "@concat('awe_routeversionid eq ',variables('SelectedBinding')?['versionId'])"
        '$top' = 1
    }
    $readApprover = New-EngineApiAction 'ListRecords' @{
        entityName = 'systemusers'
        '$select' = 'systemuserid,isdisabled,accessmode,applicationid'
        '$filter' = "@concat('systemuserid eq ',variables('SelectedVersion')?['approverId'])"
        '$top' = 1
    }
    $candidate = "first(outputs('Read_RouteVersion')?['body/value'])"
    $approver = "first(outputs('Read_RouteApprover')?['body/value'])"
    $versionIdValid = New-EngineGuidPredicate "variables('SelectedBinding')?['versionId']"
    $approverIdValid = New-EngineGuidPredicate "${candidate}?['_awe_approver_value']"
    $versionValid = "@and(equals(${candidate}?['statecode'],0),not(empty(trim(coalesce(${candidate}?['awe_routekey'],'')))),greaterOrEquals(coalesce(${candidate}?['awe_versionnumber'],0),1),$approverIdValid,not(equals(toLower(coalesce(${candidate}?['_awe_approver_value'],'')),variables('Caller'))))"
    $next = @{ Binding_Selection = @('Succeeded', 'Failed', 'TimedOut') }
    [ordered]@{
        Read_RouteBindings = $readBindings
        Binding_ReadFailed = & $failure 'RouteBindingLookupFailed' @{ Read_RouteBindings = @('Failed', 'TimedOut') }
        Binding_Selection = @{
            type = 'If'; runAfter = @{ Read_RouteBindings = @('Succeeded') }
            expression = "@empty(outputs('Read_RouteBindings')?['body']?['@odata.nextLink'])"
            actions = [ordered]@{
                Match_Bindings = @{
                    type = 'Query'; runAfter = @{}
                    inputs = @{
                        from = "@outputs('Read_RouteBindings')?['body/value']"
                        where = "@equals(toLower(trim(coalesce(item()?['awe_classification'],''))),variables('Canonical')?['classification'])"
                    }
                }
                Match_BindingsFailed = & $failure 'RouteBindingMatchFailed' @{ Match_Bindings = @('Failed', 'TimedOut') }
                Unique_Binding = @{
                    type = 'If'; runAfter = @{ Match_Bindings = @('Succeeded') }
                    expression = "@equals(length(body('Match_Bindings')),1)"
                    actions = @{
                        Save_Binding = @{
                            type = 'SetVariable'; runAfter = @{}
                            inputs = @{ name = 'SelectedBinding'; value = @{
                                versionId = "@toLower(coalesce(first(body('Match_Bindings'))?['_awe_routeversion_value'],''))"
                            } }
                        }
                    }
                    else = @{ actions = @{
                        Binding_Absent = @{
                            type = 'If'; runAfter = @{}
                            expression = "@empty(body('Match_Bindings'))"
                            actions = @{ Reject_NoRoute = & $reject 'NoRoute' }
                            else = @{ actions = @{ Reject_AmbiguousRoute = & $reject 'AmbiguousRoute' } }
                        }
                    } }
                }
            }
            else = @{ actions = @{ Binding_PageRequired = & $failure 'RouteBindingPaginationRequired' } }
        }
        Resolve_RouteVersion = @{
            type = 'If'; runAfter = $next
            expression = "@and(not(empty(variables('SelectedBinding'))),empty(variables('Rejection')),equals(variables('Outcome')?['code'],'Unprocessed'))"
            actions = @{
                Binding_HasVersion = @{
                    type = 'If'; runAfter = @{}; expression = "@$versionIdValid"
                    actions = [ordered]@{
                        Read_RouteVersion = $readVersion
                        Version_ReadFailed = & $failure 'RouteVersionLookupFailed' @{ Read_RouteVersion = @('Failed', 'TimedOut') }
                        Version_Found = @{
                            type = 'If'; runAfter = @{ Read_RouteVersion = @('Succeeded') }
                            expression = "@not(empty(outputs('Read_RouteVersion')?['body/value']))"
                            actions = @{
                                Version_Valid = @{
                                    type = 'If'; runAfter = @{}; expression = $versionValid
                                    actions = @{
                                        Save_Version = @{
                                            type = 'SetVariable'; runAfter = @{}
                                            inputs = @{ name = 'SelectedVersion'; value = @{
                                                id = "@toLower(${candidate}?['awe_routeversionid'])"
                                                approverId = "@toLower(${candidate}?['_awe_approver_value'])"
                                            } }
                                        }
                                    }
                                    else = @{ actions = @{ Reject_InvalidVersion = & $reject 'InvalidRoute' } }
                                }
                            }
                            else = @{ actions = @{ Reject_MissingVersion = & $reject 'InvalidRoute' } }
                        }
                    }
                    else = @{ actions = @{ Reject_BadVersionId = & $reject 'InvalidRoute' } }
                }
            }
            else = @{ actions = @{} }
        }
        Resolve_RouteApprover = @{
            type = 'If'; runAfter = @{ Resolve_RouteVersion = @('Succeeded', 'Failed', 'TimedOut') }
            expression = "@and(not(empty(variables('SelectedVersion'))),empty(variables('Rejection')),equals(variables('Outcome')?['code'],'Unprocessed'))"
            actions = [ordered]@{
                Read_RouteApprover = $readApprover
                Approver_ReadFailed = & $failure 'RouteApproverLookupFailed' @{ Read_RouteApprover = @('Failed', 'TimedOut') }
                Approver_Found = @{
                    type = 'If'; runAfter = @{ Read_RouteApprover = @('Succeeded') }
                    expression = "@not(empty(outputs('Read_RouteApprover')?['body/value']))"
                    actions = @{
                        Approver_Eligible = @{
                            type = 'If'; runAfter = @{}
                            expression = "@and(equals(${approver}?['isdisabled'],false),equals(${approver}?['accessmode'],0),empty(${approver}?['applicationid']))"
                            actions = @{
                                Mark_RouteReady = @{
                                    type = 'SetVariable'; runAfter = @{}
                                    inputs = @{ name = 'RouteReady'; value = $true }
                                }
                            }
                            else = @{ actions = @{ Reject_IneligibleApprover = & $reject 'InvalidRoute' } }
                        }
                    }
                    else = @{ actions = @{ Reject_MissingApprover = & $reject 'InvalidRoute' } }
                }
            }
            else = @{ actions = @{} }
        }
    }
}
