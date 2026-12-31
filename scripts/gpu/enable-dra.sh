#!/usr/bin/env bash
# enable-dra.sh — 在 OpenShift 啟用 NVIDIA GPU Operator 的 DRA 模式
#
# 目的：
#   從 nvidia-gpu-operator namespace 的 gpu-operator-certified CSV 取出 alm-examples，
#   產生並套用 GPUCluster（DRA driver）與 NVIDIADriver（GPU driver），等待 CR ready，
#   最後印出 DRA 驗證指令。
#
# 前置：
#   1. 已安裝 Node Feature Discovery Operator，且 NodeFeatureDiscovery CR Available；
#      節點需有 label feature.node.kubernetes.io/pci-10de.present=true。
#   2. 已安裝 NVIDIA GPU Operator（CSV gpu-operator-certified Succeeded）。
#   3. 叢集沒有 ClusterPolicy（DRA 與 Device Plugin 模式不可並存）。
#   4. OpenShift 4.21+（官方驗證 4.22），Kubernetes 1.34.2+；CRI-O 已支援 CDI。
#
# 使用方式：
#   bash scripts/gpu/enable-dra.sh
#   bash scripts/gpu/enable-dra.sh --no-dynamic-mig
#   bash scripts/gpu/enable-dra.sh --driver-version 595.112.13
#   bash scripts/gpu/enable-dra.sh --dry-run
#   bash scripts/gpu/enable-dra.sh --help
#
# 參數：
#   --driver-version <ver>   NVIDIA driver 版本；預設 595.112.07。
#   --no-dynamic-mig         不啟用 GPUCluster.spec.draDriver.featureGates.DynamicMIG
#                            （預設啟用；DynamicMIG 是 alpha，僅 MIG 測試需要）。
#   --wait-timeout <sec>     等待 GPUCluster／NVIDIADriver ready 的秒數；預設 600。
#   --no-wait                套用後不等待，直接輸出驗證指令。
#   --dry-run                只檢查與產生清單，不變更叢集。
#   -h, --help               顯示本 header。
#   未知參數會 FAIL 並以退出碼 1 結束。
#
# 環境變數：
#   GPU_NS          GPU Operator namespace；預設 nvidia-gpu-operator。
#   DRIVER_VERSION  等同 --driver-version。
#   WAIT_TIMEOUT    等同 --wait-timeout。
#   NO_COLOR        保留相容（本腳本目前不使用顏色）。
#
# 依賴：
#   oc、jq、awk、grep、sed、mktemp、sleep。
#
# 產出／副作用：
#   建立或更新叢集資源 GPUCluster（預設名稱 gpu-cluster）與
#   NVIDIADriver（預設名稱 gpu-driver）；不建立 ClusterPolicy。
#
# 退出碼：
#   0 = 完成（允許 WARN）；1 = 參數錯誤、前置不符或套用／等待失敗。
#
# 相關文件：
#   platform-config/gpu/README.md
set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }
info() { echo "  → $*"; }
warn() { echo "[WARN] $*" >&2; }
pass() { echo "[PASS] $*"; }

GPU_NS="${GPU_NS:-nvidia-gpu-operator}"
DRIVER_VERSION="${DRIVER_VERSION:-595.112.07}"
DYNAMIC_MIG=true
WAIT_TIMEOUT="${WAIT_TIMEOUT:-600}"
WAIT_READY=true
DRY_RUN=false

while [ $# -gt 0 ]; do
  case "$1" in
    --driver-version)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--driver-version 需要一個版本（例 595.112.07）"
      DRIVER_VERSION="$2"; shift 2 ;;
    --no-dynamic-mig)
      DYNAMIC_MIG=false; shift ;;
    --wait-timeout)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--wait-timeout 需要秒數（例 600）"
      WAIT_TIMEOUT="$2"; shift 2 ;;
    --no-wait)
      WAIT_READY=false; shift ;;
    --dry-run)
      DRY_RUN=true; shift ;;
    -h|--help)
      awk 'NR>1 { if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *)
      die "未知參數：$1（用 --help 看用法）" ;;
  esac
done

case "$WAIT_TIMEOUT" in ''|*[!0-9]*)
  die "--wait-timeout 必須是非負整數：$WAIT_TIMEOUT" ;;
esac

for cmd in oc jq awk grep sed mktemp sleep; do
  command -v "$cmd" >/dev/null 2>&1 || die "找不到 $cmd"
done

echo "== 前置檢查 =="

# NFD Operator／CR 必須存在且 Available=True
if ! oc get crd nodefeaturediscoveries.nfd.openshift.io >/dev/null 2>&1; then
  die "找不到 NodeFeatureDiscovery CRD；請先安裝 NFD Operator（見 platform-config/gpu/README.md）"
