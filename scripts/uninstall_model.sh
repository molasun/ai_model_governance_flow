#!/usr/bin/env bash
# uninstall_model.sh — 回收由 install_model.sh 安裝的模型（含治理資源）
#
# 目的：
#   依「訂閱 → 授權政策 → ModelRef → 模型本體」逆序刪除，避免留下孤兒訂閱。
#   cleanup.sh 不含 models 這一層，本腳本補上對稱的回收路徑。
#
# 使用方式：
#   bash scripts/uninstall_model.sh --file models/simulated/opt-125m.yaml --dry-run
#   bash scripts/uninstall_model.sh --file models/simulated/opt-125m.yaml \
#        --server https://api.x:6443 --token <tkn>
#   bash scripts/uninstall_model.sh --file ... --with-namespace
#   bash scripts/uninstall_model.sh --help
#
# 參數：
#   --file <path>        模型設定檔；必填。
#   --with-namespace     一併刪除模型 namespace；預設保留。
#   --dry-run            只列出將刪除的資源。
#   --force              允許刪除沒有 managed-by 標籤的資源。
#   --upto <0-6>         只執行到指定階段；預設 6。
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
# 安全機制：
#   - 只刪 managed-by=ai-model-governance-flow 的資源。
#   - 其他 managed-by → 拒絕刪除並中止。
#   - 無管理標籤 → 需要 --force。
#   - 資源查詢失敗 ≠ 找不到資源；查詢失敗直接中止，不宣稱已清空。
#
# 依賴：
#   lib/k8s-check.sh、lib/model-render.sh、lib/auth.sh；
#   oc、awk、grep、sed、mktemp、rm、tr、wc。
#
# 副作用：
#   刪除治理資源、ModelRef、模型本體；--with-namespace 另刪 namespace。
#   --dry-run 只列動作；仍會做認證與唯讀查詢。
#
# 退出碼：
#   0 = 完成；1 = 參數錯誤、查詢失敗、刪除失敗或仍有殘留。
#
# 相關文件：
#   scripts/README.md 的腳本清單
#   docs/design/script-standards.md
set -uo pipefail

# ==== 設定 ====
MODEL_FILE=""
WITH_NS=false; DRY_RUN=false; FORCE=false
SERVER="${OC_SERVER:-}"; TOKEN="${OC_TOKEN:-}"; INSECURE=false
UPTO=6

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
# 目的：輸出 FAIL 並以 1 結束。
die()  { fail "$1"; exit 1; }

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
    --with-namespace) WITH_NS=true; shift ;;
    --dry-run)        DRY_RUN=true; shift ;;
    --force)          FORCE=true; shift ;;
    --upto)
      [ $# -ge 2 ] || die "--upto 需要 0-6 的階段編號"
      UPTO="$2"; shift 2 ;;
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

[ -n "$MODEL_FILE" ] || die "缺少 --file <models/...yaml>（用 --help 看用法）"
case "$UPTO" in
  ''|*[!0-9]*) die "--upto 需為 0-6 的整數" ;;
esac
[ "$UPTO" -le 6 ] || die "--upto 需為 0-6 的整數（目前：$UPTO）"

# ==== 共用暫存 ====
# 目的：建立暫存目錄，離開時清除 kubeconfig 與暫存檔。
MR_TMP="$(mktemp -d 2>/dev/null || echo "/tmp/unmodel.$$")"

# cleanup
# 目的：trap EXIT 時刪除臨時 kubeconfig 與暫存目錄。
cleanup() { [ -n "${TMPKC:-}" ] && rm -f "$TMPKC"; [ -n "$MR_TMP" ] && rm -rf "$MR_TMP"; }
trap cleanup EXIT

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$SCRIPTS_DIR/lib/k8s-check.sh"
# shellcheck source=/dev/null
source "$SCRIPTS_DIR/lib/model-render.sh"
MR_FLAT="$MR_TMP/model.flat"

# ==== 認證 ====
# 目的：登入臨時 kubeconfig；所有刪除都先確認歸屬。
# shellcheck source=/dev/null
source "$SCRIPTS_DIR/lib/auth.sh"
oc_login_required

MANAGED_VAL="ai-model-governance-flow"
MODEL_LABEL="governance.modelops/model"

# _collect <kind> <ns> [name-fallback]
# 目的：以 label 查本模型資源；查不到時退回名稱比對。
# 參數：$1 = kind；$2 = namespace；$3 = 名稱 regex fallback。
# 輸出：stdout 資源名稱（每行一個）。
# 回傳：0 = 查詢成功；1 = API 查詢失敗（不可當成「沒有資源」）。
# 依賴：oc、grep。
_collect() {
  local kind="$1" ns="$2" fb="${3:-}" out rc
  out="$(oc get "$kind" -n "$ns" -l "$MODEL_LABEL=$M_NAME" -o name 2>/dev/null)"; rc=$?
  [ "$rc" -eq 0 ] || return 1
  if [ -z "$out" ] && [ -n "$fb" ]; then
    out="$(oc get "$kind" -n "$ns" -o name 2>/dev/null)"; rc=$?
    [ "$rc" -eq 0 ] || return 1
    out="$(printf '%s\n' "$out" | grep -E "/${fb}" || true)"
  fi
  printf '%s' "$out"
}

