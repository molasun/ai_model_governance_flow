#!/usr/bin/env bash
# cleanup-runs.sh — 清理累積的 PipelineRun 與 S3 run artifacts
#
# 目的：
#   刪除已完成／失敗的舊 PipelineRun，並可選擇清理 S3 上超過指定時間的 run artifacts。
#   預設只預覽，必須加 --apply 才會真正刪除。
#
# 安全設計：
#   1. 預設 dry-run；只有 --apply 會刪。
#   2. 只刪終態 run（Succeeded=True/False）；執行中一律跳過。
#   3. 保留最近 N 條（--keep，預設 5）與 PROTECT 名單。
#   4. S3 以時間（--older-than，預設 7d）判斷，不用 run 名。
#   5. 孤兒清理在 PipelineRun 清單為空或查詢失敗時直接中止，避免清空 bucket。
#
# 使用方式：
#   bash scripts/cleanup-runs.sh
#   bash scripts/cleanup-runs.sh --keep 3
#   bash scripts/cleanup-runs.sh --apply
#   bash scripts/cleanup-runs.sh --s3 --apply
#   bash scripts/cleanup-runs.sh --s3 --older-than 30d --apply
#   PROTECT=run-abc12 bash scripts/cleanup-runs.sh --apply
#   bash scripts/cleanup-runs.sh --selftest
#   bash scripts/cleanup-runs.sh --help
#
# 參數：
#   --keep <N>           保留最近 N 條 run；預設 5，必須是 >= 0 的整數。
#   --apply              真的執行刪除；預設只預覽。
#   --s3                 一併清理 S3（需在叢集內跑 mc）。
#   --orphans            清理 S3 有、叢集沒有對應 run 的孤兒目錄。
#   --older-than <D>     只刪 S3 上早於此時間的物件；預設 7d，支援 <n>h/d/w。
#   --scans              連 scans/ 一起清；預設只清 runs/ 與 security/。
#   --ns <ns>            PipelineRun namespace；預設 modelops-pipelines。
#   --bucket <name>      S3 bucket；預設 modelops-artifacts。
#   --prefix <prefix>    run 產物前綴；預設 runs。
#   --selftest           只跑離線判定自測，不需要叢集。
#   -h, --help           顯示本 header；不做認證。
#   未知參數會 FAIL 並以退出碼 1 結束。
#
# 環境變數：
#   NS / KEEP / APPLY / DO_S3 / OLDER / WITH_SCANS / BUCKET / PREFIX
#   S3_SECRET_NS / S3_SECRET_NAME / PROTECT / SELFTEST / ORPHANS
#   NO_COLOR
#
# 依賴：
#   oc、tac、awk、grep、sort、wc、sed、tr、head、base64、mktemp、rm；
#   S3 清理另用鏡像內的 mc。
#
# 副作用：
#   --apply 會刪 PipelineRun 與 S3 物件；--s3 / --orphans 會建立短命 mc Pod。
#   預設 dry-run 不刪除，但仍會查詢叢集與 S3。
#
# 退出碼：
#   0 = 完成（含預覽或自測通過）；1 = 參數錯誤、認證失敗或查詢失敗。
#
# 相關文件：
#   scripts/README.md 的腳本清單
#   docs/design/script-standards.md
set -uo pipefail

NS="${NS:-modelops-pipelines}"
KEEP="${KEEP:-5}"
APPLY="false"
DO_S3="false"
OLDER="7d"
WITH_SCANS="false"
BUCKET="${BUCKET:-modelops-artifacts}"
PREFIX="${PREFIX:-runs}"
S3_SECRET_NS="${S3_SECRET_NS:-minio-dev}"
S3_SECRET_NAME="${S3_SECRET_NAME:-minio-info}"
PROTECT="${PROTECT:-}"
SELFTEST="${SELFTEST:-false}"
ORPHANS="${ORPHANS:-false}"

