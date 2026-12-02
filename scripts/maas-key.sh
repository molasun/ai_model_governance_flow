#!/usr/bin/env bash
# maas-key.sh — MaaS API key 的建立 / 查詢 / 撤銷 / 驗證
#
# 目的：
#   管理端點用 OIDC token 建立／列出／撤銷 API key；
#   模型端點用 MaaS API key 驗證 200/401。
#
# 使用方式：
#   bash scripts/maas-key.sh subs
#   bash scripts/maas-key.sh create --name demo-key --subscription <name>
#   bash scripts/maas-key.sh list
#   bash scripts/maas-key.sh revoke --id <key-id>
#   bash scripts/maas-key.sh test --model opt-125m-sim --key sk-oai-...
#   bash scripts/maas-key.sh test-unauth --model opt-125m-sim
#   bash scripts/maas-key.sh --help
#
# 子命令：
#   subs         列出可用訂閱（需 OIDC token）。
#   create       建立 API key；--subscription 必填。
#   list         列出既有 key（需 OIDC token）。
#   revoke       撤銷 key；--id 必填。
#   test         帶 API key 呼叫模型；--model / --key 必填。
#   test-unauth  匿名呼叫模型，預期 401/403；--model 必填。
#
# 參數：
#   --name <name>           create 的 key 名稱；預設 demo-key。
#   --id <id>               revoke 的 key id。
#   --model <name>          模型名稱（test / test-unauth）。
#   --key <sk-oai-...>      模型呼叫用 API key。
#   --subscription <name>   create 必填；key 只能存取該訂閱內模型。
#   --api <url>             管理端點；未給時掃 maas-api / maas Route。
#   --domain <host>         模型呼叫網域；未給時由 api host 推導。
#   --gateway-url <url>     直接指定模型位址。
#   --namespace <ns>        模型 namespace；預設 ai-staging。
#   --model-id <id>         request body 的 model 欄位；預設 facebook/opt-125m。
#   --via-pod               從叢集內發請求（避開本機代理/DNS）。
#   --probe-ns <ns>         probe Pod namespace；預設 modelops-pipelines。
#   --retries <n>           管理 API 5xx/000 重試次數；預設 3。
#   --repeat <n>            test 重複次數；預設 1。
#   -h, --help              顯示本 header。
#   未知參數或缺值會 FAIL 並以退出碼 1 結束。
#
# 環境變數：
#   MAAS_API / MAAS_DOMAIN / MODEL_NS / MODEL_ID
#   VIA_POD / PROBE_NS / REPEAT / RETRIES / SUBSCRIPTION
#
# 認證：
#   管理端點（subs/create/list/revoke）需要 `oc whoami -t`；
#   test / test-unauth 不需要 OIDC token。
#
# 依賴：
#   oc、curl、mktemp、rm、sed、awk、seq、sleep、tr、tail、cut、grep。
#
# 副作用：
#   create/revoke 會修改 MaaS API key；
#   --via-pod / test-unauth 會建立短命 probe Pod。
#
# 退出碼：
#   0 = 成功；1 = 參數錯誤、認證失敗、API 失敗或測試未達預期。
#
# 相關文件：
#   scripts/README.md 的腳本清單
#   docs/maas-api.md
#   docs/design/script-standards.md
set -uo pipefail

# ==== 設定 ====
CMD="${1:-}"; shift 2>/dev/null || true
KEY_NAME="demo-key"; KEY_ID=""; MODEL=""; API_KEY=""
SUBSCRIPTION="${SUBSCRIPTION:-}"
GW_URL=""; MODEL_NS="${MODEL_NS:-ai-staging}"
MODEL_ID="${MODEL_ID:-facebook/opt-125m}"
VIA_POD="${VIA_POD:-false}"; PROBE_NS="${PROBE_NS:-modelops-pipelines}"
REPEAT="${REPEAT:-1}"

# ==== 參數解析 ====
# die <message>
# 目的：輸出錯誤並以 1 結束。
die() { echo "ERROR: $1" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --name)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--name 需要一個名稱"
      KEY_NAME="$2"; shift 2 ;;
    --id)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--id 需要一個 key id"
      KEY_ID="$2"; shift 2 ;;
    --model)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--model 需要一個模型名稱"
      MODEL="$2"; shift 2 ;;
    --key)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--key 需要 sk-oai-... token"
      API_KEY="$2"; shift 2 ;;
    --api)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--api 需要一個 URL"
      MAAS_API="$2"; shift 2 ;;
    --domain)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--domain 需要一個 host"
      MAAS_DOMAIN="$2"; shift 2 ;;
    --gateway-url)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--gateway-url 需要一個 URL"
      GW_URL="$2"; shift 2 ;;
    --namespace)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--namespace 需要一個 namespace"
      MODEL_NS="$2"; shift 2 ;;
    --model-id)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--model-id 需要一個 model id"
      MODEL_ID="$2"; shift 2 ;;
    --subscription)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--subscription 需要一個訂閱名稱"
      SUBSCRIPTION="$2"; shift 2 ;;
    --via-pod)      VIA_POD="true"; shift ;;
    --retries)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--retries 需要 >= 1 的整數"
      RETRIES="$2"; shift 2 ;;
    --probe-ns)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--probe-ns 需要一個 namespace"
      PROBE_NS="$2"; shift 2 ;;
    --repeat)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--repeat 需要 >= 1 的整數"
      REPEAT="$2"; shift 2 ;;
    -h|--help)      awk 'NR>1 { if ($0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
    *) die "未知參數：$1（用 --help 看用法）" ;;
  esac
