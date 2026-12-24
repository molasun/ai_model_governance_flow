#!/usr/bin/env bash
# install_evalhub.sh — optional 模組 03：EvalHub（含獨立 PostgreSQL）
#
# 目的：
#   建立模型評測服務 EvalHub 與專屬 PostgreSQL。
#   治理流水線的 benchmark / 安全掃描步驟依賴此模組；未安裝時應跳過該步驟。
#
# 前置：
#   RHOAI 3.5／3.6 已安裝，且 DataScienceCluster 的 trustyai 為 Managed（提供 EvalHub CRD）。
#   若為 Removed：加 --enable-dsc 由本腳本開啟；不加則失敗並提示指令。
#
# 使用方式：
#   bash scripts/install_evalhub.sh
#   bash scripts/install_evalhub.sh --size 16Gi --storage-class gp3-csi --db-password 'xxx'
#   bash scripts/install_evalhub.sh --dry-run
#   bash scripts/install_evalhub.sh --enable-dsc
#   bash scripts/install_evalhub.sh --server https://api.x:6443 --token <tkn> [--insecure]
#
# 參數：
#   --size <capacity>      PG 的 PVC 大小；預設 8Gi。
#   --storage-class <SC>   指定 StorageClass；預設取叢集 default SC。
#   --db-password <pw>     PG 密碼；預設 evalhub-demo-pg，須為 URL 安全字元。
#   --enable-dsc           trustyai 不是 Managed 時，以欄位級 patch 開啟。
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
#                            require_crd / preflight_storage /
#                            wait_deployment / module_finish。
#     lib/dsc.sh             dsc_enable / dsc_flush / dsc_wait_crd。
#   執行期命令：
#     oc、sed、awk、grep、head、mktemp、rm、sleep；PG Pod 內 pg_isready。
#   platform-config：
#     platform-config/module/03-evalhub、module/_shared/postgres.yaml.tmpl。
#
# 產出：
#   Namespace evalhub、PostgreSQL evalhub-postgres、Secret evalhub-db-credentials、
#   EvalHub CR evalhub。
#
# 副作用：
#   建立／更新 Namespace、PostgreSQL、Secret 與 EvalHub CR；可能 patch DSC trustyai 欄位。
#   --dry-run 只印變更命令，但仍做認證與唯讀檢查。
#
# 與原測試流程的差異：
#   - 不再使用 bitnami/postgresql helm chart（全專案只用 oc），PG 改用統一模板。
#   - db-url 與 PG 密碼由同一變數渲染，避免兩處不一致。
#
# 退出碼：
#   0 = 完成（允許 WARN）；1 = 參數錯誤、認證失敗或必要階段失敗。
#
# 相關文件：
#   scripts/README.md 的腳本清單
#   docs/design/script-standards.md
set -uo pipefail

MODULE_NAME="evalhub"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ==== 共用層 ====
# 目的：載入 optional 模組的輸出、等待、模板與前置檢查函式。
# 依賴：lib/module-common.sh。
# shellcheck source=/dev/null
source "$SCRIPT_DIR/lib/module-common.sh"

# ==== 參數解析 ====
# 目的：解析 CLI；CLI 優先於 OC_SERVER/OC_TOKEN 與 ENABLE_DSC。
# 依賴：die、PG_* / ENABLE_DSC / DRY_RUN / SERVER / TOKEN。
PG_NS="evalhub"
PG_APP="evalhub-postgres"
PG_DB="evalhub"
PG_USER="evalhub"
PG_PASSWORD="evalhub-demo-pg"
PG_SIZE="8Gi"
PG_SC=""
PG_IMAGE="registry.redhat.io/rhel9/postgresql-16@sha256:3943bfa5de044d8f033df148c0409ed826171b779f3cf3ddf537a1914960ab57"

SERVER="${OC_SERVER:-}"; TOKEN="${OC_TOKEN:-}"; INSECURE=false
DRY_RUN=false
ENABLE_DSC="${ENABLE_DSC:-false}"

