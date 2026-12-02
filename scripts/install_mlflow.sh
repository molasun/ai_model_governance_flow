#!/usr/bin/env bash
# install_mlflow.sh — optional 模組 02：MLflow（artifacts 走 MinIO，backend 用 sqlite）
#
# 目的：
#   建立 MLflow 實例：中繼資料存本地 sqlite，產物存 MinIO 的 bucket。
#   評估／實驗追蹤與 model registry 的註冊來源都依賴它（未安裝時流水線應跳過該步驟）。
#
# 前置：
#   1. 模組 00 已安裝（Secret minio-dev/minio-info 存在）。
#   2. bucket 已存在；沒有的話本腳本會失敗並提示先跑 install_minio.sh。
#   3. DSC 的 mlflowoperator=Managed（未開時加 --enable-dsc）。
#
# 使用方式：
#   bash scripts/install_mlflow.sh
#   bash scripts/install_mlflow.sh --namespace redhat-ods-applications --bucket mlflow
#   bash scripts/install_mlflow.sh --dry-run
#   bash scripts/install_mlflow.sh --enable-dsc
#   bash scripts/install_mlflow.sh --server https://api.x:6443 --token <tkn> [--insecure]
#
# 參數：
#   --namespace <ns>       MLflow 執行命名空間；預設 redhat-ods-applications。
#   --bucket <name>        產物 bucket；預設 mlflow，必須已存在。
#   --tools-image <image>  含 mc 的工具映像；僅用於 bucket 前置檢查。
#   --enable-dsc           mlflowoperator 不是 Managed 時，以欄位級 patch 開啟。
#   --dry-run              只印動作，不變更叢集。
#   --server <url>         Kubernetes API server；優先於 OC_SERVER。
#   --token <token>        API token；優先於 OC_TOKEN。
#   --insecure             跳過 TLS 憑證驗證；僅適用測試／示範叢集。
#   -h, --help             顯示本 header。
#   未知參數會 FAIL 並以退出碼 1 結束。
#
# 環境變數：
#   OC_SERVER / OC_TOKEN   未給 CLI 參數時的認證來源。
#   ENABLE_DSC             設為 true 時，等同加上 --enable-dsc。
#   NO_COLOR               設為非空值時停用 ANSI 顏色。
#   TMPDIR                 rendered manifest 的暫存目錄；預設 /tmp。
#
# 依賴：
#   source-time：
#     lib/module-common.sh   pass / fail / warn / info / step / die / run /
#                            wait_until / render_key / require_oc_login /
#                            require_crd / preflight_storage / module_finish。
#     lib/dsc.sh             dsc_enable / dsc_flush / dsc_wait_crd。
#   執行期命令：
#     oc、sed、awk、grep、mktemp、rm、sleep、base64。
#   platform-config：
#     platform-config/module/02-mlflow。
#
# 產出：
#   Secret <ns>/mlflow-s3-credentials、MLflow CR mlflow。
#
# 副作用：
#   建立／更新 S3 Secret 與 MLflow CR；可能 patch DSC mlflowoperator 欄位；
#   以短命 Pod 檢查 bucket 是否存在（只在非 dry-run 執行）。
#   --dry-run 只印變更命令，但仍做認證與唯讀檢查。
#
# 注意：
#   spec.storage 的 accessModes 與容量建立後無法原地變更，要調整必須刪 CR 重建。
#
# 退出碼：
#   0 = 完成（允許 WARN）；1 = 參數錯誤、認證失敗或必要階段失敗。
#
# 相關文件：
#   scripts/README.md 的腳本清單
#   docs/design/script-standards.md
set -uo pipefail

MODULE_NAME="mlflow"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ==== 共用層 ====
# 目的：載入 optional 模組的輸出、等待、模板與前置檢查函式。
# 依賴：lib/module-common.sh。
# shellcheck source=/dev/null
source "$SCRIPT_DIR/lib/module-common.sh"

