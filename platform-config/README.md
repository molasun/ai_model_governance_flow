# platform-config/ — 平台系統配置（kustomize）

針對 RHOAI MaaS 所需的平台系統配置，以 kustomize 分階段組織。
每個階段是獨立目錄，**必須按順序套用**（有依賴關係）。

## 模組與執行順序

> ⚠️ **metallb 必須在 gateway 之前**：Gateway 需要 MetalLB 提供 LoadBalancer IP。

| 順序 | 模組（本目錄） | 腳本（`scripts/`） | 說明 |
|------|--------------|-------------------|------|
| **1** | `metallb/` | `scripts/install_metallb.sh` | MetalLB CR + IP 位址池（LoadBalancer IP 來源） |
| **1.5** | gateway 前置 | `scripts/patch-rhcl-operator.sh` | RHCL operator CPU limit 200m→1 核；`install_gateway.sh` Step 0.1 會自動呼叫，重裝／巡檢可先手動確認 |
| **2** | `gateway/` | `scripts/install_gateway.sh` | Connectivity Link（Kuadrant/Authorino）+ Gateway API |
| — | `uwm/` | 併入 `scripts/install_gateway.sh` 的 Step 7 | User Workload Monitoring |
| **3** | `maas/` | `scripts/install_maas.sh` | MaaS 平台：PostgreSQL + RHOAI 3.5／3.6 組件配置（aigateway.modelsAsAService） |
| — | `observability/` | `scripts/install_observe.sh` | Phase 7 選配：LokiStack（usage logging）+ Limitador Redis（**Operator 需手動先裝**） |

```bash
bash scripts/install_metallb.sh     # 1. MetalLB（Gateway 需 LoadBalancer IP）
bash scripts/patch-rhcl-operator.sh # 1.5 RHCL operator CPU limit（install_gateway Step 0.1 也會自動做）
bash scripts/install_gateway.sh     # 2. Connectivity Link + Gateway
bash scripts/install_maas.sh        # 3. MaaS 前置（PostgreSQL）
```

> ⚠️ **RHCL operator 資源**：預設 CPU limit 200m 會讓 `/readyz` 週期性超時、AuthPolicy 無法 reconcile，
> 新模型對外會出現 `503 wasm_fail_stream`。`install_gateway.sh` 的 Step 0.1 已自動呼叫
> `patch-rhcl-operator.sh`；`check-operators.sh` 也會在 RHCL 存在時檢查。
> 重裝前可先跑 `bash scripts/patch-rhcl-operator.sh --check`，或直接執行 `bash scripts/patch-rhcl-operator.sh`。

> 所有可執行腳本統一放在專案根的 `scripts/`；**本目錄只保留 kustomize 資源（YAML）**。
> 腳本以自身位置推導 `platform-config/` 路徑，因此從任何工作目錄執行皆可。

## 目錄結構

