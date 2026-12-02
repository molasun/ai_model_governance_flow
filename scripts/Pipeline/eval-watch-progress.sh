#!/usr/bin/env bash
# eval-watch-progress.sh — 觀察 EvalHub 評測的過程
#
# 目的：
#   看 job 的 state/phase 與 adapter sidecar 的請求量，判斷評測是否真的在跑。
#
# 使用方式：
#   bash scripts/Pipeline/eval-watch-progress.sh
#   bash scripts/Pipeline/eval-watch-progress.sh --wait
#   bash scripts/Pipeline/eval-watch-progress.sh <job-id>
#   bash scripts/Pipeline/eval-watch-progress.sh --list
#   bash scripts/Pipeline/eval-watch-progress.sh <job-id> 5
#   bash scripts/Pipeline/eval-watch-progress.sh --help
#
# 參數：
#   <job-id>       job UUID 前 8 碼或全碼；未給時挑最新 running/pending。
#   --wait, -w     沒有 running/pending 時等待新 job。
#   --list, -l     只列出最近 job。
#   <interval>     取樣秒數；預設 10，必須是 >= 1 的整數。
#   -h, --help     顯示本 header；不做認證。
#   其他選項／多餘參數會 FAIL。
#
# 環境變數：
#   NS             helper Pod namespace；預設 modelops-pipelines。
#   EVALHUB_NS     adapter Pod namespace；預設 evalhub。
#   EVALHUB_URL    EvalHub API URL。
#   TENANT         X-Tenant；預設 evalhub。
#   WAIT_SECONDS   --wait 的上限秒數；預設 180，必須是 >= 1 的整數。
#
# 認證：
#   需要已登入的 oc session；token 會傳給 helper Pod。
#
# 依賴：
#   oc、python3；helper Pod 使用 curlimages/curl。
#
# 副作用：
#   建立短命 helper Pod，離開時刪除。
#
# 退出碼：
#   0 = 列出或觀察完成；1 = 參數錯誤、未登入、無法建立 helper Pod 或沒有 job。
#
# 相關文件：
#   scripts/README.md 的 Pipeline 操作入口
#   docs/design/script-standards.md
set -uo pipefail

# ==== 設定與參數解析 ====
NS="${NS:-modelops-pipelines}"
EVALHUB_NS="${EVALHUB_NS:-evalhub}"
EVALHUB_URL="${EVALHUB_URL:-https://evalhub.evalhub.svc.cluster.local:8443/api/v1/evaluations}"
TENANT="${TENANT:-evalhub}"
WAIT_SECONDS="${WAIT_SECONDS:-180}"

# die <message>
# 目的：輸出錯誤並以 1 結束。
die() { echo "ERROR: $1" >&2; exit 1; }

case "${1:-}" in
  -h|--help) awk 'NR>1 { if ($0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
  --list|-l)
    [ $# -le 1 ] || die "$1 不接受額外參數"
    ARG1="--list"; INTERVAL=10 ;;
  --wait|-w)
    [ $# -le 2 ] || die "$1 只接受一個 interval"
    ARG1="--wait"; INTERVAL="${2:-10}" ;;
  --*) die "未知選項：$1（用 --help 看用法）" ;;
  '') ARG1=""; INTERVAL="${2:-10}" ;;
  *)  ARG1="$1"; INTERVAL="${2:-10}"; [ $# -le 2 ] || die "最多接受 <job-id> 與 <interval> 兩個參數" ;;
esac

case "$INTERVAL" in ''|*[!0-9]*) die "interval 必須是 >= 1 的整數" ;; esac
[ "$INTERVAL" -ge 1 ] || die "interval 必須是 >= 1 的整數"
case "$WAIT_SECONDS" in ''|*[!0-9]*) die "WAIT_SECONDS 必須是 >= 1 的整數" ;; esac
[ "$WAIT_SECONDS" -ge 1 ] || die "WAIT_SECONDS 必須是 >= 1 的整數"
[ -n "$NS" ] || die "NS 不可為空"
[ -n "$EVALHUB_NS" ] || die "EVALHUB_NS 不可為空"
[ -n "$EVALHUB_URL" ] || die "EVALHUB_URL 不可為空"
[ -n "$TENANT" ] || die "TENANT 不可為空"

command -v oc >/dev/null || die "找不到 oc"
command -v python3 >/dev/null || die "需要 python3（解析 job 列表）"
TOK="$(oc whoami -t)" || die "請先 oc login"
[ -n "$TOK" ] || die "取不到 token，請先 oc login"

POD="eval-progress-$$"
# cleanup
# 目的：trap 時強制刪除 helper Pod。
# 注意：--wait=false 避免 Pod 卡 Terminating 時腳本無法結束。
cleanup() { oc delete pod "$POD" -n "$NS" --ignore-not-found --wait=false --grace-period=0 --force >/dev/null 2>&1; }
trap cleanup EXIT INT TERM

# 同名殘留（上次被 Ctrl-C／斷線）先清掉，否則 oc run 會因 AlreadyExists 失敗
oc delete pod "$POD" -n "$NS" --ignore-not-found --wait=false >/dev/null 2>&1

