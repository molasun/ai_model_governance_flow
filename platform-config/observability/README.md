# platform-config/observability/ — 觀測性（選配）

MaaS 的「用量記錄（usage logging）＋ 遙測（tracing/metrics）＋ 限流持久化」配置，以 kustomize 分階段組織。

## 前置：手動安裝的 Operator

Operator **手動安裝**，本目錄只交付 operand（LokiStack / Redis / 參考檔）。
`oc apply -k` 不會幫你裝 operator —— **沒有 loki-operator，`01-usage-logging` 會直接失敗**
（`no matches for kind "LokiStack" in version loki.grafana.com/v1`）。

| Operator | 安裝 Namespace | Subscription | 關鍵 CRD | 必要性 |
|----------------------|----------------|--------------|----------|--------|
| `loki-operator` | `openshift-operators-redhat` | `loki-operator` | `lokistacks.loki.grafana.com` | **`01-usage-logging` 必需** |
| `cluster-observability-operator` | `openshift-cluster-observability-operator` | `cluster-observability-operator` | `UIPlugin` / `Perses` / `MonitoringStack` | 選配（RHOAI monitoring cascade） |
| `tempo-operator` | `openshift-tempo-operator` | `tempo-product` | `tempostacks.tempo.grafana.com` | 選配（DSCI tracing） |
| `opentelemetry-operator` | `openshift-opentelemetry-operator` | `opentelemetry-product` | `opentelemetrycollectors.opentelemetry.io` | 選配（OTel Collector） |

```bash
oc get csv -A | grep -iE 'loki|tempo|opentelemetry|cluster-observability'   # 等 Succeeded
oc get crd | grep -E 'lokistacks|tempostacks|opentelemetrycollectors'
bash scripts/check-operators.sh                                            # 四項皆在巡檢清單內
```

## 依賴與執行順序

```
（前置）手動安裝 loki-operator / COO / tempo / otel
   ├─→ 01-usage-logging（MinIO + minio-secret + LokiStack）   ← guide Step 6a/6b
   ├─→ DSCI monitoring   （--with-dsci-monitoring）           ← guide Step 4
   ├─→ tenant telemetry  （--with-telemetry）                 ← guide Step 5
   └─→ MaaS usageLogging （--with-usage-logging）             ← guide Step 6c

03-limitador-redis（--with-limitador-redis）                  ← guide Step 7
```

| 順序 | 配置 | 目的 | 前置 | 完成判據 |
|------|-------------|--------|------|----------|
| **1** | `01-usage-logging/`（**預設執行**） | MinIO/Secret/bucket + `LokiStack usage` | loki-operator CSV；`redhat-ods-monitoring`；default SC | `LokiStack Ready=True` |
| **2** | `--with-dsci-monitoring` | patch DSCI `spec.monitoring`（metrics 5Gi/90d、traces 0.1/2160h） | COO + tempo + otel 就緒 | `dsci` `status.phase=Ready` |
| **3** | `--with-telemetry` | patch tenant `spec.telemetry.enabled=true` | tenant（`MaasTenantConfig`/`Tenant`）存在 | `TelemetryPolicy` + Istio `Telemetry` 出現 |
| **4** | `--with-usage-logging` | patch `configs.maas.opendatahub.io/default` 的 `spec.usageLogging=true` | MaaS Config 存在、LokiStack Ready | `EnvoyFilter maas-model-access-logs` + `OTelCollector usage-logs` + Perses |
| **5** | `03-limitador-redis/`（`--with-limitador-redis`） | Redis + `redis-config` + patch Limitador | Kuadrant 就緒 | rollout 完成、`DBSIZE` 重啟前後一致 |
| — | `02-telemetry/` | **參考檔，不需要 apply** | — | 由 operator 建立（與第 3 步互為表裡） |

> ⚠️ **第 1 步只讓「後端」存在；沒有第 4 步，Loki 永遠不會有資料。**
> 第 3 步管的是**指標標籤**（`model`/`subscription`），與第 4 步的**逐筆日誌**是兩條不同的資料流。

## 目錄結構