while [ $# -gt 0 ]; do
  case "$1" in
    --size)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--size 需要一個容量（例 8Gi）"
      PG_SIZE="$2"; shift 2 ;;
    --storage-class)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--storage-class 需要一個 StorageClass 名稱"
      PG_SC="$2"; shift 2 ;;
    --db-password)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--db-password 需要一個密碼"
      PG_PASSWORD="$2"; shift 2 ;;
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
MODULE_DIR="$PLATFORM_CONFIG/module/03-evalhub"
PG_TMPL="$PLATFORM_CONFIG/module/_shared/postgres.yaml.tmpl"
[ -d "$MODULE_DIR" ] || die "找不到 platform-config/module/03-evalhub"
[ -f "$PG_TMPL" ] || die "找不到 platform-config/module/_shared/postgres.yaml.tmpl"

# shellcheck source=/dev/null
source "$SCRIPT_DIR/lib/dsc.sh"

TMPD="$(mktemp -d 2>/dev/null || echo "/tmp/evalhub.$$")"
trap 'rm -rf "$TMPD"' EXIT

# evalhub_ready
# 目的：判斷 EvalHub CR 是否可用。
# 參數：無；使用 $PG_NS。
# 回傳：0 = Ready=True，或 Deployment 有可用副本；1 = 尚未。
# 依賴：oc、grep。
evalhub_ready() {
  local st
  st="$(oc get evalhub evalhub -n "$PG_NS" -o jsonpath='{range .status.conditions[*]}{.type}={.status}{" "}{end}' 2>/dev/null)"
  case "$st" in *Ready=True*) return 0 ;; esac
  # 沒有 conditions 的版本：退而檢查 Deployment
  oc get deploy evalhub -n "$PG_NS" -o jsonpath='{.status.availableReplicas}' 2>/dev/null | grep -q '^[1-9]'
}

# ==== Step 0：前置檢查 ====
# 目的：檢查 DSC trustyai 開關、EvalHub CRD 與 StorageClass。
step "Step 0：前置檢查（DSC 組件 / CRD / StorageClass）"
require_oc_login

# DSC 增量開關：EvalHub CRD 由 trustyai 元件提供，需 spec.components.trustyai=Managed
#   已為 Managed → 只確認，不登記歸屬；否則需 --enable-dsc（記錄原值，cleanup 還原）
dsc_enable evalhub components.trustyai.managementState || FAILED=$((FAILED+1))
dsc_flush || FAILED=$((FAILED+1))
[ "$FAILED" -gt 0 ] && module_finish "$MODULE_NAME"

if [ "$DRY_RUN" = true ] && [ "$DSC_LAST_ACTION" = "pending" ]; then
  info "[dry-run] 略過 CRD 檢查（trustyai 開關尚未實際套用）"
else
  dsc_wait_crd evalhubs.trustyai.opendatahub.io 300 || true
  require_crd evalhubs.trustyai.opendatahub.io \
    "EvalHub CRD 由 RHOAI 的 trustyai 元件提供；確認 DataScienceCluster 的 trustyai.managementState=Managed" \
    || FAILED=$((FAILED+1))
fi
preflight_storage "$PG_SIZE" "$PG_SC" || FAILED=$((FAILED+1))
[ "$FAILED" -gt 0 ] && module_finish "$MODULE_NAME"

# ==== Step 1：Namespace ====
# 目的：建立 evalhub namespace 與 evalhub.trustyai.io/managed 標籤。
step "Step 1：Namespace evalhub（含 evalhub.trustyai.io/managed 標籤）"
run oc apply -f "$MODULE_DIR/namespace.yaml" || die "套用 namespace.yaml 失敗"
pass "Namespace evalhub 已就緒（label: evalhub.trustyai.io/managed=true）"

# ==== Step 2：PostgreSQL ====
# 目的：渲染並套用獨立 PostgreSQL，等待 Deployment 與 pg_isready。
step "Step 2：PostgreSQL（獨立實例 ${PG_APP}）"
render_key "$PG_TMPL" "$TMPD/postgres.yaml" \
  PG_NS="$PG_NS" PG_APP="$PG_APP" PG_DB="$PG_DB" PG_USER="$PG_USER" \
  PG_PASSWORD="$PG_PASSWORD" PG_SIZE="$PG_SIZE" PG_SC="$STORE_SC" \
  PG_IMAGE="$PG_IMAGE" MANAGED_VAL="$MANAGED_VAL" \
  || die "PostgreSQL 模板渲染失敗"
