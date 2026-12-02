#!/usr/bin/env bash
# install_observe.sh — Phase 7 觀測性：LokiStack（usage logging）+（選配）Limitador Redis
#
# 目的：
#   套用 platform-config/observability 的 operand，建立 MinIO / LokiStack / 選配的
#   DSCI monitoring、tenant telemetry、usageLogging 與 Limitador Redis。
#
# 定位：
#   - Operator（loki / COO / tempo / opentelemetry）不在本腳本安裝，需先手動裝好。
#   - Step 0 以 CSV Succeeded + 關鍵 CRD 驗收，規則與 check-operators.sh 相同。
#   - 全程選配：不影響 MaaS 主鏈路（缺 LokiStack 只失去 usage logging）。
#
# 使用方式：
#   bash scripts/install_observe.sh
#   bash scripts/install_observe.sh --upto 1
#   bash scripts/install_observe.sh --minio-source dedicated
#   bash scripts/install_observe.sh --storage-class <sc>
#   bash scripts/install_observe.sh --with-limitador-redis
#   bash scripts/install_observe.sh --with-telemetry
#   bash scripts/install_observe.sh --with-usage-logging
#   bash scripts/install_observe.sh --with-dsci-monitoring
#   bash scripts/install_observe.sh --dry-run
#   bash scripts/install_observe.sh --server https://api.x:6443 --token <tkn> [--insecure]
#
# 參數：
#   --upto <0-8>                 只執行到指定階段；預設 8。階段 8 驗證仍會執行。
#   --minio-source <mode>        auto（預設）/ shared / dedicated。
#   --storage-class <sc>         覆寫 LokiStack 的 storageClassName；預設叢集 default SC。
#   --with-dsci-monitoring       開啟 DSCI metrics/traces 級聯（資源成本高）。
#   --with-telemetry             開啟 tenant telemetry（指標 model/subscription 標籤）。
#   --with-usage-logging         開啟 MaaS usageLogging（日誌送進 Loki）。
#   --with-limitador-redis       額外建立 Redis 並 patch Limitador。
#   --dry-run                    只印出變更命令；仍會做認證與唯讀檢查。
#   --server <url>               Kubernetes API server；優先於 OC_SERVER。
#   --token <token>              API token；優先於 OC_TOKEN。
#   --insecure                   跳過 TLS 憑證驗證；僅適用測試／示範叢集。
#   -h, --help                   顯示本 header。
#   未知參數會 FAIL 並以退出碼 1 結束。
#
# 環境變數：
#   OC_SERVER / OC_TOKEN         未給 CLI 參數時的認證來源。
#   MINIO_SOURCE                 auto / shared / dedicated；CLI 優先。
#   STORAGE_CLASS                未給 --storage-class 時的 StorageClass。
#   TMPDIR                       rendered manifest 的暫存目錄；預設 /tmp。
#   NO_COLOR                     設為非空值時停用 ANSI 顏色。
#
# 階段：
#   0 前置檢查（Operator / CRD / Namespace / StorageClass / MinIO 來源）
#   1 MinIO
#   2 bucket Job + S3 Secret
#   3 LokiStack（等 Ready）
#   4（選配）DSCI monitoring 級聯
#   5（選配）tenant telemetry
#   6（選配）MaaS usageLogging
#   7（選配）Limitador Redis
#   8 驗證彙總
#
# 依賴：
#   source-time：
#     lib/auth.sh           oc_login_required；需要 SERVER / TOKEN / INSECURE / die。
#     lib/k8s-check.sh      operator_ready / crd_exists / csv_phase / csv_line。
#     lib/patch-state.sh    ps_apply（DSCI / tenant / config / Limitador 原值記錄）。
#   執行期命令：
#     oc、sed、awk、grep、head、tr、sort、wc、mktemp、mkdir、rm、sleep、base64。
#   platform-config：
#     platform-config/observability。
#
# 副作用：
#   建立／更新 MinIO、Secrets、LokiStack、Perses 相關資源與 Redis；
#   patch DSCI / tenant / MaaS Config / Limitador。使用臨時 kubeconfig 與暫存目錄，
#   trap cleanup 刪除。--dry-run 不應修改叢集。
#
# 輸出：
#   各階段 PASS / WARN / FAIL，以及 Step 8 的觀測鏈路驗證彙總。
#
# 退出碼：
#   0 = 完成（允許 WARN）；1 = 參數錯誤、認證失敗或必要階段失敗。
#
# 相關文件：
#   scripts/README.md#install_observesh
#   docs/design/script-standards.md
set -uo pipefail

OBS=""
NS="redhat-ods-monitoring"
BUCKET="loki"
UPTO=8; DRY_RUN=false; WITH_REDIS=false
WITH_TELEMETRY=false; WITH_USAGE_LOGGING=false; WITH_DSCI_MONITORING=false
MINIO_SOURCE="${MINIO_SOURCE:-auto}"      # auto | shared | dedicated
STORAGE_CLASS_ARG="${STORAGE_CLASS:-}"    # --storage-class；留空 = 取叢集 default SC
SERVER="${OC_SERVER:-}"; TOKEN="${OC_TOKEN:-}"; INSECURE=false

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
# 目的：解析 CLI；CLI 優先於 MINIO_SOURCE / STORAGE_CLASS 與 OC_SERVER/OC_TOKEN。
# 依賴：die、UPTO / DRY_RUN / WITH_* / MINIO_SOURCE / STORAGE_CLASS_ARG。
while [ $# -gt 0 ]; do
  case "$1" in
    --upto)
      [ $# -ge 2 ] || die "--upto 需要一個階段編號（0-8）"
      UPTO="$2"; shift 2 ;;
    --minio-source)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--minio-source 需要 auto / shared / dedicated"
      MINIO_SOURCE="$2"; shift 2 ;;
    --storage-class)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--storage-class 需要一個 StorageClass 名稱"
      STORAGE_CLASS_ARG="$2"; shift 2 ;;
    --with-limitador-redis) WITH_REDIS=true; shift ;;
    --with-telemetry)       WITH_TELEMETRY=true; shift ;;
    --with-usage-logging)   WITH_USAGE_LOGGING=true; shift ;;
    --with-dsci-monitoring) WITH_DSCI_MONITORING=true; shift ;;
    --dry-run)              DRY_RUN=true; shift ;;
    --server)
      [ $# -ge 2 ] || die "--server 需要一個 URL"
      SERVER="$2"; shift 2 ;;
    --token)
      [ $# -ge 2 ] || die "--token 需要一個 token"
      TOKEN="$2"; shift 2 ;;
    --insecure)             INSECURE=true; shift ;;
    -h|--help)              awk 'NR>1 { if ($0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
    *)                      die "未知參數：$1（用 --help 看用法）" ;;
  esac
done

case "$UPTO" in
  ''|*[!0-9]*) die "--upto 需為 0-8 的整數" ;;
esac
[ "$UPTO" -le 8 ] || die "--upto 需為 0-8 的整數（目前：$UPTO）"