done

case "$REPEAT" in ''|*[!0-9]*) die "--repeat 需為 >= 1 的整數" ;; esac
[ "$REPEAT" -ge 1 ] || die "--repeat 需為 >= 1 的整數"
if [ -n "${RETRIES:-}" ]; then
  case "$RETRIES" in ''|*[!0-9]*) die "--retries 需為 >= 1 的整數" ;; esac
  [ "$RETRIES" -ge 1 ] || die "--retries 需為 >= 1 的整數"
fi
[ -n "$PROBE_NS" ] || die "--probe-ns 不可為空"
[ -n "$MODEL_NS" ] || die "--namespace 不可為空"

command -v oc >/dev/null 2>&1 || { echo "ERROR: 找不到 oc" >&2; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "ERROR: 找不到 curl" >&2; exit 1; }

# ── 解析 MaaS API 位址 ────────────────────────────────────────────────
# ⚠️ 常見誤用：`MAAS_API=...` 單獨一行是 shell 變數，**不會**傳給子行程。
#    要么 `export MAAS_API=...`，要么把賦值放在同一行，要么用 --api。
if [ -z "${MAAS_API:-}" ]; then
  # 這叢集的閘道 route 叫 `maas`（不是 `maas-api`）；兩者都找，優先 maas-api
  host="$(oc get route -A -o jsonpath='{range .items[?(@.metadata.name=="maas-api")]}{.spec.host}{"\n"}{end}' 2>/dev/null | head -1)"
  [ -z "$host" ] && host="$(oc get route -A -o jsonpath='{range .items[?(@.metadata.name=="maas")]}{.spec.host}{"\n"}{end}' 2>/dev/null | head -1)"
  [ -z "$host" ] && host="$(oc get route -A 2>/dev/null | awk '/maas/{print $3; exit}')"
  if [ -z "$host" ]; then
    echo "ERROR: 找不到 MaaS route。" >&2
    echo "       指定方式（三者擇一）：" >&2
    echo "         export MAAS_API=https://maas.apps.<cluster>     # 注意要 export" >&2
    echo "         MAAS_API=https://maas.apps.<cluster> $0 $CMD   # 同一行" >&2
    echo "         $0 $CMD --api https://maas.apps.<cluster>" >&2
    exit 1
  fi
  MAAS_API="https://$host"
fi
MAAS_API="${MAAS_API%/}"

# 模型呼叫網域：maas-api.apps.x → maas.apps.x（不是把前綴刪掉，那是另一台主機）
DOMAIN="${MAAS_DOMAIN:-$(printf '%s' "$MAAS_API" \
  | sed -e 's|^https\?://||' -e 's|/.*||' -e 's|^maas-api\.|maas.|')}"

# 只有管理端點（create/list/revoke）需要 OIDC token；
# test / test-unauth 用 MaaS API key 或根本不需要憑證，不該逼使用者 oc login。
# need_token
# 目的：取得 OIDC token 並存入 $TOK；取不到就 FAIL。
# 參數：無。
# 依賴：oc。
need_token() {
  TOK="$(oc whoami -t 2>/dev/null || true)"
  if [ -z "$TOK" ]; then
    echo "ERROR: 取不到 OIDC token（先 oc login）—— 管理端點需要它，模型呼叫則用 API key" >&2
    exit 1
  fi
}

