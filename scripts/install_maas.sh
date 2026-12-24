#!/usr/bin/env bash
# install_maas.sh — 部署 MaaS 平台前置（PostgreSQL + RHOAI 3.5／3.6 MaaS 組件配置）
#
# 目的：
#   建立 PostgreSQL 與兩個 namespace 的連線 Secret，套用 RHOAI 3.5／3.6 的 MaaS 組件開關、
#   Dashboard 與 HardwareProfile，並驗證 MaaS CRD、maas-api 與對外健康端點。
#
# 架構重點：
#   - PostgreSQL 在 redhat-ods-applications；MaaS API 在 redhat-ai-gateway-infra（不同 ns）
#   - 連線用完整 Service DNS：postgres.redhat-ods-applications.svc:5432
#   - 兩個同名 Secret maas-db-config 分置兩 ns（MaaS controller 依固定名查找）
#   - Step 5 套用 02-rhoai；Step 6 等待 MaaS CRD 與 DSC Ready
#
# 使用方式：
#   bash scripts/install_maas.sh
#   POSTGRES_PASSWORD='MyS3cret!' bash scripts/install_maas.sh
#   bash scripts/install_maas.sh --postgres-user maas --postgres-db maas
#   bash scripts/install_maas.sh --dsc-profile rhoai-3.6
#   bash scripts/install_maas.sh --upto 4
#   bash scripts/install_maas.sh --dry-run
#   bash scripts/install_maas.sh --server https://api.x:6443 --token <tkn> [--insecure]
#
# 參數：
#   --postgres-user <name>        PostgreSQL 使用者；預設 maas。
#   --postgres-password <value>   PostgreSQL 密碼；預設 password（生產必改）。
#   --postgres-db <name>          PostgreSQL 資料庫；預設 maas。
#   --dsc-profile <profile>       DSC manifest 分支：rhoai-3.5／rhoai-3.6；未指定時依 served API version 自動判斷。
#   --upto <0-7>                  只執行到指定階段；預設 7。階段 7 驗證仍會執行。
#   --dry-run                     只印出變更命令；仍會做認證與唯讀檢查。
#   --server <url>                Kubernetes API server；優先於 OC_SERVER。
#   --token <token>               API token；優先於 OC_TOKEN。
#   --insecure                    跳過 TLS 憑證驗證；僅適用測試／示範叢集。
#   -h, --help                    顯示本 header。
#   未知參數會 FAIL 並以退出碼 1 結束。
#
# 環境變數：
#   OC_SERVER / OC_TOKEN          未給 CLI 參數時的認證來源。
#   POSTGRES_USER                 PostgreSQL 使用者；CLI 優先。
#   POSTGRES_PASSWORD             PostgreSQL 密碼；CLI 優先。
#   POSTGRES_DB                   PostgreSQL 資料庫；CLI 優先。
#   DSC_PROFILE                   DSC 分支（rhoai-3.5／rhoai-3.6）；CLI 優先。
#   POSTGRES_HOST                 PostgreSQL Service DNS；預設 postgres.<ns>.svc。
#   POSTGRES_PORT                 PostgreSQL port；預設 5432。
#   CLUSTER_DOMAIN                覆寫自動取得的叢集網域。
#   MAAS_HOSTNAME                 覆寫預設 maas.<CLUSTER_DOMAIN>。
#   TMPDIR                        rendered manifest 暫存目錄；預設 /tmp。
#   NO_COLOR                      設為非空值時停用 ANSI 顏色。
#
# 依賴：
#   source-time：
#     lib/auth.sh        oc_login_required；需要 SERVER / TOKEN / INSECURE / die。
#     lib/k8s-check.sh   operator_ready / crd_exists。
#     lib/dsc.sh         dsc_reconcile_owned（DSC 欄位歸屬還原）。
#   執行期命令：
#     oc、sed、awk、grep、head、tr、wc、mktemp、mkdir、rm、sleep、curl。
#   叢集內命令：
#     pg_isready（在 PostgreSQL Pod 內執行）。
#   platform-config：
#     platform-config/maas/01-postgresql、02-rhoai。
#
# 歸屬治理（與 cleanup.sh 的契約）：
#   本流程新建的資源帶 managed-by=ai-model-governance-flow；cleanup 據此刪除。
#   既有同名資源由其他流程管理時，apply_managed 會拒絕覆蓋並中止。
#   DSC / OdhDashboardConfig 只做欄位覆蓋，帶 modified-by annotation；DSCInitialization 不動。
#
# 副作用：
#   建立／更新 Namespace、Secrets、PVC、Service、Deployment、DSC、Dashboard 與 HardwareProfile；
#   可能 patch DSC 欄位。使用臨時 kubeconfig 與 rendered 暫存目錄，trap cleanup 刪除。
#   --dry-run 不應修改叢集；但仍會做唯讀查詢與認證。
#
# 輸出：
#   各階段 PASS / WARN / FAIL，以及 Step 7 的 PostgreSQL、MaaS 與端點驗證彙總。
#
# 退出碼：
#   0 = 完成（允許 WARN）；1 = 參數錯誤、認證失敗或必要階段失敗。
#
# 相關文件：
#   scripts/README.md#install_maassh
#   docs/design/script-standards.md
set -uo pipefail

PC=""
UPTO=7; DRY_RUN=false
DSC_PROFILE="${DSC_PROFILE:-}"
SERVER="${OC_SERVER:-}"; TOKEN="${OC_TOKEN:-}"; INSECURE=false
POSTGRES_USER="${POSTGRES_USER:-maas}"
POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-password}"
POSTGRES_DB="${POSTGRES_DB:-maas}"
POSTGRES_NS="redhat-ods-applications"
GATEWAY_NS="redhat-ai-gateway-infra"
POSTGRES_HOST="${POSTGRES_HOST:-postgres.${POSTGRES_NS}.svc}"
POSTGRES_PORT="${POSTGRES_PORT:-5432}"

# ==== 共用輸出與狀態 ====
# pass/fail/warn/info <message>
# 目的：統一的 PASS / FAIL / WARN / INFO 輸出格式。
# 依賴：C_* 顏色變數。
pass() { printf '%b[PASS]%b %s\n' "$C_PASS" "$C_RESET" "$1"; }
fail() { printf '%b[FAIL]%b %s\n' "$C_FAIL" "$C_RESET" "$1"; }
warn() { printf '%b[WARN]%b %s\n' "$C_WARN" "$C_RESET" "$1"; }
info() { printf '%b  →%b %s\n' "$C_INFO" "$C_RESET" "$1"; }

