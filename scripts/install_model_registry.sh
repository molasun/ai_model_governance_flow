#!/usr/bin/env bash
# install_model_registry.sh — optional 模組 01：Model Registry（含獨立 PostgreSQL）
#
# 目的：
#   建立 Model Registry 實例（user-registry）與專屬 PostgreSQL。
#   治理流水線的 register / update-registry 步驟依賴此模組；未安裝時應跳過該步驟。
#
# 前置：
#   RHOAI operator 已安裝，且 DataScienceCluster 的 Model Registry 組件為 Managed
#   （RHOAI 3.5：modelregistry；3.6：aiHub；instancesNamespace=rhoai-model-registries）。
#   若為 Removed：加 --enable-dsc 由本腳本開啟；不加則失敗並提示指令。
#
# 使用方式：
#   bash scripts/install_model_registry.sh
#   bash scripts/install_model_registry.sh --size 30Gi --storage-class gp3-csi --db-password 'xxx'
#   bash scripts/install_model_registry.sh --dry-run
#   bash scripts/install_model_registry.sh --enable-dsc
#   bash scripts/install_model_registry.sh --dsc-profile rhoai-3.6 --enable-dsc
#   bash scripts/install_model_registry.sh --server https://api.x:6443 --token <tkn> [--insecure]
#
# 參數：
#   --size <capacity>      PG 的 PVC 大小；預設 20Gi。
#   --storage-class <SC>   指定 StorageClass；預設取叢集 default SC。
#   --db-password <pw>     PG 密碼；預設 registry-demo-pg，會寫入兩份 Secret。
#   --enable-dsc           Model Registry 組件不是 Managed 時，以欄位級 patch 開啟。
#   --dsc-profile <profile> DSC 分支：rhoai-3.5（modelregistry）／rhoai-3.6（aiHub）；
#                          未指定時依 served API version 自動判斷。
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
#   DSC_PROFILE            DSC 分支（rhoai-3.5／rhoai-3.6）；CLI 優先。
#   NO_COLOR               設為非空值時停用 ANSI 顏色。
#   TMPDIR                 rendered manifest 的暫存目錄；預設 /tmp。
#
# 依賴：
#   source-time：
#     lib/module-common.sh   pass / fail / warn / info / step / die / run /
#                            wait_until / render_key / managed_label /
#                            require_oc_login / require_crd / preflight_storage /
#                            wait_deployment / module_finish。
#     lib/k8s-check.sh       operator_ready / csv_line。
#     lib/dsc.sh             dsc_enable / dsc_flush / dsc_wait_crd。
#   執行期命令：
#     oc、sed、awk、grep、head、tr、mktemp、rm、sleep；PG Pod 內 pg_isready。
#   platform-config：
#     platform-config/module/01-model-registry、module/_shared/postgres.yaml.tmpl。
#
# 產出：
#   Namespace model-registries-db / rhoai-model-registries
#   PostgreSQL user-registry-db（獨立實例）
#   ModelRegistry user-registry（Service 8443 + Route 443）
#
# 副作用：
#   建立／更新 Namespace、PostgreSQL、ModelRegistry；可能 patch DSC modelregistry 欄位。
#   --dry-run 只印變更命令，但仍做認證與唯讀檢查。
#
# 退出碼：
#   0 = 完成（允許 WARN）；1 = 參數錯誤、認證失敗或必要階段失敗。
#
# 相關文件：
#   scripts/README.md 的腳本清單
#   docs/design/script-standards.md
set -uo pipefail

MODULE_NAME="model-registry"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ==== 共用層 ====
# 目的：載入 optional 模組的輸出、等待、模板、歸屬與前置檢查函式。
# 依賴：lib/module-common.sh。
# shellcheck source=/dev/null
source "$SCRIPT_DIR/lib/module-common.sh"

# ==== 參數解析 ====
# 目的：解析 CLI；CLI 優先於 OC_SERVER/OC_TOKEN 與 ENABLE_DSC。
# 依賴：die、PG_* / MR_* / ENABLE_DSC / DRY_RUN / SERVER / TOKEN。
PG_NS="model-registries-db"
PG_APP="user-registry-db"
PG_DB="registry"
PG_USER="registry"
PG_PASSWORD="registry-demo-pg"
PG_SIZE="20Gi"
PG_SC=""
PG_IMAGE="registry.redhat.io/rhel9/postgresql-16@sha256:3943bfa5de044d8f033df148c0409ed826171b779f3cf3ddf537a1914960ab57"
MR_NS="rhoai-model-registries"
MR_NAME="user-registry"

SERVER="${OC_SERVER:-}"; TOKEN="${OC_TOKEN:-}"; INSECURE=false
DRY_RUN=false
ENABLE_DSC="${ENABLE_DSC:-false}"
DSC_PROFILE="${DSC_PROFILE:-}"

