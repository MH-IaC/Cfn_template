# アーキテクチャ
```
Developer
   │
   │ git push
   ▼
CodeCommit
   │
   ▼
CodePipeline
   │
   ├─ Source Stage
   │
   ├─ Validate Stage
   │    CodeBuild
   │    validate_stacksets.sh
   │
   ├─ Diff Stage
   │    CodeBuild
   │    diff_stacksets.sh
   │
   ├─ Manual Approval
   │
   └─ Deploy Stage
        CodeBuild
        deploy_stacksets.sh
            │
            ▼
     CloudFormation StackSets
            │
            ▼
     Target Accounts
```

# アカウント構成

|アカウント|役割|
|-|-|
|管理アカウント|StackSets/ CICD管理|
|各システムアカウント|実際のリソース作成|

```
管理アカウント
  ├ CodeCommit
  ├ CodePipeline
  ├ CodeBuild
  ├ StackSets
  └ S3 (template bucket)

ターゲットアカウント
  └ StackSet ExecutionRole
```

# 事前に作成するリソース
## S3
1. テンプレート格納バケット
2. CodeBuild artifactバケット

## IAMロール
1. 管理アカウント
- AWSCloudFormationStackSetAdministrationRole

```json

```
- CodeBuild-CfnStackSets-Role

```
cloudformation
s3
codecommit
logs
iam:PassRole
```
- AWSCodePipelineServiceRole-xxxx

```
codebuild:StartBuild
codebuild:BatchGetBuilds
```
2. 各アカウント
- AWSCloudFormationStackSetExecutionRole
```
信頼関係：管理アカウント↓
AWSCloudFormationStackSetAdministrationRole
```
