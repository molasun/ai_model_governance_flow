# scripts/ — 可執行腳本

安裝、檢查、存取與維運腳本在 `scripts/` 根目錄；由 `pipeline/` 收納的操作入口在
`scripts/Pipeline/`。兩者都是叢集可執行腳本，不含 L1 契約測試。

> 根目錄腳本以**自身位置**推導專案路徑（`platform-config/`），因此從任何工作目錄執行皆可，
> 不需先 `cd` 到特定位置。`scripts/Pipeline/` 的腳本請從 repo root 執行。
>
> 修改或新增腳本前，請照 [`../docs/design/script-standards.md`](../docs/design/script-standards.md)
> 的 header / function / README 分工規範。

## 腳本清單

| 腳本 | 用途 | 對應資源目錄 |
|------|------|-------------|
| `check-operators.sh` | 檢查必要 Operator 是否已安裝且就緒 | —（唯讀檢查） |
| `install_metallb.sh` | 設定 MetalLB CR 與 IP 位址池（**必須最先執行**） | `platform-config/metallb/` |
| `install_gateway.sh` | 安裝 Connectivity Link（Kuadrant/Authorino）+ Gateway API | `platform-config/gateway/`、`platform-config/uwm/` |
| `patch-rhcl-operator.sh` | 把 operator 的 CPU limit 從 200m 拉到 1 核（預設值會讓 `/readyz` 超時 → 重啟 → authpolicy 無法 reconcile → 對外 503）。**`install_gateway.sh` 的 Step 0.1 會自動呼叫**；`--check` 只檢查（可放進巡檢）、`--revert` 還原 | OLM `openshift-operators` 的 CSV |
| `install_maas.sh` | 部署 MaaS 前置 PostgreSQL（API Key 生命週期後端） | `platform-config/maas/01-postgresql/` |
| `install_observe.sh` | **選配**：LokiStack（usage logging）+ Limitador Redis | `platform-config/observability/` |
| `install_minio.sh` | **optional 00**：MinIO（S3 底座，建立 `mlflow` bucket） | `platform-config/module/00-minio/` |
| `install_model_registry.sh` | **optional 01**：Model Registry + 獨立 PostgreSQL | `platform-config/module/01-model-registry/` |
| `install_mlflow.sh` | **optional 02**：MLflow（產物走 MinIO，backend 用 sqlite） | `platform-config/module/02-mlflow/` |
| `install_evalhub.sh` | **optional 03**：EvalHub + 獨立 PostgreSQL | `platform-config/module/03-evalhub/` |
| `cleanup.sh` | 清理 install 腳本建立的資源（嚴格僅限自建物件） | `platform-config/` 各模組 |
| `dsc-state.sh` | 檢視／修正 DSC 組件開關的歸屬記錄（除錯、測試） | DSC `default-dsc` 與 ConfigMap |
| `check-registry.sh` | 從 Pipeline 命名空間檢查 Registry 的 DNS/TCP/TLS/HTTP 四層可達性 | Registry Route |
| `verify-model-endpoint.sh` | 驗證已部署模型的 `/v1/models` 與 chat 是否回非空內容 | 模型 Route／MaaS |
| `gpu-cluster-precheck.sh` | GPU 叢集部署前的唯讀能力檢查（GPU/KServe/MaaS/Gateway/儲存） | GPU 叢集 |
| `gpu/create-gpu-machineset.sh` | 複製現有 worker MachineSet 建立 AWS GPU MachineSet（測試用） | [`platform-config/gpu/README.md`](../platform-config/gpu/README.md) |
| `gpu/enable-dra.sh` | 以 GPUCluster／NVIDIADriver 啟用 NVIDIA DRA 模式（需 NFD、無 ClusterPolicy） | [`platform-config/gpu/README.md`](../platform-config/gpu/README.md) |

> GPU／DRA 的完整操作順序（GPU 節點 → NFD CR → DRA 啟用 → `dra-sample` 測試驗證）統一收納在
> [`platform-config/gpu/README.md`](../platform-config/gpu/README.md)，`scripts/gpu/` 只放可執行腳本。
| `refresh-evalhub-token.sh` | 重建 GATE2 用的 EvalHub token Secret，並打一次 API 驗證 | `evalhub-token` Secret |
| `inventory.sh` | 唯讀盤點 MaaS 治理鏈路的 operator / pod / PV / 容量 | 全叢集 |
| `cleanup-runs.sh` | 清理累積的 PipelineRun 與 S3 run artifacts（有安全防護） | `modelops-pipelines` + S3 |
| `install_model.sh` | **L3**：依 `models/<mode>/<name>.yaml` 安裝一個 MaaS 模型（三種模式） | `models/`（設定檔）+ `docs/maas-api.md` |
| `uninstall_model.sh` | **L3**：回收模型（訂閱 → 授權 → ModelRef → 模型本體） | 同上 |
| `maas-key.sh` | **L3**：MaaS API key 的查詢／建立／撤銷 | `docs/maas-api.md` |

### Pipeline 操作入口（從 `pipeline/` 收納）

| 腳本 | 用途 |
|---|---|
| `Pipeline/collect-phase1-evidence.sh` | 收最近 N 條 Phase 1 PipelineRun 的 status / TaskRun / results / approval / security 證據到 `verify-out/` |
| `Pipeline/eval-job-status.sh` | 對執行中的 EvalHub job 做全身檢查（pod / log / sidecar / results） |
| `Pipeline/eval-smoke.sh` | EvalHub / GuideLLM 冒煙測試（CLI 優先、curl 後備） |
| `Pipeline/eval-watch-progress.sh` | 觀察 EvalHub job 的 state / phase / 模型端請求速率 |
| `Pipeline/run-guardrail-policy.sh` | 讀 `pipeline/85-phase3-guardrails/policies/*.yaml`，建 `phase3-guardrails` PipelineRun |

## 功能分類

