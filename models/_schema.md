# `models/` — 模型註冊設定檔規格

> **重要**：本目錄下的 YAML **不是 Kubernetes 資源**，不會被 `oc apply`。
> 它們是 `scripts/install_model.sh` 的輸入（純設定檔），由腳本驗證後渲染成真正的
> `LLMInferenceService` / `ExternalProvider` / `ExternalModel` / `MaaSModelRef` 等 CRD。
>
> 因此刻意**不使用 `apiVersion` / `kind`**，避免與叢集 CRD 混淆
> （叢集上不存在 `governance.modelops/*` 這種 API 群組）。

## 1. 角色與兩份輸入

| 角色 | 負責檔案 | 決定什麼 |
|---|---|---|
| **模型提供者（使用者）** | `models/<mode>/<name>.yaml` | 模型怎麼來、怎麼曝光（**不含配額**） |
| **平台治理者** | `models/policies/<name>.yaml` | 誰能用、用多少（訂閱層級與限流） |

少了 policy 檔仍可安裝，但腳本會套用內建預設（`free` / `system:authenticated`）並明確提示。
配額與授權**不在使用者檔案裡**，避免使用者自行放大額度。

## 2. 目錄結構

```
models/
├── _schema.md                 本檔（規格與對照表）
├── _template.yaml             使用者用空白範本
├── simulated/                 模式 1：CPU 模擬器（無 GPU，驗證鏈路用）
├── internal/                  模式 2：叢集內部部署（需 GPU）
├── external/                  模式 3：外部模型註冊（代理轉發）
└── policies/                  平台治理（每個模型一份，可缺）
    └── <name>.yaml
```

## 3. 模型設定檔結構

只有一個根鍵 `model:`，其餘同層鍵一律視為錯誤（防止打錯字被靜默忽略）。

```yaml
model:
  name: ...            # 必填
  displayName: ...     # 選填
  description: ...     # 選填
  owner: ...           # 選填
  mode: ...            # 必填：simulated | internal | external

  source:    { ... }   # mode=internal 必填
  serving:   { ... }   # mode=internal 選填（有預設）
  simulated: { ... }   # mode=simulated 必填
  external:  { ... }   # mode=external 必填
  exposure:  { ... }   # 選填（有預設）
```

## 4. 欄位定義

### 4.1 共用欄位

| 欄位 | 型別 | 必填 | 預設 | 說明 |
|---|---|---|---|---|
| `name` | string | ✅ | — | DNS-1123（小寫英數與 `-`），**≤ 50 字元**。同時驅動所有資源命名（見 §7） |
| `displayName` | string | — | `= name` | 寫入 `MaaSModelRef` 的 `openshift.io/display-name` |
| `description` | string | — | 空 | 寫入 `openshift.io/description` |
| `owner` | string | — | 空 | 責任團隊/聯絡人，寫入 `governance.modelops/owner` annotation（供審計） |
| `mode` | enum | ✅ | — | `simulated` / `internal` / `external` |

#### `name` 為何是 50，而不是 63 或更長

`name` 會被用來推導 6 種資源名，K8s 對「資源名」與「label 值」的上限都是 63：

| 推導出的名稱 | 長度 | 上限 |
|---|---|---|
| `<name>`（LLMInferenceService / ExternalModel / MaaSModelRef） | L | 253（DNS subdomain） |
| `<name>-provider`（ExternalProvider） | L+9 | 253 |
| `<name>-access`（MaaSAuthPolicy） | L+7 | 253 |
| `<name>-<tier>`（MaaSSubscription，tier ≤ 8） | L+9 | 253 |
| label `app.kubernetes.io/name: <name>` | L | 63 |
| **KServe 衍生的子資源**（如 `<name>-kserve-...`） | L+20 起 | **63（Service 為 DNS-1035 label）** |

因此：

- **硬上限 50**：`L + 9 ≤ 59`，所有「本腳本自己產生」的名稱都在 63 內，且 label 值安全。
- **風險帶 44–50**：KServe 會在自己的子資源名後接後綴，若 `L + 20 > 63` 就有機會在
  「模型已建立、但 Service 建立失敗」時才炸。腳本會在 Step 0 對這一點給 **WARN**（不擋），
  並列出實際長度算式；要完全避開風險請用 ≤ 43。