```
platform-config/
├── README.md
├── metallb/                          # ← 必須最先執行
│   ├── kustomization.yaml            # 彙整入口（便利）
│   ├── 01-metallb/                   # MetalLB CR（controller/speaker）
│   └── 02-ip-pool/                   # IPAddressPool(tmpl) + L2Advertisement
├── gateway/                          # Connectivity Link / Gateway API
│   ├── kustomization.yaml
│   ├── 01-kuadrant/                  # Namespace kuadrant-system + Kuadrant CR
│   ├── 02-authorino-tls/             # Authorino Service 註解 + Authorino TLS patch
│   └── 03-gateway/                   # GatewayClass + Gateway 資源 + Gateway/Route(tmpl)
├── uwm/
│   ├── kustomization.yaml
│   └── cluster-monitoring-config.yaml
├── maas/                             # MaaS 平台前置
│   ├── 01-postgresql/                # PostgreSQL + 兩個 maas-db-config Secret
│   │   ├── namespace.yaml            # redhat-ai-gateway-infra（MaaS API 所在 ns）
│   │   ├── secret-postgres-creds.yaml.tmpl
│   │   ├── secret-maas-db-config-ods.yaml.tmpl
│   │   ├── secret-maas-db-config-gateway.yaml.tmpl
│   │   ├── pvc-postgres.yaml
│   │   ├── service-postgres.yaml
│   │   └── deployment-postgres.yaml
│   └── 02-rhoai/                     # RHOAI 3.5／3.6 組件配置（MaaS 核心）
│       ├── dscinitialization.yaml    # DSCI（monitoring Managed，刻意省略 metrics/traces）
│       ├── dsc/
│       │   ├── rhoai-3.5/datasciencecluster.yaml  # DSC v2：modelregistry／feastoperator
│       │   └── rhoai-3.6/datasciencecluster.yaml  # DSC v3：aiHub／data.featureStore
│       ├── odh-dashboard-config.yaml # Dashboard 開關（modelAsService/genAiStudio）
│       └── hardwareprofile.yaml      # gpu profile（本專案新建，帶 managed-by label）
├── observability/                    # Phase 7 選配：觀測性（詳見該目錄 README）
│   ├── 01-usage-logging/             # MinIO + minio-secret + LokiStack usage
│   ├── 02-telemetry/                 # 參考用（maas-controller 依 tenant 自動建立）
│   └── 03-limitador-redis/           # 選配：Limitador 的 Redis 持久化
└── gpu/                              # GPU 前置（NFD）與 DRA／DynamicMIG 測試
    ├── README.md                     # DRA 測試步驟與逐步驗證流程
    ├── 01-nfd/                       # NodeFeatureDiscovery nfd-instance（需 NFD Operator）
    └── dra/                          # dra-sample：ResourceClaimTemplate + Deployment（replicas 0）
```

## metallb 階段與依賴

> **前置**：`metallb-operator` 需已安裝且 CSV=Succeeded（屬前置階段，**本模組不含 operator 安裝**；
> 未就緒時腳本會直接中止並提示）。

| 階段 | 內容 | 前置條件 | 完成判據 |
|------|------|----------|----------|
| **01-metallb** | `MetalLB CR` | metallb-operator 就緒 | `metallb-system` 內 Pod Running |
| **02-ip-pool** | `IPAddressPool maas-pool` + `L2Advertisement maas-advertisement` | 01 完成 | IP pool 建立且範圍正確 |

### IP 位址池範圍決定規則

`install_metallb.sh` 的 Step 2：**先取得 node IP，再由使用者決定池範圍**。範圍格式為 `x.x.x.y`。

1. 取所有 node 的 **InternalIP**（`oc get nodes`）並列印出來
2. 由這些 IP 推導出 **`x.x.x` 網段前綴**（node 跨多個 /24 時會請使用者選擇）
3. 使用者只輸入最後一段 **`y`**，格式 `y1-y2`（1-254）
4. 組合成完整範圍，並驗證不與任何 node IP 重疊

```
node IP 10.10.10.10 / .11 / .12 / .20 / .21 / .22
         ↓ 推導前綴 x.x.x = 10.10.10
使用者輸入 y = 23-25
         ↓
池範圍 10.10.10.23-10.10.10.25
```

| 方式 | 效果 |
|------|------|
| 互動輸入 `y1-y2` | 標準流程：`x.x.x` 自動推導，`y` 由使用者決定 |
| `--ip-range <a-b>` | 直接指定完整範圍（**非互動環境必用**，`METALLB_IP_RANGE` 等同） |
| `--node <name>` | 以指定 node 的 InternalIP 網段作為 `x.x.x`（node 跨多網段時使用） |

驗證規則（不合法會提示重新輸入，最多 3 次）：

- `y` 需介於 `1-254`（避開 `.0` / `.255`）且 `y1 <= y2`
- 起訖 IP 必須在同一 `/24` 網段（不支援跨網段、不自動進位）
- 池範圍不得與任何 node 的 InternalIP 重疊

> `stdin` 非 TTY（CI、重導向）時**必須**提供 `--ip-range`，腳本不會套用任何隱含預設範圍。

## gateway 階段與依賴