| 類別 | 腳本 |
|---|---|
| 平台安裝 | `install_metallb.sh`、`install_gateway.sh`、`install_maas.sh`、`patch-rhcl-operator.sh` |
| 選配資料面 | `install_minio.sh`、`install_model_registry.sh`、`install_mlflow.sh`、`install_evalhub.sh` |
| 觀測性 | `install_observe.sh` |
| 模型生命週期 | `install_model.sh`、`uninstall_model.sh` |
| 檢查 / 驗收 | `check-operators.sh`、`check-registry.sh`、`verify-model-endpoint.sh`、`gpu-cluster-precheck.sh`；Phase 1 四情境用手動驗收卡 |
| 存取憑證 | `maas-key.sh`、`refresh-evalhub-token.sh` |
| 維運 / 清理 | `inventory.sh`、`cleanup.sh`、`cleanup-runs.sh`、`dsc-state.sh` |
| Pipeline 操作 | `Pipeline/collect-phase1-evidence.sh`、`Pipeline/eval-*.sh`、`Pipeline/run-guardrail-policy.sh` |

## 我該跑哪一支？

| 目的 | 入口 |
|---|---|
| 第一次安裝平台 | `scripts/check-operators.sh` → `scripts/install_metallb.sh` → `scripts/install_gateway.sh` → `scripts/install_maas.sh` |
| 安裝選配資料面 | `scripts/install_minio.sh` / `install_model_registry.sh` / `install_mlflow.sh` / `install_evalhub.sh` |
| 安裝模型 | `scripts/install_model.sh --file models/<mode>/<name>.yaml --policy models/policies/<name>.yaml` |
| 檢查 GPU 叢集能力 | `scripts/gpu-cluster-precheck.sh` |
| 驗證模型端點真的可用 | `scripts/verify-model-endpoint.sh <base-url> [model-id]` |
| 取得 API key | `scripts/maas-key.sh` |
| 收 Phase 1 證據 | `scripts/Pipeline/collect-phase1-evidence.sh` |
| 跑 Phase 1 四種結局 | 依 [`pipeline/40-phase1-full/VERIFICATION.md`](../pipeline/40-phase1-full/VERIFICATION.md) 的手動驗收卡逐項執行 |
| 看 EvalHub job | `scripts/Pipeline/eval-job-status.sh` / `scripts/Pipeline/eval-watch-progress.sh` |
| 跑 EvalHub 冒煙 | `scripts/Pipeline/eval-smoke.sh` |
| 跑護欄 policy | `MODEL_BASE_URL=<endpoint> scripts/Pipeline/run-guardrail-policy.sh pipeline/85-phase3-guardrails/policies/<policy>.yaml` |
| 清理累積 run | `scripts/cleanup-runs.sh` |

## 建議執行順序（平台前置）

```bash
# 1. 確認 Operator 就緒
bash scripts/check-operators.sh

# 2. MetalLB（Gateway 需要 LoadBalancer IP，故必須先做）
bash scripts/install_metallb.sh

# 2.5 RHCL operator 資源（Step 0.1 會自動處理；重裝／巡檢可先手動確認）
bash scripts/patch-rhcl-operator.sh --check || bash scripts/patch-rhcl-operator.sh

# 3. Connectivity Link + Gateway API
bash scripts/install_gateway.sh

# 4. MaaS 前置（PostgreSQL）+ RHOAI 3.5／3.6 組件配置
#    RHOAI 3.5：--dsc-profile rhoai-3.5（modelregistry／llamastackoperator）
#    RHOAI 3.6：--dsc-profile rhoai-3.6（aiHub／data.featureStore；aipipelines 設 Removed）
#    不指定時依 served DSC API version 自動判斷
bash scripts/install_maas.sh --dsc-profile rhoai-3.6
# RHOAI 3.5 請改用：bash scripts/install_maas.sh --dsc-profile rhoai-3.5

# 4.5 部署模擬模型（只建立 LLMInferenceService；MaaS 註冊由後續流程處理）
#    先決條件：步驟 4 已完成（DSC 的 kserve／MaaS CRD 與 Gateway 已就緒）
oc apply -f models/deploy/examples/simulator/namespace.yaml
oc apply -k models/deploy/examples/simulator
oc get llminferenceservice opt-125m-sim -n llm    # 等 Ready=True

# 5.（選用）治理資料面：與 MaaS 平台無依賴關係，可單獨安裝
bash scripts/install_minio.sh            # 只有 mlflow 需要它（無版本參數）
bash scripts/install_model_registry.sh --dsc-profile rhoai-3.6
                                         # 3.6 → components.aiHub；3.5 用 --dsc-profile rhoai-3.5（modelregistry）
                                         # 若 DSC 組件目前是 Removed，加 --enable-dsc
bash scripts/install_mlflow.sh           # 3.5／3.6 相同（mlflowoperator）；DSC 未開才加 --enable-dsc
bash scripts/install_evalhub.sh          # 3.5／3.6 相同（trustyai）；DSC 未開才加 --enable-dsc

# 6.（選用）Phase 7 觀測性：Operator 需先手動安裝（本腳本不裝 operator）
#    無 RHOAI 版本參數；--with-* 是功能開關
bash scripts/install_observe.sh                          # LokiStack（usage logging）
bash scripts/install_observe.sh --with-limitador-redis   # 另加 Limitador 的 Redis 持久化（需 Kuadrant 已就緒）

# 7.（L3）MaaS 模型註冊：三種模式共用同一條治理路徑（不需版本參數）
#    若模型已由 4.5 以 deploy 範例部署，這一步改用你的「只建立 MaaS 資源」註冊流程；
#    install_model.sh 則會依 models/simulated/opt-125m.yaml 一次完成模型部署 + MaaS 註冊
bash scripts/install_model.sh --file models/simulated/opt-125m.yaml \
  --policy models/policies/opt-125m-sim.yaml --dry-run      # 先看渲染結果 + server-side 驗證
bash scripts/install_model.sh --file models/simulated/opt-125m.yaml \
  --policy models/policies/opt-125m-sim.yaml --server <api> --token <tkn>

# 8. 取得使用者 API key（MaaS 簽發、綁訂閱）
#    回應會印出 <key>（只顯示一次），直接帶入 test 的 --key
bash scripts/maas-key.sh create --name my-key --subscription opt-125m-sim-free
bash scripts/maas-key.sh test-unauth --model opt-125m-sim --namespace llm
bash scripts/maas-key.sh test --model opt-125m-sim --namespace llm --key <key>

# 9. 回收
bash scripts/uninstall_model.sh --file models/simulated/opt-125m.yaml \
  --server <api> --token <tkn>
```

**各步驟版本參數（RHOAI 3.5／3.6）**

