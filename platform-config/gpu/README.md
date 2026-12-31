# GPU／DRA 操作手冊（AWS MachineSet、NFD、DynamicMIG）

本檔是 GPU 節點與 DRA／DynamicMIG 操作的唯一入口，涵蓋：

- `scripts/gpu/create-gpu-machineset.sh`：在 AWS 建立 GPU worker MachineSet
- `platform-config/gpu/01-nfd`：Node Feature Discovery（NFD）CR
- `scripts/gpu/enable-dra.sh`：以 `GPUCluster`／`NVIDIADriver` 啟用 NVIDIA DRA 模式
- `platform-config/gpu/dra`：`dra-sample` namespace 的 ResourceClaimTemplate／Deployment 測試資源

與 MaaS 主鏈路沒有直接依賴，可在 GPU 叢集上獨立套用。

## 相依順序

1. **前置 Operator**：NFD Operator 與 NVIDIA GPU Operator 已安裝；DRA 模式不可有 `ClusterPolicy`。
2. **GPU 節點**：既有 GPU 節點，或以 `scripts/gpu/create-gpu-machineset.sh` 建立。
3. **NFD CR**：套用 `platform-config/gpu/01-nfd` → 等 `NodeFeatureDiscovery` `Available=True` → 確認節點出現 `feature.node.kubernetes.io/pci-10de.present=true`。
4. **DRA**：執行 `scripts/gpu/enable-dra.sh` → `NVIDIADriver`／`GPUCluster` 為 `ready` → 確認 `DynamicMIG=true`。
5. **測試**：套用 `platform-config/gpu/dra` → 依「4. 逐步驗證流程」scale 測試 → 清理。

## 檔案結構

```
platform-config/gpu/
├── README.md                          # 本檔（唯一操作入口）
├── 01-nfd/
│   ├── kustomization.yaml
│   └── nodefeaturediscovery.yaml      # NodeFeatureDiscovery nfd-instance（openshift-nfd）
└── dra/
    ├── kustomization.yaml
    ├── namespace.yaml                 # dra-sample
    ├── resourceclaimtemplate-small.yaml
    ├── deployment-small.yaml          # replicas: 0
    ├── resourceclaimtemplate-big.yaml
    └── deployment-big.yaml            # replicas: 0

scripts/gpu/
├── create-gpu-machineset.sh           # AWS GPU MachineSet（詳見本檔步驟 0）
└── enable-dra.sh                      # 啟用 DRA／NVIDIADriver（詳見本檔步驟 2）
```

`dra/` 的 Deployment 預設 `replicas: 0`，套用後只建立 namespace、ResourceClaimTemplate 與 Deployment，
不會自動佔用 GPU；實際測試由下面步驟手動 scale。

## 前置條件

- 已 `oc login` 到目標叢集，具備叢集管理權限（`cluster-admin`）；本機有 `oc`、`jq`。
- **NFD Operator** 已安裝於 `openshift-nfd`：
  ```bash
  oc get csv -n openshift-nfd | grep -i nfd
  ```
- **NVIDIA GPU Operator** 已安裝（`nvidia-gpu-operator` namespace 的 `gpu-operator-certified` CSV 為 `Succeeded`），且叢集 **沒有** `ClusterPolicy`（DRA 模式需使用 `GPUCluster`，兩者不可並存）：
  ```bash
  oc get csv -n nvidia-gpu-operator | grep gpu-operator-certified
  oc get clusterpolicy
  ```
- OpenShift 4.21+（官方驗證 4.22）、Kubernetes 1.34.2+；`resource.k8s.io/v1` 可用；CRI-O 支援 CDI。
- 若要用 MachineSet 建立新節點：叢集是 **AWS** 上的 OpenShift，且至少有一個 `worker` MachineSet 可作為複本；AWS 帳號在目標 Region／AZ 有對應 GPU instance type 的配額與容量（例如 `g7.4xlarge`、`g7e.4xlarge`），並有 `openshift-machine-api` namespace 的讀寫權限。
- 節點要出現 `nvidia.com/gpu`（Device Plugin 模式）或走 DRA 分配，都需先安裝並就緒 GPU Operator。

## 0. 建立 GPU 節點（AWS MachineSet，選配）

若已有 GPU 節點可跳過本節，直接從「1. 套用 NFD CR」開始。

### 使用方式

```bash
# 預設：2 台 g7.4xlarge（1 GPU, 16 vCPU, 64 GiB）
bash scripts/gpu/create-gpu-machineset.sh

# 指定 2 台 g7.4xlarge
bash scripts/gpu/create-gpu-machineset.sh 2 g7.4xlarge

# 指定 1 台 g7e.4xlarge
bash scripts/gpu/create-gpu-machineset.sh 1 g7e.4xlarge
```

