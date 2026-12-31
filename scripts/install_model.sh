#!/usr/bin/env bash
# install_model.sh — 依 models/<mode>/<name>.yaml 安裝一個 MaaS 模型
#
# 目的：
#   驗證 models/ 設定檔、渲染清單、套用模型與治理資源、等待就緒，最後輸出用法。
#   治理來自 models/policies/<name>.yaml；未提供時套用內建 free 預設。
#
# 使用方式：
#   bash scripts/install_model.sh --file models/simulated/opt-125m.yaml --dry-run
#   bash scripts/install_model.sh --file models/simulated/opt-125m.yaml \
#        --policy models/policies/opt-125m-sim.yaml \
#        --server https://api.x:6443 --token <tkn>
#   bash scripts/install_model.sh --file ... --tier premium
#   bash scripts/install_model.sh --help
#
# 參數：
#   --file <path>        模型設定檔；必填。
#   --policy <path>      治理設定檔；未給時用內建 free 預設。
#   --tier <tier>        free / premium / custom；覆寫 policy 的 tier。
#   --namespace <ns>     覆寫模型 namespace。
#   --upto <0-7>         只執行到指定階段；預設 7。
#   --dry-run            只驗證與渲染；有認證時另做 server-side dry-run。
#   --no-wait            不等待模型／ModelRef 就緒。
#   --server <url>       Kubernetes API server；優先於 OC_SERVER。
#   --token <token>      API token；優先於 OC_TOKEN。
#   --insecure           跳過 TLS 憑證驗證；僅適用測試／示範叢集。
#   -h, --help           顯示本 header；不做認證。
#   未知參數或缺值會 FAIL 並以退出碼 1 結束。
#
# 環境變數：
#   OC_SERVER / OC_TOKEN 未給 CLI 參數時的認證來源。
#   NO_COLOR             設為非空值時停用 ANSI 顏色。
#   TMPDIR               rendered manifest 的暫存目錄；預設 /tmp。
#
# 階段：
#   0 前置檢查（設定檔 / 名稱 / CRD / Gateway / GPU / Secret）
#   1 產生清單（--dry-run 印出；有認證時做 server-side 驗證）
#   2 Namespace
#   3 模型本體
#   4 MaaSModelRef
#   5 治理（MaaSAuthPolicy + MaaSSubscription）
#   6 等待與驗證
#   7 使用資訊
#
# 依賴：
#   source-time：
#     lib/k8s-check.sh      crd_exists。
#     lib/model-render.sh   mr_validate_model / mr_validate_policy / mr_render_* /
#                           mr_get / mr_name_audit。
#     lib/auth.sh           oc_login_required（非離線模式）。
#   執行期命令：
#     oc、awk、sed、grep、mktemp、mkdir、rm、sleep。
#   platform-config：
#     models/、models/policies/。
#
# 副作用：
#   建立／更新 Namespace、模型 CR、MaaSModelRef、AuthPolicy、Subscription；
#   可能補上 Secret label。使用臨時 kubeconfig 與暫存目錄，trap 清除。
#   --dry-run 不變更叢集；無認證時走離線模式。
#
# 退出碼：
#   0 = 完成（允許 WARN）；1 = 參數錯誤、驗證失敗或必要步驟失敗。
#
# 相關文件：
#   scripts/README.md 的腳本清單
#   docs/design/script-standards.md
set -uo pipefail

# ==== 設定 ====
MODEL_FILE=""
POLICY_FILE=""
TIER_OVERRIDE=""
NS_OVERRIDE=""
UPTO=7; DRY_RUN=false; NO_WAIT=false
SERVER="${OC_SERVER:-}"; TOKEN="${OC_TOKEN:-}"; INSECURE=false

# ==== 共用輸出與狀態 ====
# pass/fail/warn/info <message>
# 目的：統一的 PASS / FAIL / WARN / INFO 輸出格式。
# 依賴：C_* 顏色變數。
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_PASS=$'\033[0;32m'; C_FAIL=$'\033[0;31m'; C_WARN=$'\033[0;33m'; C_INFO=$'\033[0;36m'
  C_HDR=$'\033[1;36m';  C_RESET=$'\033[0m'
else
  C_PASS=''; C_FAIL=''; C_WARN=''; C_INFO=''; C_HDR=''; C_RESET=''
fi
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

FAILED=0