fi
if ! oc get nodefeaturediscovery -A -o json 2>/dev/null \
  | jq -e '.items | map(select(.status.conditions[]? | select(.type=="Available" and .status=="True"))) | length > 0' >/dev/null 2>&1; then
  die "NodeFeatureDiscovery 沒有 Available=True 的實例；請確認 NFD Operator 與 nfd-instance 已就緒（oc apply -k platform-config/gpu/01-nfd）"
fi
pass "NFD NodeFeatureDiscovery Available"

if ! oc get nodes -l feature.node.kubernetes.io/pci-10de.present=true --no-headers 2>/dev/null | grep -q .; then
  die "找不到節點標籤 feature.node.kubernetes.io/pci-10de.present=true；請等 NFD worker 完成或檢查 oc get pods -n openshift-nfd"
fi
GPU_NODES="$(oc get nodes -l feature.node.kubernetes.io/pci-10de.present=true --no-headers 2>/dev/null | awk '{print $1}' | tr '\n' ' ')"
pass "GPU 節點已由 NFD 標記：${GPU_NODES% }"

# DRA 模式不能與 ClusterPolicy 並存
if oc get clusterpolicy --no-headers 2>/dev/null | grep -q .; then
  die "叢集已有 ClusterPolicy（Device Plugin 模式）；DRA 模式不可與其並存。請先移除 ClusterPolicy 再執行"
fi
pass "叢集沒有 ClusterPolicy（可走 DRA）"

CSV="$(oc get csv -n "$GPU_NS" -o name 2>/dev/null | grep 'gpu-operator-certified' | head -1 | cut -d/ -f2 || true)"
[ -n "$CSV" ] || die "在 $GPU_NS 找不到 gpu-operator-certified CSV"
PHASE="$(oc get csv "$CSV" -n "$GPU_NS" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
[ "$PHASE" = "Succeeded" ] || die "CSV $CSV 尚未 Succeeded（目前：${PHASE:-未知}）"
pass "GPU Operator CSV Succeeded：$CSV"

echo "== 產生 GPUCluster / NVIDIADriver =="

TMPD="$(mktemp -d 2>/dev/null || echo "/tmp/enable-dra.$$")"
trap 'rm -rf "$TMPD"' EXIT

oc get csv "$CSV" -n "$GPU_NS" -o jsonpath='{.metadata.annotations.alm-examples}' > "$TMPD/alm.json"
[ -s "$TMPD/alm.json" ] || die "CSV $CSV 的 metadata.annotations.alm-examples 是空的"

jq -e 'map(select(.kind=="NVIDIADriver")) | length > 0' "$TMPD/alm.json" >/dev/null \
  || die "CSV alm-examples 沒有 NVIDIADriver 範例（GPU Operator 版本可能不支援 DRA）"
jq -e 'map(select(.kind=="GPUCluster")) | length > 0' "$TMPD/alm.json" >/dev/null \
  || die "CSV alm-examples 沒有 GPUCluster 範例（需要 GPU Operator 26.7+）"

jq --arg ver "$DRIVER_VERSION" '
  map(select(.kind=="NVIDIADriver"))[0]
  | .spec.repository = "nvcr.io/nvidia"
  | .spec.image = "driver"
  | .spec.version = $ver
' "$TMPD/alm.json" > "$TMPD/nvidiadriver.json"

if [ "$DYNAMIC_MIG" = true ]; then
  jq '
    map(select(.kind=="GPUCluster"))[0]
    | .spec.draDriver.featureGates.DynamicMIG = true
  ' "$TMPD/alm.json" > "$TMPD/gpucluster.json"
else
  jq '
    map(select(.kind=="GPUCluster"))[0]
    | .spec.draDriver.featureGates.DynamicMIG = false
  ' "$TMPD/alm.json" > "$TMPD/gpucluster.json"
fi

GPUCLUSTER_NAME="$(jq -r '.metadata.name // empty' "$TMPD/gpucluster.json")"
DRIVER_NAME="$(jq -r '.metadata.name // empty' "$TMPD/nvidiadriver.json")"
GPUCLUSTER_NS="$(jq -r '.metadata.namespace // empty' "$TMPD/gpucluster.json")"
DRIVER_NS="$(jq -r '.metadata.namespace // empty' "$TMPD/nvidiadriver.json")"
GPUCLUSTER_NS="${GPUCLUSTER_NS:-$GPU_NS}"
DRIVER_NS="${DRIVER_NS:-$GPU_NS}"
[ -n "$GPUCLUSTER_NAME" ] || die "GPUCluster 範例缺少 metadata.name"
[ -n "$DRIVER_NAME" ] || die "NVIDIADriver 範例缺少 metadata.name"