# ==== 參數解析 ====
# 目的：解析 CLI；CLI 優先於 OC_SERVER/OC_TOKEN 與 ENABLE_DSC。
# 依賴：die、MLFLOW_NS / BUCKET / TOOLS_IMAGE / ENABLE_DSC / DRY_RUN / SERVER / TOKEN。
MLFLOW_NS="redhat-ods-applications"
MLFLOW_NAME="mlflow"
BUCKET="mlflow"
MINIO_NS="minio-dev"
TOOLS_IMAGE="quay.io/rhtw/tools:1.2.0"

SERVER="${OC_SERVER:-}"; TOKEN="${OC_TOKEN:-}"; INSECURE=false
DRY_RUN=false
ENABLE_DSC="${ENABLE_DSC:-false}"

while [ $# -gt 0 ]; do
  case "$1" in
    --namespace)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--namespace 需要一個命名空間"
      MLFLOW_NS="$2"; shift 2 ;;
    --bucket)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--bucket 需要一個 bucket 名稱"
      BUCKET="$2"; shift 2 ;;
    --tools-image)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--tools-image 需要一個映像名稱"
      TOOLS_IMAGE="$2"; shift 2 ;;
    --enable-dsc)     ENABLE_DSC=true; shift ;;
    --dry-run)        DRY_RUN=true; shift ;;
    --server)
      [ $# -ge 2 ] || die "--server 需要一個 URL"
      SERVER="$2"; shift 2 ;;
    --token)
      [ $# -ge 2 ] || die "--token 需要一個 token"
      TOKEN="$2"; shift 2 ;;
    --insecure)       INSECURE=true; shift ;;
    -h|--help)        awk 'NR>1 { if ($0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
    *)                die "未知參數：$1（用 --help 看用法）" ;;
  esac
done

PLATFORM_CONFIG="$(cd "$SCRIPT_DIR/.." && pwd)/platform-config"
MODULE_DIR="$PLATFORM_CONFIG/module/02-mlflow"
[ -d "$MODULE_DIR" ] || die "找不到 platform-config/module/02-mlflow"

# shellcheck source=/dev/null
source "$SCRIPT_DIR/lib/dsc.sh"

TMPD="$(mktemp -d 2>/dev/null || echo "/tmp/mlflow.$$")"
trap 'rm -rf "$TMPD"' EXIT

# mlflow_ready
# 目的：判斷 MLflow CR 是否可用。
# 參數：無；使用 $MLFLOW_NAME。
# 回傳：0 = Available=True 或 status 有內容（部分版本不回報 conditions）；1 = 尚未。
# 依賴：oc。
mlflow_ready() {
  local st
  st="$(oc get mlflow "$MLFLOW_NAME" -o jsonpath='{.status.conditions[?(@.type=="Available")].status}{" "}{.status.url}' 2>/dev/null)"
  case "$st" in *True*) return 0 ;; esac
  [ -n "${st# }" ] && return 0
  return 1
}

# bucket 是否存在：跑一個短命的 mc Pod（不依賴 MinIO console，直接測 S3 API）
# 參數：無；使用 $BUCKET / $S3_ENDPOINT / $S3_KEY / $S3_SECRET / $TOOLS_IMAGE。
# 回傳：0 = BUCKET_OK；1 = missing 或 unreachable。
# 副作用：建立短命 Pod（--rm）；只在非 dry-run 呼叫。
# 依賴：oc、$RANDOM。
s3_bucket_ok() {
  local out
  out="$(oc run "mlflow-bucket-check-$RANDOM" --rm -i --restart=Never \
      --image="$TOOLS_IMAGE" \
      --env="BUCKET_NAME=$BUCKET" \
      --env="AWS_S3_ENDPOINT=$S3_ENDPOINT" \
      --env="AWS_ACCESS_KEY_ID=$S3_KEY" \
      --env="AWS_SECRET_ACCESS_KEY=$S3_SECRET" \
      --command -- sh -c '
        mc alias set m "$AWS_S3_ENDPOINT" "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY" >/dev/null 2>&1 || { echo BUCKET_UNREACHABLE; exit 0; }
        if mc ls "m/$BUCKET_NAME" >/dev/null 2>&1; then echo BUCKET_OK; else echo BUCKET_MISSING; fi
      ' 2>/dev/null || true)"
  case "$out" in
    *BUCKET_OK*)        return 0 ;;
    *BUCKET_UNREACHABLE*) BUCKET_STATE="unreachable"; return 1 ;;
    *)                  BUCKET_STATE="missing"; return 1 ;;
  esac
}