| 階段 | 內容 | 前置條件 | 完成判據 |
|------|------|----------|----------|
| **01-kuadrant** | `GatewayClass openshift-default`（provider）→ `Namespace kuadrant-system` + `Kuadrant CR` | `rhcl-operator` Succeeded；**GatewayClass 先於 Kuadrant CR** | Kuadrant CR `Ready` |
| **02-authorino-tls** | Authorino `Service` 加 `serving-cert-secret-name` 註解 | 01 完成 | Secret `authorino-server-cert` 存在 |
| **03-authorino-patch** | `oc patch` Authorino CR 開啟 TLS listener，並以 `oc set env` 設定 CA bundle（`SSL_CERT_FILE` / `REQUESTS_CA_BUNDLE` → service-ca bundle） | 02 完成（cert 已生成） | `spec.listener.tls.enabled=true`；Deployment 兩個 env 存在 |
| **04-gatewayclass** | `GatewayClass openshift-default`（01 已確保，此處僅確認） | — | `Accepted` condition |
| **05-gateway-resources** | `ConfigMap maas-gateway-options`（istio-proxy 記憶體 `2Gi`），目錄已獨立為 `03-gateway-resources/` | **必須先於 06 生效** | ConfigMap 存在，且 Gateway Deployment 的 `istio-proxy` limits.memory 為 `2Gi` |
| **06-gateway** | `Gateway maas-default-gateway`（渲染 `MAAS_HOSTNAME` / `CERT_NAME`） | 04、05 完成 | Gateway `Programmed`＋`parametersRef` 生效（腳本會驗證，未生效自動重建） |
| **07-route** | `Route maas-default-gateway-https`（passthrough → Gateway 的 LB Service） | 06 完成（Service 由 Gateway 產生） | `Admitted=True`；`https://maas.<domain>/` 可達 |
| **08-uwm** | `cluster-monitoring-config`（`enableUserWorkload: true`） | — | **已存在即跳過**；否則建立 |

> Kuadrant Operator 只在**啟動時**偵測 Gateway API provider；順序顛倒（先 CR 後 provider）會讓 CR 卡在
> `Ready=False` / `reason=MissingDependency`，且不會自行恢復 → 需重啟 `rhcl-operator` Pod。
> `install_gateway.sh` 已自動處理（先建 GatewayClass；偵測到該 reason 時重啟 operator 並重新等待）。

> **05 為何必須先於 06（本專案實測）**：`spec.infrastructure.parametersRef` 只在 Gateway **建立／重新協調**時套用。
> ConfigMap 晚到 → `istio-proxy` 停在預設 1Gi → Kuadrant 的 wasm-shim（`plugin.wasm` 約 5.2 MB，V8 runtime）
> 載入失敗；外掛是 fail closed → 每個請求都回 `503 wasm_fail_stream`（access log 的 `response_code_details`），
> 但 Gateway / Route / HTTPRoute 的 status 全部正常，極易誤判成後端或認證故障。
> 重建 Pod **無效**（parametersRef 不會重套），必須重建 Gateway 本體 —— 腳本 Step 6 會偵測 memory 不符並自動重做。

> **07-route 為何必要**：`maas.<CLUSTER_DOMAIN>` 屬 `*.apps` 泛域名，DNS 指向 OpenShift Router。
> 沒有這條 Route，Router 找不到匹配 host → 回預設 503 頁「Application is not available」。
> Route 用 `passthrough`：TLS 由 Gateway 以 `${CERT_NAME}`（`router-certs-default`）終止，
> router 只做四層轉發；改成 terminate/reencrypt 會與 Gateway 憑證鏈衝突。
> Gateway 未 `Programmed` 時腳本會跳過建 Route（避免指向不存在的 Service）。

### gateway 環境變數（由腳本自動取得，可用環境變數覆寫）

| 變數 | 來源 | 預設 |
|------|------|------|
| `CLUSTER_DOMAIN` | `oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}'` | — |
| `MAAS_HOSTNAME` | `maas.` + `CLUSTER_DOMAIN` | `maas.${CLUSTER_DOMAIN}` |
| `CERT_NAME` | `oc get ingresscontroller default -n openshift-ingress-operator -o jsonpath='{.spec.defaultCertificate.name}'` | `router-certs-default` |

## maas 階段與依賴

MaaS 平台前置：**PostgreSQL**（API Key 生命週期後端）+ **RHOAI 3.5／3.6 組件配置**（MaaS 核心）。