| 腳本 | RHOAI 3.5 | RHOAI 3.6 | 備註 |
|------|-----------|-----------|------|
| `install_maas.sh` | `--dsc-profile rhoai-3.5`（或省略） | `--dsc-profile rhoai-3.6`（或省略） | 省略時依 served DSC API version 自動判斷（v2→3.5、v3→3.6）；3.6 套用 `dsc/rhoai-3.6` |
| `install_model_registry.sh` | `--dsc-profile rhoai-3.5`（或省略） | `--dsc-profile rhoai-3.6`（或省略） | 3.5 開 `components.modelregistry`、3.6 開 `components.aiHub`；`Removed` 時才加 `--enable-dsc` |
| `install_mlflow.sh` | 無版本參數 | 無版本參數 | 兩版都是 `components.mlflowoperator`；`Removed` 時才加 `--enable-dsc` |
| `install_evalhub.sh` | 無版本參數 | 無版本參數 | 兩版都是 `components.trustyai`；`Removed` 時才加 `--enable-dsc` |
| `install_minio.sh` | 無版本參數 | 無版本參數 | 與 RHOAI 版本無關 |
| `install_observe.sh` | 無版本參數 | 無版本參數 | `--with-*` 是功能開關，不是版本參數 |
| `install_model.sh` / `uninstall_model.sh` / `maas-key.sh` | 無版本參數 | 無版本參數 | 依 MaaS CRD；DSC 版本差異由 `install_maas.sh` 處理 |
| `cleanup.sh` | 無版本參數 | 無版本參數 | 依 `dsc-module-state` 記錄的欄位自動還原（含 `modelregistry`／`aiHub`） |

**DSC 組件開關（optional 模組）**

- registry / mlflow / evalhub 分別需要：
  - RHOAI 3.5：`components.modelregistry` / `components.mlflowoperator` / `components.trustyai` 為 `Managed`
  - RHOAI 3.6：registry 是 `components.aiHub`；mlflow／trustyai 路徑相同
- `install_maas.sh`、`install_model_registry.sh` 與 cleanup 依 served DSC API version 分支；
  也可用 `--dsc-profile rhoai-3.5|rhoai-3.6` 明確指定。
- `install_mlflow.sh`、`install_evalhub.sh`、`install_minio.sh`、`install_observe.sh` **不需要**版本參數。
- 本專案 3.6 DSC 已開啟 `aiHub`／`mlflowoperator`／`trustyai`；若集群上是 `Removed`，對應腳本會**明確失敗並印出指令**，加上 `--enable-dsc` 即可。
- `--enable-dsc` 由腳本以**欄位級 merge patch** 開啟，不動兄弟欄位。
- 原值寫入 ConfigMap `redhat-ods-applications/dsc-module-state`，格式為 `orig|owners`。
- 多模組共用同一開關時，以 refcount 管理持有者。
- `cleanup.sh` 在刪完 CR 後才釋放；**最後一個持有者**釋放時才還原原值。
- 除錯／測試：
  - `bash scripts/dsc-state.sh show`：顯示欄位／原值／持有模組／現值
  - `bash scripts/dsc-state.sh release <module>`：依記錄釋放
  - `bash scripts/dsc-state.sh forget <field>`：只清單筆記錄，不改 DSC
  - `bash scripts/dsc-state.sh reset`：清全部記錄，不改 DSC

---

## check-operators.sh

檢查 11 個必要 Operator（cert-manager / gitops / metallb / rhcl / leader-worker-set /
loki / opentelemetry / tempo / cluster-observability / openshift-pipelines / rhods）是否
「**已安裝且功能就緒**」——CSV `Succeeded` 之外還檢查**關鍵 CRD 是否註冊**。
後四項屬（`platform-config/observability/`），未就緒不阻擋 metallb/gateway/maas。

檢查層級：

| 狀態 | 判斷 |
|------|------|
| PASS | CSV `Succeeded` 且關鍵 CRD 已註冊 |
| WARN | CSV `Succeeded` 但 CRD 未註冊 / CSV phase 非 `Succeeded` / 有 Subscription 但無 CSV |
| OPT | 同上但屬**選用** Operator（`leader-worker-set`、`openshift-pipelines-operator-rh`）的 operand CRD 未註冊 → 不計入 WARN，不影響本專案 install |
| FAIL | 無 CSV 且無 Subscription |

- **operand 級 CRD**：Tekton 的 `clustertasks`、LWS 的 `leaderworkersets` 由 operand
  （`lws-controller-manager` / `TektonInstallerSet`）於**執行期**建立，CSV `Succeeded` 時通常尚未註冊
  → 這兩項判為 `OPT`（選用能力未就緒），`install_metallb/gateway/maas` 的 Step 0 不依賴它們
- 只有「CSV 異常／找不到」才對選用項仍報 WARN/FAIL（代表 operator 本身有問題）
- WARN/FAIL/OPT 後附**排查提示**（分項明細＋對應 `oc` 指令）
- 關鍵字與 install 腳本 Step 0 **完全對齊**（`metallb-operator` / `rhcl-operator` / `rhods-operator`...），
  不會出現「check 過了但 install 掛」

```bash
bash scripts/check-operators.sh
bash scripts/check-operators.sh --list        # 列出叢集實況（校正關鍵字用）
bash scripts/check-operators.sh --server https://api.x.x:6443 --token <tkn> --insecure
```

- 判定依據：**CSV `status.phase = Succeeded`**（而非只看 Subscription）
- `Managed Namespace` 取自 `OperatorGroup.spec.targetNamespaces`，空即顯示 `All Namespaces`

## install_metallb.sh

設定 MetalLB CR 與 IP 位址池。先列出 node InternalIP，再決定池範圍；非互動環境需明確指定。

```bash
bash scripts/install_metallb.sh                                    # 互動：列出 node IP 後輸入 y1-y2
bash scripts/install_metallb.sh --ip-range 10.10.10.23-10.10.10.25 # 非互動：明確指定範圍
bash scripts/install_metallb.sh --node worker-0                    # 以指定 node 的網段為前綴
bash scripts/install_metallb.sh --upto 1                           # 只到 MetalLB CR
bash scripts/install_metallb.sh --dry-run
bash scripts/install_metallb.sh --server https://api.x:6443 --token <tkn> --insecure
```

- **前置**：`metallb-operator` 需已安裝且 CSV=Succeeded（本腳本不裝 operator）
- **池子限定 MaaS 專用**：`IPAddressPool maas-pool` 帶 `serviceAllocation`，只授權
  `openshift-ingress` 且 label `gateway.networking.k8s.io/gateway-name=maas-default-gateway` 的 Service
  （未設限時全集群任何 LoadBalancer Service 都能搶 IP，實測會被 NooBaa 秒領走）
