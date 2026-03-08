#!/usr/bin/env bash
# エラーが出たら即終了
# 未定義変数もエラー
# パイプラインの途中失敗も検知
set -euo pipefail

# Pipeline / CodeBuild から受け取る環境名
ENV_NAME="${ENV_NAME:?ENV_NAME is required}"

# system の有効/無効を管理するファイル
STACKSETS_FILE="cicd/${ENV_NAME}/stacksets.txt"

# validate 結果の出力先
OUTPUT_DIR="validate-output"

mkdir -p "${OUTPUT_DIR}"

# validate 全体のサマリファイル
SUMMARY_FILE="${OUTPUT_DIR}/validate-summary.txt"

echo "[INFO] ENV_NAME=${ENV_NAME}"
echo "[INFO] STACKSETS_FILE=${STACKSETS_FILE}"

# stacksets.txt が存在しない場合はエラー
if [[ ! -f "${STACKSETS_FILE}" ]]; then
  echo "[ERROR] stacksets.txt not found: ${STACKSETS_FILE}"
  exit 1
fi

# true / false を小文字化する関数
normalize_bool() {
  local value="${1:-}"
  echo "${value}" | tr '[:upper:]' '[:lower:]'
}

# param JSON に必須キーがあるか確認する関数
validate_required_json_keys() {
  local param_file="$1"

  jq -e '.stackset_name' "${param_file}" >/dev/null
  jq -e '.target_account_id' "${param_file}" >/dev/null
  jq -e '.region' "${param_file}" >/dev/null
  jq -e '.template' "${param_file}" >/dev/null
  jq -e '.parameters' "${param_file}" >/dev/null
}

# plan template と modules を cfn-lint でチェックする関数
validate_template_and_modules() {
  local template_file="$1"

  # plan template が存在しない場合はエラー
  if [[ ! -f "${template_file}" ]]; then
    echo "[ERROR] template file not found: ${template_file}"
    exit 1
  fi

  # modules ディレクトリが存在する場合だけ module を lint
  if [[ -d "modules" ]]; then
    while IFS= read -r module_file; do
      [[ -z "${module_file}" ]] && continue
      echo "[INFO] cfn-lint module: ${module_file}"
      cfn-lint "${module_file}"
    done < <(find modules -type f -name "*.yml" | sort)
  else
    echo "[INFO] modules directory not found. skip module lint."
  fi

  # plan template を lint
  echo "[INFO] cfn-lint plan: ${template_file}"
  cfn-lint "${template_file}"
}

# 1つの param JSON を validate する関数
validate_param_file() {
  local system_name="$1"
  local param_file="$2"

  local stackset_name=""
  local target_account_id=""
  local region=""
  local template_file=""
  local template_bucket=""
  local safe_name=""
  local detail_file=""

  echo "[INFO] Validate param file: ${param_file}"

  # JSON形式が壊れていないか確認
  jq empty "${param_file}"

  # 必須キーが存在するか確認
  validate_required_json_keys "${param_file}"

  # JSONから各値を取得
  stackset_name="$(jq -r '.stackset_name' "${param_file}")"
  target_account_id="$(jq -r '.target_account_id' "${param_file}")"
  region="$(jq -r '.region' "${param_file}")"
  template_file="$(jq -r '.template' "${param_file}")"

  # parameters 配列から TemplateBucket を取得
  template_bucket="$(jq -r '.parameters[]? | select(.ParameterKey=="TemplateBucket") | .ParameterValue' "${param_file}" | head -n 1)"

  # 各値が空でないか確認
  if [[ -z "${stackset_name}" || "${stackset_name}" == "null" ]]; then
    echo "[ERROR] stackset_name is empty: ${param_file}"
    exit 1
  fi

  if [[ -z "${target_account_id}" || "${target_account_id}" == "null" ]]; then
    echo "[ERROR] target_account_id is empty: ${param_file}"
    exit 1
  fi

  if [[ -z "${region}" || "${region}" == "null" ]]; then
    echo "[ERROR] region is empty: ${param_file}"
    exit 1
  fi

  if [[ -z "${template_file}" || "${template_file}" == "null" ]]; then
    echo "[ERROR] template is empty: ${param_file}"
    exit 1
  fi

  if [[ -z "${template_bucket}" || "${template_bucket}" == "null" ]]; then
    echo "[ERROR] TemplateBucket parameter is missing: ${param_file}"
    exit 1
  fi

  # template と modules の lint を実行
  validate_template_and_modules "${template_file}"

  # ファイル名に使えるよう StackSet 名を安全化
  safe_name="$(echo "${stackset_name}" | sed 's#[/: ]#_#g')"

  # 各 param ごとの validate 結果ファイル
  detail_file="${OUTPUT_DIR}/${safe_name}-validate.txt}"

  # 結果をファイル出力
  {
    echo "SystemName: ${system_name}"
    echo "ParamFile: ${param_file}"
    echo "StackSetName: ${stackset_name}"
    echo "TargetAccountId: ${target_account_id}"
    echo "Region: ${region}"
    echo "TemplateFile: ${template_file}"
    echo "TemplateBucket: ${template_bucket}"
    echo "ValidationResult: OK"
  } > "${detail_file}"
}

# validate 開始時刻を summary に出力
echo "Validation started: $(date)" > "${SUMMARY_FILE}"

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

  # true / false を小文字化
  enabled="$(normalize_bool "${enabled}")"

  # false の system はスキップ
  if [[ "${enabled}" != "true" ]]; then
    echo "[INFO] Skip system: ${system_name} (enabled=${enabled})"
    continue
  fi

  # true の system を検知
  found_target=true
  echo "[INFO] Target system: ${system_name}"

  # param ディレクトリ
  # 例: param/A-system/dev
  param_dir="param/${system_name}/${ENV_NAME}"

  # param ディレクトリが存在しなければエラー
  if [[ ! -d "${param_dir}" ]]; then
    echo "[ERROR] param dir not found: ${param_dir}"
    exit 1
  fi

  # JSON ファイル一覧を取得
  shopt -s nullglob
  param_files=("${param_dir}"/*.json)
  shopt -u nullglob

  # JSON が1つもなければエラー
  if [[ ${#param_files[@]} -eq 0 ]]; then
    echo "[ERROR] No JSON files found in: ${param_dir}"
    exit 1
  fi

  # 各 JSON を validate
  for param_file in "${param_files[@]}"; do
    validate_param_file "${system_name}" "${param_file}"
  done
done < "${STACKSETS_FILE}"

# 全 system が false の場合は正常終了
if [[ "${found_target}" == "false" ]]; then
  echo "[INFO] No enabled systems. Nothing to validate."
  exit 0
fi

# validate 成功結果を summary に追記
echo "ValidationResult: OK" >> "${SUMMARY_FILE}"

echo "[INFO] Validation completed successfully"
cat "${SUMMARY_FILE}"