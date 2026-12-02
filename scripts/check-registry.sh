#!/usr/bin/env bash
# check-registry.sh — 確認 Model Registry 從 Pipeline 命名空間是否真的可達
#
# 目的：
#   把 DNS / TCP / TLS / HTTP 四層分開探測，避免只看到 HTTP 000 而無法判斷
#   是 DNS、NetworkPolicy、TLS 或服務沒有後端。
#
# 使用方式：
#   bash scripts/check-registry.sh
#   REG_NS=rhoai-model-registries REG_SVC=user-registry bash scripts/check-registry.sh
#   PROBE_NS=modelops-pipelines bash scripts/check-registry.sh
#   bash scripts/check-registry.sh --help
#
# 參數（皆為環境變數）：
#   REG_NS            Model Registry namespace；預設 rhoai-model-registries。
#   REG_SVC           Service 名稱；預設 user-registry。
#   REG_PORT          Service port；預設 8443。
#   PROBE_NS          探測來源 namespace；預設 modelops-pipelines。
#   ROUTE_NAME        Route 名稱；預設 <REG_SVC>-https。
#   TOKEN_SECRET      <ns>/<secret>；預設 modelops-pipelines/evalhub-token。
#   PATH_UNDER_TEST   探測路徑；預設 /api/model_registry/v1alpha3/registered_models。
#   -h, --help        顯示本 header；不做認證。
#   本腳本不接受其他 CLI 參數。
#
# 認證：
#   沿用既有 oc session（不支援 --server / --token）。
#
# 依賴：
#   oc、curl image（curlimages/curl:latest，於 Pod 內執行）、base64、tr、wc。
#
# 副作用：
#   以 `oc run --rm` 在 PROBE_NS 建立短命 curl Pod；結束後自動刪除。
#   其餘為唯讀查詢。
#
# 退出碼：
#   0 = Registry 可用（HTTP 200）；1 = 不可用、需 token、查詢失敗或參數錯誤。
#
# 相關文件：
#   scripts/README.md 的腳本清單
#   docs/design/script-standards.md
set -uo pipefail

REG_NS="${REG_NS:-rhoai-model-registries}"
REG_SVC="${REG_SVC:-user-registry}"
REG_PORT="${REG_PORT:-8443}"
PROBE_NS="${PROBE_NS:-modelops-pipelines}"
TOKEN_SECRET="${TOKEN_SECRET:-modelops-pipelines/evalhub-token}"
PATH_UNDER_TEST="${PATH_UNDER_TEST:-/api/model_registry/v1alpha3/registered_models}"

# ==== 參數解析 ====
# 目的：本腳本以環境變數設定；只接受 --help，其他參數直接 FAIL。
case "${1:-}" in
  '') ;;
  -h|--help) awk 'NR>1 { if ($0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
  *) echo "未知參數：$1（本腳本以環境變數設定；用 --help 看用法）" >&2; exit 1 ;;
esac

command -v oc >/dev/null 2>&1 || { echo "ERROR: 找不到 oc" >&2; exit 1; }

# ==== 入口選擇 ====
# 目的：優先走 Route；Route 不存在才退回 Service DNS。
HOST="${REG_SVC}.${REG_NS}.svc.cluster.local"
# ⚠️ Registry 的 NetworkPolicy 只放行 router（策略名就叫 *-https-route），
#    從其他命名空間直連 ClusterIP 會 timeout。所以優先走 Route，直連只作為 fallback。
ROUTE_NAME="${ROUTE_NAME:-${REG_SVC}-https}"
reg_host="$(oc get route "$ROUTE_NAME" -n "$REG_NS" -o jsonpath='{.spec.host}' 2>/dev/null || true)"
if [ -n "$reg_host" ]; then
  URL="https://${reg_host}${PATH_UNDER_TEST}"; VIA="route($reg_host)"
else
  URL="https://${HOST}:${REG_PORT}${PATH_UNDER_TEST}"; VIA="service($HOST:$REG_PORT)"
fi

# hr
# 目的：輸出固定長度的分隔線。
hr() { printf '%s\n' "------------------------------------------------------------"; }

echo "== Model Registry 可達性檢查 =="
echo "  服務   : $REG_NS/$REG_SVC:$REG_PORT"
echo "  來源   : $PROBE_NS（Pipeline 執行的地方）"
echo "  入口   : $VIA"
echo "  URL    : $URL"

# ==== 檢查 ====
# ── 1. 服務與後端（叢集側事實）─────────────────────────────────────
hr
echo "[1] Service / Endpoints"
oc get svc "$REG_SVC" -n "$REG_NS" \
  -o jsonpath='  ports : {range .spec.ports[*]}{.name}={.port}/{.protocol} {end}' 2>/dev/null || echo "  （讀不到 svc）"