case "$MINIO_SOURCE" in
  auto|shared|dedicated) ;;
  *) die "無效的 --minio-source：$MINIO_SOURCE（可用 auto / shared / dedicated）" ;;
esac

OBS="$(cd "$(dirname "${BASH_SOURCE[0]}")/../platform-config/observability" && pwd)" \
  || die "找不到 platform-config/observability"
TMPD="$(mktemp -d 2>/dev/null || echo "/tmp/observe.$$")"

# ==== 共用函式 ====
# 目的：API 重試、等待、模板渲染、歸屬檢查與 Loki/Authorino 狀態 helper。
# 依賴：oc、sed、awk、grep、head、base64、sleep、$SECONDS。

# ---- 唯讀 API 查詢重試 ----
# 背景：oc 客戶端與 server 版本落差較大時，HTTP/2 連線偶發中斷：
#   error: unexpected error when reading response body. Please retry.
# 這類錯誤是暫時性的，重試即可；不應讓單次失敗被當成環境異常。
OC_TRANSIENT_RE='http2: client connection lost|unexpected error when reading response body|connection reset by peer|unexpected EOF|i/o timeout|TLS handshake timeout|timeout awaiting response headers|context deadline exceeded'

# oc_retry <max_attempts> <oc 參數...>
# 目的：唯讀 oc 查詢的暫時性錯誤重試。
# 參數：$1 = 最大嘗試次數；其餘 = oc 參數。
# 輸出：成功 → stdout；失敗 → 原始錯誤到 stderr。
# 依賴：oc、grep、head、sleep。
oc_retry() {
  local max="$1"; shift
  local attempt=1 out rc
  while :; do
    out="$(oc "$@" 2>&1)"; rc=$?
    if [ "$rc" -eq 0 ]; then printf '%s' "$out"; return 0; fi
    if [ "$attempt" -ge "$max" ] || ! printf '%s' "$out" | grep -qE "$OC_TRANSIENT_RE"; then
      printf '%s\n' "$out" >&2
      return 1
    fi
    printf '%b  →%b API 暫時性錯誤（第 %s/%s 次，重試中）：%s\n' \
      "$C_WARN" "$C_RESET" "$attempt" "$max" "$(printf '%s' "$out" | grep -oE "$OC_TRANSIENT_RE" | head -1)" >&2
    sleep 2
    attempt=$((attempt + 1))
  done
}

# esc <字串> —— 轉義 sed 替換字串中的特殊字元（\ & |），供模板渲染使用
# 參數：$1 = 原始字串。
# 輸出：stdout 轉義後字串。
# 依賴：sed。
esc() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }

# wait_until <描述> <逾時秒> <命令...>
#   以實際經過時間（$SECONDS）計時，每 15 秒回報一次，避免長時間靜默看起來像卡死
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

# ==== 認證 ====
# 目的：載入認證、K8s 查詢與 patch-state 共用層，登入臨時 kubeconfig。
# 依賴：lib/auth.sh 的 oc_login_required；需要 SERVER / TOKEN / INSECURE / die。
#       lib/k8s-check.sh、lib/patch-state.sh。
command -v oc >/dev/null 2>&1 || die "找不到 oc CLI"

# shellcheck source=/dev/null
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/auth.sh"
# shellcheck source=/dev/null
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/k8s-check.sh"
# shellcheck source=/dev/null
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/patch-state.sh"
oc_login_required

# 本腳本在「修改既有資源」時使用的模組名稱（供 patch-state 的 orig|owners 記錄）
PS_MODULE="observe"

# ---- 歸屬檢查（與 cleanup.sh 的 managed-by 契約一致）----
# 本腳本套用的資源在 YAML 內帶 managed-by=ai-model-governance-flow；
# 若同名資源已由其他流程管理 → 不覆蓋（避免接管別人的 MinIO / LokiStack）
MANAGED_VAL="ai-model-governance-flow"

# managed_label <ns> <kind> <name>
# 目的：讀取資源的 managed-by 標籤值。
# 參數：$1 = namespace；$2 = kind；$3 = name。
# 輸出：stdout 標籤值；不存在／無標籤 → 空字串。
# 依賴：oc。
managed_label() {
  local ns="$1" kind="$2" name="$3"
  oc get "$kind" "$name" -n "$ns" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}' 2>/dev/null || true
}

# resource_exists <kind> <name> <ns>
# 目的：判斷資源是否存在。
# 參數：$1 = kind；$2 = name；$3 = namespace。
# 回傳：0 = 存在；1 = 不存在或查詢失敗。
# 依賴：oc。
resource_exists() { oc get "$1" "$2" -n "$3" >/dev/null 2>&1; }

# guard_managed <kind> <name>
# 目的：若同名資源由其他流程管理，拒絕覆蓋並中止。
# 參數：$1 = kind；$2 = name；namespace 固定 $NS。
# 回傳：0 = 可套用；1 = 其他流程管理（die）。
# 依賴：resource_exists / managed_label、oc。
# 副作用：可能中止整個腳本。
guard_managed() {
  local kind="$1" name="$2" label
  resource_exists "$kind" "$name" "$NS" || return 0
  label="$(managed_label "$NS" "$kind" "$name")"
  if [ -n "$label" ] && [ "$label" != "$MANAGED_VAL" ]; then
    die "$kind/$name（ns=$NS）已存在且由其他流程管理（managed-by=$label）→ 不覆蓋既有資源；請確認可安全接管（移除該標籤）後重跑"
  fi
  [ "$label" != "$MANAGED_VAL" ] && info "$kind/$name 已存在但無管理標籤 → 本次套用會補上 managed-by=$MANAGED_VAL"
  return 0
}

# module/00-minio（install_minio.sh）是否已就緒到可沿用：Secret minio-info + Service minio-svc
#   兩者都存在才視為「已有 S3 底座」；只看 Pod 會誤判（Pod 可能剛被刪）
# 回傳：0 = minio-info Secret 與 minio-svc Service 都在；1 = 不完整。
# 依賴：oc。
shared_minio_ok() {
  oc get secret minio-info -n minio-dev >/dev/null 2>&1 || return 1
  oc get service minio-svc -n minio-dev >/dev/null 2>&1 || return 1
  return 0
}

# ---- 觀測性鏈路元件的存在性判斷（供 wait_until 使用，回傳 0 = 已存在）----
# tp_exists
# 目的：判斷 openshift-ingress 是否已有 TelemetryPolicy。
# 回傳：0 = 至少一筆；1 = 無。
# 依賴：oc、grep。
tp_exists() { oc get telemetrypolicies.extensions.kuadrant.io -n openshift-ingress -o name 2>/dev/null | grep -q .; }

# istio_telemetry_exists
# 目的：判斷 openshift-ingress 是否已有 Istio Telemetry。
# 回傳：0 = 至少一筆；1 = 無。
# 依賴：oc、grep。
istio_telemetry_exists() { oc get telemetry.telemetry.istio.io -n openshift-ingress -o name 2>/dev/null | grep -q .; }

