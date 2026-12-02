#!/usr/bin/env bash
# eval-job-status.sh — 對執行中的 EvalHub job 做一次狀態檢查
#
# 目的：
#   查看 GuideLLM 階段、adapter Pod、實際 profile、results 目錄與模型端流量。
#
# 使用方式：
#   bash scripts/Pipeline/eval-job-status.sh
#   bash scripts/Pipeline/eval-job-status.sh 3dcf3185
#   bash scripts/Pipeline/eval-job-status.sh --help
#
# 參數：
#   <job-prefix>    job UUID 的前 8 碼或全碼；未給時取清單第一個。
#   -h, --help      顯示本 header；不做認證。
#   只接受一個 job 前綴；其他參數／多餘參數會 FAIL。
#
# 環境變數：
#   EVALHUB_URL   EvalHub API URL；預設叢集內 service。
#   TENANT        X-Tenant；預設 evalhub。
#   NS            helper Pod namespace；預設 modelops-pipelines。
#   EVALHUB_NS    adapter Pod namespace；預設 evalhub。
#
# 認證：
#   需要已登入的 oc session；helper Pod 使用 host 的 oc exec，不把 token 寫進 Pod。
#
# 依賴：
#   oc；helper Pod 使用 curlimages/curl。
#
# 副作用：
#   在 NS 建立一個 sleep helper Pod，離開時刪除；只讀 EvalHub API 與 Pod 日誌。
#
# 退出碼：
#   0 = 檢查完成；1 = 參數錯誤、未登入、helper Pod 建立失敗或查不到 job。
#
# 相關文件：
#   scripts/README.md 的 Pipeline 操作入口
#   docs/design/script-standards.md
set -uo pipefail

# ==== 設定與參數解析 ====
EVALHUB_URL="${EVALHUB_URL:-https://evalhub.evalhub.svc.cluster.local:8443}"
TENANT="${TENANT:-evalhub}"
NS="${NS:-modelops-pipelines}"
EVALHUB_NS="${EVALHUB_NS:-evalhub}"
BASE="${EVALHUB_URL%/}/api/v1/evaluations"

case "${1:-}" in
  '') WANT="" ;;
  -h|--help) awk 'NR>1 { if ($0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
  --*) echo "未知參數：$1（用 --help 看用法）" >&2; exit 1 ;;
  *) WANT="$1" ;;