# ==== 參數解析 ====
# die <message>
# 目的：輸出錯誤並以 1 結束。
die() { echo "ERROR: $1" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --selftest)   SELFTEST="true"; shift ;;
    --keep)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--keep 需要一個整數（>= 0）"
      KEEP="$2"; shift 2 ;;
    --apply)      APPLY="true"; shift ;;
    --s3)         DO_S3="true"; shift ;;
    --orphans)    ORPHANS="true"; shift ;;
    --older-than)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--older-than 需要 <n>h / <n>d / <n>w"
      OLDER="$2"; shift 2 ;;
    --scans)      WITH_SCANS="true"; shift ;;
    --ns)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--ns 需要一個 namespace"
      NS="$2"; shift 2 ;;
    --bucket)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--bucket 需要一個 bucket 名稱"
      BUCKET="$2"; shift 2 ;;
    --prefix)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--prefix 需要一個前綴"
      PREFIX="$2"; shift 2 ;;
    -h|--help)    awk 'NR>1 { if ($0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
    *)            die "未知參數：$1（用 --help 看用法）" ;;
  esac
done

case "$KEEP" in
  ''|*[!0-9]*) die "--keep 必須是 >= 0 的整數（目前：$KEEP）" ;;
esac
printf '%s' "$OLDER" | grep -Eq '^[0-9]+[hdw]$' \
  || die "--older-than 必須是 <n>h / <n>d / <n>w（目前：$OLDER）"
[ -n "$NS" ] || die "--ns 不可為空"
[ -n "$BUCKET" ] || die "--bucket 不可為空"
[ -n "$PREFIX" ] || die "--prefix 不可為空"
[ -n "$S3_SECRET_NS" ] || die "S3_SECRET_NS 不可為空"
[ -n "$S3_SECRET_NAME" ] || die "S3_SECRET_NAME 不可為空"

# ==== 共用函式 ====
# hr
# 目的：輸出固定長度的分隔線。
hr() { printf '%s\n' "------------------------------------------------------------"; }

# plan_runs
# 目的：從 stdin 的舊→新 PipelineRun 清單產生 KEEP/SKIP/DEL 計畫。
# 輸入：每行 "name status creationTimestamp"。
# 依賴：tac、awk、$KEEP、$PROTECT。
plan_runs() {
  tac | awk -v keep="$KEEP" -v protect="$PROTECT" '
    BEGIN { n = split(protect, P, " "); for (i = 1; i <= n; i++) prot[P[i]] = 1 }
    {
      idx++
      name = $1; st = $2
      # 執行中的 run 沒有 Succeeded 條件 → jsonpath 輸出會少一欄，$2 其實是時間戳
      if (st ~ /^[0-9][0-9][0-9][0-9]-/) st = ""
      if (idx <= keep) { printf "KEEP  %-42s %-8s 最近 N 條\n", name, (st == "" ? "RUNNING" : st); next }
      if (prot[name])  { printf "KEEP  %-42s %-8s 保護名單\n", name, (st == "" ? "RUNNING" : st); next }
      if (st != "True" && st != "False") { printf "SKIP  %-42s %-8s 執行中\n", name, (st == "" ? "RUNNING" : st); next }
      printf "DEL   %-42s %-8s\n", name, st
    }'
}

# ==== 自測 ====
# 離線驗證「保留/保護/執行中跳過/刪除」四種判定。
if [ "$SELFTEST" = "true" ]; then
  KEEP=2; PROTECT="r4"
  fake='r1 True 2026-11-19T01:00:00Z