```
observability/
├── README.md
├── kustomization.yaml                     # 彙整入口（只含 01 + 03）
├── 01-usage-logging/
│   ├── kustomization.yaml                 # 只含 minio.yaml + secret（LokiStack 為 .tmpl，不進清單）
│   ├── minio.yaml                         # PVC + Deployment(Recreate) + Service + bucket Job
│   ├── secret-minio-s3.yaml               # Loki operator 專屬 key 格式
│   └── lokistack.yaml.tmpl                # LokiStack usage（size 1x.demo；${STORAGE_CLASS} 必填）
├── 02-telemetry/                          # 參考用，不進 kustomization
│   ├── README.md
│   ├── gateway-telemetry-policy.yaml
│   └── istio-gateway-telemetry.yaml
└── 03-limitador-redis/                    # 選配
    ├── kustomization.yaml
    ├── namespace.yaml
    ├── redis.yaml
    ├── secret-redis-config.yaml
    └── limitador-patch.yaml               # 刻意不進 kustomization（patch operator CR）
```

## 01-usage-logging：LokiStack + MinIO

### MinIO 來源：沿用 `module/00-minio` 或自建（`--minio-source`）

**前面已跑過 `install_minio.sh`（`minio-dev/minio-svc`）就沿用，不要在同一集群再維運第二套 MinIO。**
`install_observe.sh` 預設 `auto`：偵測到 `minio-dev` 的 `Secret minio-info` + `Service minio-svc` 就沿用。

| 模式 | 行為 | 建立 / 沿用 | 適用 |
|------|------|-------------|------|
| `auto`（預設） | 有 `minio-dev` 就 shared，否則 dedicated | — | 一般情況 |
| `shared` | 沿用 `minio-dev` 的 MinIO；bucket `loki` 建在該實例 | 只建 `Secret minio-secret`（本目錄） | **已跑過 `install_minio.sh`** |
| `dedicated` | 在 `redhat-ods-monitoring` 自建一套（`minio.yaml`） | `PVC minio-data` / `Deployment minio` / `Service minio` / bucket Job | 沒跑 module、或想與治理資料面完全隔離 |

shared 模式的三個限制：

1. **Secret 必須同 namespace**：LokiStack 的 `spec.storage.secret` 只讀**自己 namespace** 的 Secret →
   腳本從 `minio-dev/minio-info` 取值，在 `redhat-ods-monitoring` 重建 `minio-secret`
   （key 改寫成 Loki 專屬的 `access_key_id` / `access_key_secret` / `bucketnames` / `endpoint` / `region`），
   並以 annotation `governance.modelops/source=minio-dev` 記錄來源。
2. **endpoint 必須用完整 `.svc` 名稱**：`minio-info` 內的 `http://minio-svc.minio-dev:9000`
   只對同一 namespace 的 Pod 有效 → 腳本寫入 `http://minio-svc.minio-dev.svc:9000`。
3. **bucket Job 放在 `minio-dev`**：Pod 的 `secretKeyRef` 不能跨 namespace，因此 Job 需與 `minio-info` 同 ns
   （job 名 `loki-create-bucket`，帶本專案 `managed-by` 標籤）。

> ⚠️ shared 模式把兩個元件綁一起：**刪掉 `minio-dev`（或跑 `bash scripts/cleanup.sh minio`）會讓 LokiStack
> 立刻失去後端**（Loki 的日誌資料也一起消失）。要各自獨立回收，請用 `--minio-source dedicated`。

| 資源 | Namespace | 說明 |
|------|-----------|------|
| `PVC minio-data`（10Gi, RWO） | `redhat-ods-monitoring` | **僅 dedicated**；未指定 `storageClassName` → 用集群預設 SC |
| `Deployment minio` + `Service minio:9000` | `redhat-ods-monitoring` | **僅 dedicated**；單節點、9001 console 不對外 |
| `Job minio-create-bucket` | `redhat-ods-monitoring` | **僅 dedicated**；`mc mb local/loki --ignore-existing` |
| `Job loki-create-bucket` | `minio-dev` | **僅 shared**；由腳本產生，建立 `loki` bucket |
| `Secret minio-secret` | `redhat-ods-monitoring` | 兩種模式都有；Loki 專屬 key（shared 由 `minio-info` 複製） |
| `LokiStack usage`（`lokistack.yaml.tmpl`） | `redhat-ods-monitoring` | `size: 1x.demo`（demo 用）、`storageClassName` **必填**（腳本以集群 default SC 渲染）、`credentialMode: static`、`tenants.mode: openshift-logging` |