# LokiStack 的 storage.secret 必須與 LokiStack 同 namespace →
# shared 模式把 minio-info 的憑證複製成 $NS/minio-secret（Loki operator 專屬 key 名稱）
# 目的：驗證 minio-secret 的 5 個 key、bucket 名稱與 shared endpoint。
# 參數：無；使用 $NS / $BUCKET / $MINIO_SOURCE。
# 依賴：oc、base64、pass / fail / warn。
verify_minio_secret() {
  [ "$DRY_RUN" = true ] && return 0
  local missing_keys="" k secret_bucket
  # static 模式只認這 5 個 key（不是 AWS SDK 的變數名）
  for k in access_key_id access_key_secret bucketnames endpoint region; do
    [ -n "$(oc get secret minio-secret -n "$NS" -o jsonpath="{.data.$k}" 2>/dev/null)" ] || missing_keys="$missing_keys $k"
  done
  if [ -z "$missing_keys" ]; then
    pass "Secret minio-secret 的 5 個必要 key 齊備"
  else
    fail "Secret minio-secret 缺少 key：$missing_keys → LokiStack 會停在 MissingObjectStorageSecret/InvalidObjectStorageSecret"
    FAILED=$((FAILED+1))
  fi
  # bucket 名稱三處必須一致：Job 建立 / Secret 的 bucketnames / LokiStack 使用該 Secret
  secret_bucket="$(oc get secret minio-secret -n "$NS" -o jsonpath='{.data.bucketnames}' 2>/dev/null | base64 -d 2>/dev/null || true)"
  if [ -n "$secret_bucket" ] && [ "$secret_bucket" != "$BUCKET" ]; then
    warn "Secret 的 bucketnames=$secret_bucket 與實際建立的 bucket=$BUCKET 不一致 → Loki 寫入會失敗"
  fi
  # shared 模式：確認 endpoint 指到共用的 minio-dev（cross-ns 必須用完整 .svc 名稱）
  if [ "$MINIO_SOURCE" = shared ]; then
    local ep
    ep="$(oc get secret minio-secret -n "$NS" -o jsonpath='{.data.endpoint}' 2>/dev/null | base64 -d 2>/dev/null || true)"
    case "$ep" in
      *minio-svc.minio-dev.svc*) pass "Secret endpoint 指向共用 MinIO：$ep" ;;
      *) warn "Secret endpoint=$ep 未指向 minio-svc.minio-dev.svc → Loki 可能連不到共用 MinIO" ;;
    esac
  fi
}

# ============ Step 0：前置檢查 ============
step "Step 0：前置檢查（Operator / CRD / Namespace / StorageClass）"

# 0-1 loki-operator：唯一「必要」的 operator（提供 LokiStack CRD）
if operator_ready loki-operator; then
  pass "loki-operator 已就緒（CSV Succeeded）"
else
  die "loki-operator 未就緒 —— Operator 由使用者手動安裝（本腳本不裝）；安裝步驟見 platform-config/observability/README.md"
fi
crd_exists lokistacks.loki.grafana.com \
  && pass "CRD lokistacks.loki.grafana.com 存在" \
  || die "缺少 CRD lokistacks.loki.grafana.com（loki-operator 未完成安裝；oc get pods -n openshift-operators-redhat）"

# 0-2 其餘三個 operator：只影響 DSCI 的 metrics/tracing，不阻擋本腳本
for kw in cluster-observability-operator tempo-operator opentelemetry-operator; do
  ph="$(csv_phase "$kw")"
  if [ "$ph" = "Succeeded" ]; then
    pass "$kw 已就緒（CSV Succeeded）"
  else
    warn "$kw 未就緒（phase=${ph:-無 CSV}）→ 不影響 usage logging；僅 RHOAI 的 metrics/tracing 需要它"
  fi
done

# 0-3 Namespace：由 RHOAI 建立，本腳本只使用、不建立也不刪除
if oc_retry 3 get ns "$NS" >/dev/null 2>&1; then
  pass "Namespace $NS 存在（RHOAI 建立，本腳本不管理）"
else
  die "Namespace $NS 不存在 —— 請先確認 RHOAI 就緒（DSCI 的 monitoring 需為 Managed）：oc get dsci default-dsci -o yaml"
fi

# 0-4 default StorageClass：MinIO PVC 與 LokiStack 都靠它（清單刻意不寫死 SC）
DEFAULT_SC="$(oc_retry 3 get storageclass \
  -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{"\n"}{end}' 2>/dev/null | head -1)"
if [ -z "$DEFAULT_SC" ]; then
  DEFAULT_SC="$(oc_retry 3 get storageclass \
    -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.beta\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{"\n"}{end}' 2>/dev/null | head -1)"
fi
if [ -n "$STORAGE_CLASS_ARG" ]; then
  # 使用者指定優先；LokiStack 的 spec.storageClassName 是 CRD 必填（Step 3 會渲染進去）
  if oc get storageclass "$STORAGE_CLASS_ARG" >/dev/null 2>&1; then
    STORAGE_CLASS="$STORAGE_CLASS_ARG"
    pass "StorageClass（--storage-class）= $STORAGE_CLASS"
  else
    die "指定的 StorageClass 不存在：$STORAGE_CLASS_ARG（可用：oc get storageclass）"
  fi
elif [ -n "$DEFAULT_SC" ]; then
  STORAGE_CLASS="$DEFAULT_SC"
  pass "StorageClass = $STORAGE_CLASS（叢集 default）"
else
  die "叢集沒有 default StorageClass → MinIO PVC 與 LokiStack 都會卡在 Pending；請先設定 default SC 或用 --storage-class 指定"
fi
prov="$(oc get storageclass "$STORAGE_CLASS" -o jsonpath='{.provisioner}' 2>/dev/null)"
[ "$prov" = "kubernetes.io/no-provisioner" ] && warn "StorageClass $STORAGE_CLASS 為 no-provisioner（只能綁既有 PV）→ PVC 可能永遠 Pending"

# 0-5 MinIO 來源：前面已跑過 module/00-minio（minio-dev）就沿用，不重複建第二套 MinIO
case "$MINIO_SOURCE" in
  auto)
    if shared_minio_ok; then MINIO_SOURCE=shared; else MINIO_SOURCE=dedicated; fi ;;
  shared)
    shared_minio_ok || die "指定 --minio-source shared，但找不到 minio-dev 的 Secret minio-info 或 Service minio-svc → 請先執行 bash scripts/install_minio.sh" ;;
  dedicated) : ;;
  *) die "無效的 --minio-source：$MINIO_SOURCE（可用 auto / shared / dedicated）" ;;
esac
if [ "$MINIO_SOURCE" = shared ]; then
  pass "MinIO 來源：沿用 module/00-minio（minio-dev/minio-svc），不重複建立"
else
  pass "MinIO 來源：自建（ns=$NS，01-usage-logging/minio.yaml）"
fi

