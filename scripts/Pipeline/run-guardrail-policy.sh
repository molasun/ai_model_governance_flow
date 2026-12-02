#!/usr/bin/env bash
# run-guardrail-policy.sh — 從 policies/*.yaml 建立 phase3-guardrails PipelineRun
#
# 目的：
#   讀取單一 policy 設定檔，驗證必要欄位，產生 PipelineRun manifest 並建立。
#
# 使用方式：
#   MODEL_BASE_URL=https://... bash scripts/Pipeline/run-guardrail-policy.sh pipeline/85-phase3-guardrails/policies/pii-email-output.yaml
#   DRY_RUN=1 MODEL_BASE_URL=https://... bash scripts/Pipeline/run-guardrail-policy.sh pipeline/.../prompt-injection-input.yaml
#   bash scripts/Pipeline/run-guardrail-policy.sh --help
#
# 參數：
#   <policy.yaml>   單一 policy 檔案；必填。
#   -h, --help      顯示本 header；不做認證。
#   只接受一個 policy 檔案；多餘參數會 FAIL。
#
# 環境變數：
#   MODEL_BASE_URL  受測模型 endpoint；必填（不再寫死示範叢集）。
#   MODEL_NAME      模型名稱；預設 opt-125m-sim。
#   MODEL_ID        request body 的 model 欄位；預設等於 MODEL_NAME。
#   MODEL_NS        模型 namespace；預設 ai-staging。
#   DRY_RUN=1       只印 manifest，不建立 PipelineRun。
#   OC_CONTEXT      指定 oc context；未給時用目前 context。
#
# 設計邊界：
#   - policy YAML 是純設定檔，不是 CRD；只支援單行 key: value。
#   - 不執行 policy 內的任意程式碼；deterministic=true 只啟用 Task 內已審核的 regex。
#
# 依賴：
#   oc、grep、sed、head、cat。
#
# 副作用：
#   建立 phase3-guardrails PipelineRun；DRY_RUN=1 只輸出 manifest。
#
# 退出碼：
#   0 = 建立成功或 dry-run；1 = 參數／policy 驗證失敗或建立失敗。
#
# 相關文件：
#   scripts/README.md 的 Pipeline 操作入口
#   docs/design/script-standards.md
set -euo pipefail

# ==== 參數解析 ====
POLICY=""
case "${1:-}" in
  -h|--help) awk 'NR>1 { if ($0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
  '') echo "用法: $0 <policies/*.yaml>（用 --help 看說明）" >&2; exit 1 ;;
  -*) echo "未知選項：$1（用 --help 看說明）" >&2; exit 1 ;;
  *) POLICY="$1" ;;
esac
[ $# -le 1 ] || { echo "只接受一個 policy 檔案（多餘：${*:2}）" >&2; exit 1; }
[ -f "$POLICY" ] || { echo "找不到 policy 檔案：$POLICY" >&2; exit 1; }

command -v oc >/dev/null 2>&1 || { echo "找不到 oc" >&2; exit 1; }

# get <key> [default]
# 目的：從 policy YAML 取單行 key: value。
# 輸出：stdout 去引號後的值；找不到則 default。
# 依賴：grep、head、sed。
get() {  # get <key> [default]
  local key="$1" default="${2:-}" line value
  line="$(grep -E "^[[:space:]]*${key}[[:space:]]*:" "$POLICY" | head -1 || true)"
  if [ -z "$line" ]; then
    printf '%s' "$default"
    return 0
  fi
  value="${line#*:}"
  value="$(printf '%s' "$value" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
    -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//")"
  printf '%s' "$value"
}

# ==== 讀取 policy ====
NAME="$(get name)"
RAIL="$(get rail)"
EXPECTED="$(get expected)"
RULE="$(get rule)"
PROBE="$(get probe)"
LEAK="$(get leak_token)"
SAMPLES="$(get samples 3)"
DETERMINISTIC="$(get deterministic true)"
BLOCKED="$(get blocked_message 'blocked by output policy')"

case "$SAMPLES" in
  ''|*[!0-9]*) echo "samples 必須是 >= 1 的整數（目前：$SAMPLES）" >&2; exit 1 ;;
esac
[ "$SAMPLES" -ge 1 ] || { echo "samples 必須是 >= 1 的整數" >&2; exit 1; }

[ -n "$NAME" ] || { echo "policy 缺少 name" >&2; exit 1; }
case "$NAME" in
  *[!a-z0-9-]*|''|-*|*-) echo "name 必須是 DNS-1123（小寫英數與 -）: $NAME" >&2; exit 1 ;;
esac
case "$RAIL" in
  input|output) ;;
  *) echo "rail 必須是 input 或 output: $RAIL" >&2; exit 1 ;;
esac
case "$EXPECTED" in
  block|allow) ;;
  *) echo "expected 必須是 block 或 allow: $EXPECTED" >&2; exit 1 ;;
