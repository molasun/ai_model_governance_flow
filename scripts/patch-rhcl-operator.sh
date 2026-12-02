#!/usr/bin/env bash
# patch-rhcl-operator.sh — 調整 RHCL（Kuadrant）operator 資源，避免 wasm 鑑權配置無法 reconcile
#
# 目的：
#   把 RHCL operator 的 CPU limit 從 200m 拉到 1 核，避免 /readyz 逾時、
#   liveness 殺容器、authpolicy observedGeneration 落後，最終造成對外 503。
#
# 為什麼需要（2026-11-23 實測）：
#   RHCL 1.4.3 的 operator Deployment 預設 cpu limit=200m 且 request=limit。
#   在 30+ watcher + wasm server 的負載下會把 CPU 打滿 → /readyz 逾時 →
#   liveness 失敗 → 容器被 SIGKILL（exitCode 137，不是 OOMKilled）。
#   reconcile 跑不完 → authpolicy observedGeneration 落後 → 網關 WASM 用舊配置
#   → 新掛上的模型路由在鑑權階段 wasm_fail_stream → 對外 503。
#
# 為什麼改 CSV 而不是直接改 Deployment：
#   Deployment 由 OLM 依 CSV 的 install strategy reconcile；直接 patch Deployment
#   會在 OLM 下一輪 apply 時被覆蓋。改 CSV 模板才能持久。
#
# 使用方式：
#   bash scripts/patch-rhcl-operator.sh
#   bash scripts/patch-rhcl-operator.sh --check
#   bash scripts/patch-rhcl-operator.sh --revert
#
# 參數：
#   --check           只檢查，不變更；CPU limit ≥ 1 核視為合規。
#   --revert          還原成 RHCL 預設值（cpu 200m / mem 300Mi / req 200m/200Mi）。
#   -h, --help        顯示本 header。
#   未給模式時預設 apply（冪等；已合規就不動）。
#   --check 與 --revert 同時給定會以參數錯誤結束。
#
# 環境變數：
#   OLM_NS       CSV 所在 namespace；預設 openshift-operators。
#   DEPLOY       operator Deployment 名稱；預設 kuadrant-operator-controller-manager。
#   CPU_LIMIT    apply 時要套用的 CPU limit；預設 1。
#   MEM_LIMIT    apply 時要套用的 memory limit；預設 512Mi。
#   CPU_REQ      apply 時要套用的 CPU request；預設 200m。
#   MEM_REQ      apply 時要套用的 memory request；預設 256Mi。
#
# 依賴：
#   oc、grep、head、cut、mktemp、tr、sleep。
#   使用目前 shell 的 oc session / kubeconfig；本腳本不建立臨時 kubeconfig。
#   CSV 必須存在於 OLM_NS，且 Deployment 由該 CSV 管理。
#
# 副作用：
#   apply / revert 會 patch CSV（必要時退回 patch Deployment）、刪除 operator Pod 並等待重啟。
#   --check 只做唯讀查詢。
#
# 退出碼：
#   0 = 套用成功／合規；1 = 套用失敗／不合規；2 = 參數錯誤或查詢失敗。
#
# 相關文件：
#   scripts/README.md 的腳本清單
#   docs/design/script-standards.md
set -uo pipefail

OLM_NS="${OLM_NS:-openshift-operators}"
DEPLOY="${DEPLOY:-kuadrant-operator-controller-manager}"
CPU_LIMIT="${CPU_LIMIT:-1}"
MEM_LIMIT="${MEM_LIMIT:-512Mi}"
CPU_REQ="${CPU_REQ:-200m}"
MEM_REQ="${MEM_REQ:-256Mi}"
MODE="apply"

# ==== 參數與環境變數 ====
# 目的：解析模式；--check 與 --revert 只能擇一，未給時為 apply。
# 依賴：MODE；未知參數或模式衝突以退出碼 2 結束。
while [ $# -gt 0 ]; do
  case "$1" in
    --check)
      [ "$MODE" = "apply" ] || { echo "ERROR: --check 與 --revert 只能擇一" >&2; exit 2; }
      MODE="check"; shift ;;
    --revert)
      [ "$MODE" = "apply" ] || { echo "ERROR: --check 與 --revert 只能擇一" >&2; exit 2; }
      MODE="revert"; shift ;;
    -h|--help) awk 'NR>1 { if ($0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
    *) echo "未知參數：$1（用 --help 看用法）" >&2; exit 2 ;;
  esac
