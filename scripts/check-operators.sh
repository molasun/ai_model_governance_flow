#!/usr/bin/env bash
# check-operators.sh — 檢查 OpenShift 必要 Operator 是否已安裝「且功能就緒」
#
# 目的：
#   以 CSV phase + 關鍵 CRD 註冊狀態，判斷 operator 是「裝好且可用」、
#   「裝好但 operand 尚未就緒」、或「根本沒裝」。輸出可供 install 前檢核。
#
# 使用方式：
#   bash scripts/check-operators.sh
#   bash scripts/check-operators.sh --list
#   bash scripts/check-operators.sh --server https://api.x.x:6443 --token <token> [--insecure]
#
# 參數：
#   --server <url>    Kubernetes API server；優先於 OC_SERVER。
#   --token <token>   API token；優先於 OC_TOKEN。
#   --insecure        跳過 TLS 憑證驗證；僅適用測試／示範叢集。
#   --list            列出 CSV / OperatorGroup / Subscription 現況；仍需登入。
#   -h, --help        顯示本 header。
#   未知參數會 FAIL 並以退出碼 1 結束。
#
# 環境變數：
#   OC_SERVER         未給 --server 時的 API server。
#   OC_TOKEN          未給 --token 時的 token。
#   NO_COLOR          設為非空值時停用 ANSI 顏色。
#
# 資料格式：
#   REQUIRED entry = <顯示名稱>|<匹配關鍵字>|<關鍵 CRD>|<operand 診斷指令>
#   後兩者可留空；只比對 CSV/Subscription 的 NAME 欄，同名多筆優先取 Succeeded。
#   CRD 留空 = 跳過該項檢查；hint 只在 CRD 未註冊時印出。
#   OPTIONAL_KW = 以 | 分隔的「顯示名稱」；這些項目的 CRD 未註冊只降級為 OPT。
#
# 依賴：
#   source-time：
#     lib/auth.sh         oc_login_required；需要呼叫方先定義 SERVER / TOKEN /
#                         INSECURE / die，成功後設定 TMPKC。
#     lib/k8s-check.sh    csv_snapshot / sub_snapshot / crd_snapshot /
#                         snap_csv_line / snap_sub_line / snap_crd_exists。
#   執行期命令：
#     oc、awk、sed、tr、date、mktemp、rm。
#   選用依賴：
#     scripts/patch-rhcl-operator.sh --check（存在且偵測到 RHCL 時才執行）。
#   全域狀態：
#     OPGS、CSV_SNAP、SUB_SNAP、CRD_SNAP、TMPKC。
#
# 副作用：
#   建立臨時 kubeconfig，trap cleanup 於離開時刪除；不修改叢集資源。
#   --list 只讀，但仍需要登入。
#
# 輸出：
#   Status / Operator / Version / Phase / CRD / Managed Namespace
#   Status = PASS / WARN / OPT / FAIL。
#
# 退出碼：
#   0 = 無 FAIL（允許 WARN/OPT）；1 = 有 FAIL 或參數錯誤。
#
# 相關文件：
#   scripts/README.md#check-operatorssh（判定與排查）
#   docs/design/script-standards.md（本專案腳本註解規範）
set -uo pipefail