- **冪等保護**：同名但非本專案管理（`managed-by != ai-model-governance-flow`）→ 跳過不覆蓋；
  範圍與 `serviceAllocation` 皆已符合 → 跳過；範圍相同但缺 `serviceAllocation` → 只補授權（並提示）
- 階段：`0` 前置檢查 → `1` MetalLB CR → `2` 取得 node IP/決定池範圍 → `3` IPAddressPool+L2 → `4` 驗證

## install_gateway.sh

安裝 Connectivity Link 與 Gateway API（Gateway API provider → Kuadrant → Authorino TLS → Gateway → **Route** → UWM）。

```bash
bash scripts/install_gateway.sh
bash scripts/install_gateway.sh --upto 2            # 只到 Authorino TLS
bash scripts/install_gateway.sh --skip-uwm
bash scripts/install_gateway.sh --dry-run
bash scripts/install_gateway.sh --server https://api.x:6443 --token <tkn> --insecure
```

- 階段：`0` 前置檢查 → `0.1` RHCL operator 資源（自動呼叫 `patch-rhcl-operator.sh`）→ `1` GatewayClass + Kuadrant → `2` Authorino Service 註解 → `3` patch Authorino TLS → `3b` CA bundle → `4` GatewayClass 確認 → `5` Gateway 資源（istio-proxy **2Gi**）→ `6` Gateway 驗證 + Route → `7` UWM → `8` 驗證。

**各步驟重點**

- **Step 0.1**：自動呼叫 `patch-rhcl-operator.sh`，把 RHCL operator CPU limit 從 200m 調到 1 核；必須在 Kuadrant CR／Gateway 之前。`--dry-run` 會略過；RHCL 升級可能覆蓋 CSV，需用 `bash scripts/patch-rhcl-operator.sh --check` 巡檢。
- **Step 1**：先確認 `GatewayClass openshift-default` 為 `Accepted`，再建 Kuadrant CR。若先建 CR，會卡在 `MissingDependency`，之後不會自行恢復；必要時腳本重啟 `rhcl-operator`。Pod 由 CSV／ReplicaSet 跨 namespace 反查，不用 `rhcl` 猜名稱。
- **Step 3**：Authorino 已有其他 `certSecretRef` 時，視為使用者自帶 TLS，**跳過不覆蓋**，避免 cleanup 把對方設定清回 `enabled=false`。
- **Step 3b**：設定 `SSL_CERT_FILE` / `REQUESTS_CA_BUNDLE` 指向 service-ca bundle；既有其他值不動，並加 `modified-by` 標記供 cleanup 還原。
- **Step 5 → 6**：先套用 2Gi 的 Gateway ConfigMap，再建立／重建 Gateway。`parametersRef` 只在 Gateway 建立或重新協調時套用；順序反了會讓 `istio-proxy` 停在 1Gi，wasm-shim fail closed，所有請求回 `503 wasm_fail_stream`。
- **Step 6 驗證**：Gateway `Programmed` 後比對 `istio-proxy` memory 與 ConfigMap 值；不符時重建 Gateway，不是重建 Pod。
- **Step 6 Route**：Gateway `Programmed` 後才建 Route。缺 Route 時 `maas.<domain>` 會回 Router 的 503 HTML，不是 MaaS 故障；Route 用 `Admitted` 判定，`oc wait --for=condition` 無效。
- **自動變數**：`CLUSTER_DOMAIN`、`MAAS_HOSTNAME`、`CERT_NAME`（預設 `router-certs-default`）。
- **冪等**：`GatewayClass` 已存在即沿用；`cluster-monitoring-config` 已存在即跳過；Gateway 仍會驗證 `parametersRef`，必要時重建。

## install_maas.sh

部署 MaaS 平台前置：**PostgreSQL**（API Key 生命週期後端）+ **RHOAI 3.5／3.6 組件配置**
（`aigateway.modelsAsAService`、Dashboard 開關、`HardwareProfile gpu`）。

```bash
bash scripts/install_maas.sh
POSTGRES_PASSWORD='MyS3cret!' bash scripts/install_maas.sh     # 覆寫預設密碼
bash scripts/install_maas.sh --postgres-user maas --postgres-db maas
bash scripts/install_maas.sh --dsc-profile rhoai-3.6            # 明確指定 DSC 分支
bash scripts/install_maas.sh --upto 4                           # 僅 PostgreSQL（不含 RHOAI 配置）
bash scripts/install_maas.sh --dry-run
bash scripts/install_maas.sh --server https://api.x:6443 --token <tkn> --insecure
```

- 階段：`0` 前置檢查 → `1` Namespace → `2` Secrets → `3` PVC/Service/Deployment → `4` 等待 PG → `5` RHOAI 配置 → `6` 等待 MaaS 組件 → `7` 驗證。
- DSC 分支由 served API version 自動判斷：v2 → `rhoai-3.5`、v3 → `rhoai-3.6`；亦可用 `--dsc-profile` 覆寫。

**各步驟重點**

- **Step 1 Namespace 歸屬**：`redhat-ai-gateway-infra` 常由 RHOAI 建立；已存在時沿用，不改 `managed-by`，只補 `gateway-access` 與 selector annotation；不存在才由本流程建立。
- **PostgreSQL**：順序固定為 Namespace → Secrets → PVC → Service → Deployment，完成後用 `pg_isready` 驗證；預設密碼僅供 demo。
- **Step 5 RHOAI 配置**：逐檔套用 DSCI → 選定的 DSC profile → Dashboard → HardwareProfile，不用 `oc apply -k`，避免單點失敗造成整批中止；`aigateway.modelsAsAService` 必須生效，3.4 會明確提示位置不同。
- **DSC 版本差異**：3.5 使用 `modelregistry`／`feastoperator`／`llamastackoperator`；3.6 使用 `aiHub`／`data.featureStore`，不再宣告 `llamastackoperator`。
- **Dashboard 開關**：`OdhDashboardConfig` 可能晚 1–2 分鐘註冊；先等 120 秒，未出現只 WARN，DSC Ready 後再補套用，不阻擋 MaaS 主鏈路。3.6 的 `dashboard.maasPortal` 預設 `Removed`。
- **Step 6 就緒**：以 `aigateway.modelsAsAService` + MaaS CRD + `maas-api` 為 MaaS Ready 判定；DSC 其他元件（如 `aipipelines`／`kserve`）未 Ready 只 WARN，不阻擋 MaaS 判定。若逾時，依 profile 查 3.5 `llamastackoperator` 或 3.6 的 `aigateway` 狀態。
- **Step 7 驗證**：CRD 齊備、`maas-api` 的 `readyReplicas >= 1`、`configs.../default` Ready、`/maas-api/health` 回 200；只看 rollout 會漏掉 `0/0` 的假成功。
- **健康檢查失敗分類**：`503 + 空 body` 查 Gateway wasm-shim；`503 + Router HTML` 查 Route；`000` 查 DNS/TLS；`401/403` 查政策層。
- **歸屬治理**：新建資源帶 `managed-by`，欄位覆蓋帶 `modified-by`；其他流程管理的同名資源拒絕覆蓋；HardwareProfile 衝突只 WARN。