| 階段 | 內容 | 前置條件 | 完成判據 |
|------|------|----------|----------|
| **01-postgresql** | `Namespace redhat-ai-gateway-infra` + `postgres-creds` + 2×`maas-db-config` + PVC/Service/Deployment | RHOAI 3.5／3.6（`redhat-ods-applications` 存在） | PostgreSQL Pod Running + `pg_isready` 通過 |
| **02-rhoai** | DSC 組件開關（`aigateway.modelsAsAService=Managed`）+ DSCI + Dashboard 開關 + `HardwareProfile gpu` | 01 完成（MaaS API 啟動需連 PostgreSQL） | MaaS CRD 齊備 + `maas-api` 就緒 + `configs/default` Ready + `GET /maas-api/health` → `healthy`（`install_maas.sh` Step 7 驗證） |

### 02-rhoai 五個關鍵坑（來自 guide 實測）

1. **DSC 版本分支**：`install_maas.sh` 依 served API version 選 `dsc/rhoai-3.5`
   （v2）或 `dsc/rhoai-3.6`（v3）；未指定時自動判斷，也可以用 `--dsc-profile` 指定。
   3.5 的 `modelregistry`／`feastoperator` 在 3.6 改為 `aiHub`／`data.featureStore`。
2. **`llamastackoperator`（僅 3.5）必須顯式 `Removed`**：保持 Managed 會讓 operator 拒絕 ogx 模組，
   導致整批組件安裝中止——aigateway/mlflowoperator 的 CRD 不會註冊，maas-api 不部署。
   3.6 不再宣告這個欄位。
3. **MaaS 開關位置**：3.5／3.6 都在 `aigateway.modelsAsAService`；3.4 在
   `kserve.modelsAsService`——不可混用。`install_maas.sh` Step 5 會驗證此欄位，
   3.4 叢集會明確 FAIL 並提示版本差異。
4. **`OdhDashboardConfig` 可能「晚到」**：該 CRD 由 rhods-operator 的 dashboard 元件提供，實測在
   DSC 建立後約 1–2 分鐘才註冊——此時 `opendatahub.io/v1alpha` 尚未 served，`oc apply -k` 會以
   `no matches for kind` 整批中止。它只影響 Dashboard 的 MaaS 頁面/頁籤，不影響 MaaS API 與 CRD →
   Step 5 會等 120 秒、仍缺席則跳過，並在 Step 6（DSC Ready 後）自動補套用。
5. **3.6 Dashboard portal**：`dashboard.maasPortal` 預設 `Removed`；需要 MaaS Portal UI 時改
   `Managed`（3.6 的 `dashboard.standard` 仍為 `Managed`）。
6. **3.6 非 MaaS 元件可能讓 DSC 整體 NotReady**：例如 `aipipelines`（等待 DSPO／Argo／monitoring）
   或 `kserve`（PersesDashboard 被 COO 1.5.7+ 的兩層授權擋下：需在 `redhat-ods-monitoring`
   將 `persesdashboard-editor-role` 綁給 `kserve-module-controller-manager`，詳見
   [`observability/README.md`](observability/README.md) 的「COO 1.5.7+：Perses 寫入權限」）。
   `install_maas.sh` 的 MaaS 判定只看 `aigateway.modelsAsAService`、MaaS CRD 與 `maas-api`；
   其他元件未 Ready 會 WARN，不阻擋 MaaS 判定。3.6 profile 預設把 `aipipelines` 設為 `Removed`
   （本專案用 Tekton）；需要 Kubeflow AI Pipelines 時再改 `Managed` 並補齊 DSPO／Argo／monitoring。

### maas 的歸屬治理（與 cleanup 體系的關係）