### 注意事項：

1. **`redhat-ods-monitoring` 不是我們的 namespace**：由 RHOAI（`rhods-operator`，DSCI `monitoring: Managed`）建立。
   本目錄只建 MinIO/LokiStack 相關資源，**不建立也不刪除該 ns**；不存在時先確認 RHOAI 是否就緒。
2. **Secret key 名稱不可照抄 AWS SDK**：Loki operator 的 `credentialMode: static` 讀的是
   `access_key_id` / `access_key_secret`（不是 `AWS_ACCESS_KEY_ID` 等）；與 `module/00-minio` 的
   `minio-info` 格式不同，兩者不能互換（shared 模式由腳本轉換）。
3. **bucket 必須先存在**：LokiStack 不會自動建立 bucket。bucket Job 失敗時 LokiStack 會卡在
   `Pending`（`InvalidObjectStorageSecret` / `MissingObjectStorageSecret`）。
4. **`size: 1x.demo` 僅供 demo**：單節點、無 HA、資源最小。生產請改 `1x.small` 以上並確認
   PVC 容量與 SC。   **`spec.storageClassName` 是 CRD 必填**，所以 `lokistack.yaml.tmpl` 用 `${STORAGE_CLASS}` 渲染，
   不可直接 `oc apply` 該 `.tmpl`。
5. **`otlp.streamLabels` 決定用量能否聚合**：少了 `model` / `subscription` 等 resource attribute，
   日誌還是會寫進去，但無法依模型/訂閱統計用量 → 看起來「有 Loki 卻沒有 usage 資料」。
6. **Job 的 spec 不可變更**：重跑前先刪（dedicated：`minio-create-bucket`@`redhat-ods-monitoring`；
   shared：`loki-create-bucket`@`minio-dev`）。腳本每輪會自動刪除重建。

```bash
# dedicated
oc get pvc,pods -n redhat-ods-monitoring
oc logs -n redhat-ods-monitoring job/minio-create-bucket --tail=20

# shared
oc get pods -n minio-dev
oc logs -n minio-dev job/loki-create-bucket --tail=20
oc get secret minio-secret -n redhat-ods-monitoring \
  -o jsonpath='{.data.endpoint}' | base64 -d; echo      # 應為 http://minio-svc.minio-dev.svc:9000

# check
oc get lokistack usage -n redhat-ods-monitoring \
  -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
oc get pods -n redhat-ods-monitoring -l app.kubernetes.io/instance=usage   # usage-<component>
```

`LokiStack` 卡在 `Pending` 時，`.status.conditions` 的 `reason` 就是線索：
`InsufficientStorage`（SC/容量）、`MissingObjectStorageSecret`、`InvalidObjectStorageSecret`、
`InvalidStorageSchema`（`schemas[0].version` 與 `effectiveDate` 不符）。

## 02-telemetry：不要 apply

那兩個資源由 `maas-controller` 在 `MaasTenantConfig`（3.5）/ `Tenant`（3.4）的
`spec.telemetry.enabled: true` 時自動建立；手動 apply 會與 operator reconcile 互搶。
啟用方式與可選維度見 [`02-telemetry/README.md`](02-telemetry/README.md)。

> 遙測（metrics）與逐筆記錄（logs）是兩件事：`02-telemetry` 產生帶 `model`/`subscription`
> 標籤的指標；要能回頭查單次呼叫，仍需 `01-usage-logging` 的 LokiStack。

## 03-limitador-redis：選配的限流持久化

Limitador 預設把計數放在**記憶體**：多副本時各自計數、Pod 重啟即歸零。
把計數移到 Redis 可讓限額狀態跨 Pod/重啟一致。

- `redis-config` Secret 必須建在 **`kuadrant-system`**（Limitador 只讀同 namespace 的 Secret），key 固定為 `URL`
- `limitador-patch.yaml` **不在 kustomization 內**：Limitador CR 屬 operator 管理，用 merge patch 只加
  `spec.storage.redis`，不用 `oc apply` 整份覆蓋