run oc apply -f "$TMPD/postgres.yaml" || die "套用 PostgreSQL 失敗"
pass "已套用 PostgreSQL（${PG_SIZE} / ${STORE_SC}）"

if wait_deployment "$PG_NS" "$PG_APP" 240; then
  pass "PostgreSQL 已就緒"
  if [ "$DRY_RUN" = false ]; then
    if oc exec -n "$PG_NS" "deploy/$PG_APP" -- pg_isready -U "$PG_USER" -d "$PG_DB" >/dev/null 2>&1; then
      pass "pg_isready 連線正常（db=$PG_DB, user=$PG_USER）"
    else
      warn "pg_isready 未通過（可能仍在啟動中）"
    fi
  fi
else
  fail "PostgreSQL 未就緒"
  info "排查：oc get pods -n $PG_NS；oc logs -n $PG_NS deploy/$PG_APP --tail=50"
  FAILED=$((FAILED+1)); module_finish "$MODULE_NAME"
fi

# ==== Step 3：資料庫 Secret + EvalHub CR ====
# 目的：以同一組 PG 變數渲染 db-url Secret，再套用 EvalHub CR。
step "Step 3：資料庫連線 Secret + EvalHub CR"
render_key "$MODULE_DIR/secret-evalhub-db.yaml.tmpl" "$TMPD/secret-db.yaml" \
  PG_USER="$PG_USER" PG_PASSWORD="$PG_PASSWORD" PG_APP="$PG_APP" PG_DB="$PG_DB" \
  MANAGED_VAL="$MANAGED_VAL" \
  || die "db-url Secret 模板渲染失敗"
run oc apply -f "$TMPD/secret-db.yaml" || die "套用資料庫 Secret 失敗"
pass "已套用 Secret evalhub/evalhub-db-credentials（db-url 與 PG 同源）"
run oc apply -f "$MODULE_DIR/evalhub.yaml" || die "套用 EvalHub CR 失敗"
pass "已套用 EvalHub CR（providers/collections 見清單檔）"

# ==== Step 4：等待 EvalHub 就緒 ====
# 目的：等待 Ready=True 或 Deployment 有可用副本；逾時列出 conditions 與 Pod。
step "Step 4：等待 EvalHub 就緒"
if wait_until "EvalHub 就緒" 300 evalhub_ready; then
  pass "EvalHub 已就緒"
else
  fail "EvalHub 未就緒"
  info "目前 conditions："
  oc get evalhub evalhub -n "$PG_NS" \
    -o jsonpath='{range .status.conditions[*]}     {.type}={.status} reason={.reason} msg={.message}{"\n"}{end}' 2>/dev/null || true
  info "排查：oc get pods -n $PG_NS；oc logs -n $PG_NS deploy/evalhub --tail=50"
  info "      若 CR 因不支援的 provider/collection 被拒 → 編輯清單檔後重跑"
  FAILED=$((FAILED+1))
fi

# ==== Step 5：驗證彙總 ====
# 目的：輸出 Namespace、PostgreSQL、EvalHub Deployment、URL 與資料庫連線。
step "Step 5：驗證彙總"
ROUTE_HOST="$(oc get route -n "$PG_NS" -o jsonpath='{range .items[*]}{.spec.host}{"\n"}{end}' 2>/dev/null | head -1 || true)"
READY="$(oc get deploy evalhub -n "$PG_NS" -o jsonpath='{.status.availableReplicas}' 2>/dev/null || true)"
printf '%-30s %s\n' "Namespace"          "$PG_NS"
printf '%-30s %s\n' "PostgreSQL"         "$PG_APP（${PG_SIZE}）"
printf '%-30s %s\n' "EvalHub Deployment" "${READY:-0}/1"
printf '%-30s %s\n' "EvalHub URL"        "${ROUTE_HOST:+https://$ROUTE_HOST}"
printf '%-30s %s\n' "資料庫連線"          "postgres://$PG_USER:***@$PG_APP.evalhub.svc:5432/$PG_DB"
info "驗證 API：curl -sk -H \"Authorization: Bearer \$(oc whoami -t)\" -H \"X-Tenant: evalhub\" \\"
info "            \"${ROUTE_HOST:+https://$ROUTE_HOST}/api/v1/evaluations/providers\" | jq ."

module_finish "$MODULE_NAME"
