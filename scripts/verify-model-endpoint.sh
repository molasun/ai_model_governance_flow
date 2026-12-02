#!/usr/bin/env bash
# verify-model-endpoint.sh — 驗證已部署模型的 HTTP 端點是否真的可用
#
# 目的：
#   同時檢查 /v1/models 是否回 model id，以及 chat/completions 是否回非空內容。
#   只看 CR Ready=True 會漏掉「Pod 卡住」或「HTTP 200 但 content 空」兩種假象。
#
# 使用方式：
#   bash scripts/verify-model-endpoint.sh https://model.example.com
#   bash scripts/verify-model-endpoint.sh https://model.example.com/v1 model-id
#   bash scripts/verify-model-endpoint.sh https://model.example.com --token "$TOK"
#   bash scripts/verify-model-endpoint.sh --help
#
# 參數：
#   <base-url>       模型端點；可帶或不帶 /v1。
#   [model-id]       期望的 model id；未給時用 /v1/models 回傳的第一個。
#   --id <model-id>  以選項指定期望 model id。
#   --token <token>  端點需要 Bearer token 時使用。
#   -h, --help       顯示本 header。
#   未知選項或多餘位置參數會 FAIL。
#
# 環境變數：
#   無。
#
# 認證：
#   --token 為選配；未提供時使用匿名請求。
#
# 依賴：
#   curl、python3、awk、head、tr、mktemp、rm。
#
# 副作用：
#   只發出 GET/POST 請求；response 寫入暫存目錄，離開時刪除。
#
# 退出碼：
#   0 = /v1/models 有 id 且 chat 回非空內容；1 = 不可用或參數錯誤。
#
# 相關文件：
#   models/deploy/README.md
#   models/deploy/VERIFICATION.md
set -uo pipefail

# ==== 參數解析 ====
# die <message>
# 目的：輸出錯誤並以 1 結束。
die() { echo "ERROR: $1" >&2; exit 1; }

BASE_RAW=""; EXPECT_ID=""; TOKEN=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) awk 'NR>1 { if ($0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
    --token)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--token 需要一個 token"
      TOKEN="$2"; shift 2 ;;
    --id)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--id 需要一個 model id"
      EXPECT_ID="$2"; shift 2 ;;
    -*)
      die "未知選項：$1（用 --help 看用法）" ;;
    *)
      if [ -z "$BASE_RAW" ]; then
        BASE_RAW="$1"
      elif [ -z "$EXPECT_ID" ]; then
        EXPECT_ID="$1"
      else
        die "只接受 <base-url> 與一個 model id（多餘：$1）"
      fi
      shift ;;
  esac
done

[ -n "$BASE_RAW" ] || die "需要 <base-url>（用 --help 看用法）"
command -v curl >/dev/null 2>&1 || die "找不到 curl"
command -v python3 >/dev/null 2>&1 || die "找不到 python3"

BASE="${BASE_RAW%/}"
case "$BASE" in */v1) ;; *) BASE="$BASE/v1" ;; esac
AUTH=()
[ -n "$TOKEN" ] && AUTH=(-H "Authorization: Bearer $TOKEN")

TMPD="$(mktemp -d 2>/dev/null || echo "/tmp/verify-model.$$")"
cleanup() { [ -n "$TMPD" ] && rm -rf "$TMPD"; }
trap cleanup EXIT
MODELS_JSON="$TMPD/models.json"
CHAT_JSON="$TMPD/chat.json"

# ==== 輸出 ====
# hr <title>
# 目的：輸出區塊標題。
hr() { echo "── $* ────────────────────────────"; }

# ok/bad <message>
# 目的：輸出單項結果；bad 會設定 FAIL=1。
ok()  { echo "  ✅ $*"; }
bad() { echo "  ❌ $*"; FAIL=1; }
FAIL=0

echo "端點：$BASE"
[ -n "$TOKEN" ] && echo "憑據：Bearer（已提供）" || echo "憑據：匿名"

hr "① /v1/models（權威的 served model id）"
code="$(curl -sk -m 20 -o "$MODELS_JSON" -w '%{http_code}' "${AUTH[@]}" "$BASE/models")" || code="000"
if [ "$code" != "200" ]; then
  bad "HTTP $code（401/403 = 需要 token；000 = 連不上/DNS）"
else
  ids="$(python3 - "$MODELS_JSON" <<'PY' 2>/dev/null || true
import json
import sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    raise SystemExit(0)
print(" ".join(m.get("id", "") for m in d.get("data", []) if m.get("id")))
PY
)"
  if [ -n "$ids" ]; then
    ok "HTTP 200，model id = $ids"
  else
    bad "HTTP 200 但沒有 data[].id"
  fi
  [ -n "$EXPECT_ID" ] || EXPECT_ID="$(printf '%s' "$ids" | awk '{print $1}')"
  if [ -n "$EXPECT_ID" ]; then
    case " $ids " in
      *" $EXPECT_ID "*) ok "model id 符合：$EXPECT_ID" ;;
      *) bad "端點沒有 model id '$EXPECT_ID'（實際：$ids）→ 請求會 404" ;;
    esac
  fi
fi

hr "② chat/completions（必須回非空自然語言）"
body="$(python3 - "${EXPECT_ID:-model}" <<'PY' 2>/dev/null
import json
import sys
print(json.dumps({
    "model": sys.argv[1],
    "messages": [{"role": "user", "content": "Say hello in 5 words."}],
    "max_tokens": 32,
}))
PY
)" || die "無法建立 chat request body"
res="$(curl -sk -m 180 -o "$CHAT_JSON" -w '%{http_code} %{time_total}' "${AUTH[@]}" \
        -X POST "$BASE/chat/completions" -H 'Content-Type: application/json' -d "$body")" || res="000 0"
code="${res%% *}"; t="${res##* }"
if [ "$code" != "200" ]; then
  detail="$( [ -s "$CHAT_JSON" ] && head -c 160 "$CHAT_JSON" | tr '\n' ' ' )"
  bad "HTTP $code（${t}s）$detail"
else
  content="$(python3 - "$CHAT_JSON" <<'PY' 2>/dev/null || true
import json
import sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    raise SystemExit(0)
print((d.get("choices") or [{}])[0].get("message", {}).get("content", "") or "")
PY
)"
  if [ -n "$(printf '%s' "$content" | tr -d '[:space:]')" ]; then
    ok "HTTP 200（${t}s）content=\"$(printf '%s' "$content" | head -c 80)\""
  else
    bad "HTTP 200 但 content 是空的（${t}s）→ 不能拿來驗護欄"
  fi
fi

hr "結果"
if [ "$FAIL" -eq 0 ]; then
  echo "  ✅ 可用｜model-id=${EXPECT_ID:-?}｜base=$BASE"
  echo "  → 可直接當護欄的 model-base-url / model-id"
  exit 0
fi
echo "  ❌ 不可用（見上方 ❌ 項）"
exit 1
