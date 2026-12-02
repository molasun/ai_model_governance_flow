#!/usr/bin/env bash
# gpu-cluster-precheck.sh — GPU 叢集部署前的唯讀能力檢查
#
# 目的：
#   檢查 GPU 節點、GPU operator、KServe、MaaS、Gateway、StorageClass 與憑據，
#   協助判斷要用 LLMInferenceService、裸 Deployment，或先補齊平台元件。
#
# 使用方式：
#   KUBECONFIG=~/.kube/gpu bash scripts/gpu-cluster-precheck.sh
#   bash scripts/gpu-cluster-precheck.sh --help
#
# 參數：
#   -h, --help   顯示本 header；不連叢集。
#   不接受其他參數。
#
# 環境變數：
#   KUBECONFIG   GPU 叢集的 kubeconfig；預設 ~/.kube/config。
#
# 認證：
#   需要可連線的 oc session 或有效 KUBECONFIG。
#
# 依賴：
#   oc、python3、grep、sed、head。
#
# 副作用：
#   只讀；不建立、修改或刪除任何資源。
#
# 退出碼：
#   0 = 檢查完成；1 = 參數錯誤、缺少 oc/python3 或無法連線。
#
# 相關文件：
#   models/deploy/README.md
#   models/deploy/VERIFICATION.md
set -uo pipefail

# ==== 參數與前置 ====
# die <message>
# 目的：輸出錯誤並以 1 結束。
die() { echo "ERROR: $1" >&2; exit 1; }

case "${1:-}" in
  -h|--help) awk 'NR>1 { if ($0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
  '') ;;
  *) die "未知參數：$1（用 --help 看用法）" ;;
esac

command -v oc >/dev/null 2>&1 || die "找不到 oc"
command -v python3 >/dev/null 2>&1 || die "找不到 python3"

K="${KUBECONFIG:-$HOME/.kube/config}"
# oc <args...>
# 目的：固定使用指定 kubeconfig。
# 依賴：command oc、$K。
oc() { command oc --kubeconfig "$K" "$@"; }

# hr <title>
# 目的：輸出區塊標題。
hr() { echo; echo "── $* ────────────────────────────────────────"; }

if ! oc whoami --show-server >/dev/null 2>&1; then
  die "連不上叢集（KUBECONFIG=$K）→ 先 oc login 或確認 kubeconfig"
fi

# ==== 檢查 ====
hr "叢集"
oc whoami --show-server 2>/dev/null || echo "ERROR: 連不上"
oc version 2>/dev/null | head -2
echo "apps domain : $(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2>/dev/null || echo '?')"

hr "GPU 節點（決定能不能跑 FP8）"
echo "節點 / 可分配 GPU / 型號（型號由節點 label 或實例類型推）："
oc get nodes -o json 2>/dev/null | python3 -c '
import json, sys
d = json.load(sys.stdin)
for n in d["items"]:
    cap = n["status"].get("allocatable", {})
    g = cap.get("nvidia.com/gpu")
    if not g:
        continue
    name = n["metadata"]["name"]
    labels = n["metadata"].get("labels", {})
    it = labels.get("node.kubernetes.io/instance-type") or "?"
    zone = labels.get("topology.kubernetes.io/zone") or "?"
    print("  %-45s gpu=%s  type=%s  zone=%s" % (name, g, it, zone))
