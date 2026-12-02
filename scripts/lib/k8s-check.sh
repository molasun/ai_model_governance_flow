#!/usr/bin/env bash
# scripts/lib/k8s-check.sh — 共享 K8s 就緒檢查輔助（供 scripts/ 下各腳本 source）
#
# 讀取失敗 ≠ 資源不存在：
#   示範叢集上 oc 讀取偶發暫時性錯誤（HTTP/2 中斷、client-side timeout、429 等），
#   若把它當成「查無 CSV/CRD」，就會出現「明明裝好卻說沒裝」的假 FAIL。
#   這裡的讀取一律走 _oc_get_retry（3 次、間隔 1 秒），並用 K8S_LAST_RC / K8S_LAST_ERR
#   區分「暫時性查詢失敗」與「真的沒有這個資源」。
#
# 設計原則：避免「oc get ... | grep -q」這類脆弱寫法，改用
#   1. custom-columns 精確取欄位（不依賴整行文字匹配的欄位順序）
#   2. bash herestring + while read（不經管道，無 SIGPIPE / pipefail 競態）
#   3. 檢查「是否存在」與「是否就緒」分開，讓呼叫端能做分層診斷
#
# 使用方式：
#   source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/k8s-check.sh"

# _oc_get_retry <max_attempts> <oc 參數...> —— 讀取類查詢（get）專用重試
#   成功 → stdout；失敗 → 錯誤內容寫到 stderr、K8S_LAST_RC 非 0
K8S_LAST_RC=0
K8S_LAST_ERR=""
_oc_get_retry() {
  local max="$1"; shift
  local attempt=1 out rc
  while :; do
    out="$(oc "$@" 2>&1)"; rc=$?
    if [ "$rc" -eq 0 ]; then
      K8S_LAST_RC=0; K8S_LAST_ERR=""
      printf '%s' "$out"
      return 0
    fi
    if [ "$attempt" -ge "$max" ]; then
      K8S_LAST_RC="$rc"; K8S_LAST_ERR="$out"
      printf '%s\n' "$out" >&2
      return 1
    fi
    sleep 1
    attempt=$((attempt + 1))
  done
}

# csv_line <keyword> —— 輸出所有匹配的 CSV「NAME PHASE」（每行一筆，優先 Succeeded；無則空）
csv_line() {
  local kw="$1" data line name phase best="" out=""
  data="$(_oc_get_retry 3 get csv -A --no-headers \
    -o custom-columns='NAME:.metadata.name,PHASE:.status.phase' 2>/dev/null || true)"
  [ -z "$data" ] && return 0
  while IFS= read -r line; do
    name="${line%% *}"; phase="${line##* }"
    case "$name" in
      *"$kw"*)
        if [ "$phase" = "Succeeded" ]; then
          printf '%s %s\n' "$name" "$phase"; return 0
        fi
        [ -z "$best" ] && best="$name $phase"
        ;;
    esac
  done <<< "$data"
  [ -n "$best" ] && printf '%s\n' "$best"
  return 0
}

# csv_phase <keyword> —— 輸出匹配 CSV 的 phase（優先 Succeeded；無匹配則輸出空字串）
csv_phase() {
  local out
  out="$(csv_line "$1")"
  [ -z "$out" ] && { printf ''; return 0; }
  printf '%s' "${out##* }"
}

# csv_found <keyword> —— 是否存在匹配的 CSV（任何 phase）
csv_found() { [ -n "$(csv_line "$1")" ]; }

# sub_info <keyword> —— 輸出匹配的 Subscription「NAME CSV STATE」（無則空）
sub_info() {
  local kw="$1" data line name
  data="$(_oc_get_retry 3 get subscription -A --no-headers \
    -o custom-columns='NAME:.metadata.name,CSV:.status.installedCSV,STATE:.status.state' || true)"
  [ -z "$data" ] && return 0
  while IFS= read -r line; do
    name="${line%% *}"
    case "$name" in *"$kw"*) printf '%s\n' "$line"; return 0 ;; esac
  done <<< "$data"
  return 0
}

# crd_exists <crd-name> —— 精確查詢單一 CRD（不掃描整份 CRD 清單；含暫時性錯誤重試）
crd_exists() { _oc_get_retry 3 get crd "$1" >/dev/null 2>&1; }

