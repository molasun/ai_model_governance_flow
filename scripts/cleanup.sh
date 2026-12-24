#!/usr/bin/env bash
# cleanup.sh — 清理/還原本專案 install 腳本建立與修改的資源（嚴格僅限自建物件）
#
# 目的：
#   依模組刪除本專案建立的資源，並還原 install 腳本對既有資源的 patch。
#   所有刪除都先驗證 managed-by 歸屬；無法確認時寧可保留並回報 FAIL。
#
# 安全規則：
#   1. 僅刪除本專案建立的資源；刪除前檢查：
#        app.kubernetes.io/managed-by: ai-model-governance-flow
#      label 不匹配（含既有同名資源）→ 警告並跳過，絕不刪除。
#   2. 刪除後逐一驗證資源已不存在（含等待 finalizer 釋放）。
#   3. operator 依 CR 部署的 pods/deployment 由 operator 回收，只等待確認。
#   4. operator 與其 namespace 不在清理範圍（非本專案建立）。
#   5. install 以 patch 修改的既有資源，依 modified-by annotation 或配置特徵判斷後還原。
#   6. 嚴格區分「資源不存在」與「API 查詢失敗」；重試後仍失敗記為 FAIL。
#
# 使用方式：
#   bash scripts/cleanup.sh metallb
#   bash scripts/cleanup.sh gateway
#   bash scripts/cleanup.sh maas
#   bash scripts/cleanup.sh minio
#   bash scripts/cleanup.sh registry
#   bash scripts/cleanup.sh mlflow
#   bash scripts/cleanup.sh evalhub
#   bash scripts/cleanup.sh observe
#   bash scripts/cleanup.sh all
#   bash scripts/cleanup.sh --list
#   bash scripts/cleanup.sh gateway --dry-run
#   bash scripts/cleanup.sh gateway --server https://api.x:6443 --token <tkn> [--insecure]
#
# 參數：
#   <module>           要清理的單一模組；一次只能指定一個。
#   all                依安裝順序逆序清理全部模組。
#   --list             列出可用模組；不做認證。
#   --dry-run          只印出將刪除／還原的動作，不變更叢集。
#   --server <url>     Kubernetes API server；優先於 OC_SERVER。
#   --token <token>    API token；優先於 OC_TOKEN。
#   --insecure         跳過 TLS 憑證驗證；僅適用測試／示範叢集。
#   -h, --help         顯示本 header；不做認證。
#   未知模組／參數、或同時指定多個模組 → 直接 FAIL。
#
# 模組：
#   平台層：metallb / gateway / maas
#   optional：minio / registry / mlflow / evalhub / observe
#   all 逆序：observe → evalhub → mlflow → registry → minio → maas → gateway → metallb
#   新增方式：CLEANUP_MODULES 加入名稱 + 撰寫 cleanup_<module>()。
#
# 環境變數：
#   OC_SERVER / OC_TOKEN   未給 CLI 參數時的認證來源。
#   NO_COLOR               設為非空值時停用 ANSI 顏色。
#
# 依賴：
#   source-time：
#     lib/auth.sh           oc_login_required。
#     lib/dsc.sh            dsc_release_all / dsc_state_gc。
#     lib/patch-state.sh    ps_release_all / ps_state_gc。
#   執行期命令：
#     oc、grep、sed、awk、head、sleep、cut、tr。
#
# 副作用：
#   刪除資源、patch／還原既有資源；`all` 會依逆序清理全部模組。
#   --dry-run 不變更叢集，但仍會做認證與唯讀查詢。
#
# 退出碼：
#   0 = 清理完成且驗證通過（允許 WARN）；1 = 參數錯誤或有 FAIL。
#
# 相關文件：
#   scripts/README.md#cleanupsh
#   docs/design/script-standards.md
set -uo pipefail

DRY_RUN=false
SERVER="${OC_SERVER:-}"; TOKEN="${OC_TOKEN:-}"; INSECURE=false
MODULE=""

# 已實作的清理模組（依「安裝順序」排列；all 會逆序執行，與依賴方向相反）
CLEANUP_MODULES=(metallb gateway maas minio registry mlflow evalhub observe)

# ==== 共用輸出與狀態 ====
# pass/fail/warn/info <message>
# 目的：統一的 PASS / FAIL / WARN / INFO 輸出格式。
# 依賴：C_* 顏色變數。
pass() { printf '%b[PASS]%b %s\n' "$C_PASS" "$C_RESET" "$1"; }
fail() { printf '%b[FAIL]%b %s\n' "$C_FAIL" "$C_RESET" "$1"; }
warn() { printf '%b[WARN]%b %s\n' "$C_WARN" "$C_RESET" "$1"; }
info() { printf '%b  →%b %s\n' "$C_INFO" "$C_RESET" "$1"; }

# step <title>
# 目的：印出區塊標題。
step() { printf '\n%b=== %s ===%b\n' "$C_HDR" "$1" "$C_RESET"; }

# die <message>
# 目的：輸出 FAIL 並以 1 結束；參數解析與 auth.sh 都依賴此函式。
die()  { fail "$1"; exit 1; }

FAILED=0; UNTOUCHED=0; PROTECTED=""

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
# 目的：解析單一模組與選項；未知模組、多個模組或選項缺值直接 FAIL。
# 依賴：die、CLEANUP_MODULES、MODULE / DRY_RUN / SERVER / TOKEN / INSECURE。
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)   DRY_RUN=true; shift ;;
    --list)      echo "可用模組：${CLEANUP_MODULES[*]}（另支援 all = 逆序全部清理）"; exit 0 ;;
    --server)
      [ $# -ge 2 ] || die "--server 需要一個 URL"
      SERVER="$2"; shift 2 ;;
    --token)
      [ $# -ge 2 ] || die "--token 需要一個 token"
      TOKEN="$2"; shift 2 ;;
    --insecure)  INSECURE=true; shift ;;
    -h|--help)   awk 'NR>1 { if ($0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
    all)
      [ -z "$MODULE" ] || die "一次只能指定一個模組（目前：$MODULE，另給 all）"
      MODULE=all; shift ;;
    *)
      # 模組名一律以 CLEANUP_MODULES 為唯一來源。
      # 早期寫法在 case 裡另列一份清單 → 新增模組（observe）時漏改，
      # 導致 `cleanup.sh observe` 直接印用法退出（2026-10-28 實際踩過）。
      if printf '%s\n' "${CLEANUP_MODULES[@]}" | grep -qxF "$1"; then
        [ -z "$MODULE" ] || die "一次只能指定一個模組（目前：$MODULE，另給 $1）"
        MODULE="$1"
      else
        die "未知模組或參數：$1（用 --list 或 --help 查看）"
      fi
      shift ;;
  esac
done

if [ -z "$MODULE" ]; then
  echo "用法：bash scripts/cleanup.sh <module> [options]"
  echo "模組：${CLEANUP_MODULES[*]} / all    （--list 查看）"
  exit 1
fi

# ==== 認證 ====
# 目的：檢查 oc CLI、建立臨時 kubeconfig，載入 DSC / patch-state 共用層。
# 依賴：lib/auth.sh 的 oc_login_required；需要 SERVER / TOKEN / INSECURE / die。
command -v oc >/dev/null 2>&1 || die "找不到 oc CLI"

# cleanup
# 目的：trap EXIT 時刪除臨時 kubeconfig。
# 依賴：$TMPKC、rm。
# 呼叫時機：trap cleanup EXIT。
TMPKC=""
cleanup() { [ -n "$TMPKC" ] && rm -f "$TMPKC"; }
trap cleanup EXIT

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/auth.sh"
oc_login_required

# ==== 共用層 ====
# 目的：載入 DSC 與 patch-state 的歸屬記錄／還原機制。
# 依賴：lib/dsc.sh、lib/patch-state.sh。
# shellcheck source=/dev/null
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/dsc.sh"
# shellcheck source=/dev/null
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/patch-state.sh"

# ==== 共用安全刪除機制 ====

MANAGED_LABEL_KEY="app.kubernetes.io/managed-by"
MANAGED_LABEL_VAL="ai-model-governance-flow"
# jsonpath 取 label 值專用路徑。
# ⚠️ 不要用 bracket notation ['key']：對含 "/" 的 key（本專案的 label key 就是）取不到值，
#    而手動把 "/" 逃脫成 "\/" 會讓 jsonpath 直接解析失敗（invalid array index）→ 值為空
#    → is_managed 誤判成「非本專案管理」而保留資源。
# dot notation 只需把 "." 逃脫成 "\."，此處由 key 自動推導，避免再次寫死錯誤。
MANAGED_LABEL_PATH="${MANAGED_LABEL_KEY//./\\.}"
# 「修改既有資源」的歸屬標記（annotation，非 label——cleanup 對這類資源只還原不刪除）
MODIFIED_BY_KEY="governance.modelops/modified-by"
MODIFIED_BY_VAL="ai-model-governance-flow"