# skip_stage <stage>
# 目的：判斷 --upto 是否跳過該階段。
# 回傳：0 = 跳過；1 = 執行。
skip_stage() { [ "$1" -gt "$UPTO" ]; }

# run <command...>
# 目的：dry-run 時只印命令；否則執行。
run() { if [ "$DRY_RUN" = true ]; then printf '%b  [dry-run]%b %s\n' "$C_WARN" "$C_RESET" "$*"; return 0; fi; "$@"; }

# ==== 參數解析 ====
# 目的：解析 CLI；缺值、未知參數與 --upto 範圍直接 FAIL。
while [ $# -gt 0 ]; do
  case "$1" in
    --file)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--file 需要一個模型設定檔路徑"
      MODEL_FILE="$2"; shift 2 ;;
    --policy)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--policy 需要一個治理設定檔路徑"
      POLICY_FILE="$2"; shift 2 ;;
    --tier)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--tier 需要 free / premium / custom"
      TIER_OVERRIDE="$2"; shift 2 ;;
    --namespace)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--namespace 需要一個 namespace"
      NS_OVERRIDE="$2"; shift 2 ;;
    --upto)
      [ $# -ge 2 ] || die "--upto 需要 0-7 的階段編號"
      UPTO="$2"; shift 2 ;;
    --dry-run)     DRY_RUN=true; shift ;;
    --no-wait)     NO_WAIT=true; shift ;;
    --server)
      [ $# -ge 2 ] || die "--server 需要一個 URL"
      SERVER="$2"; shift 2 ;;
    --token)
      [ $# -ge 2 ] || die "--token 需要一個 token"
      TOKEN="$2"; shift 2 ;;
    --insecure)    INSECURE=true; shift ;;
    -h|--help)     awk 'NR>1 { if ($0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
    *)             die "未知參數：$1（用 --help 看用法）" ;;
  esac
done

[ -n "$MODEL_FILE" ] || die "缺少 --file <models/...yaml>（用 --help 看用法）"
case "$UPTO" in
  ''|*[!0-9]*) die "--upto 需為 0-7 的整數" ;;
esac
[ "$UPTO" -le 7 ] || die "--upto 需為 0-7 的整數（目前：$UPTO）"

# ==== 共用暫存 ====
# 目的：建立 rendered manifest 暫存目錄，離開時清除。
MR_TMP="$(mktemp -d 2>/dev/null || echo "/tmp/model.$$")"
RENDER_DIR="$MR_TMP/rendered"
mkdir -p "$RENDER_DIR" || die "無法建立暫存目錄 $RENDER_DIR"

# cleanup
# 目的：trap EXIT 時刪除臨時 kubeconfig 與 rendered 暫存目錄。
cleanup() {
  [ -n "${TMPKC:-}" ] && rm -f "$TMPKC"
  [ -n "$MR_TMP" ] && rm -rf "$MR_TMP"
}
trap cleanup EXIT

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$SCRIPTS_DIR/lib/k8s-check.sh"
# shellcheck source=/dev/null
source "$SCRIPTS_DIR/lib/model-render.sh"

# 必須在 source 之後設定：lib 會初始化 MR_FLAT=""
MR_FLAT="$MR_TMP/model.flat"

# wait_until <desc> <timeout> <command...>
# 目的：輪詢命令直到成功或逾時。
# 參數：$1 = 描述；$2 = 逾時秒數；其餘 = 命令。
# 回傳：0 = 成功；1 = 逾時。
# 依賴：$SECONDS、sleep、info。
wait_until() {
  local desc="$1" timeout="$2"; shift 2
  local start=$SECONDS elapsed next_report=15
  while :; do
    "$@" >/dev/null 2>&1 && { info "$desc（等待 $((SECONDS - start)) 秒）"; return 0; }
    elapsed=$((SECONDS - start))
    [ "$elapsed" -ge "$timeout" ] && { info "$desc：已達逾時上限 ${timeout} 秒"; return 1; }
    if [ "$elapsed" -ge "$next_report" ]; then
      info "等待 $desc…（已等待 ${elapsed}s／上限 ${timeout}s）"
      next_report=$((next_report + 15))
    fi
    sleep 2
  done
}