while [ $# -gt 0 ]; do
  case "$1" in
    --size)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--size 需要一個容量（例 20Gi）"
      PG_SIZE="$2"; shift 2 ;;
    --storage-class)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--storage-class 需要一個 StorageClass 名稱"
      PG_SC="$2"; shift 2 ;;
    --db-password)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--db-password 需要一個密碼"
      PG_PASSWORD="$2"; shift 2 ;;
    --dry-run)        DRY_RUN=true; shift ;;
    --enable-dsc)     ENABLE_DSC=true; shift ;;
    --dsc-profile)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--dsc-profile 需要 rhoai-3.5 或 rhoai-3.6"
      case "$2" in
        rhoai-3.5|rhoai-3.6) DSC_PROFILE="$2"; shift 2 ;;
        *) die "--dsc-profile 只接受 rhoai-3.5 或 rhoai-3.6（目前：$2）" ;;
      esac ;;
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
MODULE_DIR="$PLATFORM_CONFIG/module/01-model-registry"
PG_TMPL="$PLATFORM_CONFIG/module/_shared/postgres.yaml.tmpl"
[ -d "$MODULE_DIR" ] || die "找不到 platform-config/module/01-model-registry"
[ -f "$PG_TMPL" ] || die "找不到 platform-config/module/_shared/postgres.yaml.tmpl"

# shellcheck source=/dev/null
source "$SCRIPT_DIR/lib/k8s-check.sh"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/lib/dsc.sh"

TMPD="$(mktemp -d 2>/dev/null || echo "/tmp/mr.$$")"
trap 'rm -rf "$TMPD"' EXIT

# Model Registry 就緒判斷（不同版本可能只給 Available 或只給 Ready）
#   ① 優先看 CR 的 conditions
#   ② 有些 RHOAI 版本的 ModelRegistry CR 根本不回報 conditions
#      → 退而檢查 operator 建出的 Deployment（名稱同 CR）是否有可用副本，
#        否則會明明服務已可用（pods 2/2 Running）卻等滿 300 秒後誤報 FAIL
# mr_ready
# 目的：判斷 ModelRegistry user-registry 是否可用。
# 參數：無；使用 $MR_NS / $MR_NAME。
# 回傳：0 = conditions 有 Available/Ready=True，或 Deployment 有可用副本；1 = 尚未。
# 依賴：oc。
mr_ready() {
  local st dep
  st="$(oc get modelregistry "$MR_NAME" -n "$MR_NS" \
        -o jsonpath='{range .status.conditions[*]}{.type}={.status}{" "}{end}' 2>/dev/null)"
  case "$st" in
    *Available=True*|*Ready=True*) return 0 ;;
  esac
  # 有 conditions 但都不是 True → 確實還沒就緒，不可用 Deployment 掩蓋
  [ -n "$st" ] && return 1
  dep="$(oc get deploy "$MR_NAME" -n "$MR_NS" -o jsonpath='{.status.availableReplicas}' 2>/dev/null)"
  case "$dep" in
    ''|0) return 1 ;;
  esac
  return 0
}

# ==== Step 0：前置檢查 ====
# 目的：檢查 DSC modelregistry 開關、operator/CRD 與 StorageClass。
step "Step 0：前置檢查（DSC 組件 / operator / CRD / StorageClass）"
require_oc_login

_resolved_profile="$(dsc_profile_resolve "$DSC_PROFILE")"; _profile_rc=$?
if [ "$_profile_rc" -ne 0 ]; then
  if [ "$_profile_rc" -eq 2 ]; then
    die "DSC_PROFILE 無效：${DSC_PROFILE}（只接受 rhoai-3.5 或 rhoai-3.6）"
  fi
  die "無法判斷 DataScienceCluster API version；請用 --dsc-profile rhoai-3.5|rhoai-3.6 明確指定"
fi
DSC_PROFILE="$_resolved_profile"
REGISTRY_COMPONENT="$(dsc_registry_component "$DSC_PROFILE")"
REGISTRY_FIELD="$(dsc_registry_field "$DSC_PROFILE")"
info "DSC profile=$DSC_PROFILE，Model Registry 組件路徑=$REGISTRY_FIELD"

if operator_ready rhods >/dev/null 2>&1; then
  pass "RHOAI operator 已就緒（CSV Succeeded）"
else
  warn "找不到 rhods-operator 的 Succeeded CSV（若使用其他安裝方式可忽略）"
fi

# DSC 增量開關：Model Registry 在 3.5 是 components.modelregistry，
#   在 3.6 是 components.aiHub。
#   已為 Managed → 只確認，不登記歸屬（cleanup 不會關掉不是本模組開的組件）
#   否則需 --enable-dsc：以欄位級 merge patch 開啟，並記錄原值供 cleanup 還原
dsc_enable registry "$REGISTRY_FIELD" || FAILED=$((FAILED+1))
dsc_flush || FAILED=$((FAILED+1))
[ "$FAILED" -gt 0 ] && module_finish "$MODULE_NAME"