也可以直接執行（需先 `chmod +x`）：

```bash
chmod +x scripts/gpu/create-gpu-machineset.sh
./scripts/gpu/create-gpu-machineset.sh 2 g7.4xlarge
```

### 支援的實例類型

| Instance type | GPU | vCPU | 記憶體（MiB） |
|---|---:|---:|---:|
| `g7.2xlarge` | 1 | 8 | 32768 |
| `g7.4xlarge` | 1 | 16 | 65536 |
| `g7.8xlarge` | 1 | 32 | 131072 |
| `g7.12xlarge` | 2 | 48 | 196608 |
| `g7.24xlarge` | 4 | 96 | 393216 |
| `g7.48xlarge` | 8 | 192 | 786432 |
| `g7e.2xlarge` | 1 | 8 | 65536 |
| `g7e.4xlarge` | 1 | 16 | 131072 |
| `g7e.8xlarge` | 1 | 32 | 262144 |
| `g7e.12xlarge` | 2 | 48 | 524288 |
| `g7e.24xlarge` | 4 | 96 | 1048576 |
| `g7e.48xlarge` | 8 | 192 | 2097152 |

> `machine.openshift.io/GPU`、`vCPU`、`memoryMb` 註解會寫入新的 MachineSet，供 Cluster Autoscaler／工具辨識；
> 實際規格仍以 AWS instance type 為準。請確認所選 Region／AZ 支援該 instance type。

### 選擇參考 MachineSet／自訂新名稱

腳本預設會取第一個符合 `machine.openshift.io/cluster-api-machine-role=worker` 的 MachineSet，
並把名稱中的 `worker` 換成 `gpu` 作為新 MachineSet 名稱。必要時可覆寫：

```bash
REF_MACHINESET="mycluster-worker-us-east-1b" \
GPU_MACHINESET="mycluster-gpu-us-east-1b" \
bash scripts/gpu/create-gpu-machineset.sh 2 g7.4xlarge
```

> 多 AZ 的叢集若有多個 worker MachineSet，範例只會複製「排序後第一個」所在的 AZ／Subnet。
> 若要把 GPU 節點放到特定 AZ，請用 `REF_MACHINESET` 明確指定該 AZ 的 worker MachineSet。

### 腳本做了什麼

1. 複製指定 worker MachineSet 的定義，清除 status、uid、resourceVersion、creationTimestamp、generation、managedFields、ownerReferences 與舊的 `kubectl.kubernetes.io/last-applied-configuration`。
2. 更新新 MachineSet 的：
   - `metadata.name`
   - `metadata.labels["machine.openshift.io/cluster-api-machineset"]`
   - `metadata.annotations["machine.openshift.io/GPU"]` / `vCPU` / `memoryMb`
   - `spec.replicas`
   - `spec.selector.matchLabels["machine.openshift.io/cluster-api-machineset"]`
   - `spec.template.metadata.labels["machine.openshift.io/cluster-api-machineset"]`
   - `spec.template.spec.providerSpec.value.instanceType`
3. 以 `oc create` 建立新 MachineSet；同名已存在或參考 MachineSet 非 AWS providerSpec 時會直接失敗，不覆蓋既有資源。

### 驗證步驟

建立後預期會先看到新 MachineSet，接著 Machine 進入 `Provisioning` → `Running`，最後節點 Ready。

```bash
# 1. MachineSet 與副本狀態
oc get machineset -n openshift-machine-api | grep gpu
oc get machineset <gpu-machineset> -n openshift-machine-api \
  -o jsonpath='{.spec.replicas} desired / {.status.availableReplicas} available / {.status.readyReplicas} ready{"\n"}'

# 2. 由這個 MachineSet 建立的 Machine
oc get machines -n openshift-machine-api \
  -l machine.openshift.io/cluster-api-machineset=<gpu-machineset>

# 等 Machine 都 Running（替換 <gpu-machineset>）
oc wait --for=jsonpath='{.status.phase}'=Running \
  machine -l machine.openshift.io/cluster-api-machineset=<gpu-machineset> \
  -n openshift-machine-api --timeout=900s

# 3. 新節點是否 Ready（觀察約 5–10 分鐘）
oc get nodes -o wide
watch -n 5 'oc get machineset -n openshift-machine-api | grep gpu; \
  oc get machines -n openshift-machine-api -l machine.openshift.io/cluster-api-machineset=<gpu-machineset>'

# 4. 節點是否分配 nvidia.com/gpu（Device Plugin 模式）
oc get nodes -o json | jq -r '
  .items[]
  | select(.metadata.name | test("gpu") or true)
  | "\(.metadata.name)\tGPU=\(.status.allocatable["nvidia.com/gpu"] // "-")"'
```