# step <title>
# 目的：印出階段標題。
step() { printf '\n%b=== %s ===%b\n' "$C_HDR" "$1" "$C_RESET"; }

# die <message>
# 目的：輸出 FAIL 並以 1 結束；參數解析與 auth.sh 都依賴此函式。
die()  { fail "$1"; exit 1; }

# cleanup
# 目的：trap EXIT 時刪除臨時 kubeconfig 與 rendered 暫存目錄。
# 依賴：$TMPKC、$TMPD、rm。
# 呼叫時機：trap cleanup EXIT。
TMPKC=""; TMPD=""
cleanup() { [ -n "$TMPKC" ] && rm -f "$TMPKC"; [ -n "$TMPD" ] && rm -rf "$TMPD"; }
trap cleanup EXIT

FAILED=0

# skip_stage <stage>
# 目的：判斷目前 --upto 是否已跳過該階段。
# 參數：$1 = 階段編號；回傳 0 = 跳過，1 = 執行。
# 依賴：$UPTO。
skip_stage() { [ "$1" -gt "$UPTO" ]; }

# run <command...>
# 目的：dry-run 時只印命令；否則執行原命令。
# 依賴：$DRY_RUN、C_WARN / C_RESET。
run() { if [ "$DRY_RUN" = true ]; then printf '%b  [dry-run]%b %s\n' "$C_WARN" "$C_RESET" "$*"; return 0; fi; "$@"; }

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_PASS=$'\033[0;32m'; C_FAIL=$'\033[0;31m'; C_WARN=$'\033[0;33m'; C_INFO=$'\033[0;36m'; C_RESET=$'\033[0m'; C_HDR=$'\033[1;36m'
else
  C_PASS=''; C_FAIL=''; C_WARN=''; C_INFO=''; C_RESET=''; C_HDR=''
fi

# ==== 參數解析 ====
# 目的：解析 CLI；CLI 優先於 POSTGRES_* 與 OC_SERVER/OC_TOKEN 環境變數。
# 依賴：die、UPTO / DRY_RUN / SERVER / TOKEN / INSECURE / POSTGRES_*。
while [ $# -gt 0 ]; do
  case "$1" in
    --postgres-user)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--postgres-user 需要一個名稱"
      POSTGRES_USER="$2"; shift 2 ;;
    --postgres-password)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--postgres-password 需要一個密碼"
      POSTGRES_PASSWORD="$2"; shift 2 ;;
    --postgres-db)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--postgres-db 需要一個資料庫名稱"
      POSTGRES_DB="$2"; shift 2 ;;
    --dsc-profile)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--dsc-profile 需要 rhoai-3.5 或 rhoai-3.6"
      case "$2" in
        rhoai-3.5|rhoai-3.6) DSC_PROFILE="$2"; shift 2 ;;
        *) die "--dsc-profile 只接受 rhoai-3.5 或 rhoai-3.6（目前：$2）" ;;
      esac ;;
    --upto)
      [ $# -ge 2 ] || die "--upto 需要一個階段編號（0-7）"
      UPTO="$2"; shift 2 ;;
    --dry-run)  DRY_RUN=true; shift ;;
    --server)
      [ $# -ge 2 ] || die "--server 需要一個 URL"
      SERVER="$2"; shift 2 ;;
    --token)
      [ $# -ge 2 ] || die "--token 需要一個 token"
      TOKEN="$2"; shift 2 ;;
    --insecure) INSECURE=true; shift ;;
    -h|--help)  awk 'NR>1 { if ($0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
    *)          die "未知參數：$1（用 --help 看用法）" ;;
  esac
done

case "$UPTO" in
  ''|*[!0-9]*) die "--upto 需為 0-7 的整數" ;;
esac
[ "$UPTO" -le 7 ] || die "--upto 需為 0-7 的整數（目前：$UPTO）"

PC="$(cd "$(dirname "${BASH_SOURCE[0]}")/../platform-config/maas" && pwd)" \
  || die "找不到 platform-config/maas"

# 等待：wait_until <描述> <逾時秒> <命令...>
#   ⚠️ 以「實際經過時間」($SECONDS) 計時，不是「迭代次數 × 5」：
#      被包住的命令本身可能耗時（如 oc wait --timeout=30s 會 block 到逾時），
#      用迭代次數計時會讓實際等待遠超 <逾時秒>，使用者只看到長時間無輸出 → 誤以為卡死。
#   每 15 秒輸出一次進度，避免靜默。
# 參數：$1 = 描述；$2 = 逾時秒數；其餘 = 要輪詢的命令。
# 回傳：0 = 命令成功；1 = 逾時。
# 依賴：$SECONDS、sleep、$DRY_RUN。
wait_until() {
  local desc="$1" timeout="$2"; shift 2
  local start=$SECONDS elapsed next_report=15
  if [ "$DRY_RUN" = true ]; then info "[dry-run] 略過等待：$desc"; return 0; fi
  while :; do
    if "$@" >/dev/null 2>&1; then info "$desc（等待 $((SECONDS - start)) 秒）"; return 0; fi
    elapsed=$((SECONDS - start))
    if [ "$elapsed" -ge "$timeout" ]; then
      info "$desc：已達逾時上限 ${timeout} 秒，放棄等待"
      return 1
    fi
    sleep 5
    elapsed=$((SECONDS - start))
    if [ "$elapsed" -ge "$next_report" ]; then
      info "等待 $desc…（已等待 ${elapsed}s／上限 ${timeout}s）"
      next_report=$((next_report + 15))
    fi
  done
}

# ==== 共用函式 ====
# 目的：渲染、遮罩、DSC 狀態與歸屬檢查等 helper。
# 依賴：oc、sed、awk、grep、head、curl、sleep。

# esc <value>
# 目的：轉義 sed replacement 中的 \、&、|。
# 參數：$1 = 原始字串。
# 輸出：stdout 轉義後字串。
esc() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }

# mask <secret>
# 目的：只顯示前兩個字元，其餘以 **** 遮罩。
# 參數：$1 = 秘密字串。
# 輸出：stdout 遮罩後字串。
mask() { local s="$1"; [ "${#s}" -le 2 ] && printf '**' || printf '%s****' "${s:0:2}"; }