done

command -v oc >/dev/null 2>&1 || { echo "ERROR: 找不到 oc" >&2; exit 1; }

# ── 找 CSV（rhcl-operator）────────────────────────────────────────────
CSV="$(oc get csv -n "$OLM_NS" -o name 2>/dev/null | grep -i 'rhcl\|kuadrant' | head -1 | cut -d/ -f2)"
if [ -z "$CSV" ]; then
  echo "ERROR: 在 $OLM_NS 找不到 rhcl-operator 的 CSV（先安裝 Connectivity Link / RHCL operator）" >&2
  exit 1
fi
echo "  CSV      : $CSV"

# ==== 現況 ====
# 目的：讀取目前 Deployment 資源、CSV phase 與 operator 重啟次數。
# 注意：「查詢失敗」與「值為空」必須分開；oc 偶發 http2 斷線時不能誤報 FAIL。

# _res <jsonpath>
# 目的：查詢 Deployment 的單一 jsonpath 值；查詢失敗時輸出原始錯誤。
# 參數：$1 = jsonpath。
# 輸出：stdout 值；失敗時 stderr 錯誤並回傳 2。
# 依賴：oc、mktemp、head、tr、$DEPLOY / $OLM_NS。
_res() {
  local v errf
  errf="$(mktemp)"
  if ! v="$(oc get deploy "$DEPLOY" -n "$OLM_NS" -o jsonpath="$1" 2>"$errf")"; then
    echo "ERROR: 查詢 Deployment $OLM_NS/$DEPLOY 失敗：$(head -c 160 "$errf" | tr '\n' ' ')" >&2
    rm -f "$errf"; return 2
  fi
  rm -f "$errf"; printf '%s' "$v"
}
cur_lim="$(_res '{.spec.template.spec.containers[0].resources.limits.cpu}')" || exit 2
cur_mem="$(_res '{.spec.template.spec.containers[0].resources.limits.memory}')" || exit 2
cur_req="$(_res '{.spec.template.spec.containers[0].resources.requests.cpu}')" || exit 2
phase="$(oc get csv "$CSV" -n "$OLM_NS" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
restarts="$(oc get pod -n "$OLM_NS" -l control-plane=controller-manager \
             -o jsonpath='{range .items[*]}{.status.containerStatuses[0].restartCount}{" "}{end}' 2>/dev/null || true)"
echo "  目前資源 : cpu limit=${cur_lim:-?} request=${cur_req:-?} / mem=${cur_mem:-?}"
echo "  CSV 狀態 : ${phase:-?}"
echo "  重啟次數 : ${restarts:-?}"

# ==== 合規判定 ====
# 「CPU 無彈性」是根因：limit 太低或 request==limit 都會讓探針逾時。
# 只要 limit ≥ 1 核就視為合規（本腳本只負責把 200m 這個預設值拉高）。
compliant="false"
if [ "$MODE" != "revert" ]; then
  case "$cur_lim" in
    1|1000m|2|2000m|3|3000m) compliant="true" ;;
    *) compliant="false" ;;
  esac
fi

if [ "$MODE" = "check" ]; then
  echo ""
  if [ "$compliant" = "true" ]; then
    echo "OK: CPU limit=${cur_lim}，符合（≥1 核）"
    echo "    若曾出現 wasm 503，請確認 authpolicy 的 observedGeneration 是否等於 generation："
    echo "    oc get authpolicy maas-gateway-auth -n openshift-ingress -o jsonpath='gen={.metadata.generation} observed={.status.observedGeneration}{\"\\n\"}'"
    exit 0
  fi
  echo "FAIL: CPU limit=${cur_lim:-未設定} —— RHCL 1.4.3 預設 200m 且 request=limit，"
  echo "      在高負載下會讓 /readyz 超時 → liveness 殺掉 → authpolicy 無法 reconcile → 對外 503。"
  echo "      修法：$0"
  exit 1
fi

# ==== 套用模式 ====
# 目的：revert 時改用 RHCL 預設值；apply 且已合規則直接結束。
if [ "$MODE" = "revert" ]; then
  CPU_LIMIT="200m"; MEM_LIMIT="300Mi"; CPU_REQ="200m"; MEM_REQ="200Mi"
fi

if [ "$MODE" = "apply" ] && [ "$compliant" = "true" ]; then
  echo ""
  echo "已是目標值（cpu limit=$cur_lim），不變更。"
  exit 0