# oc_ns <ns> <oc 參數...> —— ns 為空時不帶 -n（支援 cluster-scoped 資源，如 GatewayClass/Namespace）
#   僅用於「寫入類」操作（delete/patch）：寫入不重試，避免重複副作用
oc_ns() {
  local ns="$1"; shift
  if [ -n "$ns" ]; then oc "$@" -n "$ns"; else oc "$@"; fi
}

# ---- 唯讀查詢的重試包裝 ----
# 背景：API 呼叫會「暫時性失敗」（連線中斷／逾時／5xx），這與「資源真的不存在」是兩件事。
#   若用 `oc get ... >/dev/null 2>&1` 判斷，兩者無法區分 → 會出現假的「已清乾淨」PASS。
#   故所有存在性／歸屬查詢改走 oc_try（重試）+ k_state（三態回傳）。
K8S_RETRY=5
K8S_RETRY_SLEEP=2
K8S_TRANSIENT_RE='http2: client connection lost|unexpected error when reading response body|connection reset by peer|unexpected EOF|i/o timeout|TLS handshake timeout|timeout awaiting response headers|context deadline exceeded|Unable to connect to the server|connection refused|no such host|dial tcp|the server is currently unable to handle the request|etcdserver: request timed out|Too many requests|502 Bad Gateway|503 Service Unavailable|504 Gateway Timeout'

# oc_try <oc 參數...> —— 唯讀查詢，遇暫時性錯誤自動重試
#   rc=0 成功（結果在 stdout）
#   rc=1 確定失敗（非暫時性：NotFound／權限／參數錯）—— oc 原始錯誤在 stderr
#   rc=2 重試 K8S_RETRY 次後仍為暫時性錯誤 —— oc 原始錯誤在 stderr
oc_try() {
  local attempt=1 out rc
  while :; do
    out="$(oc "$@" 2>&1)"; rc=$?
    if [ "$rc" -eq 0 ]; then printf '%s' "$out"; return 0; fi
    if ! printf '%s' "$out" | grep -qE "$K8S_TRANSIENT_RE"; then
      printf '%s\n' "$out" >&2; return 1
    fi
    if [ "$attempt" -ge "$K8S_RETRY" ]; then
      printf '%s\n' "$out" >&2; return 2
    fi
    printf '%b  →%b API 暫時性錯誤（第 %s/%s 次，%s 秒後重試）\n' \
      "$C_WARN" "$C_RESET" "$attempt" "$K8S_RETRY" "$K8S_RETRY_SLEEP" >&2
    sleep "$K8S_RETRY_SLEEP"
    attempt=$((attempt+1))
  done
}

# ocq <ns> <oc 參數...> —— 唯讀查詢（ns 為空時不帶 -n），經 oc_try 重試
ocq() {
  local ns="$1"; shift
  if [ -n "$ns" ]; then oc_try "$@" -n "$ns"; else oc_try "$@"; fi
}

# k_state <kind> <name> <ns> —— 資源存在狀態（三態，區分「真的不存在」與「查不到」）
#   rc=0 存在；rc=1 確定不存在；rc=2 無法判定（重試後仍為 API 暫時性失敗）
#   關鍵：用 --ignore-not-found 讓「不存在」變成 rc=0 + 空輸出，才能與「查詢失敗」區分
k_state() {
  local kind="$1" name="$2" ns="$3" out rc
  out="$(ocq "$ns" get "$kind" "$name" -o name --ignore-not-found)"; rc=$?
  [ "$rc" -ne 0 ] && return 2
  [ -n "$out" ] && return 0
  return 1
}

# is_managed <kind> <name> <ns>
#   rc=0 為本專案管理；rc=1 label 不符／不存在（非本專案）；rc=2 無法判定（查詢失敗）
#   實際讀到的 label 值存入全域 MANAGED_LABEL_SEEN，供呼叫端顯示原因
MANAGED_LABEL_SEEN=""
is_managed() {
  local kind="$1" name="$2" ns="$3" out rc
  # --ignore-not-found：讓「資源不存在」也是 rc=0 + 空輸出（＝無此 label，非本專案），
  # 這樣才不會把 NotFound 誤判成 rc=2「無法判定」
  out="$(ocq "$ns" get "$kind" "$name" -o jsonpath="{.metadata.labels.${MANAGED_LABEL_PATH}}" \
        --ignore-not-found)"; rc=$?
  if [ "$rc" -ne 0 ]; then MANAGED_LABEL_SEEN=""; return 2; fi
  MANAGED_LABEL_SEEN="$out"
  [ "$out" = "$MANAGED_LABEL_VAL" ]
}

# safe_delete <kind> <name> <ns> [等待秒=60]
#   不存在 → 已乾淨；存在但無管理 label → 跳過保護；有 → 刪除並等待消失
#   狀態無法判定（API 失敗）→ 不刪除並計為 FAIL，避免假的「已清乾淨」
safe_delete() {
  local kind="$1" name="$2" ns="$3" wait="${4:-60}" st i
  k_state "$kind" "$name" "$ns"; st=$?
  if [ "$st" -eq 1 ]; then
    pass "$kind/$name（ns=$ns）已不存在"
    return 0
  fi
  if [ "$st" -eq 2 ]; then
    fail "$kind/$name（ns=$ns）狀態查詢失敗 → 無法判定存在與否，未做任何刪除（請確認 API 連線後重跑）"
    FAILED=$((FAILED+1)); return 1
  fi
  is_managed "$kind" "$name" "$ns"; st=$?
  if [ "$st" -eq 2 ]; then
    fail "$kind/$name（ns=$ns）管理 label 查詢失敗 → 無法判定歸屬，未做任何刪除"
    FAILED=$((FAILED+1)); return 1
  fi
  if [ "$st" -ne 0 ]; then
    warn "$kind/$name（ns=$ns）存在但非本專案管理（$MANAGED_LABEL_KEY=${MANAGED_LABEL_SEEN:-無}）→ 保留不刪"
    UNTOUCHED=$((UNTOUCHED+1))
    PROTECTED+="$kind/$name/$ns"$'\n'
    return 0
  fi
  if [ "$DRY_RUN" = true ]; then
    info "[dry-run] 將刪除：$kind/$name（ns=$ns）"
    return 0
  fi
  # ⚠️ --wait=false：oc delete 預設 --wait=true，會「一直 block 直到 finalizer 被釋放」，
  #    而且完全沒有輸出 → 看起來像腳本卡死（實際上是 CR 卡在 Terminating）。
  #    改為發出刪除就返回，由下方有上限、有進度的迴圈負責等待。
  run oc_ns "$ns" delete "$kind" "$name" --wait=false \
    || { fail "刪除 $kind/$name（ns=$ns）失敗"; FAILED=$((FAILED+1)); return 1; }
  info "等待 $kind/$name（ns=$ns）完全消失（含 finalizer 釋放，上限 ${wait}s）…"
  i=0
  while [ "$i" -lt "$wait" ]; do
    k_state "$kind" "$name" "$ns"; st=$?
    [ "$st" -eq 1 ] && break
    sleep 5; i=$((i+5))
    [ $((i % 15)) -eq 0 ] && info "  …已等待 ${i}s／${wait}s（$kind/$name 仍在）"
  done
  if [ "$st" -eq 1 ]; then
    pass "已刪除並確認：$kind/$name（ns=$ns）"
  elif [ "$st" -eq 0 ]; then
    fail "$kind/$name（ns=$ns）刪除逾時（可能被 finalizer 卡住，請人工檢查）"
    FAILED=$((FAILED+1))
  else
    fail "$kind/$name（ns=$ns）刪除後狀態查詢失敗 → 無法確認已清除"
    FAILED=$((FAILED+1))
  fi
}

# verify_gone <kind> <name> <ns> —— 刪除後的最終驗證（規則 2）
#   被保護跳過的資源（非本專案管理）→ WARN（預期行為，非清理失敗）
#   狀態查詢失敗 → FAIL（不可在無法確認的情況下宣稱「已清乾淨」）
verify_gone() {
  local kind="$1" name="$2" ns="$3" st
  if [ "$DRY_RUN" = true ]; then
    info "[dry-run] 略過驗證：$kind/$name（ns=$ns）"
    return 0
  fi
  if printf '%s' "$PROTECTED" | grep -qxF "$kind/$name/$ns"; then
    warn "$kind/$name（ns=$ns）因非本專案管理而「保留」（預期行為，非清理失敗）"
    return 0
  fi
  k_state "$kind" "$name" "$ns"; st=$?
  case "$st" in
    1) pass "已清乾淨：$kind/$name（ns=$ns）不存在（oc get 確認）" ;;
    0) fail "驗證失敗：$kind/$name（ns=$ns）仍存在"; FAILED=$((FAILED+1)) ;;
    *) fail "驗證失敗：$kind/$name（ns=$ns）狀態查詢失敗 → 無法確認已清除"; FAILED=$((FAILED+1)) ;;
  esac
}