# guard_managed <kind> <name> <ns>
# 目的：同名資源若由其他流程管理，拒絕覆蓋並中止。
# 參數：$1 = kind；$2 = name；$3 = namespace。
# 回傳：0 = 可套用；1 = 由其他流程管理（die）。
# 依賴：oc、MANAGED_VAL。
MANAGED_VAL="ai-model-governance-flow"
guard_managed() {
  local kind="$1" name="$2" ns="$3" label
  oc get "$kind" "$name" -n "$ns" >/dev/null 2>&1 || return 0
  label="$(oc get "$kind" "$name" -n "$ns" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}' 2>/dev/null || true)"
  if [ -n "$label" ] && [ "$label" != "$MANAGED_VAL" ]; then
    die "$kind/$name（ns=$ns）已存在且由其他流程管理（managed-by=$label）→ 不覆蓋；請確認後再處理"
  fi
  [ "$label" != "$MANAGED_VAL" ] && info "$kind/$name 已存在但無管理標籤 → 本次套用會補上 managed-by=$MANAGED_VAL"
  return 0
}

# ==== 認證 ====
# 目的：非離線模式登入臨時 kubeconfig；dry-run 且無認證時走離線模式。
OFFLINE=false
if [ "$DRY_RUN" = true ] && [ -z "$SERVER" ] && [ -z "$TOKEN" ] && [ ! -t 0 ]; then
  OFFLINE=true
fi
if [ "$OFFLINE" = false ]; then
  # shellcheck source=/dev/null
  source "$SCRIPTS_DIR/lib/auth.sh"
  oc_login_required
fi

# ══════════════════════════════════════════════════════════════════════
# Step 0：前置檢查
# ══════════════════════════════════════════════════════════════════════
step "Step 0：設定檔驗證與前置檢查"

if [ "$OFFLINE" = true ]; then
  info "離線模式（--dry-run 且未提供認證）：跳過所有叢集查詢"
fi

# 0-1 設定檔
if mr_validate_model "$MODEL_FILE"; then
  pass "設定檔語法與欄位驗證通過（name=$M_NAME mode=$M_MODE）"
else
  die "設定檔驗證失敗（$MODEL_FILE）—— 修正後重跑"
fi
info "namespace=$M_NS  gateway=$M_GW（ns=$M_GWNS）"

# 0-2 namespace 覆寫
if [ -n "$NS_OVERRIDE" ]; then
  M_NS="$NS_OVERRIDE"
  info "namespace 由 --namespace 覆寫為 $M_NS"
fi

# 0-3 衍生名稱稽核
info "衍生名稱長度稽核："
if mr_name_audit "$M_NAME"; then
  pass "所有衍生名稱 ≤ 63 字元"
else
  die "有衍生名稱超過 63 字元 —— 縮短 model.name 後重跑"
fi

# 0-4 治理設定檔
P_NS="$M_NS"          # policy 渲染時需要模型所在 namespace
if [ -n "$POLICY_FILE" ]; then
  [ -f "$POLICY_FILE" ] || die "policy 檔不存在：$POLICY_FILE"
  mr_validate_policy "$POLICY_FILE" "$M_NAME" || die "policy 驗證失敗（$POLICY_FILE）"
  pass "治理設定檔通過（tier=$P_TIER limit=$P_LIMIT/$P_WINDOW，groups=${#P_GROUPS[@]} users=${#P_USERS[@]}）"
else
  P_MODEL="$M_NAME"; P_TIER="${TIER_OVERRIDE:-free}"
  case "$P_TIER" in
    free)    P_LIMIT=100;  P_WINDOW=1m ;;
    premium) P_LIMIT=1000; P_WINDOW=1m ;;
    custom)  die "未提供 --policy 時不可用 --tier custom（需要 tokenRateLimit）" ;;
    *)       die "無效的 --tier：$P_TIER（free | premium | custom）" ;;
  esac
  P_GROUPS=("system:authenticated"); P_USERS=()
  warn "未提供 --policy：套用內建預設（tier=$P_TIER，groups=system:authenticated）"
  info "建議由平台補上 models/policies/$M_NAME.yaml 再重跑（治理設定可獨立更新）"