## install_observe.sh

可觀測性（選配）：LokiStack（usage logging）+ 選配的 Limitador Redis。
**Operator 不在本腳本安裝**——`loki-operator` / COO / tempo / otel 由使用者手動安裝
（清單與前置見 `platform-config/observability/README.md`），本腳本只套用 operand。

```bash
bash scripts/install_observe.sh
bash scripts/install_observe.sh --upto 1                 # 只到 MinIO 就緒（不等 bucket Job、不建 LokiStack）
bash scripts/install_observe.sh --minio-source dedicated # 不用共用 MinIO（預設 auto：有 minio-dev 就沿用）
bash scripts/install_observe.sh --storage-class <sc>     # 覆寫 LokiStack 的 SC（預設叢集 default）
bash scripts/install_observe.sh --with-telemetry         # tenant telemetry（指標標籤）
bash scripts/install_observe.sh --with-usage-logging     # MaaS usageLogging（日誌進 Loki）
bash scripts/install_observe.sh --with-dsci-monitoring   # DSCI metrics/traces 級聯（成本高）
bash scripts/install_observe.sh --with-limitador-redis   # 另加 Redis + patch Limitador（需 Kuadrant）
bash scripts/install_observe.sh --dry-run
bash scripts/install_observe.sh --server https://api.x:6443 --token <tkn> --insecure

# 最完整（後端 + 指標 + 日誌 + Limitador Redis 持久化）
# 前置：loki-operator／COO／tempo／otel 已安裝，且 Kuadrant（install_gateway.sh）已就緒
bash scripts/install_observe.sh \
  --with-dsci-monitoring --with-telemetry --with-usage-logging --with-limitador-redis
```

> **最完整開通提示**：四個 `--with-*` 全開成本最高；`--with-dsci-monitoring` 會拉起
> MonitoringStack／Thanos／Perses／tracing，若 COO 是 1.5.7+ 需先確認
> `persesdashboard-editor-role` 已綁定（見 `platform-config/observability/README.md`）。
> 只想先驗證 usage logging，用第一行預設命令即可；有自訂 SC 時再加 `--storage-class <sc>`。
> 階段與 `--upto` 對應見腳本 header；以下只說明各開關的重點行為。

**各步驟重點**

- **Step 0 前置**：`loki-operator` CSV `Succeeded`、`lokistacks.loki.grafana.com` CRD、`redhat-ods-monitoring` ns、default StorageClass 缺一即中止；COO／tempo／otel 只 WARN。
- **`--with-dsci-monitoring`**：patch DSCI 的 `spec.monitoring`，會拉起 MonitoringStack／Thanos／Perses／tracing，成本最高；缺 COO／tempo／otel 直接中止。
- **COO 1.5.7+ 寫入權限**：COO 對 PersesDashboard／PersesDatasource 改為兩層授權（`perses.dev` + 虛擬 group `authorization.observability.openshift.io`）；RHOAI KServe 或監控級聯建立 Perses 資源被拒時，需在 `redhat-ods-monitoring` 綁定 `persesdashboard-editor-role`／`persesdatasource-editor-role`，詳見 `platform-config/observability/README.md` 的「COO 1.5.7+：Perses 寫入權限」。
- **`--with-telemetry`**：patch tenant 的 `spec.telemetry.enabled`，等 `TelemetryPolicy` 與 Istio `Telemetry` 出現。
- **`--with-usage-logging`**：patch `configs.maas.opendatahub.io/default` 的 `spec.usageLogging`，等 EnvoyFilter、OTelCollector、Perses；**沒有這步 Loki 不會有資料**。
- **`--with-limitador-redis`**：建立 Redis 並 patch Limitador，重啟前後比對 `DBSIZE`。**不依 RHOAI 3.5／3.6 分支，沒有版本參數**；依賴的是 RHCL／Kuadrant 的 `Limitador/limitador`（`kuadrant-system`）與 `spec.storage.redis.configSecretRef.name`（RHCL 1.4／1.5 文件皆為同一介面），需先完成 `install_gateway.sh` 讓 Kuadrant 就緒。若叢集是 RHOAI 3.6 搭配 RHCL 1.5，Limitador CR 仍由 Kuadrant 管理，腳本不需改參數；找不到 `limitador/limitador` 時 Step 7 會 WARN 並跳過。
- **MinIO 來源**：`auto` 優先沿用 `minio-dev`；`shared` 強制沿用；`dedicated` 自建。shared 模式下刪 `minio-dev` 會讓 LokiStack 失去後端。
- **LokiStack SC**：`spec.storageClassName` 是 CRD 必填；清單用 `.tmpl`，預設取叢集 default SC，可用 `--storage-class` 覆寫。
- **讀取重試**：CSV／CRD／Subscription 查詢走 `_oc_get_retry`（3 次）；看到「查詢失敗」不要誤判成 operator 沒裝。
- **歸屬與冪等**：同名資源由其他流程管理時拒絕覆蓋；bucket Job 每次刪除重建；Limitador 用 merge patch。

**驗證**

