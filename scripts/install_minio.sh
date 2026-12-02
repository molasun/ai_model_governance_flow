#!/usr/bin/env bash
# install_minio.sh — optional 模組 00：MinIO（S3 底座）
#
# 目的：
#   為 MLflow（02）等模組提供叢集內 S3 端點與 bucket。
#   單節點、RWO 卷、console 走 Route。
#
# 使用方式：
#   bash scripts/install_minio.sh
#   bash scripts/install_minio.sh --size 20Gi --storage-class gp3-csi
#   bash scripts/install_minio.sh --bucket mlflow --bucket evalhub
#   bash scripts/install_minio.sh --dry-run
#   bash scripts/install_minio.sh --server https://api.x:6443 --token <tkn> [--insecure]
#
# 參數：
#   --size <capacity>      PVC 大小；預設 10Gi。
#   --storage-class <SC>   指定 StorageClass；預設取叢集 default SC，無 default 則失敗。
#   --image <image>        MinIO 映像；預設 quay.io/rhtw/minio:latest（正式環境請 pin tag/digest）。
#   --tools-image <image>  含 mc 的工具映像；預設 quay.io/rhtw/tools:1.2.0。
#   --bucket <name>        要建立的 bucket；可重複，預設 mlflow。
#   --dry-run              只印動作，不變更叢集。
#   --server <url>         Kubernetes API server；優先於 OC_SERVER。
#   --token <token>        API token；優先於 OC_TOKEN。
#   --insecure             跳過 TLS 憑證驗證；僅適用測試／示範叢集。
#   -h, --help             顯示本 header。
#   未知參數會 FAIL 並以退出碼 1 結束。
#
# 環境變數：
#   OC_SERVER / OC_TOKEN   未給 CLI 參數時的認證來源。
#   NO_COLOR               設為非空值時停用 ANSI 顏色。
#   TMPDIR                 rendered manifest 的暫存目錄；預設 /tmp。
#
# 依賴：
#   source-time：
#     lib/module-common.sh  提供 pass / fail / warn / info / step / die / run /
#                           wait_until / render_key / managed_label /
#                           require_oc_login / preflight_storage /
#                           wait_deployment / module_finish。
#   執行期命令：
#     oc、sed、awk、grep、mktemp、rm、base64、sleep。
#   platform-config：
#     platform-config/module/00-minio。
#
# 產出：
#   Namespace minio-dev、Secret minio-info（S3 端點與憑證的單一來源）、
#   PVC minio-volume、Deployment minio、Service minio-svc（9000/9090）、Route minio（console）。
#
# 副作用：
#   建立／更新 Namespace、Secret、Service、Route、PVC、Deployment；
#   bucket Job 每次刪除重建。使用暫存目錄，trap 於離開時刪除。
#   --dry-run 只印變更命令，但仍會做認證與唯讀檢查。
#
# 注意：
#   - S3 API（9000）只在叢集內；對外只開放 console（9090）。
#   - 重跑安全：PVC/Deployment 以 apply 更新；bucket Job 每次刪除重建（mc mb --ignore-existing）。
#
# 退出碼：
#   0 = 完成（允許 WARN）；1 = 參數錯誤、認證失敗或必要階段失敗。
#
# 相關文件：
#   scripts/README.md 的腳本清單
#   docs/design/script-standards.md
set -uo pipefail

MODULE_NAME="minio"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ==== 共用層 ====
# 目的：載入 optional 模組的輸出、等待、模板、歸屬與前置檢查函式。
# 依賴：lib/module-common.sh。
# shellcheck source=/dev/null
source "$SCRIPT_DIR/lib/module-common.sh"

# ==== 參數解析 ====
# 目的：解析 CLI；CLI 優先於 OC_SERVER/OC_TOKEN。
# 依賴：die、STORE_* / MINIO_* / TOOLS_IMAGE / BUCKETS / DRY_RUN / SERVER / TOKEN。
STORE_SIZE="10Gi"
STORE_SC=""
MINIO_IMAGE="quay.io/rhtw/minio:latest"
MINIO_PULL_POLICY="IfNotPresent"
TOOLS_IMAGE="quay.io/rhtw/tools:1.2.0"
BUCKETS="mlflow"
SERVER="${OC_SERVER:-}"; TOKEN="${OC_TOKEN:-}"; INSECURE=false
DRY_RUN=false