# ==== Step 0：前置檢查 ====
# 目的：檢查 DSC 開關、CRD、命名空間、StorageClass、MinIO Secret 與 bucket。
step "Step 0：前置檢查（DSC 組件 / CRD / 命名空間 / StorageClass / S3 bucket）"
require_oc_login

# DSC 增量開關：MLflow 需要 spec.components.mlflowoperator=Managed
#   已為 Managed → 只確認，不登記歸屬；否則需 --enable-dsc（記錄原值，cleanup 還原）
dsc_enable mlflow components.mlflowoperator.managementState || FAILED=$((FAILED+1))
dsc_flush || FAILED=$((FAILED+1))
[ "$FAILED" -gt 0 ] && module_finish "$MODULE_NAME"

if [ "$DRY_RUN" = true ] && [ "$DSC_LAST_ACTION" = "pending" ]; then
  info "[dry-run] 略過 CRD 檢查（mlflowoperator 開關尚未實際套用）"
else
  dsc_wait_crd mlflows.mlflow.opendatahub.io 300 || true
  require_crd mlflows.mlflow.opendatahub.io \
    "確認 DataScienceCluster 的 mlflowoperator.managementState=Managed：oc get dsc default-dsc -o yaml" \
    || FAILED=$((FAILED+1))
fi

if oc get namespace "$MLFLOW_NS" >/dev/null 2>&1; then
  pass "命名空間 $MLFLOW_NS 存在"
else
  fail "命名空間 $MLFLOW_NS 不存在（RHOAI 未安裝完成？）"
  info "若 MLflow 部署在其他命名空間，請用 --namespace 指定"
  FAILED=$((FAILED+1))
fi

# MLflow CR 的 storage 無法指定 storageClassName → 依賴 default SC
preflight_storage "10Gi" "" || FAILED=$((FAILED+1))

S3_ENDPOINT=""; S3_KEY=""; S3_SECRET=""; BUCKET_STATE=""
if oc get secret minio-info -n "$MINIO_NS" >/dev/null 2>&1; then
  S3_ENDPOINT="$(oc get secret minio-info -n "$MINIO_NS" -o jsonpath='{.data.AWS_S3_ENDPOINT}' 2>/dev/null | base64 -d 2>/dev/null || true)"
  S3_KEY="$(oc get secret minio-info -n "$MINIO_NS" -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' 2>/dev/null | base64 -d 2>/dev/null || true)"
  S3_SECRET="$(oc get secret minio-info -n "$MINIO_NS" -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' 2>/dev/null | base64 -d 2>/dev/null || true)"
  if [ -n "$S3_ENDPOINT" ] && [ -n "$S3_KEY" ]; then
    pass "已取得 MinIO 連線資訊（$S3_ENDPOINT）"
  else
    fail "Secret minio-info 缺少 AWS_S3_ENDPOINT / AWS_ACCESS_KEY_ID"
    FAILED=$((FAILED+1))
  fi
else
  fail "找不到 Secret $MINIO_NS/minio-info → 模組 00（MinIO）尚未安裝"
  info "先執行：bash scripts/install_minio.sh"
  FAILED=$((FAILED+1))
fi