# _guard_then_delete <kind> <ns> <names...>
_delete_kind() {
  local kind="$1" ns="$2"; shift 2
  local n label deleted=0
  for n in "$@"; do
    [ -z "$n" ] && continue
    if ! label="$(oc get "$n" -n "$ns" \
        -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}' 2>/dev/null)"; then
      fail "$n（ns=$ns）管理標籤查詢失敗 → 無法判定歸屬，未刪除"
      return 1
    fi
    if [ -n "$label" ] && [ "$label" != "$MANAGED_VAL" ]; then
      fail "$n（ns=$ns）由其他流程管理（managed-by=$label）→ 拒絕刪除"
      return 1
    fi
    if [ -z "$label" ] && [ "$FORCE" = false ]; then
      warn "$n（ns=$ns）沒有管理標籤 → 需 --force 才會刪除（可能是手動建立或舊版流程遺留）"
      continue
    fi
    if [ "$DRY_RUN" = true ]; then
      # 注意：不能寫成 `run oc delete ... >/dev/null` —— 重導向會把 run() 印出的
      # [dry-run] 訊息一起吞掉，看起來就像真的刪了（2026-10-28 實際踩過）。
      printf '%b  [dry-run]%b 將刪除 %s（ns=%s）\n' "$C_WARN" "$C_RESET" "$n" "$ns"
      deleted=$((deleted + 1))
      continue
    fi
    if ! oc delete "$n" -n "$ns" --ignore-not-found --timeout=180s >/dev/null; then
      fail "$n 刪除失敗"
      return 1
    fi
    info "已刪除 $n（ns=$ns）"
    deleted=$((deleted + 1))
  done
  [ "$deleted" -gt 0 ] && pass "$kind：刪除 $deleted 個"
  return 0
}

# ══════════════════════════════════════════════════════════════════════
step "Step 0：讀取模型資訊"
mr_validate_model "$MODEL_FILE" || die "設定檔驗證失敗（$MODEL_FILE）"
pass "目標模型：$M_NAME（mode=$M_MODE，ns=$M_NS）"

# ══════════════════════════════════════════════════════════════════════
step "Step 1：掃描現有資源"
POLICY_NS="models-as-a-service"

SUB_RES="$(_collect maassubscription "$POLICY_NS" "${M_NAME}-")" \
  || die "查詢 MaaSSubscription 失敗（API 暫時性錯誤？）"
AUTH_RES="$(_collect maasauthpolicy "$POLICY_NS" "${M_NAME}-access")" \
  || die "查詢 MaaSAuthPolicy 失敗（API 暫時性錯誤？）"
REF_RES="$(_collect maasmodelref "$M_NS" "/${M_NAME}$")" \
  || die "查詢 MaaSModelRef 失敗（API 暫時性錯誤？）"

MODEL_RES=""
PROVIDER_RES=""
case "$M_MODE" in
  simulated|internal)
    MODEL_RES="$(_collect llminferenceservice "$M_NS" "/${M_NAME}$")" \
      || die "查詢 LLMInferenceService 失敗（API 暫時性錯誤？）" ;;
  external)
    MODEL_RES="$(_collect externalmodel "$M_NS" "/${M_NAME}$")" \
      || die "查詢 ExternalModel 失敗（API 暫時性錯誤？）"
    PROVIDER_RES="$(_collect externalprovider "$M_NS" "/${M_NAME}-provider$")" \
      || die "查詢 ExternalProvider 失敗（API 暫時性錯誤？）" ;;
esac

# _count <text>
# 目的：計算非空行數。
# 參數：$1 = 多行文字。
# 輸出：stdout 行數。
# 依賴：grep。
_count() { printf '%s' "$1" | grep -c . || true; }
total=$(( $(_count "$SUB_RES") + $(_count "$AUTH_RES") + $(_count "$REF_RES") \
        + $(_count "$MODEL_RES") + $(_count "$PROVIDER_RES") ))

[ -n "$SUB_RES" ]    && info "MaaSSubscription：$(printf '%s' "$SUB_RES" | tr '\n' ' ')"
[ -n "$AUTH_RES" ]   && info "MaaSAuthPolicy  ：$(printf '%s' "$AUTH_RES" | tr '\n' ' ')"
[ -n "$REF_RES" ]    && info "MaaSModelRef    ：$(printf '%s' "$REF_RES" | tr '\n' ' ')"
[ -n "$MODEL_RES" ]  && info "模型本體        ：$(printf '%s' "$MODEL_RES" | tr '\n' ' ')"
[ -n "$PROVIDER_RES" ] && info "ExternalProvider：$(printf '%s' "$PROVIDER_RES" | tr '\n' ' ')"

