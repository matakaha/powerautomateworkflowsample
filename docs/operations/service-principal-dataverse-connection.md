# Dataverseサービスプリンシパル接続の準備と検証

## 目的と範囲

承認ワークフローエンジンのフロー実行主体として、Entraサービスプリンシパルに対応するDataverseアプリケーションユーザーとDataverseコネクタ接続を準備する手順である。GitHub ActionsのOIDCデプロイ主体とは分離する。ここでは接続参照の割当までを扱い、フロー有効化、テスト要求の作成、承認実行は別の明示承認を得てから行う。

Microsoft Dataverseコネクタのサービスプリンシパル接続は、Microsoftの現行手順ではクラウドフローデザイナーから作成する。PAC CLIには接続一覧コマンドはあるが、コネクタ接続を作成するコマンドは確認できていない。この制約を隠さず、Entraアプリ、Dataverseアプリユーザー、接続参照の準備・検証を可能な範囲でコマンド化する。

この手順は対象環境やアプリの作成・変更を自動承認しない。Entra資格情報の発行、アプリユーザー／ロール割当、接続参照のImport、有効化、実データ変更の前に、対象と操作を確認し、必要な明示承認を得る。

## IDと権限の分離

- GitHub ActionsのOIDCデプロイ主体、フローの所有者、Dataverseコネクタの実行主体、申請者・承認者を別の役割として扱う。
- 実行用アプリには、実行に必要なDataverseアプリユーザー権限だけを与える。System Administratorやデプロイ用の広い権限を流用しない。
- GitHub Actions用アプリを実行用接続に流用しない。デプロイ主体と実行時接続の権限が累積するためである。
- 接続はサービスプリンシパル認証で作成する。GitHub ActionsのOIDC/Federated Credentialがあるだけでは、Dataverseコネクタ接続の代わりにならない。
- クライアントシークレットは一度だけ表示される資格情報として扱う。ソース、ログ、Issue、PR、チャット、設定JSONに保存しない。