esac
[ $# -le 1 ] || { echo "只接受一個 job 前綴（多餘參數：${*:2}）" >&2; exit 1; }
[ -n "$EVALHUB_URL" ] || { echo "EVALHUB_URL 不可為空" >&2; exit 1; }
[ -n "$TENANT" ] || { echo "TENANT 不可為空" >&2; exit 1; }
[ -n "$NS" ] || { echo "NS 不可為空" >&2; exit 1; }
[ -n "$EVALHUB_NS" ] || { echo "EVALHUB_NS 不可為空" >&2; exit 1; }

command -v oc >/dev/null || { echo "找不到 oc" >&2; exit 1; }
TOK="$(oc whoami -t)" || { echo "請先 oc login" >&2; exit 1; }
[ -n "$TOK" ] || { echo "取不到 token，請先 oc login" >&2; exit 1; }

# ==== helper Pod ====
POD="job-status-$$"
# cleanup
# 目的：trap 時強制刪除 helper Pod。
cleanup() { oc delete pod "$POD" -n "$NS" --ignore-not-found --wait=false --grace-period=0 --force >/dev/null 2>&1; }
trap cleanup EXIT INT TERM
oc delete pod "$POD" -n "$NS" --ignore-not-found --wait=false >/dev/null 2>&1
oc run "$POD" -n "$NS" --restart=Never --image=curlimages/curl --command -- sleep 300 >/dev/null 2>&1 \
  || { echo "建立 helper pod 失敗" >&2; exit 1; }
oc wait --for=condition=Ready "pod/$POD" -n "$NS" --timeout=60s >/dev/null 2>&1 || true

RF="$(mktemp)" || { echo "無法建立暫存檔" >&2; exit 1; }
trap 'rm -f "$RF"; cleanup' EXIT INT TERM
CODE=""

# req <url>
# 目的：由 helper Pod 呼叫 EvalHub API，body 寫入 $RF。
# 輸出：設定 $CODE。
# 依賴：oc、$POD / $TOK / $TENANT。
req() {
  local u="$1"
  CODE="$(oc exec -n "$NS" "$POD" -- curl -sk -m 30 -o /tmp/r.json -w '%{http_code}' "$u" \
            -H "Authorization: Bearer $TOK" -H "X-Tenant: $TENANT" 2>/dev/null)"
  oc exec -n "$NS" "$POD" -- cat /tmp/r.json >"$RF" 2>/dev/null
}

# jstr <key>
# 目的：從 stdin 取第一個字串欄位。
jstr() { grep -o "\"$1\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" | head -1 | sed -e 's/^[^:]*:[[:space:]]*"//' -e 's/"$//'; }

# jnum <key>
# 目的：從 stdin 取第一個數字欄位。
jnum() { grep -o "\"$1\"[[:space:]]*:[[:space:]]*[0-9.eE+-]*" | head -1 | sed 's/.*:[[:space:]]*//'; }

# ==== 檢查 ====
# ── 1. 找 job ──────────────────────────────────────────────────────
req "$BASE/jobs"; LIST="$(cat "$RF")"
if [ "$CODE" != "200" ]; then
  echo "查不到 job 清單（HTTP $CODE）：檢查 EVALHUB_URL / token / tenant" >&2
  exit 1
fi
ALL_IDS="$(printf '%s' "$LIST" | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | awk '!s[$0]++')"
if [ -z "$WANT" ]; then
  JOB="$(printf '%s\n' "$ALL_IDS" | head -1)"
else
  JOB="$(printf '%s\n' "$ALL_IDS" | grep -F -- "$WANT" | head -1)"
fi
[ -z "$JOB" ] && { echo "找不到符合 '$WANT' 的 job" >&2; exit 1; }
SHORT="${JOB:0:8}"

echo "== job $JOB =="

# ── 2. EvalHub 端狀態 ──────────────────────────────────────────────
req "$BASE/jobs/$JOB"; B="$(cat "$RF")"
if [ -z "$B" ]; then
  echo "  ✗ API 沒有回應內容（HTTP ${CODE:-?}）→ 等一下再試，或看 evalhub 是否重啟中" >&2
else
  echo "  state   : $(printf '%s' "$B" | jstr state)"
  echo "  phase   : $(printf '%s' "$B" | jstr phase)"
  echo "  progress: $(printf '%s' "$B" | jnum progress)   updated_at: $(printf '%s' "$B" | jstr updated_at)"
  err="$(printf '%s' "$B" | jstr error)"
  [ -n "$err" ] && echo "  error   : $err"
  prof="$(printf '%s' "$B" | grep -o '"type"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')"
  [ -n "$prof" ] && echo "  profile : $prof（payload 的可能被 benchmark 定義覆蓋）"
fi

# ── 3. adapter pod ────────────────────────────────────────────────
PODNAME="$(oc get pods -n "$EVALHUB_NS" -o name 2>/dev/null | sed 's|^pod/||' | grep -F -- "$SHORT" | head -1)"
echo
echo "== adapter pod =="
if [ -z "$PODNAME" ]; then
  echo "  沒有對應的 pod（$SHORT）→ 可能還在 pull 6.6GB 映像、已結束被回收、或名稱不含 job 前 8 碼"
  echo "  檢查：oc get pods -n $EVALHUB_NS --sort-by=.metadata.creationTimestamp | tail -5"
  echo "        oc get events -n $EVALHUB_NS --sort-by=.lastTimestamp | grep -i $SHORT"
else
  echo "  pod     : $PODNAME"
  oc get pod "$PODNAME" -n "$EVALHUB_NS" \
    -o custom-columns='PHASE:.status.phase,START:.status.startTime,RESTARTS:.status.containerStatuses[*].restartCount,NODE:.spec.nodeName' --no-headers 2>/dev/null | sed 's/^/  /'
  # 容器狀態（找出 Waiting/Terminated 的原因，例如 OOMKilled）
  oc get pod "$PODNAME" -n "$EVALHUB_NS" \
    -o jsonpath='{range .status.containerStatuses[*]}  {.name}: ready={.ready} restarts={.restartCount} {.state}{"\n"}{end}' 2>/dev/null | head -6
  # CPU / MEM：非 0 就是真的在算
  oc adm top pod "$PODNAME" -n "$EVALHUB_NS" --no-headers 2>/dev/null | sed 's/^/  top: /' \
    || oc top pod "$PODNAME" -n "$EVALHUB_NS" --no-headers 2>/dev/null | sed 's/^/  top: /' \
    || echo "  top: （metrics 取不到，略）"

  echo "-- adapter 日誌最後 12 行（GuideLLM 只在階段轉換輸出，靜默是正常的）--"
  oc logs -n "$EVALHUB_NS" "$PODNAME" -c adapter --tail=12 2>/dev/null | sed 's/^/  /' \
    || oc logs -n "$EVALHUB_NS" "$PODNAME" --tail=12 2>/dev/null | sed 's/^/  /'

  echo "-- 它實際下的 guidellm 指令（決定真正負載的是這行）--"
  oc logs -n "$EVALHUB_NS" "$PODNAME" -c adapter 2>/dev/null | grep -m1 'Running command:' | sed 's/^/  /' \
    || echo "  （取不到；可能日誌已被輪替）"

  echo "-- results 目錄（檔案在評測結束才寫入）--"
  DIRS="$(oc exec -n "$EVALHUB_NS" "$PODNAME" -c adapter -- sh -c 'ls -d /tmp/guidellm_results_* 2>/dev/null' 2>/dev/null)"
  if [ -n "$DIRS" ]; then
    printf '%s\n' "$DIRS" | while read -r d; do
      [ -z "$d" ] && continue
      echo "  $d:"
      oc exec -n "$EVALHUB_NS" "$PODNAME" -c adapter -- sh -c "ls -l $d 2>/dev/null | tail -6" 2>/dev/null | sed 's/^/    /'
    done
  else
    echo "  （取不到，容器可能沒有 sh 或目錄不存在）"
  fi

  echo "-- 容器內訊號（有沒有在送請求）--"
  oc exec -n "$EVALHUB_NS" "$PODNAME" -c adapter -- sh -c \
    'echo "  對 sidecar(8080) 的連線數: $(ss -tn 2>/dev/null | grep -c ":8080")"; ps -eo pcpu,etime,args 2>/dev/null | grep -m2 "[g]uidellm"' \
    2>/dev/null || echo "  （取不到；容器可能沒有 ss/ps）"
fi

# ── 4. 模型端是否真的被打 ──────────────────────────────────────────
echo
echo "== 模型端：sidecar 代理日誌（方案 B／外部模型唯一可信的流量證據）=="
sc5=0; sc30=0
if [ -n "${PODNAME:-}" ]; then
  sc5="$(oc logs -n "$EVALHUB_NS" "$PODNAME" -c sidecar --since=5s 2>/dev/null | grep -ciE 'chat/completions|POST /v1|upstream' || true)"
  sc30="$(oc logs -n "$EVALHUB_NS" "$PODNAME" -c sidecar --since=30s 2>/dev/null | grep -ciE 'chat/completions|POST /v1|upstream' || true)"
  echo "  最近 5s: ${sc5:-0} 筆    最近 30s: ${sc30:-0} 筆"
  echo "  -- sidecar 最後 5 行 --"
  oc logs -n "$EVALHUB_NS" "$PODNAME" -c sidecar --tail=5 2>/dev/null | sed 's/^/    /' \
    || echo "    （取不到 sidecar 日誌；容器名可能不是 sidecar）"

  echo "  -- sidecar 狀態碼分佈（整個 job；全 200 但 0 output tokens = 模型回空）--"
  oc logs -n "$EVALHUB_NS" "$PODNAME" -c sidecar 2>/dev/null \
    | grep -o '"status":[0-9]*' | sort | uniq -c | sed 's/^/    /' \
    || echo "    （取不到）"
else
  echo "  （沒有 pod，略）"
fi

# ==== 判定 ====
echo
echo "== 判定 =="
if [ "${sc5:-0}" -gt 0 ]; then
  echo "  ✓ GuideLLM 正在打模型（sidecar ${sc5} 筆/5s）→ 在跑，只是沒有進度條、EvalHub phase 也不會細分"
elif [ -n "${PODNAME:-}" ]; then
  echo "  ✗ sidecar 近 5s 沒有請求（外部模型不經 bridge，sidecar 是唯一流量證據）"
  echo "    改用容器內訊號確認（在 adapter pod 裡執行）："
  echo "      ss -tn | grep 8080 | wc -l          # 對 sidecar 的連線數，>0 代表有在送"
  echo "      ps -eo pcpu,etime,args | grep guidellm"
  echo "      top -b -n1 | head -12"
else
  echo "  ✗ 沒有 pod，也查不到流量 → 已結束或被回收"
fi
echo
echo "  取消（會讓 job 變 cancelled，之後 adapter 事件全 409；確定不要這次結果再執行）："
echo "    curl -sk -X DELETE $BASE/jobs/$JOB -H 'Authorization: Bearer <token>' -H 'X-Tenant: $TENANT'"
