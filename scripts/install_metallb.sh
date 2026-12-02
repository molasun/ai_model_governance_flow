#!/usr/bin/env bash
# install_metallb.sh — 建立 MetalLB CR 與 MaaS 專用 IP 位址池
#
# 目的：
#   前置檢查 metallb-operator，建立／沿用 MetalLB CR，決定 IP 池範圍，
#   套用 MaaS 專用的 IPAddressPool 與 L2Advertisement。
#
# 前置：
#   metallb-operator 需已安裝且 CSV=Succeeded；本腳本不安裝 operator。
#   必須在 install_gateway.sh 之前執行（Gateway 需要 LoadBalancer IP）。
#
# 使用方式：
#   bash scripts/install_metallb.sh
#   bash scripts/install_metallb.sh --ip-range 10.10.10.23-10.10.10.25
#   bash scripts/install_metallb.sh --node worker-0
#   bash scripts/install_metallb.sh --upto 1 --dry-run
#   bash scripts/install_metallb.sh --server https://api.x:6443 --token <tkn> [--insecure]
#
# 參數：
#   --upto <0-4>      只執行到指定階段；預設 4。階段 4 驗證仍會執行。
#   --node <name>     只用指定 node 的 InternalIP 推導網段；預設掃描全部 node。
#   --ip-range <a-b>  明確指定池範圍；非互動環境必填。
#   --dry-run         只印出即將執行的變更命令，不建立資源。
#   --server <url>    Kubernetes API server；優先於 OC_SERVER。
#   --token <token>   API token；優先於 OC_TOKEN。
#   --insecure        跳過 TLS 憑證驗證；僅適用測試／示範叢集。
#   -h, --help        顯示本 header。
#   未知參數會 FAIL 並以退出碼 1 結束。
#
# 環境變數：
#   OC_SERVER / OC_TOKEN        未給 CLI 參數時的認證來源。
#   METALLB_IP_RANGE=<a-b>      等同 --ip-range；CLI 參數優先。
#   TMPDIR                      rendered manifest 的暫存目錄；預設 /tmp。
#   NO_COLOR                    設為非空值時停用 ANSI 顏色。
#
# IP 範圍：
#   格式 x.x.x.y，起訖必須同一個 /24；x.x.x 由 node InternalIP 推導，
#   y 由使用者輸入（1-254），例：node 10.10.10.x → 輸入 23-25
#   → 池範圍 10.10.10.23-10.10.10.25。非互動時必須用 --ip-range。
#
# 依賴：
#   source-time：
#     lib/auth.sh        oc_login_required；需要 SERVER / TOKEN / INSECURE / die。
#     lib/k8s-check.sh   operator_ready / crd_exists / csv_line。
#   執行期命令：
#     oc、awk、sed、tr、sort、grep、head、wc、bash、sleep、rm。
#   platform-config：
#     platform-config/metallb/01-metallb、02-ip-pool。
#
# 副作用：
#   會建立／更新 MetalLB CR、IPAddressPool、L2Advertisement；不建立 operator。
#   使用臨時 kubeconfig，trap cleanup 刪除；rendered manifest 亦於離開時刪除。
#
# 退出碼：
#   0 = 完成（允許 WARN）；1 = 參數錯誤、前置檢查失敗或套用失敗。
#
# 相關文件：
#   scripts/README.md#install_metallbsh
#   docs/design/script-standards.md
set -uo pipefail