echo
eps_ok=true
if ! eps="$(oc get endpoints "$REG_SVC" -n "$REG_NS" \
    -o jsonpath='{range .subsets[*].addresses[*]}{.ip}{" "}{end}' 2>/dev/null)"; then
  eps_ok=false
  echo "  backends: 查詢失敗（無法判定是沒有後端或 API 錯誤）"
elif [ -n "$eps" ]; then
  echo "  backends: $eps"
else
  echo "  backends: （空 → 服務沒有可用後端，這就已經是根因）"
fi

# ── 2. NetworkPolicy（是否擋跨命名空間）─────────────────────────────
hr
echo "[2] NetworkPolicy"
nps_ok=true
if ! nps_raw="$(oc get networkpolicy -n "$REG_NS" -o name 2>&1)"; then
  nps_ok=false
  echo "  NetworkPolicy 查詢失敗：$(printf '%s' "$nps_raw" | head -1)"
else
  nps="$(printf '%s\n' "$nps_raw" | grep -c . || true)"
  if [ "$nps" = "0" ]; then
    echo "  （無）→ 不是 NetworkPolicy 造成的"
  else
    printf '%s\n' "$nps_raw" | sed 's/^/  /'
    echo "  ⚠️ 有 policy；若探測失敗，先看 ingress 是否允許 $PROBE_NS"
  fi
fi

# ── 3. 從 Pipeline 命名空間實測（匿名）─────────────────────────────
hr
echo "[3] 從 $PROBE_NS 匿名探測（--max-time 8，避免掛住）"
PROBE_ANON="regprobe-anon-$$-$RANDOM"
anon="$(oc run "$PROBE_ANON" -n "$PROBE_NS" --rm -i --restart=Never \
          --image=curlimages/curl:latest --quiet -- \
          curl -sk --max-time 8 -o /dev/null -w '%{http_code}' "$URL" 2>/dev/null | tr -d '\r\n ')"
[ -z "$anon" ] && anon="000"
echo "  HTTP $anon"

# ── 4. 帶 token 再探一次（區分 401 與 000）──────────────────────────
hr
tok=""
if [ -n "$TOKEN_SECRET" ]; then
  tns="${TOKEN_SECRET%%/*}"; tname="${TOKEN_SECRET##*/}"
  tok="$(oc get secret "$tname" -n "$tns" -o jsonpath='{.data.token}' 2>/dev/null | base64 -d || true)"
fi
auth_code=""
if [ -n "$tok" ]; then
  echo "[4] 帶 token 再探（$TOKEN_SECRET）"
  PROBE_AUTH="regprobe-auth-$$-$RANDOM"
  auth_code="$(oc run "$PROBE_AUTH" -n "$PROBE_NS" --rm -i --restart=Never \
                --image=curlimages/curl:latest --quiet \
                --env="TOKEN=$tok" -- \
                sh -c 'curl -sk --max-time 8 -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $TOKEN" "$0"' \
                "$URL" 2>/dev/null | tr -d '\r\n ')"
  [ -z "$auth_code" ] && auth_code="000"
  echo "  HTTP $auth_code"
else
  echo "[4] 跳過（讀不到 token secret $TOKEN_SECRET）"
fi

# ==== 判定與退出碼 ====
# 目的：200 → 0；401/403、000 或非預期 → 1，方便 Pipeline 判斷是否可跑。
hr
echo "結論"
case "$anon$auth_code" in
  *200*)
    echo "  ✅ Registry 可用（$([ "$anon" = "200" ] && echo 匿名即可 || echo 需帶 token)）"
    echo "     → registry-required 可設 true，直接跑 phase2-staging"
    exit 0 ;;
  *401*|*403*)
    echo "  🔑 連得到但被拒（HTTP $anon/$auth_code）→ 是鑑權問題，不是網路"
    echo "     → 把 registry-token-secret 指向有效 token；不用動 NetworkPolicy"
    exit 1 ;;
  000000|000*)
    if [ "$eps_ok" != true ]; then
      echo "  ❌ 無法判定後端狀態（endpoints 查詢失敗）→ 先確認 API 連線"
    elif [ -z "$eps" ]; then
      echo "  ❌ 服務沒有後端（endpoints 空）→ 先修 Registry 本身"
    else
      echo "  ❌ 從 $PROBE_NS 連不上（HTTP 000），但服務有後端"
      echo "     → 多半是 NetworkPolicy 或 TLS；跑下面這條看斷在哪一層："
      echo "       oc run regprobe -n $PROBE_NS --rm -i --restart=Never --image=curlimages/curl:latest -- \\"
      echo "         curl -skv --max-time 8 https://$HOST:$REG_PORT/ 2>&1 | tail -15"
    fi
    [ "$nps_ok" != true ] && echo "     → NetworkPolicy 查詢失敗，無法排除 policy 因素"
    echo "     → 現在別把 registry-required 設 true；保持 false 走 shadow（已可驗收）"
    exit 1 ;;
  *)
    echo "  ⚠️ 非預期回應（匿名=$anon 帶token=${auth_code:-n/a}）→ 人工確認"
    exit 1 ;;
esac
