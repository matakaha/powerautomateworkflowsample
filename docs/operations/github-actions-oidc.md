# GitHub ActionsからPower PlatformへのOIDC認証

## 目的と確認範囲

開発用Dataverse環境に、GitHub Actionsからクライアントシークレットなしで接続する。ここではWhoAmIによる認証確認までを扱い、ソリューションのImportやフローの実行は行わない。

2026-12-08に、このリポジトリの開発環境で、同じ方式によるWhoAmIと環境IDの取得が成功した。以下の汎用化したコマンドは別環境では未検証である。アプリケーションユーザーにはロールを割り当てていない。Importなどに必要な権限は未検証であり、別途確認する。

## 前提

- PowerShell、Azure CLI、Power Platform CLI、GitHub CLIを利用できる。
- 対象テナントでEntraアプリとサービスプリンシパルを作成でき、開発環境でアプリケーションユーザーを管理できる。
- GitHub Actionsが有効で、対象リポジトリのSecretsを設定できる。
- 認証を許可するブランチ上の他のワークフローも同じ認証条件を満たし得るため、そのブランチの書き込み権限を管理する。
- この手順は初回作成用である。既存のアプリ、連携資格情報、Secretsがある場合は確認し、無意識に重複作成・上書きしない。
- GitHub、Entra、Power Platformへの設定変更は、対象と影響を確認してから行う。値やトークンをチャット、リポジトリ、ログに貼らない。

## 1. 対象を指定して確認する

以降は同じPowerShellセッションで実行する。最初に対象リポジトリとアプリ名を入力し、必要ならブランチ名を変更する。`$repo`は`所有者/リポジトリ名`の形式で、所有者は組織名または個人アカウント名である。

```powershell
$repo = Read-Host 'GitHubリポジトリ (所有者/リポジトリ名)'
$appName = Read-Host '新しく作成するEntraアプリの表示名'
$branch = 'main'
```

付属の認証確認ワークフローは`main`以外の実行を拒否する。別のブランチを使用する場合は、`$branch`とワークフローの`Require main`ステップ内のブランチ指定の両方を合わせ、レビュー後に対象リポジトリへ反映する。`workflow_dispatch`を利用するには、ワークフローが対象リポジトリの既定ブランチにも存在する必要がある。

接続先を確認する。

```powershell
az account show --output table
pac auth list
pac admin list
gh auth status
```

Azure CLIのテナントとPower Platform CLIのプロファイルが対象の開発環境に対応することを確認する。Power Platform管理センターの環境詳細でも対象を照合し、Dataverseの環境URLを控える。GitHub CLIは対象リポジトリを管理できるアカウントを使用する。

対象リポジトリのOIDC設定と正式なリポジトリ名を確認する。

```powershell
$repoInfo = gh api "repos/$repo" | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or -not $repoInfo.full_name) { throw 'リポジトリ情報を取得できませんでした。' }
$repo = $repoInfo.full_name
$oidc = gh api "repos/$repo/actions/oidc/customization/sub" | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or -not $oidc) { throw 'OIDC設定を取得できませんでした。' }
$oidc | Format-List
```

この手順は、カスタマイズされていない既定のsubject形式、ブランチからの手動実行、およびGitHub Environmentを指定しないジョブを前提とする。`use_default`が`false`の場合や、組織側のカスタムテンプレートを利用する場合は、以下のsubjectを流用せず、実際の設定に合わせて確認する。ワークフローのジョブにGitHub Environmentを指定した場合もsubjectが変わる。

既定形式であることを確認できた場合は、対象環境の設定に応じてsubjectを作る。`sub_claim_prefix`が返された場合はそれを使用し、返されない場合は不変ID形式の有無が明示されているときのみ従来形式を組み立てる。

```powershell
if ($oidc.use_default -ne $true) {
    throw 'カスタムsubject設定です。対象のsubjectを確認してください。'
}
if ($oidc.sub_claim_prefix) {
    $prefix = $oidc.sub_claim_prefix
} elseif ($oidc.use_immutable_subject -eq $false) {
    $prefix = "repo:$repo"
} else {
    throw 'subjectのprefixを確定できません。GitHubのOIDC設定を確認してください。'
}
$subject = "${prefix}:ref:refs/heads/$branch"
$subject
```

表示されたsubjectが対象リポジトリ・ブランチの設定と一致することを確認する。リポジトリの移転・改名、OIDC設定やワークフローの実行条件を変更した場合は再確認する。

