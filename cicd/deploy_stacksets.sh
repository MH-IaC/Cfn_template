#!/usr/bin/env bash
# エラーが出たら即終了
# 未定義変数はエラー
# パイプ途中の失敗も検知
set -euo pipefail

# Pipeline / CodeBuild から受け取る環境名
ENV_NAME="${ENV_NAME:?ENV_NAME is required}"

# 実行中の管理アカウントIDを取得
AWS_ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"

# system の有効/無効を管理するファイル
STACKSET_LIST_FILE="cicd/${ENV_NAME}/stacksets.txt"

# deploy 結果の出力先
DEPLOY_OUTPUT_DIR="deploy-output"

mkdir -p "${DEPLOY_OUTPUT_DIR}"

echo "[INFO] ENV_NAME=${ENV_NAME}"
echo "[INFO] AWS_ACCOUNT_ID=${AWS_ACCOUNT_ID}"
echo "[INFO] STACKSET_LIST_FILE=${STACKSET_LIST_FILE}"

# stacksets.txt が存在しない場合はエラー
if [[ ! -f "${STACKSET_LIST_FILE}" ]]; then
  echo "[ERROR] stacksets.txt not found: ${STACKSET_LIST_FILE}"
  exit 1
fi

# true / false を小文字化する関数
normalize_bool() {
  local value="${1:-}"
  echo "${value}" | tr '[:upper:]' '[:lower:]'
}

# StackSet operation の完了を待つ関数
wait_for_stackset_operation() {
  local stackset_name="$1"
  local operation_id="$2"
  local status=""

  echo "[INFO] Waiting StackSet operation: ${operation_id}"

  while true; do
    status="$(aws cloudformation describe-stack-set-operation \
      --stack-set-name "${stackset_name}" \
      --operation-id "${operation_id}" \
      --query "StackSetOperation.Status" \
      --output text)"

    echo "[INFO] Current Status: ${status}"

    case "${status}" in
      SUCCEEDED)
        echo "[INFO] Operation completed"
        break
        ;;
      FAILED|STOPPED)
        echo "[ERROR] Operation failed. stackset=${stackset_name}, operation=${operation_id}, status=${status}"
        exit 1
        ;;
      RUNNING|QUEUED)
        sleep 10
        ;;
      *)
        echo "[WARN] Unexpected status: ${status}"
        sleep 10
        ;;
    esac
  done
}

# modules と plan template に対して cfn-lint を行う関数
lint_templates() {
  local template_file="$1"

  # modules ディレクトリがある場合のみ module を lint
  if [[ -d "modules" ]]; then
    echo "[INFO] Run cfn-lint for modules"
    while IFS= read -r module_file; do
      [[ -z "${module_file}" ]] && continue
      echo "[INFO] Lint: ${module_file}"
      cfn-lint "${module_file}"
    done < <(find modules -type f -name "*.yml" | sort)
  else
    echo "[INFO] modules directory not found. skip module lint."
  fi

  # plan template を lint
  echo "[INFO] Run cfn-lint for plan: ${template_file}"
  cfn-lint "${template_file}"
}

# modules と plan template を S3 の template bucket にアップロードする関数
upload_templates() {
  local template_bucket="$1"
  local template_file="$2"

  # modules ディレクトリがある場合のみアップロード
  if [[ -d "modules" ]]; then
    echo "[INFO] Upload modules to S3"
    while IFS= read -r module_file; do
      [[ -z "${module_file}" ]] && continue
      echo "[INFO] Upload: ${module_file}"
      aws s3 cp "${module_file}" "s3://${template_bucket}/${module_file}"
    done < <(find modules -type f -name "*.yml" | sort)
  else
    echo "[INFO] modules directory not found. skip module upload."
  fi

  # plan template をアップロード
  echo "[INFO] Upload plan: ${template_file}"
  aws s3 cp "${template_file}" "s3://${template_bucket}/${template_file}"
}

# JSON の parameters 配列から AWS CLI 用の parameter 文字列を作る関数
build_parameter_args() {
  local param_file="$1"

  jq -r '
    .parameters[]? |
    "ParameterKey=\(.ParameterKey),ParameterValue=\(.ParameterValue)"
  ' "${param_file}"
}