fi
if [ -n "$TIER_OVERRIDE" ] && [ -n "$POLICY_FILE" ]; then
  case "$TIER_OVERRIDE" in
    free)    P_LIMIT=100;  P_WINDOW=1m ;;
    premium) P_LIMIT=1000; P_WINDOW=1m ;;
    custom)  info "--tier custom：保留 policy 檔的 tokenRateLimit（$P_LIMIT/$P_WINDOW）" ;;
    *)       die "無效的 --tier：$TIER_OVERRIDE" ;;
  esac
  P_TIER="$TIER_OVERRIDE"
  warn "--tier 覆寫 policy 的 tier → $P_TIER（$P_LIMIT/$P_WINDOW）"
fi

# 驗證 policy 時 MR_FLAT 已切到 policy 的扁平檔 → 切回模型設定檔，後續查詢才正確
MR_FLAT="$MR_FLAT_MODEL"

# 0-5 叢集前提（離線模式跳過）
if [ "$OFFLINE" = false ]; then
  case "$M_MODE" in
    simulated|internal)
      crd_exists llminferenceservices.serving.kserve.io \
        && pass "CRD llminferenceservices.serving.kserve.io 存在" \
        || die "缺少 LLMInferenceService CRD —— 請先完成 install_maas.sh（RHOAI 3.5／3.6 的 aigateway 模組）" ;;
    external)
      crd_exists externalproviders.inference.opendatahub.io \
        && pass "CRD externalproviders.inference.opendatahub.io 存在" \
        || die "缺少 ExternalProvider CRD —— 需 RHOAI 3.5／3.6 且 aigateway/modelsAsAService 已 Managed"
      crd_exists externalmodels.inference.opendatahub.io \
        && pass "CRD externalmodels.inference.opendatahub.io 存在" \
        || die "缺少 ExternalModel CRD" ;;
  esac

  crd_exists maasmodelrefs.maas.opendatahub.io \
    && pass "CRD maasmodelrefs.maas.opendatahub.io 存在" \
    || die "缺少 MaaSModelRef CRD —— 請先完成 install_maas.sh（MaaS API 就緒）"
  crd_exists maassubscriptions.maas.opendatahub.io && crd_exists maasauthpolicies.maas.opendatahub.io \
    && pass "CRD maassubscriptions / maasauthpolicies 存在" \
    || die "缺少治理 CRD（Subscription / AuthPolicy）—— MaaS 平台前置未完成"

  oc get gateway "$M_GW" -n "$M_GWNS" >/dev/null 2>&1 \
    && pass "Gateway $M_GW（ns=$M_GWNS）存在" \
    || die "Gateway $M_GW 不存在 —— 請先執行 install_gateway.sh"

  if [ "$M_MODE" = internal ]; then
    local_gpu="$(oc get nodes -o jsonpath='{range .items[*]}{.status.allocatable.nvidia\.com/gpu}{"\n"}{end}' 2>/dev/null \
                 | awk '{s+=$1} END{print s+0}')"
    if [ "${local_gpu:-0}" -gt 0 ]; then
      pass "叢集可配置 GPU 數量：$local_gpu"
    else
      fail "叢集沒有可配置的 GPU（allocatable nvidia.com/gpu 合計 0）→ mode=internal 無法排程"
      info "本叢集請改用 mode=simulated；有 GPU 的環境再回來驗證 internal"
      exit 1
    fi
  fi

  if [ "$M_MODE" = external ]; then
    sn="$(mr_get model.external.auth.secretName)"
    if [ "$(mr_get model.external.auth.type)" = apikey ]; then
      if oc get secret "$sn" -n "$M_NS" >/dev/null 2>&1; then
        pass "上游憑證 Secret 存在：$M_NS/$sn"
        # 實測（2026-10-28）：少了這個 label，MaaS 推論代理會說
        #   "inference error: Internal - authType 'apikey' credentials not found"
        # Secret 明明存在卻「找不到憑證」，極難從錯誤訊息看出原因。
        if [ "$(oc get secret "$sn" -n "$M_NS" \
              -o jsonpath='{.metadata.labels.inference\.llm-d\.ai/ipp-managed}' 2>/dev/null)" != "true" ]; then
          run oc label secret "$sn" -n "$M_NS" inference.llm-d.ai/ipp-managed=true --overwrite >/dev/null
          pass "已補上 Secret 標籤 inference.llm-d.ai/ipp-managed=true（缺它會導致 credentials not found）"
        fi
      elif [ "$DRY_RUN" = true ]; then
        # dry-run 的目的之一是「在拿到 token 前先驗 schema」→ 缺 Secret 只警告不中止
        warn "找不到 Secret $M_NS/$sn（dry-run 繼續，僅略過這項檢查）"
        info "實際安裝前必須先建立（值是上游服務擁有者給的 token，不是 MaaS 簽發的）："
        info "  oc create secret generic $sn --from-literal=api-key=\"\$PROVIDER_TOKEN\" -n $M_NS"
        info "  oc label secret $sn -n $M_NS inference.llm-d.ai/ipp-managed=true --overwrite"
      else
        fail "找不到 Secret $M_NS/$sn（ExternalProvider 會卡在 secret not found）"
        info "先建立（值是上游服務擁有者給的 token，不是 MaaS 簽發的）："
        info "  oc create secret generic $sn --from-literal=api-key=\"\$PROVIDER_TOKEN\" -n $M_NS"
        info "  oc label secret $sn -n $M_NS inference.llm-d.ai/ipp-managed=true --overwrite"
        exit 1
      fi
    fi
  fi

  if [ "$M_MODE" = internal ] && [ "$(mr_get model.source.type)" = s3 ]; then
    sn="$(mr_get model.source.secretName)"
    oc get secret "$sn" -n "$M_NS" >/dev/null 2>&1 \
      && pass "S3 憑證 Secret 存在：$M_NS/$sn" \
      || die "找不到 S3 憑證 Secret $M_NS/$sn"
  fi