## 2. Entraアプリを作成する

同名のアプリがないことを確認する。

```powershell
az ad app list --display-name $appName --output table
```

存在しない場合、アプリとサービスプリンシパルを作成する。

```powershell
az ad app create --display-name $appName --sign-in-audience AzureADMyOrg --output json
```

出力の`appId`はアプリケーションID、`id`はアプリ登録のオブジェクトIDである。次のコマンドでは`appId`を入力する。

```powershell
$appId = Read-Host 'アプリケーションID (appId)'
az ad sp create --id $appId --output json
```

## 3. 連携資格情報を作成する

前の手順と同じPowerShellセッションで実行する。`$subject`は手順1で確認した値を使用する。

```powershell
$fic = @{
    name = 'github-branch'
    issuer = 'https://token.actions.githubusercontent.com'
    subject = $subject
    audiences = @('api://AzureADTokenExchange')
}
$tempFile = New-TemporaryFile
[System.IO.File]::WriteAllText($tempFile.FullName, ($fic | ConvertTo-Json), [System.Text.UTF8Encoding]::new($false))
az ad app federated-credential create --id $appId --parameters $tempFile.FullName --output json
$result = $LASTEXITCODE
Remove-Item -LiteralPath $tempFile.FullName
if ($result -ne 0) { Write-Error "連携資格情報の作成に失敗しました: $result" }
```

別のPowerShellセッションを使う場合は、手順1で変数とsubjectを再設定し、`$appId = Read-Host 'アプリケーションID (appId)'`を実行する。

## 4. Dataverseにアプリケーションユーザーを登録する

1. [Power Platform管理センター](https://admin.powerplatform.microsoft.com/)で対象の開発環境を開く。
2. **設定 → ユーザー + アクセス許可 → アプリケーション ユーザー → 新しいアプリ ユーザー**を選ぶ。
3. 作成したEntraアプリを追加し、事業部門などの必須項目を指定する。
4. 今回のWhoAmI確認ではロールを割り当てずに作成できた。別の環境でロールが必須の場合は、権限を確認してから割り当てる。

デプロイ主体の認証と、フロー所有者・実行時接続の権限やライセンスは別である。認証の成功だけではデプロイやフロー実行に必要な権限があるとは判断できない。

## 5. GitHub Secretsを設定する

以下は対象リポジトリの設定を変更する。入力するのはアプリケーションID、テナントID、開発環境のDataverse URLであり、クライアントシークレットは使用しない。

```powershell
Read-Host 'アプリケーションID (appId)' | gh secret set PP_DEV_APP_ID -R $repo
Read-Host 'テナントID' | gh secret set PP_TENANT_ID -R $repo
Read-Host '開発環境のDataverse URL' | gh secret set PP_DEV_ENVIRONMENT_URL -R $repo
gh secret list -R $repo
```

各`gh secret set`の成功を確認してから次に進む。一覧では値は表示されない。

## 6. Actionsで認証を確認する

[認証確認ワークフロー](../../.github/workflows/power-platform-oidc-check.yml)が対象リポジトリの既定ブランチと`$branch`に存在することを確認する。存在しない場合は、変更内容のレビューと必要な承認を経て反映する。

```powershell
gh workflow run power-platform-oidc-check.yml -R $repo --ref $branch
gh run list -R $repo --workflow power-platform-oidc-check.yml --limit 5
```

一覧で対象の実行IDを確認し、完了を待つ。

```powershell
$runId = Read-Host '実行ID'
gh run watch $runId -R $repo --exit-status
```

`Check Dataverse identity`と`Verify environment ID was returned`の成功を確認する。失敗時はGitHub Actionsの該当ジョブを確認し、対象URL、テナント、アプリID、アプリケーションユーザー、subjectの一致を順に調べる。ログには環境情報が含まれ得るため、共有前に確認する。

## 参考

- [Microsoft: Power Platform GitHub ActionsでのOIDC認証](https://learn.microsoft.com/en-us/power-platform/alm/tutorials/github-actions-oidc-fic)
- [Microsoft: アプリケーションユーザーの管理](https://learn.microsoft.com/en-us/power-platform/admin/manage-application-users)
- [GitHub: OIDCのsubjectと不変ID](https://docs.github.com/en/actions/reference/security/oidc)
- [ADR 0004: ソース管理とCI/CD](../adr/0004-source-management-and-cicd.md)