節點就緒後，再用既有工具檢查 GPU Operator 與叢集能力：

```bash
bash scripts/gpu-cluster-precheck.sh
```

若 `allocatable["nvidia.com/gpu"]` 還是 `-`，先確認 GPU Operator 的 device plugin Pod 是否 Running，以及節點是否被 taint 或尚未 Ready。

### 清理

刪除整個 GPU MachineSet 會一併刪除它建立的 Machine／Node，請先確認沒有工作負載在那個節點上：

```bash
# 先縮到 0（可選）
oc scale machineset <gpu-machineset> -n openshift-machine-api --replicas=0

# 刪除 MachineSet（連同其 Machines）
oc delete machineset <gpu-machineset> -n openshift-machine-api
```

### 檢查重點與限制

- **非冪等**：同名 GPU MachineSet 已存在時會報錯，不會更新既有 MachineSet。
- **只支援 AWS**：需要 providerSpec 內有 `instanceType`；其他雲／平台不適用。
- **AZ 固定**：新節點會沿用參考 worker MachineSet 的 AZ、Subnet 與其他 providerSpec 設定。
- **容量／配額**：若 Machine 一直無法 Running，先看 `oc describe machine <name> -n openshift-machine-api` 的 Events（常見為 `InsufficientInstanceCapacity` 或配額不足）。
- **GPU 資源**：`nvidia.com/gpu` 是 GPU Operator device plugin 額外上報的資源，不是 MachineSet 產生節點後立即存在。

## 1. 套用 NFD CR

```bash
oc apply -k platform-config/gpu/01-nfd

# 等 Available=True（NFD worker 預設 60s 週期）
oc get nodefeaturediscovery nfd-instance -n openshift-nfd \
  -o jsonpath='{range .status.conditions[*]}{.type}={.status}{"\n"}{end}'

# 確認 GPU 節點已取得 NFD PCI 標籤
oc get nodes -l feature.node.kubernetes.io/pci-10de.present=true
```

若 `Available` 尚未 `True`，先看 `oc get pods -n openshift-nfd`，再等 1～2 分鐘重查；
未取得 `feature.node.kubernetes.io/pci-10de.present=true` 前不要執行 `enable-dra.sh`（它會直接 FAIL）。

## 2. 啟用 DRA 與 DynamicMIG

在已安裝 NFD 與 GPU Operator 的 OpenShift 叢集上，以 DRA 模式建立 `GPUCluster` 與 `NVIDIADriver`。

### 使用方式

```bash
# 先 dry-run 檢查前置與清單（不變更叢集）
bash scripts/gpu/enable-dra.sh --dry-run

# 正式套用（預設：DynamicMIG=true，driver 版本 595.112.07）
bash scripts/gpu/enable-dra.sh

# 關閉 DynamicMIG（DynamicMIG 是 alpha，只在 MIG 測試需要）
bash scripts/gpu/enable-dra.sh --no-dynamic-mig

# 指定 driver 版本（例如 595.112.13）
bash scripts/gpu/enable-dra.sh --driver-version 595.112.13
```

### 參數與環境變數

| 參數／變數 | 說明 | 預設 |
|---|---|---|
| `--driver-version <ver>`／`DRIVER_VERSION` | NVIDIA driver 版本 | `595.112.07` |
| `--no-dynamic-mig` | 不啟用 `GPUCluster.spec.draDriver.featureGates.DynamicMIG` | 啟用（`true`） |
| `--wait-timeout <sec>`／`WAIT_TIMEOUT` | 等待 GPUCluster／NVIDIADriver ready 的秒數 | `600` |
| `--no-wait` | 套用後不等待 | 等待 |
| `--dry-run` | 只檢查與產生清單，不變更叢集 | 否 |
| `--help` | 顯示腳本說明 | — |
| `GPU_NS` | GPU Operator namespace | `nvidia-gpu-operator` |

### 腳本做了什麼

1. 檢查 NFD CRD／CR、GPU 節點標籤、無 `ClusterPolicy`、GPU Operator CSV `Succeeded`。
2. 從 CSV 的 `metadata.annotations.alm-examples` 取出 `NVIDIADriver` 與 `GPUCluster` 範例。
3. 以 `jq` 產生 `NVIDIADriver`（repository `nvcr.io/nvidia`、image `driver`、指定 version）與 `GPUCluster`（設定 `DynamicMIG`）。
4. `oc apply` 這兩個 CR。
5. 預設等待 `GPUCluster` 與 `NVIDIADriver` 都變成 ready。

