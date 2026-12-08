# powerautomateworkflowsample

Power AutomateとDataverseによる承認ワークフローエンジン。基本方針は[ADR 0001](docs/adr/0001-approval-workflow-engine.md)を参照してください。

標準フローとDataverseで実証した初期シナリオ、成立を支える仕組みと未検証事項は[ADR 0002](docs/adr/0002-standard-flow-engine-feasibility.md)に記録しています。

申請側との非同期連携、Dataverseの直接参照と行共有、データ保持の基本方針は[ADR 0003](docs/adr/0003-request-boundary-access-and-retention.md)に記録しています。

VS Codeからの一方向のソース管理、ソリューションによるCI/CD、Copilotと固定処理の分担、計画停止の方針は[ADR 0004](docs/adr/0004-source-management-and-cicd.md)に記録しています。

## 開発用エージェント

`.github/agents/` にGitHub Copilot向けのカスタムエージェントを定義しています。

| エージェント | 役割 |
| --- | --- |
| [Issue Planner](.github/agents/issue-planner.agent.md) | 必要なIssueを段階的に提案し、確認後に作成 |
| [Designer](.github/agents/designer.agent.md) | IssueとADRに基づく設計・検証と、確認後のDraft PR作成 |
| [Implementer](.github/agents/implementer.agent.md) | Draft PRの設計を引き継いだ実装・テスト |
| [Reviewer](.github/agents/reviewer.agent.md) | 設計・実装のIssueに対するレビューとコメント |

### 利用と引き継ぎ

1. VS CodeのCopilot Chatでエージェントを選択し、ゴールや対象Issueを指定します。GitHub上のCopilotでも、リポジトリのカスタムエージェントが利用できる環境では選択できます。GitHub側のエージェント選択画面に表示するには、定義をコミットしてデフォルトブランチにマージする必要があります。
2. Issue Plannerの提案を確認し、作成対象を承認します。VS Codeなど確認を待てる環境で `gh issue create` を使うか、人が作成します。
3. DesignerにIssueを渡します。設計資料とDraft PRの対象・内容を確認し、作成・更新を承認します。VS Codeなどで必要なGit操作と `gh pr create --draft` または `gh pr edit` を使うか、人が操作します。
4. ImplementerにDraft PRを渡し、同じブランチをVS Codeなどで開いて実装・テストします。PRのブランチへのpushや本文・コメントの変更を含め、対象と変更内容を確認してから承認します。その後、必要なGit操作、`gh pr edit` や `gh pr comment` を使うか、人が操作します。
5. 設計・実装の各段階でReviewerにIssueとレビュー対象を渡します。レビューコメントは事前確認不要です。VS Codeなどで `gh issue comment` または `gh pr comment` を使うか、人が投稿します。

クラウドCopilotは調査・設計案などに利用し、結果を人またはVS Codeに引き継ぎます。PRを自動作成するIssue割り当てや、承認前に既存PRのブランチを自動更新する方法は使いません。クラウドで新規ブランチ上の作業を行う場合も、自動pushの挙動を確認してください。引き継ぎにはIssue、設計資料、PR本文案や検証結果を使用します。VS Codeのhandoff機能による自動切り替えは前提にしていません。

### 共通指示とスキル

[共通指示](.github/copilot-instructions.md)にリポジトリの責務、確認が必要な操作、検証時の注意をまとめています。エージェント固有の役割と承認条件は各エージェント定義を参照してください。

| スキル | 利用場面 |
| --- | --- |
| [approval-scenario-analysis](.github/skills/approval-scenario-analysis/SKILL.md) | 承認経路・状態遷移の設計、実装、レビュー、テスト |
| [power-platform-solution-change](.github/skills/power-platform-solution-change/SKILL.md) | フロー・Dataverse等のソリューション変更と検証 |

スキルは関連する依頼に応じてCopilotが読み込む場合があります。VS Codeではスキル名を `/` に続けて指定することもできます。エージェントやスキルの認識状況はVS CodeのAgent Customizationsで確認してください。GitHubでの利用には、リポジトリの対象ブランチに設定を反映する必要があります。各環境での実際の読み込みは未検証です。

### 権限と制約

- Issue作成とDesigner・ImplementerによるDraft PRの作成・更新には、対象と内容を提示した上で、人の明示的な事前確認が必要です。Reviewerによるレビューコメントには事前確認は不要です。
- `gh` とGitの操作には、それぞれ利用可能なツール、認証と必要な権限が必要です。クラウドCopilotは `git push` を直接実行できず、標準のGitHub MCPツールも読み取り専用です。コマンドを実行できない場合は未実施として報告し、人が操作します。
- エージェントの指示はアクセス制御ではありません。GitHubや実行環境の権限を適切に制限し、ツールの利用状況を確認してください。接続情報や資格情報をリポジトリに保存しないでください。