# 1つの param JSON を処理して StackSet を create / update する関数
process_param_file() {
  local system_name="$1"
  local param_file="$2"

  local stackset_name=""
  local target_account_id=""
  local region=""
  local template_file=""
  local template_bucket=""
  local template_region=""
  local template_url=""
  local param_args=()
  local operation_id=""
  local safe_name=""
  local summary_file=""

  echo "========================================"
  echo "[INFO] Deploy target: ${system_name}"
  echo "[INFO] PARAM_FILE=${param_file}"
  echo "========================================"

  # JSON から必要情報を取得
  stackset_name="$(jq -r '.stackset_name' "${param_file}")"
  target_account_id="$(jq -r '.target_account_id' "${param_file}")"
  region="$(jq -r '.region' "${param_file}")"
  template_file="$(jq -r '.template' "${param_file}")"

  # parameters 配列から TemplateBucket を取得
  template_bucket="$(jq -r '.parameters[]? | select(.ParameterKey=="TemplateBucket") | .ParameterValue' "${param_file}" | head -n 1)"

  # 未指定なら東京リージョンを利用
  template_region="$(jq -r '.template_bucket_region // "ap-northeast-1"' "${param_file}")"

  # 必須項目チェック
  if [[ -z "${stackset_name}" || "${stackset_name}" == "null" ]]; then
    echo "[ERROR] stackset_name is missing: ${param_file}"
    exit 1
  fi

  if [[ -z "${target_account_id}" || "${target_account_id}" == "null" ]]; then
    echo "[ERROR] target_account_id is missing: ${param_file}"
    exit 1
  fi

  if [[ -z "${region}" || "${region}" == "null" ]]; then
    echo "[ERROR] region is missing: ${param_file}"
    exit 1
  fi

  if [[ -z "${template_file}" || "${template_file}" == "null" ]]; then
    echo "[ERROR] template is missing: ${param_file}"
    exit 1
  fi

  if [[ ! -f "${template_file}" ]]; then
    echo "[ERROR] template file not found: ${template_file}"
    exit 1
  fi

  if [[ -z "${template_bucket}" || "${template_bucket}" == "null" ]]; then
    echo "[ERROR] TemplateBucket parameter is missing: ${param_file}"
    exit 1
  fi

  # S3 に配置したテンプレートの URL
  template_url="https://${template_bucket}.s3.${template_region}.amazonaws.com/${template_file}"

  echo "[INFO] STACKSET_NAME=${stackset_name}"
  echo "[INFO] TARGET_ACCOUNT_ID=${target_account_id}"
  echo "[INFO] REGION=${region}"
  echo "[INFO] TEMPLATE_FILE=${template_file}"
  echo "[INFO] TEMPLATE_BUCKET=${template_bucket}"
  echo "[INFO] TEMPLATE_REGION=${template_region}"
  echo "[INFO] TEMPLATE_URL=${template_url}"

  # lint 実行
  lint_templates "${template_file}"

  # template / modules を S3 に配置
  upload_templates "${template_bucket}" "${template_file}"

  # parameters を配列で作成
  while IFS= read -r param_line; do
    [[ -z "${param_line}" ]] && continue
    param_args+=("${param_line}")
  done < <(build_parameter_args "${param_file}")

  echo "[INFO] Parameter count: ${#param_args[@]}"

  # summary ファイル名用に StackSet 名を安全化
  safe_name="$(echo "${stackset_name}" | sed 's#[/: ]#_#g')"
  summary_file="${DEPLOY_OUTPUT_DIR}/${safe_name}-deploy-summary.txt"

  # summary の基本情報を出力
  {
    echo "SystemName: ${system_name}"
    echo "ParamFile: ${param_file}"
    echo "StackSetName: ${stackset_name}"
    echo "TargetAccountId: ${target_account_id}"
    echo "Region: ${region}"
    echo "TemplateFile: ${template_file}"
    echo "TemplateUrl: ${template_url}"
  } > "${summary_file}"

  # StackSet の存在確認
  if aws cloudformation describe-stack-set --stack-set-name "${stackset_name}" >/dev/null 2>&1; then
    echo "[INFO] StackSet exists -> UPDATE"

    {
      echo "Action: UPDATE"
    } >> "${summary_file}"

    # StackSet 定義を更新
    operation_id="$(aws cloudformation update-stack-set \
      --stack-set-name "${stackset_name}" \
      --template-url "${template_url}" \
      --permission-model SELF_MANAGED \
      --administration-role-arn "arn:aws:iam::${AWS_ACCOUNT_ID}:role/AWSCloudFormationStackSetAdministrationRole" \
      --execution-role-name "AWSCloudFormationStackSetExecutionRole" \
      --parameters "${param_args[@]}" \
      --query OperationId \
      --output text)"

    wait_for_stackset_operation "${stackset_name}" "${operation_id}"

    echo "[INFO] Update stack instances"

    # 対象アカウント / リージョンに Stack Instance 反映
    operation_id="$(aws cloudformation update-stack-instances \
      --stack-set-name "${stackset_name}" \
      --accounts "${target_account_id}" \
      --regions "${region}" \
      --operation-preferences FailureToleranceCount=0,MaxConcurrentCount=1 \
      --query OperationId \
      --output text)"

    wait_for_stackset_operation "${stackset_name}" "${operation_id}"
  else
    echo "[INFO] StackSet does not exist -> CREATE"

    {
      echo "Action: CREATE"
    } >> "${summary_file}"

    # StackSet を新規作成
    aws cloudformation create-stack-set \
      --stack-set-name "${stackset_name}" \
      --template-url "${template_url}" \
      --permission-model SELF_MANAGED \
      --administration-role-arn "arn:aws:iam::${AWS_ACCOUNT_ID}:role/AWSCloudFormationStackSetAdministrationRole" \
      --execution-role-name "AWSCloudFormationStackSetExecutionRole" \
      --parameters "${param_args[@]}"

    echo "[INFO] Create stack instances"

    # 対象アカウント / リージョンに Stack Instance 作成
    operation_id="$(aws cloudformation create-stack-instances \
      --stack-set-name "${stackset_name}" \
      --accounts "${target_account_id}" \
      --regions "${region}" \
      --operation-preferences FailureToleranceCount=0,MaxConcurrentCount=1 \
      --query OperationId \
      --output text)"

    wait_for_stackset_operation "${stackset_name}" "${operation_id}"
  fi
}