fi

# ══════════════════════════════════════════════════════════════════════
# Step 1：渲染
# ══════════════════════════════════════════════════════════════════════
if skip_stage 1; then info "略過 Step 1（--upto $UPTO）"; else
step "Step 1：產生清單"
mr_render_namespace > "$RENDER_DIR/00-namespace.yaml"
mr_render_model     > "$RENDER_DIR/10-model.yaml"
mr_render_modelref  > "$RENDER_DIR/20-modelref.yaml"
mr_render_policy    > "$RENDER_DIR/30-policy.yaml"
pass "已渲染 4 份清單到暫存目錄"

if [ "$DRY_RUN" = true ]; then
  for f in 00-namespace.yaml 10-model.yaml 20-modelref.yaml 30-policy.yaml; do
    printf '\n%b--- %s（%s）---%b\n' "$C_INFO" "$f" "$M_MODE" "$C_RESET"
    cat "$RENDER_DIR/$f"
  done
  printf '\n'

  # 伺服器端驗證：只做 schema / webhook 檢核，不建立任何資源。
  # 這是「離線渲染看不出來」的那一層——CRD 必填欄位、enum、admission webhook 都會在這裡暴露。
  #
  # 限制：API server 對「帶 namespace 的資源」會先檢查該 ns 是否存在，
  # 因此 ns 尚未建立時無法驗證（會回 NotFound: namespaces "x" not found）。
  # 這種情況判為「略過」而不是 FAIL —— 否則會教使用者忽略 FAIL。
  if [ "$OFFLINE" = false ]; then
    step "Step 1b：伺服器端驗證（oc apply --dry-run=server）"
    skipped_ns=""
    # check_file <file> <required-ns>
    # 目的：對單一 rendered manifest 做 server-side dry-run。
    # 回傳：0 = 通過或 namespace 未建立而略過；1 = 驗證失敗（累加 FAILED）。
    check_file() {
      local f="$1" need_ns="$2" err
      if [ -n "$need_ns" ] && ! oc get ns "$need_ns" >/dev/null 2>&1; then
        info "$f 略過驗證（namespace $need_ns 尚未建立）"
        skipped_ns="$skipped_ns $need_ns"
        return 0
      fi
      if err="$(oc apply --dry-run=server -f "$RENDER_DIR/$f" 2>&1 >/dev/null)"; then
        pass "$f 通過伺服器端驗證"
      else
        fail "$f 未通過伺服器端驗證"
        printf '%s\n' "$err" | sed 's/^/      /'
        FAILED=$((FAILED + 1))
      fi
    }
    check_file 00-namespace.yaml ""
    check_file 10-model.yaml    "$M_NS"
    check_file 20-modelref.yaml "$M_NS"
    check_file 30-policy.yaml   "models-as-a-service"

    if [ -n "$skipped_ns" ]; then
      info "有清單因 namespace 未建立而略過驗證（$(printf '%s' "$skipped_ns" | tr ' ' '\n' | sort -u | tr '\n' ' ')）"
      info "要完整驗證：先建立 namespace，再重跑本 dry-run（只會建立 ns，不動模型）："
      info "  bash scripts/install_model.sh --file $MODEL_FILE --upto 2 --server <api> --token <tkn>"
    fi
  else
    info "離線模式：略過伺服器端驗證（需要叢集才能檢核 CRD schema 與 webhook）"
  fi

  printf '\n'
  if [ "$FAILED" -gt 0 ]; then
    fail "dry-run 發現 $FAILED 項問題（尚未變更叢集）"
    exit 1
  fi
  pass "dry-run 完成：以上僅為預覽，未變更叢集"
  exit 0