### 確認 DRA CR 與 feature gate

```bash
oc get nvidiadriver,gpucluster
# 兩者 STATUS 需為 ready；STATUS 不為 ready 時先查：
oc get pods -n nvidia-gpu-operator -o wide

oc get gpucluster gpu-cluster -o jsonpath='{.spec.draDriver.featureGates}{"\n"}'
# 預期：{"DynamicMIG":true}（--no-dynamic-mig 則為 false）

oc get deviceclass
oc get resourceslice -o wide
oc get resourceslice -o yaml | grep -A1 'profile:'
```

> `resourceslice` 顯示的 `1g.16gb`／`2g.32gb` 等是 DynamicMIG 的**候選分割裝置**，
> 不是實際已建立的 MIG 實例；實際 MIG 由下方的 `ResourceClaim` 觸發建立。

> 升級 `NVIDIADriver` 版本前，先確認 `dra-sample` 沒有 Pod／ResourceClaim 佔用 GPU，並查看
> `oc get pods -n nvidia-gpu-operator -o wide` 沒有卡在 `Terminating` 的 validator／DCGM。
> Driver 升級需要先關閉 GPU clients；若 `k8s-driver-manager` 卡在 `Waiting for nvidia-operator-validator to shutdown`，
> 先釋放 GPU 工作負載並處理該 node 上卡住的舊 pod，再讓升級自動重試。

### 注意事項

- **DRA 模式不提供 `nvidia.com/gpu`**：GPU 以 `DeviceClass`／`ResourceSlice`（`gpu.nvidia.com`）暴露；RHOAI／KServe 若工作負載仍請求 `nvidia.com/gpu`，請使用 `ClusterPolicy`（Device Plugin）模式。
- **與 `ClusterPolicy` 互斥**：先刪除 `ClusterPolicy` 才能改用 DRA，反之亦然。
- **`DynamicMIG` 是 alpha**：僅 MIG 測試需要；OCP 4.22 需手動開啟 `DRAPartitionableDevices` feature gate 才能使用 partitionable devices。
- **driver 版本**：RHCOS 10 新安裝需明確指定 driver repository／image／version；請依 GPU Operator release notes 的 driver matrix 確認版本。
- **非冪等檢查**：腳本不會刪除既有 DRA CR；若已存在同名 CR，`oc apply` 會更新其設定。

## 3. 套用測試資源

```bash
oc apply -k platform-config/gpu/dra
oc get resourceclaimtemplate,deployment -n dra-sample
```

預期：兩個 ResourceClaimTemplate（`small`、`big`）與兩個 Deployment（`small`、`big`），replicas 皆為 0。

## 4. 逐步驗證流程

### 4.1 情境一：單一節點
```bash
# 情境一：單一節點
NODE=<GPU-node>
HOST=$(oc get node "$NODE" -o jsonpath='{.metadata.labels.kubernetes\.io/hostname}')
oc patch deploy small big -n dra-sample --type=merge \
  -p "{\"spec\":{\"template\":{\"spec\":{\"nodeSelector\":{\"kubernetes.io/hostname\":\"$HOST\"}}}}}"

# 1) 自動切：預期 1 個 small Running，log 顯示 MIG 1g.16gb
oc scale deploy small -n dra-sample --replicas=1
oc get pods -n dra-sample -o wide
oc logs deploy/small -n dra-sample --tail=10

# 2) 再切一份：預期 2 個 small Running
oc scale deploy small -n dra-sample --replicas=2
oc get pods -n dra-sample -o wide

# 3) 自動移除：預期 small Pod 消失、ResourceClaim 釋放
oc scale deploy small -n dra-sample --replicas=0
oc get pods,resourceclaim -n dra-sample

# 4) 換規格：預期 1 個 big Running，log 顯示 MIG 2g.32gb
oc scale deploy big -n dra-sample --replicas=1
oc logs deploy/big -n dra-sample --tail=10

# 5) 空間不足：預期 small Pending
oc scale deploy small -n dra-sample --replicas=1
oc get pods -n dra-sample -o wide

# 6) 自動重切：預期 big 縮掉後 small 自動 Running（1g.16gb）
oc scale deploy big -n dra-sample --replicas=0
oc get pods -n dra-sample -o wide
oc logs deploy/small -n dra-sample --tail=10
```

