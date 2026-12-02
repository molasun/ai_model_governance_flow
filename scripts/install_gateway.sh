#!/usr/bin/env bash
# install_gateway.sh — 安裝 Connectivity Link / Gateway API 系統配置（按依賴順序）
#
# 目的：
#   依序建立 Gateway API provider、Kuadrant、Authorino TLS、GatewayClass、Gateway、
#   Route 與 UWM，並驗證 istio-proxy memory 的 parametersRef 確實生效。
#
# 前置：
#   必須先執行 install_metallb.sh（Gateway 需要 LoadBalancer IP）。
#   rhcl-operator 需已安裝；本腳本不安裝 operator。
#
# 使用方式：
#   bash scripts/install_gateway.sh
#   bash scripts/install_gateway.sh --upto 2
#   bash scripts/install_gateway.sh --skip-uwm
#   bash scripts/install_gateway.sh --dry-run
#   bash scripts/install_gateway.sh --server https://api.x.x:6443 --token <tkn> [--insecure]
#
# 參數：
#   --upto <0-8>      只執行到指定階段；預設 8。階段 8 驗證仍會執行。
#   --skip-uwm        跳過 Step 7 User Workload Monitoring。
#   --dry-run         只印出變更命令；仍會做認證與唯讀檢查。
#   --server <url>    Kubernetes API server；優先於 OC_SERVER。
#   --token <token>   API token；優先於 OC_TOKEN。
#   --insecure        跳過 TLS 憑證驗證；僅適用測試／示範叢集。
#   -h, --help        顯示本 header。
#   未知參數會 FAIL 並以退出碼 1 結束。
#
# 環境變數：
#   OC_SERVER / OC_TOKEN        未給 CLI 參數時的認證來源。
#   CLUSTER_DOMAIN              覆寫自動取得的叢集網域。
#   MAAS_HOSTNAME               覆寫預設 maas.<CLUSTER_DOMAIN>。
#   TMPDIR                      rendered manifest 的暫存目錄；預設 /tmp。
#   NO_COLOR                    設為非空值時停用 ANSI 顏色。
#
# 階段順序：
#   0  前置檢查 + 取得 CLUSTER_DOMAIN / CERT_NAME / MAAS_HOSTNAME
#   1  Gateway API provider（GatewayClass）→ Kuadrant（Namespace + CR）→ 等待 Ready
#   2  Authorino Service 註解 → 等待 Secret authorino-server-cert 生成
#   3  patch Authorino CR（TLS listener / certSecretRef）→ 設定 CA bundle env
#   4  GatewayClass → 等待 Accepted
#   5  Gateway 資源 ConfigMap（istio-proxy memory=2Gi）—— 必須先於 Step 6
#   6  Gateway（渲染後套用）→ parametersRef 驗證 → Route
#   7  UWM（cluster-monitoring-config）
#   8  驗證彙總
#
# 依賴：
#   source-time：
#     lib/auth.sh        oc_login_required；需要 SERVER / TOKEN / INSECURE / die。
#     lib/k8s-check.sh   operator_ready / crd_exists。
#   執行期命令：
#     oc、awk、sed、tr、grep、head、cut、sort、wc、bash、sleep、rm。
#   選用依賴：
#     scripts/patch-rhcl-operator.sh（存在時於 Step 0.1 執行）。
#   platform-config：
#     platform-config/gateway、platform-config/uwm。
#
# 副作用：
#   會建立／更新 GatewayClass、Kuadrant、Authorino、Gateway、Route、ConfigMap 與 UWM；
#   可能重啟 RHCL operator Pod、patch Authorino Deployment。
#   使用臨時 kubeconfig 與 rendered manifest，trap cleanup 刪除。
#
# 輸出：
#   各階段 PASS / WARN / FAIL，以及 Step 8 的驗證彙總。
#
# 退出碼：
#   0 = 完成（允許 WARN）；1 = 參數錯誤、認證失敗或必要階段失敗。
#
# 相關文件：
#   scripts/README.md#install_gatewaysh
#   docs/design/script-standards.md
set -uo pipefail

PLATFORM_CONFIG=""
UPTO=8; DRY_RUN=false; SKIP_UWM=false
SERVER="${OC_SERVER:-}"; TOKEN="${OC_TOKEN:-}"; INSECURE=false
RENDERED=""; RENDERED_ROUTE=""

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
# 目的：trap EXIT 時刪除臨時 kubeconfig 與 rendered manifests。
# 依賴：$TMPKC、$RENDERED、$RENDERED_ROUTE、rm。
# 呼叫時機：trap cleanup EXIT。
TMPKC=""
cleanup() {
  [ -n "$TMPKC" ] && rm -f "$TMPKC"
  [ -n "$RENDERED" ] && rm -f "$RENDERED"
  [ -n "$RENDERED_ROUTE" ] && rm -f "$RENDERED_ROUTE"
}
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
run() {  # dry-run 時只印出命令
  if [ "$DRY_RUN" = true ]; then printf '%b  [dry-run]%b %s\n' "$C_WARN" "$C_RESET" "$*"; return 0; fi
  "$@"
}

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_PASS=$'\033[0;32m'; C_FAIL=$'\033[0;31m'; C_WARN=$'\033[0;33m'; C_INFO=$'\033[0;36m'; C_RESET=$'\033[0m'; C_HDR=$'\033[1;36m'
else
  C_PASS=''; C_FAIL=''; C_WARN=''; C_INFO=''; C_RESET=''; C_HDR=''
fi

# ==== 參數解析 ====
# 目的：解析 CLI；--server/--token 優先於環境變數。
# 依賴：die、UPTO / DRY_RUN / SKIP_UWM / SERVER / TOKEN / INSECURE。
while [ $# -gt 0 ]; do
  case "$1" in
    --upto)
      [ $# -ge 2 ] || die "--upto 需要一個階段編號（0-8）"
      UPTO="$2"; shift 2 ;;
    --skip-uwm) SKIP_UWM=true; shift ;;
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
  ''|*[!0-9]*) die "--upto 需為 0-8 的整數" ;;