REQUIRED=(
  "cert-manager-operator|cert-manager-operator|certificates.cert-manager.io"
  "openshift-gitops-operator|gitops-operator|applications.argoproj.io"
  "metallb-operator|metallb-operator|ipaddresspools.metallb.io"                 # = install_metallb.sh
  "rhcl-operator|rhcl-operator|kuadrants.kuadrant.io"                           # = install_gateway.sh
  # LWS：CRD 由 operand（lws-controller-manager，在 openshift-lws-operator）建立
  "leader-worker-set|leader-worker-set|leaderworkersets.leaderworkerset.x-k8s.io|oc get pods -n openshift-lws-operator"        # 複數 leaderworkersets（誤寫單數會永遠 missing）
  # ---- Observability（Phase 7：usage logging / tracing）----
  # operator 由使用者**手動安裝**（platform-config/observability/ 只交付 operand，不含 Subscription）；
  # 本段即為該手動前置的驗收清單：LokiStack CRD 由 loki-operator（裝在 openshift-operators-redhat）提供，
  # 沒有它就無法建立 LokiStack → usage logging 整段失效（不影響 MaaS 本身）
  "loki-operator|loki-operator|lokistacks.loki.grafana.com"
  "opentelemetry-operator|opentelemetry-operator|opentelemetrycollectors.opentelemetry.io"  # group 為 opentelemetry.io（沒有 core. 這層）
  "tempo-operator|tempo-operator|tempostacks.tempo.grafana.com"
  "cluster-observability-operator|cluster-observability|"                       # 關鍵 CRD 待確認，暫不檢查
  # ⚠️ Tekton 的 CRD（tasks/clustertasks/pipelines）不是由 CSV 安裝，而是 operator 建立
  #    TektonConfig 後由 TektonInstallerSet 於「執行期」部署 → 此項 WARN 代表 operand 尚未
  #    reconcile（TektonConfig 不存在／pipelines 被停用），不是 operator 沒裝好
  "openshift-pipelines-operator-rh|openshift-pipelines|clustertasks.tekton.dev|oc get tektonconfig,tektoninstallerset"
  "rhods-operator|rhods-operator|datascienceclusters.datasciencecluster.opendatahub.io"  # = install_maas.sh
)

# 選用 Operator（以「顯示名稱」比對，| 分隔）——未就緒**不影響本專案的 install 流程**：
#   install_metallb.sh / install_gateway.sh / install_maas.sh 的 Step 0 只檢查
#   metallb-operator / rhcl-operator / rhods-operator，不需要以下兩項。
#   LWS 只服務 KServe 多節點推理；Tekton 只服務 Data Science Pipelines。
#   → 「CSV 就緒但 operand CRD 未註冊」顯示 OPT（不計入 WARN），避免使用者誤以為
#     必須先修它才能繼續安裝。⚠️ 只降級這一段：CSV 異常／完全找不到仍算 WARN／FAIL
#     （那代表 operator 本身有問題，值得警示）。
OPTIONAL_KW="leader-worker-set|openshift-pipelines-operator-rh"

# ==== 參數解析 ====

# die <message>
# 目的：印出 [FAIL] 並以退出碼 1 結束；auth.sh 與參數解析都依賴此函式。
# 參數：$1 = 錯誤訊息。
# 依賴：echo、exit。
die() { echo "[FAIL] $1"; exit 1; }

# cleanup
# 目的：trap EXIT 時刪除暫時 kubeconfig；避免留下認證檔。
# 依賴：$TMPKC（auth.sh 設定）、rm。
# 呼叫時機：trap cleanup EXIT。
TMPKC=""
cleanup() { [ -n "$TMPKC" ] && rm -f "$TMPKC"; }
trap cleanup EXIT

SERVER="${OC_SERVER:-}"; TOKEN="${OC_TOKEN:-}"
INSECURE=false; LIST_ONLY=false
while [ $# -gt 0 ]; do
  case "$1" in
    --server)
      [ $# -ge 2 ] || die "--server 需要一個 URL"
      SERVER="$2"; shift 2 ;;
    --token)
      [ $# -ge 2 ] || die "--token 需要一個 token"
      TOKEN="$2"; shift 2 ;;
    --insecure) INSECURE=true;   shift ;;
    --list)     LIST_ONLY=true;  shift ;;
    -h|--help)  awk 'NR>1 { if ($0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
    *)          die "未知參數：$1（用 --help 看用法）" ;;
  esac
done

# ==== 顏色與 CLI 前置 ====
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_PASS=$'\033[0;32m'; C_FAIL=$'\033[0;31m'; C_WARN=$'\033[0;33m'; C_RESET=$'\033[0m'; C_HDR=$'\033[1;36m'
else
  C_PASS=''; C_FAIL=''; C_WARN=''; C_RESET=''; C_HDR=''
fi

command -v oc >/dev/null 2>&1 || die "找不到 oc CLI，請先安裝"

# ==== 認證 ====
# 依賴：lib/auth.sh 的 oc_login_required；需要 SERVER / TOKEN / INSECURE / die。
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/auth.sh"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/k8s-check.sh"
oc_login_required
CLUSTER="$(oc whoami --show-server 2>/dev/null)"