| 資源 | 性質 | 標記 | cleanup maas 的動作 |
|------|------|------|---------------------|
| `01-postgresql` 全部：Namespace `redhat-ai-gateway-infra`、`postgres-creds`、2×`maas-db-config`、PVC `postgres-data`、Service/Deployment `postgres` | 本流程新建 | `managed-by: ai-model-governance-flow` | **刪除**（順序：HardwareProfile → Deployment → Service → Secrets → PVC → Namespace） |
| HardwareProfile `gpu` | 本流程新建 | `managed-by: ai-model-governance-flow` | **刪除** |
| DSC `default-dsc` | operator 管理的叢集核心配置，本流程僅「配置覆蓋」 | `modified-by: ai-model-governance-flow`（**不加 managed-by**，刪除即拆除整個 RHOAI） | 不刪資源；還原 `aigateway.modelsAsAService → Removed` |
| OdhDashboardConfig `odh-dashboard-config` | 同上（operator reconcile，刪除即被重建） | `modified-by: ai-model-governance-flow` | 不刪資源；還原 `modelAsService` / `externalModels → false` |
| DSCInitialization `default-dsci` | 同上 | **完全不標記** | 不動（與 MaaS 資源回收無關，原值亦未記錄） |
| MaaS API（`redhat-ai-gateway-infra` 內的 Deployment/Service/HTTPRoute 等） | 間接產物：由 `aigateway.modelsAsAService=Managed` 觸發 rhods-operator 部署 | 無（operator 管理） | 隨開關還原為 `Removed` 由 operator 回收；**必須先還原開關再刪 Namespace，否則 operator 會立刻重建** |

> install_maas.sh 對「非本專案管理」的既有同名資源會**拒絕覆蓋並中止**（`apply_managed`）；
> 舊版本流程留下、尚無管理標籤的資源，重跑腳本會自動補上 `managed-by` 標籤。

### 架構要點（跨命名空間）

```
PostgreSQL   → namespace: redhat-ods-applications
MaaS API     → namespace: redhat-ai-gateway-infra（基礎設施 ns）
連線位址     → postgres.redhat-ods-applications.svc:5432
```

- 兩個 **同名** Secret `maas-db-config` 分置兩個 ns（MaaS controller 依此固定名查找）；
  檔名以 `-ods` / `-gateway` 區分 → `secret-maas-db-config-ods.yaml`、`secret-maas-db-config-gateway.yaml`
- `redhat-ai-gateway-infra` 帶 `maas.opendatahub.io/gateway-access: "true"` 標籤，
  為 Gateway `allowedRoutes` selector 所需（否則其 HTTPRoute 掛不上 Gateway）
- 部署順序（腳本已依此執行）：**Namespace → Secrets → PVC → Service → Deployment**

### maas 帳密（可用命令列參數或環境變數覆寫）

| 變數 | 預設 | 對應參數 |
|------|------|---------|
| `POSTGRES_USER` | `maas` | `--postgres-user` |
| `POSTGRES_PASSWORD` | `password` | `--postgres-password`（**生產務必覆寫**） |
| `POSTGRES_DB` | `maas` | `--postgres-db` |

## observability 階段與依賴（選配，Phase 7）

> **整組選配**：不影響 MaaS 主鏈路。缺 LokiStack 只是失去 usage logging（用量／計費視圖）；
> 缺 Redis 只是讓限流計數回到「每 Pod 各自計數、重啟歸零」。
> 完整階段、參數、踩坑與驗證指令見 [`observability/README.md`](observability/README.md)。

- 本組**不交付 Operator**；`loki-operator` / COO / tempo / otel 由使用者手動安裝。
- `install_observe.sh` 只套用 operand；Step 0 以與 `check-operators.sh` 相同規則驗收。
- 入口：
  ```bash
  bash scripts/install_observe.sh
  bash scripts/install_observe.sh --with-dsci-monitoring --with-telemetry --with-usage-logging
  bash scripts/install_observe.sh --with-limitador-redis
  ```
- MinIO 預設 `auto`（沿用 `module/00-minio`）；LokiStack 的 `storageClassName` 預設取叢集 default SC。

## GPU／DRA 測試（`gpu/`）

> 選配，與 MaaS 主鏈路無依賴。完整前置、套用與逐步驗證見 [`gpu/README.md`](gpu/README.md)。