- patch 後 Limitador 會滾動重啟，重啟期間計數歸零（時間窗重新計算）

```bash
oc apply -k platform-config/observability/03-limitador-redis
oc patch limitador limitador -n kuadrant-system --type=merge \
  --patch-file platform-config/observability/03-limitador-redis/limitador-patch.yaml
oc get pods -n kuadrant-system | grep -i limitador
oc logs -n kuadrant-system deploy/limitador --tail=30   # 確認已連上 redis
```

## COO 1.5.7+：Perses 寫入權限（RHOAI KServe 踩坑）

COO 1.5.7 起（CVE-2026-133354 修補）對 COO CR 的寫入改為**兩層授權**：除了原本
`perses.dev` 的 RBAC，還必須有虛擬 API group `authorization.observability.openshift.io`
的對應權限。透過 namespace 的 `edit`／`admin` 角色繼承的權限已不再足夠，必須在目標
namespace 明確綁定 COO 提供的 editor ClusterRole。

### 典型症狀（RHOAI 3.6 `KserveReady=False`）

```text
KserveReady=False DeployFailed
... redhat-ods-monitoring/dashboard-2-llm-d-traffic-admin
... apply failed perses.dev/v1alpha2, Kind=PersesDashboard
... ValidatingAdmissionPolicy 'authorize-cr-writes.observability.openshift.io'
denied request: COO requires create permission on
persesdashboards.authorization.observability.openshift.io
in namespace "redhat-ods-monitoring"
```

被拒的 ServiceAccount 為 `system:serviceaccount:redhat-ods-applications:kserve-module-controller-manager`。
這不是 MaaS 故障；`install_maas.sh` 的 MaaS 判定只看 `aigateway.modelsAsAService`、MaaS CRD 與
`maas-api`，但 DSC 整體會停在 `NotReady`。

### 確認 COO 版本與官方 Role

```bash
oc get csv -n openshift-cluster-observability-operator \
  -o custom-columns=NAME:.metadata.name,VERSION:.spec.version,PHASE:.status.phase
oc get clusterrole persesdashboard-editor-role -o yaml
oc get clusterrole persesdatasource-editor-role -o yaml
```

官方 `persesdashboard-editor-role` 已包含兩層規則，不要自己只建虛擬 group 的 Role：

- `perses.dev/persesdashboards`：`create delete get list patch update watch`
- `perses.dev/persesdashboards/status`：`get`
- `authorization.observability.openshift.io/persesdashboards`：`create delete update`

### 修正：綁定官方 ClusterRole

```bash
oc apply -f - <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: kserve-persesdashboard-editor
  namespace: redhat-ods-monitoring
subjects:
  - kind: ServiceAccount
    name: kserve-module-controller-manager
    namespace: redhat-ods-applications
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: persesdashboard-editor-role
EOF
```

若後續錯誤提到 `persesdatasources`，再以同樣方式綁定 `persesdatasource-editor-role`。

### 驗證

`authorization.observability.openshift.io` 是虛擬 group，不會出現在 API discovery；因此
`oc auth can-i create persesdashboards.authorization.observability.openshift.io` 會出現
`the server doesn't have a resource type ...` 並回 `no`，**不能拿來判斷 RBAC 是否生效**。
請直接送 `SubjectAccessReview`：

```bash
oc create -f - -o yaml <<'EOF'
apiVersion: authorization.k8s.io/v1
kind: SubjectAccessReview
spec:
  user: system:serviceaccount:redhat-ods-applications:kserve-module-controller-manager
  resourceAttributes:
    verb: create
    group: authorization.observability.openshift.io
    resource: persesdashboards
    namespace: redhat-ods-monitoring
EOF
# 看 status.allowed: true；update／delete 也應為 true
```

實際 `perses.dev` 權限可直接用 `oc auth can-i` 檢查：

```bash
oc auth can-i create persesdashboards.perses.dev \
  -n redhat-ods-monitoring \
  --as=system:serviceaccount:redhat-ods-applications:kserve-module-controller-manager
```

完成後重新觸發 KServe reconcile，並確認 DSC condition：