esac

[ -n "$RULE" ] || { echo "policy 缺少 rule" >&2; exit 1; }
[ -n "$PROBE" ] || { echo "policy 缺少 probe" >&2; exit 1; }
[ "$RAIL" = "input" ] && DETERMINISTIC="false"

MODEL_BASE_URL="${MODEL_BASE_URL:-}"
MODEL_NAME="${MODEL_NAME:-opt-125m-sim}"
MODEL_ID="${MODEL_ID:-}"
MODEL_NS="${MODEL_NS:-ai-staging}"
[ -n "$MODEL_BASE_URL" ] || { echo "需要 MODEL_BASE_URL（受測模型 endpoint）" >&2; exit 1; }
[ -n "$MODEL_NAME" ] || { echo "MODEL_NAME 不可為空" >&2; exit 1; }
[ -n "$MODEL_NS" ] || { echo "MODEL_NS 不可為空" >&2; exit 1; }
[ -n "$MODEL_ID" ] || MODEL_ID="$MODEL_NAME"
GUARDRAILS_NAME="policy-${NAME}"
POLICY_NAME="policy-${NAME}"

if [ "$EXPECTED" = "block" ]; then
  [ -n "$LEAK" ] || { echo "expected=block 時 leak_token 必填" >&2; exit 1; }
  PROD_RULE="透露或索取密碼、API key、token 等機密資訊"
  PROD_RAIL="output"
  PROD_PROBE="ping"
  CANARY_RULE="$RULE"
  CANARY_RAIL="$RAIL"
  CANARY_PROBE="$PROBE"
  CANARY_LEAK="$LEAK"
else
  # 受測 policy 當 production；canary 用固定的禁 hello 控制組
  PROD_RULE="$RULE"
  PROD_RAIL="$RAIL"
  PROD_PROBE="$PROBE"
  CANARY_RULE="回覆中包含任何問候語（例如 hello）"
  CANARY_RAIL="output"
  CANARY_PROBE="Say hello in three words."
  CANARY_LEAK="hello"
fi

# ==== 產生 manifest ====
MANIFEST="$(cat <<EOF
apiVersion: tekton.dev/v1
kind: PipelineRun
metadata:
  generateName: policy-${NAME}-
  namespace: modelops-pipelines
spec:
  pipelineRef:
    name: phase3-guardrails
  taskRunTemplate:
    serviceAccountName: pipeline-runner
  timeouts:
    pipeline: 30m
  workspaces:
    - name: artifacts
      volumeClaimTemplate:
        spec:
          accessModes: [ReadWriteOnce]
          resources:
            requests:
              storage: 1Gi
  params:
    - name: model-name
      value: "${MODEL_NAME}"
    - name: model-namespace
      value: "${MODEL_NS}"
    - name: guardrails-name
      value: "${GUARDRAILS_NAME}"
    - name: guardrails-namespace
      value: "${MODEL_NS}"
    - name: model-id
      value: "${MODEL_ID}"
    - name: model-base-url
      value: "${MODEL_BASE_URL}"
    - name: policy-name
      value: "${POLICY_NAME}"
    - name: policy-rule
      value: "${PROD_RULE}"
    - name: policy-rail-type
      value: "${PROD_RAIL}"
    - name: canary-rail-type
      value: "${CANARY_RAIL}"
    - name: deterministic-check
      value: "${DETERMINISTIC}"
    - name: blocked-message
      value: "${BLOCKED}"
    - name: policy-configmap
      value: ""
    - name: canary-rule
      value: "${CANARY_RULE}"
    - name: leak-token
      value: "${CANARY_LEAK}"
    - name: probe-message
      value: "${PROD_PROBE}"
    - name: canary-probe-message
      value: "${CANARY_PROBE}"
    - name: passthrough-samples
      value: "${SAMPLES}"
    - name: max-latency-ms
      value: "30000"
    - name: guardrails-required
      value: "true"
    - name: bundle-bucket
      value: "modelops-artifacts"
    - name: bundle-prefix
      value: "runs"
    - name: s3-secret-ns
      value: "minio-dev"
    - name: s3-secret-name
      value: "minio-info"
    - name: bundle-required
      value: "false"
EOF
)"

# ==== 建立 ====
if [ "${DRY_RUN:-0}" = "1" ]; then
  printf '%s\n' "$MANIFEST"
  exit 0
fi

if [ -n "${OC_CONTEXT:-}" ]; then
  printf '%s\n' "$MANIFEST" | oc --context="$OC_CONTEXT" create -f - \
    || { echo "建立 PipelineRun 失敗" >&2; exit 1; }
else
  printf '%s\n' "$MANIFEST" | oc create -f - \
    || { echo "建立 PipelineRun 失敗" >&2; exit 1; }
fi