' || echo "  （解析失敗，改跑：oc get nodes -o jsonpath='{range .items[*]}{.metadata.name}{\" \"}{.status.allocatable.nvidia\\.com/gpu}{\"\\n\"}{end}'）"
echo "GPU operator / device plugin："
PODS_ALL="$(oc get pods -A 2>/dev/null || true)"
if [ -z "$PODS_ALL" ]; then
  echo "  （讀不到 Pod 清單：RBAC 或 API 連線問題，不是「沒裝」）"
else
  _hp="$(printf '%s\n' "$PODS_ALL" | grep -iE 'nvidia|gpu-operator' | sed -n '1,5p' || true)"
  if [ -n "$_hp" ]; then
    printf '%s\n' "$_hp"
  else
    echo "  （沒有 GPU operator / device plugin 的 Pod → 可能未安裝）"
  fi
fi

hr "KServe / 模型服務能力"
for crd in llminferenceservices.serving.kserve.io inferenceservices.serving.kserve.io \
           servingruntimes.serving.kserve.io clusterservingruntimes.serving.kserve.io; do
  if oc get crd "$crd" >/dev/null 2>&1; then
    echo "  ✅ $crd"
  else
    echo "  ❌ $crd"
  fi
done
echo "KServe 控制器："
DEPLOY_ALL="$(oc get deploy -A 2>/dev/null || true)"
_hd="$(printf '%s\n' "$DEPLOY_ALL" | grep -iE 'kserve|llmisvc|modelmesh' | sed -n '1,6p' || true)"
[ -n "$_hd" ] && printf '%s\n' "$_hd" || echo "  （沒有 KServe/llmisvc 控制器 → 需要先裝 KServe）"

hr "MaaS / Guardrails（決定要不要走 MaaS 路 A/B）"
for crd in maasmodelrefs.maas.opendatahub.io maasauthpolicies.maas.opendatahub.io \
           nemoguardrails.trustyai.opendatahub.io; do
  if oc get crd "$crd" >/dev/null 2>&1; then
    echo "  ✅ $crd"
  else
    echo "  ❌ $crd"
  fi
done
echo "既有模型 / 命名空間："
LLIS_ALL="$(oc get llminferenceservice -A 2>/dev/null || true)"
printf '%s\n' "$LLIS_ALL" | sed -n '1,5p'
NS_ALL="$(oc get namespaces 2>/dev/null || true)"
printf '%s\n' "$NS_ALL" | grep -iE 'llm|maas|model' | sed -n '1,5p' || true

hr "Gateway（LLMInferenceService 的 router 需要它）"
GC_ALL="$(oc get gatewayclass 2>/dev/null || true)"
if [ -n "$GC_ALL" ]; then
  printf '%s\n' "$GC_ALL" | sed -n '1,4p'
else
  echo "  （無 Gateway API → 無法用 router.route）"
fi
GW_ALL="$(oc get gateway -A 2>/dev/null || true)"
if [ -n "$GW_ALL" ]; then
  printf '%s\n' "$GW_ALL" | sed -n '1,5p'
else
  echo "  （無 Gateway 實例）"
fi

hr "儲存（模型快取；hf:// 通常需要 PVC 或足夠的 emptyDir）"
SC_ALL="$(oc get storageclass 2>/dev/null || true)"
printf '%s\n' "$SC_ALL" | sed -n '1,5p'
echo "預設 SC : $(oc get storageclass -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{" "}{end}' 2>/dev/null)"

hr "憑據（gated 模型需要；只顯示存不存在，不顯示內容）"
SEC_ALL="$(oc get secrets -A 2>/dev/null || true)"
_hs="$(printf '%s\n' "$SEC_ALL" | grep -iE 'hf-token|huggingface|ngc' | sed -n '1,5p' || true)"
if [ -n "$_hs" ]; then
  printf '%s\n' "$_hs"
else
  echo "  （沒找到 HF/pull secret；gated 模型要新建）"
fi

hr "結論提示"
echo "  - 有 nvidia.com/gpu 且 KServe/LLMInferenceService 存在 → 可走 LLMInferenceService（推薦）"
echo "  - 只有 GPU 沒有 KServe → 走 Deployment + vLLM（能跑，但沒 MaaS 整合）"
echo "  - GPU 若是 A10G/A100/V100 → 不要用 FP8 權重（改 bf16）"
echo "  - 有 maasmodelrefs CRD → 可走「路 B」（外部集群也發布到 MaaS）"
