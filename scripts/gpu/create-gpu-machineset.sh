#!/usr/bin/env bash
# create-gpu-machineset.sh — 複製現有 worker MachineSet 建立 GPU MachineSet（AWS）
#
# 目的：
#   在 OpenShift Machine API（AWS）上快速新增一個 GPU worker MachineSet，供 GPU 測試使用。
#
# 使用方式：
#   bash scripts/gpu/create-gpu-machineset.sh [副本數] [實例類型]
#   bash scripts/gpu/create-gpu-machineset.sh 2 g7.4xlarge
#   bash scripts/gpu/create-gpu-machineset.sh 1 g7e.4xlarge
#   bash scripts/gpu/create-gpu-machineset.sh --help
#
# 參數：
#   $1 副本數（預設 2；需為正整數）
#   $2 AWS instance type（預設 g7.4xlarge）
#
# 環境變數：
#   REF_MACHINESET   指定參考 worker MachineSet 名稱（預設自動取第一個 worker）
#   GPU_MACHINESET   指定新 MachineSet 名稱（預設把參考名稱中的 worker 改成 gpu）
#   MACHINESET_NS    MachineSet namespace（預設 openshift-machine-api）
#
# 注意：
#   - 目前只支援 AWS providerSpec（需要 .spec.template.spec.providerSpec.value.instanceType）。
#   - 同名 GPU MachineSet 已存在時會直接失敗，不會覆蓋既有資源。
#   - 新節點的 nvidia.com/gpu 需等 GPU Operator／device plugin 就緒後才會出現。
set -euo pipefail

case "${1:-}" in
  -h|--help)
    awk 'NR>1 { if ($0 !~ /^#/) exit; print }' "$0"
    exit 0
    ;;
esac

NAMESPACE="${MACHINESET_NS:-openshift-machine-api}"
NODE_NO="${1:-2}"
INSTANCE_TYPE="${2:-g7.4xlarge}"

if ! [[ "$NODE_NO" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: 副本數必須是正整數：$NODE_NO" >&2
  exit 1
fi

case "$INSTANCE_TYPE" in
  g7.2xlarge)   GPU_COUNT=1; VCPU=8;   MEMORY_MB=32768  ;;
  g7.4xlarge)   GPU_COUNT=1; VCPU=16;  MEMORY_MB=65536  ;;
  g7.8xlarge)   GPU_COUNT=1; VCPU=32;  MEMORY_MB=131072 ;;
  g7.12xlarge)  GPU_COUNT=2; VCPU=48;  MEMORY_MB=196608 ;;
  g7.24xlarge)  GPU_COUNT=4; VCPU=96;  MEMORY_MB=393216 ;;
  g7.48xlarge)  GPU_COUNT=8; VCPU=192; MEMORY_MB=786432 ;;
  g7e.2xlarge)  GPU_COUNT=1; VCPU=8;   MEMORY_MB=65536  ;;
  g7e.4xlarge)  GPU_COUNT=1; VCPU=16;  MEMORY_MB=131072 ;;
  g7e.8xlarge)  GPU_COUNT=1; VCPU=32;  MEMORY_MB=262144 ;;
  g7e.12xlarge) GPU_COUNT=2; VCPU=48;  MEMORY_MB=524288 ;;
  g7e.24xlarge) GPU_COUNT=4; VCPU=96;  MEMORY_MB=1048576 ;;
  g7e.48xlarge) GPU_COUNT=8; VCPU=192; MEMORY_MB=2097152 ;;
  *)
    echo "ERROR: 不支援的實例類型：${INSTANCE_TYPE}" >&2
    echo "支援：g7.{2,4,8,12,24,48}xlarge、g7e.{2,4,8,12,24,48}xlarge" >&2
    exit 1
    ;;
esac

for cmd in oc jq; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: 找不到 $cmd" >&2; exit 1; }
done

# 取得參考 worker MachineSet（多 AZ 時取排序後第一個；可用 REF_MACHINESET 覆寫）
if [[ -z "${REF_MACHINESET:-}" ]]; then
  REF_MACHINESET="$(oc get machinesets -n "$NAMESPACE" -o json 2>/dev/null \
    | jq -r '.items[] | select(.spec.template.metadata.labels["machine.openshift.io/cluster-api-machine-role"] == "worker") | .metadata.name' \
    | sort | head -1 || true)"