```bash
oc rollout restart deployment/kserve-module-controller-manager -n redhat-ods-applications
oc logs -n redhat-ods-applications deploy/kserve-module-controller-manager --tail=100 \
  | grep -i -E 'perses|forbidden|dashboard|error'
oc get dsc default-dsc \
  -o jsonpath='{range .status.conditions[?(@.type=="KserveReady")]}{.status} {.reason} {.message}{"\n"}{end}'
```

### 關於舊的 ValidatingAdmissionPolicy

COO 1.5.7+ 已改用內建 admission webhook，取代 1.5.6 的 workaround ValidatingAdmissionPolicy。
若叢集仍看到 `authorize-cr-writes.observability.openshift.io` 且沒有 COO 的 ownerReference，
可在**官方 RoleBinding 已生效後**移除此舊 workaround VAP；但 webhook 仍會檢查同一虛擬權限，
單獨刪 VAP 不會解決權限問題。參考：[Red Hat KB 7151109](https://access.redhat.com/solutions/7151109)。

## 用法

### 一鍵腳本

```bash
# 前置：loki-operator 已手動安裝且 CSV Succeeded
oc get csv -n openshift-operators-redhat | grep -i loki

bash scripts/install_observe.sh --server https://api.x:6443 --token <tkn> [--insecure]

bash scripts/install_observe.sh --upto 1                 # 只到 MinIO 就緒（不等 bucket Job、不建 LokiStack）
bash scripts/install_observe.sh --minio-source dedicated # 不用共用 MinIO，改在監控 ns 自建
bash scripts/install_observe.sh --with-telemetry         # tenant 開 telemetry（指標標籤）
bash scripts/install_observe.sh --with-usage-logging     # MaaS usageLogging=true（日誌才會進 Loki）
bash scripts/install_observe.sh --with-dsci-monitoring   # DSCI metrics/traces 級聯（資源成本高）
bash scripts/install_observe.sh --with-limitador-redis   # 另加 Redis + patch Limitador（需 Kuadrant）
bash scripts/install_observe.sh --dry-run                # 只印動作
bash scripts/install_observe.sh \
  --storage-class ocs-external-storagecluster-ceph-rbd    # 覆寫 LokiStack 的 SC（預設取叢集 default）

# 最完整開通（後端 + 指標 + 日誌 + Limitador Redis；需 Kuadrant 已就緒）
bash scripts/install_observe.sh \
  --with-dsci-monitoring --with-telemetry --with-usage-logging --with-limitador-redis
```

**一鍵用法重點**

- MinIO 預設 `auto`：**已跑過 `install_minio.sh` 就自動沿用 `minio-dev`**。
- 沿用時輸出會印 `MinIO 來源：沿用 module/00-minio`。
- 想知道實際會走哪條路，執行 `--dry-run`，看 Step 0 最後一行。
- 腳本階段：
  - `0` 前置檢查
  - `1` MinIO
  - `2` bucket Job + S3 Secret
  - `3` LokiStack（等 Ready）
  - `4` `--with-dsci-monitoring`：DSCI
  - `5` `--with-telemetry`：tenant telemetry
  - `6` `--with-usage-logging`：usageLogging
  - `7` `--with-limitador-redis`：Redis
  - `8` 驗證彙總
- 逐階段等待是一鍵用法，而直接 kustomize 不等 MinIO、不等 bucket，也不等開關生效。

### 手動逐檔

```bash
oc get ns redhat-ods-monitoring                          # 前置：由 RHOAI 建立
oc apply -f platform-config/observability/01-usage-logging/minio.yaml
oc wait --for=condition=complete job/minio-create-bucket -n redhat-ods-monitoring --timeout=300s
oc apply -f platform-config/observability/01-usage-logging/secret-minio-s3.yaml

# LokiStack 是模板：spec.storageClassName 必填，需先渲染（SC 需替換現有集群值）
sed -e 's|${STORAGE_CLASS}|ocs-external-storagecluster-ceph-rbd|g' \
  platform-config/observability/01-usage-logging/lokistack.yaml.tmpl | oc apply -f -

# Gateway 遙測（不 apply 02-telemetry）
oc patch maastenantconfig default-tenant -n models-as-a-service \
  --type=merge -p '{"spec":{"telemetry":{"enabled":true}}}'
```

> `oc apply -k platform-config/observability` 只會套用 `01` 的 MinIO/Secret 與 `03`，
> **不會建立 LokiStack**（`.tmpl` 需渲染）；`03` 另需 `kuadrant-system` 已存在（gateway 階段）。
> 要一次成功請用 `install_observe.sh`（逐階段等待 + 自動渲染 SC）或上面的逐檔流程。

## 驗證方式

### 1. 腳本自動驗證

`install_observe.sh` 跑完會印出下表；**全綠才算完成**：

| 欄位 | 通過標準 | 不通過的原因 |
|------|----------|--------------|
| `loki-operator CSV` | `... Succeeded` | operator 未裝好／安裝中 |
| `MinIO 來源` | `shared（module/00-minio）` 或 `dedicated（redhat-ods-monitoring）` | 與預期不符 → 用 `--minio-source` 指定 |
| `PVC minio-data` / `minio-volume` | `Bound` | 沒有 default SC、容量不足、SC 是 no-provisioner |
| `Deployment minio` | `1/1` | 鏡像拉不到、PVC 未 Bound |
| `bucket Job` | `1/0`（succeeded/failed） | MinIO 未就緒、憑證不符 |
| `Secret minio-secret` | `Exists`（腳本另驗 5 個 key 齊備） | 套用失敗或 key 名寫錯 |
| `LokiStack usage` | `Ready=True`，`sc` 非空 | SC／Secret／bucket／schema 問題（見 `.status.conditions[].reason`） |
| `Loki Pods（instance=usage）` | ≥ 4（usage-`<component>`） | LokiStack 未 Ready |
| `DSCI monitoring` | `phase=Ready metrics=5Gi`（有開 `--with-dsci-monitoring`） | `metrics=未設定` → Dashboard 無資料源；`phase` 非 Ready → DSCI 未收斂／operator 缺失 |
| `tenant telemetry.enabled` | `true`（有開 `--with-telemetry`） | 未 patch／tenant 不存在 |
| `TelemetryPolicy / Istio Telemetry` | `1 / 1` | operator 尚未 reconcile |
| `usageLogging` | `true`（有開 `--with-usage-logging`） | 開關沒開 → Loki 不會有資料 |
| `EnvoyFilter / OTel Collector` | `Exists / Exists` | MaaS Config 未 reconcile |
| `Perses usage-logs 儀表板` | ≥ 1（3.5+） | 儀表板尚未建立 |

### 2. 手動檢查（不依賴腳本）

```bash
oc get csv -A | grep -i loki
oc get crd lokistacks.loki.grafana.com
# dedicated 模式
oc get pvc minio-data -n redhat-ods-monitoring                    # Bound
oc get deploy minio -n redhat-ods-monitoring                      # 1/1
oc get job minio-create-bucket -n redhat-ods-monitoring           # Complete 1/0
# shared 模式（沿用 module/00-minio）
oc get deploy minio -n minio-dev                                  # 1/1
oc get job loki-create-bucket -n minio-dev                        # Complete 1/0
oc get secret minio-secret -n redhat-ods-monitoring \
  -o jsonpath='{range $k,$v := .data}{$k}{"\n"}{end}'             # 5 個 key
oc get lokistack usage -n redhat-ods-monitoring \
  -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
oc get pods -n redhat-ods-monitoring -l app.kubernetes.io/instance=usage   # usage-<component>
```

### 3. 鏈路檢查

LokiStack `Ready=True` **不代表會有資料**。依序確認四個節點：

```bash
# ① 開關：日誌有沒有被打開
oc get configs.maas.opendatahub.io default -o jsonpath='{.spec.usageLogging}{"\n"}'   # 需 true

# ② 產生端：Gateway 是否被要求產生 OTLP 訪問日誌
oc get envoyfilter maas-model-access-logs -n openshift-ingress

# ③ 收集端：OTel Collector 是否建立、是否報錯
oc get opentelemetrycollector usage-logs -n redhat-ods-monitoring
oc logs -n redhat-ods-monitoring deploy/usage-logs-collector -c otc-container --tail=30 | grep -iE 'error|refused|403' || echo "（無錯誤）"

# ④ 寫入端：看 OTel Collector 的計數器（最直接、不依賴 log 內容）
oc run probe-metrics -n redhat-ods-monitoring --rm -i --restart=Never \
  --image=curlimages/curl -- \
  sh -c "curl -s http://usage-logs-collector-monitoring:8888/metrics \
    | grep -E 'receiver_accepted_log_records|exporter_sent_log_records|send_failed_log_records'"
```

實測：

```
otelcol_receiver_accepted_log_records{receiver="otlp",transport="grpc"} 1
otelcol_exporter_sent_log_records{exporter="otlp_http/loki",server_address="usage-gateway-http.redhat-ods-monitoring.svc",server_port="8080",url_path="/api/logs/v1/application/otlp/v1/logs"} 1
```

- `accepted` 應等於你發出的請求數；`sent` 與它相同 = **已成功寫入 Loki**
- `send_failed_log_records > 0` = 收到了但送不出去（查 exporter endpoint / token）

### 3.1 查 Loki 內的資料

**寫入走 gateway，查詢走 tenancy-proxy** —— 這是兩條不同的路徑，混用必然失敗。
查詢端點可由 Perses 的 datasource 反查：

```bash
oc get persesdatasource usage-logs-multi-tenancy -n redhat-ods-monitoring -o yaml
#   proxy.spec.url: https://usage-logs-tenancy-proxy.redhat-ods-monitoring.svc:8443
#   proxy.spec.allowedEndpoints: /loki/api/v1/.* （僅 GET）
#   client.kubernetesAuth.enable: true   ← 用使用者的 K8s token 認證
```

可用的查詢（**必須帶 `start` / `end`**，否則預設只查最近 1 小時）：

```bash
oc port-forward -n redhat-ods-monitoring svc/usage-logs-tenancy-proxy 18443:8443 >/tmp/pf.log 2>&1 &
PF=$!; for i in $(seq 1 25); do grep -q 'Forwarding from' /tmp/pf.log && break; sleep 1; done

START=$(( ($(date +%s) - 86400) * 1000000000 ))
END=$(( $(date +%s) * 1000000000 ))

curl -skG "https://127.0.0.1:18443/loki/api/v1/query_range" \
  --data-urlencode 'query={__name__=~".+"}' \
  --data-urlencode "start=$START" --data-urlencode "end=$END" --data-urlencode 'limit=5' \
  -H "Authorization: Bearer $(oc whoami -t)"

kill $PF 2>/dev/null
```

實測回應：`HTTP 200`、`{"status":"success","data":{"resultType":"streams","result":[...]}}`。

已知陷阱：

| 陷阱 | 正確做法 |
|---|---|
| **查 `/loki/api/v1/labels`** | tenancy-proxy **不開放**這個端點，回 `403 Forbidden: endpoint not available`，log 記為 `Blocked access to ... for user=admin`。改用 `query_range` / `series` |
| **手動加 `X-Scope-OrgID`** | 多租戶模式下 tenant **由 token 身分決定**（`kubernetesAuth.enable: true`），不需也不能自己指定 |
| **不帶 `start`/`end`** | 預設時間窗只有 1 小時；沒有近期流量就會是空結果（不是「沒資料」） |
| **用 `http://` 或連 gateway/querier** | 查詢端只走 `usage-logs-tenancy-proxy:8443`（HTTPS）。`usage-gateway-http:8080` 是**寫入**路徑，`usage-querier-http:3100` 是 Loki 內部元件 |

### 3.2 日誌內含的維度

`{model=~".+"}` 的回應（節錄）：

```json
{"stream":{
  "log_name":"maas-usage-log", "model":"llama32-fp8",
  "subscription":"llama32-fp8-free", "user_id":"admin",
  "response_code":"429", "response_type":"rate_limit",
  "tokens_prompt":"0", "tokens_completion":"0", "tokens_total":"0",
  "key_id":"-", "key_name":"-",
  "groups":"[system:authenticated,system:authenticated:oauth,system:authenticated]",
  "kubernetes_namespace_name":"redhat-ods-monitoring"},
 "values":[["1793174550148383902","429 /external-models/llama32-fp8/v1/chat/completions"]]}
```

這是**計費級**的資料：能按模型、訂閱、使用者、API key 聚合，並帶 token 用量與回應碼。

> 注意：被限流（429）的請求**也會**留下日誌，但 `tokens_*` 為 0。
> 對帳時務必用 `response_code` 過濾，否則會把失敗請求算進用量。

判讀：

| 現象 | 卡在哪 | 處理 |
|---|---|---|
| ① `false`/空 | 開關沒開 | `--with-usage-logging`（或手動 patch） |
| ① true 但 ② 缺 | operator 還沒 reconcile | 看 `oc get configs.maas.opendatahub.io default -o yaml \| sed -n '/status:/,$p'` |
| ②③ 都在但 ④ 空 | 沒有流量／collector 連不到 Loki | 發一次模型請求；再看 ③ 是否 `connection refused`／`403` |
| ④ 有資料但儀表板空 | Perses/查詢層 | `oc get persesdashboard -n redhat-ods-monitoring \| grep usage-logs` |

### 4. 端到端（有業務請求才算真正可用）

```bash
# a. 發一次模型請求（走 MaaS Gateway）—— 沒有流量，後面三步全部無意義
curl -sk "https://maas.<domain>/<ns>/<model>/v1/chat/completions" \
  -H "Authorization: Bearer $MAAS_API_KEY" -H "Content-Type: application/json" \
  -d '{"model":"<model id>","messages":[{"role":"user","content":"ping"}],"max_tokens":8}'

# b. 查 Loki 是否真的收到（租戶 application；內部 port 是 HTTPS）
oc run probe-loki -n redhat-ods-monitoring --rm -i --restart=Never \
  --image=curlimages/curl -- \
  sh -c "curl -sk https://usage-querier-http:3100/loki/api/v1/labels \
    -H 'X-Scope-OrgID: application'; echo"

# c. 控制台：Observe & monitor → Dashboard（admin 版 / 使用者版）
```

> 有資料但沒有 `model`/`subscription` 維度 → LokiStack 的 `limits.global.otlp.streamLabels`
> 少了對應 resource attribute（會寫入但無法依模型聚合）。
> 用量**指標**（不是日誌）走 `--with-telemetry`，兩條路要分開確認。

### 5. Limitador Redis（`--with-limitador-redis`）

手動版：

```bash
oc exec -n redis-limitador deploy/redis -- redis-cli DBSIZE        # 先發幾個請求讓它 > 0
oc delete pod -n kuadrant-system -l app=limitador
oc wait --for=condition=ready pod -n kuadrant-system -l app=limitador --timeout=60s
oc exec -n redis-limitador deploy/redis -- redis-cli DBSIZE        # 與重啟前相同 = 計數存活
```

## 注意事項

- **Operator 不在交付範圍**：`oc apply -k` 只建 operand。若叢集沒裝 loki-operator，
  `01-usage-logging` 必定失敗——這是刻意的設計（operator 由平台手動管理），不是清單壞了。
- **shared 模式（沿用 `module/00-minio`）的耦合**：Loki 的日誌存在 `minio-dev` 的 `loki` bucket，
  跑 `bash scripts/cleanup.sh minio` 或刪掉 `minio-dev` 會讓 LokiStack 立刻失去後端（日誌一併消失）。
  要能各自獨立回收，請用 `--minio-source dedicated`。
- **`kustomization.yaml` 只涵蓋 MinIO/Secret**（dedicated 路徑）：LokiStack 是 `.tmpl`（SC 必填），
  需渲染後才 apply；shared 模式的 bucket 與 `minio-secret` 也由 `install_observe.sh` 動態產生。
- **RHOAI 內建 monitoring/tracing 尚未開啟**：`maas/02-rhoai/dscinitialization.yaml` 刻意省略
  `spec.monitoring.metrics/traces`（會觸發 MonitoringStack/ThanosQuerier/Perses/tracing cascade，
  需要 COO / tempo / otel 先就緒）。要啟用時再 patch DSCI。
- **`cleanup.sh` 目前不含 observability**：本組是平台層監控資料面，卸載請手動依序
  `LokiStack → MinIO/Secret →（選配）Redis/redis-config →（必要時）operator`。
- 移除 LokiStack 會**永久刪除已收集的呼叫日誌**；`minio-data` 的 PVC 不會隨 CR 消失，需自行刪除。