PLATFORM_CONFIG=""
UPTO=4; DRY_RUN=false; NODE_NAME=""
SERVER="${OC_SERVER:-}"; TOKEN="${OC_TOKEN:-}"; INSECURE=false
IP_RANGE_ARG="${METALLB_IP_RANGE:-}"   # --ip-range 優先於 METALLB_IP_RANGE
RENDERED=""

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
# 目的：trap EXIT 時刪除臨時 kubeconfig 與 rendered manifest。
# 依賴：$TMPKC、$RENDERED、rm。
# 呼叫時機：trap cleanup EXIT。
TMPKC=""
cleanup() {
  [ -n "$TMPKC" ] && rm -f "$TMPKC"
  [ -n "$RENDERED" ] && rm -f "$RENDERED"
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
run() { if [ "$DRY_RUN" = true ]; then printf '%b  [dry-run]%b %s\n' "$C_WARN" "$C_RESET" "$*"; return 0; fi; "$@"; }

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_PASS=$'\033[0;32m'; C_FAIL=$'\033[0;31m'; C_WARN=$'\033[0;33m'; C_INFO=$'\033[0;36m'; C_RESET=$'\033[0m'; C_HDR=$'\033[1;36m'
else
  C_PASS=''; C_FAIL=''; C_WARN=''; C_INFO=''; C_RESET=''; C_HDR=''
fi

# ==== 參數解析 ====
# 目的：解析 CLI；--server/--token 優先於環境變數，--ip-range 優先於 METALLB_IP_RANGE。
# 依賴：die、UPTO / DRY_RUN / NODE_NAME / SERVER / TOKEN / INSECURE / IP_RANGE_ARG。
while [ $# -gt 0 ]; do
  case "$1" in
    --upto)
      [ $# -ge 2 ] || die "--upto 需要一個階段編號（0-4）"
      UPTO="$2"; shift 2 ;;
    --node)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--node 需要一個 node 名稱"
      NODE_NAME="$2"; shift 2 ;;
    --ip-range)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--ip-range 需要一個範圍（例 10.10.10.23-10.10.10.25）"
      IP_RANGE_ARG="$2"; shift 2 ;;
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
  ''|*[!0-9]*) die "--upto 需為 0-4 的整數" ;;
esac
[ "$UPTO" -le 4 ] || die "--upto 需為 0-4 的整數（目前：$UPTO）"

PLATFORM_CONFIG="$(cd "$(dirname "${BASH_SOURCE[0]}")/../platform-config/metallb" && pwd)" \
  || die "找不到 platform-config/metallb"

# ==== 共用函式 ====
# 目的：API 重試、等待、IP 格式與範圍驗證等不依賴特定階段的 helper。
# 依賴：oc、awk、sed、tr、grep、sleep、$SECONDS。

# ---- 唯讀 API 查詢重試 ----
# 背景：oc 客戶端版本落後 server 較多時，HTTP/2 連線會偶發中斷，查詢直接失敗：
#   error: unexpected error when reading response body. Please retry.
#     Original error: http2: client connection lost
# 這種錯誤是「暫時性」的，重試即可成功；不應讓單次失敗被當成環境異常。
# 因此所有唯讀查詢改用 oc_retry，且不再用 2>/dev/null 吞掉真實錯誤。
OC_TRANSIENT_RE='http2: client connection lost|unexpected error when reading response body|connection reset by peer|unexpected EOF|i/o timeout|TLS handshake timeout|timeout awaiting response headers|context deadline exceeded'

# oc_retry <max_attempts> <oc 參數...>
#   成功 → 結果寫 stdout、回傳 0
#   失敗 → 保留 oc 原始錯誤寫 stderr、回傳 1（讓呼叫端能分層診斷）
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

# 等待：wait_until <描述> <逾時秒> <命令...>
#   ⚠️ 以「實際經過時間」($SECONDS) 計時，不是「迭代次數 × 5」：
#      被包住的命令本身可能耗時（如 oc wait --timeout=30s 會 block 到逾時），
#      用迭代次數計時會讓實際等待遠超 <逾時秒>，使用者只看到長時間無輸出 → 誤以為卡死。
#   每 15 秒輸出一次進度，避免靜默。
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

# ip_to_int <IPv4>
# 目的：將 IPv4 轉為 32-bit 整數，供範圍比較使用。
# 參數：$1 = 合法 IPv4。
# 輸出：stdout 整數。
# 呼叫者：validate_pool_range。
ip_to_int() { local a b c d; IFS=. read -r a b c d <<< "$1"; echo $(( a*16777216 + b*65536 + c*256 + d )); }

# prefix_of <IPv4>
# 目的：取 /24 前綴（x.x.x.y → x.x.x）。
# 參數：$1 = IPv4。
# 輸出：stdout 前綴。
# 呼叫者：validate_pool_range 與 Step 2。
prefix_of() { printf '%s' "${1%.*}"; }