# ============ Step 1：MinIO ============
if skip_stage 1; then info "略過 Step 1（--upto $UPTO）"; else
if [ "$MINIO_SOURCE" = shared ]; then
step "Step 1：沿用共用 MinIO（minio-dev/minio）"
if wait_until "共用 MinIO（minio-dev/minio）就緒" 180 \
     oc wait --for=condition=Available deployment/minio -n minio-dev --timeout=10s; then
  pass "共用 MinIO 已就緒（PVC/Deployment 由 module/00-minio 管理，本腳本不碰）"
else
  fail "共用 MinIO（minio-dev/minio）未就緒"
  info "排查：oc get pods -n minio-dev；oc logs -n minio-dev deploy/minio --tail=50"
  FAILED=$((FAILED+1))
  die "共用 MinIO 未就緒 → bucket 與 LokiStack 必然失敗；可先用 bash scripts/install_minio.sh 修復"
fi
else
step "Step 1：MinIO（PVC minio-data + Deployment + Service）"

for pair in "persistentvolumeclaim|minio-data" "deployment|minio" "service|minio" "job|minio-create-bucket"; do
  guard_managed "${pair%%|*}" "${pair##*|}"
done

# Job spec 不可變更 → 每輪先刪再建，確保 bucket 真的重跑一次
if [ "$DRY_RUN" = false ] && oc get job minio-create-bucket -n "$NS" >/dev/null 2>&1; then
  oc delete job minio-create-bucket -n "$NS" --ignore-not-found --wait=true >/dev/null 2>&1 \
    && info "已刪除舊的 bucket Job（將隨清單重建）" \
    || warn "刪除舊的 bucket Job 失敗 → 若等一下 Job 未完成，請手動 oc delete job minio-create-bucket -n $NS"
fi

run oc apply -f "$OBS/01-usage-logging/minio.yaml" || die "套用 minio.yaml 失敗"
pass "已套用 minio.yaml（PVC minio-data / Deployment minio / Service minio / bucket Job）"

if wait_until "Deployment minio 就緒" 300 \
     oc wait --for=condition=Available deployment/minio -n "$NS" --timeout=10s; then
  pass "MinIO 已就緒"
else
  fail "MinIO Deployment 未在時限內就緒"
  info "排查：oc get pods -n $NS -l app=minio；oc describe pvc minio-data -n $NS"
  info "      PVC 長時間 Pending 多為 StorageClass／容量問題；映像拉取失敗看 oc describe pod"
  info "      oc logs -n $NS deploy/minio --tail=50"
  FAILED=$((FAILED+1))
  die "MinIO 未就緒 → 後續 bucket Job 與 LokiStack 必然失敗，先修這裡再重跑"
fi
fi
fi

# ============ Step 2：bucket Job + S3 Secret ============
if skip_stage 2; then info "略過 Step 2（--upto $UPTO）"; else
if [ "$MINIO_SOURCE" = shared ]; then
step "Step 2：bucket（$BUCKET）建在共用 MinIO + LokiStack 的 S3 憑證 Secret"

# bucket Job 必須放在 minio-dev：Secret 只能被「同 namespace」的 Pod 用 env 引用
SHARED_JOB_NS="minio-dev"; SHARED_JOB="loki-create-bucket"
if [ "$DRY_RUN" = false ] && oc get job "$SHARED_JOB" -n "$SHARED_JOB_NS" >/dev/null 2>&1; then
  oc delete job "$SHARED_JOB" -n "$SHARED_JOB_NS" --ignore-not-found --wait=true >/dev/null 2>&1 \
    && info "已刪除舊的 bucket Job（$SHARED_JOB_NS/$SHARED_JOB）" \
    || warn "刪除舊 Job 失敗 → 若 Job 未完成請手動 oc delete job $SHARED_JOB -n $SHARED_JOB_NS"
fi
cat > "$TMPD/bucket-job.yaml" <<'YAML'
apiVersion: batch/v1
kind: Job
metadata:
  name: loki-create-bucket
  namespace: minio-dev
  labels:
    app.kubernetes.io/part-of: maas-observability
    app.kubernetes.io/managed-by: ai-model-governance-flow
spec:
  template:
    metadata:
      labels:
        app.kubernetes.io/part-of: maas-observability
    spec:
      restartPolicy: OnFailure
      containers:
        - name: mc
          image: quay.io/rhtw/tools:1.2.0
          env:
            - name: HOME
              value: /tmp
            - name: AWS_ACCESS_KEY_ID
              valueFrom:
                secretKeyRef: { name: minio-info, key: AWS_ACCESS_KEY_ID }
            - name: AWS_SECRET_ACCESS_KEY
              valueFrom:
                secretKeyRef: { name: minio-info, key: AWS_SECRET_ACCESS_KEY }
            - name: AWS_S3_ENDPOINT
              valueFrom:
                secretKeyRef: { name: minio-info, key: AWS_S3_ENDPOINT }
          command: ["/bin/sh", "-c"]
          args:
            - |
              until mc alias set local "$AWS_S3_ENDPOINT" "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY"; do
                echo "Waiting for MinIO ($AWS_S3_ENDPOINT)..."
                sleep 5
              done
              mc mb local/loki --ignore-existing
              echo "Bucket 'loki' ready"
  backoffLimit: 5
YAML
run oc apply -f "$TMPD/bucket-job.yaml" || die "套用 bucket Job 失敗（ns=minio-dev）"
if wait_until "bucket Job 完成（共用 MinIO）" 300 \
     oc wait --for=condition=complete job/loki-create-bucket -n minio-dev --timeout=10s; then
  pass "bucket 已建立（$BUCKET @ minio-dev）"
  if [ "$DRY_RUN" = false ]; then
    oc logs -n minio-dev job/loki-create-bucket --tail=20 2>/dev/null | sed 's/^/     /' || true
  fi
else
  fail "bucket Job 未完成（共用 MinIO）"
  info "排查：oc get pods -n minio-dev -l job-name=loki-create-bucket"
  info "      oc logs -n minio-dev job/loki-create-bucket --tail=50"
  info "      仍是 Failed → oc delete job loki-create-bucket -n minio-dev 後重跑"
  FAILED=$((FAILED+1))
fi

# LokiStack 的 storage.secret 只讀同 namespace → 從 minio-info 取憑證，在 $NS 重建（Loki 專屬 key）
if [ "$DRY_RUN" = true ]; then
  info "[dry-run] oc create secret generic minio-secret -n $NS（憑證來自 minio-dev/minio-info）"
