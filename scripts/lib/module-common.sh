#!/usr/bin/env bash
# scripts/lib/module-common.sh — optional 模組（00-minio / 01-model-registry / 02-mlflow / 03-evalhub）共用層
#
# 由 install_<module>.sh 以 source 載入，提供：
#   輸出：pass / fail / warn / info / step / die
#   執行：run（尊重 --dry-run）、wait_until（以實際秒數計時）
#   模板：esc / render_key（並偵測未替換的 ${PLACEHOLDER}）
#   歸屬：managed_label（讀 app.kubernetes.io/managed-by）
#   前置：require_oc_login / require_crd / preflight_storage / wait_deployment
#   收尾：module_finish
#
# 設計原則（刻意與 install_maas.sh / install_gateway.sh 保持一致）：
#   1. 只用 oc，不引入 helm（EvalHub 原本的 bitnami chart 改為同構的 PG 清單）
#   2. 所有新建資源帶 app.kubernetes.io/managed-by=ai-model-governance-flow，
#      與 cleanup.sh 的 is_managed/safe_delete 契約一致
#   3. 冪等：重跑不報錯、不重複建立（Job 以刪除後重建處理）
#   4. 失敗要能被診斷：每類失敗都印「原因 + 下一步指令」，不只印錯誤碼

MANAGED_LABEL_KEY="app.kubernetes.io/managed-by"
MANAGED_VAL="${MANAGED_VAL:-ai-model-governance-flow}"
MANAGED_LABEL_PATH="${MANAGED_LABEL_KEY//./\\.}"

DRY_RUN="${DRY_RUN:-false}"
FAILED="${FAILED:-0}"

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_PASS=$'\033[0;32m'; C_FAIL=$'\033[0;31m'; C_WARN=$'\033[0;33m'; C_INFO=$'\033[0;36m'
  C_RESET=$'\033[0m'; C_HDR=$'\033[1;36m'
else
  C_PASS=''; C_FAIL=''; C_WARN=''; C_INFO=''; C_RESET=''; C_HDR=''
fi

pass() { printf '%b[PASS]%b %s\n' "$C_PASS" "$C_RESET" "$1"; }
fail() { printf '%b[FAIL]%b %s\n' "$C_FAIL" "$C_RESET" "$1"; }
warn() { printf '%b[WARN]%b %s\n' "$C_WARN" "$C_RESET" "$1"; }
info() { printf '%b  →%b %s\n' "$C_INFO" "$C_RESET" "$1"; }
step() { printf '\n%b=== %s ===%b\n' "$C_HDR" "$1" "$C_RESET"; }
die()  { fail "$1"; exit 1; }

# run <cmd...> —— --dry-run 時只印不執行
run() {
  if [ "$DRY_RUN" = true ]; then
    printf '%b  [dry-run]%b %s\n' "$C_WARN" "$C_RESET" "$*"
    return 0
  fi
  "$@"
}

# wait_until <描述> <逾時秒> <命令...>
#   以實際經過秒數計時（被包住的命令本身可能 block），每 15 秒回報一次，避免靜默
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

esc() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }

