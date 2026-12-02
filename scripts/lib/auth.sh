#!/usr/bin/env bash
# scripts/lib/auth.sh — 共享認證模組（供 scripts/ 下各腳本 source）
#
# 設計：強制顯式提供 Kubernetes API server 與 token，不沿用既有 oc session
#   （避免誤用錯誤的 context / 叢集）
#
#   來源優先序：--server/--token 參數 > 環境變數 OC_SERVER/OC_TOKEN > TTY 互動輸入
#   一律登入到「臨時 kubeconfig」，不影響使用者既有 ~/.kube/config
#   登入成功後顯示身份（whoami @ server），確保 login 正確
#
# 使用方式（在腳本參數解析完成後調用）：
#   source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/auth.sh"
#   oc_login_required
#
# 依賴調用方已定義：SERVER / TOKEN / INSECURE（"true"/"false"）與 die() 函數
# 額外匯出：TMPKC（臨時 kubeconfig 路徑；調用方應以 trap 清理）

oc_login_required() {
  command -v oc >/dev/null 2>&1 || die "找不到 oc CLI，請先安裝"

  # TTY 下互動補齊缺失項（token 不回顯）
  if [ -z "$SERVER" ] || [ -z "$TOKEN" ]; then
    if [ -t 0 ]; then
      [ -z "$SERVER" ] && read -rp "API Server (例: https://api.xxx:6443): " SERVER
      [ -z "$TOKEN" ]  && { read -rsp "Token: " TOKEN; echo >&2; }
    fi
  fi

  [ -z "$SERVER" ] && die "未提供 API server —— 請用 --server <url> 或環境變數 OC_SERVER"
  [ -z "$TOKEN" ]  && die "未提供 token —— 請用 --token <tkn> 或環境變數 OC_TOKEN"

  TMPKC="$(mktemp 2>/dev/null || echo /tmp/kc.$$)"
  export KUBECONFIG="$TMPKC"
  local a=(--server="$SERVER" --token="$TOKEN" --kubeconfig="$TMPKC")
  [ "$INSECURE" = true ] && a+=(--insecure-skip-tls-verify=true)

  # ⚠️ oc login 會「互動提問」：憑證不被信任（Use insecure connections? (y/n)）、
  #    已有 session（Do you want to log in again? (y/N)）。
  #    若把輸出導到 /dev/null 又不關 stdin → 提示看不到、它永遠等輸入 → 看起來像腳本卡死。
  #    故：一律 </dev/null（不讓它等），失敗時把 oc 的原始錯誤印出來；
  #    若是憑證不被信任，自動加 --insecure-skip-tls-verify 重試一次（並明確警告）。
  local log rc
  log="$(mktemp 2>/dev/null || echo /tmp/oclogin.$$)"
  oc login "${a[@]}" </dev/null >"$log" 2>&1; rc=$?
  if [ "$rc" -ne 0 ] && grep -qiE 'unknown authority|certificate signed by unknown|Use insecure' "$log"; then
    printf '[WARN] 伺服器憑證不被信任（自簽）→ 自動改用 --insecure-skip-tls-verify 重試\n'
    printf '  → 僅適用測試／示範叢集；正式環境請改用受信任憑證\n'
    a+=(--insecure-skip-tls-verify=true)
    oc login "${a[@]}" </dev/null >"$log" 2>&1; rc=$?
  fi
  if [ "$rc" -ne 0 ]; then
    sed 's/^/    /' "$log" 2>/dev/null || true
    rm -f "$log"
    die "oc login 失敗（server=$SERVER）→ 上面是 oc 的原始錯誤；自簽憑證請加 --insecure"
  fi
  rm -f "$log"

  local user cluster
  user="$(oc whoami 2>/dev/null || echo '?')"
  cluster="$(oc whoami --show-server 2>/dev/null || echo "$SERVER")"
  echo "  → 已登入：${user} @ ${cluster}（臨時 kubeconfig）"
}