# render <template> <output>
# 目的：將 POSTGRES_* 變數渲染進 template。
# 參數：$1 = 模板路徑；$2 = 輸出路徑。
# 依賴：esc、sed、$POSTGRES_*。
render() {
  sed -e "s|\${POSTGRES_USER}|$(esc "$POSTGRES_USER")|g" \
      -e "s|\${POSTGRES_PASSWORD}|$(esc "$POSTGRES_PASSWORD")|g" \
      -e "s|\${POSTGRES_DB}|$(esc "$POSTGRES_DB")|g" \
      -e "s|\${POSTGRES_HOST}|$(esc "$POSTGRES_HOST")|g" \
      -e "s|\${POSTGRES_PORT}|$(esc "$POSTGRES_PORT")|g" "$1" > "$2"
}

# DSC 增量開關的歸屬記錄（optional 模組以欄位級 patch 開啟組件時的還原依據）
# shellcheck source=/dev/null
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/dsc.sh"

# DSC 整體就緒判斷（Ready condition == True）
# 回傳：0 = Ready；1 = 未 Ready。
# 依賴：oc、grep。
dsc_ready() {
  oc get dsc default-dsc -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null | grep -q True
}

# OdhDashboardConfig 是否可用：CRD 存在「且」opendatahub.io/v1alpha 為 served 版本
#   ⚠️ CRD 存在不代表該版本存在（3.x 可能換 group/version），故逐版本檢查，避免
#      `oc apply` 直接噴 no matches for kind
# 回傳：0 = CRD 存在且 v1alpha served；1 = 不可用。
# 依賴：oc、awk。
dashboard_config_ok() {
  oc get crd odhdashboardconfigs.opendatahub.io >/dev/null 2>&1 || return 1
  oc get crd odhdashboardconfigs.opendatahub.io \
      -o jsonpath='{range .spec.versions[*]}{.name}{" "}{.served}{"\n"}{end}' 2>/dev/null \
    | awk '$1 == "v1alpha" && $2 == "true" { f=1 } END { exit !f }'
}

# 印出叢集實際提供的 dashboard config API（診斷用；沒有則輸出空）
# 輸出：stdout 前兩筆 api-resources。
# 依賴：oc、grep、head。
dashboard_config_actual() {
  oc api-resources 2>/dev/null | grep -i 'odhdashboard' | head -2
}

# ==== 認證 ====
# 目的：載入認證與 K8s 查詢共用層，登入臨時 kubeconfig。
# 依賴：lib/auth.sh 的 oc_login_required；需要 SERVER / TOKEN / INSECURE / die。
#       lib/k8s-check.sh 提供 operator_ready / crd_exists。
command -v oc >/dev/null 2>&1 || die "找不到 oc CLI"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/auth.sh"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/k8s-check.sh"
oc_login_required

# ==== 歸屬標記（與 cleanup.sh 的契約）====
# 本流程「新建」的資源在 YAML 內帶 app.kubernetes.io/managed-by=ai-model-governance-flow，
# cleanup.sh 的 maas 模組只刪帶此標籤的資源。以下兩個唯讀查詢用於：
#   a. 保護既有資源：同名資源若已被「其他流程」標記管理 → 不覆蓋（die 並說明）
#   b. 標籤遷移提示：同名資源已存在但沒有管理標籤（舊版流程留下的）→ 提示本次會補上標籤
MANAGED_VAL="ai-model-governance-flow"

# managed_label <ns> <kind> <name> —— 讀 managed-by 標籤值（資源不存在／無標籤 → 空字串）
# 參數：$1 = namespace；$2 = kind；$3 = name。
# 輸出：stdout 標籤值。
# 依賴：oc。
managed_label() {
  local ns="$1" kind="$2" name="$3"
  if [ -n "$ns" ]; then
    oc get "$kind" "$name" -n "$ns" -o jsonpath="{.metadata.labels.app\.kubernetes\.io/managed-by}" 2>/dev/null || true
  else
    oc get "$kind" "$name" -o jsonpath="{.metadata.labels.app\.kubernetes\.io/managed-by}" 2>/dev/null || true
  fi
}

# resource_exists <ns> <kind> <name>
# 目的：判斷資源是否存在；空 ns 代表 cluster-scoped。
# 參數：$1 = namespace；$2 = kind；$3 = name。
# 回傳：0 = 存在；1 = 不存在或查詢失敗。
# 依賴：oc。
resource_exists() {
  local ns="$1" kind="$2" name="$3"
  if [ -n "$ns" ]; then oc get "$kind" "$name" -n "$ns" >/dev/null 2>&1; else oc get "$kind" "$name" >/dev/null 2>&1; fi
}

# apply_managed <ns> <kind> <name> <oc apply 參數...>
#   既有資源的歸屬保護：managed-by 非空且非本專案 → 不覆蓋，直接中止（避免後續步驟
#   在半覆蓋的狀態下繼續，產生難以理解的連鎖失敗）
# 參數：$1 = namespace；$2 = kind；$3 = name；其餘傳給 oc apply。
# 依賴：resource_exists / managed_label、run、oc。
# 副作用：可能中止整個腳本（他人管理的資源）。
apply_managed() {
  local ns="$1" kind="$2" name="$3"; shift 3
  local label where
  where="$kind/$name"$([ -n "$ns" ] && printf '（ns=%s）' "$ns" || printf '（cluster-scoped）')
  if resource_exists "$ns" "$kind" "$name"; then
    label="$(managed_label "$ns" "$kind" "$name")"
    if [ -n "$label" ] && [ "$label" != "$MANAGED_VAL" ]; then
      die "$where 已存在且由其他流程管理（managed-by=$label）→ 本流程不覆蓋既有資源；請先確認它可安全由本流程接管（移除該標籤）後重跑"
    fi
    if [ "$label" != "$MANAGED_VAL" ]; then
      info "$where 已存在但無管理標籤（舊版本流程留下的）→ 本次套用會補上 managed-by=$MANAGED_VAL（cleanup 據此辨識歸屬）"
    fi
  fi
  run oc "$@"
}

# maas-api 就緒 = rollout 完成「且」至少 1 個 ready replica
#   ⚠️ 只驗 `oc rollout status` 不夠：spec.replicas=0 的 Deployment（顯示 0/0）
#      也會回報 "successfully rolled out" → 造成假的 PASS（實測踩過）
# 回傳：0 = rollout 完成且 readyReplicas >= 1；1 = 未就緒。
# 依賴：oc、$GATEWAY_NS。
maas_api_ready() {
  oc rollout status deployment/maas-api -n "$GATEWAY_NS" --timeout=10s >/dev/null 2>&1 || return 1
  local ready
  ready="$(oc get deploy maas-api -n "$GATEWAY_NS" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)"
  [ -n "$ready" ] && [ "$ready" -ge 1 ] 2>/dev/null
}