Dataverseの行変更トリガーでは、[公式前提条件](https://learn.microsoft.com/en-us/power-automate/dataverse/create-update-delete-trigger#prerequisites)としてフロー作成者にCallback Registrationのユーザーレベルの作成・読取・書込・削除権限が必要となる。フロー所有者と接続の実行主体を混同せず、各主体の実効権限を確認する。開発環境では、実行主体へのBasic読取付与後も他者所有の登録レコードへのアクセスが拒否され、エラーが事業部レベルを示した。Local読取のImport後には作成権限の不足が報告されたため、Basic作成の候補をImportし、実効権限の読み戻しでBasicを確認した。その後の有効化で書込権限の不足が報告されたため、Basic書込の候補をImportし、実効権限の読み戻しでBasicを確認した。その後、この構成で合成Start・承認・再送が動作したが、すべてのCallback Registrationへのアクセスや最小権限を証明するものではない。またLocal読取を持つ直接割当ロールと、`RetrieveUserPrivileges`が返すGlobalの不一致は未解決であり、実効範囲を確認する必要がある。Callback Registrationには接続先に関する機密情報が含まれ得るため、URLをログや手順書に出力しない。

## 0. 事前確認

PowerShellとAzure CLI、Power Platform CLIを使う。`pac admin list`またはPower Platform管理センターで対象環境の環境IDを確認し、以降のPACコマンドには必ず明示する。Dataverseの組織IDなど別のIDと取り違えない。

```powershell
$environmentId = Read-Host '対象Dataverse環境のID (GUID)'
$appName = Read-Host '実行用Entraアプリの表示名'

az account show --query '{tenantId:tenantId,user:user.name}' --output table
pac auth list
pac admin list
pac admin list-roles --environment $environmentId
pac connection list --environment $environmentId
```

Entraのサインイン先テナント、PACの対象環境ID、環境名を照合する。ロール一覧に`Approval Workflow Engine Execution`があることを確認する。別の環境や別のアプリを指している場合は停止する。

### 既存アプリの確認

初回作成の前に、同名アプリとサービスプリンシパル、資格情報メタデータを確認する。複数一致または意図しないアプリの場合は作成・変更せず、管理者に確認する。

```powershell
$apps = @(az ad app list --display-name $appName --query '[].{displayName:displayName,appId:appId,id:id}' --output json | ConvertFrom-Json)
if ($LASTEXITCODE -ne 0) { throw 'Entraアプリ一覧を取得できませんでした。' }
$apps | Format-Table
```

対象アプリを確認してから、その`appId`を入力する。アプリケーションIDは秘密情報ではないが、環境設定ファイルには記録しない。

```powershell
$appId = Read-Host '確認済みのアプリケーションID (appId)'
az ad sp show --id $appId --query '{appId:appId,displayName:displayName,id:id}' --output json
az ad app credential list --id $appId --query '[].{keyId:keyId,displayName:displayName,endDateTime:endDateTime}' --output table
```

`credential list`は資格情報のメタデータだけを表示し、シークレットの値は取得できない。資格情報の値が不明なものは利用しない。既存のシークレットを置き換える場合、先に新しい資格情報を追加・検証し、対象の`keyId`を確認してから古い資格情報を削除する。

```powershell
az ad app credential delete --id $appId --key-id '<確認済みの古いkeyId>'
```

`pac admin create-service-principal`は読取専用コマンドではない。アプリや資格情報の作成を開始し、現在選択中のDataverse組織にも依存するため、この段階的手順では使わない。Entra作成とDataverse登録を別コマンドに分け、対象を明示する。

## 1. Entraアプリとサービスプリンシパル

対象アプリがないことを確認し、作成の明示承認を得てから実行する。既存アプリがあれば重複作成しない。

```powershell
$app = az ad app create --display-name $appName --sign-in-audience AzureADMyOrg --output json | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or -not $app.appId) { throw 'Entraアプリを作成できませんでした。' }
$appId = $app.appId
az ad sp create --id $appId --output json
if ($LASTEXITCODE -ne 0) { throw 'サービスプリンシパルを作成できませんでした。' }
```

作成後に`az ad app list`と`az ad sp show`を再実行し、表示名・アプリIDが一致することを確認する。

## 2. Dataverse接続用クライアントシークレット

Dataverseコネクタのサービスプリンシパル接続は、アプリID・クライアントシークレット・テナントIDを使用する。シークレットを新規作成する場合は、ローカルの安全な端末で次を実行し、出力値を直ちに組織の承認済みシークレット保管先へ保管する。コマンド出力をログやファイルへリダイレクトしない。

```powershell
az ad app credential reset --id $appId --append --display-name 'dataverse-connector' --years 1 --output json
```

このコマンドの出力にはシークレットが含まれる。`--append`を付けないと既存資格情報を置き換えるため、既存アプリでは特に注意する。値を安全に保管できなかった場合、その資格情報は使わず、対象`keyId`を確認して削除し、新しいものを発行する。

## 3. Dataverseアプリユーザーと最小ロール

`pac admin assign-user`は対象環境を明示し、アプリIDをアプリケーションユーザーとして登録し、実行ロールを割り当てる。これは環境変更なので、実行前に対象環境とロールを再確認する。

```powershell
$executionRole = 'Approval Workflow Engine Execution'
pac admin assign-user --environment $environmentId --user $appId --role $executionRole --application-user
if ($LASTEXITCODE -ne 0) { throw 'Dataverseアプリユーザーまたはロールを設定できませんでした。' }
```

PACでアプリユーザーを再取得する。結果が1件で、`applicationid`が対象アプリと一致することを確認する。

```powershell
$userFetch = "<fetch><entity name='systemuser'><attribute name='systemuserid'/><attribute name='fullname'/><attribute name='applicationid'/><filter><condition attribute='applicationid' operator='eq' value='$appId'/></filter></entity></fetch>"
pac org fetch --environment $environmentId --xml $userFetch
if ($LASTEXITCODE -ne 0) { throw 'Dataverseアプリユーザーを検証できませんでした。' }
```

Power Platform管理センターの**環境 > 設定 > ユーザー + アクセス許可 > アプリケーション ユーザー**でも、対象ユーザーと`Approval Workflow Engine Execution`ロールを確認する。ロール一覧に存在することだけでは割当済みの証明にならない。追加の既存ロールも確認し、過剰な権限があれば接続作成へ進まない。

## 4. Dataverseサービスプリンシパル接続

この接続作成はPAC CLIではなく、Microsoftが案内するクラウドフローデザイナー経由で行う。

1. 対象環境のクラウドフローデザイナーを開き、Dataverseアクションの接続追加を選ぶ。
2. **Add new connection**から**Connect with service principal**を選ぶ（ユーザーとしてのサインインを選ばない）。
3. 接続名、アプリケーションID、保管したクライアントシークレット、テナントIDを入力する。
4. 接続状態がConnectedになることを確認する。エンジンフローのアクション変更を保存したり、フローを有効化したりしない。

接続一覧はPACで確認できる。Power Automateの**接続 > 接続の詳細**でも対象を特定し、サービスプリンシパル認証で作成した接続であることを確認する。接続の所有者とDataverseへの認証主体は別の場合があるため、所有者の表示だけで認証主体を判断しない。ユーザー認証の管理者個人接続を代用しない。

```powershell
pac connection list --environment $environmentId
```

Microsoft DataverseコネクタはPremiumであり、接続作成の成功だけではフローの実行権限、ライセンス、要求容量を証明しない。テナントのライセンス・ポリシーを別途確認する。

## 5. ソリューション接続参照の割当

リポジトリルートで実行する。ソースからパッケージを生成し、対象環境へ提示する前にハッシュを記録する。Packし直すと内容が同じでもZIPのハッシュが変わる場合があるため、Importする実ファイルのハッシュを確認し直す。過去のハッシュとの不一致だけでは内容差の有無を判定できない。

```powershell
pwsh -NoProfile -File .\solutions\workflow-engine\Build-WorkflowEngine.ps1
if ($LASTEXITCODE -ne 0) { throw 'ソリューションのBuildに失敗しました。' }
$solutionZip = Join-Path $PWD 'solutions\workflow-engine\bin\ApprovalWorkflowEngine.zip'
Get-FileHash -LiteralPath $solutionZip -Algorithm SHA256
```

接続参照の割当はソリューションImportで行う。設定JSONは環境固有の接続IDを含むため、リポジトリに追加せず、ローカル一時ディレクトリに置く。接続IDは`pac connection list`で対象環境のDataverse接続と照合する。

```powershell
$settingsFile = Join-Path $env:TEMP ('workflow-engine-' + [guid]::NewGuid().ToString() + '.json')
$connectionReferenceName = 'awe_sharedcommondataserviceforapps_engine'
$connectionId = Read-Host '確認済みサービスプリンシパル接続のId'

pac solution create-settings --solution-zip $solutionZip --settings-file $settingsFile
if ($LASTEXITCODE -ne 0) { throw '接続参照設定ファイルを生成できませんでした。' }

$settings = Get-Content -LiteralPath $settingsFile -Raw | ConvertFrom-Json
$references = @($settings.ConnectionReferences | Where-Object LogicalName -eq $connectionReferenceName)
if ($references.Count -ne 1) { throw '対象の接続参照が一意に見つかりません。' }
$references[0].ConnectionId = $connectionId
[System.IO.File]::WriteAllText(
    $settingsFile,
    ($settings | ConvertTo-Json -Depth 20),
    [System.Text.UTF8Encoding]::new($false)
)
```

Importは既存ソリューションコンポーネントを更新する環境変更である。対象ZIPのハッシュ、環境、接続参照、フロー状態への影響を確認し、別途明示承認を得てから実行する。`--publish-changes`や`--activate-plugins`は付けない。

```powershell
pac solution import --environment $environmentId --path $solutionZip --settings-file $settingsFile
if ($LASTEXITCODE -ne 0) { throw '接続参照設定を含むソリューションImportに失敗しました。' }
```

接続参照がサービスプリンシパル接続へ結び付いたことをDataverseから確認する。

```powershell
$referenceFetch = "<fetch><entity name='connectionreference'><attribute name='connectionreferencelogicalname'/><attribute name='connectionid'/><attribute name='connectorid'/><filter><condition attribute='connectionreferencelogicalname' operator='eq' value='$connectionReferenceName'/></filter></entity></fetch>"
pac org fetch --environment $environmentId --xml $referenceFetch
if ($LASTEXITCODE -ne 0) { throw '接続参照を検証できませんでした。' }
```

`connectionid`が選択した接続IDと完全に一致すること、論理名とConnector IDが対象と一致することを確認する。空または別接続ならフローを有効化しない。

## 6. フロー状態の確認と実行テストのゲート

Import後、PAC CLIとメーカー ポータルの両方でフローがオフであることを確認する。エンジンフローは`Draft`でなければ停止し、接続参照やImport結果を調査する。

```powershell
$workflowId = 'dc1fd81f-3c1c-42d9-95d2-ce4aaf8a0057'
$flows = pac power-automate list-cloud-flows --environment $environmentId --workflow-id $workflowId --json | ConvertFrom-Json
if ($LASTEXITCODE -ne 0) { throw '対象フローの状態を取得できませんでした。' }
$flow = @($flows.value | Where-Object workflowId -eq $workflowId)
if ($flow.Count -ne 1 -or $flow[0].stateCode -ne 'Draft' -or $flow[0].statusCode -ne 'Draft') {
    throw '対象フローがDraftではありません。実行テストへ進まず停止してください。'
}
```

接続が作成・割当されたことは、フローの実行権限や業務シナリオの成功を証明しない。StartからApproveまでの実行テストは、接続参照、アプリユーザーロール、申請者と別の承認者、RouteVersion/RouteBinding、合成データ、後片付け手順を確認し、その範囲について別途明示承認を得てから行う。テスト後は合成データを削除し、フローをオフへ戻してPACとポータルで再確認する。

設定ファイルを使用し終えたら、対象を確認して一時ファイルだけを削除する。

```powershell
Remove-Item -LiteralPath $settingsFile -Force
```

## 参考資料

- [Microsoft: Dataverse接続の管理](https://learn.microsoft.com/en-us/power-automate/dataverse/manage-dataverse-connections)
- [Microsoft: アプリケーションユーザーの管理](https://learn.microsoft.com/en-us/power-platform/admin/manage-application-users)
- [Microsoft: 接続参照と環境変数のデプロイ設定](https://learn.microsoft.com/en-us/power-platform/alm/conn-ref-env-variables-build-tools)
- [GitHub ActionsからPower PlatformへのOIDC認証](./github-actions-oidc.md)
- [ADR 0004: ソース管理とCI/CD](../adr/0004-source-management-and-cicd.md)