oc run "$POD" -n "$NS" --restart=Never --image=curlimages/curl --command -- sleep 3600 >/dev/null 2>&1 \
  || die "建立 helper pod 失敗"
oc wait --for=condition=Ready "pod/$POD" -n "$NS" --timeout=60s >/dev/null 2>&1 || true

# api <url>
# 目的：由 helper Pod 呼叫 EvalHub API。
# 依賴：oc、$POD / $TOK / $TENANT。
api() { oc exec -n "$NS" "$POD" -- curl -sk "$1" -H "Authorization: Bearer $TOK" -H "X-Tenant: $TENANT" 2>/dev/null; }

# list_jobs
# 目的：把 job 列表整理成「created_at <TAB> id <TAB> state <TAB> phase」，新→舊。
# 輸出：stdout 表格資料。
# 依賴：api、python3、$EVALHUB_URL。
list_jobs() {
  api "$EVALHUB_URL/jobs" | python3 -c '
import json,sys
raw=sys.stdin.read()
def parse(s):
    try:
        return json.loads(s)
    except Exception:
        return None
d=parse(raw)
if d is None:
    # oc exec 偶爾夾帶警告字串；陣列與物件兩種回應都要能救回來
    pos=[p for p in (raw.find("{"), raw.find("[")) if p>0]
    d=parse(raw[min(pos):]) if pos else None
if d is None:
    sys.exit(0)
rows={}
def walk(o):
    if isinstance(o,dict):
        r=o.get("resource")
        if isinstance(r,dict) and r.get("id"):
            st=o.get("status") or {}
            ph=""
            bs=st.get("benchmarks") or []
            if bs and isinstance(bs[0],dict):
                ph=bs[0].get("phase") or ""
            rows[r["id"]]=(r.get("created_at",""), r["id"], st.get("state",""), ph)
        for v in o.values(): walk(v)
    elif isinstance(o,list):
        for v in o: walk(v)
walk(d)
for k in sorted(rows, key=lambda x: rows[x][0], reverse=True):
    print("\t".join(rows[k]))
'
}

# ==== 檢查 ====
ALL="$(list_jobs)"
if [ -z "$ALL" ]; then
  echo "查不到任何 job（檢查 EVALHUB_URL / token / tenant）" >&2
  exit 1
fi

# resolve_job <want>
# 目的：把 job 前綴／pod 名稱解析成完整 job id。
# 輸出：stdout job id；找不到則空。
# 依賴：$ALL、awk。
resolve_job() {
  local want="$1" exact prefix prog
  exact="$(printf '%s\n' "$ALL" | awk -F'\t' -v w="$want" '$2==w{print $2; exit}')"
  [ -n "$exact" ] && { printf '%s' "$exact"; return; }
  # 支援：給 id 前幾碼、整串 id、或直接貼含 id 前 8 碼的 pod 名稱
  prog='index($2,w)==1 || index(w,$2)>0 || index(w,substr($2,1,8))>0 {print $2; exit}'
  prefix="$(printf '%s\n' "$ALL" | awk -F'\t' -v w="$want" "$prog")"
  printf '%s' "$prefix"
}

SHOW_TABLE='%-38s %-10s %-22s %s'
# print_table
# 目的：印出最近 8 筆 job。
# 依賴：$ALL、printf。
print_table() {
  printf "$SHOW_TABLE\n" "job-id" "state" "phase" "created_at"
  printf '%s\n' "$ALL" | head -8 | while IFS=$'\t' read -r created id state phase; do
    printf "$SHOW_TABLE\n" "$id" "${state:-?}" "${phase:-n/a}" "$created"
  done
}

if [ "$ARG1" = "--list" ] || [ "$ARG1" = "-l" ]; then
  print_table
  exit 0
fi

# pick_active
# 目的：挑最新一個 running/pending job id。
# 輸出：stdout job id；沒有則空。
# 依賴：$ALL、awk。
pick_active() { printf '%s\n' "$ALL" | awk -F'\t' '$3=="running"||$3=="pending"{print $2; exit}'; }

JOB=""
if [ -n "$ARG1" ] && [ "$ARG1" != "--wait" ] && [ "$ARG1" != "-w" ]; then
  JOB="$(resolve_job "$ARG1")"
  if [ -z "$JOB" ]; then
    echo "找不到符合 '$ARG1' 的 job。現有 job：" >&2
    print_table >&2
    exit 1
  fi
  [ "$JOB" != "$ARG1" ] && echo "（'$ARG1' → 解析為 $JOB）"
  jstate="$(printf '%s\n' "$ALL" | awk -F'\t' -v j="$JOB" '$2==j{print $3; exit}')"
  case "$jstate" in
    completed|failed|cancelled|error)
      echo "WARN: 指定的 job 已經結束（state=$jstate），不會有新的進度。" >&2
      echo "      要用下一個執行中的 job 就改用：scripts/Pipeline/eval-watch-progress.sh --wait" >&2 ;;
  esac