# MaaS 核心就緒：只看 MaaS 自己的契約，不被其他 DSC 元件（aipipelines／kserve 等）拖累
#   1) aigateway.modelsAsAService 已宣告 Managed
#   2) MaaSModelRef CRD 已註冊
#   3) maas-api Deployment 有 ready replica
maas_ready() {
  [ "$(oc get dsc default-dsc -o jsonpath='{.spec.components.aigateway.modelsAsAService.managementState}' 2>/dev/null)" = "Managed" ] || return 1
  oc get crd maasmodelrefs.maas.opendatahub.io >/dev/null 2>&1 || return 1
  maas_api_ready
}

# 對外端點探測：同時取得 HTTP 狀態碼與 body
#   空 body 與 HTML 頁面代表完全不同的故障，只看「回應：空」無從判斷：
#   HEALTH_CODE=000 → curl 完全連不上（DNS／TLS／proxy／逾時）
#   HEALTH_CODE=503 + body 空 → Gateway 的 Kuadrant wasm fail closed（istio-proxy 記憶體不足或 wasm 拉取失敗）
#   HEALTH_CODE=503 + body 含 "Application is not available" → OpenShift Router 預設頁（Route 未生效）
# 參數：無；使用 $MAAS_HOSTNAME。
# 輸出：設定全域 HEALTH_CODE / HEALTH_BODY。
# 依賴：curl、head、tr、rm、$TMPDIR。
HEALTH_CODE=""; HEALTH_BODY=""
health_probe() {
  local tmp code
  tmp="${TMPDIR:-/tmp}/maas-health.$$"
  code="$(curl -sk --max-time 10 -o "$tmp" -w '%{http_code}' \
      "https://${MAAS_HOSTNAME}/maas-api/health" 2>/dev/null)" || true
  HEALTH_CODE="${code:-000}"
  HEALTH_BODY="$(head -c 300 "$tmp" 2>/dev/null | tr -d '\r\n')"
  rm -f "$tmp"
}

# ============ Step 0 ============
step "Step 0：前置檢查與參數"
if operator_ready rhods-operator; then
  pass "rhods-operator 已就緒（CSV Succeeded）"
else
  warn "rhods-operator 未就緒（MaaS 需 RHOAI 3.5／3.6；診斷資訊見上方）"
fi
oc get ns "$POSTGRES_NS" >/dev/null 2>&1 \
  && pass "命名空間 $POSTGRES_NS 存在" || die "找不到 $POSTGRES_NS（RHOAI 未安裝完成？）"
info "POSTGRES_USER     = $POSTGRES_USER"
info "POSTGRES_PASSWORD = $(mask "$POSTGRES_PASSWORD")"
info "POSTGRES_DB       = $POSTGRES_DB"
info "連線位址          = $POSTGRES_HOST:$POSTGRES_PORT（跨 ns）"
[ "$POSTGRES_PASSWORD" = "password" ] && warn "使用預設密碼 'password'，生產請以 POSTGRES_PASSWORD 覆寫"

# ============ Step 1：Namespace ============
if skip_stage 1; then info "略過 Step 1（--upto $UPTO）"; else
step "Step 1：基礎設施 Namespace（$GATEWAY_NS）"
# ⚠️ 本 ns 常由 RHOAI aigateway 元件建立（帶 opendatahub.io/generated-namespace=true、
#    managed-by=ai-gateway-operator）——這是「平台原生擁有」，不是別人佔用，不能當衝突中止：
#      · 已存在 → 沿用，只補功能標籤 gateway-access，不改 managed-by（避免與 operator 來回搶標籤）
#      · 不存在 → 由本流程建立（帶 managed-by，cleanup 可回收）
if resource_exists "" namespace "$GATEWAY_NS"; then
  ns_label="$(managed_label "" namespace "$GATEWAY_NS")"
  if [ "$ns_label" = "$MANAGED_VAL" ]; then
    pass "Namespace $GATEWAY_NS 已存在（本流程管理）→ 沿用"
  elif [ -n "$ns_label" ]; then
    pass "Namespace $GATEWAY_NS 已存在（由 $ns_label 管理）→ 沿用，不套用 manifest、不改 managed-by"
    info "此命名空間由平台元件建立；cleanup 會保留它（只刪本流程標記的資源）"
  else
    pass "Namespace $GATEWAY_NS 已存在（無管理標籤）→ 沿用"
  fi
  # Gateway 的 allowedRoutes 以 label selector 選 ns → 缺這個標籤時 HTTPRoute 掛不上 Gateway
  gw_access="$(oc get ns "$GATEWAY_NS" \
      -o jsonpath='{.metadata.labels.maas\.opendatahub\.io/gateway-access}' 2>/dev/null)"
  gw_sel="$(oc get ns "$GATEWAY_NS" \
      -o jsonpath='{.metadata.annotations.maas\.opendatahub\.io/gateway-selector-labels}' 2>/dev/null)"
  if [ "$gw_access" = "true" ]; then
    info "maas.opendatahub.io/gateway-access=true 已存在"
  else
    warn "缺少 maas.opendatahub.io/gateway-access=true（HTTPRoute 會掛不上 Gateway）→ 補上"
    run oc label namespace "$GATEWAY_NS" maas.opendatahub.io/gateway-access=true --overwrite \
      || { fail "補 gateway-access 標籤失敗"; FAILED=$((FAILED+1)); }
  fi
  if [ -z "$gw_sel" ]; then
    info "補 annotation maas.opendatahub.io/gateway-selector-labels（Gateway 選擇器對應）"
    run oc annotate namespace "$GATEWAY_NS" \
        'maas.opendatahub.io/gateway-selector-labels={"maas.opendatahub.io/gateway-access":["maas-default-gateway"]}' --overwrite \
      || info "補 annotation 失敗（非致命，可稍後手動補）"
  fi
else
  run oc apply -f "$PC/01-postgresql/namespace.yaml" || die "套用 namespace 失敗"
  pass "Namespace $GATEWAY_NS 已建立（managed-by=$MANAGED_VAL）"