# delete_indirect <kind> <name> <ns> [等待秒=60]
#   間接產物（無管理 label，如「本專案 Service 註解觸發簽發的 Secret」）——
#   由流程因果保證歸屬；呼叫端須先確認因果成立（如註解確為本專案所加）才可調用
delete_indirect() {
  local kind="$1" name="$2" ns="$3" wait="${4:-60}" st i
  k_state "$kind" "$name" "$ns"; st=$?
  if [ "$st" -eq 1 ]; then
    pass "$kind/$name（ns=$ns）已不存在"
    return 0
  fi
  if [ "$st" -eq 2 ]; then
    fail "$kind/$name（ns=$ns）狀態查詢失敗 → 無法判定存在與否，未做任何刪除"
    FAILED=$((FAILED+1)); return 1
  fi
  if [ "$DRY_RUN" = true ]; then
    info "[dry-run] 將刪除（間接產物）：$kind/$name（ns=$ns）"
    return 0
  fi
  run oc_ns "$ns" delete "$kind" "$name" --wait=false \
    || { fail "刪除 $kind/$name（ns=$ns）失敗"; FAILED=$((FAILED+1)); return 1; }
  info "等待 $kind/$name（ns=$ns）完全消失（上限 ${wait}s）…"
  i=0
  while [ "$i" -lt "$wait" ]; do
    k_state "$kind" "$name" "$ns"; st=$?
    [ "$st" -eq 1 ] && break
    sleep 5; i=$((i+5))
    [ $((i % 15)) -eq 0 ] && info "  …已等待 ${i}s／${wait}s（$kind/$name 仍在）"
  done
  if [ "$st" -eq 1 ]; then
    pass "已刪除並確認：$kind/$name（ns=$ns，間接產物）"
  elif [ "$st" -eq 0 ]; then
    fail "$kind/$name（ns=$ns）刪除逾時"; FAILED=$((FAILED+1))
  else
    fail "$kind/$name（ns=$ns）刪除後狀態查詢失敗 → 無法確認已清除"; FAILED=$((FAILED+1))
  fi
}

# ============ 模組：metallb ============
# 與 install_metallb.sh 建立的資源一一對應（均在 metallb-system）：
#   MetalLB metallb / IPAddressPool maas-pool / L2Advertisement maas-advertisement
# 刪除順序：依賴者先刪（L2Advertisement → IPAddressPool → MetalLB CR）

# metallb_component_pods —— 計算「MetalLB CR 產生的工作負載」數量（controller / speaker）
#   刻意排除 operator 本身（pod/metallb-operator-*）：它們由 Subscription 安裝、
#   不隨 MetalLB CR 刪除，若一起計數會永遠不歸零 → 等待迴圈必定等滿上限並永久誤報 WARN。
#   rc=0 且輸出數量；查詢失敗（API 暫時性錯誤）→ rc=1（無法判定，由呼叫端決定如何呈現）
metallb_component_pods() {
  local out rc
  out="$(ocq metallb-system get pods -o name)"; rc=$?
  [ "$rc" -eq 0 ] || return 1
  printf '%s\n' "$out" | grep -v 'pod/metallb-operator-' | grep -c . || true
  return 0
}

# cleanup_metallb
# 目的：刪除 MetalLB CR / IPAddressPool / L2Advertisement，並等待工作負載回收。
# 參數：無。
# 依賴：safe_delete / verify_gone / metallb_component_pods。
# 副作用：刪除本專案管理的 MetalLB 資源；operator 本身保留。
cleanup_metallb() {
  step "模組 metallb：刪除 install_metallb.sh 建立的資源"
  safe_delete l2advertisement maas-advertisement metallb-system
  safe_delete ipaddresspool maas-pool metallb-system
  safe_delete metallb metallb metallb-system

  step "模組 metallb：驗證環境已清乾淨"
  verify_gone l2advertisement maas-advertisement metallb-system
  verify_gone ipaddresspool maas-pool metallb-system
  verify_gone metallb metallb metallb-system

  # 間接產物：operator 依 MetalLB CR 部署的 controller/speaker（隨 CR 刪除由 operator 回收）
  # ⚠️ 計數必須排除 operator 本身（metallb-operator-controller-manager / -webhook-server）：
  #    它們由 Subscription 安裝，不隨 MetalLB CR 刪除，數量永遠不會歸零
  #    → 若用「metallb-system 內所有 pods」判斷，會變成「等滿 60 秒」＋永久假 WARN。
  if [ "$DRY_RUN" = false ]; then
    local i=0 remaining="" unknown=false
    while [ "$i" -lt 60 ]; do
      remaining="$(metallb_component_pods)" || { unknown=true; break; }
      [ "$remaining" -eq 0 ] && break
      sleep 5; i=$((i+5))
      info "等待 MetalLB 工作負載（controller / speaker）回收中…（已等待 ${i}s／上限 60s，剩 ${remaining} 個）"
    done
    if [ "$unknown" = true ]; then
      warn "metallb-system pod 清單查詢失敗 → 無法確認 MetalLB 工作負載是否已回收"
    elif [ "${remaining:-0}" -gt 0 ]; then
      warn "metallb-system 仍有 ${remaining} 個 MetalLB 工作負載未回收（operator 回收中，稍後重查或人工確認）"
    else
      pass "MetalLB 工作負載（controller / speaker）已回收（operator 本身保留屬正常）"
    fi
  fi
}

# ============ 模組：gateway（含「還原既有資源」機制）============
# install_gateway.sh 對既有資源做了三處「修改」（非新建），cleanup 需還原而非刪除：
#   a. Service 註解（install Step 2）→ 以「註解值 == authorino-server-cert」判斷歸屬後移除
#   b. Authorino TLS patch（install Step 3）→ 以「certSecretRef == authorino-server-cert」判斷後還原
#   c. Authorino Deployment 的 CA bundle env（install Step 3b）→ 以 modified-by annotation
#      或「env 值 == 本專案寫入的 bundle 路徑」判斷歸屬後移除
# 其餘新建資源以 safe_delete（管理 label 驗證）刪除。

# 還原 Authorino CR 的 TLS patch（install Step 3 的逆向操作）
#   歸屬判斷：modified-by annotation（顯式宣告）「或」certSecretRef 特徵（兜底：
#   該 Secret 名為本專案引入；即使 operator prune 掉我們的 annotation 仍可還原）
#   ⚠️ 還原目標是 operator 的預設值 listener.tls={enabled:false}，不是「刪掉 tls」
#      （CRD 把 listener.tls 列為必填，刪掉會被 API server 拒絕；詳見函式內說明）
restore_authorino_tls() {
  local auth_name modified ref rc
  # 讀取一律走 ocq（重試）；rc=2 = API 暫時性失敗 → 不宣稱「非本專案配置」，直接 FAIL
  # 用 `-o name` 取名稱（不用 jsonpath {.items[0]...}：清單為空時 jsonpath 會直接報錯洗版面）
  auth_name="$(ocq kuadrant-system get authorino -o name)"; rc=$?
  if [ "$rc" -eq 2 ]; then
    fail "Authorino CR 狀態查詢失敗（API 暫時性錯誤）→ 無法判定，未做任何還原"
    FAILED=$((FAILED+1)); return 1
  fi
  auth_name="${auth_name%%$'\n'*}"   # 多筆時取第一筆
  auth_name="${auth_name##*/}"       # authorino.operator.authorino.kuadrant.io/x → x
  if [ -z "$auth_name" ]; then
    pass "Authorino CR 不存在（無需還原 TLS）"
    return 0
  fi
  modified="$(ocq kuadrant-system get authorino "$auth_name" \
       -o jsonpath='{.metadata.annotations.governance\.modelops/modified-by}')"; rc=$?
  if [ "$rc" -eq 2 ]; then
    fail "Authorino 標記查詢失敗（API 暫時性錯誤）→ 無法判定歸屬，未做任何還原"
    FAILED=$((FAILED+1)); return 1
  fi
  ref="$(ocq kuadrant-system get authorino "$auth_name" \
        -o jsonpath='{.spec.listener.tls.certSecretRef.name}')"
  if [ "$modified" != "$MODIFIED_BY_VAL" ] && [ "$ref" != "authorino-server-cert" ]; then
    info "Authorino TLS 非本專案配置（modified-by=${modified:-無}, certSecretRef=${ref:-無}）→ 不動"
    return 0
  fi
  if [ "$DRY_RUN" = true ]; then
    info "[dry-run] 將還原：Authorino TLS（tls.enabled=false、移除 certSecretRef）＋移除 modified-by 標記"
    return 0
  fi
  # ⚠️ 不可用 `"tls": null` 還原：merge patch 的 null 語意是「刪除該 key」，但
  #    Authorino CRD（authorinos.operator.authorino.kuadrant.io）schema 把
  #    spec.listener.tls 列為必填（required: ["tls"]），而 operator 建立 CR 時就會填入
  #    listener: {ports: {}, tls: {enabled: false}}。刪掉 tls 會留下 listener: {ports: {}}
  #    → API server 直接拒絕（實測錯誤）：
  #      The Authorino "authorino" is invalid: spec.listener.tls: Required value
  #    正確的還原是「還原成 operator 的預設值 {enabled: false}」（順帶移除我們的 certSecretRef）。
  #    前提：install_gateway.sh Step 3 保證不覆蓋他人自帶的憑證（見該處防呆），
  #          因此這裡還原成預設值即等同於「還原成原狀」。
  run oc patch "authorino/$auth_name" -n kuadrant-system --type=merge \
      -p '{"metadata":{"annotations":{"governance.modelops/modified-by":null}},"spec":{"listener":{"tls":{"enabled":false}}}}' \
    || { fail "還原 Authorino TLS 失敗"; FAILED=$((FAILED+1)); return 1; }
  pass "Authorino TLS listener 已還原（tls.enabled=false、certSecretRef 已移除、modified-by 標記已移除）"
}