```bash
oc get csv -A | grep -i loki                            # loki-operator Succeeded
oc get pvc minio-data -n redhat-ods-monitoring          # Bound（dedicated）
oc get job loki-create-bucket -n minio-dev              # Complete 1/0（shared）
oc get lokistack usage -n redhat-ods-monitoring \
  -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'   # Ready=True
oc get pods -n redhat-ods-monitoring -l app.kubernetes.io/instance=usage  # usage-<component>

# 開關與鏈路（有開對應 flag 才需要全綠）
oc get configs.maas.opendatahub.io default -o jsonpath='{.spec.usageLogging}{"\n"}'   # true
oc get envoyfilter maas-model-access-logs -n openshift-ingress
oc get opentelemetrycollector usage-logs -n redhat-ods-monitoring
oc logs -n redhat-ods-monitoring deploy/usage-distributor --tail=30 | grep -i push
oc get telemetrypolicies.extensions.kuadrant.io -n openshift-ingress
```

## cleanup.sh

清理/還原本專案 install 腳本建立與修改的資源。**嚴格僅限自建物件**：
刪除前以管理 label（`app.kubernetes.io/managed-by: ai-model-governance-flow`）驗證歸屬，
label 不匹配（含既有同名資源）→ 警告並跳過；刪除後逐一以 `oc get` 驗證已清乾淨。

```bash
bash scripts/cleanup.sh metallb                    # 清理 install_metallb.sh 建立的資源
bash scripts/cleanup.sh gateway                    # 清理/還原 install_gateway.sh 的資源
bash scripts/cleanup.sh maas                       # 清理/還原 install_maas.sh 的資源
bash scripts/cleanup.sh minio                      # optional 00：MinIO
bash scripts/cleanup.sh registry                   # optional 01：Model Registry（保留 rhoai-model-registries）
bash scripts/cleanup.sh mlflow                     # optional 02：MLflow（保留 redhat-ods-applications）
bash scripts/cleanup.sh evalhub                    # optional 03：EvalHub
bash scripts/cleanup.sh observe                    # 觀測性（還原 patch + 刪 LokiStack/Redis）
bash scripts/cleanup.sh all                        # 依安裝順序「逆序」清理全部已實作模組
bash scripts/cleanup.sh --list                     # 列出可用模組
bash scripts/cleanup.sh gateway --dry-run          # 預覽將刪除的資源（不實際刪除）
bash scripts/cleanup.sh gateway --server https://api.x:6443 --token <tkn>
```

- `all` 逆序與模組清單見腳本 header；關鍵依賴：**mlflow 先於 minio**（bucket 依賴），
  **observe 最先清**（依賴 RHOAI 與 Gateway）

### `cleanup.sh observe`

`install_observe.sh` 除了新建資源，還會 **patch 四個既有資源**。這些 patch 的原值記錄在
ConfigMap `redhat-ods-applications/patch-module-state`（格式 `<kind>|<orig>|<owners>`），
`cleanup.sh observe` 會依此**逐項還原**，最後一個持有者釋放時才真的改回去：

| 被 patch 的資源 | 欄位 | 還原方式 |
|---|---|---|
| `DSCInitialization/default-dsci` | `spec.monitoring`（metrics / traces） | 原值不存在 → 刪除欄位 |
| `Config/default`（maas） | `spec.usageLogging` | 還原為原值 |
| `MaasTenantConfig/default-tenant` | `spec.telemetry.enabled` | 還原為原值 |
| `Limitador/limitador` | `spec.storage.redis` | 原值不存在 → 刪除欄位（不是刪整個 storage） |

刪除順序（與 install 相反）：

```
還原 4 個 patch → redis-config Secret → redis-limitador ns
→ LokiStack usage（連 PVC，日誌不可回復）→ bucket Job → dedicated MinIO / minio-secret
```

> ⚠️ 刪 `LokiStack` 會連 PVC 一起消失，**已收集的用量日誌不可回復**。
> 只想停用而非清除：`oc patch configs.maas.opendatahub.io default --type=merge -p '{"spec":{"usageLogging":false}}'`。
>
> `redhat-ods-monitoring` namespace 由 RHOAI 建立 → **永不刪除**。
- 延伸方式：`CLEANUP_MODULES` 陣列加名稱 + 撰寫 `cleanup_<module>()`
  （內部用 `safe_delete` / `verify_gone` / `delete_indirect` / `restore_*` 機制）
- optional 模組的清理原則：
  - 先刪 CR（`ModelRegistry` / `MLflow` / `EvalHub`），等 operator 回收 Deployment/Service/Route/PVC
    （以 `wait_kind_gone` 等待，避免與 operator 搶刪同一個資源）
  - **不刪平台命名空間**：`rhoai-model-registries`（DSC `registriesNamespace`）、
    `redhat-ods-applications`（RHOAI 平台）
  - MLflow 的 PVC 由 operator 產生（無 managed-by 標籤）→ 腳本會提醒人工確認是否殘留
- 安全機制：

  | 情境 | 行為 |
  |------|------|
  | 資源不存在 | PASS「已不存在」 |
  | 存在但無管理 label | WARN 保留不刪（**保護既有資源**） |
  | 存在且帶管理 label | 刪除並等待真正消失（含 finalizer 處理） |
  | 刪除逾時 | FAIL（可能被 finalizer 卡住，需人工檢查） |
  | 被保護的資源在最終驗證 | WARN「預期行為，非清理失敗」 |
  | operator 依 CR 建立的工作負載 | 隨 CR 刪除由 operator 回收，腳本僅等待確認 |

- **歸屬標記體系**（install 打標、cleanup 驗標，雙向契約）：

  | 資源類型 | 標記 | cleanup 動作 |
  |---------|------|-------------|
  | 本專案**新建**的資源 | `labels: app.kubernetes.io/managed-by: ai-model-governance-flow` | 刪除 |
  | 本專案**修改**的既有資源 | `annotations: governance.modelops/modified-by: ai-model-governance-flow` | **還原**（移除我們加的欄位＋標記本身） |
  | 間接產物 | 無標記（流程因果判斷） | 因果刪除（如 Secret 僅在註解確為本專案所加時刪） |

  為何修改類不能用 label：`oc apply` 帶 label 的完整定義到既有資源會 merge 貼標，
  cleanup 會誤刪平台資源（GatewayClass 漏洞的根源）；patch 只加欄位，annotation 安全。