# ==== --list：列出現況 ====
# 目的：列出 CSV / OperatorGroup / Subscription，供校正關鍵字與 CRD 名稱。
# 依賴：oc、CLI 認證已完成。
if [ "$LIST_ONLY" = true ]; then
  printf '%b== CSV（Operator 實例） ==%b\n' "$C_HDR" "$C_RESET"
  oc get csv -A -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,PHASE:.status.phase,VERSION:.spec.version' 2>/dev/null
  printf '\n%b== OperatorGroup（Managed Namespace 來源） ==%b\n' "$C_HDR" "$C_RESET"
  oc get operatorgroup -A -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,TARGETS:.spec.targetNamespaces' 2>/dev/null
  printf '\n%b== Subscription ==%b\n' "$C_HDR" "$C_RESET"
  oc get subscription -A -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,INSTALLED_CSV:.status.installedCSV' 2>/dev/null
  exit 0
fi

# ==== 批量快照 ====
# 目的：以 3 次 API 呼叫取得 CSV / Subscription / CRD 快照，供主迴圈記憶體匹配。
# 依賴：lib/k8s-check.sh 的 csv_snapshot / sub_snapshot / crd_snapshot。
csv_snapshot; sub_snapshot; crd_snapshot
OPGS=$(oc get operatorgroup -A -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.spec.targetNamespaces}{"\n"}{end}' 2>/dev/null)

# managed_ns_of <namespace>
# 目的：由 OperatorGroup 的 targetNamespaces 推導 Managed Namespace 顯示字串。
# 參數：$1 = CSV/Subscription 所在 namespace。
# 輸出：stdout；空 namespace → "-"；查無 → "Unknown"；空 targets → "All Namespaces"。
# 依賴：$OPGS、awk、sed、tr。
# 注意：jsonpath 的 targetNamespaces 形如 ["ns1","ns2"]，需同時去掉 [] 與 ""。
# 呼叫者：主檢查迴圈。
managed_ns_of() {
  local ns="$1" line t
  [ -z "$ns" ] && { printf '%s' "-"; return; }
  line=$(printf '%s\n' "$OPGS" | awk -v ns="$ns" '$1==ns {print; exit}')
  [ -z "$line" ] && { printf '%s' "Unknown"; return; }
  t=$(printf '%s' "$line" | sed 's/^[^ ]*[ ]*//' | tr -d '[]"' | sed 's/^ *//; s/ *$//')
  if [ -z "$t" ]; then printf '%s' "All Namespaces"; else printf '%s' "$t" | tr ' ' ','; fi
}

# ==== 主檢查迴圈 ====
# 目的：逐項比對 REQUIRED 清單，輸出 PASS / WARN / OPT / FAIL 並累計計數。
# 依賴：snap_csv_line / snap_sub_line / snap_crd_exists / managed_ns_of。
# 規則：CSV Succeeded + CRD OK → PASS；選用項 CRD missing → OPT；其餘 → WARN/FAIL。
# 注意：OPT 只降級「CSV 就緒但 operand CRD 未註冊」；CSV 異常或完全找不到仍算 WARN/FAIL。
echo "Operator 就緒檢查（$(date '+%Y-%m-%d %H:%M:%S')）"
echo "叢集：$CLUSTER"
echo ""
printf '%-8s %-34s %-10s %-13s %-8s %s\n' "Status" "Operator" "Version" "Phase" "CRD" "Managed Namespace"
printf '%s\n' "-----------------------------------------------------------------------------------------------"