| # | 測試 | 指令 | 預期結果 |
|---|---|---|---|
| 1 | 自動切 | `oc scale deploy small -n dra-sample --replicas=1` | 1 個 Pod Running，Pod log 看到 `MIG 1g.16gb` |
| 2 | 再切一份 | `oc scale deploy small -n dra-sample --replicas=2` | 2 個 Pod Running，各取得 `1g.16gb` |
| 3 | 自動移除 | `oc scale deploy small -n dra-sample --replicas=0` | Pod 消失；`oc get resourceclaim -n dra-sample` 對應 claim 釋放，MIG 分割移除 |
| 4 | 換規格 | `oc scale deploy big -n dra-sample --replicas=1` | 1 個 Pod Running，log 看到 `MIG 2g.32gb` |
| 5 | 空間不足 | `oc scale deploy small -n dra-sample --replicas=1` | small Pod 停在 `Pending`（等待 GPU 空間釋放） |
| 6 | 自動重切 | `oc scale deploy big -n dra-sample --replicas=0` | 不需手動切 MIG；small 變成 Running，GPU 改切為 `1g.16gb` |

### 4.2 情境二：跨兩台節點
```bash
oc scale deploy small big -n dra-sample --replicas=0
oc patch deploy small big -n dra-sample --type=json \
  -p '[{"op":"remove","path":"/spec/template/spec/nodeSelector"}]'

# 1) 占滿一台：預期一台切成 2g.32gb
oc scale deploy big -n dra-sample --replicas=1
oc get pods -n dra-sample -o wide

# 2) 填滿另一台：預期 2 個 small Running + 1 個 small Pending
oc scale deploy small -n dra-sample --replicas=3
oc get pods -n dra-sample -o wide

# 3) 釋放後重切：預期第 3 個 small 變成 Running
oc scale deploy big -n dra-sample --replicas=0
oc get pods -n dra-sample -o wide
```

### 情境二：跨兩台節點（移除節點限制）

```bash
oc scale deploy small big -n dra-sample --replicas=0

# 移除步驟 0 加上的 nodeSelector
oc patch deploy small big -n dra-sample --type=json \
  -p '[{"op":"remove","path":"/spec/template/spec/nodeSelector"}]'
```

| # | 測試 | 指令 | 預期結果 |
|---|---|---|---|
| 1 | 占滿一台 | `oc scale deploy big -n dra-sample --replicas=1` | 其中一台 GPU 節點切成 `2g.32gb`（`oc get pods -n dra-sample -o wide` 可看落點） |
| 2 | 填滿另一台 | `oc scale deploy small -n dra-sample --replicas=3` | 另一台切成 2 個 `1g.16gb` Running；第 3 個 small Pod 停在 `Pending` |
| 3 | 釋放後重切 | `oc scale deploy big -n dra-sample --replicas=0` | 空出的節點改切 `1g.16gb`；第 3 個 small Pod 變成 Running（共 3 個 small 分散在兩台） |

每次 scale 後，建議用同一組命令確認：

```bash
oc get pods -n dra-sample -o wide
oc get resourceclaim -n dra-sample
oc get resourceclaim -n dra-sample -o yaml    # 看 status.allocation 的 node／device
oc logs deploy/small -n dra-sample --tail=10  # 看 nvidia-smi -L 顯示的 MIG profile
# big 執行中時同樣可看：oc logs deploy/big -n dra-sample --tail=10
```

排除了設定問題後，若 Pod 仍 Pending，先看：

```bash
oc describe pod -n dra-sample -l app=small
oc get events -n dra-sample --sort-by=.lastTimestamp | tail -20
oc get resourceclaim -n dra-sample -o yaml
```

常見原因是目標 node 的 GPU 已被其他 `ResourceClaim`／測試 Pod 使用，或 `DeviceClass`／`profile` selector 與實際 `resourceslice` 不符。

## 5. 清理測試資源

```bash
# 先釋放 GPU
oc scale deploy small big -n dra-sample --replicas=0

# 刪除 namespace、ResourceClaimTemplate 與 Deployment
oc delete -k platform-config/gpu/dra
```

- 只清理測試資源即可，**不要**為了重跑測試而刪除 NFD CR 或 `GPUCluster`／`NVIDIADriver`；
  `enable-dra.sh` 是冪等 apply，重跑不會重建 driver。
- 若要停用整個 DRA 模式，才需要刪除 `GPUCluster`／`NVIDIADriver`（會停止 DRA driver，需確認沒有其他工作負載使用 DRA GPU）。