# 還原 Authorino Service 的憑證註解（install Step 2 的逆向操作）
#   結果存 SVC_ANNOT_RESTORED：true=我們的註解已還原 → 後續可因果刪除 Secret
SVC_ANNOT_RESTORED=false
restore_service_annotation() {
  SVC_ANNOT_RESTORED=false
  local modified val rc st
  k_state svc authorino-authorino-authorization kuadrant-system; st=$?
  if [ "$st" -eq 1 ]; then
    pass "Service authorino-authorino-authorization 不存在（無需還原註解）"
    return 0
  fi
  if [ "$st" -eq 2 ]; then
    fail "Service 狀態查詢失敗（API 暫時性錯誤）→ 無法判定，未做任何還原"
    FAILED=$((FAILED+1)); return 1
  fi
  modified="$(ocq kuadrant-system get svc authorino-authorino-authorization \
       -o jsonpath='{.metadata.annotations.governance\.modelops/modified-by}')"; rc=$?
  if [ "$rc" -eq 2 ]; then
    fail "Service 標記查詢失敗（API 暫時性錯誤）→ 無法判定歸屬，未做任何還原"
    FAILED=$((FAILED+1)); return 1
  fi
  val="$(ocq kuadrant-system get svc authorino-authorino-authorization \
        -o jsonpath='{.metadata.annotations.service\.beta\.openshift\.io/serving-cert-secret-name}')"
  if [ "$modified" != "$MODIFIED_BY_VAL" ] && [ "$val" != "authorino-server-cert" ]; then
    info "Service 註解非本專案配置（modified-by=${modified:-無}, 值=${val:-無}）→ 不動"
    return 0
  fi
  if [ "$DRY_RUN" = true ]; then
    info "[dry-run] 將還原：移除 Service 註解（serving-cert-secret-name + modified-by 標記）"
    return 0
  fi
  run oc annotate svc authorino-authorino-authorization -n kuadrant-system \
      service.beta.openshift.io/serving-cert-secret-name- governance.modelops/modified-by- \
    || { fail "移除 Service 註解失敗"; FAILED=$((FAILED+1)); return 1; }
  pass "Service 註解已移除（還原：serving-cert-secret-name + modified-by 標記）"
  SVC_ANNOT_RESTORED=true
}

# verify_authorino_tls_restored
# 目的：確認 Authorino TLS 已還原（無 certSecretRef 與 modified-by）。
# 參數：無。
# 依賴：ocq、FAILED。
verify_authorino_tls_restored() {
  [ "$DRY_RUN" = true ] && return 0
  local auth_name modified ref rc
  # 用 `-o name` 取名稱（不用 jsonpath {.items[0]...}：清單為空時 jsonpath 會直接報錯洗版面）
  auth_name="$(ocq kuadrant-system get authorino -o name)"; rc=$?
  if [ "$rc" -eq 2 ]; then
    fail "驗證失敗：Authorino CR 狀態查詢失敗（API 暫時性錯誤）→ 無法確認已還原"
    FAILED=$((FAILED+1)); return 1
  fi
  auth_name="${auth_name%%$'\n'*}"   # 多筆時取第一筆
  auth_name="${auth_name##*/}"
  if [ -z "$auth_name" ]; then
    pass "Authorino CR 已不存在（無 TLS 殘留）"; return 0
  fi
  modified="$(ocq kuadrant-system get authorino "$auth_name" \
       -o jsonpath='{.metadata.annotations.governance\.modelops/modified-by}')"; rc=$?
  if [ "$rc" -eq 2 ]; then
    fail "驗證失敗：Authorino 標記查詢失敗（API 暫時性錯誤）→ 無法確認已還原"
    FAILED=$((FAILED+1)); return 1
  fi
  ref="$(ocq kuadrant-system get authorino "$auth_name" \
        -o jsonpath='{.spec.listener.tls.certSecretRef.name}')"; rc=$?
  if [ "$rc" -eq 2 ]; then
    fail "驗證失敗：Authorino TLS 欄位查詢失敗（API 暫時性錯誤）→ 無法確認已還原"
    FAILED=$((FAILED+1)); return 1
  fi
  if [ "$ref" = "authorino-server-cert" ] || [ "$modified" = "$MODIFIED_BY_VAL" ]; then
    fail "驗證失敗：Authorino TLS 標記未完全還原（modified-by=${modified:-無}, certSecretRef=${ref:-無}）"
    FAILED=$((FAILED+1))
  else
    pass "Authorino TLS 已還原（certSecretRef=${ref:-無}，無 modified-by 標記）"
  fi
}

# verify_svc_annotation_restored
# 目的：確認 Authorino Service 的 serving-cert 註解與 modified-by 已移除。
# 參數：無。
# 依賴：k_state、ocq、FAILED。
verify_svc_annotation_restored() {
  [ "$DRY_RUN" = true ] && return 0
  local modified val rc st
  k_state svc authorino-authorino-authorization kuadrant-system; st=$?
  if [ "$st" -eq 1 ]; then
    pass "Service 已不存在（無註解殘留）"; return 0
  fi
  if [ "$st" -eq 2 ]; then
    fail "驗證失敗：Service 狀態查詢失敗（API 暫時性錯誤）→ 無法確認已還原"
    FAILED=$((FAILED+1)); return 1
  fi
  modified="$(ocq kuadrant-system get svc authorino-authorino-authorization \
       -o jsonpath='{.metadata.annotations.governance\.modelops/modified-by}')"; rc=$?
  if [ "$rc" -eq 2 ]; then
    fail "驗證失敗：Service 標記查詢失敗（API 暫時性錯誤）→ 無法確認已還原"
    FAILED=$((FAILED+1)); return 1
  fi
  val="$(ocq kuadrant-system get svc authorino-authorino-authorization \
        -o jsonpath='{.metadata.annotations.service\.beta\.openshift\.io/serving-cert-secret-name}')"; rc=$?
  if [ "$rc" -eq 2 ]; then
    fail "驗證失敗：Service 註解查詢失敗（API 暫時性錯誤）→ 無法確認已還原"
    FAILED=$((FAILED+1)); return 1
  fi
  if [ "$val" = "authorino-server-cert" ] || [ "$modified" = "$MODIFIED_BY_VAL" ]; then
    fail "驗證失敗：Service 註解標記未完全還原（modified-by=${modified:-無}, 值=${val:-無}）"
    FAILED=$((FAILED+1))
  else
    pass "Service 註解已還原（值=${val:-無}，無 modified-by 標記）"
  fi
}

# 還原 Authorino Deployment 的 CA bundle env（install Step 3b 的逆向操作）
#   背景：啟用 Authorino TLS listener 後，install 以 `oc set env` 設定
#         SSL_CERT_FILE / REQUESTS_CA_BUNDLE 指向 OpenShift service-ca bundle
#         （MaaS guide 4.2）。Deployment 由 authorino-operator 管理，非本專案資源
#         → 只移除這兩個 env 與標記，不刪 Deployment、不動其他欄位。
#   歸屬判斷（與 a、b 同構）：modified-by annotation 顯式宣告
#         「或」env 值 == 本專案寫入的 bundle 路徑（兜底）
AUTHORINO_CA_BUNDLE="/etc/ssl/certs/openshift-service-ca/service-ca-bundle.crt"

# authorino_deploy_name
# 目的：找出 kuadrant-system 內第一個 Authorino Deployment 名稱。
# 參數：無。
# 輸出：stdout 名稱；找不到則空字串。
# 依賴：ocq、sed、grep、head。
authorino_deploy_name() {
  ocq kuadrant-system get deploy -o name 2>/dev/null | sed 's|.*/||' | grep -E '^authorino' | head -1
}

# authorino_env_val <deploy> <ENV_NAME> —— 取 Deployment 第一個容器的 env 值
# 參數：$1 = Deployment 名稱；$2 = env 名稱。
# 輸出：stdout env 值；找不到則空字串。
# 依賴：ocq、awk。
authorino_env_val() {
  ocq kuadrant-system get "deploy/$1" \
    -o jsonpath='{range .spec.template.spec.containers[0].env[*]}{.name}={.value}{"\n"}{end}' 2>/dev/null \
    | awk -F= -v k="$2" '$1==k {sub(/^[^=]*=/,""); print; exit}'
}