PASS=0; FAIL=0; WARN=0; OPT=0
WARN_ITEMS=""; FAIL_ITEMS=""; OPT_ITEMS=""
for entry in "${REQUIRED[@]}"; do
  IFS='|' read -r name kw crd hint <<< "$entry"

  is_opt=false
  case "|$OPTIONAL_KW|" in *"|$name|"*) is_opt=true ;; esac

  csv_line="$(snap_csv_line "$kw")"
  sub_line="$(snap_sub_line "$kw")"
  ns=""

  if [ -n "$csv_line" ]; then
    read -r csv_ns _ phase ver <<< "$csv_line"
    ns="$csv_ns"
    if [ "$phase" = "Succeeded" ]; then
      if [ -z "$crd" ]; then
        crd_disp="-"; crd_ok=true
      elif snap_crd_exists "$crd"; then
        crd_disp="OK"; crd_ok=true
      else
        crd_disp="missing"; crd_ok=false
      fi
      mns="$(managed_ns_of "$ns")"
      if [ "$crd_ok" = true ]; then
        printf '%b%-8s%b %-34s %-10s %-13s %-8s %s\n' "$C_PASS" "PASS" "$C_RESET" "$name" "$ver" "$phase" "$crd_disp" "$mns"
        PASS=$((PASS+1))
      elif [ "$is_opt" = true ]; then
        # 選用項：operand 尚未部署 → 只影響加值能力，不影響本專案安裝 → OPT（不計入 WARN）
        printf '%b%-8s%b %-34s %-10s %-13s %-8s %s\n' "$C_HDR" "OPT" "$C_RESET" "$name" "$ver" "$phase" "$crd_disp" "$mns"
        OPT=$((OPT+1)); OPT_ITEMS+="$name：CRD $crd 未註冊（operand 尚未部署；不影響本專案安裝）"$'\n'
        [ -n "$hint" ] && OPT_ITEMS+="     └ 需要時排查：$hint"$'\n'
      else
        printf '%b%-8s%b %-34s %-10s %-13s %-8s %s\n' "$C_WARN" "WARN" "$C_RESET" "$name" "$ver" "$phase" "$crd_disp" "$mns"
        WARN=$((WARN+1)); WARN_ITEMS+="$name：CSV 就緒但 CRD $crd 未註冊"$'\n'
        # operand 級 CRD：CSV Succeeded 只代表 operator 本體裝好，CRD 由 operand 於執行期建立
        [ -n "$hint" ] && WARN_ITEMS+="     └ operand 診斷：$hint"$'\n'
      fi
    else
      mns="$(managed_ns_of "$ns")"
      printf '%b%-8s%b %-34s %-10s %-13s %-8s %s\n' "$C_WARN" "WARN" "$C_RESET" "$name" "$ver" "$phase" "-" "$mns"
      WARN=$((WARN+1)); WARN_ITEMS+="$name：CSV phase=$phase（尚未就緒）"$'\n'
    fi
  elif [ -n "$sub_line" ]; then
    read -r sub_ns _ <<< "$sub_line"
    printf '%b%-8s%b %-34s %-10s %-13s %-8s %s\n' "$C_WARN" "WARN" "$C_RESET" "$name" "-" "No CSV yet" "-" "$(managed_ns_of "$sub_ns")"
    WARN=$((WARN+1)); WARN_ITEMS+="$name：有 Subscription 但無 CSV（安裝中或失敗）"$'\n'
  else
    printf '%b%-8s%b %-34s %-10s %-13s %-8s %s\n' "$C_FAIL" "FAIL" "$C_RESET" "$name" "-" "Not found" "-" "-"
    FAIL=$((FAIL+1)); FAIL_ITEMS+="$name"$'\n'
  fi
done

echo ""
printf '%bPASS: %d%b  %bWARN: %d%b  %bFAIL: %d%b' \
  "$C_PASS" "$PASS" "$C_RESET" "$C_WARN" "$WARN" "$C_RESET" "$C_FAIL" "$FAIL" "$C_RESET"
[ "$OPT" -gt 0 ] && printf '  %bOPT: %d%b' "$C_HDR" "$OPT" "$C_RESET"
echo ""