- `gpu/01-nfd/`：`NodeFeatureDiscovery nfd-instance`（前置：NFD Operator 已安裝於 `openshift-nfd`）
- `gpu/dra/`：`dra-sample` namespace 的 `ResourceClaimTemplate`／Deployment（`small` 1g.16gb、`big` 2g.32gb，replicas 預設 0）
- DRA 啟用由 `bash scripts/gpu/enable-dra.sh` 處理；測試資源以 `oc apply -k platform-config/gpu/dra` 套用；逐步驗證流程見 [`gpu/README.md`](gpu/README.md#4-逐步驗證流程)。

```bash
oc apply -k platform-config/gpu/01-nfd
bash scripts/gpu/enable-dra.sh --dry-run
bash scripts/gpu/enable-dra.sh
oc apply -k platform-config/gpu/dra
```

## 選配：多 Gateway（`gateway-extra/`）

> **選配能力，不納入自動化腳本**。當需要「多入口隔離」（如 observability 入口、
> staging/prod 分離）時，可手動新增第二個 Gateway。
>
> 已於 2026-11-05 實證：MetalLB L2 下「多池 + 多 Gateway 各用各的 IP」可行，
> `obs-gateway` 與 `maas-default-gateway` 並存、IP 分離分配。
>
> 完整配置、執行步驟與踩坑紀錄見 [`../docs/multi-gateway.md`](../docs/multi-gateway.md)；
> 資源清單位於 `gateway-extra/`（`ipaddresspool.yaml.tmpl` / `l2advertisement.yaml` /
> `gateway-resources.yaml` / `gateway.yaml.tmpl` / `route.yaml.tmpl`）。

核心要點：
- 複用 `openshift-default` GatewayClass，不新建；只多一個 Gateway 實例 + 獨立池 + 獨立宣告。
- `IPAddressPool` 以 `serviceAllocation.serviceSelectors` 鎖定 `gateway-name`，與 `maas-pool` 同構。
- **先建池/ConfigMap，再建 Gateway**；且若 Gateway `Programmed=False`（`AddressNotAssigned`），
  等 Service 拿到 IP 後**重建 Gateway**（pilot 會緩存失敗的地址解析，見指引 §5）。

## 冪等性設計

- 所有階段可重複執行（`oc apply` / `oc patch` 皆冪等），失敗排查後直接重跑
- 可用 `--upto <n>` 從中斷點接續
- **特殊保護**：
  | 資源 | 行為 |
  |------|------|
  | `IPAddressPool` | 已存在且範圍相同 → 跳過；範圍不同 → 提示後更新 |
  | `cluster-monitoring-config` | **叢集級**設定，已存在即跳過（避免覆蓋其他監控欄位）；未啟用 UWM 時僅警告並提示手動 patch |
  | maas 的 Namespace / Secrets / PVC / Service / Deployment | 已存在且由**其他流程**管理（`managed-by` 非本專案）→ 拒絕覆蓋並中止；已存在但無標籤（舊版流程留下）→ 提示後補上管理標籤 |
  | HardwareProfile `gpu` | 由 `oc apply -k` 整目錄套用（無法逐檔跳過）→ 若既有同名資源由其他流程管理，先 WARN 提示再覆蓋 |

## 用法

```bash
# ---- MetalLB（先） ----
bash scripts/install_metallb.sh                                       # 互動：輸入池範圍末段 y1-y2
bash scripts/install_metallb.sh --ip-range 10.10.10.23-10.10.10.25    # 非互動：明確指定範圍
bash scripts/install_metallb.sh --upto 1                              # 只到 MetalLB CR
bash scripts/install_metallb.sh --node worker-0                       # 指定採用該 node 的網段前綴
bash scripts/install_metallb.sh --dry-run

# ---- Gateway / Connectivity Link（後） ----
bash scripts/install_gateway.sh
bash scripts/install_gateway.sh --upto 2          # 只到 Authorino TLS
bash scripts/install_gateway.sh --skip-uwm
bash scripts/install_gateway.sh --dry-run

# ---- MaaS 前置（PostgreSQL） ----
bash scripts/install_maas.sh
POSTGRES_PASSWORD='MyS3cret!' bash scripts/install_maas.sh      # 覆寫預設密碼
bash scripts/install_maas.sh --postgres-user maas --postgres-db maas
bash scripts/install_maas.sh --upto 2 / --dry-run

# 三者皆支援指定 API server / token（使用臨時 kubeconfig，不影響既有 oc context）
... --server https://api.x.x:6443 --token <token> --insecure
```

## 備註：Gateway 的 namespace 存取控制

`gateway/03-gateway/gateway.yaml.tmpl` 的兩個 listener 使用 label selector 限制掛載來源：

```yaml
allowedRoutes:
  namespaces:
    from: Selector
    selector:
      matchLabels:
        maas.opendatahub.io/gateway-access: "true"
```

因此後續要讓 `llm` / `models-as-a-service` 等 namespace 的 HTTPRoute 掛上此 Gateway，
**必須先給那些 namespace 打上 `maas.opendatahub.io/gateway-access: "true"` 標籤**。

---

## optional 模組（`platform-config/module/`）

治理流水線的資料面元件，與 MaaS 平台**沒有依賴關係**，可獨立安裝與移除。

| 目錄 | 元件 | 依賴 | 主要產出 |
|---|---|---|---|
| `module/00-minio` | MinIO（S3 底座） | — | `minio-svc.minio-dev:9000`、bucket `mlflow`、console Route |
| `module/01-model-registry` | Model Registry + 獨立 PG | RHOAI `modelregistry: Managed`（3.5）／`aiHub: Managed`（3.6） | `user-registry`（Service 8443 + Route 443） |
| `module/02-mlflow` | MLflow | **00-minio（bucket 必須已存在）** | MLflow Tracking URL（`status.url`） |
| `module/03-evalhub` | EvalHub + 獨立 PG | RHOAI `trustyai: Managed`（提供 EvalHub CRD） | EvalHub API Route |

```bash
bash scripts/install_minio.sh            # 00（最底層，只有 mlflow 需要它）
bash scripts/install_model_registry.sh   # 01（獨立 PG，不依賴 minio）
bash scripts/install_mlflow.sh           # 02（前置：minio + bucket）
bash scripts/install_evalhub.sh          # 03（獨立 PG，不依賴 minio）
```

設計約定（與平台層刻意不同）：

1. **一個模組＝一個目錄＋一個 install 腳本**：任一模組失敗不會影響 MaaS 平台的驗收結論
2. **PG 統一模板**：`module/_shared/postgres.yaml.tmpl`，每個模組一個**獨立實例**（獨立 Namespace + PVC + 密碼），
   不共用 DB（生命週期不同，共用會讓 cleanup 無法分模組回收）
3. **不引入 helm**：EvalHub 原本的 bitnami chart 改為同一套 PG 清單，全專案仍只依賴 `oc`
4. **不 patch operator 產物**：MLflow 的 S3 憑證走 CR 原生 `spec.envFrom`／`spec.env`；
   Model Registry 的密碼走 `spec.postgres.passwordSecret`；EvalHub 走 `spec.database.secret`
5. **不自動補 Route**：Model Registry／MLflow／EvalHub 的入口由各自 operator 產生；
   只有 MinIO console 的 Route 由本模組管理
6. 所有資源帶 `app.kubernetes.io/managed-by=ai-model-governance-flow`，由 `cleanup.sh <module>` 回收

清理順序（`cleanup.sh all` 的逆序）：

```
evalhub → mlflow → registry → minio → maas → gateway → metallb
```

> mlflow 依賴 minio 的 bucket，因此**必須先刪 mlflow 再刪 minio**。

### 各模組容易踩的坑（已內建處理）

| 問題 | 處理方式 | 位置 |
|---|---|---|
| PG 用 RWO 卷 + Deployment 滾動更新 → 新 Pod 等舊 Pod 放卷 | `strategy: Recreate` | `_shared/postgres.yaml.tmpl` |
| MLflow 的 `spec.storage` 建後不可變更 | 首次即固定 10Gi/RWO；要改只能刪 CR | `02-mlflow/mlflow.yaml` |
| MLflow 的 S3 憑證無處可放（跨 namespace） | 腳本從 `minio-info` 讀值，在 MLflow 命名空間重建 Secret | `02-mlflow/secret-s3.yaml.tmpl` |
| EvalHub 的 `db-url` 密碼與 PG 密碼不一致 | 同一個變數渲染兩者 | `03-evalhub/secret-evalhub-db.yaml.tmpl` |
| Model Registry 對已存在的 DB 再 `CREATE DATABASE` | `skipDBCreation: true` | `01-model-registry/model-registry.yaml.tmpl` |
| bucket 重跑失敗（`mc mb` 已存在） | `mc mb --ignore-existing` + Job 刪除重建 | `00-minio/job-create-bucket.yaml.tmpl` |