else
  AK="$(oc get secret minio-info -n minio-dev -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' 2>/dev/null | base64 -d 2>/dev/null || true)"
  SK="$(oc get secret minio-info -n minio-dev -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' 2>/dev/null | base64 -d 2>/dev/null || true)"
  if [ -z "$AK" ] || [ -z "$SK" ]; then
    fail "無法從 minio-dev/minio-info 取得 AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY → 確認 module/00-minio 狀態"
    info "      oc get secret minio-info -n minio-dev -o jsonpath='{.data}'"
    FAILED=$((FAILED+1))
  else
    guard_managed secret minio-secret
    oc create secret generic minio-secret -n "$NS" \
      --from-literal=access_key_id="$AK" \
      --from-literal=access_key_secret="$SK" \
      --from-literal=bucketnames="$BUCKET" \
      --from-literal=endpoint="http://minio-svc.minio-dev.svc:9000" \
      --from-literal=region="us-east-1" \
      --dry-run=client -o yaml > "$TMPD/minio-secret.yaml" || die "產生 minio-secret 清單失敗"
    oc apply -f "$TMPD/minio-secret.yaml" || die "套用 $NS/minio-secret 失敗"
    # 標記為本專案產出 + 記錄來源，cleanup/排障時可辨識
    oc label secret minio-secret -n "$NS" \
      app.kubernetes.io/part-of=maas-observability \
      app.kubernetes.io/managed-by="$MANAGED_VAL" --overwrite >/dev/null 2>&1 || true
    oc annotate secret minio-secret -n "$NS" governance.modelops/source=minio-dev --overwrite >/dev/null 2>&1 || true
    pass "已在 $NS 建立 minio-secret（憑證複製自 minio-info，endpoint 指向 minio-svc.minio-dev.svc:9000）"
  fi
fi
else
step "Step 2：bucket（$BUCKET）+ LokiStack 的 S3 憑證 Secret"

if wait_until "bucket Job 完成" 300 \
     oc wait --for=condition=complete job/minio-create-bucket -n "$NS" --timeout=10s; then
  pass "bucket 已建立（$BUCKET）"
  if [ "$DRY_RUN" = false ]; then
    oc logs -n "$NS" job/minio-create-bucket --tail=20 2>/dev/null | sed 's/^/     /' || true
  fi
else
  fail "bucket Job 未完成"
  info "排查：oc get pods -n $NS -l job-name=minio-create-bucket"
  info "      oc logs -n $NS job/minio-create-bucket --tail=50"
  info "      若 MinIO 剛重啟，Job 會自行重試；仍是 Failed 就 oc delete job minio-create-bucket -n $NS 後重跑腳本"
  FAILED=$((FAILED+1))
fi

run oc apply -f "$OBS/01-usage-logging/secret-minio-s3.yaml" || die "套用 secret-minio-s3.yaml 失敗"
pass "已套用 Secret minio-secret"
fi

# 兩種模式共用：Secret key 完整性 + bucket 名稱一致性（shared 另驗 endpoint）
verify_minio_secret
fi

# ============ Step 3：LokiStack ============
if skip_stage 3; then info "略過 Step 3（--upto $UPTO）"; else
step "Step 3：LokiStack usage（storage=minio-secret / tenants=openshift-logging）"

guard_managed lokistack usage

# LokiStack 的 spec.storageClassName 是 CRD 必填：省略會被 API server 拒絕
#   The LokiStack "usage" is invalid: spec.storageClassName: Required value
# → 由模板渲染叢集 SC（kustomize 不處理 .tmpl，故 LokiStack 不在 kustomization 內）
sed -e "s|\${STORAGE_CLASS}|$(esc "$STORAGE_CLASS")|g" \
    "$OBS/01-usage-logging/lokistack.yaml.tmpl" > "$TMPD/lokistack.yaml" \
  || die "渲染 lokistack.yaml.tmpl 失敗"
leftover="$(grep -o '\${[A-Z_][A-Z0-9_]*}' "$TMPD/lokistack.yaml" 2>/dev/null | sort -u | tr '\n' ' ' || true)"
[ -n "$leftover" ] && die "lokistack 模板仍有未替換的佔位符：$leftover"

run oc apply -f "$TMPD/lokistack.yaml" || die "套用 lokistack.yaml 失敗（storageClassName=$STORAGE_CLASS）"
pass "已套用 LokiStack usage（storageClassName=$STORAGE_CLASS）"

if wait_until "LokiStack usage Ready" 420 \
     oc wait --for=condition=Ready lokistack/usage -n "$NS" --timeout=10s; then
  pass "LokiStack usage Ready=True"
else
  fail "LokiStack 未在時限內 Ready"
  info "目前條件：$(oc get lokistack usage -n "$NS" -o jsonpath='{range .status.conditions[*]}{.type}={.status}({.reason}) {end}' 2>/dev/null)"
  info "常見 reason：InsufficientStorage（SC/容量不足）、MissingObjectStorageSecret / InvalidObjectStorageSecret（Secret 或 bucket）、InvalidStorageSchema（schemas 版本/日期）"
  info "排查：oc get pods -n $NS -l app.kubernetes.io/instance=usage；oc logs -n $NS deploy/usage-gateway --tail=50"
  FAILED=$((FAILED+1))
fi
fi

# ============ Step 4：（選配）DSCI monitoring 級聯 ============
if skip_stage 4; then info "略過 Step 4（--upto $UPTO）"; else
if [ "$WITH_DSCI_MONITORING" = false ]; then
  info "略過 Step 4：DSCI monitoring 為選配（--with-dsci-monitoring）；不開則 Observability Dashboard 沒有資料源"
else
step "Step 4：（選配）DSCI monitoring（MonitoringStack / ThanosQuerier / Perses / tracing）"

# 前置：缺任何一個 operator，cascade 會卡住（guide：OTel 缺失會阻斷整條鏈）
missing_ops=""
for kw in cluster-observability-operator tempo-operator opentelemetry-operator; do
  [ "$(csv_phase "$kw")" = "Succeeded" ] || missing_ops="$missing_ops $kw"
done
if [ -n "$missing_ops" ]; then
  die "DSCI monitoring 需要這些 operator 先就緒：$missing_ops（缺一個就會讓 cascade 卡住，不會自己好）"
fi

DSCI="$(oc get dsci -o name 2>/dev/null | head -1 | sed 's|.*/||')"
[ -z "$DSCI" ] && die "找不到 DSCInitialization（oc get dsci）→ 請先完成 scripts/install_maas.sh"
info "使用 DSCInitialization/$DSCI"

# 記錄 spec.monitoring 的原值後再 patch；cleanup 時才能還原（不是盲目刪欄位）。
# 探針指向葉節點 .spec.monitoring.metrics.storage.size —— 物件型欄位無法直接比對字串。
ps_apply "$PS_MODULE" "dscinitialization" "$DSCI" "" \
  ".spec.monitoring" \
  "{\"namespace\":\"$NS\",\"metrics\":{\"replicas\":1,\"storage\":{\"size\":\"5Gi\",\"retention\":\"90d\"}},\"traces\":{\"sampleRatio\":\"0.1\",\"storage\":{\"backend\":\"pv\",\"retention\":\"2160h\"}}}" \
  ".spec.monitoring.metrics.storage.size" "5Gi" \
  || die "patch DSCI 失敗"
pass "已設定 DSCI monitoring（metrics 5Gi/90d；traces sampleRatio=0.1，retention 2160h）"

if wait_until "DSCI Ready（cascade 收斂）" 600 \
     oc wait --for=jsonpath='{.status.phase}'=Ready "dsci/$DSCI" --timeout=10s; then
  pass "DSCI Ready（monitoring 級聯已收斂）"
