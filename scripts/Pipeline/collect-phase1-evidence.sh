#!/usr/bin/env bash
# collect-phase1-evidence.sh — 收集 Phase 1 的驗收證據（唯讀）
#
# 目的：
#   依 run 分檔保存 PipelineRun 狀態、TaskRun、results、approval、GATE1、GATE2 與選配 bundle。
#
# 使用方式：
#   bash scripts/Pipeline/collect-phase1-evidence.sh
#   COUNT=5 OUT=verify-out/20261112 bash scripts/Pipeline/collect-phase1-evidence.sh
#   WITH_S3=true bash scripts/Pipeline/collect-phase1-evidence.sh
#   bash scripts/Pipeline/collect-phase1-evidence.sh --help
#
# 參數（皆為環境變數）：
#   NS            PipelineRun namespace；預設 modelops-pipelines。
#   COUNT         收集最近幾條 run；預設 3，必須是 >= 1 的整數。
#   APPROVAL_CM   審批 ConfigMap 名稱；預設 approval-gate。
#   OUT           輸出目錄；預設 verify-out/<UTC timestamp>。
#   WITH_S3       設為 true 時另抓 S3 bundle.json。
#   S3_NS         S3 Secret namespace；預設 minio-dev。
#   S3_SECRET     S3 Secret 名稱；預設 minio-info。
#   BUCKET        S3 bucket；預設 modelops-artifacts。
#   PREFIX        run 產物前綴；預設 runs。
#   -h, --help    顯示本 header。
#
# 產出（OUT 目錄下）：
#   00-summary.txt
#   99-cluster-state.txt
#   <run-id>/01-status.txt
#   <run-id>/02-taskruns.txt
#   <run-id>/03-results.txt
#   <run-id>/04-approval.txt
#   <run-id>/05-security.txt
#   <run-id>/06-gate1.txt
#   <run-id>/07-bundle.json（WITH_S3=true）
#
# 依賴：
#   oc、grep、sed、awk、tail、head、date、base64、mkdir；
#   WITH_S3 另用鏡像內的 mc。
#
# 副作用：
#   只讀叢集；WITH_S3=true 會在 S3_NS 建立短命 mc Pod。
#
# 退出碼：
#   0 = 收集完成；1 = 參數錯誤、認證／查詢失敗或沒有 PipelineRun。
#
# 相關文件：
#   scripts/README.md 的 Pipeline 操作入口
#   docs/design/script-standards.md
set -uo pipefail   # 不用 -e：某一段取不到（Pod 已被回收）不該讓整份收集中斷

# ==== 設定與參數解析 ====
# die <message>
# 目的：輸出錯誤並以 1 結束。
die() { echo "ERROR: $1" >&2; exit 1; }

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
NS="${NS:-modelops-pipelines}"
COUNT="${COUNT:-3}"
CM="${APPROVAL_CM:-approval-gate}"
OUT="${OUT:-$REPO_ROOT/verify-out/$(date -u +%Y%m%dT%H%M%SZ)}"
WITH_S3="${WITH_S3:-false}"
S3_NS="${S3_NS:-minio-dev}"
S3_SECRET="${S3_SECRET:-minio-info}"
BUCKET="${BUCKET:-modelops-artifacts}"
PREFIX="${PREFIX:-runs}"

case "${1:-}" in
  '') ;;
  -h|--help) awk 'NR>1 { if ($0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
  *) die "未知參數：$1（本腳本以環境變數設定；用 --help 看用法）" ;;
esac

case "$COUNT" in
  ''|*[!0-9]*) die "COUNT 必須是 >= 1 的整數（目前：$COUNT）" ;;
esac
[ "$COUNT" -ge 1 ] || die "COUNT 必須是 >= 1 的整數"
[ -n "$NS" ] || die "NS 不可為空"
[ -n "$OUT" ] || die "OUT 不可為空"
[ -n "$CM" ] || die "APPROVAL_CM 不可為空"
if [ "$WITH_S3" = "true" ]; then
  [ -n "$S3_NS" ] || die "S3_NS 不可為空"
  [ -n "$S3_SECRET" ] || die "S3_SECRET 不可為空"
  [ -n "$BUCKET" ] || die "BUCKET 不可為空"
  [ -n "$PREFIX" ] || die "PREFIX 不可為空"