# api <method> <path> [body]
# 目的：呼叫 MaaS 管理 API，對 5xx/000 重試。
# 參數：$1 = method；$2 = path；$3 = body（選配）。
# 輸出：response body + HTTP code。
# 依賴：curl、$MAAS_API / $TOK / ${RETRIES:-3}。
api() {  # api <method> <path> [body]
  local m="$1" p="$2" b="${3:-}" tries="${RETRIES:-3}" i=0 tmp code
  tmp="$(mktemp)"
  while [ "$i" -lt "$tries" ]; do
    i=$((i + 1))
    if [ -n "$b" ]; then
      code="$(curl -sk -m 30 -X "$m" "$MAAS_API$p" -H "Authorization: Bearer $TOK" \
                -H 'Content-Type: application/json' -d "$b" -o "$tmp" -w '%{http_code}')" || code="000"
    else
      code="$(curl -sk -m 30 -X "$m" "$MAAS_API$p" -H "Authorization: Bearer $TOK" \
                -o "$tmp" -w '%{http_code}')" || code="000"
    fi
    case "$code" in
      500|502|503|504|000)
        if [ "$i" -lt "$tries" ]; then
          # ⚠️ 這種 5xx 多半來自**網關本地回絕**（請求沒到 maas-api，實測後端日誌無記錄），
          #    重試是安全的；若真的已在後端建立，會多出一把同名 key（用 list 可清）。
          echo "   （HTTP $code 來自網關，第 $i/$tries 次 → 2s 後重試）" >&2
          sleep 2; continue
        fi ;;
    esac
    break
  done
  cat "$tmp"; echo; echo "HTTP $code"
  rm -f "$tmp"
}

# 模型對外位址：優先 --gateway-url，其次讀平台宣告的 status.url，最後才退回 /llm/<model>
# ⚠️ 硬編碼 /llm/<model> 在部分部署上是錯的（本叢集實測是 /ai-staging/<model>，打 /llm 會 503）
# resolve_gateway
# 目的：決定模型呼叫位址，優先 --gateway-url，其次 LLMInferenceService.status.url。
# 輸出：設定全域 $GW。
# 依賴：oc、$MODEL / $MODEL_NS / $DOMAIN。
resolve_gateway() {
  if [ -n "$GW_URL" ]; then GW="${GW_URL%/}"; return 0; fi
  local surl
  surl="$(oc get llminferenceservice "$MODEL" -n "$MODEL_NS" -o jsonpath='{.status.url}' 2>/dev/null || true)"
  if [ -n "$surl" ]; then
    GW="${surl/http:/https:}"; GW="${GW%/}"
  else
    GW="https://$DOMAIN/llm/$MODEL"
    echo "WARN: 讀不到 LLMInferenceService/$MODEL（ns=$MODEL_NS）的 status.url" >&2
    echo "      退回 https://$DOMAIN/llm/$MODEL —— 部分部署會回 503，可用 --gateway-url 指定" >&2
  fi
}