else
  # 優先挑最新的 running/pending —— 已結束的 job 沒有觀察價值，只會誤導
  JOB="$(pick_active)"
  if [ -z "$JOB" ] && [ "$ARG1" = "--wait" ]; then
    echo "目前沒有 running/pending 的 job；等待新 job 出現（最多 ${WAIT_SECONDS}s）…" >&2
    waited=0
    while [ "$waited" -lt "$WAIT_SECONDS" ]; do
      sleep 5; waited=$((waited + 5))
      NEW="$(list_jobs)"
      # 偶發 API 失敗不要清掉已知清單，否則後面會挑到空 job
      [ -n "$NEW" ] && ALL="$NEW"
      JOB="$(pick_active)"
      if [ -n "$JOB" ]; then
        echo "偵測到執行中的 job：$JOB（已等 ${waited}s）" >&2
        break
      fi
      [ $((waited % 30)) -eq 0 ] && echo "  …仍在等（${waited}s）" >&2
    done
  fi
  if [ -z "$JOB" ]; then
    JOB="$(printf '%s\n' "$ALL" | head -1 | cut -f2)"
    echo "WARN: 目前沒有 running/pending 的 job，改用最新一筆：$JOB（可能已結束）" >&2
  fi
fi

echo "job      : $JOB"
echo "evalhub  : $EVALHUB_URL"
echo "adapter  : $EVALHUB_NS（請求量取自 sidecar 日誌，取樣 ${INTERVAL}s）"
echo "--------------------------------------------------------------------------------"
printf '%-9s %-10s %-24s %-12s %s\n' "時間" "state" "phase" "請求/區間" "備註"

start=$(date +%s)
last=""
miss=0
while :; do
  body="$(api "$EVALHUB_URL/jobs/$JOB")"
  state="$(printf '%s' "$body" | grep -o '"state":"[a-z]*"' | head -1 | cut -d'"' -f4)"
  phase="$(printf '%s' "$body" | grep -o '"phase":"[a-z_]*"' | head -1 | cut -d'"' -f4)"
  # 請求量：改看 job 的 sidecar 代理日誌（外部模型不經 bridge）
  [ -z "${PODN:-}" ] && PODN="$(oc get pods -n "$EVALHUB_NS" -o name 2>/dev/null \
      | sed 's|^pod/||' | grep -F -- "${JOB:0:8}" | head -1)"
  if [ -n "${PODN:-}" ]; then
    reqs="$(oc logs -n "$EVALHUB_NS" "$PODN" -c sidecar --since="${INTERVAL}s" 2>/dev/null \
            | grep -c 'Response from model proxy')"
  else
    reqs=0
  fi
  elapsed=$(( $(date +%s) - start ))
  note=""

  # 空狀態可能只是「剛提交、還沒排程」，給幾次機會再判死
  if [ -z "$state" ]; then
    miss=$((miss + 1))
    if [ "$miss" -le 3 ]; then
      state="init"
    else
      echo "  ✗ 連續 3 次查不到狀態（job 可能已被刪除或 id 錯誤）" >&2
      break
    fi
  else
    miss=0
  fi

  [ "$reqs" -eq 0 ] && [ "$state" = "running" ] && note="⚠ 無請求，可能卡住"
  [ -n "$last" ] && [ "$state" != "$last" ] && note="$note 狀態變化：$last → $state"

  printf '%-9s %-10s %-24s %-12s %s\n' "$(date +%H:%M:%S)" "${state:-?}" "${phase:-n/a}" "${reqs}/${INTERVAL}s" "(已 ${elapsed}s) $note"

  case "$state" in
    completed|failed|cancelled|error) break ;;
  esac
  last="$state"
  sleep "$INTERVAL"
done

# ==== 結果 ====
echo "--------------------------------------------------------------------------------"
echo "結束狀態：${state:-unknown}"
case "$state" in
  completed)
    echo "結果：EvalHub job 的 results 已填入；Task 端會解析並上傳 S3。" ;;
  cancelled)
    echo "說明：cancelled 通常是 soft delete，不一定是失敗。本 pipeline 的 Task 在"
    echo "      timeout-minutes（預設 45）到期時會主動 DELETE job，狀態就變 cancelled。"
    echo "查證：(1) oc logs -n modelops-pipelines <run>-benchmark-pod | grep -E 'timeout|已送出取消請求'"
    echo "      (2) oc get pods -n evalhub --sort-by=.metadata.creationTimestamp | tail -3"
    echo "      (3) oc logs -n evalhub <adapter-pod>   # 看 GuideLLM 是報錯，還是只是被逾時砍掉"
    echo "若只是逾時：把 benchmark 換成 quick_perf_test，或調高 timeout-minutes 後重跑。" ;;
  failed|error)
    echo "建議：看 adapter 日誌與 sidecar 狀態碼（scripts/Pipeline/eval-job-status.sh ${JOB:0:8}），"
    echo "      以及受測端點是否仍回 200（叢集內 curl <target-url>/models）。" ;;
  timeout)
    echo "提示：Task 已自行取消 job；縮小 benchmark 範圍或加 timeout-minutes。" ;;
  *)
    echo "提示：若長時間停在 running 且請求數為 0，用 scripts/Pipeline/eval-job-status.sh ${JOB:0:8} 看 sidecar 日誌。" ;;
esac