# is_ipv4 <s>
# 目的：嚴格檢查 IPv4 格式（四段、每段 0-255）。
# 參數：$1 = 待檢查字串。
# 回傳：0 = 合法；1 = 不合法。
is_ipv4() {
  local ip="$1" o parts
  case "$ip" in ''|*[!0-9.]*) return 1 ;; esac
  IFS=. read -r -a parts <<< "$ip"
  [ "${#parts[@]}" -eq 4 ] || return 1
  for o in "${parts[@]}"; do
    [ -n "$o" ] || return 1
    [ "${#o}" -le 3 ] || return 1
    [ "$o" -le 255 ] || return 1
  done
  return 0
}

# validate_pool_range <a-b>
# 目的：驗證池範圍；不合法時把原因寫 stderr。
# 參數：$1 = 池範圍（單一 IP 或 a-b）。
# 回傳：0 = 合法；1 = 不合法。
# 依賴：is_ipv4、prefix_of、ip_to_int、$node_ip_list、warn。
# 檢查項：IPv4 格式 / 起訖同一 /24 / 起始 <= 結束 / 不與 node InternalIP 重疊。
validate_pool_range() {
  local r="$1" s e p so eo si ei h hi
  [ -n "$r" ] || { printf '  範圍不可為空\n' >&2; return 1; }
  case "$r" in
    *-*) s="${r%%-*}"; e="${r##*-}" ;;
    *)   s="$r";      e="$r" ;;
  esac
  s="$(printf '%s' "$s" | tr -d ' ')"; e="$(printf '%s' "$e" | tr -d ' ')"
  if ! is_ipv4 "$s" || ! is_ipv4 "$e"; then
    printf '  需為 IPv4 形式（例 10.10.10.23-10.10.10.25），目前為：%s\n' "$r" >&2; return 1
  fi
  p="$(prefix_of "$s")"
  if [ "$p" != "$(prefix_of "$e")" ]; then
    printf '  起訖 IP 必須在同一 /24 網段（x.x.x 需相同）：%s\n' "$r" >&2; return 1
  fi
  so="${s##*.}"; eo="${e##*.}"
  if [ "$so" = "0" ] || [ "$eo" = "255" ]; then
    warn "池範圍端點為 .0 / .255，多數 /24 網段不可用：$r"
  fi
  si="$(ip_to_int "$s")"; ei="$(ip_to_int "$e")"
  if [ "$si" -gt "$ei" ]; then
    printf '  起始 IP 不可大於結束 IP：%s\n' "$r" >&2; return 1
  fi
  while IFS= read -r h; do
    [ -z "$h" ] && continue
    [ "$(prefix_of "$h")" = "$p" ] || continue
    hi="$(ip_to_int "$h")"
    if [ "$hi" -ge "$si" ] && [ "$hi" -le "$ei" ]; then
      printf '  池範圍與 node IP 重疊：%s\n' "$h" >&2; return 1
    fi
  done <<< "${node_ip_list:-}"
  return 0
}

# ==== 認證 ====
# 目的：檢查 oc CLI，載入認證與 K8s 查詢共用層，登入臨時 kubeconfig。
# 依賴：lib/auth.sh 的 oc_login_required；需要 SERVER / TOKEN / INSECURE / die。
#       lib/k8s-check.sh 提供 operator_ready / crd_exists / csv_line。
command -v oc >/dev/null 2>&1 || die "找不到 oc CLI"

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/auth.sh"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/k8s-check.sh"
oc_login_required

# ==== Step 0：前置檢查 ====
step "Step 0：前置檢查"
# 分層診斷：CSV phase 不對 / Subscription 存在但無 CSV / 完全找不到，各有不同提示
if operator_ready metallb-operator; then
  pass "metallb-operator 已安裝且就緒（CSV Succeeded）"
else
  die "metallb-operator 未就緒 —— 本模組需 operator 先行安裝（診斷資訊見上方）"
fi
crd_exists ipaddresspools.metallb.io \
  && pass "CRD ipaddresspools.metallb.io 存在" \
  || die "缺少 CRD ipaddresspools.metallb.io（operator 未完成安裝或版本過舊）"