fi
if wait_until "Namespace Active" 60 \
   bash -c "oc get ns $GATEWAY_NS -o jsonpath='{.status.phase}' 2>/dev/null | grep -q Active"; then
  pass "Namespace $GATEWAY_NS 就緒"
else
  fail "Namespace $GATEWAY_NS 未就緒"; FAILED=$((FAILED+1))
fi
fi

# ============ Step 2：Secrets ============
if skip_stage 2; then info "略過 Step 2（--upto $UPTO）"; else
step "Step 2：Secrets（postgres-creds + maas-db-config × 2）"
TMPD="$(mktemp -d 2>/dev/null || echo /tmp/maas.$$)"; mkdir -p "$TMPD"
# 同名 Secret maas-db-config 分置兩個 ns（MaaS controller 依固定名查找）→ 逐檔指定 ns
for t in secret-postgres-creds secret-maas-db-config-ods secret-maas-db-config-gateway; do
  case "$t" in
    secret-postgres-creds)         s_ns="$POSTGRES_NS"; s_name="postgres-creds" ;;
    secret-maas-db-config-ods)     s_ns="$POSTGRES_NS"; s_name="maas-db-config" ;;
    secret-maas-db-config-gateway) s_ns="$GATEWAY_NS";  s_name="maas-db-config" ;;
  esac
  render "$PC/01-postgresql/$t.yaml.tmpl" "$TMPD/$t.yaml"
  apply_managed "$s_ns" secret "$s_name" apply -f "$TMPD/$t.yaml" || die "套用 $t 失敗"
  pass "Secret $s_name（ns=$s_ns）已套用"
done
fi

# ============ Step 3：PVC → Service → Deployment ============
if skip_stage 3; then info "略過 Step 3（--upto $UPTO）"; else
step "Step 3：PVC → Service → Deployment"
for f in pvc-postgres service-postgres deployment-postgres; do
  case "$f" in
    pvc-postgres)        k_kind="pvc";        k_name="postgres-data" ;;
    service-postgres)    k_kind="service";    k_name="postgres" ;;
    deployment-postgres) k_kind="deployment"; k_name="postgres" ;;
  esac
  apply_managed "$POSTGRES_NS" "$k_kind" "$k_name" apply -f "$PC/01-postgresql/$f.yaml" \
    || die "套用 $f 失敗"
  pass "$k_kind/$k_name 已套用"
done
fi

# ============ Step 4：等待就緒 ============
if skip_stage 4; then info "略過 Step 4（--upto $UPTO）"; else
step "Step 4：等待 PostgreSQL 就緒"
if wait_until "PostgreSQL Pod Running" 300 \
   bash -c "oc get pods -n $POSTGRES_NS -l app=postgres --no-headers 2>/dev/null | grep -q Running"; then
  pass "PostgreSQL Pod 已 Running"
else
  fail "PostgreSQL Pod 未就緒"; FAILED=$((FAILED+1))
fi
if [ "$DRY_RUN" = false ]; then
  pod="$(oc get pods -n "$POSTGRES_NS" -l app=postgres -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)"
  if [ -n "$pod" ] && oc exec "$pod" -n "$POSTGRES_NS" -- \
       pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB" >/dev/null 2>&1; then
    pass "pg_isready 連線正常（db=$POSTGRES_DB, user=$POSTGRES_USER）"
  else
    warn "pg_isready 未通過（Pod 可能仍在初始化，可稍後重試）"
  fi
fi
fi

# ============ Step 5：RHOAI 配置（02-rhoai）============
if skip_stage 5; then info "略過 Step 5（--upto $UPTO）"; else
_profile="$(dsc_profile_resolve "$DSC_PROFILE")"; _profile_rc=$?
if [ "$_profile_rc" -ne 0 ]; then
  if [ "$_profile_rc" -eq 2 ]; then
    die "DSC_PROFILE 無效：${DSC_PROFILE}（只接受 rhoai-3.5 或 rhoai-3.6）"
  fi
  die "無法判斷 DataScienceCluster API version；請用 --dsc-profile rhoai-3.5|rhoai-3.6 明確指定"
fi
DSC_PROFILE="$_profile"
DSC_MANIFEST="$PC/02-rhoai/dsc/$DSC_PROFILE/datasciencecluster.yaml"
[ -f "$DSC_MANIFEST" ] || die "找不到 DSC manifest：$DSC_MANIFEST"
DSC_RELEASE="${DSC_PROFILE#rhoai-}"
step "Step 5：RHOAI $DSC_RELEASE 配置（DSC $DSC_PROFILE / Dashboard / HardwareProfile）"
# 歸屬預檢（逐檔套用）：
#   DSC / DSCInitialization / OdhDashboardConfig → 配置覆蓋，不刪除；其中 DSC 與 Dashboard
#     由 manifest 內的 governance.modelops/modified-by annotation 宣告歸屬，
#     cleanup 的 maas 模組據此還原 MaaS 開關（見 platform-config/maas/02-rhoai/kustomization.yaml）
#   HardwareProfile gpu → 本流程新建（帶 managed-by label）→ 若既有同名資源已被其他流程
#     標記管理，先提示再套用（會覆蓋並改標）
hp_label="$(managed_label "$POSTGRES_NS" hardwareprofile gpu)"
if [ -n "$hp_label" ] && [ "$hp_label" != "$MANAGED_VAL" ]; then
  warn "HardwareProfile gpu 已存在且由其他流程管理（managed-by=$hp_label）→ 本次套用會覆蓋並改標為本專案"
  info "若要保留既有設定，請先備份或改名後重跑"
fi

# ⚠️ 不用 `oc apply -k 02-rhoai`：kustomize 是「全有或全無」——任一 GVK 無法解析就整批中止，
#    前面已套用的資源不會回滾，只留下「DSC 已建立、Stage 卻失敗」的半成品且無法定位來源檔。
#    逐檔套用可精準定位，並讓「選用的 Dashboard 開關」缺席時不阻擋 MaaS 主流程。
run oc apply -f "$PC/02-rhoai/dscinitialization.yaml" || die "套用 DSCInitialization 失敗"
run oc apply -f "$DSC_MANIFEST" || die "套用 DataScienceCluster 失敗（profile=$DSC_PROFILE）"