esac
[ "$UPTO" -le 8 ] || die "--upto 需為 0-8 的整數（目前：$UPTO）"

PLATFORM_CONFIG="$(cd "$(dirname "${BASH_SOURCE[0]}")/../platform-config" && pwd)" \
  || die "找不到 platform-config"

# ==== 共用函式 ====
# 目的：等待、Gateway 狀態、Authorino 與 memory 驗證等 helper。
# 依賴：oc、awk、sed、tr、grep、head、cut、sort、sleep、$SECONDS。

# 等待：wait_until <描述> <逾時秒> <命令...>
#   ⚠️ 以「實際經過時間」($SECONDS) 計時，不是「迭代次數 × 5」：
#      被包住的命令本身可能耗時（如 oc wait --timeout=30s 會 block 到逾時），
#      用迭代次數計時會讓實際等待遠超 <逾時秒>（300 秒預算可變成半小時），
#      使用者只會看到長時間無輸出 → 誤以為腳本卡死無法跳出。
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

# ---- Gateway API provider（Istio / Envoy Gateway）判斷與修復 ----
#   Kuadrant operator 只在「啟動時」偵測 Gateway API provider（Istio / Envoy Gateway）。
#   若 Kuadrant CR 先於 provider 建立，status 會固定為 Ready=False / reason=MissingDependency，
#   之後 provider 就緒也不會自動恢復 → 必須重啟 rhcl-operator Pod 讓它重新偵測。
#   （本專案早期順序為 Kuadrant → GatewayClass，正好踩到這個問題；現改為 provider 先行。）
# 回傳：0 = GatewayClass openshift-default 已 Accepted；1 = 尚未就緒。
# 依賴：oc。
gateway_provider_ready() {
  oc get gatewayclass openshift-default >/dev/null 2>&1 || return 1
  [ "$(oc get gatewayclass openshift-default \
        -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}' 2>/dev/null)" = "True" ]
}

# 列出 RHCL operator 宣告的 Deployment 名稱（掃描所有符合的 CSV，去重）
#   ⚠️ 兩個陷阱：
#     1. Deployment 命名隨版本不同（rhcl-operator、kuadrant-operator-controller-manager …）
#     2. CSV 所在 namespace 未必等於 Pod 所在 namespace（殘留 CSV、權限視角都可能造成）
#   → 反查 Pod 時一律用 -A（跨 namespace），不假設 CSV/Deloyment/Pod 同一個 namespace
# 參數：無。
# 輸出：stdout 每個 Deployment 名稱一行（去重）。
# 依賴：oc、awk、sort。
rhcl_deployments() {
  local ns csv_name dep
  oc get csv -A --no-headers \
      -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name' 2>/dev/null \
    | awk '/rhcl-operator|connectivity-link/ {print $1" "$2}' \
    | while read -r ns csv_name; do
        [ -z "$csv_name" ] && continue
        for dep in $(oc get "csv/$csv_name" -n "$ns" \
                       -o jsonpath='{.spec.install.spec.deployments[*].name}' 2>/dev/null); do
          printf '%s\n' "$dep"
        done
      done | sort -u
}

# restart_rhcl_operator
# 目的：刪除 RHCL / Kuadrant operator Pod，讓 operator 重新偵測 Gateway API provider。
# 參數：無。
# 回傳：0 = 已刪除並等到新 Pod；1 = 找不到 Pod 或刪除失敗。
# 依賴：rhcl_deployments、oc、awk、cut、sed、wait_until、run。
# 副作用：dry-run 只印命令；實際執行會重啟 operator Pod。
restart_rhcl_operator() {
  local deploys pat pods ns names old
  deploys="$(rhcl_deployments | tr '\n' ' ' | sed 's/ *$//')"

  # ① 以 Deployment 反查 Pod（owner 為 <deploy>-<rs-hash>-<pod-id>），跨 namespace
  pods=""
  if [ -n "$deploys" ]; then
    pat="^($(printf '%s' "$deploys" | sed 's/ /|/g'))-"
    pods="$(oc get pods -A --no-headers 2>/dev/null \
        -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,RS:.metadata.ownerReferences[0].name' \
      | awk -v pat="$pat" '$3 ~ pat {print $1"/"$2}')"
  fi
  # ② 退路：OLM 標籤 olm.owner（=CSV 名）或極具體的 Pod 名稱（CSV 讀不到時仍可處理）
  if [ -z "${pods//[[:space:]]/}" ]; then
    pat="rhcl-operator|kuadrant-operator-controller-manager"
    pods="$(oc get pods -A --no-headers 2>/dev/null \
        -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,OWNER:.metadata.labels.olm\.owner' \
      | awk '$3 ~ /rhcl/ || $2 ~ /rhcl-operator|kuadrant-operator-controller-manager/ {print $1"/"$2}')"
  fi
  [ -z "${pods//[[:space:]]/}" ] && { warn "找不到 RHCL / kuadrant operator Pod（Deployment：${deploys:-未知}）"; return 1; }

  # ③ 依 namespace 分組刪除（Pod 與 CSV 可能不同 namespace）
  for ns in $(printf '%s\n' $pods | cut -d/ -f1 | sort -u); do
    names="$(printf '%s\n' $pods | awk -F/ -v n="$ns" '$1==n {print $2}' | tr '\n' ' ' | sed 's/ *$//')"
    [ -z "$names" ] && continue
    info "刪除 operator Pod（$ns）：$names"
    run oc delete pod -n "$ns" $names --wait=false || return 1
  done
  [ "$DRY_RUN" = true ] && return 0

  # ④ 等「舊名稱以外」的 Pod 進入 Running（rollout status 對單 Pod 刪除回報不準）
  old="$(printf '%s\n' $pods | cut -d/ -f2 | tr '\n' ' ' | sed 's/ *$//')"
  OLD_PODS="$old" wait_until "operator 新 Pod Running" 180 \
    bash -c "oc get pods -A --no-headers 2>/dev/null \
        -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,RS:.metadata.ownerReferences[0].name,PHASE:.status.phase' \
      | awk -v old=\"\$OLD_PODS\" -v pat='$pat' 'BEGIN{n=split(old,a,\" \")} {skip=0; for(i=1;i<=n;i++) if (\$2==a[i]) skip=1; if (!skip && \$3 ~ pat && \$4==\"Running\") {f=1}} END {exit !f}'"
}