# ==== Step 1：MetalLB CR ====
if skip_stage 1; then info "略過 Step 1（--upto $UPTO）"; else
step "Step 1：MetalLB CR（controller / speaker）"
# 若已存在（無論本專案或既有）→ 沿用不重複套用，避免把管理 label 加到既有資源
if oc get metallb metallb -n metallb-system >/dev/null 2>&1; then
  pass "MetalLB CR 已存在 → 沿用（不重複套用）"
else
  run oc apply -k "$PLATFORM_CONFIG/01-metallb" || die "套用 01-metallb 失敗"
fi
if wait_until "MetalLB Pod 就緒" 300 \
   bash -c "oc get pods -n metallb-system --no-headers 2>/dev/null | grep -q Running"; then
  pass "MetalLB Pod 已就緒"
else
  fail "MetalLB Pod 未在時限內就緒"; FAILED=$((FAILED+1))
fi
fi

# ==== Step 2：取得 node IP → 決定 IP 位址池範圍 ====
# 規則：x.x.x 由 node InternalIP 推導，使用者只決定最後一段 y（格式 y1-y2）
if skip_stage 2; then info "略過 Step 2（--upto $UPTO）"; else
step "Step 2：取得 node IP 並決定 IP 位址池範圍"

# ---- 2-1 取得 node InternalIP（一律先查，讓使用者看到現況）----
# 注意：oc 查詢失敗（暫時性錯誤、權限、認證）與「取不到 IP」是兩件事，須分開回報
if [ -n "$NODE_NAME" ]; then
  node_ips="$(oc_retry 5 get node "$NODE_NAME" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')" \
    || die "無法取得 node $NODE_NAME 的 InternalIP（已重試 5 次；上方為 oc 原始錯誤）"
  [ -z "$node_ips" ] && die "node $NODE_NAME 存在但沒有 InternalIP 位址"
  info "已指定 node：$NODE_NAME"
else
  node_ips="$(oc_retry 5 get nodes -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}')" \
    || die "無法從 node 取得 InternalIP（已重試 5 次；上方為 oc 原始錯誤）"
fi

node_ip_list="$(printf '%s\n' "$node_ips" | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$')"
[ -z "$node_ip_list" ] && die "node 清單中找不到任何 IPv4 InternalIP（取到 $(printf '%s' "$node_ips" | grep -c .) 個位址，叢集共 $(oc_retry 3 get nodes -o name 2>/dev/null | grep -c .) 台 node）"
info "目前 node InternalIP："
printf '%s\n' "$node_ip_list" | sed 's/^/        /'

# ---- 2-2 推導網段前綴 x.x.x ----
prefixes="$(printf '%s\n' "$node_ip_list" | awk -F. '{print $1"."$2"."$3}' | sort -u)"
prefix_count="$(printf '%s\n' "$prefixes" | grep -c .)"
prefix="$(printf '%s\n' "$prefixes" | head -1)"
[ "$prefix_count" -gt 1 ] && warn "node 跨多個 /24 網段：$(printf '%s' "$prefixes" | tr '\n' ' ')"

# ---- 2-3 決定池範圍 ----
pool_range=""
if [ -n "$IP_RANGE_ARG" ]; then
  pool_range="$IP_RANGE_ARG"
  info "採用明確指定（--ip-range / METALLB_IP_RANGE）：$pool_range"
elif [ ! -t 0 ]; then
  die "非互動環境（stdin 非 TTY）必須以 --ip-range <a-b> 指定池範圍，不使用任何隱含預設值"