else
  warn "DSCI 未在時限內 Ready → 級聯可能仍在建立（監控 stack 較慢，可稍後再查）"
  info "排查：oc get dsci $DSCI -o yaml | sed -n '/status:/,\$p'"
  info "      oc get monitoringstack,perses,thanosquerier -n $NS 2>/dev/null"
  FAILED=$((FAILED+1))
fi
fi
fi

# ============ Step 5：（選配）tenant telemetry ============
if skip_stage 5; then info "略過 Step 5（--upto $UPTO）"; else
if [ "$WITH_TELEMETRY" = false ]; then
  info "略過 Step 5：tenant telemetry 為選配（--with-telemetry）；不開則指標沒有 model/subscription 標籤"
else
step "Step 5：（選配）tenant telemetry（TelemetryPolicy / Istio Telemetry）"

# 3.5 用 MaasTenantConfig；3.4 退回 Tenant —— 都是「取第一個」
T_KIND=""; T_NS=""; T_NAME=""
read -r T_NS T_NAME <<<"$(oc get maastenantconfig -A -o jsonpath='{.items[0].metadata.namespace} {.items[0].metadata.name}' 2>/dev/null)"
if [ -n "$T_NAME" ]; then
  T_KIND="maastenantconfig"
else
  read -r T_NS T_NAME <<<"$(oc get tenant -A -o jsonpath='{.items[0].metadata.namespace} {.items[0].metadata.name}' 2>/dev/null)"
  [ -n "$T_NAME" ] && T_KIND="tenant"
fi
[ -z "$T_NAME" ] && die "找不到 MaasTenantConfig / Tenant（models-as-a-service）→ 請先建立 tenant"

# 透過 patch-state 記錄原值（逐項還原用），失敗即中止
ps_apply "$PS_MODULE" "$T_KIND" "$T_NAME" "$T_NS" \
  ".spec.telemetry.enabled" "true" \
  ".spec.telemetry.enabled" "true" \
  || die "patch $T_KIND/$T_NAME telemetry 失敗"
pass "已啟用 $T_KIND/$T_NAME 的 telemetry（ns=$T_NS）"

if wait_until "TelemetryPolicy 建立（operator 自動）" 180 tp_exists; then
  pass "TelemetryPolicy 已建立（openshift-ingress）"
else
  warn "TelemetryPolicy 尚未出現 → 指標不會帶 model/subscription 標籤"
  info "排查：oc get $T_KIND $T_NAME -n $T_NS -o yaml | sed -n '/status:/,\$p'"
  FAILED=$((FAILED+1))
fi
if wait_until "Istio Telemetry 建立（operator 自動）" 180 istio_telemetry_exists; then
  pass "Istio Telemetry 已建立（按訂閱的 REQUEST_DURATION）"
else
  warn "Istio Telemetry 尚未出現（只影響延遲維度）"
fi
info "（可選）MaaS UI 的「按使用者」用量需要開 captureUser："
info "  oc patch $T_KIND $T_NAME -n $T_NS --type=merge -p '{\"spec\":{\"telemetry\":{\"metrics\":{\"captureUser\":true}}}}'"
fi
fi

# ============ Step 6：（選配）MaaS usageLogging ============
if skip_stage 6; then info "略過 Step 6（--upto $UPTO）"; else
if [ "$WITH_USAGE_LOGGING" = false ]; then
  info "略過 Step 6：usageLogging 為選配（--with-usage-logging）；不開則 Gateway 不會把日誌送進 Loki"
else
step "Step 6：（選配）MaaS Config usageLogging（Gateway → OTel Collector → Loki）"

if ! oc get configs.maas.opendatahub.io default >/dev/null 2>&1; then
  die "找不到 configs.maas.opendatahub.io/default → 請先完成 scripts/install_maas.sh（MaaS 3.5）"
fi
# 交給 patch-state：已為 true 則不登記歸屬（不是本模組開的），否則記錄原值後 patch
ps_apply "$PS_MODULE" "configs.maas.opendatahub.io" "default" "" \
  ".spec.usageLogging" "true" \
  ".spec.usageLogging" "true" \
  || die "patch usageLogging 失敗"
pass "spec.usageLogging=true（operator 開始建立 EnvoyFilter / OTel Collector / Perses）"

if wait_until "EnvoyFilter maas-model-access-logs" 300 \
     oc get envoyfilter maas-model-access-logs -n openshift-ingress; then
  pass "EnvoyFilter maas-model-access-logs 已建立（Gateway 開始產生 OTLP 訪問日誌）"
else
  fail "EnvoyFilter 未建立 → Gateway 不會產生訪問日誌"
  info "排查：oc get configs.maas.opendatahub.io default -o yaml | sed -n '/status:/,\$p'"
  FAILED=$((FAILED+1))
fi

if wait_until "OpenTelemetryCollector usage-logs" 300 \
     oc get opentelemetrycollector usage-logs -n "$NS"; then
  pass "OTel Collector usage-logs 已建立"
else
  fail "OTel Collector usage-logs 未建立 → 日誌不會進 LokiStack"
  info "排查：oc get opentelemetrycollector -n $NS；oc get pods -n $NS | grep usage-logs"
  FAILED=$((FAILED+1))
fi

# Perses 儀表板可能不在 $NS、名稱也可能不含 usage-logs → 用 -A 掃全叢集並回報總數。
# 關鍵：不能用 `2>/dev/null | grep -c` —— 查詢失敗會與「真的 0 個」變成同一個結果。
# 實測（2026-10-28）：此寫法讓 2 個 maas-usage-logs 儀表板被誤報成 0。
if ul_perses_all="$(oc get persesdashboard -A --no-headers 2>&1)"; then
  ul_perses_total="$(printf '%s' "$ul_perses_all" | grep -c . || true)"
  ul_perses="$(printf '%s' "$ul_perses_all" | grep -c -i 'usage' || true)"
  if [ "${ul_perses:-0}" -gt 0 ]; then
    pass "Perses 儀表板 ${ul_perses} 個與 usage 相關（全叢集共 ${ul_perses_total} 個）"
  elif [ "${ul_perses_total:-0}" -gt 0 ]; then
    warn "有 ${ul_perses_total} 個 Perses 儀表板，但名稱不含 usage → oc get persesdashboard -A 確認"
  else
    warn "查無任何 Perses 儀表板（可能仍在建立；或叢集非 3.5；或 CRD 未 served）"
  fi
else
  ul_perses="?"; ul_perses_total="?"
  warn "查詢 persesdashboard 失敗（不是「0 個」，是查不到）：$(printf '%s' "$ul_perses_all" | head -1)"
fi
fi
fi

# ============ Step 7：（選配）Limitador Redis ============
if skip_stage 7; then info "略過 Step 7（--upto $UPTO）"; else
if [ "$WITH_REDIS" = false ]; then
  info "略過 Step 7：Limitador Redis 為選配（要啟用請加 --with-limitador-redis）"
else
step "Step 7：（選配）Limitador 的 Redis 持久化"
if ! oc get limitador limitador -n kuadrant-system >/dev/null 2>&1; then
  warn "找不到 Limitador CR（kuadrant-system）→ 跳過；請先執行 scripts/install_gateway.sh（Kuadrant）"