# restore_authorino_ca_env
# 目的：移除 install_gateway 加在 Authorino Deployment 的 CA bundle env 與標記。
# 參數：無。
# 依賴：authorino_deploy_name / authorino_env_val、ocq、run。
# 注意：只移除 SSL_CERT_FILE / REQUESTS_CA_BUNDLE，不刪 Deployment。
restore_authorino_ca_env() {
  local dep modified val rc
  dep="$(authorino_deploy_name)"
  if [ -z "$dep" ]; then
    pass "Authorino Deployment 不存在（無需還原 CA bundle env）"
    return 0
  fi
  modified="$(ocq kuadrant-system get "deploy/$dep" \
       -o jsonpath='{.metadata.annotations.governance\.modelops/modified-by}')"; rc=$?
  if [ "$rc" -eq 2 ]; then
    fail "Authorino Deployment 標記查詢失敗（API 暫時性錯誤）→ 無法判定歸屬，未做任何還原"
    FAILED=$((FAILED+1)); return 1
  fi
  val="$(authorino_env_val "$dep" SSL_CERT_FILE)"
  if [ "$modified" != "$MODIFIED_BY_VAL" ] && [ "$val" != "$AUTHORINO_CA_BUNDLE" ]; then
    info "Authorino CA bundle env 非本專案配置（modified-by=${modified:-無}, SSL_CERT_FILE=${val:-無}）→ 不動"
    return 0
  fi
  if [ "$DRY_RUN" = true ]; then
    info "[dry-run] 將還原：移除 Authorino Deployment 的 SSL_CERT_FILE / REQUESTS_CA_BUNDLE 與 modified-by 標記"
    return 0
  fi
  run oc set env "deploy/$dep" -n kuadrant-system SSL_CERT_FILE- REQUESTS_CA_BUNDLE- \
    || { fail "移除 Authorino CA bundle env 失敗"; FAILED=$((FAILED+1)); return 1; }
  run oc annotate "deploy/$dep" -n kuadrant-system "${MODIFIED_BY_KEY}-" >/dev/null 2>&1 || true
  pass "Authorino CA bundle env 已移除（SSL_CERT_FILE / REQUESTS_CA_BUNDLE、modified-by 標記）"
}

# verify_authorino_ca_env_restored
# 目的：確認 Authorino CA bundle env 與 modified-by 標記已移除。
# 參數：無。
# 依賴：authorino_deploy_name / authorino_env_val、ocq、FAILED。
verify_authorino_ca_env_restored() {
  [ "$DRY_RUN" = true ] && return 0
  local dep modified val1 val2
  dep="$(authorino_deploy_name)"
  if [ -z "$dep" ]; then
    pass "Authorino Deployment 已不存在（無 CA bundle env 殘留）"; return 0
  fi
  modified="$(ocq kuadrant-system get "deploy/$dep" \
       -o jsonpath='{.metadata.annotations.governance\.modelops/modified-by}')"
  val1="$(authorino_env_val "$dep" SSL_CERT_FILE)"
  val2="$(authorino_env_val "$dep" REQUESTS_CA_BUNDLE)"
  if [ "$val1" = "$AUTHORINO_CA_BUNDLE" ] || [ "$val2" = "$AUTHORINO_CA_BUNDLE" ] \
     || [ "$modified" = "$MODIFIED_BY_VAL" ]; then
    fail "驗證失敗：Authorino CA bundle env 未完全還原（SSL_CERT_FILE=${val1:-無}, REQUESTS_CA_BUNDLE=${val2:-無}, modified-by=${modified:-無}）"
    FAILED=$((FAILED+1))
  else
    pass "Authorino CA bundle env 已還原（無本專案 env、無 modified-by 標記）"
  fi
}

# cleanup_gateway
# 目的：刪除 Gateway/Route/Kuadrant 等新建資源，並還原 Authorino 三處 patch。
# 參數：無。
# 依賴：safe_delete / verify_gone / delete_indirect / restore_* / verify_*。
# 副作用：刪除 kuadrant-system；Authorino Secret 僅在註解確為本專案時刪除。
cleanup_gateway() {
  step "模組 gateway：刪除/還原 install_gateway.sh 建立與修改的資源"
  # --- 刪除順序 = 依賴逆序 ---
  # Route 指向 Gateway 產生的 Service → 先刪 Route，再刪 Gateway（否則會留下孤兒 Route，
  # 讓 https://maas.<domain> 繼續回 Router 的預設 503 頁）
  safe_delete route maas-default-gateway-https openshift-ingress
  safe_delete gateway maas-default-gateway openshift-ingress
  safe_delete configmap maas-gateway-options openshift-ingress
  # GatewayClass（cluster-scoped）：僅當帶管理 label = 本專案新建。
  # install 已修為「已存在即沿用」，平台自帶的 openshift-default 不會帶 label → 此處自動保護
  safe_delete gatewayclass openshift-default ""
  # 還原三處「既有資源的修改」（歸屬由配置特徵判斷，非本專案的配置不動）
  #   a. Authorino CR 的 TLS listener   b. Authorino Service 的憑證註解
  #   c. Authorino Deployment 的 CA bundle env（install Step 3b）
  restore_authorino_tls
  restore_service_annotation
  restore_authorino_ca_env
  # Secret authorino-server-cert（間接產物：我們的註解觸發簽發）——
  # 僅當註解確為本專案所加（已還原）才刪，避免誤刪使用者自行配置的憑證
  if [ "$SVC_ANNOT_RESTORED" = true ]; then
    delete_indirect secret authorino-server-cert kuadrant-system
  else
    info "Service 註解非本專案配置 → Secret authorino-server-cert 不處理（避免誤刪使用者憑證）"
  fi
  # Kuadrant CR（rhcl-operator 會隨之拆除其部署的元件）
  safe_delete kuadrant kuadrant kuadrant-system 120
  # Namespace kuadrant-system（本專案建立）
  # ⚠️ 刪除會連帶清除其中 operator 部署的元件（Authorino 等）——Kuadrant 栈整體拆除的預期行為
  safe_delete namespace kuadrant-system "" 120
  # UWM ConfigMap（僅當帶管理 label = 本專案新建；既有的 cluster-monitoring-config 自動保護）
  safe_delete configmap cluster-monitoring-config openshift-monitoring

  step "模組 gateway：驗證環境已清乾淨"
  verify_gone route maas-default-gateway-https openshift-ingress
  verify_gone gateway maas-default-gateway openshift-ingress
  verify_gone configmap maas-gateway-options openshift-ingress
  verify_gone gatewayclass openshift-default ""
  verify_gone kuadrant kuadrant kuadrant-system
  verify_gone namespace kuadrant-system ""
  verify_gone configmap cluster-monitoring-config openshift-monitoring
  verify_authorino_tls_restored
  verify_svc_annotation_restored
  verify_authorino_ca_env_restored
  # 間接產物：UWM pods 由 cluster-monitoring-operator 回收（輕量確認）
  if [ "$DRY_RUN" = false ]; then
    if oc get pods -n openshift-user-workload-monitoring --no-headers 2>/dev/null | grep -q .; then
      warn "openshift-user-workload-monitoring 仍有 pods（operator 回收中，稍後重查）"
    else
      pass "UWM 工作負載已回收（openshift-user-workload-monitoring 無 pods）"
    fi
  fi
}

# ============ 模組：maas（PostgreSQL 前置 + RHOAI MaaS 開關還原）============
# install_maas.sh 的資源分三類：
#   a. 本專案新建（01-postgresql 的 Namespace / 3 Secrets / PVC / Service / Deployment
#      ＋ 02-rhoai 的 HardwareProfile gpu）→ 帶 managed-by label，以 safe_delete 刪除
#   b. 對既有 RHOAI 配置的「欄位覆蓋」（DSC / OdhDashboardConfig）→ 不刪資源，
#      依 modified-by annotation（或欄位值特徵）還原「與 MaaS 直接相關的開關」
#   c. DSCInitialization → 完全不動（未標記，且與 MaaS 資源回收無關）
#
# ⚠️ 為何「先還原 DSC 的 MaaS 開關」是刪除流程的前置條件：
#   aigateway.modelsAsAService=Managed 會讓 rhods-operator 持續維護
#   redhat-ai-gateway-infra（ns 帶 opendatahub.io/generated-namespace=true）與其中的
#   maas-api 等工作負載。若未先還原為 Removed 就直接刪 ns，operator 會立刻重建
#   → 清理永遠不乾淨，且重建後的 maas-api 會連不上已被刪除的 PostgreSQL。
MAAS_NS_ODS="redhat-ods-applications"
MAAS_NS_GATEWAY="redhat-ai-gateway-infra"