- **> 50 直接 FAIL**：避免 `MaaSSubscription`/`MaaSAuthPolicy` 名稱溢出或 label 值被截斷。

### 4.2 `source`（僅 `mode=internal`）

| 欄位 | 型別 | 必填 | 說明 |
|---|---|---|---|
| `type` | enum | ✅ | `hf` / `oci` / `s3` |
| `uri` | string | ✅ | `hf://<org>/<model>`、`oci://<registry>/<path>:<tag>`、`s3://<bucket>/<prefix>` |
| `secretName` | string | `type=s3` 時必填 | 內含 `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` 的 Secret（**值不寫進本檔**） |

`type` 與 `uri` 的 scheme 必須一致（腳本驗證）。

### 4.3 `serving`（僅 `mode=internal`，全部選填）

| 欄位 | 型別 | 預設 | 說明 |
|---|---|---|---|
| `replicas` | int | `1` | demo 環境固定 1（GPU/RWO 資源有限） |
| `image` | string | 平台預設 vLLM 映像 | 留空由模板填入 |
| `resources.cpu` | string | `"4"` | |
| `resources.memory` | string | `"16Gi"` | |
| `resources["nvidia.com/gpu"]` | string | `"1"` | 需與 HardwareProfile `gpu` 的 `maxCount: 1` 一致 |

> 直接寫入 `LLMInferenceService.spec.template.containers[0].resources`
>（該欄位已在 `05-maas-models/simulator/llm/model.yaml` 驗證存在）。

### 4.4 `simulated`（僅 `mode=simulated`）

| 欄位 | 型別 | 必填 | 預設 | 說明 |
|---|---|---|---|---|
| `modelName` | string | ✅ | — | 對外聲稱的 model id，例如 `facebook/opt-125m` |
| `image` | string | — | `ghcr.io/llm-d/llm-d-inference-sim:v0.7.1` | |

> 模擬器不載入權重，`spec.model.uri` 由模板固定為佔位值。
> 資源固定 `cpu: 100m / memory: 256Mi`（CPU-only）。

### 4.5 `external`（僅 `mode=external`）

| 欄位 | 型別 | 必填 | 說明 |
|---|---|---|---|
| `provider` | enum | ✅ | 目前僅 `openai` |
| `endpoint` | string | ✅ | **只放 host**，不含 `https://` 與 path |
| `apiFormat` | enum | ✅ | `openai-chat` |
| `path` | string | ✅ | `/v1/chat/completions` |
| `targetModel` | string | ✅ | 上游服務的 model id |
| `auth.type` | enum | ✅ | `apikey`（`none` 待叢集確認，未開放） |
| `auth.secretName` | string | `type=apikey` 時必填 | Secret 名，**key 固定 `api-key`**；值由 CLI 帶入 |

#### 外部憑證 Secret 的必要條件（實測 2026-10-28）

Secret 必須同時具備兩個條件，缺任一個都會讓 MaaS 回
`inference error: Internal - authType 'apikey' credentials not found`：

```bash
oc create secret generic llama32-api-key \
  --from-literal=api-key="$PROVIDER_TOKEN" -n external-models

# ② 必須有這個 label，否則 MaaS 推論代理不會「認領」這把 Secret
oc label secret llama32-api-key -n external-models \
  inference.llm-d.ai/ipp-managed=true --overwrite
```

| 條件 | 說明 |
|---|---|
| key 名為 `api-key` | `ExternalProvider.spec.auth.secretRef` 讀的就是這個 key |
| label `inference.llm-d.ai/ipp-managed: "true"` | 推論代理靠它選擇要載入哪些 Secret；**少了它，Secret 存在但等於不存在** |

`install_model.sh` 的 Step 0 會自動偵測並補上此 label。

### 4.6 `exposure`（全部選填）