else
  # 多網段時先讓使用者挑一個
  if [ "$prefix_count" -gt 1 ]; then
    printf '  請選擇池範圍所屬網段：\n'
    n=1
    while IFS= read -r pfx; do printf '    [%d] %s.0/24\n' "$n" "$pfx"; n=$((n+1)); done <<< "$prefixes"
    read -rp "  網段編號 [1]: " pick
    pick="${pick:-1}"
    printf '%s' "$pick" | grep -qE '^[0-9]+$' || die "無效的網段編號：$pick"
    prefix="$(printf '%s\n' "$prefixes" | sed -n "${pick}p")"
    [ -z "$prefix" ] && die "無效的網段編號：$pick"
  fi

  # 提示該網段已被 node 佔用的 host 段
  used_hosts="$(printf '%s\n' "$node_ip_list" | awk -F. -v p="$prefix" '$1"."$2"."$3==p {print $4}' | sort -n | tr '\n' ' ')"
  info "網段 $prefix.x 已被 node 使用：${used_hosts:-（無）}"

  attempt=0
  while [ "$attempt" -lt 3 ] && [ -z "$pool_range" ]; do
    attempt=$((attempt+1))
    read -rp "  請輸入池範圍末段 y1-y2（例 23-25，1-254）: " ans
    case "$ans" in
      *-*) y1="${ans%%-*}"; y2="${ans##*-}" ;;
      *)   y1="$ans";      y2="$ans" ;;   # 只給單一 y → 單一 IP 池
    esac
    y1="$(printf '%s' "$y1" | tr -d ' \t')"
    y2="$(printf '%s' "$y2" | tr -d ' \t')"
    if ! printf '%s' "$y1" | grep -qE '^[0-9]+$' || ! printf '%s' "$y2" | grep -qE '^[0-9]+$'; then
      warn "格式錯誤：請輸入如 23-25"; continue
    fi
    if [ "$y1" -lt 1 ] || [ "$y2" -gt 254 ] || [ "$y1" -gt "$y2" ]; then
      warn "y 需介於 1-254 且 y1 <= y2（避開 .0 / .255）"; continue
    fi
    conflict=""
    n="$y1"
    while [ "$n" -le "$y2" ]; do
      case " $used_hosts " in *" $n "*) conflict="${conflict:+$conflict }$prefix.$n" ;; esac
      n=$((n+1))
    done
    if [ -n "$conflict" ]; then
      warn "與 node IP 衝突：$conflict → 請換其他 y"; continue
    fi
    pool_range="$prefix.$y1-$prefix.$y2"
  done
  [ -z "$pool_range" ] && die "未取得有效的池範圍（已嘗試 $attempt 次）"
  if [ "$y1" = "$y2" ]; then
    info "使用者輸入 y=$y1 → 單一 IP 池 $pool_range"
  else
    info "使用者輸入 y=$y1-$y2 → 池範圍 $pool_range"
  fi
fi

# ---- 2-4 驗證最終範圍並定案 ----
validate_pool_range "$pool_range" || die "IP 位址池範圍不合法：$pool_range"
METALLB_IP_RANGE="$pool_range"
info "IP 位址池範圍確定：$METALLB_IP_RANGE"
fi

# ==== Step 3：IPAddressPool + L2Advertisement ====
if skip_stage 3; then info "略過 Step 3（--upto $UPTO）"; else
step "Step 3：IPAddressPool maas-pool + L2Advertisement"
RENDERED="${TMPDIR:-/tmp}/metallb-ipaddresspool.yaml"
sed -e "s|\${METALLB_IP_RANGE}|${METALLB_IP_RANGE:-}|g" \
    "$PLATFORM_CONFIG/02-ip-pool/ipaddresspool.yaml.tmpl" > "$RENDERED"
existing="$(oc get ipaddresspool maas-pool -n metallb-system -o jsonpath='{.spec.addresses[0]}' 2>/dev/null || true)"
existing_owner="$(oc get ipaddresspool maas-pool -n metallb-system \
  -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}' 2>/dev/null || true)"
existing_alloc="$(oc get ipaddresspool maas-pool -n metallb-system \
  -o jsonpath='{.spec.serviceAllocation}' 2>/dev/null || true)"

# 套用前提醒：本池限定 MaaS 專用（serviceAllocation）→ 其他原本從本池取得 IP 的 Service
#   在套用後會被 MetalLB 釋放（失去外部 IP）。先列出來，避免默默影響同叢集其他元件。
pool_others="$(oc get svc -A --field-selector spec.type=LoadBalancer \
  -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,IP:.status.loadBalancer.ingress[*].ip,POOL:.metadata.annotations.metallb\.io/ip-allocated-from-pool' 2>/dev/null \
  | awk '$4=="maas-pool" && $1"/"$2 != "openshift-ingress/maas-default-gateway-openshift-default" {printf "        %s/%s（%s）\n", $1, $2, $3}')"