# ⚠️ 上面是「整份清單」覆蓋：檔案裡宣告的組件值（如 kueue/trainer=Removed）會被寫回去，
#    可能把 optional 模組以欄位級 patch 開啟的組件打回原值（模組因此失去功能）。
#    → 依 ConfigMap 的歸屬記錄，把「模組持有」的欄位重新斷言成 Managed。
#    要完全避免這段 churn：把該欄位從 datasciencecluster.yaml 移除（模組持有時建議如此）。
dsc_reconcile_owned

# OdhDashboardConfig 由 rhods-operator 的 dashboard 元件提供，可能因下列原因不存在：
#   ① 元件尚未 reconcile（DSC 剛建立，CRD 尚未註冊）→ 先等 60 秒
#   ② 版本 API 變更（group/version 換掉）→ 印出實際值供修正 manifest
#   ③ 元件被停用／該版本已移除 → 永久不需要
#   以上都只影響 Dashboard 的 MaaS 頁面，不影響 MaaS API / CRD / 授權流程 → 缺席時 WARN 跳過，
#   並在 Step 6（DSC Ready 後）自動補套用：實測 dashboard 元件會在 DSC 建立後 1–2 分鐘才註冊 CRD，
#   單靠 Step 5 的等待容易剛好錯過
DASHBOARD_PENDING=false
if ! dashboard_config_ok; then
  wait_until "OdhDashboardConfig CRD 註冊（dashboard 元件）" 120 dashboard_config_ok || true
fi
if dashboard_config_ok; then
  if run oc apply -f "$PC/02-rhoai/odh-dashboard-config.yaml"; then
    pass "OdhDashboardConfig 已套用（modelAsService / externalModels 已開啟）"
  else
    warn "套用 OdhDashboardConfig 失敗（Dashboard 開關未生效，可稍後單獨重試）"
  fi
else
  DASHBOARD_PENDING=true
  warn "OdhDashboardConfig（opendatahub.io/v1alpha）尚未註冊 → 先跳過，Step 6 DSC Ready 後自動重試"
  actual="$(dashboard_config_actual)"
  [ -n "$actual" ] && info "叢集實際提供：$actual"
  info "影響：Dashboard 不顯示 MaaS 頁面／External models 頁籤；不影響 MaaS API、CRD 與授權"
  info "排查：oc get crd | grep -i dashboard；oc get dsc default-dsc -o jsonpath='{.spec.components.dashboard}'"
fi

run oc apply -f "$PC/02-rhoai/hardwareprofile.yaml" || die "套用 HardwareProfile 失敗"
# 3.5／3.6 相容性檢查：aigateway 組件寫得進去才算支援版本（3.4 的 MaaS 開關在 kserve.modelsAsService）
if [ "$DRY_RUN" = false ]; then
  gw="$(oc get dsc default-dsc -o jsonpath='{.spec.components.aigateway.modelsAsAService.managementState}' 2>/dev/null)"
  if [ "$gw" = "Managed" ]; then
    pass "aigateway.modelsAsAService = Managed（RHOAI $DSC_RELEASE MaaS 核心已開啟）"
  else
    fail "aigateway.modelsAsAService 未生效（值=${gw:-空}，profile=$DSC_PROFILE）"
    info "若叢集為 RHOAI 3.4：MaaS 開關位置不同（kserve.modelsAsService），本流程僅支援 3.5／3.6"
    FAILED=$((FAILED+1))
  fi
fi
fi

# ============ Step 6：等待 MaaS 組件就緒 ============
if skip_stage 6; then info "略過 Step 6（--upto $UPTO）"; else
step "Step 6：等待 MaaS 組件就緒（aigateway → MaaS CRD 註冊 + DSC Ready）"
# aigateway/modelsAsAService 安裝完成後才會註冊 MaaS CRD（MaaSModelRef 等）
if wait_until "MaaS CRD（maasmodelrefs.maas.opendatahub.io）已註冊" 600 \
   bash -c "oc get crd maasmodelrefs.maas.opendatahub.io >/dev/null 2>&1"; then
  pass "MaaS CRD 已註冊（aigateway/modelsAsAService 組件安裝完成）"
else
  fail "MaaS CRD 未在時限內註冊"; FAILED=$((FAILED+1))
  case "$DSC_PROFILE" in
    rhoai-3.5)
      info "常見原因：DSC 的 llamastackoperator 未設 Removed（會阻塞 ogx/aigateway 整批安裝）"
      info "         詳見 02-rhoai/dsc/rhoai-3.5/datasciencecluster.yaml 檔頭說明"
      info "排查：oc get dsc default-dsc -o yaml | grep -A2 llamastack" ;;
    rhoai-3.6)
      info "3.6 常見原因：aigateway.modelsAsAService 未生效、aiHub／OdhDashboardConfig API 不符"
      info "排查：oc get dsc default-dsc -o yaml | grep -A12 'aigateway:'"
      info "      oc api-resources | grep -Ei 'datasciencecluster|odhdashboard'" ;;
    *)
      info "排查：oc get dsc default-dsc -o yaml | grep -A12 'aigateway:'" ;;
  esac
fi
if wait_until "MaaS 組件 Ready（MaaS CRD + maas-api）" 300 maas_ready; then
  pass "MaaS 組件 Ready（aigateway.modelsAsAService + maas-api）"
else
  warn "MaaS 組件尚未 Ready（MaaS CRD 或 maas-api 未就緒）"; FAILED=$((FAILED+1))
fi
if ! dsc_ready; then
  warn "DataScienceCluster 整體尚未 Ready（可能是 aipipelines／kserve 等非 MaaS 元件）"
  info "MaaS 判定以 aigateway.modelsAsAService + MaaS CRD + maas-api 為準；其他元件請另行排查"
  info "排查：oc get dsc default-dsc -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{\"\\n\"}{end}'"
fi

# Step 5 因 CRD 未註冊而跳過的 Dashboard 開關：DSC Ready 後補套用（不再算失敗）
if [ "${DASHBOARD_PENDING:-false}" = true ] && [ "$DRY_RUN" = false ]; then
  info "重試 OdhDashboardConfig（DSC 已就緒，dashboard 元件應已註冊 CRD）"
  if dashboard_config_ok && oc apply -f "$PC/02-rhoai/odh-dashboard-config.yaml" >/dev/null 2>&1; then
    pass "OdhDashboardConfig 已補套用（modelAsService / externalModels 已開啟）"
  else
    warn "仍無法套用 OdhDashboardConfig（不影響 MaaS API/CRD；Dashboard 僅少 MaaS 頁面）"
    info "手動：oc get crd | grep -i dashboard → 確認 GVK 後 oc apply -f platform-config/maas/02-rhoai/odh-dashboard-config.yaml"
  fi
