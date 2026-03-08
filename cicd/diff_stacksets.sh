#!/usr/bin/env bash
# エラーが出たら即終了
# 未定義変数もエラー
# パイプライン途中の失敗も検知
set -euo pipefail

# Pipeline / CodeBuild から受け取る環境名
ENV_NAME="${ENV_NAME:?ENV_NAME is required}"

# system の有効/無効を管理するファイル
STACKSETS_FILE="cicd/${ENV_NAME}/stacksets.txt"

# diff 結果の出力先
OUTPUT_DIR="diff-output"

mkdir -p "${OUTPUT_DIR}"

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

# true の system が1つでもあったかを確認するフラグ
found_target=false

# stacksets.txt を1行ずつ読む
# 最終行に改行がない場合でも読めるように対策
while IFS='=' read -r raw_system raw_enabled || [[ -n "${raw_system:-}" ]]
do
  # 行内コメントを除去
  raw_system="${raw_system%%#*}"
  raw_enabled="${raw_enabled%%#*}"

  # 前後空白を削除
  SYSTEM_NAME="$(echo "${raw_system}" | xargs)"
  ENABLED="$(echo "${raw_enabled}" | xargs)"

  # 空行はスキップ
  [[ -z "${SYSTEM_NAME}" ]] && continue
  [[ -z "${ENABLED}" ]] && continue

  # true / false を小文字化
  ENABLED="$(normalize_bool "${ENABLED}")"

  # false の system は対象外
  if [[ "${ENABLED}" != "true" ]]; then
    echo "[INFO] Skip system: ${SYSTEM_NAME} (enabled=${ENABLED})"
    continue
  fi

  found_target=true

  echo "[INFO] Target system: ${SYSTEM_NAME}"

  # param ディレクトリ
  # 例: param/A-system/dev
  PARAM_DIR="param/${SYSTEM_NAME}/${ENV_NAME}"

  # param ディレクトリが無い場合は警告してスキップ
  # 厳密チェックは Validate ステージで実施する想定
  if [[ ! -d "${PARAM_DIR}" ]]; then
    echo "[WARN] param dir not found: ${PARAM_DIR}"
    continue
  fi

  # JSON ファイル一覧を取得
  shopt -s nullglob
  param_files=("${PARAM_DIR}"/*.json)
  shopt -u nullglob

  # JSON が1件もない場合は警告してスキップ
  if [[ ${#param_files[@]} -eq 0 ]]; then
    echo "[WARN] No JSON files found in: ${PARAM_DIR}"
    continue
  fi

  # JSON ごとに diff 処理
  for PARAM_FILE in "${param_files[@]}"
  do
    echo "[INFO] Processing plan file: ${PARAM_FILE}"

    # JSON から必要情報を取得
    STACKSET_NAME="$(jq -r '.stackset_name' "${PARAM_FILE}")"
    TEMPLATE_PATH="$(jq -r '.template' "${PARAM_FILE}")"
    TARGET_ACCOUNT_ID="$(jq -r '.target_account_id' "${PARAM_FILE}")"
    REGION="$(jq -r '.region' "${PARAM_FILE}")"

    echo "[INFO] STACKSET_NAME=${STACKSET_NAME}"
    echo "[INFO] TEMPLATE_PATH=${TEMPLATE_PATH}"

    # 現在の StackSet テンプレート保存先
    CURRENT_TEMPLATE_FILE="${OUTPUT_DIR}/${STACKSET_NAME}-current.yml"

    # diff 結果保存先
    DIFF_FILE="${OUTPUT_DIR}/${STACKSET_NAME}.diff"

    # summary 保存先
    SUMMARY_FILE="${OUTPUT_DIR}/${STACKSET_NAME}-summary.txt"

    # StackSet が存在するか確認
    if aws cloudformation describe-stack-set \
      --stack-set-name "${STACKSET_NAME}" >/dev/null 2>&1
    then
      echo "[INFO] StackSet exists"

      # StackSet の現在テンプレートを取得
      aws cloudformation describe-stack-set \
        --stack-set-name "${STACKSET_NAME}" \
        --query "StackSet.TemplateBody" \
        --output text \
        > "${CURRENT_TEMPLATE_FILE}"

      # 現在テンプレートとローカルテンプレートを比較
      diff -u "${CURRENT_TEMPLATE_FILE}" "${TEMPLATE_PATH}" > "${DIFF_FILE}" || true

      # diff ファイルに内容があれば差分あり
      if [[ -s "${DIFF_FILE}" ]]; then
        TEMPLATE_DIFF="CHANGED"

        echo "[INFO] Template diff detected"
        echo "---------- DIFF START ----------"
        cat "${DIFF_FILE}"
        echo "----------- DIFF END -----------"
      else
        TEMPLATE_DIFF="NO_CHANGE"
      fi

      ACTION="UPDATE"
      STACKSET_EXISTS="true"
    else
      # StackSet 未作成なら CREATE 扱い
      echo "[WARN] StackSet does not exist: ${STACKSET_NAME}"

      TEMPLATE_DIFF="NEW_STACKSET"
      ACTION="CREATE"
      STACKSET_EXISTS="false"
    fi

    # summary ファイル出力
    {
      echo "PlanFile: ${PARAM_FILE}"
      echo "StackSetName: ${STACKSET_NAME}"
      echo "TemplatePath: ${TEMPLATE_PATH}"
      echo "TargetAccountId: ${TARGET_ACCOUNT_ID}"
      echo "Region: ${REGION}"
      echo "StackSetExists: ${STACKSET_EXISTS}"
      echo "Action: ${ACTION}"
      echo "TemplateDiff: ${TEMPLATE_DIFF}"
    } > "${SUMMARY_FILE}"

    # ログにも出力
    echo "--------------------------------------"
    cat "${SUMMARY_FILE}"
    echo "--------------------------------------"

  done

done < "${STACKSETS_FILE}"

# すべて false の場合は正常終了
if [[ "${found_target}" == "false" ]]; then
  echo "[INFO] No enabled systems. Nothing to diff."
  exit 0
fi

echo "[INFO] Diff completed"