# true の system が1つでもあったか確認するフラグ
found_target=false

# stacksets.txt を1行ずつ読む
# 最終行改行なし対策のため || [[ -n ... ]] を付与
while IFS='=' read -r raw_system raw_enabled || [[ -n "${raw_system:-}" ]]; do
  # コメント除去
  raw_system="${raw_system%%#*}"
  raw_enabled="${raw_enabled%%#*}"

  # 前後空白を削除
  system_name="$(echo "${raw_system}" | xargs)"
  enabled="$(echo "${raw_enabled}" | xargs)"

  # 空行スキップ
  [[ -z "${system_name}" ]] && continue
  [[ -z "${enabled}" ]] && continue

  # true / false を小文字に揃える
  enabled="$(normalize_bool "${enabled}")"

  # false はスキップ
  if [[ "${enabled}" != "true" ]]; then
    echo "[INFO] Skip system: ${system_name} (enabled=${enabled})"
    continue
  fi

  # true の system を検知
  found_target=true

  # param ディレクトリ
  # 例: param/A-system/dev
  param_dir="param/${system_name}/${ENV_NAME}"

  # param ディレクトリが無ければスキップ
  if [[ ! -d "${param_dir}" ]]; then
    echo "[WARN] Skip ${system_name} (param dir not found: ${param_dir})"
    continue
  fi

  # JSON ファイル一覧を取得
  found_json=false
  shopt -s nullglob
  param_files=("${param_dir}"/*.json)
  shopt -u nullglob

  # JSON が1つもなければスキップ
  if [[ ${#param_files[@]} -eq 0 ]]; then
    echo "[WARN] No JSON found for ${system_name}"
    continue
  fi

  # JSON ごとに deploy 実行
  for param_file in "${param_files[@]}"; do
    found_json=true
    process_param_file "${system_name}" "${param_file}"
  done

  if [[ "${found_json}" == "false" ]]; then
    echo "[WARN] No JSON found for ${system_name}"
  fi
done < "${STACKSET_LIST_FILE}"

# 全 system が false の場合は正常終了
if [[ "${found_target}" == "false" ]]; then
  echo "[INFO] No enabled systems. Nothing to deploy."
  exit 0
fi

echo "[INFO] All deployments completed"