# 等 Kuadrant Ready；過程中若出現 reason=MissingDependency 立即回傳 2（交由呼叫端重啟 operator），
#   避免空等滿 300 秒才處理（該狀態下 operator 不會自行恢復）
#   回傳：0=Ready、2=MissingDependency、1=逾時
# 參數：$1 = 逾時秒數。
# 依賴：oc、sleep、$SECONDS。
wait_kuadrant_ready() {
  local timeout="$1" start=$SECONDS elapsed next_report=15 reason
  if [ "$DRY_RUN" = true ]; then info "[dry-run] 略過等待：Kuadrant CR Ready"; return 0; fi
  while :; do
    reason="$(oc get kuadrant kuadrant -n kuadrant-system \
      -o jsonpath='{.status.conditions[?(@.type=="Ready")].reason}' 2>/dev/null)"
    [ "$reason" = "MissingDependency" ] && return 2
    if oc wait --for=condition=Ready kuadrant/kuadrant -n kuadrant-system --timeout=10s >/dev/null 2>&1; then
      info "Kuadrant CR Ready（等待 $((SECONDS - start)) 秒）"; return 0
    fi
    elapsed=$((SECONDS - start))
    if [ "$elapsed" -ge "$timeout" ]; then
      info "Kuadrant CR Ready：已達逾時上限 ${timeout} 秒"; return 1
    fi
    sleep 5
    elapsed=$((SECONDS - start))
    if [ "$elapsed" -ge "$next_report" ]; then
      info "等待 Kuadrant CR Ready…（已等待 ${elapsed}s／上限 ${timeout}s）"
      next_report=$((next_report + 15))
    fi
  done
}

# Route 的 Admitted 條件位於 .status.ingress[].conditions（不是頂層 .status.conditions），
# 因此 `oc wait --for=condition=Admitted route/...` 無法命中 → 自帶輪詢判定
# 回傳：0 = Route 已 Admitted；1 = 尚未。
# 依賴：oc。
route_admitted() {
  [ "$(oc get route maas-default-gateway-https -n openshift-ingress \
      -o jsonpath='{.status.ingress[0].conditions[?(@.type=="Admitted")].status}' 2>/dev/null)" = "True" ]
}

# ---- Gateway 產生的 Deployment / parametersRef 驗證 ----
# 為什麼要驗：spec.infrastructure.parametersRef（istio-proxy memory）只在 Gateway
#   建立／重新協調時套用。ConfigMap 晚於 Gateway 存在時，istio-proxy 停在預設 1Gi，
#   Kuadrant 的 wasm-shim 載不起來 → 外掛 fail closed → 每個請求 503 wasm_fail_stream。
#   實測：重建 Pod 無效（parametersRef 不會重套），必須重建 Gateway 本體。
GW_NAME="maas-default-gateway"
GW_NS="openshift-ingress"
GW_DEPLOY="${GW_NAME}-openshift-default"

# 從 ConfigMap 取出預期的 istio-proxy memory limit（例：2Gi）
# 參數：無；使用 $GW_NS。
# 輸出：stdout memory limit；讀不到則空字串。
# 依賴：oc、awk。
gw_proxy_mem_expected() {
  oc get configmap maas-gateway-options -n "$GW_NS" -o jsonpath='{.data.deployment}' 2>/dev/null \
    | awk '/^[[:space:]]*limits:/{f=1;next} f && /^[[:space:]]*memory:/{gsub(/["[:space:]]/,"",$2); print $2; exit}'
}

# 從 Gateway Deployment 取出實際的 istio-proxy memory limit
# 參數：無；使用 $GW_NS / $GW_DEPLOY。
# 輸出：stdout memory limit；讀不到則空字串。
# 依賴：oc。
gw_proxy_mem_actual() {
  oc get "deploy/$GW_DEPLOY" -n "$GW_NS" \
    -o jsonpath='{.spec.template.spec.containers[?(@.name=="istio-proxy")].resources.limits.memory}' 2>/dev/null
}

# gateway_programmed
# 目的：判斷 Gateway 是否 Programmed=True。
# 參數：無；使用 $GW_NS / $GW_NAME。
# 回傳：0 = Programmed；1 = 尚未。
# 依賴：oc。
gateway_programmed() {
  [ "$(oc get gateway "$GW_NAME" -n "$GW_NS" \
      -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null)" = "True" ]
}

# 重建 Gateway：刪除（連帶其 LoadBalancer Service）後重新套用，讓 parametersRef 重新生效
#   ⚠️ 刪除期間 https://maas.<domain> 會短暫 503（Route 指向的 Service 消失），屬預期
# 參數：$1 = 已渲染的 Gateway manifest。
# 回傳：0 = 重建並 Programmed；1 = 刪除／套用／等待失敗。
# 依賴：run、wait_until、oc。
# 副作用：會刪除並重建 Gateway 本體。
recreate_gateway() {
  local rendered="$1"
  info "重建 Gateway $GW_NAME（讓 infrastructure.parametersRef 重新套用）"
  run oc delete gateway "$GW_NAME" -n "$GW_NS" --ignore-not-found --wait=false || return 1
  wait_until "舊 Gateway 消失" 120 \
    bash -c "! oc get gateway $GW_NAME -n $GW_NS >/dev/null 2>&1" || return 1
  run oc apply -f "$rendered" || return 1
  wait_until "Gateway Programmed（重建後）" 300 \
    oc wait --for=condition=Programmed "gateway/$GW_NAME" -n "$GW_NS" --timeout=10s || return 1
  wait_until "Gateway Deployment 就緒" 120 \
    bash -c "oc get deploy/$GW_DEPLOY -n $GW_NS >/dev/null 2>&1" || return 1
  return 0
}