| 欄位 | 型別 | 預設 | 說明 |
|---|---|---|---|
| `namespace` | string | simulated/internal → `llm`；external → `external-models` | 模型所在 ns |
| `gateway` | string | `maas-default-gateway` | |
| `gatewayNamespace` | string | `openshift-ingress` | |

> namespace 的必要標記由腳本補：label `maas.opendatahub.io/gateway-access: "true"`；
> external 另需 annotation `maas.opendatahub.io/gateway-selector-labels`。
> **namespace 不加 `managed-by`**（它可能被多個模型共用，不隨單一模型刪除）。

## 5. 治理設定檔（`models/policies/<name>.yaml`，平台維護）

根鍵只有 `policy:`，`model` 必須對應某個既有 `model.name`。

```yaml
policy:
  model: opt-125m-sim           # 必填，對應 model.name
  tier: free                    # free | premium | custom
  groups:                       # 誰可以用（寫入 MaaSAuthPolicy.spec.subjects）
    - system:authenticated
  users: []
  tokenRateLimit:               # tier=custom 時必要；free/premium 用內建值
    limit: 100
    window: 1m
```

| tier | limit / window |
|---|---|
| `free` | `100` / `1m` |
| `premium` | `1000` / `1m` |
| `custom` | 由 `tokenRateLimit` 指定 |

未提供 policy 檔時，腳本套用 `free` + `system:authenticated` 並印出 `[WARN]`。

## 6. 三種模式必填矩陣

| 區塊 | simulated | internal | external |
|---|---|---|---|
| `name` / `mode` | ✅ | ✅ | ✅ |
| `simulated` | ✅ | ✕ 不得出現 | ✕ |
| `source` | ✕ | ✅ | ✕ |
| `serving` | ✕ | 選填 | ✕ |
| `external` | ✕ | ✕ | ✅ |
| `exposure` | 選填 | 選填 | 選填 |
| `access` | **已移除**（改由 policy 檔） | 同 | 同 |

> 「不得出現」由腳本強制：跨模式殘留區塊（例如 internal 改成 simulated 沒刪 `source`）
> 會直接報錯，避免「看起來有設、其實沒生效」。

## 7. 渲染對照表（設定檔 → 叢集資源）

| 產出資源 | 名稱 | 來源 |
|---|---|---|
| `Namespace` | `exposure.namespace` | 補 label / annotation（無 managed-by） |
| `LLMInferenceService` | `<name>` | simulated：`simulated.modelName` + 固定 image/args；internal：`source.*` + `serving.*` |
| `ExternalProvider` | `<name>-provider` | `external.provider` / `endpoint` / `auth.*` |
| `ExternalModel` | `<name>` | `external.apiFormat` / `path` / `targetModel` + providerRef |
| `MaaSModelRef` | `<name>` | `kind` = `LLMInferenceService`（sim/internal）或 `ExternalModel` |
| `MaaSAuthPolicy` | `<name>-access`（ns `models-as-a-service`） | policy：`groups` / `users` |
| `MaaSSubscription` | `<name>-<tier>`（ns `models-as-a-service`） | policy：`tier` / `tokenRateLimit`；`spec.priority=10` |

**命名一律由 `model.name` 推導**，因此不存在「`MaaSModelRef` 名與 `LLMInferenceService` 名不一致」
的問題（現有 `05-maas-models/simulator` 是靠 `namePrefix` + 手寫字串對齊，改一處漏兩處）。

## 8. 驗證規則（`install_model.sh` Step 0 會擋下）

1. 根鍵只能是 `model`（policy 檔只能是 `policy`）
2. `name`：`^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`、長度 ≤ 50；40–50 之間給 KServe 後綴風險 WARN
3. `mode` 必填且屬三值；對應區塊必填、其他模式區塊不得存在
4. `external.endpoint` 不得含 `://` 或 `/`
5. `external.auth.type=apikey` → `secretName` 必填 **且 Secret 必須已存在**（缺則印出建立指令）
6. `internal` → 叢集需有可排程的 GPU 節點（無 GPU 明確 FAIL，建議改 `mode: simulated`）
7. `source.type` 與 `uri` scheme 一致
8. policy：`model` 必填且等於 `model.name`；`tier` 屬三值；`tier=custom` 需 `tokenRateLimit`；
   `window` 符合 `^\d+[smh]$`；`groups` 與 `users` 不可同時為空