- **gateway 的「還原」機制**（install 對既有資源的修改，非新建）：

  | 修改項 | 歸屬判斷（annotation 優先 + 特徵兜底，任一命中即還原） | 還原動作 |
  |--------|-------------|---------|
  | Authorino TLS patch | `modified-by` annotation **或** `certSecretRef == authorino-server-cert` | patch 還原成 operator 預設 `tls={enabled:false}`（移除 `certSecretRef`）+ 移除 annotation |
  | Authorino Service 註解 | `modified-by` annotation **或** 註解值 == `authorino-server-cert` | `oc annotate` 移除兩個 annotation |
  | Authorino Deployment CA bundle env（install Step 3b） | `modified-by` annotation **或** `SSL_CERT_FILE` == service-ca bundle 路徑 | `oc set env` 移除 `SSL_CERT_FILE` / `REQUESTS_CA_BUNDLE`（只動這兩個 env，不刪 Deployment）+ 移除 annotation |
  | Secret `authorino-server-cert` | **僅當上述註解確為本專案所加（已還原）** | 因果刪除 |

  三者皆不匹配（如 `modified-by=someone-else`）→ 一律不動；
  annotation 被 operator prune 時特徵兜底仍可還原。

  為何還原不是「刪除 `spec.listener.tls`」：Authorino CRD
  （`authorinos.operator.authorino.kuadrant.io`）把 `listener.tls` 列為必填（`required: ["tls"]`），
  而 merge patch 的 `null` 語意只會刪除該 key → 留下 `listener: {ports: {}}` 會被 API server
  拒絕（`The Authorino "authorino" is invalid: spec.listener.tls: Required value`）。
  且 operator 建立 Authorino CR 時本來就會填入 `listener: {ports: {}, tls: {enabled: false}}`，
  因此「還原成 `{enabled: false}`」才等同於原狀。

- **maas 的清理機制**（install_maas.sh 建立 + 修改的資源）：

  | 對象 | 歸屬判斷（annotation 優先 + 特徵兜底） | 動作 |
  |------|-------------|------|
  | Namespace `redhat-ai-gateway-infra`；Secrets `postgres-creds` / `maas-db-config`×2；PVC `postgres-data`；Service / Deployment `postgres`；HardwareProfile `gpu` | `managed-by` label | **刪除**（順序：HardwareProfile → Deployment → Service → Secrets → PVC → Namespace） |
  | DSC `default-dsc` | `modified-by` annotation **或** `aigateway.modelsAsAService == Managed` | patch 還原為 `Removed`（關閉 MaaS）+ 移除 annotation |
  | OdhDashboardConfig `odh-dashboard-config` | `modified-by` annotation **或** `modelAsService` / `externalModels == true` | patch 還原為 `false` + 移除 annotation |
  | DSCInitialization / MaaS API 工作負載 | — | 不動 DSCI；MaaS API 隨 DSC 開關關閉由 operator 回收（等待確認） |

  ⚠️ **刪除順序不可顛倒**：`aigateway.modelsAsAService=Managed` 會讓 rhods-operator 持續維護
  `redhat-ai-gateway-infra`（帶 `opendatahub.io/generated-namespace=true`）與其中的 `maas-api`。
  必須先還原該開關為 `Removed` 並等元件回收，才刪 Namespace，否則 operator 會立刻重建
  （清理永遠不乾淨，且重建的 maas-api 連不上已被刪除的 PostgreSQL）。

  刻意**不還原**的部分（原值未記錄，且不影響 MaaS 資源回收；cleanup 會以 info 列出）：
  DSC 的其他組件開關（`aipipelines` / `dashboard` / `ogx` / `kserve` / `llamastackoperator` …）、
  OdhDashboardConfig 的 `genAiStudio` / `disable*` / `notebookController` 等、以及 DSCInitialization。

  ⚠️ 刪除 PVC `postgres-data` 會連帶刪除所有 MaaS API Key／資料且不可回復，cleanup 會先 WARN 提示。

- **注意**：新模組的資源 YAML 必須帶管理 label
  `app.kubernetes.io/managed-by: ai-model-governance-flow`，否則 cleanup 會保護跳過不刪

## install_model.sh

依 `models/<mode>/<name>.yaml`（**純設定檔，不是 CRD**）安裝一個 MaaS 模型。
設定檔規格見 [`models/_schema.md`](../models/_schema.md)。

### 階段

```
0  設定檔驗證 / 衍生名稱稽核 / CRD / Gateway / GPU / Secret（external 另補 ipp-managed label）
1  渲染 4 份清單（Namespace / 模型 / MaaSModelRef / 治理）
1b （僅 --dry-run）oc apply --dry-run=server —— 驗 CRD schema 與 webhook，不建立資源
2  Namespace（已存在則只補標籤，不加 managed-by）
3  模型本體（LLMInferenceService｜ExternalProvider + ExternalModel）
4  MaaSModelRef
5  治理（MaaSAuthPolicy + MaaSSubscription）
6  等待就緒（LLMInferenceService 600s / ExternalModel 180s / MaaSModelRef 300s）
7  輸出用法（對外位址、curl 範例、觀測查法）
```

### 三種模式

| 模式 | 產生 | 前置 |
|---|---|---|
| `simulated` | `LLMInferenceService`（llm-d-inference-sim，random） | 無（CPU-only，100m/256Mi） |
| `internal` | `LLMInferenceService`（vLLM + GPU） | 可配置的 `nvidia.com/gpu` 節點 |
| `external` | `ExternalProvider` + `ExternalModel` | 上游 endpoint 可達 + 憑證 Secret |

### external 模式的兩個硬性條件

```bash
oc create secret generic llama32-api-key \
  --from-literal=api-key="$PROVIDER_TOKEN" -n external-models
oc label secret llama32-api-key -n external-models \
  inference.llm-d.ai/ipp-managed=true --overwrite     # 缺它 → credentials not found
```

`targetModel` 必須等於上游 `/v1/models` 回報的 `id`（不是部署名稱）。Step 0 會自動補 label，但不驗上游 id。

## uninstall_model.sh

刪除順序**不可顛倒**（顛倒會留下指向不存在模型的孤兒訂閱）：

```
MaaSSubscription → MaaSAuthPolicy → MaaSModelRef → 模型本體（＋ExternalProvider）→（選配）Namespace
```

安全機制：`managed-by` 指向其他流程 → 拒絕刪除並中止；無標籤 → 需 `--force`；
`--with-namespace` 預設關閉，避免誤刪同 namespace 的其他模型。

## maas-key.sh

MaaS API key 的查詢與自動建立（取代手動點 Dashboard）。端點全部來自實測，見 [`docs/maas-api.md`](../docs/maas-api.md)。