# 確認 istio-proxy memory 真的等於 ConfigMap 宣告的值；不符則重建 Gateway 一次
#   回傳 0=符合（或無法判定）；1=重建後仍不符
# 參數：$1 = 已渲染的 Gateway manifest。
# 依賴：gw_proxy_mem_expected / gw_proxy_mem_actual / recreate_gateway / wait_until。
ensure_gateway_proxy_memory() {
  local rendered="$1" expect actual
  expect="$(gw_proxy_mem_expected)"
  if [ -z "$expect" ]; then
    warn "無法從 ConfigMap maas-gateway-options 讀出預期 memory limit → 略過驗證"
    return 0
  fi
  wait_until "Gateway Deployment 就緒" 120 \
    bash -c "oc get deploy/$GW_DEPLOY -n $GW_NS >/dev/null 2>&1" || true
  actual="$(gw_proxy_mem_actual)"
  if [ "$actual" = "$expect" ]; then
    pass "istio-proxy memory limit = $actual（parametersRef 已生效）"
    return 0
  fi
  warn "istio-proxy memory limit = ${actual:-未設定}（期望 $expect）→ parametersRef 未生效"
  info "這是 Kuadrant wasm-shim 載入失敗（503 wasm_fail_stream）最常見的原因"
  if ! recreate_gateway "$rendered"; then
    fail "重建 Gateway 失敗 → 無法讓 parametersRef 生效"; return 1
  fi
  actual="$(gw_proxy_mem_actual)"
  if [ "$actual" = "$expect" ]; then
    pass "istio-proxy memory limit = $actual（重建 Gateway 後已生效）"
    return 0
  fi
  fail "重建後 istio-proxy memory limit 仍為 ${actual:-未設定}（期望 $expect）"
  return 1
}

# Kuadrant wasm-shim 載入失敗次數（純診斷；策略尚未建立時不會出現這條日誌）
# 參數：無；使用 $GW_NS / $GW_DEPLOY。
# 輸出：stdout 次數（整數）。
# 依賴：oc、grep。
gw_wasm_load_errors() {
  oc logs -n "$GW_NS" "deploy/$GW_DEPLOY" -c istio-proxy --tail=500 2>/dev/null \
    | grep -c 'Plugin kuadrant-wasm-shim failed to load' || true
}

# ---- Authorino CA bundle env（MaaS guide 4.2 的步驟，本專案原本缺漏）----
# 啟用 TLS listener 後，Authorino 需要信任 OpenShift service-ca 簽發的簽章者；
#   未設定時對外的 TLS 驗證（OIDC discovery / JWKS）會失敗。
#   歸屬：以 modified-by annotation 標記，cleanup 據此移除這兩個 env（只移除本專案加的）
AUTHORINO_CA_BUNDLE="/etc/ssl/certs/openshift-service-ca/service-ca-bundle.crt"
MODIFIED_BY_KEY="governance.modelops/modified-by"
MODIFIED_BY_VAL="ai-model-governance-flow"

# authorino_deploy
# 目的：找出 kuadrant-system 內第一個 Authorino Deployment 名稱。
# 參數：無。
# 輸出：stdout Deployment 名稱；找不到則空字串。
# 依賴：oc、sed、grep、head。
authorino_deploy() {
  oc get deploy -n kuadrant-system -o name 2>/dev/null | sed 's|.*/||' | grep -E '^authorino' | head -1
}

# authorino_env_value <deploy> <ENV_NAME>
# 目的：讀取 Authorino Deployment 指定 env 的值。
# 參數：$1 = Deployment 名稱；$2 = env 名稱。
# 輸出：stdout env 值；找不到則空字串。
# 依賴：oc、awk。
authorino_env_value() {
  oc get "deploy/$1" -n kuadrant-system \
    -o jsonpath='{range .spec.template.spec.containers[0].env[*]}{.name}={.value}{"\n"}{end}' 2>/dev/null \
    | awk -F= -v k="$2" '$1==k {sub(/^[^=]*=/,""); print; exit}'
}

# ensure_authorino_ca_env
# 目的：設定 Authorino 的 SSL_CERT_FILE / REQUESTS_CA_BUNDLE；既有自訂值不覆蓋。
# 參數：無。
# 回傳：0 = 已設定／已存在／略過；1 = 找不到 Deployment 或設定失敗。
# 依賴：authorino_deploy / authorino_env_value、run、oc。
# 副作用：會 patch Authorino Deployment 並加上 modified-by annotation。
ensure_authorino_ca_env() {
  local dep cur
  dep="$(authorino_deploy)"
  if [ -z "$dep" ]; then
    warn "找不到 Authorino Deployment（kuadrant-system）→ 略過 CA bundle env 設定"
    return 1
  fi
  cur="$(authorino_env_value "$dep" SSL_CERT_FILE)"
  if [ "$cur" = "$AUTHORINO_CA_BUNDLE" ]; then
    pass "Authorino CA bundle env 已設定（SSL_CERT_FILE）"
    return 0
  fi
  if [ -n "$cur" ] && [ "$cur" != "$AUTHORINO_CA_BUNDLE" ]; then
    warn "Authorino 已有自訂 SSL_CERT_FILE=$cur → 不覆蓋，略過本步驟"
    return 0
  fi
  run oc set env "deploy/$dep" -n kuadrant-system \
      SSL_CERT_FILE="$AUTHORINO_CA_BUNDLE" \
      REQUESTS_CA_BUNDLE="$AUTHORINO_CA_BUNDLE" \
    || { fail "設定 Authorino CA bundle env 失敗"; return 1; }
  run oc annotate "deploy/$dep" -n kuadrant-system \
      "${MODIFIED_BY_KEY}=${MODIFIED_BY_VAL}" --overwrite >/dev/null 2>&1 || true
  if [ "$DRY_RUN" = false ]; then
    cur="$(authorino_env_value "$dep" REQUESTS_CA_BUNDLE)"
    if [ "$cur" = "$AUTHORINO_CA_BUNDLE" ]; then
      pass "Authorino CA bundle env 已設定（SSL_CERT_FILE / REQUESTS_CA_BUNDLE）"
    else
      warn "Authorino CA bundle env 未生效（可能被 authorino-operator 覆蓋，稍後重查）"
    fi
  fi
  return 0
}