if [ -n "$pool_others" ]; then
  warn "以下 Service 目前從 maas-pool 取得 IP，但不在本池新的 serviceAllocation 允許範圍內："
  printf '%s\n' "$pool_others"
  warn "本池改為 MaaS 專用後，MetalLB 會釋放它們的 IP → 若仍需外部 IP，請為它們另建 IPAddressPool"
fi

if [ -n "$existing" ] && [ "$existing_owner" != "ai-model-governance-flow" ]; then
  # 同名但非本專案管理 → 保護既有資源，不覆蓋
  warn "IPAddressPool maas-pool 已存在（$existing）但非本專案管理 → 跳過（不覆蓋既有資源）"
elif [ -n "$existing" ] && [ "$existing" = "$METALLB_IP_RANGE" ] && [ -n "$existing_alloc" ]; then
  pass "IPAddressPool maas-pool 已存在且範圍與 serviceAllocation 皆符合（$existing）→ 跳過"
else
  if [ -n "$existing" ]; then
    if [ "$existing" = "$METALLB_IP_RANGE" ]; then
      warn "IPAddressPool maas-pool 範圍不變（$existing），將補上「MaaS 專用」serviceAllocation"
    else
      warn "IPAddressPool maas-pool 將更新：範圍 $existing → $METALLB_IP_RANGE，並套用「MaaS 專用」serviceAllocation"
    fi
  fi
  run oc apply -f "$RENDERED" || die "套用 IPAddressPool 失敗"
  pass "IPAddressPool 已套用（$METALLB_IP_RANGE，MaaS 專用：僅 openshift-ingress/maas-default-gateway 可用）"
fi
run oc apply -k "$PLATFORM_CONFIG/02-ip-pool" || die "套用 L2Advertisement 失敗"
pass "L2Advertisement maas-advertisement 已套用"
fi

# ==== Step 4：驗證 ====
step "Step 4：驗證彙總"
if [ "$DRY_RUN" = false ]; then
  # 注意 1：用 custom-columns 精確取欄位（csv_line），不用 `grep | awk` 切空白欄
  #         後者遇到含空白的欄位（如 DISPLAY="MetalLB Operator"）會被切壞
  # 注意 2：同一 CSV 可能同時存在於多個 namespace（本叢集實測 metallb-operator 有 104 筆），
  #         csv_line 只回傳「優先 Succeeded 的一筆」，避免多行輸出擠進同一行 printf
  printf '%-32s %s\n' "metallb-operator CSV" "$(csv_line metallb-operator)"
  printf '%-32s %s\n' "MetalLB CR" \
    "$(oc_retry 3 get metallb metallb -n metallb-system -o name >/dev/null 2>&1 && echo Exists || echo Missing)"
  printf '%-32s %s\n' "IPAddressPool maas-pool" \
    "$(oc_retry 3 get ipaddresspool maas-pool -n metallb-system -o jsonpath='{.spec.addresses[0]}' 2>/dev/null || echo '-')"
  # 授權範圍：確認池子確實限定 MaaS 專用（未限制時全叢集共用，容易被其他元件搶光）
  ip_alloc="$(oc_retry 3 get ipaddresspool maas-pool -n metallb-system \
    -o jsonpath='{.spec.serviceAllocation.namespaces[*]}{" → "}{.spec.serviceAllocation.serviceSelectors[0].matchLabels.gateway\.networking\.k8s\.io/gateway-name}' 2>/dev/null || true)"
  printf '%-32s %s\n' "IPAddressPool 授權範圍" "${ip_alloc:-（未限制 → 全叢集共用）}"
  printf '%-32s %s\n' "L2Advertisement" \
    "$(oc_retry 3 get l2advertisement maas-advertisement -n metallb-system -o name >/dev/null 2>&1 && echo Exists || echo Missing)"
  printf '%-32s %s\n' "metallb-system Pods" \
    "$(oc_retry 3 get pods -n metallb-system --no-headers 2>/dev/null | wc -l)"
fi

# ==== 結論 ====
echo ""
if [ "$FAILED" -gt 0 ]; then
  fail "有 $FAILED 項未通過，請排查後重跑（腳本可重複執行）"
  exit 1
fi
pass "MetalLB 階段完成 —— 可接著執行 scripts/install_gateway.sh"