# operator_ready <keyword> [--soft] —— 分層診斷的統一入口
#   回傳：0 = CSV Succeeded；1 = 未就緒（並輸出診斷資訊到 stderr）
#   診斷順序：CSV phase 不對 → Subscription 存在但無 CSV → 完全找不到
operator_ready() {
  local kw="$1" phase sub
  phase="$(csv_phase "$kw")"
  if [ "$phase" = "Succeeded" ]; then
    printf '  → CSV 狀態：%s\n' "$(csv_line "$kw")" >&2
    return 0
  fi
  if [ -n "$phase" ]; then
    printf '  → CSV 存在但 phase=%s（實際：%s）\n' "$phase" "$(csv_line "$kw")" >&2
    printf '  → 建議：等待安裝完成後重跑，或檢查 oc get csv -A | grep -i %s\n' "$kw" >&2
    return 1
  fi
  sub="$(sub_info "$kw")"
  if [ -n "$sub" ]; then
    # csv_line 在 command substitution 的子殼執行，K8S_LAST_RC 不會傳回父殼 →
    # 這裡直接重查一次（同一個 shell），才能區分「查詢失敗」與「真的沒有 CSV」
    if ! _oc_get_retry 3 get csv -A --no-headers \
           -o custom-columns='NAME:.metadata.name,PHASE:.status.phase' >/dev/null 2>&1; then
      printf '  → CSV 查詢失敗（rc=%s），不是「沒有 CSV」：%s\n' "$K8S_LAST_RC" "$(printf '%s' "$K8S_LAST_ERR" | head -1)" >&2
      printf '  → 這是叢集 API 的暫時性讀取錯誤（HTTP/2 中斷／timeout／429）；Subscription 仍在：%s\n' "$sub" >&2
      printf '  → 處理：直接重跑本腳本（已內建 3 次重試，通常重跑即過）\n' >&2
    else
      printf '  → 找到 Subscription（%s）但查無對應 CSV —— operator 安裝中或失敗\n' "$sub" >&2
      printf '  → 建議：oc get subscription -A | grep -i %s；oc get csv -A | grep -i %s\n' "$kw" "$kw" >&2
    fi
    return 1
  fi
  printf '  → 找不到 %s 的 CSV 與 Subscription —— 尚未安裝（或非 OLM 方式安裝）\n' "$kw" >&2
  printf '  → 建議：確認 operator 已安裝：oc get csv -A | grep -i %s\n' "$kw" >&2
  return 1
}

# ============ 批量快照模式（多 operator 巡檢用）============
# 與逐項模式的分工：
#   - 逐項模式（operator_ready）：install 腳本的單一前置檢查（帶分層診斷，逐項獨立查詢）
#   - 批量模式（snap_*）：check-operators 一次檢查多個 operator（3 次 API 呼叫 + 記憶體匹配）
# 兩種模式共用「只比對 NAME 欄 + 優先 Succeeded」的匹配規則 → 同一 operator 結論保證一致。

# csv_snapshot —— 抓取全叢集 CSV 快照（NS NAME PHASE VERSION，每行一筆），存 CSV_SNAP
csv_snapshot() {
  CSV_SNAP="$(_oc_get_retry 3 get csv -A --no-headers \
    -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,PHASE:.status.phase,VERSION:.spec.version' || true)"
}

# snap_csv_line <keyword> —— 從快照輸出匹配的「NS NAME PHASE VERSION」（優先 Succeeded；無則空）
snap_csv_line() {
  local kw="$1" ns name phase ver best=""
  [ -z "${CSV_SNAP:-}" ] && csv_snapshot
  while read -r ns name phase ver; do
    [ -z "$name" ] && continue
    case "$name" in
      *"$kw"*)
        if [ "$phase" = "Succeeded" ]; then
          printf '%s %s %s %s\n' "$ns" "$name" "$phase" "$ver"; return 0
        fi
        [ -z "$best" ] && best="$ns $name $phase $ver"
        ;;
    esac
  done <<< "$CSV_SNAP"
  [ -n "$best" ] && printf '%s\n' "$best"
  return 0
}

# sub_snapshot —— Subscription 快照（NS NAME CSV STATE），存 SUB_SNAP
sub_snapshot() {
  SUB_SNAP="$(_oc_get_retry 3 get subscription -A --no-headers \
    -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,CSV:.status.installedCSV,STATE:.status.state' || true)"
}

# snap_sub_line <keyword> —— 從快照輸出匹配的 Subscription「NS NAME 其餘欄」（無則空）
snap_sub_line() {
  local kw="$1" ns name rest
  [ -z "${SUB_SNAP:-}" ] && sub_snapshot
  while read -r ns name rest; do
    [ -z "$name" ] && continue
    case "$name" in *"$kw"*) printf '%s %s %s\n' "$ns" "$name" "$rest"; return 0 ;; esac
  done <<< "$SUB_SNAP"
  return 0
}

# crd_snapshot —— CRD 全名單快照（-o name 格式），存 CRD_SNAP
crd_snapshot() {
  CRD_SNAP="$(_oc_get_retry 3 get crd -o name || true)"
}

# snap_crd_exists <crd-name> —— 從快照判斷 CRD 是否註冊（無快照時自動抓取）
snap_crd_exists() {
  [ -z "${CRD_SNAP:-}" ] && crd_snapshot
  case "$CRD_SNAP" in *"$1"*) return 0 ;; esac
  return 1
}