fi
fi

# ══════════════════════════════════════════════════════════════════════
# Step 2：Namespace
# ══════════════════════════════════════════════════════════════════════
if skip_stage 2; then info "略過 Step 2（--upto $UPTO）"; else
step "Step 2：Namespace $M_NS"
if oc get ns "$M_NS" >/dev/null 2>&1; then
  # 已存在：只補標籤與 annotation，不接管、不加 managed-by（可能被多個模型共用）。
  # 三個標籤與新建路徑保持一致，否則 Dashboard 可能不把該專案列為模型專案。
  run oc label ns "$M_NS" maas.opendatahub.io/gateway-access=true \
      opendatahub.io/dashboard=true opendatahub.io/generated-namespace=true --overwrite >/dev/null
  if [ "$M_MODE" = external ]; then
    run oc annotate ns "$M_NS" \
      maas.opendatahub.io/gateway-selector-labels="{\"maas.opendatahub.io/gateway-access\":[\"$M_GW\"]}" \
      --overwrite >/dev/null
  fi
  pass "Namespace 已存在 → 只補標籤（不加入 managed-by，避免被單一模型 cleanup 刪除）"
else
  run oc apply -f "$RENDER_DIR/00-namespace.yaml" >/dev/null \
    || die "套用 Namespace $M_NS 失敗"
  pass "Namespace 已建立（gateway-access=true）"
fi
fi

# ══════════════════════════════════════════════════════════════════════
# Step 3：模型本體
# ══════════════════════════════════════════════════════════════════════
if skip_stage 3; then info "略過 Step 3（--upto $UPTO）"; else
step "Step 3：模型本體（mode=$M_MODE）"
case "$M_MODE" in
  simulated|internal)
    guard_managed llminferenceservice "$M_NAME" "$M_NS" ;;
  external)
    guard_managed externalprovider "$M_NAME-provider" "$M_NS"
    guard_managed externalmodel "$M_NAME" "$M_NS" ;;
esac
run oc apply -f "$RENDER_DIR/10-model.yaml" >/dev/null \
  || die "套用模型本體失敗（mode=$M_MODE）"
case "$M_MODE" in
  simulated|internal) pass "LLMInferenceService/$M_NAME 已套用（ns=$M_NS）" ;;
  external)           pass "ExternalProvider/$M_NAME-provider + ExternalModel/$M_NAME 已套用" ;;
esac
fi

# ══════════════════════════════════════════════════════════════════════
# Step 4：MaaSModelRef
# ══════════════════════════════════════════════════════════════════════
if skip_stage 4; then info "略過 Step 4（--upto $UPTO）"; else
step "Step 4：MaaSModelRef（進入 MaaS 治理）"
guard_managed maasmodelref "$M_NAME" "$M_NS"
run oc apply -f "$RENDER_DIR/20-modelref.yaml" >/dev/null \
  || die "套用 MaaSModelRef/$M_NAME 失敗"
pass "MaaSModelRef/$M_NAME 已套用"
fi

# ══════════════════════════════════════════════════════════════════════
# Step 5：治理
# ══════════════════════════════════════════════════════════════════════
if skip_stage 5; then info "略過 Step 5（--upto $UPTO）"; else
step "Step 5：治理（MaaSAuthPolicy + MaaSSubscription）"
if ! oc get ns models-as-a-service >/dev/null 2>&1; then
  fail "Namespace models-as-a-service 不存在 —— MaaS 平台前置未完成（install_maas.sh）"
  exit 1
fi
guard_managed maasauthpolicy "$P_MODEL-access" models-as-a-service
guard_managed maassubscription "$P_MODEL-$P_TIER" models-as-a-service
run oc apply -f "$RENDER_DIR/30-policy.yaml" >/dev/null \
  || die "套用治理資源失敗（MaaSAuthPolicy/MaaSSubscription）"