fi
fi

# ============ Step 7：驗證 ============
step "Step 7：驗證彙總"
if [ "$DRY_RUN" = false ]; then
  # 端到端驗證所需資料（先蒐集，避免表格與判定各查一次造成不一致）
  CLUSTER_DOMAIN="${CLUSTER_DOMAIN:-$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2>/dev/null)}"
  MAAS_HOSTNAME="${MAAS_HOSTNAME:-maas.${CLUSTER_DOMAIN}}"
  api_ready="$(oc get deploy maas-api -n "$GATEWAY_NS" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)"
  api_total="$(oc get deploy maas-api -n "$GATEWAY_NS" -o jsonpath='{.status.replicas}' 2>/dev/null)"
  dcfg="$(oc get odhdashboardconfig odh-dashboard-config -n "$POSTGRES_NS" \
          -o jsonpath='{.spec.dashboardConfig}' 2>/dev/null)"

  printf '%-40s %s\n' "Namespace $GATEWAY_NS" "$(oc get ns "$GATEWAY_NS" -o jsonpath='{.status.phase}' 2>/dev/null || echo '-')"
  printf '%-40s %s\n' "Secret postgres-creds" "$(oc get secret postgres-creds -n "$POSTGRES_NS" -o name 2>/dev/null >/dev/null && echo Exists || echo Missing)"
  printf '%-40s %s\n' "Secret maas-db-config ($POSTGRES_NS)" "$(oc get secret maas-db-config -n "$POSTGRES_NS" -o name 2>/dev/null >/dev/null && echo Exists || echo Missing)"
  printf '%-40s %s\n' "Secret maas-db-config ($GATEWAY_NS)" "$(oc get secret maas-db-config -n "$GATEWAY_NS" -o name 2>/dev/null >/dev/null && echo Exists || echo Missing)"
  printf '%-40s %s\n' "PVC postgres-data" "$(oc get pvc postgres-data -n "$POSTGRES_NS" -o jsonpath='{.status.phase}' 2>/dev/null || echo '-')"
  printf '%-40s %s\n' "Service postgres" "$(oc get svc postgres -n "$POSTGRES_NS" -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo '-')"
  printf '%-40s %s\n' "Deployment postgres ready" "$(oc get deploy postgres -n "$POSTGRES_NS" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0)/1"
  echo ""
  printf '%-40s %s\n' "DSC schema profile" "${DSC_PROFILE:-auto}"
  printf '%-40s %s\n' "DSC aigateway.modelsAsAService" "$(oc get dsc default-dsc -o jsonpath='{.spec.components.aigateway.modelsAsAService.managementState}' 2>/dev/null || echo '-')"
  printf '%-40s %s\n' "MaaS CRD maasmodelrefs" "$(crd_exists maasmodelrefs.maas.opendatahub.io && echo Exists || echo Missing)"
  printf '%-40s %s\n' "DataScienceCluster Ready" "$(dsc_ready && echo True || echo '-')"
  printf '%-40s %s\n' "HardwareProfile gpu" "$(oc get hardwareprofile gpu -n "$POSTGRES_NS" -o name 2>/dev/null >/dev/null && echo Exists || echo Missing)"
  printf '%-40s %s\n' "Deployment maas-api ready" "${api_ready:-0}/${api_total:-0}"
  printf '%-40s %s\n' "Dashboard MaaS 開關" "$(printf '%s' "$dcfg" | grep -q '"modelAsService":true' && echo 'modelAsService=true' || echo '-')"
  printf '%-40s %s\n' "$GATEWAY_NS pods（maas-api 等）" "$(oc get pods -n "$GATEWAY_NS" --no-headers 2>/dev/null | wc -l)"

  echo ""
  info "端到端驗證"

  # 1) MaaS CRD 齊備（3.5 的 MaaS 契約；aitenants/externalmodels 為選用能力）
  maas_crds="configs maasmodelrefs maassubscriptions maasauthpolicies maastenantconfigs tenants aitenants externalmodels"
  missing_crd=""
  for c in $maas_crds; do
    crd_exists "$c.maas.opendatahub.io" || missing_crd+="$c "
  done
  if [ -z "$missing_crd" ]; then
    pass "MaaS CRD 齊備（8 個：configs / maasmodelrefs / maassubscriptions / maasauthpolicies / maastenantconfigs / tenants / aitenants / externalmodels）"
  else
    warn "MaaS CRD 缺少：${missing_crd}（對照：oc get crd | grep maas.opendatahub.io）"
  fi

  # 2) maas-api Deployment 就緒（rollout 完成「且」ready replicas >= 1）
  #    ⚠️ 不可只用 rollout status：0 副本（0/0）也會回報 successfully rolled out → 假 PASS
  if oc get deploy maas-api -n "$GATEWAY_NS" >/dev/null 2>&1; then
    if wait_until "maas-api Deployment 就緒（ready replica >= 1）" 120 maas_api_ready; then
      api_ready="$(oc get deploy maas-api -n "$GATEWAY_NS" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)"
      api_total="$(oc get deploy maas-api -n "$GATEWAY_NS" -o jsonpath='{.status.replicas}' 2>/dev/null)"
      pass "maas-api Deployment 已就緒（${api_ready:-0}/${api_total:-0}）"
    else
      api_ready="$(oc get deploy maas-api -n "$GATEWAY_NS" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)"
      api_total="$(oc get deploy maas-api -n "$GATEWAY_NS" -o jsonpath='{.spec.replicas}' 2>/dev/null)"
      fail "maas-api 沒有可用的 Pod（ready=${api_ready:-0}, spec.replicas=${api_total:-0}）"
      if [ "${api_total:-0}" = "0" ]; then
        info "spec.replicas=0 → MaaS controller 尚未擴起 maas-api（不是 Gateway 問題）"
        info "排查：oc get configs.maas.opendatahub.io default -o yaml | sed -n '/status:/,\$p'"
        info "      oc get events -n $GATEWAY_NS --sort-by=.lastTimestamp | tail -15"
      else
        info "排查：oc get pods -n $GATEWAY_NS -l app=maas-api；oc describe deploy maas-api -n $GATEWAY_NS"
      fi
      FAILED=$((FAILED+1))
    fi
  else
    warn "找不到 deployment/maas-api（aigateway 元件可能尚未安裝完成）"
  fi

  # 3) MaaS Config default Ready（API 的執行期設定已生效）
  cfg_ready="$(oc get configs.maas.opendatahub.io default \
      -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)"
  [ -z "$cfg_ready" ] && cfg_ready="$(oc get configs.maas.opendatahub.io default \
      -o jsonpath='{.status.ready}' 2>/dev/null)"
  case "$cfg_ready" in
    True|true) pass "MaaS Config default 已 Ready" ;;
    *)         warn "MaaS Config default 未 Ready（Ready=${cfg_ready:-查無此資源}）→ oc get configs.maas.opendatahub.io" ;;
  esac

  # 4) 對外端點健康檢查（經 Gateway 打到 maas-api，驗證 Gateway→Service 全鏈路）
  #    先重試幾次：Route/Gateway 剛就緒、wasm 剛載入時會有數十秒的 503 空窗
  #
  #    ⚠️ --upto <6 時 Step 6（等 MaaS 組件 Ready）被略過，但本段驗證照樣會跑：
  #       此時 operator 仍在 reconcile（元件重啟 → 連線被重置 000／無健康 upstream 503 空 body），
  #       直接探測會把「暫時性重啟」誤判成 wasm fail closed。先等 MaaS 組件 Ready 再探測。
  if [ "$DRY_RUN" = false ] && ! maas_ready; then
    warn "MaaS 組件尚未 Ready（若用 --upto <6，Step 6 的等待已被略過）→ 端點可能暫時不可用"
    if ! wait_until "MaaS 組件 Ready（端點驗證前）" 180 maas_ready; then
      warn "MaaS 組件仍未 Ready → 端點驗證結果僅供參考（元件的 503/000 可能是重啟中的暫時現象）"
    fi
  fi
  if [ -z "$CLUSTER_DOMAIN" ]; then
    warn "略過端點檢查（取不到 CLUSTER_DOMAIN；可用 MAAS_HOSTNAME 覆寫）"
  elif ! command -v curl >/dev/null 2>&1; then
    warn "略過端點檢查（找不到 curl）"
  else
    i=0
    while :; do
      health_probe
      [ "$HEALTH_CODE" = "200" ] && break
      i=$((i+5)); [ "$i" -ge 60 ] && break
      info "端點尚未就緒（HTTP $HEALTH_CODE），${i}s／60s 後重試"
      sleep 5
    done
    case "$HEALTH_CODE" in
      200)
        case "$HEALTH_BODY" in
          *'"healthy"'*) pass "端點 https://$MAAS_HOSTNAME/maas-api/health → 200 healthy" ;;
          *) fail "端點回應 200 但內容非預期（body：${HEALTH_BODY:-空}）"
             FAILED=$((FAILED+1)) ;;
        esac ;;
      503)
        if [ -z "$HEALTH_BODY" ]; then
          fail "端點回應 503 且 body 為空 → Gateway 的 Kuadrant wasm-shim fail closed（請求未到達 maas-api）"
          info "兩種獨立原因，先確認 istio-proxy memory："
          info "  ① memory < 2Gi（parametersRef 未生效）→ bash scripts/install_gateway.sh --upto 6（會重建 Gateway）"
          info "  ② memory 已是 2Gi，但日誌有 'Retry limit exceeded for fetching data from remote data source'"
          info "     → wasm 二進位檔（kuadrant-operator 提供）拉取失敗；Envoy 不會自己重試，需重啟 Gateway Deployment 讓它重拉"
          info "       修正：oc rollout restart deploy/maas-default-gateway-openshift-default -n openshift-ingress"
          info "佐證：oc logs -n openshift-ingress deploy/maas-default-gateway-openshift-default -c istio-proxy | grep -iE 'wasm|remote data'"
        elif printf '%s' "$HEALTH_BODY" | grep -qi 'Application is not available'; then
          fail "端點回應 503（OpenShift Router 預設頁）→ Route 未生效或後端 Service 無 endpoint"
          info "檢查：oc get route maas-default-gateway-https -n openshift-ingress；oc get endpointslice -n $GATEWAY_NS"
        else
          fail "端點回應 503（body：$HEALTH_BODY）"
          info "檢查：oc logs -n openshift-ingress deploy/maas-default-gateway-openshift-default -c istio-proxy --tail=100"
        fi
        FAILED=$((FAILED+1)) ;;
      000|"")
        fail "端點連不上 https://$MAAS_HOSTNAME/maas-api/health（curl 無回應）"
        info "依序確認：DNS（getent hosts $MAAS_HOSTNAME）／TLS（curl -vk）／proxy 設定"
        info "若 shell 有 HTTP(S)_PROXY，請加 no_proxy=$MAAS_HOSTNAME 或 --noproxy '*'"
        FAILED=$((FAILED+1)) ;;
      401|403)
        fail "端點回應 $HEALTH_CODE → 被 MaaS 政策層攔下（health 端點不應要求 API key）"
        info "檢查：oc get authpolicy -n openshift-ingress maas-gateway-auth -o yaml"
        FAILED=$((FAILED+1)) ;;
      *)
        fail "端點回應 HTTP $HEALTH_CODE（body：${HEALTH_BODY:-空}）"
        FAILED=$((FAILED+1)) ;;
    esac
  fi

  # 5) Dashboard MaaS 開關（UI 入口；不影響 API，缺失只 WARN）
  if printf '%s' "$dcfg" | grep -q '"modelAsService":true' \
     && printf '%s' "$dcfg" | grep -q '"externalModels":true' \
     && printf '%s' "$dcfg" | grep -q '"genAiStudio":true'; then
    pass "Dashboard 開關已開啟（modelAsService / externalModels / genAiStudio）"
  elif [ -z "$dcfg" ]; then
    warn "讀不到 OdhDashboardConfig（Dashboard 元件未註冊該 CRD）→ 略過 UI 開關檢查"
  else
    warn "Dashboard 開關未完整開啟（$dcfg）"
    info "修正：oc apply -f platform-config/maas/02-rhoai/odh-dashboard-config.yaml"
  fi
fi

# ==== 結論 ====
echo ""
if [ "$FAILED" -gt 0 ]; then
  fail "有 $FAILED 項未通過，請排查後重跑（腳本可重複執行）"
  exit 1
fi
pass "MaaS 平台階段完成 —— PostgreSQL + RHOAI MaaS 組件已就緒，可接續部署模型（MaaSModelRef / Subscription）"