if [ "$total" -eq 0 ]; then
  warn "找不到任何與 $M_NAME 相關的資源（可能已刪除或 label 不符）"
  [ "$WITH_NS" = false ] && { pass "無事可做"; exit 0; }
fi

# ══════════════════════════════════════════════════════════════════════
step "Step 2：刪除治理資源（訂閱 → 授權政策）"
if skip_stage 2; then info "略過 Step 2（--upto $UPTO）"; else
# shellcheck disable=SC2086
[ -n "$SUB_RES" ]  && { _delete_kind maassubscription "$POLICY_NS" $SUB_RES || die "訂閱刪除中止"; }
# shellcheck disable=SC2086
[ -n "$AUTH_RES" ] && { _delete_kind maasauthpolicy "$POLICY_NS" $AUTH_RES || die "授權政策刪除中止"; }
[ -z "$SUB_RES$AUTH_RES" ] && info "無治理資源"
fi

# ══════════════════════════════════════════════════════════════════════
step "Step 3：刪除 MaaSModelRef"
if skip_stage 3; then info "略過 Step 3（--upto $UPTO）"; else
# shellcheck disable=SC2086
[ -n "$REF_RES" ] && { _delete_kind maasmodelref "$M_NS" $REF_RES || die "MaaSModelRef 刪除中止"; }
[ -z "$REF_RES" ] && info "無 MaaSModelRef"
fi

# ══════════════════════════════════════════════════════════════════════
step "Step 4：刪除模型本體"
if skip_stage 4; then info "略過 Step 4（--upto $UPTO）"; else
case "$M_MODE" in
  simulated|internal)
    # shellcheck disable=SC2086
    [ -n "$MODEL_RES" ] && { _delete_kind llminferenceservice "$M_NS" $MODEL_RES || die "模型刪除中止"; } ;;
  external)
    # shellcheck disable=SC2086
    [ -n "$MODEL_RES" ] && { _delete_kind externalmodel "$M_NS" $MODEL_RES || die "ExternalModel 刪除中止"; }
    # shellcheck disable=SC2086
    [ -n "$PROVIDER_RES" ] && { _delete_kind externalprovider "$M_NS" $PROVIDER_RES || die "ExternalProvider 刪除中止"; } ;;
esac
[ -z "$MODEL_RES$PROVIDER_RES" ] && info "無模型資源"
fi

# ══════════════════════════════════════════════════════════════════════
step "Step 5：Namespace"
if skip_stage 5; then info "略過 Step 5（--upto $UPTO）"; else
if [ "$WITH_NS" = false ]; then
  info "保留 Namespace $M_NS（要一起刪請加 --with-namespace）"
else
  if oc get ns "$M_NS" >/dev/null 2>&1; then
    if ! remain="$(oc get all -n "$M_NS" -o name 2>/dev/null | wc -l | tr -d ' ')"; then
      remain="?"
      warn "無法確認 Namespace $M_NS 內剩餘資源數量（將依 --with-namespace 繼續）"
    fi
    warn "Namespace $M_NS 內仍有 ${remain:-0} 個資源（若屬其他模型，刪除 ns 會一併清掉）"
    if [ "$DRY_RUN" = true ]; then
      printf '%b  [dry-run]%b 將刪除 namespace %s\n' "$C_WARN" "$C_RESET" "$M_NS"
    else
      oc delete ns "$M_NS" --ignore-not-found --timeout=300s >/dev/null \
        || die "Namespace $M_NS 刪除失敗"
      pass "Namespace $M_NS 已刪除"
    fi
  else
    info "Namespace $M_NS 不存在"
  fi
fi
fi

# ══════════════════════════════════════════════════════════════════════
step "Step 6：確認"
if skip_stage 6; then info "略過 Step 6（--upto $UPTO）"; else
if [ "$DRY_RUN" = true ]; then
  pass "dry-run 完成：以上僅列出動作，未刪除任何資源"
  exit 0
fi
left=0
for pair in "maassubscription|$POLICY_NS" "maasauthpolicy|$POLICY_NS" "maasmodelref|$M_NS"; do
  kind="${pair%%|*}"; ns="${pair##*|}"
  out="$(oc get "$kind" -n "$ns" -l "$MODEL_LABEL=$M_NAME" -o name 2>/dev/null)"; rc=$?
  if [ "$rc" -ne 0 ]; then
    fail "確認查詢失敗：$kind（ns=$ns）→ 無法判定是否已清空"
    exit 1
  fi
  [ -n "$out" ] && left=$((left + 1))
done
if [ "$left" -gt 0 ]; then
  fail "仍有 $left 類資源存在（可能卡在 finalizer）→ oc get maasmodelref -n $M_NS -o yaml 檢查"
  exit 1
fi
pass "模型 $M_NAME 已完全回收（治理 → ModelRef → 模型本體）"
fi