fi

# ==== CSV patch ====
# 目的：更新 CSV install strategy 的資源欄位，讓 OLM 重建 Deployment。
# 依賴：oc、$CSV、$OLM_NS。
echo ""
echo "== 更新 CSV 的 install strategy（Deployment 會被 OLM 依此重建）=="

# patch_one <json-path> <value>
# 目的：先嘗試 JSON replace，失敗再嘗試 add；CSV 可能沒宣告 requests。
# 參數：$1 = JSON path；$2 = 目標值。
# 回傳：0 = 成功；1 = replace/add 都失敗。
# 依賴：oc、$CSV、$OLM_NS。
patch_one() {
  local p="$1" v="$2"
  if oc patch csv "$CSV" -n "$OLM_NS" --type=json -p="[{\"op\":\"replace\",\"path\":\"$p\",\"value\":\"$v\"}]" >/dev/null 2>&1; then
    return 0
  fi
  if oc patch csv "$CSV" -n "$OLM_NS" --type=json -p="[{\"op\":\"add\",\"path\":\"$p\",\"value\":\"$v\"}]" >/dev/null 2>&1; then
    return 0
  fi
  echo "  WARN: 無法設定 $p=$v（CSV 可能不允許外部修改）" >&2
  return 1
}

BASE="/spec/install/spec/deployments/0/spec/template/spec/containers/0/resources"
ok=0
patch_one "$BASE/limits/cpu"      "$CPU_LIMIT" && \
patch_one "$BASE/limits/memory"   "$MEM_LIMIT" && \
patch_one "$BASE/requests/cpu"    "$CPU_REQ"   && \
patch_one "$BASE/requests/memory" "$MEM_REQ"   && ok=1

if [ "$ok" -ne 1 ]; then
  echo ""
  echo "CSV 無法修改 → 退回直接 patch Deployment（注意：OLM 下一輪 apply 會覆蓋）"
  oc patch deploy "$DEPLOY" -n "$OLM_NS" --type=merge -p="{
    \"spec\":{\"template\":{\"spec\":{\"containers\":[{
      \"name\":\"manager\",
      \"resources\":{
        \"limits\":{\"cpu\":\"$CPU_LIMIT\",\"memory\":\"$MEM_LIMIT\"},
        \"requests\":{\"cpu\":\"$CPU_REQ\",\"memory\":\"$MEM_REQ\"}}}}]}}}" || exit 1
fi

# ==== 等待與結果 ====
# 目的：重建 operator Pod，等待 Deployment 可用，再輸出實際生效值。
# 依賴：oc、sleep、$DEPLOY / $OLM_NS。
echo "== 重建 operator pod 讓新資源生效 =="
oc delete pod -n "$OLM_NS" -l control-plane=controller-manager --ignore-not-found >/dev/null 2>&1 || true

echo "== 等待 Deployment 可用（上限 180s）=="
i=0; avail_ok=false
while [ "$i" -lt 36 ]; do
  avail="$(oc get deploy "$DEPLOY" -n "$OLM_NS" -o jsonpath='{.status.availableReplicas}' 2>/dev/null || true)"
  if [ "${avail:-0}" -ge 1 ]; then avail_ok=true; break; fi
  sleep 5; i=$((i + 1))
done

if [ "$avail_ok" != true ]; then
  echo "ERROR: Deployment $OLM_NS/$DEPLOY 未在 180 秒內可用" >&2
  exit 1
fi

lim="$(oc get deploy "$DEPLOY" -n "$OLM_NS" -o jsonpath='{.spec.template.spec.containers[0].resources.limits.cpu}' 2>/dev/null || true)"
echo ""
echo "  生效後 : cpu limit=${lim:-?}（期望 $CPU_LIMIT）"
echo "  CSV     : $(oc get csv "$CSV" -n "$OLM_NS" -o jsonpath='{.status.phase}' 2>/dev/null || echo '?')"

echo ""
echo "接下來請確認（三項都過才算修好）："
echo "  ① oc get pod -n $OLM_NS | grep kuadrant      → 1/1、RESTARTS 不再增加"
echo "  ② oc get authpolicy maas-gateway-auth -n openshift-ingress -o jsonpath='gen={.metadata.generation} observed={.status.observedGeneration}{\"\\n\"}'   → 兩個數字相等"
echo "  ③ 匿名呼叫模型 → 401（不是 503）"