# render_key <來源檔> <輸出檔> KEY=VALUE [KEY=VALUE...]
#   取代 ${KEY}；輸出後若仍有 ${大寫佔位符} → WARN 並回傳 1（避免把未渲染的清單套進叢集）
render_key() {
  local src="$1" out="$2"; shift 2
  local -a args=()
  local kv k rc=0 leftover
  for kv in "$@"; do
    k="${kv%%=*}"
    args+=(-e "s|\${$k}|$(esc "${kv#*=}")|g")
  done
  if [ "${#args[@]}" -eq 0 ]; then
    cp "$src" "$out"
  else
    sed "${args[@]}" "$src" > "$out" || return 1
  fi
  leftover="$(grep -o '\${[A-Z_][A-Z0-9_]*}' "$out" 2>/dev/null | sort -u | tr '\n' ' ' || true)"
  if [ -n "$leftover" ]; then
    warn "模板 $(basename "$src") 仍有未替換的佔位符：$leftover"
    rc=1
  fi
  return "$rc"
}

# managed_label <ns> <kind> <name> —— 讀 managed-by 標籤（不存在／無標籤 → 空字串）
managed_label() {
  local ns="$1" kind="$2" name="$3"
  if [ -n "$ns" ]; then
    oc get "$kind" "$name" -n "$ns" -o jsonpath="{.metadata.labels.${MANAGED_LABEL_PATH}}" 2>/dev/null || true
  else
    oc get "$kind" "$name" -o jsonpath="{.metadata.labels.${MANAGED_LABEL_PATH}}" 2>/dev/null || true
  fi
}

# require_oc_login —— 優先用既有 session；沒有才要求 --server/--token
require_oc_login() {
  command -v oc >/dev/null 2>&1 || die "找不到 oc CLI，請先安裝"
  if oc whoami >/dev/null 2>&1; then
    info "使用既有 oc session：$(oc whoami 2>/dev/null) @ $(oc whoami --show-server 2>/dev/null || echo '?')"
    return 0
  fi
  if [ -n "${SERVER:-}" ] && [ -n "${TOKEN:-}" ]; then
    # shellcheck source=/dev/null
    source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/auth.sh"
    oc_login_required
    return 0
  fi
  die "未登入且未提供憑證 —— 請先 oc login，或加 --server <url> --token <tkn>"
}

# require_crd <crd 全名> <缺少時的提示>
require_crd() {
  local crd="$1" hint="${2:-}"
  if oc get crd "$crd" >/dev/null 2>&1; then
    pass "CRD $crd 存在"
    return 0
  fi
  fail "找不到 CRD $crd（對應 operator 未安裝或尚未完成）"
  [ -n "$hint" ] && info "$hint"
  return 1
}

# preflight_storage <需求容量> [storage-class]
#   1) 解析 SC：指定 → 必須存在；未指定 → 取 default SC
#   2) no-provisioner / 無 default SC → 直接失敗（否則 PVC 永遠 Pending，等 10 分鐘才發現）
#   3) 容量過大（> 100Gi）在 demo 叢集先給警告
#   全域輸出：STORE_SC
preflight_storage() {
  local size="$1" want="${2:-}" sc default_sc provisioner
  if [ -n "$want" ]; then
    if ! oc get storageclass "$want" >/dev/null 2>&1; then
      fail "指定的 StorageClass 不存在：$want"
      info "可用：oc get storageclass"
      return 1
    fi
    sc="$want"
  else
    default_sc="$(oc get storageclass \
      -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{"\n"}{end}' 2>/dev/null | head -1)"
    if [ -z "$default_sc" ]; then
      default_sc="$(oc get storageclass \
        -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.beta\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{"\n"}{end}' 2>/dev/null | head -1)"
    fi
    if [ -z "$default_sc" ]; then
      fail "叢集沒有 default StorageClass → PVC 會永遠 Pending"
      info "請用 --storage-class <name> 指定，或先設定 default SC：oc get storageclass"
      return 1
    fi
    sc="$default_sc"
  fi
  provisioner="$(oc get storageclass "$sc" -o jsonpath='{.provisioner}' 2>/dev/null)"
  if [ "$provisioner" = "kubernetes.io/no-provisioner" ]; then
    fail "StorageClass $sc 是 no-provisioner（只能綁定已存在的 PV）→ PVC 可能永遠 Pending"
    info "請改用支援動態佈建的 SC，或先建立對應 PV"
    return 1
  fi
  STORE_SC="$sc"
  pass "StorageClass=$sc（provisioner=$provisioner，需求 ${size}）"
  case "$size" in
    *[!0-9]*Gi) : ;;
    *) [ "${size%Gi}" -gt 100 ] && warn "需求容量 ${size} 偏大，demo 叢集可能不足（確認後再繼續）" ;;
  esac
  return 0
}

# wait_deployment <ns> <name> [逾時秒=180]
wait_deployment() {
  local ns="$1" name="$2" timeout="${3:-180}"
  wait_until "Deployment $name 就緒（ns=$ns）" "$timeout" \
    oc wait --for=condition=Available "deployment/$name" -n "$ns" --timeout=10s
}

# module_finish <模組名> —— 統一的收尾輸出與退出碼
module_finish() {
  local name="$1"
  echo ""
  if [ "$FAILED" -gt 0 ]; then
    fail "模組 $name 未完成：$FAILED 項失敗，請依上方提示排查後重跑（腳本可重複執行）"
    exit 1
  fi
  if [ "$DRY_RUN" = true ]; then
    pass "模組 $name（dry-run）完成：以上僅為預覽，未實際變更叢集"
  else
    pass "模組 $name 完成"
  fi
  exit 0
}