if [ "$DRY_RUN" = true ] && [ "$DSC_LAST_ACTION" = "pending" ]; then
  info "[dry-run] 略過 CRD 檢查（${REGISTRY_COMPONENT} 開關尚未實際套用）"
else
  dsc_wait_crd modelregistries.modelregistry.opendatahub.io 300 || true
  require_crd modelregistries.modelregistry.opendatahub.io \
    "確認 DataScienceCluster 的 ${REGISTRY_COMPONENT}.managementState=Managed：oc get dsc default-dsc -o yaml" \
    || FAILED=$((FAILED+1))
fi
preflight_storage "$PG_SIZE" "$PG_SC" || FAILED=$((FAILED+1))
[ "$FAILED" -gt 0 ] && module_finish "$MODULE_NAME"

# ==== Step 1：Namespace ====
# 目的：建立 PostgreSQL 與 Model Registry 的 namespace。
step "Step 1：Namespace（model-registries-db / rhoai-model-registries）"
run oc apply -f "$MODULE_DIR/namespace-db.yaml"       || die "套用 namespace-db.yaml 失敗"
run oc apply -f "$MODULE_DIR/namespace-registry.yaml" || die "套用 namespace-registry.yaml 失敗"
pass "Namespace 已就緒"
info "rhoai-model-registries 必須等於 DSC 的 ${REGISTRY_COMPONENT} namespace（3.5 registriesNamespace／3.6 instancesNamespace）"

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
  info "      PVC 若 Pending：oc describe pvc ${PG_APP}-metadata -n $PG_NS"
  FAILED=$((FAILED+1)); module_finish "$MODULE_NAME"
fi

# ==== Step 3：ModelRegistry ====
# 目的：套用 ModelRegistry CR，等待 conditions 或 Deployment 可用。
step "Step 3：ModelRegistry（${MR_NAME}）"
render_key "$MODULE_DIR/model-registry.yaml.tmpl" "$TMPD/model-registry.yaml" \
  PG_PASSWORD="$PG_PASSWORD" MANAGED_VAL="$MANAGED_VAL" \
  || die "ModelRegistry 模板渲染失敗"
run oc apply -f "$TMPD/model-registry.yaml" || die "套用 ModelRegistry 失敗"
pass "已套用 ModelRegistry（skipDBCreation=true，資料庫由 PG 初始化）"

if wait_until "ModelRegistry 就緒" 300 mr_ready; then
  pass "ModelRegistry 已就緒"
else
  fail "ModelRegistry 未就緒"
  info "目前 conditions（空白 = 此版本 CR 不回報 conditions）："
  oc get modelregistry "$MR_NAME" -n "$MR_NS" \
    -o jsonpath='{range .status.conditions[*]}     {.type}={.status} reason={.reason} msg={.message}{"\n"}{end}' 2>/dev/null || true
  info "目前 Deployment："
  oc get deploy "$MR_NAME" -n "$MR_NS" 2>/dev/null || true
  info "排查：oc get pods -n $MR_NS"
  info "      operator 在 redhat-ods-applications：oc get pods -n redhat-ods-applications | grep -i model-registry"
  FAILED=$((FAILED+1))
fi

# ==== Step 4：驗證彙總 ====
# 目的：輸出 ModelRegistry、PostgreSQL、Service 與 Route 狀態。
step "Step 4：驗證彙總"
MR_ROUTE="$(oc get modelregistry "$MR_NAME" -n "$MR_NS" -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null || true)"
MR_REPLICAS="$(oc get deploy "$MR_NAME" -n "$MR_NS" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
# Route 要挑「指向 user-registry Service」的那條；命名空間內還有 model-catalog 的 Route，
# 直接取第一條會顯示錯誤的主機名（曾把 model-catalog 當成 registry 的 Route）
REST_HOST="$(oc get route -n "$MR_NS" -o jsonpath='{range .items[*]}{.spec.to.name}{" "}{.spec.host}{"\n"}{end}' 2>/dev/null \
  | awk -v svc="$MR_NAME" '$1 ~ svc { print $2; exit }')"
[ -z "$REST_HOST" ] && REST_HOST="$(oc get route -n "$MR_NS" -o jsonpath='{range .items[*]}{.spec.host}{"\n"}{end}' 2>/dev/null | head -1 || true)"
printf '%-32s %s\n' "ModelRegistry" "$MR_NAME（Available=${MR_ROUTE:-未回報}，Deployment ready=${MR_REPLICAS:-0}）"
printf '%-32s %s\n' "ModelRegistry namespace" "$MR_NS"
printf '%-32s %s\n' "PostgreSQL" "$PG_APP（ns=$PG_NS）"
printf '%-32s %s\n' "Service（REST / gRPC）" "user-registry.$MR_NS.svc:8080 / :9090"
printf '%-32s %s\n' "Route（kubeRBACProxy）" "${REST_HOST:-尚未產生（等 operator）}"
info "供流水線取用：serviceRoute 產生的 URL 需帶 bearer token（oc whoami -t）"

module_finish "$MODULE_NAME"