command -v oc >/dev/null 2>&1 || die "找不到 oc CLI"

# ==== 認證 ====
# 目的：載入認證與 K8s 查詢共用層，登入臨時 kubeconfig。
# 依賴：lib/auth.sh 的 oc_login_required；需要 SERVER / TOKEN / INSECURE / die。
#       lib/k8s-check.sh 提供 operator_ready / crd_exists。
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/auth.sh"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/k8s-check.sh"
oc_login_required

# ==== Step 0：前置檢查與環境變數 ====
step "Step 0：前置檢查與環境變數"

# 0.1 RHCL operator 資源（必須在建立 Kuadrant CR / Gateway 之前）
#     預設 cpu limit=200m 且 request=limit → /readyz 週期性超時 → liveness 殺容器 →
#     reconcile 跑不完 → authpolicy 的 observedGeneration 永遠落後 → 網關 WASM 用舊配置 →
#     模型路由在鑑權階段 wasm_fail_stream（對外 503）。2026-11-23 實測：拉到 1 核即恢復。
#     腳本本身冪等（已合規就直接返回，不會重啟 pod），所以每次安裝跑都安全。
PATCHER="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/patch-rhcl-operator.sh"
if [ -x "$PATCHER" ]; then
  step "Step 0.1：RHCL operator 資源（CPU 200m 會讓 wasm 鑑權配置無法 reconcile）"
  if [ "$DRY_RUN" = true ]; then
    info "[dry-run] 略過 patch-rhcl-operator.sh（避免修改叢集）"
  elif "$PATCHER" >/tmp/rhcl-patch.log 2>&1; then
    pass "operator 資源合規：$(oc get deploy -n openshift-operators kuadrant-operator-controller-manager \
      -o jsonpath='{.spec.template.spec.containers[0].resources.limits.cpu}' 2>/dev/null || echo '?') 核"
  else
    warn "調整失敗（詳見 /tmp/rhcl-patch.log）；若之後出現 503 wasm_fail_stream，先查 operator 的 CPU limit"
  fi
else
  warn "找不到 patch-rhcl-operator.sh —— 若曾出現 503 wasm_fail_stream，請手動把 operator CPU limit 調到 ≥1 核"
fi

if operator_ready rhcl-operator; then
  pass "rhcl-operator 已就緒（CSV Succeeded）"
else
  fail "rhcl-operator 未就緒（Kuadrant 依賴它）；請先安裝（診斷資訊見上方）"
fi
for c in kuadrants.kuadrant.io authorinos.operator.authorino.kuadrant.io; do
  crd_exists "$c" \
    && pass "CRD ${c} 存在" || warn "CRD ${c} 尚未註冊（rhcl-operator 未完成安裝？）"
done
# Gateway 會建立 type=LoadBalancer 的 Service，需要可用的 IP 位址池（本專案由 install_metallb.sh 提供）
#   缺少時 Gateway 永遠不會 Programmed（condition=AddressNotAssigned），提前提示可省下大量無效等待
if oc get ipaddresspool -n metallb-system --no-headers 2>/dev/null | grep -q .; then
  pass "MetalLB IPAddressPool 已存在（Gateway 可取得 LoadBalancer IP）"
else
  warn "找不到 MetalLB IPAddressPool → Gateway 無法取得 LoadBalancer IP；請先執行 scripts/install_metallb.sh"
fi

CLUSTER_DOMAIN="${CLUSTER_DOMAIN:-$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2>/dev/null)}"
[ -z "$CLUSTER_DOMAIN" ] && die "無法取得 CLUSTER_DOMAIN"
MAAS_HOSTNAME="${MAAS_HOSTNAME:-maas.${CLUSTER_DOMAIN}}"
CERT_NAME="$(oc get ingresscontroller default -n openshift-ingress-operator -o jsonpath='{.spec.defaultCertificate.name}' 2>/dev/null)"
CERT_NAME="${CERT_NAME:-router-certs-default}"

info "CLUSTER_DOMAIN = $CLUSTER_DOMAIN"
info "MAAS_HOSTNAME  = $MAAS_HOSTNAME"
info "CERT_NAME      = $CERT_NAME"

# ============ Step 1：Gateway API provider + Kuadrant ============
if skip_stage 1; then info "略過 Step 1（--upto $UPTO）"; else
step "Step 1：Gateway API provider → Kuadrant（namespace + CR）"
# 1a：GatewayClass 必須先於 Kuadrant CR 存在，否則 operator 啟動時偵測不到 provider
if gateway_provider_ready; then
  pass "Gateway API provider 已就緒（GatewayClass openshift-default Accepted）"
else
  if oc get gatewayclass openshift-default >/dev/null 2>&1; then
    info "GatewayClass openshift-default 已存在但尚未 Accepted → 等待 provider 就緒"
  else
    info "GatewayClass openshift-default 不存在 → 先建立（OCP 內建 Gateway API provider）"
    run oc apply -f "$PLATFORM_CONFIG/gateway/03-gateway/gatewayclass.yaml" || die "套用 GatewayClass 失敗"
  fi
  if wait_until "GatewayClass Accepted（provider 就緒）" 180 \
       oc wait --for=condition=Accepted gatewayclass/openshift-default --timeout=10s; then
    pass "Gateway API provider 已就緒"
  else
    warn "GatewayClass 未 Accepted → Kuadrant 可能維持 MissingDependency（確認 OCP 版本支援內建 Gateway API）"
  fi
fi