# maas_gateway_workloads —— redhat-ai-gateway-infra 內的工作負載數量（operator 依 DSC 部署）
#   rc=0 且輸出數量；rc=1 無法判定（API 暫時性失敗）
maas_gateway_workloads() {
  local st out rc
  k_state namespace "$MAAS_NS_GATEWAY" ""; st=$?
  [ "$st" -eq 1 ] && { printf '0\n'; return 0; }   # ns 不存在 → 視為已無工作負載
  [ "$st" -eq 2 ] && return 1
  out="$(ocq "$MAAS_NS_GATEWAY" get pods -o name)"; rc=$?
  [ "$rc" -eq 0 ] || return 1
  printf '%s\n' "$out" | grep -c . || true
  return 0
}

# 還原 install_maas 對 RHOAI 配置的「MaaS 相關開關」
#   歸屬判斷（與 gateway 模組同構）：modified-by annotation 顯式宣告「或」欄位值特徵兜底
#     - DSC：spec.components.aigateway.modelsAsAService.managementState == Managed
#     - OdhDashboardConfig：spec.dashboardConfig.modelAsService / externalModels == true
#   還原值採 RHOAI 3.5／3.6 預設（MaaS 為選配功能，預設關閉）：
#     aigateway 本身仍為 Managed，只是 modelsAsAService 回到 Removed（關閉 MaaS）
#   其餘被 install 以「整份清單 merge」覆蓋的欄位（DSC 其他組件、Dashboard 的 genAiStudio /
#   disable* 等）原值未記錄、亦不影響 MaaS 資源回收 → 不還原（見 cleanup_maas 的 WARN）。
restore_maas_switches() {
  local modified val dma dex rc
  # ---- DSC（cluster-scoped）：關閉 MaaS ----
  modified="$(ocq "" get dsc default-dsc \
       -o jsonpath='{.metadata.annotations.governance\.modelops/modified-by}')"; rc=$?
  if [ "$rc" -eq 2 ]; then
    fail "DSC 標記查詢失敗（API 暫時性錯誤）→ 無法判定歸屬，未做任何還原"
    FAILED=$((FAILED+1)); return 1
  fi
  val="$(ocq "" get dsc default-dsc \
       -o jsonpath='{.spec.components.aigateway.modelsAsAService.managementState}')"
  if [ "$modified" != "$MODIFIED_BY_VAL" ] && [ "$val" != "Managed" ]; then
    info "DSC aigateway.modelsAsAService 非本專案配置（modified-by=${modified:-無}, 值=${val:-未設定}）→ 不動"
  elif [ "$DRY_RUN" = true ]; then
    info "[dry-run] 將還原：DSC aigateway.modelsAsAService=${val:-未設定} → Removed，並移除 modified-by 標記"
  else
    run oc_ns "" patch dsc default-dsc --type=merge \
        -p '{"metadata":{"annotations":{"governance.modelops/modified-by":null}},"spec":{"components":{"aigateway":{"modelsAsAService":{"managementState":"Removed"}}}}}' \
      || { fail "還原 DSC MaaS 開關失敗"; FAILED=$((FAILED+1)); return 1; }
    pass "DSC aigateway.modelsAsAService 已還原為 Removed（MaaS 關閉，aigateway 本身仍為 Managed）"
  fi

  # ---- OdhDashboardConfig：關閉 MaaS 相關 Dashboard 開關 ----
  modified="$(ocq "$MAAS_NS_ODS" get odhdashboardconfig odh-dashboard-config \
       -o jsonpath='{.metadata.annotations.governance\.modelops/modified-by}')"; rc=$?
  if [ "$rc" -eq 2 ]; then
    fail "OdhDashboardConfig 標記查詢失敗（API 暫時性錯誤）→ 無法判定歸屬，未做任何還原"
    FAILED=$((FAILED+1)); return 1
  fi
  dma="$(ocq "$MAAS_NS_ODS" get odhdashboardconfig odh-dashboard-config \
       -o jsonpath='{.spec.dashboardConfig.modelAsService}')"
  dex="$(ocq "$MAAS_NS_ODS" get odhdashboardconfig odh-dashboard-config \
       -o jsonpath='{.spec.dashboardConfig.externalModels}')"
  if [ "$modified" != "$MODIFIED_BY_VAL" ] && [ "$dma" != "true" ] && [ "$dex" != "true" ]; then
    info "OdhDashboardConfig MaaS 開關非本專案配置（modified-by=${modified:-無}, modelAsService=${dma:-無}, externalModels=${dex:-無}）→ 不動"
    return 0
  fi
  if [ "$DRY_RUN" = true ]; then
    info "[dry-run] 將還原：OdhDashboardConfig modelAsService / externalModels → false，並移除 modified-by 標記"
    return 0
  fi
  run oc_ns "$MAAS_NS_ODS" patch odhdashboardconfig odh-dashboard-config --type=merge \
      -p '{"metadata":{"annotations":{"governance.modelops/modified-by":null}},"spec":{"dashboardConfig":{"modelAsService":false,"externalModels":false}}}' \
    || { fail "還原 OdhDashboardConfig MaaS 開關失敗"; FAILED=$((FAILED+1)); return 1; }
  pass "OdhDashboardConfig modelAsService / externalModels 已還原為 false"
}

# cleanup_maas
# 目的：先還原 DSC/Dashboard 的 MaaS 開關，再刪除 PostgreSQL 與相關資源。
# 參數：無。
# 依賴：restore_maas_switches / maas_gateway_workloads / safe_delete / verify_*。
# 注意：先關 MaaS 開關，避免 operator 重建 redhat-ai-gateway-infra。
cleanup_maas() {
  local i n unknown

  step "模組 maas：還原 RHOAI MaaS 開關（讓 operator 回收 MaaS API）"
  restore_maas_switches

  # operator 需要時間回收 redhat-ai-gateway-infra 內的工作負載；等它歸零再刪 ns
  if [ "$DRY_RUN" = false ]; then
    i=0; n=""; unknown=false
    while [ "$i" -lt 180 ]; do
      n="$(maas_gateway_workloads)" || { unknown=true; break; }
      [ "$n" -eq 0 ] && break
      sleep 5; i=$((i+5))
      info "等待 MaaS API 工作負載回收中…（已等待 ${i}s／上限 180s，剩 ${n} 個 pod）"
    done
    if [ "$unknown" = true ]; then
      warn "$MAAS_NS_GATEWAY pod 清單查詢失敗 → 無法確認 MaaS 工作負載是否已回收"
    elif [ "${n:-0}" -gt 0 ]; then
      warn "$MAAS_NS_GATEWAY 仍有 ${n} 個工作負載未回收（operator 回收中；稍後重查或人工確認）"
    else
      pass "MaaS API 工作負載已回收（$MAAS_NS_GATEWAY 無 pods）"
    fi
  fi

  step "模組 maas：刪除 install_maas.sh 建立的資源"
  warn "PVC postgres-data 內含 MaaS 的 API Key／資料，刪除後不可回復"
  # 刪除順序 = 依賴逆序：HardwareProfile / Deployment → Service → Secrets → PVC → Namespace
  safe_delete hardwareprofile gpu "$MAAS_NS_ODS"
  safe_delete deployment postgres "$MAAS_NS_ODS"
  safe_delete service postgres "$MAAS_NS_ODS"
  safe_delete secret postgres-creds "$MAAS_NS_ODS"
  safe_delete secret maas-db-config "$MAAS_NS_ODS"
  safe_delete secret maas-db-config "$MAAS_NS_GATEWAY"
  safe_delete pvc postgres-data "$MAAS_NS_ODS" 120
  safe_delete namespace "$MAAS_NS_GATEWAY" "" 120

  step "模組 maas：驗證環境已清乾淨"
  verify_gone hardwareprofile gpu "$MAAS_NS_ODS"
  verify_gone deployment postgres "$MAAS_NS_ODS"
  verify_gone service postgres "$MAAS_NS_ODS"
  verify_gone secret postgres-creds "$MAAS_NS_ODS"
  verify_gone secret maas-db-config "$MAAS_NS_ODS"
  verify_gone pvc postgres-data "$MAAS_NS_ODS"
  verify_gone namespace "$MAAS_NS_GATEWAY" ""
  verify_maas_switches_restored

  # 間接產物：MaaS API 工作負載由 rhods-operator 依 DSC 開關回收（輕量確認）
  if [ "$DRY_RUN" = false ]; then
    n=""; unknown=false
    n="$(maas_gateway_workloads)" || unknown=true
    if [ "$unknown" = true ]; then
      warn "$MAAS_NS_GATEWAY pod 清單查詢失敗 → 無法確認 MaaS 工作負載是否已回收"
    elif [ "${n:-0}" -gt 0 ]; then
      warn "$MAAS_NS_GATEWAY 仍有 ${n} 個 MaaS 工作負載（operator 回收中，稍後重查）"
    else
      pass "MaaS 工作負載已回收（無殘留 pods）"
    fi
  fi

  # 未還原項（刻意為之，非失敗）
  info "以下 RHOAI 配置由 install_maas.sh「整份清單 merge」覆蓋、原值未記錄，本腳本不還原："
  info "  - DSC 其他組件開關（aipipelines / dashboard / ogx / kserve / llamastackoperator …）"
  info "  - OdhDashboardConfig 的 genAiStudio / disable* / notebookController 等"
  info "  - DSCInitialization（完全未標記、未還原）"
  info "  如需回到特定組態，請以 git 內的 manifest 人工比對後手動調整。"
}