fi

if [[ -z "${REF_MACHINESET:-}" ]]; then
  echo "ERROR: 找不到 worker MachineSet（或無法連線叢集）；可用 REF_MACHINESET=<name> 指定" >&2
  exit 1
fi

if ! oc get machineset "$REF_MACHINESET" -n "$NAMESPACE" >/dev/null 2>&1; then
  echo "ERROR: 參考 MachineSet 不存在：$NAMESPACE/$REF_MACHINESET" >&2
  exit 1
fi

# 產生新名稱：將 worker 替換成 gpu；名稱不含 worker 時需自行指定 GPU_MACHINESET
GPU_MACHINESET="${GPU_MACHINESET:-${REF_MACHINESET/worker/gpu}}"
if [[ "$GPU_MACHINESET" == "$REF_MACHINESET" ]]; then
  echo "ERROR: 無法從 $REF_MACHINESET 推導 GPU MachineSet 名稱（名稱不含 worker）；請以 GPU_MACHINESET=<name> 指定" >&2
  exit 1
fi

if oc get machineset "$GPU_MACHINESET" -n "$NAMESPACE" >/dev/null 2>&1; then
  echo "ERROR: MachineSet 已存在：$NAMESPACE/$GPU_MACHINESET（不覆蓋既有資源；請先刪除或改用其他 GPU_MACHINESET）" >&2
  exit 1
fi

REF_JSON="$(oc get machineset "$REF_MACHINESET" -n "$NAMESPACE" -o json)"

if ! printf '%s' "$REF_JSON" \
  | jq -e '.spec.template.spec.providerSpec.value.instanceType != null' >/dev/null 2>&1; then
  echo "ERROR: 參考 MachineSet $REF_MACHINESET 的 providerSpec 缺少 instanceType；目前只支援 AWS MachineSet" >&2
  exit 1
fi

echo "參考 MachineSet: ${REF_MACHINESET}"
echo "新建 MachineSet: ${GPU_MACHINESET}"
echo "實例類型: ${INSTANCE_TYPE}（GPU=${GPU_COUNT}, vCPU=${VCPU}, 記憶體=${MEMORY_MB}MiB）"
echo "副本數: ${NODE_NO}"

printf '%s' "$REF_JSON" \
  | jq \
      --arg name "$GPU_MACHINESET" \
      --arg instance_type "$INSTANCE_TYPE" \
      --argjson replicas "$NODE_NO" \
      --arg gpu "$GPU_COUNT" \
      --arg vcpu "$VCPU" \
      --arg memory_mb "$MEMORY_MB" '
    del(
      .status,
      .metadata.selfLink,
      .metadata.uid,
      .metadata.resourceVersion,
      .metadata.creationTimestamp,
      .metadata.generation,
      .metadata.managedFields,
      .metadata.ownerReferences
    )
    | .metadata.name = $name
    | .metadata.labels = ((.metadata.labels // {})
        | .["machine.openshift.io/cluster-api-machineset"] = $name)
    | .metadata.annotations = ((.metadata.annotations // {})
        | del(.["kubectl.kubernetes.io/last-applied-configuration"])
        | .["machine.openshift.io/GPU"] = $gpu
        | .["machine.openshift.io/vCPU"] = $vcpu
        | .["machine.openshift.io/memoryMb"] = $memory_mb)
    | .spec.replicas = $replicas
    | .spec.selector.matchLabels = ((.spec.selector.matchLabels // {})
        | .["machine.openshift.io/cluster-api-machineset"] = $name)
    | .spec.template.metadata.labels = ((.spec.template.metadata.labels // {})
        | .["machine.openshift.io/cluster-api-machineset"] = $name)
    | .spec.template.spec.providerSpec.value.instanceType = $instance_type
  ' \
  | oc create -f -

echo "完成。驗證："
echo "  oc get machineset ${GPU_MACHINESET} -n ${NAMESPACE}"
echo "  oc get machines -n ${NAMESPACE} -l machine.openshift.io/cluster-api-machineset=${GPU_MACHINESET}"