# ==== 排查提示 ====
# 目的：彙整 WARN/FAIL/OPT 明細與對應 oc 查詢指令。
# 依賴：WARN_ITEMS / FAIL_ITEMS / OPT_ITEMS、sed、tr。
if [ "$WARN" -gt 0 ] || [ "$FAIL" -gt 0 ] || [ "$OPT" -gt 0 ]; then
  echo ""
  echo "排查提示："
  [ -n "$WARN_ITEMS" ] && printf '  [WARN]\n%b' "$WARN_ITEMS" | sed 's/^/    /'
  [ -n "$FAIL_ITEMS" ] && printf '  [FAIL] 未安裝：%s' "$FAIL_ITEMS" | tr '\n' ' ' && echo ""
  [ -n "$OPT_ITEMS" ] && printf '  [OPT] 選用 Operator 未就緒 —— 不影響本專案安裝流程，可略過\n%b' "$OPT_ITEMS" | sed 's/^/    /'
  echo "    · CSV 未就緒/無 CSV：oc get csv -A | grep -i <關鍵字>；oc get subscription -A | grep -i <關鍵字>"
  echo "    · CRD 未註冊：oc get crd | grep -i <crd 名>"
  echo "    · operand 級 CRD（如 Tekton 的 clustertasks）：由 operator 於執行期建立，需確認 operand CR 已 reconcile（oc get tektonconfig,tektonpipeline）"
  echo "    · 叢集完整現況：bash scripts/check-operators.sh --list"
fi

# ==== RHCL 平台設定檢查 ====
# 目的：檢查 RHCL operator 的 CPU limit 是否足夠；存在 ≠ 可用。
# 依賴：SELF_DIR、patch-rhcl-operator.sh --check（選用）、sed、head。
# 注意：RHCL 1.4.3 預設 cpu limit=200m 且 request=limit，會讓 /readyz 週期性
#       超時 → operator 被 liveness 殺掉 → AuthPolicy 無法 reconcile → 對外模型
#       一律 503 wasm_fail_stream（2026-11-23 實測）。所以這裡驗的是「設得夠不夠」。
PLAT_WARN=0
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# ⚠️ 不要寫 `oc ... | grep -qi`：grep -q 命中即退出 → oc 收到 SIGPIPE →
#    pipefail 讓整條 pipeline 失敗 → 條件永遠不成立（lib/k8s-check.sh 開頭就警告過）。
_CSVS="$(oc get csv -A -o name 2>/dev/null || true)"
case "$_CSVS" in
  *rhcl*|*kuadrant-operator*) _HAS_RHCL=1 ;;
  *)                          _HAS_RHCL=0 ;;
esac
if [ -x "$SELF_DIR/patch-rhcl-operator.sh" ] && [ "$_HAS_RHCL" = "1" ]; then
  echo ""
  if "$SELF_DIR/patch-rhcl-operator.sh" --check >/tmp/rhcl-check.out 2>&1; then
    _cpu="$(sed -n 's/.*cpu limit=\([^ ]*\).*/\1/p' /tmp/rhcl-check.out | head -1)"
    echo "[OK] RHCL operator 資源合規（cpu limit=${_cpu:-?}）"
  else
    echo "[WARN] RHCL operator CPU limit 過低 —— 會讓 /readyz 超時 → AuthPolicy 無法 reconcile"
    echo "       → 新掛上 MaaS 的模型對外 503（wasm_fail_stream）"
    echo "       修法：bash scripts/patch-rhcl-operator.sh"
    PLAT_WARN=$((PLAT_WARN + 1))
  fi
fi

# ==== 結論與退出碼 ====
# 目的：依 FAIL / WARN / OPT / PLAT_WARN 輸出總結並決定退出碼。
# 退出碼：有 FAIL → 1；其餘 → 0（WARN/OPT 不阻擋）。
[ "$FAIL" -gt 0 ] && { echo ""; echo "有 Operator 缺失，請先安裝後再繼續。"; exit 1; }
echo ""
if [ "$WARN" -gt 0 ]; then
  echo "必要 Operator 均已安裝，但有 $WARN 項待就緒（見上方排查提示）。"
  [ "$OPT" -gt 0 ] && echo "（另有 $OPT 項選用 Operator 未就緒，不影響安裝，可略過。）"
elif [ "$OPT" -gt 0 ]; then
  echo "必要 Operator 均已安裝且功能就緒；另有 $OPT 項選用 Operator 未就緒（不影響安裝，可略過）。"
else
  echo "必要 Operator 均已安裝且功能就緒。"
fi
if [ "$PLAT_WARN" -gt 0 ]; then
  echo ""
  echo "⚠️  另有 1 項「設定不合規」（不是缺 Operator，是資源設得太低）：RHCL operator。"
  echo "    它不會擋安裝，但會讓 MaaS 對外模型失敗；請執行 scripts/patch-rhcl-operator.sh。"
fi
exit 0