# verify_maas_switches_restored
# 目的：確認 DSC aigateway 與 Dashboard 的 MaaS 開關已還原。
# 參數：無。
# 依賴：ocq、FAILED。
verify_maas_switches_restored() {
  [ "$DRY_RUN" = true ] && return 0
  local val dm modified rc
  # ---- DSC ----
  val="$(ocq "" get dsc default-dsc \
       -o jsonpath='{.spec.components.aigateway.modelsAsAService.managementState}')"; rc=$?
  if [ "$rc" -eq 2 ]; then
    fail "驗證失敗：DSC 狀態查詢失敗（API 暫時性錯誤）→ 無法確認 MaaS 開關已還原"
    FAILED=$((FAILED+1)); return 1
  fi
  modified="$(ocq "" get dsc default-dsc \
       -o jsonpath='{.metadata.annotations.governance\.modelops/modified-by}')"
  if [ "$val" = "Managed" ] || [ "$modified" = "$MODIFIED_BY_VAL" ]; then
    fail "驗證失敗：DSC MaaS 開關未還原（aigateway.modelsAsAService=${val:-未設定}, modified-by=${modified:-無}）→ operator 會重建 MaaS 元件"
    FAILED=$((FAILED+1))
  else
    pass "DSC MaaS 開關已還原（aigateway.modelsAsAService=${val:-未設定}，無 modified-by 標記）"
  fi
  # ---- OdhDashboardConfig ----
  dm="$(ocq "$MAAS_NS_ODS" get odhdashboardconfig odh-dashboard-config \
       -o jsonpath='{.spec.dashboardConfig.modelAsService}')"; rc=$?
  if [ "$rc" -eq 2 ]; then
    fail "驗證失敗：OdhDashboardConfig 狀態查詢失敗（API 暫時性錯誤）→ 無法確認開關已還原"
    FAILED=$((FAILED+1)); return 1
  fi
  modified="$(ocq "$MAAS_NS_ODS" get odhdashboardconfig odh-dashboard-config \
       -o jsonpath='{.metadata.annotations.governance\.modelops/modified-by}')"
  if [ "$dm" = "true" ] || [ "$modified" = "$MODIFIED_BY_VAL" ]; then
    fail "驗證失敗：OdhDashboardConfig MaaS 開關未還原（modelAsService=${dm:-未設定}, modified-by=${modified:-無}）"
    FAILED=$((FAILED+1))
  else
    pass "OdhDashboardConfig MaaS 開關已還原（modelAsService=${dm:-未設定}，無 modified-by 標記）"
  fi
}

# ============ optional 模組（platform-config/module/00-03）============
# 共同原則：
#   1. 只刪「本專案建立且有 managed-by 標籤」的資源（safe_delete 會檢查）
#   2. operator 產生的工作負載「不直接刪」，先刪 CR 再等 operator 回收（與 kuadrant 同構）
#   3. 屬於 RHOAI 平台的命名空間（如 redhat-ods-applications、rhoai-model-registries）一律不刪

# wait_kind_gone <kind> <name> <ns> [逾時秒=120] —— 等 operator 回收，避免與它搶刪同一個資源
wait_kind_gone() {
  local kind="$1" name="$2" ns="$3" timeout="${4:-120}" i=0 st
  if [ "$DRY_RUN" = true ]; then info "[dry-run] 略過等待：$kind/$name 消失"; return 0; fi
  info "等待 $kind/$name 由 operator 回收（上限 ${timeout}s）…"
  while [ "$i" -lt "$timeout" ]; do
    k_state "$kind" "$name" "$ns"; st=$?
    if [ "$st" -eq 1 ]; then pass "$kind/$name 已由 operator 回收"; return 0; fi
    sleep 5; i=$((i+5))
    [ $((i % 15)) -eq 0 ] && info "  …已等待 ${i}s／${timeout}s（$kind/$name 仍在）"
  done
  warn "$kind/$name 在 ${timeout}s 內未消失（繼續後續清理，最終以命名空間刪除為準）"
  return 1
}

# warn_component_gone <dsc 元件> <CR 說明>
#   症狀：先關掉 DSC 元件、再刪它的 CR → finalizer 沒人處理，CR 卡在 Terminating。
#   這是「順序反了」的典型後果；正確順序是「先刪 CR（operator 還在）→ 最後才釋放 DSC 開關」。
warn_component_gone() {
  local comp="$1" what="$2" cur
  cur="$(ocq "" get dsc default-dsc -o jsonpath="{.spec.components.$comp.managementState}" 2>/dev/null)" || return 0
  [ "$cur" = "Removed" ] || return 0
  warn "DSC 的 $comp 目前是 Removed → $what 的 finalizer 可能沒人處理，刪除會卡到逾時"
  info "建議先開回元件（等 operator 回來收尾）：oc patch dsc default-dsc --type=merge -p '{\"spec\":{\"components\":{\"$comp\":{\"managementState\":\"Managed\"}}}}'"
  info "或直接移除 finalizer（快，但 operator 建立的殘留資源要另外清）：oc patch <kind> <name> -n <ns> --type=merge -p '{\"metadata\":{\"finalizers\":null}}'"
}

# ---- 模組 minio（00）：S3 底座 ----
# cleanup_minio
# 目的：依 Job → Deployment → PVC → Service/Route/Secret → Namespace 順序刪除。
# 參數：無。
# 依賴：safe_delete / verify_gone。
# 注意：先刪 Job，避免 Pod 持有 PVC 造成 terminating。
cleanup_minio() {
  step "模組 minio：刪除 MinIO（S3 底座）"
  # Job → Deployment → PVC → Service/Route/Secret → Namespace
  # 順序理由：Job Pod 會持有 PVC，先刪可避免 PVC 卡在 terminating
  safe_delete job minio-create-bucket minio-dev
  safe_delete deployment minio minio-dev
  safe_delete pvc minio-volume minio-dev 120
  safe_delete service minio-svc minio-dev
  safe_delete route minio minio-dev
  safe_delete secret minio-info minio-dev
  safe_delete namespace minio-dev "" 180

  step "模組 minio：驗證"
  verify_gone namespace minio-dev ""
  verify_gone pvc minio-volume minio-dev
  verify_gone deployment minio minio-dev
  verify_gone secret minio-info minio-dev
}

# ---- 模組 registry（01）：Model Registry + 獨立 PG ----
# cleanup_registry
# 目的：先刪 ModelRegistry CR 讓 operator 回收，再刪 Secret/PG/PVC，最後釋放 DSC。
# 參數：無。
# 依賴：safe_delete / wait_kind_gone / dsc_release_all。
# 注意：保留 rhoai-model-registries（DSC registriesNamespace）。
cleanup_registry() {
  step "模組 registry：刪除 Model Registry CR（讓 operator 回收工作負載）"
  warn_component_gone modelregistry "ModelRegistry CR"
  # 先刪 CR：Deployment/Service/Route/PVC 由 operator 的 ownerReference 回收
  safe_delete modelregistry user-registry rhoai-model-registries 180
  wait_kind_gone deployment user-registry rhoai-model-registries 120

  step "模組 registry：刪除 Model Registry 的密碼 Secret"
  # 這份 Secret 是本專案建的（帶 managed-by），operator 不會回收
  safe_delete secret user-registry-db rhoai-model-registries

  step "模組 registry：刪除獨立 PostgreSQL"
  safe_delete deployment user-registry-db model-registries-db
  safe_delete pvc user-registry-db-metadata model-registries-db 120
  safe_delete service user-registry-db model-registries-db
  safe_delete secret user-registry-db-creds model-registries-db
  safe_delete namespace model-registries-db "" 180

  # ⚠️ rhoai-model-registries 是 DataScienceCluster 的 registriesNamespace，
  #    由 RHOAI operator 管理，且可能容納其他 Model Registry → 一律保留
  info "保留 Namespace rhoai-model-registries（DSC registriesNamespace，屬 RHOAI 平台）"

  step "模組 registry：驗證"
  verify_gone modelregistry user-registry rhoai-model-registries
  verify_gone secret user-registry-db rhoai-model-registries
  verify_gone namespace model-registries-db ""
  verify_gone deployment user-registry-db model-registries-db

  # DSC 開關最後才釋放：先讓 ModelRegistry CR 被 operator 收乾淨，再關組件
  #   （順序若顛倒，operator 先被移除 → CR 卡在 finalizer）
  #   仍有其他模組持有時只減 refcount，不會關閉組件
  step "模組 registry：釋放 DSC 開關（components.modelregistry／components.aiHub）"
  dsc_release_all registry || FAILED=$((FAILED+1))
}