while [ $# -gt 0 ]; do
  case "$1" in
    --size)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--size 需要一個容量（例 10Gi）"
      STORE_SIZE="$2"; shift 2 ;;
    --storage-class)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--storage-class 需要一個 StorageClass 名稱"
      STORE_SC="$2"; shift 2 ;;
    --image)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--image 需要一個映像名稱"
      MINIO_IMAGE="$2"; shift 2 ;;
    --tools-image)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--tools-image 需要一個映像名稱"
      TOOLS_IMAGE="$2"; shift 2 ;;
    --bucket)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--bucket 需要一個 bucket 名稱"
      BUCKETS="${BUCKETS} $2"; shift 2 ;;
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
BUCKETS="$(printf '%s\n' $BUCKETS | awk '!seen[$0]++' | tr '\n' ' ')"
[ -n "$BUCKETS" ] || die "至少要指定一個 bucket"

PLATFORM_CONFIG="$(cd "$SCRIPT_DIR/.." && pwd)/platform-config"
MODULE_DIR="$PLATFORM_CONFIG/module/00-minio"
[ -d "$MODULE_DIR" ] || die "找不到 platform-config/module/00-minio"

TMPD="$(mktemp -d 2>/dev/null || echo "/tmp/minio.$$")"
trap 'rm -rf "$TMPD"' EXIT

# ==== Step 0：前置檢查 ====
# 目的：檢查 StorageClass、既有 Namespace 歸屬與 oc 登入。
step "Step 0：前置檢查（StorageClass / 既有資源歸屬）"
require_oc_login
preflight_storage "$STORE_SIZE" "$STORE_SC" || FAILED=$((FAILED+1))
[ "$FAILED" -gt 0 ] && module_finish "$MODULE_NAME"

if oc get namespace minio-dev >/dev/null 2>&1; then
  owner="$(managed_label "" namespace minio-dev)"
  if [ "$owner" = "$MANAGED_VAL" ]; then
    pass "Namespace minio-dev 已存在且由本專案管理 → 沿用"
  else
    warn "Namespace minio-dev 已存在但非本專案管理（managed-by=${owner:-無}）→ 本次將接管並補上標籤"
  fi
fi

# ==== Step 1：Namespace / Secret / Service / Route ====
# 目的：套用 MinIO 的基礎資源與對外 console Route。
step "Step 1：Namespace / Secret / Service / Route"
for f in namespace.yaml secret-minio-info.yaml service.yaml route.yaml; do
  run oc apply -f "$MODULE_DIR/$f" || die "套用 $f 失敗"
  pass "已套用 $f"
done

# ==== Step 2：PVC + Deployment ====
# 目的：以 CLI 參數渲染 StorageClass / 容量 / 映像後套用。
step "Step 2：PVC + Deployment（渲染 StorageClass / 容量 / 映像）"
render_key "$MODULE_DIR/pvc.yaml.tmpl" "$TMPD/pvc.yaml" \
  STORE_SC="$STORE_SC" STORE_SIZE="$STORE_SIZE" \
  || die "PVC 模板渲染失敗（可能有未代入的佔位符）"
render_key "$MODULE_DIR/deployment.yaml.tmpl" "$TMPD/deployment.yaml" \
  MINIO_IMAGE="$MINIO_IMAGE" MINIO_PULL_POLICY="$MINIO_PULL_POLICY" \
  || die "Deployment 模板渲染失敗"
run oc apply -f "$TMPD/pvc.yaml"      || die "套用 PVC 失敗"
pass "已套用 PVC minio-volume（${STORE_SIZE} / ${STORE_SC}）"
run oc apply -f "$TMPD/deployment.yaml" || die "套用 Deployment 失敗"
pass "已套用 Deployment minio（image=$MINIO_IMAGE）"

