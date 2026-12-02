#!/usr/bin/env bash
# dsc-state.sh — 檢視／修正 DSC 組件開關的歸屬記錄（除錯與測試用）
#
# 目的：
#   查看哪些 optional 模組把哪個 DSC 組件打開、原值與現值是什麼；
#   在測試或異常後釋放／刪除過期記錄（cleanup 會依這份記錄還原）。
#
# 使用方式：
#   bash scripts/dsc-state.sh show
#   bash scripts/dsc-state.sh release <module>
#   bash scripts/dsc-state.sh forget <field>
#   bash scripts/dsc-state.sh reset
#   bash scripts/dsc-state.sh --help
#
# 子命令：
#   show                 列表：欄位 / 原值 / 持有模組 / 現值（唯讀）。
#   release <module>     依記錄釋放該模組；refcount 歸零才還原 DSC。
#   forget <field>       只刪單筆記錄、不改 DSC；可能留下已開啟的組件。
#   reset                刪除整個歸屬記錄 ConfigMap；不改 DSC。
#   -h, --help           顯示本 header；不做認證。
#   未給子命令時預設 show。
#
# 認證：
#   沿用既有 oc session（與 optional 模組一致），不支援 --server / --token。
#
# 環境變數：
#   NO_COLOR             設為非空值時停用 ANSI 顏色。
#   DSC_NAME / DSC_STATE_NS / DSC_STATE_CM
#                        由 lib/dsc.sh 讀取；一般不需要覆寫。
#
# 依賴：
#   oc、lib/dsc.sh（dsc_show / dsc_release_all / dsc_state_del / dsc_state_get）、
#   grep、sed、awk。
#
# 副作用：
#   show   只讀。
#   release 可能 patch DSC 欄位（由 dsc.sh 依原值與 refcount 決定）。
#   forget 刪除單筆 ConfigMap 記錄，不還原 DSC。
#   reset  刪除整個 ConfigMap，不還原 DSC。
#
# 退出碼：
#   0 = 成功；1 = 參數錯誤、未登入或操作失敗。
#
# 相關文件：
#   scripts/README.md 的腳本清單
#   docs/design/script-standards.md
set -uo pipefail

CMD="${1:-show}"; ARG="${2:-}"
DRY_RUN=false

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_PASS=$'\033[0;32m'; C_FAIL=$'\033[0;31m'; C_WARN=$'\033[0;33m'; C_INFO=$'\033[0;36m'; C_RESET=$'\033[0m'
else
  C_PASS=''; C_FAIL=''; C_WARN=''; C_INFO=''; C_RESET=''
fi
# ==== 共用輸出 ====
# pass/fail/warn/info <message>
# 目的：統一的 PASS / FAIL / WARN / INFO 輸出格式。
# 依賴：C_* 顏色變數。
pass() { printf '%b[PASS]%b %s\n' "$C_PASS" "$C_RESET" "$1"; }
fail() { printf '%b[FAIL]%b %s\n' "$C_FAIL" "$C_RESET" "$1"; }
warn() { printf '%b[WARN]%b %s\n' "$C_WARN" "$C_RESET" "$1"; }
info() { printf '%b  →%b %s\n' "$C_INFO" "$C_RESET" "$1"; }

# die <message>
# 目的：輸出 FAIL 並以 1 結束。
die()  { fail "$1"; exit 1; }

# ==== 參數解析 ====
# 目的：限制最多兩個 positional 參數；--help 不做認證。
if [ $# -gt 2 ]; then
  die "參數過多（用法：bash scripts/dsc-state.sh <show|release|forget|reset> [arg]）"
fi
case "$CMD" in
  -h|--help) awk 'NR>1 { if ( $0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
esac

# ==== 認證 ====
# 目的：沿用既有 oc session；本工具不支援 --server / --token。
command -v oc >/dev/null 2>&1 || die "找不到 oc CLI"
oc whoami >/dev/null 2>&1 || die "未登入 —— 請先 oc login（本工具沿用既有 session）"

# shellcheck source=/dev/null
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/dsc.sh"

# ==== 子命令 ====
case "$CMD" in
  show)
    [ -n "$ARG" ] && die "show 不接受額外參數（目前：$ARG）"
    dsc_show
    ;;
  release)
    [ -z "$ARG" ] && die "用法：bash scripts/dsc-state.sh release <module>（module 例：evalhub）"
    dsc_release_all "$ARG" || exit 1
    ;;
  forget)
    [ -z "$ARG" ] && die "用法：bash scripts/dsc-state.sh forget <field>（例：components.trustyai.managementState）"
    warn "只會刪除記錄，不會還原 DSC；若該組件目前是 Managed，之後不會再有人負責關閉它"
    dsc_state_del "$ARG" || die "刪除記錄失敗"
    dsc_state_get "$ARG" >/dev/null; rc=$?
    case "$rc" in
      0) die "記錄仍存在（請確認對 ConfigMap $DSC_STATE_NS/$DSC_STATE_CM 的權限）" ;;
      2) die "驗證時查詢失敗（API 暫時性錯誤）→ 請稍後用 show 確認" ;;
      *) pass "已移除記錄：$ARG" ;;
    esac
    ;;
  reset)
    [ -n "$ARG" ] && die "reset 不接受額外參數（目前：$ARG）"
    if oc get configmap "$DSC_STATE_CM" -n "$DSC_STATE_NS" >/dev/null 2>&1; then
      warn "僅刪除記錄，不會還原任何 DSC 開關（組件維持現值）"
      oc delete configmap "$DSC_STATE_CM" -n "$DSC_STATE_NS" >/dev/null || die "刪除 ConfigMap 失敗"
      pass "已刪除 ConfigMap $DSC_STATE_NS/$DSC_STATE_CM"
    else
      info "ConfigMap $DSC_STATE_NS/$DSC_STATE_CM 不存在，無需處理"
    fi
    ;;
  *)
    die "未知子命令：$CMD（show / release <module> / forget <field> / reset）"
    ;;
esac