echo "  GPUCluster  : $GPUCLUSTER_NS/$GPUCLUSTER_NAME（DynamicMIG=$DYNAMIC_MIG）"
echo "  NVIDIADriver: $DRIVER_NS/$DRIVER_NAME（driver=$DRIVER_VERSION，repository=nvcr.io/nvidia）"
echo "  GPU 節點    : ${GPU_NODES% }"

if [ "$DRY_RUN" = true ]; then
  echo ""
  echo "[dry-run] 將套用以下資源："
  echo "  oc apply -n $DRIVER_NS -f $TMPD/nvidiadriver.json"
  echo "  oc apply -n $GPUCLUSTER_NS -f $TMPD/gpucluster.json"
  echo "[dry-run] 略過實際套用。"
  exit 0
fi

oc apply -n "$DRIVER_NS" -f "$TMPD/nvidiadriver.json"
oc apply -n "$GPUCLUSTER_NS" -f "$TMPD/gpucluster.json"
pass "已套用 GPUCluster/$GPUCLUSTER_NAME 與 NVIDIADriver/$DRIVER_NAME"

LIVE_DYNAMIC_MIG="$(oc get gpucluster "$GPUCLUSTER_NAME" -n "$GPUCLUSTER_NS" -o jsonpath='{.spec.draDriver.featureGates.DynamicMIG}' 2>/dev/null || true)"
if [ "$DYNAMIC_MIG" = true ] && [ "$LIVE_DYNAMIC_MIG" != "true" ]; then
  warn "live GPUCluster 的 spec.draDriver.featureGates.DynamicMIG=${LIVE_DYNAMIC_MIG:-<空>}，與期望 true 不符；請檢查 CRD schema 或是否被其他控制器覆寫"
else
  info "live GPUCluster spec.draDriver.featureGates.DynamicMIG=${LIVE_DYNAMIC_MIG:-<未設定>}"
fi

if [ "$WAIT_READY" = true ]; then
  echo ""
  echo "== 等待 GPUCluster／NVIDIADriver ready（上限 ${WAIT_TIMEOUT}s）=="
  START=$SECONDS
  while :; do
    gs="$(oc get gpucluster "$GPUCLUSTER_NAME" -n "$GPUCLUSTER_NS" --no-headers 2>/dev/null | awk '{print $2}' || true)"
    ds="$(oc get nvidiadriver "$DRIVER_NAME" -n "$DRIVER_NS" --no-headers 2>/dev/null | awk '{print $2}' || true)"
    gs_lc="$(printf '%s' "$gs" | tr '[:upper:]' '[:lower:]')"
    ds_lc="$(printf '%s' "$ds" | tr '[:upper:]' '[:lower:]')"
    if [ "$gs_lc" = "ready" ] && [ "$ds_lc" = "ready" ]; then
      pass "GPUCluster=$gs NVIDIADriver=$ds"
      break
    fi
    elapsed=$((SECONDS - START))
    if [ "$elapsed" -ge "$WAIT_TIMEOUT" ]; then
      die "等待逾時（GPUCluster=${gs:-?} NVIDIADriver=${ds:-?}）；可能仍在拉映像／編譯 driver，請稍後查看 oc get pods -n $GPU_NS，或用 --no-wait／加大 --wait-timeout"
    fi
    info "等待中 ${elapsed}s/${WAIT_TIMEOUT}s（GPUCluster=${gs:-?} NVIDIADriver=${ds:-?}）"
    sleep 5
  done
fi

echo ""
echo "== 完成 =="
echo "注意：DRA 模式不會提供 nvidia.com/gpu extended resource，而是以 DeviceClass／ResourceSlice 提供 GPU。"
echo "若 RHOAI／KServe 的工作負載仍請求 nvidia.com/gpu，請改用 ClusterPolicy（Device Plugin）模式。"
echo ""
echo "驗證指令："
echo "  oc get gpucluster $GPUCLUSTER_NAME -n $GPUCLUSTER_NS"
echo "  oc get gpucluster $GPUCLUSTER_NAME -n $GPUCLUSTER_NS -o jsonpath='{.spec.draDriver.featureGates}{\"\\n\"}'  # 預期 {\"DynamicMIG\":true}（--no-dynamic-mig 為 false）"
echo "  oc get nvidiadriver $DRIVER_NAME -n $DRIVER_NS"
echo "  oc get pods -n $GPU_NS"
echo "  oc get deviceclass"
echo "  oc get resourceslice -o wide"
echo "  oc get resourceslice -o yaml | grep -A1 'profile:'"