pass "MaaSAuthPolicy/$P_MODEL-access + MaaSSubscription/$P_MODEL-$P_TIER 已套用"
fi

# ══════════════════════════════════════════════════════════════════════
# Step 6：等待與驗證
# ══════════════════════════════════════════════════════════════════════
if skip_stage 6; then info "略過 Step 6（--upto $UPTO）"; else
step "Step 6：等待就緒與驗證"

# mr_ready
# 目的：判斷 MaaSModelRef 是否 Ready=True。
# 回傳：0 = Ready；1 = 尚未。
# 依賴：oc、$M_NAME / $M_NS。
mr_ready() {
  local st
  st="$(oc get maasmodelref "$M_NAME" -n "$M_NS" \
        -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
  [ "$st" = "True" ]
}

if [ "$NO_WAIT" = true ]; then
  info "已指定 --no-wait：跳過等待"
else
  case "$M_MODE" in
    simulated|internal)
      # model_ready
      # 目的：判斷 LLMInferenceService 是否 Ready 或已有 status.url。
      # 回傳：0 = 就緒；1 = 尚未。
      # 依賴：oc、$M_NAME / $M_NS。
      model_ready() {
        local st url
        st="$(oc get llminferenceservice "$M_NAME" -n "$M_NS" \
              -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
        [ "$st" = "True" ] && return 0
        url="$(oc get llminferenceservice "$M_NAME" -n "$M_NS" \
              -o jsonpath='{.status.url}' 2>/dev/null || true)"
        [ -n "$url" ]
      }
      if wait_until "LLMInferenceService/$M_NAME 就緒" 600 model_ready; then
        pass "LLMInferenceService/$M_NAME 已就緒"
      else
        warn "LLMInferenceService/$M_NAME 尚未就緒（資源已建立，可能仍在拉映像或下載權重）"
        info "排查：oc get pods -n $M_NS；oc describe llminferenceservice $M_NAME -n $M_NS"
        FAILED=$((FAILED + 1))
      fi ;;
    external)
      # ext_ready
      # 目的：判斷 ExternalModel 是否 Ready=True。
      # 回傳：0 = Ready；1 = 尚未。
      # 依賴：oc、$M_NAME / $M_NS。
      ext_ready() {
        local st
        st="$(oc get externalmodel "$M_NAME" -n "$M_NS" \
              -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
        [ "$st" = "True" ]
      }
      if wait_until "ExternalModel/$M_NAME 就緒" 180 ext_ready; then
        pass "ExternalModel/$M_NAME 已就緒"
      else
        warn "ExternalModel/$M_NAME 尚未回報 Ready（可能仍在 reconcile）"
        info "排查：oc describe externalmodel $M_NAME -n $M_NS；oc get externalprovider $M_NAME-provider -n $M_NS -o yaml"
      fi ;;
  esac

  if wait_until "MaaSModelRef/$M_NAME 就緒" 300 mr_ready; then
    pass "MaaSModelRef/$M_NAME 已就緒（可被訂閱）"
  else
    warn "MaaSModelRef 尚未回報 Ready —— 訂閱可能還無法生效"
    info "排查：oc get maasmodelref $M_NAME -n $M_NS -o yaml | sed -n '/status:/,\$p'"
  fi
fi

# 治理資源存在性（不依賴 Ready condition）
oc get maasauthpolicy "$P_MODEL-access" -n models-as-a-service >/dev/null 2>&1 \
  && pass "MaaSAuthPolicy/$P_MODEL-access 存在" \
  || { fail "MaaSAuthPolicy 未建立"; FAILED=$((FAILED + 1)); }
oc get maassubscription "$P_MODEL-$P_TIER" -n models-as-a-service >/dev/null 2>&1 \
  && pass "MaaSSubscription/$P_MODEL-$P_TIER 存在" \
  || { fail "MaaSSubscription 未建立"; FAILED=$((FAILED + 1)); }
fi

# ══════════════════════════════════════════════════════════════════════
# Step 7：用法輸出
# ══════════════════════════════════════════════════════════════════════
if skip_stage 7; then info "略過 Step 7（--upto $UPTO）"; else
step "Step 7：使用資訊"