if [ "$FAILED" -eq 0 ] && [ "$DRY_RUN" = false ]; then
  if s3_bucket_ok; then
    pass "bucket '$BUCKET' 存在"
  else
    if [ "$BUCKET_STATE" = "unreachable" ]; then
      fail "MinIO S3 端點不可達（$S3_ENDPOINT）→ MinIO 可能未就緒"
      info "檢查：oc get pods -n $MINIO_NS；oc get svc minio-svc -n $MINIO_NS"
    else
      fail "bucket '$BUCKET' 不存在"
      info "建立：bash scripts/install_minio.sh --bucket $BUCKET"
    fi
    FAILED=$((FAILED+1))
  fi
fi
[ "$FAILED" -gt 0 ] && module_finish "$MODULE_NAME"

# ==== Step 1：S3 憑證 Secret ====
# 目的：把 minio-info 的憑證渲染成 MLflow namespace 的 Secret。
step "Step 1：S3 憑證 Secret（值取自 minio-info，寫入 $MLFLOW_NS）"
render_key "$MODULE_DIR/secret-s3.yaml.tmpl" "$TMPD/secret-s3.yaml" \
  MLFLOW_NS="$MLFLOW_NS" S3_ENDPOINT="$S3_ENDPOINT" \
  S3_KEY="$S3_KEY" S3_SECRET="$S3_SECRET" MANAGED_VAL="$MANAGED_VAL" \
  || die "S3 Secret 模板渲染失敗"
run oc apply -f "$TMPD/secret-s3.yaml" || die "套用 S3 Secret 失敗"
pass "已套用 Secret $MLFLOW_NS/mlflow-s3-credentials"

# ==== Step 2：MLflow CR ====
# 目的：套用 MLflow CR（sqlite backend + S3 artifacts）。
step "Step 2：MLflow CR"
run oc apply -f "$MODULE_DIR/mlflow.yaml" || die "套用 MLflow CR 失敗"
pass "已套用 MLflow CR（artifactsDestination=s3://$BUCKET/artifacts）"

# ==== Step 3：等待 MLflow 就緒 ====
# 目的：等待 MLflow Available 或 status 出現；逾時列出 conditions 與 Pod 排查方向。
step "Step 3：等待 MLflow 就緒"
if wait_until "MLflow 就緒" 300 mlflow_ready; then
  pass "MLflow 已就緒"
else
  fail "MLflow 未就緒"
  info "目前 conditions："
  oc get mlflow "$MLFLOW_NAME" \
    -o jsonpath='{range .status.conditions[*]}     {.type}={.status} reason={.reason} msg={.message}{"\n"}{end}' 2>/dev/null || true
  info "排查：oc get pods -n $MLFLOW_NS -l app=mlflow；oc logs -n $MLFLOW_NS deploy/mlflow --tail=50"
  FAILED=$((FAILED+1))
fi

# ==== Step 4：驗證彙總 ====
# 目的：輸出 MLflow CR、Tracking URL、backend 與 artifacts 狀態。
step "Step 4：驗證彙總"
URL="$(oc get mlflow "$MLFLOW_NAME" -o jsonpath='{.status.url}' 2>/dev/null || true)"
READY_NS="$(oc get mlflow "$MLFLOW_NAME" -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null || true)"
printf '%-30s %s\n' "MLflow CR"            "$MLFLOW_NAME（Available=${READY_NS:-未知}）"
printf '%-30s %s\n' "執行命名空間"          "$MLFLOW_NS"
printf '%-30s %s\n' "Tracking URL"          "${URL:-尚未產生（等 operator）}"
printf '%-30s %s\n' "Backend store"         "sqlite:////mlflow/mlflow.db（10Gi RWO）"
printf '%-30s %s\n' "Artifacts"             "s3://$BUCKET/artifacts → $S3_ENDPOINT"
info "首次登入若顯示 registry 為空，屬預期（registryStoreUri 使用獨立 sqlite 檔）"

module_finish "$MODULE_NAME"