9. **敏感資料掃描**：檔案內出現疑似 token / password / key 值 → 拒絕執行
10. **衍生名稱長度稽核**：列出所有推導出的資源名與長度，任何一個 > 63 → FAIL

## 9. 叢集驗證狀態

### 9.1 已由伺服器端驗證確認（2026-10-28，`oc apply --dry-run=server`）

| 項目 | 結果 | 意義 |
|---|---|---|
| `LLMInferenceService`：`spec.model` / `replicas` / `router.route` / `router.gateway.refs` / `template.containers[].{image,command,args,env,ports,livenessProbe,readinessProbe,resources}` | ✅ 全部被 CRD schema 接受 | simulated 模板可直接使用；`resources` 直寫可行（不需要 HardwareProfile） |
| `MaaSModelRef.spec.modelRef.{kind:LLMInferenceService, name}` | ✅ | 內部/模擬模型走 `LLMInferenceService` 正確 |
| `MaaSAuthPolicy.spec.{modelRefs[].name/namespace, subjects.groups[]/users[]}` | ✅ | 治理層欄位無誤 |
| `MaaSSubscription.spec.{owner.groups[]/users[], modelRefs[].tokenRateLimits[].{limit,window}, priority}` | ✅ | 配額與訂閱欄位無誤 |

> 驗證方式：`oc apply --dry-run=server` 只做 schema / webhook 檢核，不建立資源。
> 限制：帶 namespace 的資源會先檢查該 ns 是否存在，ns 未建立時該份清單會被**略過**（不是 FAIL）。

### 9.2 已由實機部署確認（2026-10-28，simulated 模式）

| 項目 | 實測結果 |
|---|---|
| 就緒狀態 | `Ready=True`（附帶 `WorkloadsReady` / `MainWorkloadReady` / `RouterReady` / `GatewaysReady` / `HTTPRoutesReady` / `PresetsCombined` 全為 True） |
| 產生的子資源 | Deployment `<name>-kserve`（1/1）、Service `<name>-kserve-workload-svc`、HTTPRoute `<name>-kserve-route`（在模型 ns） |
| 對外位址 | `status.url` = `<scheme>://maas.<domain>/<ns>/<name>`（**這才是權威來源**） |
| **陷阱** | KServe 產生的 HTTPRoute **不設 `spec.hostnames`**（繼承 Gateway 的 host）→ 用 `httproute -o jsonpath='{.spec.hostnames[0]}'` 取會得到空值 |
| 名稱長度 | `-kserve-workload-svc` 為 20 字元 → `name ≤ 43` 才能確保子資源 Service 不超過 63 |

### 9.3 仍未確認

| 項目 | 現況 | 影響 |
|---|---|---|
| `ExternalModel` / `ExternalProvider` 的欄位 | external 模式的 ns 尚未建立，dry-run 時被略過 | 首次部署 external 模型時才能驗 |
| `ExternalModel.auth.type` 是否有 `none` | 未確認（現有清單只有 `apikey`） | 上游無認證時可能仍需空 Secret |
| `hf://` 私有模型是否需要 Secret | 未確認（公開模型不受影響） | 私有 HF 模型可能需擴充 `source.secretName` |
| vLLM 映像與 args（internal） | 未實測 | 本叢集無 GPU，無法驗證 |

### 9.4 設計結論（原「HardwareProfile 引用方式」已結案）

一律使用 `template.containers[0].resources` 直寫，**不使用 HardwareProfile**：
HardwareProfile 是 Dashboard 建立工作負載時的 UI 概念，對本流程屬多餘依賴；
且 `resources` 欄位已由伺服器端驗證確認可用。

## 10. 敏感資料規則

- 設定檔內**永遠不出現實際憑證**，只出現 Secret **名稱**
- 憑證值由 `install_model.sh` 以參數／環境變數／TTY 互動取得
- 設定檔可進 git；Secret 不可