model_id="$M_NAME"
if [ "$M_MODE" = external ]; then
  model_id="$(mr_get model.external.targetModel)"
else
  [ "$M_MODE" = simulated ] && model_id="$(mr_get model.simulated.modelName)"
fi

printf '  %-24s %s\n' "模型名（治理）" "$M_NAME"
printf '  %-24s %s\n' "呼叫用 model id" "$model_id"
printf '  %-24s %s\n' "Namespace" "$M_NS"
printf '  %-24s %s\n' "訂閱" "models-as-a-service/$P_MODEL-$P_TIER（$P_LIMIT/$P_WINDOW）"
printf '  %-24s %s\n' "授權對象" "${P_GROUPS[*]:-} ${P_USERS[*]:-}"

# 對外位址：以 CR 的 status.url 為權威來源。
# 不要用 httproute 的 spec.hostnames —— KServe 產生的 HTTPRoute 通常不設 hostnames
# （繼承 Gateway 的 host），取出來會是空值。
model_url=""
case "$M_MODE" in
  simulated|internal)
    model_url="$(oc get llminferenceservice "$M_NAME" -n "$M_NS" -o jsonpath='{.status.url}' 2>/dev/null || true)" ;;
  external)
    model_url="$(oc get externalmodel "$M_NAME" -n "$M_NS" -o jsonpath='{.status.url}' 2>/dev/null || true)" ;;
esac
if [ -z "$model_url" ]; then
  gw_host="$(oc get route -n "$M_GWNS" maas-default-gateway-https -o jsonpath='{.spec.host}' 2>/dev/null || true)"
  [ -z "$gw_host" ] && gw_host="maas.$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2>/dev/null || true)"
  [ -n "$gw_host" ] && model_url="https://${gw_host}/${M_NS}/${M_NAME}"
fi
# status.url 可能是 http://（Gateway listener 為 TLS 時 KServe 仍可能填 http），
# 但對外實際只有 HTTPS 可用 —— HTTP 會被 Router 302 轉址，且 curl 不帶 -L 就會「沒有輸出」。
case "$model_url" in
  http://*)
    model_url="https://${model_url#http://}"
    info "status.url 為 http → 已改為 https（HTTP 會被 302 轉址，容易誤判成服務故障）" ;;
esac
printf '  %-24s %s\n' "對外位址" "${model_url:-（尚未取得，稍後重跑 --upto 7）}"

echo ""
echo "取得使用者 API key（MaaS 簽發、綁訂閱；與上游 provider token 無關）："
echo "  bash scripts/maas-key.sh create --name $M_NAME-$(date +%m%d) \\"
echo "    --subscription $P_MODEL-$P_TIER"
echo "  # 回應會印出 sk-oai-...（只顯示一次），再執行："
echo "  bash scripts/maas-key.sh test --model $M_NAME --namespace $M_NS --key sk-oai-..."
echo "  # 詳細 API 說明見 docs/maas-api.md"
echo ""
echo "發一次請求（將 sk-oai-... 換成建立的 key）："
cat <<EOF
  MODEL_URL="${model_url}"
  curl -sk "\$MODEL_URL/v1/chat/completions" \\
    -H "Authorization: Bearer sk-oai-..." -H "Content-Type: application/json" \\
    -d '{"model":"${model_id}","messages":[{"role":"user","content":"ping"}],"max_tokens":8}'
EOF
echo ""
echo "若上面是 http:// 但連不上，把 MODEL_URL 換成 https:// 再試（Gateway 同時提供兩者）。"
echo ""
echo "確認用量日誌已落地（Phase 7 observability）—— 看計數器，不要用 grep push："
echo "  oc run probe-metrics -n redhat-ods-monitoring --rm -i --restart=Never --image=curlimages/curl -- \\"
echo "    sh -c \"curl -s http://usage-logs-collector-monitoring:8888/metrics | grep -E 'accepted_log_records|sent_log_records'\""
echo "  # accepted 應等於你發出的請求數；sent 相同 = 已寫入 Loki（租戶為 application）"
fi

# ══════════════════════════════════════════════════════════════════════
# ==== 結論 ====
echo ""
if [ "$FAILED" -gt 0 ]; then
  fail "有 $FAILED 項未通過 —— 依上方提示排查後可重跑（腳本冪等）"
  exit 1
fi
pass "模型安裝流程完成（$M_NAME / mode=$M_MODE）"