# 1b：Kuadrant（過程若發現 MissingDependency → 立刻重啟 operator，不空等滿 300 秒）
run oc apply -k "$PLATFORM_CONFIG/gateway/01-kuadrant" || die "套用 01-kuadrant 失敗"
kq_rc=0; wait_kuadrant_ready 300 || kq_rc=$?
case "$kq_rc" in
  0) pass "Kuadrant Ready" ;;
  2)
    # provider 已就緒但 operator 仍快取「未安裝」→ 重啟 operator Pod 觸發重新偵測（已知問題的解法）
    warn "Kuadrant Ready=False（reason=MissingDependency）：operator 啟動時沒偵測到 Gateway API provider"
    info "處理方式：重啟 operator Pod，讓它重新偵測 provider"
    if restart_rhcl_operator; then
      wait_until "Kuadrant CR Ready（重啟 operator 後）" 300 \
        oc wait --for=condition=Ready kuadrant/kuadrant -n kuadrant-system --timeout=10s \
        && pass "Kuadrant Ready（已透過重啟 operator 恢復）" \
        || { warn "重啟後仍未 Ready；請確認 provider：oc get gatewayclass openshift-default -o yaml；oc get pods -n openshift-ingress | grep -i istiod"; FAILED=$((FAILED+1)); }
    else
      warn "無法自動重啟，請手動執行：oc delete pod -n openshift-operators \$(oc get pods -n openshift-operators -o name | grep -iE 'rhcl|kuadrant-operator' | cut -d/ -f2)"
      FAILED=$((FAILED+1))
    fi ;;
  *)
    warn "Kuadrant 未在時限內 Ready（檢查 oc get kuadrant -n kuadrant-system -o yaml）"
    FAILED=$((FAILED+1)) ;;
esac
fi

# ============ Step 2：Authorino Service 註解（觸發憑證） ============
if skip_stage 2; then info "略過 Step 2（--upto $UPTO）"; else
step "Step 2：Authorino Service 註解 → 觸發憑證簽發"
# 僅以 patch 加註解，不套用完整 Service 定義（Service 是 operator 建立的既有資源，
# apply 完整定義會覆蓋 operator 管理的 spec.ports / spec.selector）
if ! oc get svc authorino-authorino-authorization -n kuadrant-system >/dev/null 2>&1; then
  die "找不到 Service authorino-authorino-authorization（Kuadrant 未就緒？）"
fi
run oc patch svc authorino-authorino-authorization -n kuadrant-system --type=merge \
    --patch-file "$PLATFORM_CONFIG/gateway/02-authorino-tls/service-annotation.yaml" \
  || die "patch Service 註解失敗"
if wait_until "Secret authorino-server-cert 生成" 180 oc get secret authorino-server-cert -n kuadrant-system; then
  pass "Secret authorino-server-cert 已存在"
else
  fail "Secret authorino-server-cert 未生成（檢查 Service 註解是否生效）"; FAILED=$((FAILED+1))
fi
fi

# ============ Step 3：patch Authorino CR ============
if skip_stage 3; then info "略過 Step 3（--upto $UPTO）"; else
step "Step 3：patch Authorino CR（開啟 TLS listener）"
AUTH_NAME="$(oc get authorino -n kuadrant-system -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)"
if [ -z "$AUTH_NAME" ]; then
  fail "找不到 Authorino CR（kuadrant-system）"; FAILED=$((FAILED+1))
else
  info "Authorino CR 名稱：$AUTH_NAME"
  # 防呆：不覆蓋「別人的」TLS 設定
  #   背景：Authorino CR 由 Kuadrant operator 管理，預設為 spec.listener.tls={enabled:false}；
  #   本步驟改成 enabled=true + certSecretRef=authorino-server-cert，cleanup 再把 tls 還原成
  #   預設值 {enabled: false}（見 cleanup.sh restore_authorino_tls 的說明）。
  #   若既有 certSecretRef 指向其他憑證，代表使用者自帶 TLS：覆蓋會讓對方在 cleanup 時被
  #   還原成 enabled=false → 故不覆蓋，改為提示後跳過。
  prev_ref="$(oc get "authorino/$AUTH_NAME" -n kuadrant-system \
      -o jsonpath='{.spec.listener.tls.certSecretRef.name}' 2>/dev/null || true)"
  if [ -n "$prev_ref" ] && [ "$prev_ref" != "authorino-server-cert" ]; then
    warn "Authorino TLS 已由其他憑證設定（certSecretRef=$prev_ref）→ 不覆蓋，略過本步驟 patch"
    info "若仍要改用本專案憑證，請先移除該 certSecretRef 後重跑，例如："
    info "  oc patch authorino/$AUTH_NAME -n kuadrant-system --type=merge -p '{\"spec\":{\"listener\":{\"tls\":{\"enabled\":false,\"certSecretRef\":null}}}}'"
  else
    run oc patch "authorino/$AUTH_NAME" -n kuadrant-system --type=merge \
        --patch-file "$PLATFORM_CONFIG/gateway/02-authorino-tls/authorino-patch.yaml" \
      || die "patch Authorino 失敗"
    if [ "$DRY_RUN" = false ]; then
      en=$(oc get "authorino/$AUTH_NAME" -n kuadrant-system -o jsonpath='{.spec.listener.tls.enabled}' 2>/dev/null)
      [ "$en" = "true" ] && pass "Authorino TLS listener 已啟用（certSecretRef=authorino-server-cert）" \
                         || { fail "Authorino spec.listener.tls.enabled 未生效"; FAILED=$((FAILED+1)); }
    fi
  fi
fi
# 3b：CA bundle env —— TLS listener 啟用後，Authorino 需信任 OpenShift service-ca 簽章者
if wait_until "Authorino Deployment 就緒" 120 \
     bash -c 'oc get deploy -n kuadrant-system >/dev/null 2>&1 && oc get deploy -n kuadrant-system -o name | grep -q "^deployment.apps/authorino"'; then
  ensure_authorino_ca_env || FAILED=$((FAILED+1))
else
  warn "Authorino Deployment 尚未就緒 → 略過 CA bundle env（可稍後重跑本腳本補上）"
fi
fi