# ---- 模組 mlflow（02）：MLflow CR + S3 憑證 Secret ----
# cleanup_mlflow
# 目的：先刪 MLflow CR，再刪 S3 Secret，最後釋放 DSC mlflowoperator。
# 參數：無。
# 依賴：safe_delete / k_state / dsc_release_all。
# 注意：保留 redhat-ods-applications；PVC 由 operator 管理，殘留時人工確認。
cleanup_mlflow() {
  step "模組 mlflow：刪除 MLflow CR（cluster-scoped）"
  warn_component_gone mlflowoperator "MLflow CR"
  # MLflow CR 不帶 namespace；其 Deployment/PVC/Route 由 operator 依 ownerReference 回收
  safe_delete mlflow mlflow ""
  if [ "$DRY_RUN" = false ]; then
    local i=0
    while [ "$i" -lt 120 ]; do
      k_state deployment mlflow redhat-ods-applications; [ "$?" -eq 1 ] && break
      sleep 5; i=$((i+5))
    done
  fi

  step "模組 mlflow：刪除 S3 憑證 Secret（保留 RHOAI 命名空間）"
  safe_delete secret mlflow-s3-credentials redhat-ods-applications
  info "保留 Namespace redhat-ods-applications（RHOAI 平台命名空間）"

  step "模組 mlflow：驗證"
  verify_gone mlflow mlflow ""
  verify_gone secret mlflow-s3-credentials redhat-ods-applications
  warn "MLflow 的 PVC 由 operator 建立（無 managed-by 標籤）→ 若仍殘留請人工確認：oc get pvc -n redhat-ods-applications | grep mlflow"

  # DSC 開關最後才釋放（先收 CR，再關組件；其他模組仍持有時只減 refcount）
  step "模組 mlflow：釋放 DSC 開關（components.mlflowoperator）"
  dsc_release_all mlflow || FAILED=$((FAILED+1))
}

# ---- 模組 evalhub（03）：EvalHub CR + 獨立 PG ----
# cleanup_evalhub
# 目的：先刪 EvalHub CR 讓 operator 回收，再刪 Secret/PG/PVC，最後釋放 DSC trustyai。
# 參數：無。
# 依賴：safe_delete / wait_kind_gone / dsc_release_all。
cleanup_evalhub() {
  step "模組 evalhub：刪除 EvalHub CR（讓 operator 回收）"
  warn_component_gone trustyai "EvalHub CR"
  safe_delete evalhub evalhub evalhub 180
  wait_kind_gone deployment evalhub evalhub 120

  step "模組 evalhub：刪除資料庫 Secret 與獨立 PostgreSQL"
  safe_delete secret evalhub-db-credentials evalhub
  safe_delete deployment evalhub-postgres evalhub
  safe_delete pvc evalhub-postgres-metadata evalhub 120
  safe_delete service evalhub-postgres evalhub
  safe_delete secret evalhub-postgres-creds evalhub
  safe_delete namespace evalhub "" 180

  step "模組 evalhub：驗證"
  verify_gone evalhub evalhub evalhub
  verify_gone namespace evalhub ""
  verify_gone secret evalhub-db-credentials evalhub
  verify_gone deployment evalhub-postgres evalhub

  # DSC 開關最後才釋放（先收 CR，再關組件；其他模組仍持有時只減 refcount）
  step "模組 evalhub：釋放 DSC 開關（components.trustyai）"
  dsc_release_all evalhub || FAILED=$((FAILED+1))
}

# cleanup_observe
# 目的：先釋放 observe 的 patch（DSCI/Config/Tenant/Limitador），再刪 Redis/LokiStack/MinIO。
# 參數：無。
# 依賴：ps_release_all / safe_delete / verify_gone。
# 注意：刪 LokiStack 會連帶刪除已收集的 usage logs，不可回復。
cleanup_observe() {
  local NS="redhat-ods-monitoring"

  step "模組 observe：還原對既有資源的 patch（DSCI / Config / Tenant / Limitador）"
  # 先「還原修改」，再「刪除新建」——與 install_observe.sh 的順序相反。
  # 歸屬記錄在 ConfigMap $NS_OF_STATE/patch-module-state（orig|owners），
  # 只有最後一個 owner 釋放時才真的還原；欄位原本不存在 → 還原成刪除欄位。
  ps_release_all observe || FAILED=$((FAILED+1))

  step "模組 observe：Limitador Redis（Secret + Redis 命名空間）"
  safe_delete secret redis-config kuadrant-system
  safe_delete namespace redis-limitador "" 180

  step "模組 observe：LokiStack usage"
  warn "LokiStack 的 PVC 由 operator 管理 → 刪除 CR 會一併刪掉已收集的用量日誌（不可回復）"
  info "若只想停用而非清除：oc patch configs.maas.opendatahub.io default --type=merge -p '{\"spec\":{\"usageLogging\":false}}'"
  safe_delete lokistack usage "$NS" 300

  step "模組 observe：bucket Job 與 S3 憑證"
  # shared 模式：MinIO 屬 module/00-minio，只清 bucket Job（桶本身保留，可能還有其他用途）
  safe_delete job loki-create-bucket "$NS"
  safe_delete job loki-create-bucket minio-dev
  # dedicated 模式：MinIO 建在監控命名空間，屬本模組
  safe_delete deployment minio "$NS"
  safe_delete service minio-svc "$NS"
  safe_delete pvc minio-data "$NS" 180
  safe_delete secret minio-secret "$NS"

  step "模組 observe：驗證"
  verify_gone lokistack usage "$NS"
  verify_gone secret minio-secret "$NS"
  verify_gone namespace redis-limitador ""
  verify_gone secret redis-config kuadrant-system

  # 三個 patch 的現值：若原本就是 true/enabled，還原後仍會是原值 → 只呈現不判定失敗
  if [ "$DRY_RUN" = false ]; then
    local ul te lr
    ul="$(ocq "" get configs.maas.opendatahub.io default -o jsonpath='{.spec.usageLogging}' 2>/dev/null || true)"
    te="$(ocq "" get maastenantconfig default-tenant -n models-as-a-service -o jsonpath='{.spec.telemetry.enabled}' 2>/dev/null || true)"
    lr="$(ocq "kuadrant-system" get limitador limitador -o jsonpath='{.spec.storage.redis}' 2>/dev/null || true)"
    pass "spec.usageLogging 現值=${ul:-（未設定）}"
    pass "tenant telemetry.enabled 現值=${te:-（未設定）}"
    pass "Limitador spec.storage.redis 現值=${lr:-（未設定）}"
  fi
}

# ============ 模組分發 ============
# 防呆：登記在 CLEANUP_MODULES 卻忘了寫 cleanup_<module>()，會在執行時才炸
for _m in "${CLEANUP_MODULES[@]}"; do
  declare -F "cleanup_${_m}" >/dev/null || die "模組 ${_m} 已登記但缺少 cleanup_${_m}() 實作"
done
unset _m

case "$MODULE" in
  metallb)  cleanup_metallb ;;
  gateway)  cleanup_gateway ;;
  maas)     cleanup_maas ;;
  minio)    cleanup_minio ;;
  registry) cleanup_registry ;;
  mlflow)   cleanup_mlflow ;;
  evalhub)  cleanup_evalhub ;;
  observe)  cleanup_observe ;;
  all)
    # 依安裝順序「逆序」清理（maas 依賴 gateway / metallb，gateway 依賴 metallb；
    # optional 模組中 mlflow 依賴 minio → 必須先刪 mlflow 再刪 minio）
    # 實際順序：observe → evalhub → mlflow → registry → minio → maas → gateway → metallb
    local_i=${#CLEANUP_MODULES[@]}
    for ((m=local_i-1; m>=0; m--)); do
      "cleanup_${CLEANUP_MODULES[$m]}"
    done
    ;;
  *) die "未知模組：$MODULE（可用：${CLEANUP_MODULES[*]} / all）" ;;
esac

# DSC 歸屬記錄收尾：所有 owner 都釋放完才刪 ConfigMap；仍有殘留則保留（避免遺失還原依據）
dsc_state_gc

# patch 歸屬記錄收尾（observe 等模組用；同樣只在完全清空時才刪 ConfigMap）
ps_state_gc

# ==== 結論 ====
echo ""
if [ "$FAILED" -gt 0 ]; then
  fail "清理未完成：$FAILED 項失敗，請人工檢查後重跑（腳本可重複執行）"
  exit 1
fi
[ "$UNTOUCHED" -gt 0 ] && warn "有 $UNTOUCHED 個資源因非本專案管理而保留（符合安全規則）"
if [ "$DRY_RUN" = true ]; then
  pass "cleanup（dry-run）完成：以上僅為預覽，未實際刪除"
else
  pass "cleanup 完成：$MODULE 已清乾淨並通過驗證"
fi