# ==== 子命令 ====
# 目的：依 CMD 執行管理 API 或模型呼叫測試。
case "$CMD" in
  subs)
    need_token
    echo "== 可用訂閱（key 只能存取所屬訂閱內的模型）=="
    api GET /maas-api/v1/subscriptions
    echo ""
    echo "建立 key 時請帶 --subscription <上面其中一個>（本專案模型對應 opt-125m-sim-basic）"
    echo "若清單裡沒有你要的模型：訂閱的 spec.owner（groups/users）不含你 →"
    echo "  把你的身份加進 MaaSAuthPolicy/MaaSSubscription 的 subjects（或重跑 publish-maas 時帶 maas-subjects）"
    ;;
  create)
    need_token
    if [ -z "$SUBSCRIPTION" ]; then
      echo "ERROR: 缺少 --subscription（key 只能存取該訂閱內的模型）" >&2
      echo "       先跑 $0 subs 看有哪些；本專案模型通常對應 opt-125m-sim-basic" >&2
      exit 1
    fi
    echo "== 建立 API key（name=$KEY_NAME, subscription=$SUBSCRIPTION）=="
    api POST /maas-api/v1/api-keys "{\"name\":\"$KEY_NAME\",\"subscription\":\"$SUBSCRIPTION\"}"
    echo ""
    echo "提示：回應裡的 key 只會顯示這一次，請立刻寫進 Secret："
    echo "  oc create secret generic maas-api-key -n <ns> --from-literal=key='sk-oai-...' --dry-run=client -o yaml | oc apply -f -"
    ;;
  list)
    need_token
    echo "== 現有 API key =="
    api POST /maas-api/v1/api-keys/search '{}'
    ;;
  revoke)
    need_token
    [ -z "$KEY_ID" ] && { echo "ERROR: 需要 --id（先用 list 查）" >&2; exit 1; }
    echo "== 撤銷 API key（id=$KEY_ID）=="
    api DELETE "/maas-api/v1/api-keys/$KEY_ID"
    ;;
  test)
    [ -z "$MODEL" ] && { echo "ERROR: 需要 --model" >&2; exit 1; }
    [ -z "$API_KEY" ] && { echo "ERROR: 需要 --key sk-oai-..." >&2; exit 1; }
    resolve_gateway
    BODY="{\"model\":\"$MODEL_ID\",\"messages\":[{\"role\":\"user\",\"content\":\"ping\"}],\"max_tokens\":8}"
    echo "== 帶 key 呼叫 $MODEL → $GW/v1（body model=$MODEL_ID，重複 $REPEAT 次）$([ "$VIA_POD" = "true" ] && echo ' [via pod]') =="
    RESULTS=""
    if [ "$VIA_POD" = "true" ]; then
      # 一個 pod 內連打（避免每次重建 pod 的延遲），逐行輸出 "RESULT <code>"
      pod="maas-key-probe-$$-$RANDOM"
      oc run "$pod" -n "$PROBE_NS" --restart=Never --image=curlimages/curl:latest \
        --env="K=$API_KEY" --env="U=$GW/v1" --env="BODY=$BODY" --env="N=$REPEAT" \
        -- sh -c '
          i=0
          while [ "$i" -lt "$N" ]; do
            code=$(curl -sk -m 30 -o /tmp/o.json -w "%{http_code}" -X POST "$U/chat/completions" \
              -H "Authorization: Bearer $K" -H "Content-Type: application/json" -d "$BODY")
            echo "RESULT $code"
            i=$((i + 1))
          done
        ' >/dev/null 2>&1
      for _ in $(seq 1 25); do
        ph="$(oc get pod "$pod" -n "$PROBE_NS" -o jsonpath='{.status.phase}' 2>/dev/null)"
        { [ "$ph" = "Succeeded" ] || [ "$ph" = "Failed" ]; } && break
        sleep 3
      done
      RESULTS="$(oc logs "$pod" -n "$PROBE_NS" 2>/dev/null | sed -n 's/^RESULT //p')"
      oc delete pod "$pod" -n "$PROBE_NS" --ignore-not-found >/dev/null 2>&1
    else
      RESULTS="$(for _ in $(seq 1 "$REPEAT"); do
        curl -sk -m 30 -o /dev/null -w '%{http_code}\n' -X POST "$GW/v1/chat/completions" \
          -H "Authorization: Bearer $API_KEY" -H 'Content-Type: application/json' -d "$BODY"
      done)"
    fi

    ok=0; bad=0; badcodes=""
    for c in $RESULTS; do
      if [ "$c" = "200" ]; then ok=$((ok + 1)); else bad=$((bad + 1)); badcodes="$badcodes $c"; fi
    done
    echo "  結果：$ok/$((ok + bad)) 次 200${badcodes:+（其餘：$badcodes）}"
    if [ "$bad" -eq 0 ] && [ "$ok" -gt 0 ]; then
      echo "OK: 服務可用"
      exit 0
    fi
    if [ "$ok" -gt 0 ]; then
      echo "WARN: 間歇性失敗 —— 剛改過訂閱/策略時，網關 WASM 設定需要幾十秒收斂；稍後重跑" >&2
    else
      echo "FAIL: 全部非 200 —— 檢查 /v1/subscriptions 是否含該模型、key 是否綁對訂閱" >&2
    fi
    exit 1
    ;;
  test-unauth)
    [ -z "$MODEL" ] && { echo "ERROR: 需要 --model" >&2; exit 1; }
    resolve_gateway
    BODY="{\"model\":\"$MODEL_ID\",\"messages\":[{\"role\":\"user\",\"content\":\"ping\"}],\"max_tokens\":1}"
    echo "== 匿名呼叫 $MODEL → $GW/v1（應回 401/403）$([ "$VIA_POD" = "true" ] && echo ' [via pod]') =="
    if [ "$VIA_POD" = "true" ]; then
      code="$(oc run "maas-key-unauth-$$-$RANDOM" -n "$PROBE_NS" --rm -i --restart=Never --image=curlimages/curl:latest \
                --env="U=$GW/v1" --env="BODY=$BODY" -- \
                sh -c 'curl -sk -m 30 -o /dev/null -w "%{http_code}" -X POST "$U/chat/completions" -H "Content-Type: application/json" -d "$BODY"')" || code="000"
      code="$(printf '%s' "$code" | tr -dc '0-9' | tail -c 3)"
    else
      code="$(curl -sk -m 30 -o /dev/null -w '%{http_code}' \
                -X POST "$GW/v1/chat/completions" \
                -H 'Content-Type: application/json' -d "$BODY")" || code="000"
    fi
    case "$code" in
      401|403) echo "HTTP $code → 正確（入口受保護）"; exit 0 ;;
      200)     echo "HTTP 200 → **危險**：匿名可呼叫，policy 沒生效"; exit 1 ;;
      *)       echo "HTTP $code → 非預期（路由未收斂？先確認 ModelRef Ready）"; exit 1 ;;
    esac
    ;;
  ""|-h|--help)
    # 印出檔頭註解（shebang + 連續 # 行），不必維護行號
    awk 'NR==1 || /^#/ {print; next} {exit}' "$0"
    ;;
  *)
    echo "未知子命令：$CMD（subs|create|list|revoke|test|test-unauth）" >&2; exit 1 ;;
esac