r2 False 2026-11-19T02:00:00Z
r3  2026-11-19T03:00:00Z
r4 True 2026-11-19T04:00:00Z
r5 True 2026-11-19T05:00:00Z
r6 True 2026-11-19T06:00:00Z'
  out="$(printf '%s\n' "$fake" | plan_runs)"
  printf '%s\n' "== cleanup-runs 自測 =="; printf '%s\n' "$out" | sed 's/^/  /'
  bad=0
  chk() { printf '%s\n' "$out" | grep -qE "$1" && { echo "  ✅ $2"; } || { echo "  ❌ $2"; bad=$((bad+1)); }; }
  chk '^KEEP +r6 .*最近 N 條' "保留最新 r6"
  chk '^KEEP +r5 .*最近 N 條' "保留次新 r5"
  chk '^KEEP +r4 .*保護名單'  "保護名單 r4"
  chk '^SKIP +r3 .*執行中'    "執行中 r3 跳過"
  chk '^DEL +r2 '             "終態 r2 刪除"
  chk '^DEL +r1 '             "終態 r1 刪除"
  echo ""; [ "$bad" -eq 0 ] && echo "結果：全部通過" || echo "結果：$bad 項失敗"
  exit $((bad > 0))
fi

command -v oc >/dev/null 2>&1 || { echo "ERROR: 找不到 oc" >&2; exit 1; }

# 暫存錯誤輸出：避免固定 /tmp 路徑互相覆蓋，離開時清除。
TMPERR="$(mktemp 2>/dev/null || echo "/tmp/cleanup-runs.$$")"
cleanup() { [ -n "$TMPERR" ] && rm -f "$TMPERR"; }
trap cleanup EXIT

# ==== 清理 PipelineRun ====
echo "== 清理 PipelineRun =="
echo "  命名空間 : $NS"
echo "  保留     : 最近 $KEEP 條（只刪終態 run）"
[ -n "$PROTECT" ] && echo "  保護名單 : $PROTECT"
[ "$APPLY" = "true" ] && echo "  模式     : **執行刪除**" || echo "  模式     : 預覽（加 --apply 才會刪）"

# 取「建立時間新→舊」的清單：name status creationTimestamp
if ! LIST="$(oc get pipelinerun.tekton.dev -n "$NS" --sort-by=.metadata.creationTimestamp \
        -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="Succeeded")].status}{" "}{.metadata.creationTimestamp}{"\n"}{end}' 2>"$TMPERR")"; then
  # 查詢失敗 ≠ 沒有 run。這兩者混淆會讓後續的孤兒判定看起來「全部都可刪」。
  echo "  ERROR: 查詢 PipelineRun 失敗：$(head -c 200 "$TMPERR" 2>/dev/null | tr '\n' ' ')" >&2
  echo "         （常見原因：oc 的 http2 連線中斷，重跑即可；本腳本不在此狀態下繼續）" >&2
  exit 1
fi

if [ -z "$LIST" ]; then
  echo "  （沒有 PipelineRun）"
else
  total="$(printf '%s\n' "$LIST" | grep -c . || true)"
  # 反轉成「新→舊」，前 KEEP 條保留
  plan="$(printf '%s\n' "$LIST" | plan_runs)"

  printf '%s\n' "$plan" | sed 's/^/  /'
  del="$(printf '%s\n' "$plan" | awk '$1=="DEL"{print $2}')"
  deln="$(printf '%s' "$del" | grep -c . || true)"
  echo ""
  echo "  合計 $total 條；將刪除 ${deln:-0} 條"

  if [ "${deln:-0}" -gt 0 ] && [ "$APPLY" = "true" ]; then
    n=0
    for r in $del; do
      if oc delete pipelinerun.tekton.dev "$r" -n "$NS" --ignore-not-found --wait=false >/dev/null 2>&1; then
        n=$((n + 1))
      else
        echo "    WARN: 刪除失敗 $r" >&2
      fi
    done
    echo "  已送出刪除：$n 條（TaskRun 會隨 ownerReference 回收）"
  fi
fi

