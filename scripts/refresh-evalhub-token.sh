#!/usr/bin/env bash
# refresh-evalhub-token.sh — 重建 GATE2 用的 EvalHub token Secret，並驗一次
#
# 目的：
#   取目前 oc session 的 token，寫入 evalhub-token Secret，再打一次 EvalHub API。
#   evalhub-token 是約 24h 過期的使用者 OAuth token；跨日第一次跑 Pipeline 前先執行。
#
# 使用方式：
#   bash scripts/refresh-evalhub-token.sh
#   EVALHUB_URL=https://evalhub-evalhub.apps.example.com bash scripts/refresh-evalhub-token.sh
#   SECRET_NAME=evalhub-token-bad bash scripts/refresh-evalhub-token.sh
#   bash scripts/refresh-evalhub-token.sh --help
#
# 環境變數：
#   NS              Secret 預設 namespace；預設 modelops-pipelines。
#   SECRET_NAME     Secret 名稱；預設 evalhub-token。
#   SECRET_NS       Secret namespace；預設等於 NS。
#   TENANT          X-Tenant 值，也用來找 EvalHub Route；預設 evalhub。
#   EVALHUB_URL     EvalHub URL；未給時從 TENANT namespace 的 Route 推導。
#   INSECURE        設為 true 時 curl 加 -k；預設 true（示範叢集自簽憑證）。
#   -h, --help      顯示本 header；不做認證。
#
# 認證：
#   需要已登入且未過期的 oc session（`oc whoami -t`）。
#   本腳本不支援 --server / --token。
#
# 依賴：
#   oc、curl、cut、head、tr、mktemp、rm。
#
# 副作用：
#   建立／更新 Secret；對 EVALHUB_URL 發出一次 GET；使用並清除暫存 response 檔。
#
# 退出碼：
#   0 = token 寫入且 API 回應 2xx；1 = 認證、Secret、連線或 API 回應失敗。
#
# 相關文件：
#   scripts/README.md 的腳本清單
#   docs/design/script-standards.md
set -uo pipefail

# ==== 設定 ====
# 目的：解析環境變數與 CLI；未給 URL 時從 Route 推導，不寫死叢集網域。
NS="${NS:-modelops-pipelines}"
SECRET_NAME="${SECRET_NAME:-evalhub-token}"
SECRET_NS="${SECRET_NS:-$NS}"
TENANT="${TENANT:-evalhub}"
EVALHUB_URL="${EVALHUB_URL:-}"
INSECURE="${INSECURE:-true}"

# ==== 參數解析 ====
# 目的：本腳本以環境變數設定；只接受 --help。
case "${1:-}" in
  '') ;;
  -h|--help) awk 'NR>1 { if ($0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
  *) echo "未知參數：$1（本腳本以環境變數設定；用 --help 看用法）" >&2; exit 1 ;;
esac

[ -n "$SECRET_NAME" ] || { echo "ERROR: SECRET_NAME 不可為空" >&2; exit 1; }
[ -n "$SECRET_NS" ] || { echo "ERROR: SECRET_NS 不可為空" >&2; exit 1; }
[ -n "$TENANT" ] || { echo "ERROR: TENANT 不可為空" >&2; exit 1; }

command -v oc >/dev/null 2>&1 || { echo "ERROR: 找不到 oc" >&2; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "ERROR: 找不到 curl" >&2; exit 1; }

# ==== 認證 ====
# 目的：取得目前 session token；失敗時提示重新登入。
echo "== 取目前 session 的 token =="
TOKEN="$(oc whoami -t 2>/dev/null || true)"
if [ -z "$TOKEN" ]; then
  echo "ERROR: 取不到 token —— session 可能已過期，請先 oc login" >&2
  exit 1
fi
USER="$(oc whoami 2>/dev/null || echo unknown)"
echo "  使用者   : $USER"
echo "  token 前綴: $(printf '%s' "$TOKEN" | cut -c1-12)…（共 ${#TOKEN} 字元）"

# URL 未給時從 Route 推導，避免把某個示範叢集的網域寫死在腳本裡。
if [ -z "$EVALHUB_URL" ]; then
  route_host="$(oc get route -n "$TENANT" -o jsonpath='{range .items[*]}{.spec.host}{"\n"}{end}' 2>/dev/null \
    | grep -i evalhub | head -1 || true)"
  if [ -z "$route_host" ]; then
    echo "ERROR: 未給 EVALHUB_URL，且 $TENANT namespace 找不到 evalhub Route" >&2
    echo "       請設定 EVALHUB_URL=https://<host>，或確認：oc get route -n $TENANT" >&2
    exit 1
  fi
  EVALHUB_URL="https://$route_host"
  echo "  EvalHub  : $EVALHUB_URL（由 Route 推導）"
else
  echo "  EvalHub  : $EVALHUB_URL"
fi

# ==== Secret ====
# 目的：把 token 寫入指定 Secret（存在則更新）。
echo "== 寫入 Secret $SECRET_NS/$SECRET_NAME =="
oc create secret generic "$SECRET_NAME" -n "$SECRET_NS" \
  --from-literal=token="$TOKEN" --dry-run=client -o yaml | oc apply -f - || {
    echo "ERROR: 寫入 Secret 失敗（RBAC？）" >&2; exit 1; }

# ==== 驗證 ====
# 目的：與 pipeline 的 check-evalhub-token 發同一個請求。
echo "== 驗證（與 pipeline 的 check-evalhub-token 同一個請求）=="
TMPBODY="$(mktemp "${TMPDIR:-/tmp}/evalhub-token-check.XXXXXX")" \
  || { echo "ERROR: 無法建立暫存檔" >&2; exit 1; }
trap 'rm -f "$TMPBODY"' EXIT

OPTS=(-sS -m 20); [ "$INSECURE" = "true" ] && OPTS+=(-k)
CODE="$(curl "${OPTS[@]}" -o "$TMPBODY" -w '%{http_code}' \
          "${EVALHUB_URL%/}/api/v1/evaluations/jobs?limit=1" \
          -H "Authorization: Bearer $TOKEN" -H "X-Tenant: $TENANT" 2>/dev/null)" || CODE="000"

case "$CODE" in
  2*)
    echo "  HTTP $CODE → OK：token 可用，可以跑 pipeline"
    echo "  簽發時間 : $(oc get secret "$SECRET_NAME" -n "$SECRET_NS" -o jsonpath='{.metadata.creationTimestamp}')"
    exit 0 ;;
  401|403)
    echo "  HTTP $CODE → token 被拒：$USER 對 $EVALHUB_URL 沒有權限（或 token 剛好失效）" >&2
    echo "  檢查：tenant=$TENANT、EvalHub 的授權設定；必要時重新 oc login 再跑本腳本" >&2
    exit 1 ;;
  000)
    echo "  HTTP 000 → 連不到 EvalHub（DNS/網路/憑證）：$(head -c 160 "$TMPBODY" 2>/dev/null | tr '\n' ' ')" >&2
    echo "  先確認：oc get route -n $TENANT | grep evalhub" >&2
    exit 1 ;;
  *)
    echo "  HTTP $CODE → 非預期回應，請人工確認" >&2
    exit 1 ;;
esac