# ==== Step 3：等待 MinIO 就緒 ====
# 目的：等待 Deployment minio 可用；逾時則列出 PVC/Pod 排查方向。
step "Step 3：等待 MinIO 就緒"
if ! wait_deployment minio-dev minio 240; then
  fail "MinIO Deployment 未就緒"
  info "排查：oc get pods -n minio-dev；oc describe pvc minio-volume -n minio-dev（PVC Pending 多為 SC 或容量問題）"
  info "      oc logs -n minio-dev deploy/minio --tail=50"
  FAILED=$((FAILED+1)); module_finish "$MODULE_NAME"
fi
pass "MinIO 已就緒"

# ==== Step 4：建立 bucket ====
# 目的：刪除並重建 bucket Job，確保 mc mb --ignore-existing 真的執行。
step "Step 4：建立 bucket（${BUCKETS}）"
# Job 不可原地更新 → 先刪再建，確保重跑時真的重跑一次
if oc get job minio-create-bucket -n minio-dev >/dev/null 2>&1; then
  run oc delete job minio-create-bucket -n minio-dev --ignore-not-found --wait=true || true
  info "已刪除舊的 bucket Job（Job 的 spec 不可變更）"
fi
render_key "$MODULE_DIR/job-create-bucket.yaml.tmpl" "$TMPD/job.yaml" \
  MINIO_TOOLS_IMAGE="$TOOLS_IMAGE" BUCKETS="$BUCKETS" \
  || die "Job 模板渲染失敗"
run oc apply -f "$TMPD/job.yaml" || die "套用 bucket Job 失敗"
if wait_until "bucket Job 完成" 180 \
     bash -c 'oc wait --for=condition=complete job/minio-create-bucket -n minio-dev --timeout=10s >/dev/null 2>&1'; then
  pass "bucket 已建立"
  if [ "$DRY_RUN" = false ]; then
    oc logs -n minio-dev job/minio-create-bucket --tail=20 2>/dev/null | sed 's/^/     /' || true
  fi
else
  fail "bucket Job 未完成"
  info "查看：oc logs -n minio-dev job/minio-create-bucket"
  info "      oc get pods -n minio-dev -l app.kubernetes.io/component=bucket-init"
  FAILED=$((FAILED+1))
fi

# ==== Step 5：驗證彙總 ====
# 目的：輸出 Deployment / PVC / S3 endpoint / console / buckets。
step "Step 5：驗證彙總"
S3_ENDPOINT="$(oc get secret minio-info -n minio-dev -o jsonpath='{.data.AWS_S3_ENDPOINT}' 2>/dev/null | base64 -d 2>/dev/null || true)"
ROUTE_HOST="$(oc get route minio -n minio-dev -o jsonpath='{.spec.host}' 2>/dev/null || true)"
PVC_PHASE="$(oc get pvc minio-volume -n minio-dev -o jsonpath='{.status.phase}' 2>/dev/null || true)"
READY="$(oc get deploy minio -n minio-dev -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
printf '%-30s %s\n' "Namespace"                 "minio-dev"
printf '%-30s %s\n' "Deployment minio"          "${READY:-0}/1"
printf '%-30s %s\n' "PVC minio-volume"          "${PVC_PHASE:-未知}"
printf '%-30s %s\n' "S3 endpoint（叢集內）"     "${S3_ENDPOINT:-未知}"
printf '%-30s %s\n' "Console（對外）"           "${ROUTE_HOST:+https://$ROUTE_HOST}"
printf '%-30s %s\n' "Buckets"                   "${BUCKETS}"
if [ "$DRY_RUN" = false ] && [ "${PVC_PHASE:-}" != "Bound" ]; then
  warn "PVC 尚未 Bound（目前 ${PVC_PHASE:-未知}）→ 檢查 StorageClass 與容量"
fi
info "其他模組取用方式：Secret minio-dev/minio-info（AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY / AWS_S3_ENDPOINT）"

module_finish "$MODULE_NAME"