# ── S3 ────────────────────────────────────────────────────────────
if [ "$DO_S3" = "true" ]; then
  hr
  echo "== 清理 S3 =="
  echo "  bucket   : $BUCKET"
  echo "  條件     : 早於 $OLDER"
  echo "  範圍     : $PREFIX/ 與 security/$( [ "$WITH_SCANS" = "true" ] && echo " 與 scans/")"
  [ "$APPLY" = "true" ] || echo "  模式     : 預覽（加 --apply 才會刪）"

  # 憑證在本機讀（pipeline-runner 有權讀 minio-info），再以 env 傳進一次性 pod。
  # 這樣鏡像只需 mc，不需要 oc。
  ep="$(oc get secret "$S3_SECRET_NAME" -n "$S3_SECRET_NS" -o jsonpath='{.data.AWS_S3_ENDPOINT}' 2>/dev/null | base64 -d || true)"
  ak="$(oc get secret "$S3_SECRET_NAME" -n "$S3_SECRET_NS" -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' 2>/dev/null | base64 -d || true)"
  sk="$(oc get secret "$S3_SECRET_NAME" -n "$S3_SECRET_NS" -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' 2>/dev/null | base64 -d || true)"
  if [ -z "$ep" ] || [ -z "$ak" ] || [ -z "$sk" ]; then
    echo "  ERROR: 讀不到 S3 憑證（$S3_SECRET_NS/$S3_SECRET_NAME 需含 AWS_S3_ENDPOINT / AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY）" >&2
    echo "         （RBAC 只允許讀這個 secret；換 secret 請改 S3_SECRET_NS / S3_SECRET_NAME）" >&2
    exit 1
  fi

  pod_script='
    set -u
    mc alias set s3 "$EP" "$AK" "$SK" --api S3v4 >/dev/null || { echo "   ERROR: mc alias 失敗（$EP）"; exit 1; }
    prefixes="'"$PREFIX"' security"
    [ "'"$WITH_SCANS"'" = "true" ] && prefixes="$prefixes scans"
    for p in $prefixes; do
      n=$(mc find "s3/'"$BUCKET"'/$p" --older-than "'"$OLDER"'" --type f 2>/dev/null | wc -l | tr -d " ")
      echo "   $p/ 早於 '"$OLDER"' 的檔案：${n:-0}"
    done
    if [ "'"$APPLY"'" = "true" ]; then
      for p in $prefixes; do
        if mc rm --recursive --force --older-than "'"$OLDER"'" "s3/'"$BUCKET"'/$p/" >/dev/null 2>&1; then
          echo "   已清除：$p/（早於 '"$OLDER"'）"
        else
          echo "   WARN: 清除 $p/ 失敗"
        fi
      done
      echo "   registry/ 前綴未動（模型登記紀錄應保留）"
    fi
  '

  oc run "cleanup-s3-$$-$RANDOM" -n "$NS" --rm -i --restart=Never \
    --image=quay.io/rhtw/tools:1.2.0 --quiet \
    --env="EP=$ep" --env="AK=$ak" --env="SK=$sk" \
    -- /bin/bash -c "$pod_script" 2>&1 | sed 's/^/  /'
fi