# ============ Step 4：GatewayClass ============
if skip_stage 4; then info "略過 Step 4（--upto $UPTO）"; else
step "Step 4：GatewayClass openshift-default"
# 若已存在（可能是 OCP 平台自帶，或 Step 1a 已建立）→ 沿用不重複套用；
# 避免 apply 把管理 label merge 到平台既有資源（cleanup 會依 label 誤刪）
if oc get gatewayclass openshift-default >/dev/null 2>&1; then
  pass "GatewayClass 已存在（平台或先前建立）→ 沿用"
else
  run oc apply -f "$PLATFORM_CONFIG/gateway/03-gateway/gatewayclass.yaml" || die "套用 GatewayClass 失敗"
fi
if wait_until "GatewayClass Accepted" 180 oc wait --for=condition=Accepted gatewayclass/openshift-default --timeout=10s; then
  pass "gatewayclass.gateway.networking.k8s.io/openshift-default condition met"
else
  fail "GatewayClass 未 Accepted（確認 Gateway Controller 是否就緒）"; FAILED=$((FAILED+1))
fi
fi

# ============ Step 5：Gateway 資源 ConfigMap ============
if skip_stage 5; then info "略過 Step 5（--upto $UPTO）"; else
step "Step 5：Gateway 資源（istio-proxy memory 配置）"
# ⚠️ 必須先於 Step 6：Gateway 的 parametersRef 只在建立時套用；
#    ConfigMap 晚到 → istio-proxy 停在預設 1Gi → Kuadrant wasm 載入失敗 → 503 wasm_fail_stream
run oc apply -f "$PLATFORM_CONFIG/gateway/03-gateway-resources/gateway-resources.yaml" \
  || die "套用 gateway-resources 失敗"
if oc get configmap maas-gateway-options -n openshift-ingress >/dev/null 2>&1; then
  CM_MEM="$(gw_proxy_mem_expected)"
  if [ -n "$CM_MEM" ]; then
    pass "ConfigMap maas-gateway-options 存在（istio-proxy memory limit=$CM_MEM）"
  else
    warn "ConfigMap 存在但解析不到 istio-proxy memory limit（檢查 data.deployment 內容）"
  fi
else
  warn "ConfigMap 尚未就緒"
fi
fi

# ============ Step 6：Gateway（渲染後套用） ============
if skip_stage 6; then info "略過 Step 6（--upto $UPTO）"; else
step "Step 6：Gateway maas-default-gateway → Route（maas.<domain> 入口）"
RENDERED="${TMPDIR:-/tmp}/maas-gateway.rendered.yaml"
sed -e "s|\${MAAS_HOSTNAME}|${MAAS_HOSTNAME}|g" -e "s|\${CERT_NAME}|${CERT_NAME}|g" \
    "$PLATFORM_CONFIG/gateway/03-gateway/gateway.yaml.tmpl" > "$RENDERED"
info "已渲染：$RENDERED（hostname=$MAAS_HOSTNAME, cert=$CERT_NAME）"
# 前置守門：parametersRef 指向的 ConfigMap 必須「已存在」——晚到會讓 istio-proxy 用預設資源
if [ "$DRY_RUN" = false ] && ! oc get configmap maas-gateway-options -n "$GW_NS" >/dev/null 2>&1; then
  die "ConfigMap maas-gateway-options 不存在 → Gateway 的 infrastructure.parametersRef 會落空（istio-proxy 停在預設 1Gi，Kuadrant wasm 無法載入 → 503 wasm_fail_stream）。請先執行 Step 5"
fi
run oc apply -f "$RENDERED" || die "套用 Gateway 失敗"
GW_PROGRAMMED=false
if wait_until "Gateway Programmed" 300 oc wait --for=condition=Programmed gateway/maas-default-gateway -n openshift-ingress --timeout=10s; then
  pass "Gateway 已 Programmed"; GW_PROGRAMMED=true
else
  # 直接印出判因資訊，避免使用者只看到「未 Programmed」卻無從下手
  warn "Gateway 未在時限內 Programmed —— 診斷如下（常見原因：LoadBalancer 沒有可用 IP／CERT_NAME Secret 不存在）"
  oc get gateway maas-default-gateway -n openshift-ingress \
    -o jsonpath='{range .status.conditions[*]}  → {.type}={.status} reason={.reason}｜{.message}{"\n"}{end}' 2>/dev/null
  oc get svc maas-default-gateway-openshift-default -n openshift-ingress \
    -o jsonpath='  → Service EXTERNAL-IP：{.status.loadBalancer.ingress[*].ip}{"\n"}' 2>/dev/null
  oc get events -n openshift-ingress --sort-by=.lastTimestamp 2>/dev/null \
    | grep -iE "maas-default-gateway|AllocationFailed|no available IP" | tail -3 | sed 's/^/  → /'
  FAILED=$((FAILED+1))
fi

# ---- parametersRef 生效驗證 ----
#   Gateway 已存在時再 apply，parametersRef 不一定會重新套用（ConfigMap 的 patch 是「建立時」行為）。
#   實測症狀：Gateway/Route/HTTPRoute 全綠，但每個請求 503 wasm_fail_stream。
if [ "$DRY_RUN" = false ] && [ "$GW_PROGRAMMED" = true ]; then
  ensure_gateway_proxy_memory "$RENDERED" || FAILED=$((FAILED+1))
  # wasm 載入診斷（僅提示，不計 FAIL：策略尚未建立時本來就不會載入外掛）
  WASM_ERR="$(gw_wasm_load_errors)"
  case "${WASM_ERR:-0}" in
    0) info "未偵測到 Kuadrant wasm 載入失敗" ;;
    *) warn "偵測到 ${WASM_ERR} 次「Plugin kuadrant-wasm-shim failed to load」→ 政策層 fail closed（503 wasm_fail_stream）"
       info "排查：① istio-proxy memory 是否 2Gi（上一行已驗證）"
       info "      ② wasm 遠端拉取是否成功：oc logs -n $GW_NS deploy/$GW_DEPLOY -c istio-proxy | grep -iE 'remote data source|kuadrant-operator-wasm'" ;;
  esac
fi