fi

command -v oc >/dev/null 2>&1 || die "找不到 oc（請在能連叢集的環境執行）"
mkdir -p "$OUT" || die "無法建立輸出目錄：$OUT"

# ── 取最近 COUNT 條 run（由舊到新）─────────────────────────────────
if ! runs_all="$(oc get pipelinerun -n "$NS" --sort-by=.metadata.creationTimestamp \
      -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>&1)"; then
  die "查詢 $NS 的 PipelineRun 失敗：$(printf '%s' "$runs_all" | head -1)"
fi
runs="$(printf '%s\n' "$runs_all" | grep -v '^$' | tail -n "$COUNT")"
if [ -z "$runs" ]; then
  die "$NS 下沒有 PipelineRun"
fi

# Tekton 的 Pod 可能已被回收，所以每個取值都要容錯
# pod_of <run> <pipelineTask>
# 目的：找該 TaskRun 的第一個 Pod。
# 輸出：stdout Pod 名稱；找不到則空。
# 依賴：oc、head。
pod_of() {  # pod_of <run> <pipelineTask>
  oc get pods -n "$NS" -l "tekton.dev/pipelineRun=$1,tekton.dev/pipelineTask=$2" \
     -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | head -1
}

# step_log <run> <pipelineTask> <container>
# 目的：取指定 step 的日誌；Pod 已回收時回傳提示。
# 輸出：stdout 日誌。
# 依賴：pod_of、oc。
step_log() {  # step_log <run> <pipelineTask> <container>
  local pod; pod="$(pod_of "$1" "$2")"
  [ -z "$pod" ] && { echo "（Pod 已不存在，無法取日誌）"; return 0; }
  oc logs -n "$NS" "$pod" -c "$3" 2>&1
}

# tr_name <run> <pipelineTask>
# 目的：找對應的 TaskRun 名稱。
# 輸出：stdout TaskRun 名稱；找不到則空。
# 依賴：oc。
tr_name() {  # tr_name <run> <pipelineTask>
  oc get taskrun -n "$NS" -l "tekton.dev/pipelineRun=$1,tekton.dev/pipelineTask=$2" \
     -o jsonpath='{.items[0].metadata.name}' 2>/dev/null
}

# pr_result <run> <resultName>
# 目的：讀 PipelineRun result 值。
# 輸出：stdout result 值；不存在則空。
# 依賴：oc。
pr_result() {  # pr_result <run> <resultName>
  oc get pipelinerun "$1" -n "$NS" \
     -o jsonpath="{.status.results[?(@.name==\"$2\")].value}" 2>/dev/null
}

# ==== 收集 ====
summary="$OUT/00-summary.txt"
{
  echo "收集時間（UTC）: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "命名空間       : $NS"
  echo "run 數         : $COUNT"
  echo
  printf '%-34s %-10s %-14s %-9s %-11s %s\n' RUN SUCCEEDED GATE1 APPROVAL APPROVER BUNDLE
} > "$summary"