# ── 孤兒產物（S3 有、集群沒有對應 run）────────────────────────────
if [ "$ORPHANS" = "true" ]; then
  hr
  echo "== 清理孤兒產物 =="
  echo "  判準 : S3 的 runs/<model>/<run>/、security/<model>/<run>/ 中，run 名不在集群的 PipelineRun 清單裡"
  echo "  範圍 : $BUCKET（runs/、security/）"
  [ "$APPLY" = "true" ] && echo "  模式 : **執行刪除**" || echo "  模式 : 預覽（加 --apply 才會刪）"

  # ⚠️ 關鍵安全檢查：清單為空時，「所有東西都是孤兒」→ 會清空 bucket。
  #    寧可中止，也不要因為 oc 一時失敗而誤刪全部證據。
  if ! KEEP_LIST="$(oc get pipelinerun.tekton.dev -n "$NS" \
        -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}' 2>"$TMPERR")"; then
    echo "  ERROR: 查詢 PipelineRun 失敗：$(head -c 200 "$TMPERR" 2>/dev/null | tr '\n' ' ')" >&2
    echo "         （孤兒判定依賴這份清單，取不到就中止，避免誤刪）" >&2
    exit 1
  fi
  KEEP_ALL="$KEEP_LIST $PROTECT"
  if [ -z "$(printf '%s' "$KEEP_ALL" | tr -d ' ')" ]; then
    echo "  ERROR: 取不到任何 PipelineRun（或清單為空）→ 中止。" >&2
    echo "         若確實要清空全部，請先手動確認，本腳本不做「無條件清空」。" >&2
    exit 1
  fi
  keep_n="$(printf '%s\n' $KEEP_ALL | grep -c . || true)"
  echo "  保留基準 : $keep_n 條 run（集群現有 + PROTECT）"
  if [ "${#KEEP_ALL}" -gt 100000 ]; then
    echo "  ERROR: run 清單過長（${#KEEP_ALL} bytes），超出 env 傳遞上限；請縮小範圍或分批。" >&2
    exit 1
  fi

  ep2="$(oc get secret "$S3_SECRET_NAME" -n "$S3_SECRET_NS" -o jsonpath='{.data.AWS_S3_ENDPOINT}' 2>/dev/null | base64 -d || true)"
  ak2="$(oc get secret "$S3_SECRET_NAME" -n "$S3_SECRET_NS" -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' 2>/dev/null | base64 -d || true)"
  sk2="$(oc get secret "$S3_SECRET_NAME" -n "$S3_SECRET_NS" -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' 2>/dev/null | base64 -d || true)"
  if [ -z "$ep2" ] || [ -z "$ak2" ] || [ -z "$sk2" ]; then
    echo "  ERROR: 讀不到 S3 憑證（$S3_SECRET_NS/$S3_SECRET_NAME）" >&2
    exit 1
  fi

  orphan_script='
    set -u
    printf "%s\n" "$KEEP" | tr " " "\n" | grep -v "^$" | sort -u > /tmp/keep.txt
    echo "   保留清單：$(wc -l < /tmp/keep.txt | tr -d " ") 條"
    mc alias set s3 "$EP" "$AK" "$SK" --api S3v4 >/dev/null || { echo "   ERROR: mc alias 失敗"; exit 1; }
    total=0; gone=0; failed=0
    for p in runs security; do
      mc ls "s3/'"$BUCKET"'/$p/" >/dev/null 2>&1 || { echo "   （$p/ 不存在，跳過）"; continue; }
      for m in $(mc ls "s3/'"$BUCKET"'/$p/" 2>/dev/null | awk "{print \$NF}" | sed "s#/\$##"); do
        for r in $(mc ls "s3/'"$BUCKET"'/$p/$m/" 2>/dev/null | awk "{print \$NF}" | sed "s#/\$##"); do
          total=$((total + 1))
          grep -qxF "$r" /tmp/keep.txt && continue
          gone=$((gone + 1))
          echo "   ORPHAN $p/$m/$r"
          if [ "'"$APPLY"'" = "true" ]; then
            if mc rm --recursive --force "s3/'"$BUCKET"'/$p/$m/$r/" >/dev/null 2>&1; then
              echo "          已刪除"
            else
              failed=$((failed + 1)); echo "          WARN: 刪除失敗"
            fi
          fi
        done
      done
    done
    echo "   掃描 $total 個 run 目錄；孤兒 $gone 個${failed:+（失敗 $failed）}"
    [ "'"$APPLY"'" = "true" ] || echo "   （預覽：未刪除任何東西）"
  '

  oc run "cleanup-orphans-$$-$RANDOM" -n "$NS" --rm -i --restart=Never \
    --image=quay.io/rhtw/tools:1.2.0 --quiet \
    --env="EP=$ep2" --env="AK=$ak2" --env="SK=$sk2" --env="KEEP=$KEEP_ALL" \
    -- /bin/bash -c "$orphan_script" 2>&1 | sed 's/^/  /'
fi

# ==== 結論 ====
hr
if [ "$APPLY" = "true" ]; then
  echo "完成。建議再跑一次（不帶 --apply）確認清單已符合預期。"
else
  echo "這是預覽。確認無誤後加 --apply 執行。"
fi