else
  run oc apply -k "$OBS/03-limitador-redis" || die "套用 03-limitador-redis 失敗"
  pass "已套用 Redis（redis-limitador）+ Secret redis-config（kuadrant-system）"

  if wait_until "Deployment redis 就緒" 180 \
       oc wait --for=condition=Available deployment/redis -n redis-limitador --timeout=10s; then
    pass "Redis 已就緒"
  else
    fail "Redis Deployment 未就緒（Limitador 會退回記憶體計數）"
    info "排查：oc get pods -n redis-limitador；oc logs -n redis-limitador deploy/redis --tail=50"
    FAILED=$((FAILED+1))
  fi

  # merge patch 只加 spec.storage.redis：Limitador CR 由 Kuadrant operator 維護，
  # 整份 apply 會覆蓋 operator 填入的其他欄位。
  # 透過 patch-state 記錄原值，cleanup 時可精準還原（而不是把整個 storage 刪掉）。
  ps_apply "$PS_MODULE" "limitador" "limitador" "kuadrant-system" \
    ".spec.storage.redis" '{"configSecretRef":{"name":"redis-config"}}' \
    ".spec.storage.redis.configSecretRef.name" "redis-config" \
    || die "patch Limitador 失敗"
  pass "Limitador 已切換為 Redis 儲存（operator 會滾動重啟）"

  if wait_until "Limitador rollout 完成" 300 \
       oc rollout status deployment/limitador -n kuadrant-system --timeout=10s; then
    pass "Limitador 已就緒並連上 Redis"
  else
    warn "Limitador rollout 未完成 → 確認 oc get pods -n kuadrant-system | grep -i limitador；Redis 連線字串為 redis://redis-service.redis-limitador.svc:6379"
  fi

  # 計數存活驗證（guide Step 7c）：重啟 Limitador 前後 Redis key 數應一致
  db_before="$(oc exec -n redis-limitador deploy/redis -- redis-cli DBSIZE 2>/dev/null | tr -d '\r' || true)"
  if [ -z "$db_before" ]; then
    warn "取不到 Redis DBSIZE（redis-cli 不可用？）→ 略過計數存活驗證"
  else
    info "重啟前 DBSIZE=$db_before（重啟 Limitador 驗證計數是否存活）"
    oc delete pod -n kuadrant-system -l app=limitador --wait=false >/dev/null 2>&1 || true
    if wait_until "Limitador Pod 重建完成" 180 \
         oc wait --for=condition=ready pod -n kuadrant-system -l app=limitador --timeout=10s; then
      db_after="$(oc exec -n redis-limitador deploy/redis -- redis-cli DBSIZE 2>/dev/null | tr -d '\r' || true)"
      if [ "$db_after" != "$db_before" ]; then
        fail "重啟後 DBSIZE 由 $db_before 變為 $db_after → 計數沒有走 Redis"
        info "排查：oc get limitador limitador -n kuadrant-system -o jsonpath='{.spec.storage}'"
        FAILED=$((FAILED+1))
      elif [ "$db_after" = "0" ]; then
        warn "重啟前後 DBSIZE 都是 0（尚無推理請求）→ 無法證明持久化，發幾個請求後重跑 Step 7"
      else
        pass "重啟後 DBSIZE=$db_after（與重啟前相同）→ 計數存活於 Redis"
      fi
    else
      warn "Limitador Pod 未在時限內回來 → 略過存活驗證"
    fi
  fi
fi
fi
fi