| 子命令 | 端點 | 說明 |
|---|---|---|
| `discover` | `/health`、`/v1/subscriptions`、`/v1/api-keys/search` | 驗位址、列訂閱與現有 key、探測建立端點 |
| `list` | `POST /v1/api-keys/search` | 列出 key（含 `id` / `status` / `lastUsedAt`） |
| `create` | `POST /v1/api-keys` | 建立 key，回傳 201 + `sk-oai-…` |
| `revoke` | `DELETE /v1/api-keys/{id}` | 撤銷（軟刪除，`status: revoked`） |
| `test` | `GET /health` | 連通性 |

```bash
bash scripts/maas-key.sh discover
bash scripts/maas-key.sh create --name ci-key --subscription opt-125m-sim-free
bash scripts/maas-key.sh test --model opt-125m-sim --namespace llm --key sk-oai-...
bash scripts/maas-key.sh revoke --id <id>
```

**已知限制**：`create` 回應中的 key 只顯示一次，請自行保存或立刻寫入 Secret；
建立時無法指定有效期，伺服器一律套用上限 90 天。

## 共同的認證方式（強制）

四個腳本**一律要求明確提供 API server 與 token**，不沿用既有 `oc` session
（避免誤用錯誤的 context / 叢集）。認證一律寫入**臨時 kubeconfig**，不影響既有 `oc` context。

| 方式 | 用法 |
|------|------|
| 參數 | `--server <url> --token <tkn> [--insecure]` |
| 環境變數 | `OC_SERVER` / `OC_TOKEN` |
| 互動輸入 | 在 TTY 下執行且未提供時，會提示輸入（token 不回顯） |

- 缺少憑證且非 TTY → 直接報錯退出
- 登入成功後顯示 `→ 已登入：<user> @ <server>（臨時 kubeconfig）` 以供確認
- 認證邏輯集中在 `scripts/lib/auth.sh`；新腳本以 `source scripts/lib/auth.sh` + `oc_login_required` 重用

## 共享模組（`lib/`）

| 模組 | 功能 | 提供函數 |
|------|------|---------|
| `lib/auth.sh` | 強制認證（`--server` / `--token`） | `oc_login_required` |
| `lib/k8s-check.sh` — 逐項模式 | install 腳本單一前置檢查（分層診斷） | `operator_ready` / `csv_phase` / `csv_line` / `sub_info` / `crd_exists` |
| `lib/k8s-check.sh` — 批量快照模式 | check-operators 多 operator 巡檢（3 次 API + 記憶體匹配） | `csv_snapshot` / `snap_csv_line` / `sub_snapshot` / `snap_sub_line` / `crd_snapshot` / `snap_crd_exists` |
| `lib/module-common.sh` | optional 模組（00-03）共用層 | `pass/fail/warn/info/step/die`、`run`、`wait_until`、`render_key`、`managed_label`、`require_oc_login`、`require_crd`、`preflight_storage`、`wait_deployment`、`module_finish` |
| `lib/dsc.sh` | DataScienceCluster 增量開關（optional 模組） | `dsc_enable` / `dsc_flush` / `dsc_wait_crd` / `dsc_release` / `dsc_release_all` / `dsc_reconcile_owned` / `dsc_show` |

> optional 模組腳本**不強制**顯式 `--server/--token`：先嘗試既有 `oc` session，失敗才要求憑證
> （平台層腳本仍維持強制顯式認證）。

> 兩種模式共用「只比對 NAME 欄 + 優先 Succeeded」的匹配規則，同一 operator 結論保證一致。

各腳本在參數解析後引用：

```bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/auth.sh"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/k8s-check.sh"
oc_login_required
```

## 前置檢查（Step 0）與診斷

install 腳本的 Step 0 檢查 operator 就緒，**失敗時自動輸出分層診斷**）：

| 情境 | 診斷輸出 |
|------|---------|
| CSV phase ≠ `Succeeded` | 顯示實際 phase（如 `Installing`）與建議命令 |
| 有 Subscription 但無 CSV | 提示「operator 安裝中或失敗」＋ 兩條排查命令 |
| CSV 與 Subscription 都找不到 | 提示「尚未安裝（或非 OLM 方式安裝）」 |
| CRD 缺失 | 指出具體 CRD 名稱 |

檢查項：

| 腳本 | Operator（要求 CSV Succeeded） | CRD |
|------|------------------------------|-----|
| `install_metallb.sh` | `metallb-operator` | `ipaddresspools.metallb.io` |
| `install_gateway.sh` | `rhcl-operator` | `kuadrants.kuadrant.io`、`authorinos.operator.authorino.kuadrant.io` |
| `install_maas.sh` | `rhods-operator`（WARN 級） | — |
| `install_observe.sh` | `loki-operator`（必要）；`cluster-observability-operator` / `tempo-operator` / `opentelemetry-operator`（僅 WARN） | `lokistacks.loki.grafana.com` |
| `install_minio.sh` | — | —（另檢查 StorageClass／default SC） |
| `install_model_registry.sh` | `rhods-operator`（WARN 級） | `modelregistries.modelregistry.opendatahub.io` |
| `install_mlflow.sh` | — | `mlflows.mlflow.opendatahub.io`（另檢查 minio bucket） |
| `install_evalhub.sh` | — | `evalhubs.trustyai.opendatahub.io` |

> optional 模組多一層「儲存前置檢查」（`preflight_storage`）：指定 SC 必須存在、
> 沒有 default SC 或 SC 為 `no-provisioner` 時**直接失敗**，而不是讓 PVC Pending 十分鐘後才發現。

**為何不用 `oc get csv -A | grep -q`**：

1. 只看 CSV 無法區分「沒裝 / 裝一半 / phase 不對」——三者處置方式不同
2. 整行文字匹配依賴 `oc` 輸出欄位順序，且 `grep -q` 提前退出在 `set -o pipefail` 下有 SIGPIPE 競態風險
3. 失敗時零診斷輸出，使用者只能猜

改用 `custom-columns` 精確取欄位 + bash herestring 逐行判斷（不經管道），並把「**是否存在**」與「**是否就緒**」分開判斷；診斷輸出讓失敗原因一目了然。

**排查用命令**（腳本診斷外的手動確認）：

```bash
oc get csv -A --no-headers -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,PHASE:.status.phase' | grep -i metallb
oc get subscription -A | grep -i metallb
oc get crd | grep -i metallb
```