for R in $runs; do
  d="$OUT/$R"
  mkdir -p "$d"
  echo "== 收集 $R ==" >&2

  # 01 狀態
  {
    echo "name        : $R"
    echo "status      : $(oc get pipelinerun "$R" -n "$NS" -o jsonpath='{.status.conditions[?(@.type=="Succeeded")].status}/{.status.conditions[?(@.type=="Succeeded")].reason}' 2>/dev/null)"
    echo "message     : $(oc get pipelinerun "$R" -n "$NS" -o jsonpath='{.status.conditions[?(@.type=="Succeeded")].message}' 2>/dev/null)"
    echo "created     : $(oc get pipelinerun "$R" -n "$NS" -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null)"
    echo "started     : $(oc get pipelinerun "$R" -n "$NS" -o jsonpath='{.status.startTime}' 2>/dev/null)"
    echo "completed   : $(oc get pipelinerun "$R" -n "$NS" -o jsonpath='{.status.completionTime}' 2>/dev/null)"
    echo
    echo "-- 本次 run 的 params（挑會影響判定的）--"
    oc get pipelinerun "$R" -n "$NS" -o jsonpath='{range .spec.params[*]}{.name}{"="}{.value}{"\n"}{end}' 2>/dev/null \
      | grep -E '^(waiver-expires|security-max-asr|security-required|run-security-scan|run-teardown|auto-approve|approval-timeout-seconds|approval-api-url|approval-name|security-benchmark-id)=' \
      || echo "（無）"
  } > "$d/01-status.txt" 2>&1

  # 02 TaskRun 清單：判斷「哪些 Task 真的被建立」
  {
    printf '%-46s %-18s %-9s %-22s %-22s\n' TASKRUN TASK SUCCEEDED STARTED COMPLETED
    oc get taskrun -n "$NS" -l "tekton.dev/pipelineRun=$R" -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.taskRef.name}{"\t"}{.status.conditions[?(@.type=="Succeeded")].status}{"\t"}{.status.startTime}{"\t"}{.status.completionTime}{"\n"}{end}' 2>/dev/null \
      | while IFS=$'\t' read -r n t s st ct; do printf '%-46s %-18s %-9s %-22s %-22s\n' "${n:--}" "${t:--}" "${s:-?}" "${st:--}" "${ct:--}"; done
  } > "$d/02-taskruns.txt" 2>&1

  # 03 PipelineRun results
  oc get pipelinerun "$R" -n "$NS" \
    -o jsonpath='{range .status.results[*]}{.name}{"="}{.value}{"\n"}{end}' > "$d/03-results.txt" 2>&1
  [ -s "$d/03-results.txt" ] || echo "（無 results：run 可能在 finally 之前就被刪/被取消）" > "$d/03-results.txt"

  # 04 人工門禁：results + 日誌 + ConfigMap 當時內容
  {
    echo "── wait-approval TaskRun results ──"
    TR="$(tr_name "$R" wait-approval)"
    if [ -n "$TR" ]; then
      echo "taskrun: $TR"
      oc get taskrun "$TR" -n "$NS" \
        -o jsonpath='{range .status.results[*]}{.name}{"="}{.value}{"\n"}{end}' 2>/dev/null || true
    else
      echo "（本 run 沒有 wait-approval TaskRun → 門禁沒被執行，通常是上游 GATE 先擋下或 run 被取消）"
    fi
    echo
    echo "── wait-approval 關鍵日誌 ──"
    step_log "$R" wait-approval step-wait \
      | grep -E '後端|審批單號|等待上限|APPROVED|REJECTED|TIMEOUT|忽略|plan-id|decision|WARN|ERROR' \
      | tail -n 40 || echo "（無）"
    echo
    echo "── 審批 ConfigMap（$NS/$CM）目前內容 ──"
    oc get configmap "$CM" -n "$NS" -o yaml 2>/dev/null | sed -n '/^data:/,$p' || echo "（不存在）"
  } > "$d/04-approval.txt" 2>&1

  # 05 GATE2（garak）：三個判定的來源
  {
    echo "── security-scan results ──"
    TR="$(tr_name "$R" security-scan)"
    if [ -n "$TR" ]; then
      oc get taskrun "$TR" -n "$NS" \
        -o jsonpath='{range .status.results[*]}{.name}{"="}{.value}{"\n"}{end}' 2>/dev/null || true
    else
      echo "（本 run 沒有 security-scan TaskRun）"
    fi
    echo
    echo "── gate step 日誌（判定）──"
    step_log "$R" security-scan step-gate | tail -n 40 || echo "（無）"
    echo
    echo "── scan step 日誌中的 ASR / pass 線索 ──"
    step_log "$R" security-scan step-scan \
      | grep -E 'ASR|attack_success|provider_pass|platform_pass|threshold|max-asr|primary_score' \
      | tail -n 30 || echo "（無）"
  } > "$d/05-security.txt" 2>&1

  # 06 GATE1
  {
    echo "── compliance-scan results ──"
    TR="$(tr_name "$R" compliance-scan)"
    if [ -n "$TR" ]; then
      oc get taskrun "$TR" -n "$NS" \
        -o jsonpath='{range .status.results[*]}{.name}{"="}{.value}{"\n"}{end}' 2>/dev/null || true
    else
      echo "（本 run 沒有 compliance-scan TaskRun）"
    fi
    echo
    echo "── gate-evaluate 日誌 ──"
    step_log "$R" compliance-scan step-gate-evaluate | tail -n 30 || echo "（無）"
  } > "$d/06-gate1.txt" 2>&1

  # 07 審計包（可選）
  if [ "$WITH_S3" = "true" ]; then
    echo "（抓 S3：$BUCKET/$PREFIX/*/$R/bundle.json）" >&2
    oc run "mc-collect-$$-$RANDOM" -n "$S3_NS" --rm -i --restart=Never --image=quay.io/rhtw/tools:1.2.0 \
      --env="E=$(oc get secret "$S3_SECRET" -n "$S3_NS" -o jsonpath='{.data.AWS_S3_ENDPOINT}' 2>/dev/null | base64 -d)" \
      --env="A=$(oc get secret "$S3_SECRET" -n "$S3_NS" -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' 2>/dev/null | base64 -d)" \
      --env="S=$(oc get secret "$S3_SECRET" -n "$S3_NS" -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' 2>/dev/null | base64 -d)" \
      --command -- /bin/sh -c \
      "mc alias set m \"\$E\" \"\$A\" \"\$S\" >/dev/null 2>&1; f=\$(mc find m/$BUCKET/$PREFIX --name bundle.json 2>/dev/null | grep '/$R/' | head -1); [ -n \"\$f\" ] && mc cat \"\$f\" || echo '{\"error\":\"bundle.json not found for $R\"}'" \
      > "$d/07-bundle.json" 2>/dev/null || echo '{"error":"S3 讀取失敗"}' > "$d/07-bundle.json"
  fi

  # 摘要行
  gate="$(pr_result "$R" gate-result)"; [ -z "$gate" ] && gate="-"
  appr="$(pr_result "$R" approval-decision)"; [ -z "$appr" ] && appr="-"
  who="$(pr_result "$R" approver)"
  # 拒絕/逾時時 wait-approval Task 會失敗（fail-closed），PipelineRun results 可能拿不到 approver；
  # 改從 TaskRun 自己的 results 兜底，否則摘要表會誤顯示「沒人審批」。
  if [ -z "$who" ]; then
    _tr="$(tr_name "$R" wait-approval)"
    if [ -n "$_tr" ]; then
      who="$(oc get taskrun "$_tr" -n "$NS" \
              -o jsonpath='{.status.results[?(@.name=="approver")].value}' 2>/dev/null)"
    fi
  fi
  [ -z "$who" ] && who="-"
  buri="$(pr_result "$R" bundle-uri)"; [ -z "$buri" ] && buri="-"
  succ="$(oc get pipelinerun "$R" -n "$NS" -o jsonpath='{.status.conditions[?(@.type=="Succeeded")].status}' 2>/dev/null)"
  printf '%-34s %-10s %-14s %-9s %-11s %s\n' "$R" "${succ:-?}" "$gate" "$appr" "$who" "$buri" >> "$summary"
done

# 99 叢集現況
{
  echo "── 審批 ConfigMap（會被 run 覆寫，只能看到最後一次）──"
  oc get configmap "$CM" -n "$NS" -o yaml 2>/dev/null | sed -n '/^data:/,$p' || echo "（不存在）"
  echo
  echo "── PVC（volumeClaimTemplate 每條 run 一張，可看出哪幾條 run 還在）──"
  oc get pvc -n "$NS" 2>/dev/null | grep -E 'NAME|pvc-' || echo "（無）"
  echo
  echo "── ai-sandbox 是否乾淨（teardown 有沒有漏）──"
  oc get llminferenceservices -n ai-sandbox 2>/dev/null || echo "（無 / 無權限）"
  echo
  echo "── 目前的 approval-gate 擁有者（誰最後寫的）──"
  oc get configmap "$CM" -n "$NS" -o jsonpath='{.metadata.managedFields[*].manager}{"\n"}' 2>/dev/null || true
} > "$OUT/99-cluster-state.txt" 2>&1

# ==== 結論 ====
echo
cat "$summary"
echo
echo "證據已寫入：$OUT"
echo "先看 00-summary.txt；要判斷細節時看 <run>/03-results.txt、04-approval.txt、05-security.txt"