# ============ Step 8：驗證彙總 ============
step "Step 8：驗證彙總"
if [ "$DRY_RUN" = false ]; then
  ls_ready="$(oc get lokistack usage -n "$NS" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
  ls_size="$(oc get lokistack usage -n "$NS" -o jsonpath='{.spec.size}' 2>/dev/null || true)"
  ls_sc="$(oc get lokistack usage -n "$NS" -o jsonpath='{.spec.storageClassName}' 2>/dev/null || true)"
  # LokiStack 名為 usage → operator 產生的資源是 usage-<component>（名稱不含 "loki"），
  # 所以不能 grep "loki"；以 label instance=usage 為主，退回名稱前綴
  loki_pods="$(oc get pods -n "$NS" -l app.kubernetes.io/instance=usage --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  if [ "${loki_pods:-0}" -eq 0 ]; then
    loki_pods="$(oc get pods -n "$NS" --no-headers 2>/dev/null | grep -c 'usage-' || true)"
  fi
  secret_state="$([ -n "$(oc get secret minio-secret -n "$NS" -o name 2>/dev/null)" ] && echo Exists || echo Missing)"

  # 上層鏈路（DSCI / telemetry / usageLogging）：只讀狀態，不因缺失而中斷
  dsci_phase="$(oc get dsci -o jsonpath='{.items[0].status.phase}' 2>/dev/null || true)"
  # DSCI 即使沒設 metrics 也會 Ready → 真正要看的是 spec.monitoring.metrics 有沒有填
  dsci_metrics="$(oc get dsci -o jsonpath='{.items[0].spec.monitoring.metrics.storage.size}' 2>/dev/null || true)"
  tenant_state="$(oc get maastenantconfig -A -o jsonpath='{.items[0].spec.telemetry.enabled}' 2>/dev/null || true)"
  [ -z "$tenant_state" ] && tenant_state="$(oc get tenant -A -o jsonpath='{.items[0].spec.telemetry.enabled}' 2>/dev/null || true)"
  tp_n="$(oc get telemetrypolicies.extensions.kuadrant.io -n openshift-ingress -o name 2>/dev/null | wc -l | tr -d ' ')"
  ist_n="$(oc get telemetry.telemetry.istio.io -n openshift-ingress -o name 2>/dev/null | wc -l | tr -d ' ')"
  envoy_state="$([ -n "$(oc get envoyfilter maas-model-access-logs -n openshift-ingress -o name 2>/dev/null)" ] && echo Exists || echo Missing)"
  otelc_state="$([ -n "$(oc get opentelemetrycollector usage-logs -n "$NS" -o name 2>/dev/null)" ] && echo Exists || echo Missing)"
  ul_flag="$(oc get configs.maas.opendatahub.io default -o jsonpath='{.spec.usageLogging}' 2>/dev/null || true)"
  if ul_perses_all="$(oc get persesdashboard -A --no-headers 2>&1)"; then
    ul_perses_total="$(printf '%s' "$ul_perses_all" | grep -c . || true)"
    ul_perses="$(printf '%s' "$ul_perses_all" | grep -c -i 'usage' || true)"
  else
    ul_perses="?"; ul_perses_total="?"
  fi

  printf '%-34s %s\n' "loki-operator CSV"            "$(csv_line loki-operator)"
  printf '%-34s %s\n' "Namespace"                    "$NS"

  if [ "$MINIO_SOURCE" = shared ]; then
    # 沿用 module/00-minio：PVC/Deployment/Job 都在 minio-dev，本腳本只讀狀態
    pvc_phase="$(oc get pvc minio-volume -n minio-dev -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    mini_ready="$(oc get deploy minio -n minio-dev -o jsonpath='{.status.readyReplicas}/{.spec.replicas}' 2>/dev/null || true)"
    job_ok="$(oc get job loki-create-bucket -n minio-dev -o jsonpath='{.status.succeeded}' 2>/dev/null || true)"
    job_failed="$(oc get job loki-create-bucket -n minio-dev -o jsonpath='{.status.failed}' 2>/dev/null || true)"
    printf '%-34s %s\n' "MinIO 來源"                     "shared（module/00-minio）"
    printf '%-34s %s\n' "PVC minio-volume（minio-dev）" "${pvc_phase:-未知}"
    printf '%-34s %s\n' "Deployment minio（minio-dev）"  "${mini_ready:-0/1}"
    printf '%-34s %s\n' "bucket Job（minio-dev）"        "${job_ok:-0}/${job_failed:-0}"
  else
    pvc_phase="$(oc get pvc minio-data -n "$NS" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    mini_ready="$(oc get deploy minio -n "$NS" -o jsonpath='{.status.readyReplicas}/{.spec.replicas}' 2>/dev/null || true)"
    job_ok="$(oc get job minio-create-bucket -n "$NS" -o jsonpath='{.status.succeeded}' 2>/dev/null || true)"
    job_failed="$(oc get job minio-create-bucket -n "$NS" -o jsonpath='{.status.failed}' 2>/dev/null || true)"
    printf '%-34s %s\n' "MinIO 來源"                     "dedicated（$NS）"
    printf '%-34s %s\n' "PVC minio-data"                 "${pvc_phase:-未知}"
    printf '%-34s %s\n' "Deployment minio"               "${mini_ready:-0/1}"
    printf '%-34s %s\n' "bucket Job（succeeded/failed）"  "${job_ok:-0}/${job_failed:-0}"
  fi

  printf '%-34s %s\n' "Secret minio-secret"          "$secret_state"
  printf '%-34s %s\n' "LokiStack usage"              "Ready=${ls_ready:-未知} size=${ls_size:-?} sc=${ls_sc:-?}"
  printf '%-34s %s\n' "Loki Pods（instance=usage）"    "$loki_pods"

  # 上層鏈路（guide Step 4/5/6c）：後端 Ready ≠ 日誌進得來，這幾列才是關鍵
  printf '%-34s %s\n' "DSCI monitoring"               "phase=${dsci_phase:-?} metrics=${dsci_metrics:-未設定}"
  printf '%-34s %s\n' "tenant telemetry.enabled"      "${tenant_state:-未設定}"
  printf '%-34s %s\n' "TelemetryPolicy / Istio Telemetry" "$tp_n / $ist_n"
  printf '%-34s %s\n' "usageLogging"                  "${ul_flag:-未設定}"
  printf '%-34s %s\n' "EnvoyFilter / OTel Collector"  "$envoy_state / $otelc_state"
  printf '%-34s %s\n' "Perses usage-logs 儀表板"       "${ul_perses}（全叢集 ${ul_perses_total} 個）"

  if [ "$WITH_REDIS" = true ]; then
    ld_storage="$(oc get limitador limitador -n kuadrant-system -o jsonpath='{.spec.storage.redis.configSecretRef.name}' 2>/dev/null || true)"
    printf '%-34s %s\n' "Limitador storage.redis"    "${ld_storage:-未設定（記憶體計數）}"
  fi

  # 狀態對不上時給明確結論，不留「看起來都印出來了」的灰色地帶
  [ "${pvc_phase:-}" != "Bound" ] && warn "MinIO PVC 未 Bound（${pvc_phase:-未知}）→ 檢查 StorageClass 與容量"
  [ "$ls_ready" != "True" ] && [ "$FAILED" -eq 0 ] && warn "LokiStack 尚未 Ready → usage logging 還沒有日誌後端"
  [ "$ls_ready" = "True" ] && [ "${loki_pods:-0}" -eq 0 ] \
    && warn "LokiStack Ready 但查不到 Loki Pod → 確認 oc get pods -n $NS（資源名為 usage-<component>，不含 loki 字樣）"

  # 開關沒開 → 直接說「缺哪一個 flag」，避免「全綠但沒資料」
  if [ "$WITH_USAGE_LOGGING" = false ] && [ "${ul_flag:-}" != "true" ]; then
    warn "usageLogging 未啟用 → Gateway 不會把訪問日誌送進 Loki，Loki 永遠是空的（用 --with-usage-logging）"
  fi
  if [ "$WITH_USAGE_LOGGING" = true ] && { [ "$envoy_state" != "Exists" ] || [ "$otelc_state" != "Exists" ]; }; then
    warn "usageLogging 已開但鏈路資源未齊（EnvoyFilter=$envoy_state, OTelCollector=$otelc_state）→ 查 MaaS Config 的 status/events"
  fi
  if [ "${tenant_state:-}" != "true" ]; then
    info "tenant telemetry 未啟用 → 指標沒有 model/subscription 標籤（用 --with-telemetry）"
  fi
  if [ -z "${dsci_metrics:-}" ]; then
    info "DSCI 未設定 metrics/traces（phase 仍會是 Ready）→ Observability Dashboard 沒有資料源（用 --with-dsci-monitoring）"
  fi

  echo ""
  echo "鏈路自查（依序看：先確認開關，再確認資料）："
  printf '  %s\n' "1) 開關      : oc get configs.maas.opendatahub.io default -o jsonpath='{.spec.usageLogging}'"
  printf '  %s\n' "2) 產生端    : oc get envoyfilter maas-model-access-logs -n openshift-ingress"
  printf '  %s\n' "3) 收集端    : oc get opentelemetrycollector usage-logs -n $NS；oc logs -n $NS deploy/usage-logs-collector --tail=30"
  printf '  %s\n' "4) Loki 寫入 : oc logs -n $NS deploy/usage-distributor --tail=30 | grep -i push"
  printf '  %s\n' "5) 儀表板    : oc get persesdashboard -A | grep -i usage（Observe & monitor）"
  printf '  %s\n' "6) 指標另一條: oc get telemetrypolicies.extensions.kuadrant.io -n openshift-ingress"
fi

# ==== 結論 ====
echo ""
if [ "$DRY_RUN" = true ]; then
  pass "install_observe.sh（dry-run）完成：以上僅為預覽，未變更叢集"
  exit 0
fi
if [ "$FAILED" -gt 0 ]; then
  fail "有 $FAILED 項未通過，請依上方提示排查後重跑（腳本可重複執行）"
  exit 1
fi
pass "Observability 階段完成（LokiStack Ready、Loki Pods=${loki_pods:-?}）"
if [ "$WITH_USAGE_LOGGING" = true ]; then
  pass "usageLogging 已開啟 —— 發一次模型請求後看 Step 8 第 4 步（distributor 應出現 push）"
else
  info "尚未開啟 usageLogging（--with-usage-logging）：Loki 後端就緒，但不會有日誌進來"
fi