# ---- Route：讓 maas.<CLUSTER_DOMAIN>（*.apps 泛域名 → OpenShift Router）轉到 Gateway ----
#   缺這條 Route 時，curl https://maas.<domain>/... 會拿到 Router 預設 503 頁
#   「Application is not available」——不是 MaaS 故障，是入口少一段。
if [ "$GW_PROGRAMMED" = true ]; then
  RENDERED_ROUTE="${TMPDIR:-/tmp}/maas-gateway-route.rendered.yaml"
  sed -e "s|\${MAAS_HOSTNAME}|${MAAS_HOSTNAME}|g" \
      "$PLATFORM_CONFIG/gateway/03-gateway/route.yaml.tmpl" > "$RENDERED_ROUTE"
  info "已渲染：$RENDERED_ROUTE（host=$MAAS_HOSTNAME → svc/maas-default-gateway-openshift-default:https）"
  if run oc apply -f "$RENDERED_ROUTE"; then
    pass "Route maas-default-gateway-https 已套用"
  else
    fail "套用 Route 失敗"; FAILED=$((FAILED+1))
  fi
  if wait_until "Route Admitted" 120 route_admitted; then
    pass "Route 已 Admitted（https://$MAAS_HOSTNAME/ → Gateway）"
  else
    warn "Route 未在時限內 Admitted（檢查後端 Service 與 router 日誌）"
    oc get route maas-default-gateway-https -n openshift-ingress 2>/dev/null
    FAILED=$((FAILED+1))
  fi
else
  info "Gateway 未 Programmed → 略過 Route（避免留下指向不存在 Service 的孤兒 Route）"
fi
fi

# ============ Step 7：UWM ============
if [ "$SKIP_UWM" = true ]; then info "略過 Step 7（--skip-uwm）"
elif skip_stage 7; then info "略過 Step 7（--upto $UPTO）"
else
step "Step 7：User Workload Monitoring"
# cluster-monitoring-config 是「叢集級」設定；若叢集已配置其他監控欄位，
# 直接 apply 會整份覆蓋。故先檢查存在性：已存在就跳過（冪等）。
UWM_CM_NS="openshift-monitoring"
uwm_exists=false; uwm_enabled=false
if oc get configmap cluster-monitoring-config -n "$UWM_CM_NS" >/dev/null 2>&1; then
  uwm_exists=true
  cfg="$(oc get configmap cluster-monitoring-config -n "$UWM_CM_NS" \
          -o jsonpath='{.data.config\.yaml}' 2>/dev/null || true)"
  printf '%s' "$cfg" | grep -qE '^[[:space:]]*enableUserWorkload:[[:space:]]*true' && uwm_enabled=true
fi

if [ "$uwm_enabled" = true ]; then
  pass "UWM 已啟用（cluster-monitoring-config 已存在且 enableUserWorkload: true）→ 跳過"
elif [ "$uwm_exists" = true ]; then
  warn "cluster-monitoring-config 已存在但未啟用 UWM → 跳過（避免覆蓋既有監控設定）"
  info "請手動加入 enableUserWorkload: true，例如："
  info "  oc patch configmap cluster-monitoring-config -n $UWM_CM_NS --type=merge -p '{\"data\":{\"config.yaml\":\"enableUserWorkload: true\\n\"}}'"
else
  run oc apply -k "$PLATFORM_CONFIG/uwm" || die "套用 uwm 失敗"
  if [ "$DRY_RUN" = false ]; then
    oc get configmap cluster-monitoring-config -n "$UWM_CM_NS" >/dev/null 2>&1 \
      && pass "cluster-monitoring-config 已建立（enableUserWorkload: true）" \
      || { warn "ConfigMap 尚未就緒"; FAILED=$((FAILED+1)); }
  fi
fi
fi

# ============ Step 8：驗證彙總 ============
step "Step 8：驗證彙總"
if [ "$DRY_RUN" = false ]; then
  printf '%-34s %s\n' "Kuadrant CR" "$(oc get kuadrant kuadrant -n kuadrant-system -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo '-')"
  printf '%-34s %s\n' "Secret authorino-server-cert" "$(oc get secret authorino-server-cert -n kuadrant-system -o name 2>/dev/null >/dev/null && echo Exists || echo Missing)"
  printf '%-34s %s\n' "Authorino TLS enabled" "$(oc get authorino -n kuadrant-system -o jsonpath='{.items[0].spec.listener.tls.enabled}' 2>/dev/null || echo '-')"
  printf '%-34s %s\n' "Authorino CA bundle env" "$(authorino_env_value "$(authorino_deploy)" REQUESTS_CA_BUNDLE 2>/dev/null | grep . || echo '-')"
  printf '%-34s %s\n' "istio-proxy memory limit" "$(gw_proxy_mem_actual 2>/dev/null | grep . || echo '-')"
  printf '%-34s %s\n' "GatewayClass openshift-default" "$(oc get gatewayclass openshift-default -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}' 2>/dev/null || echo '-')"
  printf '%-34s %s\n' "Gateway maas-default-gateway" "$(oc get gateway maas-default-gateway -n openshift-ingress -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null || echo '-')"
  printf '%-34s %s\n' "Route maas-default-gateway-https" "$(oc get route maas-default-gateway-https -n openshift-ingress -o jsonpath='{.status.ingress[0].conditions[?(@.type=="Admitted")].status}' 2>/dev/null || echo '-')"
  printf '%-34s %s\n' "入口 https://$MAAS_HOSTNAME" "$(oc get route maas-default-gateway-https -n openshift-ingress -o jsonpath='{.spec.host}' 2>/dev/null || echo '-')"
  printf '%-34s %s\n' "UWM Pods" "$(oc get pods -n openshift-user-workload-monitoring --no-headers 2>/dev/null | wc -l)"
fi

# ==== 結論 ====
echo ""
if [ "$FAILED" -gt 0 ]; then
  fail "有 $FAILED 項未通過，請依上方訊息排查後重跑（腳本可重複執行）"
  exit 1
fi
pass "全部階段完成"
