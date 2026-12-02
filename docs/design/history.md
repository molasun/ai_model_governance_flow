# 專案演進歷史

## 1. 設計期藍圖與落地順序（歷史）

三階段流水線藍圖（願景，尚未實作）：

```
Model Governance UI（自建審批/觸發 UI）
   │ 觸發（手動 / EventListener / GitOps）
   ▼
Tekton Pipeline: model-governance-pipeline
  PHASE 1 · Sandbox（ai-sandbox，強隔離）
    resolve-model → compliance-scan(GATE1) → gpu-advisor → provision
    → deploy(vLLM) → security-scan(GATE2, garak) → update-registry
  PHASE 2 · Staging（ai-staging，人工審批）
    teardown-sandbox → gpu-advisor → submit-plan → wait-approval(HITL 人工門)
    → provision → deploy → grant-access ∥ benchmark(GuideLLM) → register(PRODUCTION-READY)
  PHASE 3 · MaaS（llm + models-as-a-service）
    production-gate → deploy-maas(LLMInferenceService+MaaSModelRef)
    → configure-governance(Subscription+AuthPolicy) → smoke-test → register
   │ 註冊軌跡        │ 報告/結果        │ 評估              │ 發布
   ▼                 ▼                  ▼                   ▼
 Model Registry   MinIO(S3)          EvalHub             MaaS Gateway
 (MLflow式)       掃描/基準結果       garak+GuideLLM      (Kuadrant+Authorino)
```

### 1.1 實際落地順序（與設計決策的落差，是重要的演進證據）

```
設計期（ADR / 三階段 Pipeline 藍圖 / Gate 設計）
   ↓  ← 先落地「平台層」，而不是先寫 Tekton Task
平台層 platform-config（metallb → gateway → maas）＋ scripts 逐階段安裝
   ↓
optional 資料面 module/（minio → registry → mlflow → evalhub，與 MaaS 無依賴）
   ↓
Phase 7 observability（LokiStack usage logging / DSCI 級聯 / tenant telemetry / Limitador Redis）
   ↓
（尚未開始）pipeline/ 的 Tekton Task、app/ 的審批 UI
```

> 根 `README.md` 列出的 `docs/`（設計文檔）、`pipeline/`、`app/`、`gitops/` 目錄**目前不存在**，
> 只有 `platform-config/`、`rhoai-maas-guide/`、`scripts/` 實際落地（`docs/` 現僅有本檔）。
> 也就是說：**這個 repo 現階段是「可安裝的平台底座」，治理流水線本體還沒動工。**

## 2. 踩坑 → 原因 → 處置

| 症狀 | 真因 | 處置 |
|------|------|------|
| Gateway/Route 狀態全綠，但每個請求 503（`wasm_fail_stream`） | `istio-proxy` 停在 1Gi，wasm-shim 載入失敗（fail closed）；`parametersRef` 晚到不會重套 | ConfigMap 先於 Gateway；重建 **Gateway 本體**（重建 Pod 無效）；`install_gateway.sh --upto 6` |
| `https://maas.<domain>/` 回 Router 預設 503 頁「Application is not available」 | `*.apps` 泛域名指向 Router，但沒有 Route 把流量轉到 Gateway 的 LB Service | 建 `maas-default-gateway-https`（passthrough） |
| Kuadrant CR `Ready=False / MissingDependency` 不會自己好 | operator 只在**啟動時**偵測 Gateway API provider | 先建 GatewayClass，再建 CR；必要時重啟 rhcl-operator |
| Gateway 卡 `AddressNotAssigned` | IP 池沒設 `serviceAllocation`，被 NooBaa 秒領 | 池子限定 `openshift-ingress` + `gateway-name` label |
| `oc apply -k` 整批中止（`no matches for kind OdhDashboardConfig`） | CRD 由 dashboard 元件在 DSC 後 1–2 分鐘才註冊；kustomize 是「全有或全無」 | 逐檔套用 + 等 120 秒；DSC Ready 後補套 |
| `modelsAsService` 顯示 Managed 但 maas-api 不部署 | `llamastackoperator` 仍為 Managed，阻塞 ogx | 顯式設 `Removed` |
| LokiStack `Pending`（`InvalidObjectStorageSecret` / `MissingObjectStorageSecret`） | bucket 不存在、Secret key 名錯、endpoint 少了 `.svc` | 先跑 bucket Job；Secret 用 Loki 專屬 key；endpoint 寫 `http://minio-svc.minio-dev.svc:9000` |
| LokiStack 建立時 `spec.storageClassName: Required value` | CRD 必填，guide 的 `gp3-csi` 在這叢集不存在 | 用 `.tmpl` + `--storage-class`，預設取叢集 default SC |
| 「有 Loki 但沒用量資料」 | 缺 `--with-usage-logging`（Gateway 沒送 OTLP），或 `otlp.streamLabels` 少了 `model` / `subscription` | 開 `usageLogging`；補 streamLabels |
| Dashboard 沒有資料源 | DSCI 沒設 `spec.monitoring.metrics`（但 `phase` 依然是 `Ready` → **假陽性**） | `--with-dsci-monitoring`；驗證要看 `metrics=5Gi` 而非只看 phase |
| `oc rollout status` 說成功，但 API 沒起來 | `spec.replicas=0` 顯示 `0/0` 也回報 rolled out | 另驗 `status.readyReplicas >= 1` |
| 重跑 install 覺得「什麼都沒變」但 Job 又跑了 | Job spec 不可變更，腳本刻意刪除重建 | 正常行為；其餘資源輸出 `unchanged` |
| PVC 一直 Pending | 沒有 default SC / SC 是 `no-provisioner` / 容量不足 | optional 模組有 `preflight_storage` 先擋；平台層看 SC |


## 3. 專案演進痕跡

1. **「硬寫值 → 模板化」是主線**：`storageClassName`（`gp3-csi` → `${STORAGE_CLASS}`）、MetalLB IP 池、Gateway hostname/cert、PG 容量與映像。
   副作用很重要：**`.tmpl` 一律不可直接 `oc apply`，且被移出 kustomization**。
2. **「一次 apply 全上 → 逐階段腳本」的退讓**：多處明寫 kustomize 不保證順序。最硬的物證是
   `gateway-resources.yaml` 被從 `03-gateway/` **搬出來**獨立成 `03-gateway-resources/` —— 這是踩過 503 `wasm_fail_stream` 之後的重構。
3. **「apply 完整資源 → merge patch」的收斂**：Authorino Service、Authorino CR、Limitador CR 三者都改成 patch，理由一致——operator 管理的資源 apply 會被覆蓋。
4. **歸屬治理從「只有 managed-by」演化成三分法**（見 §5），並保留「舊資源自動補標籤」的相容邏輯。
5. **大量「與原始清單的差異」對照式註解**：bitnami helm → 自家 PG；`P@ssw0rd` → `password`；Model Registry 重複 `CREATE DATABASE`；bucket Job 重跑假失敗；MLflow 錯用 `serviceAccountName`；NooBaa 搶 IP；OdhDashboardConfig 晚到。
   **這些註解本身就是版本紀錄**——改壞了可以回頭看「當初為什麼不照抄」。
6. **版本相容的分支寫法**：同一份檔案同時處理 3.4 / 3.5（`aigateway.modelsAsAService` vs `kserve.modelsAsService`、`ogx` vs `llamastackoperator`、`MaasTenantConfig` vs `Tenant`、3.4.4 前必須省略 `organization_id` / `cost_center`），並明寫「不可混用」。
7. **「刻意省略」是決策不是遺漏**：DSCI 的 `metrics/traces`、PVC 的 `storageClassName`、MLflow 的 `serviceAccountName`、Gateway 的 `opendatahub.io/managed: "false"`。
8. **資源名稱是硬限制，不是參數**：`maas-db-config`（且要兩個 ns）、`redis-config` 的 key `URL`、Loki Secret 的 `access_key_id` 系列、Registry ns 必須等於 DSC `registriesNamespace`、MinIO bucket 必須等於 `bucketnames`。
   這些是「改了不報錯、但功能靜默失效」的類型。
9. **demo 定位被誠實標記**：`replicas: 1`、`size: 1x.demo`、`minioadmin/minioadmin`、sqlite backend、`P@ssw0rd` 級密碼，每處都配一句「僅供 demo，生產請改」。
10. **後期加入「防誤判」設計**：自動重建 Gateway（比對 memory）、Step 8 鏈路判讀表、`mc ls` 當稽核證據、`DBSIZE` 驗證計數存活、`pg_isready`。
    共同動機：**「狀態全綠但功能沒通」吃過太多次虧**。

---

## 4. Phase 7 observability 會話紀錄（2026-10-26）


### 4.1 這次會話到底在解什麼問題

表面上是「把 observability 裝起來」，實際卡點是三個**判定與可重跑**問題：

1. **重跑會重建資源** → 運維不敢重跑。需要：已存在就跳過或 update（輸出 `unchanged`），Job 例外（spec 不可變）。
2. **暫時性失敗被誤判為失敗** → Loki 元件啟動慢，第一次查詢必然撲空。需要：輪詢重試（`wait_until`）。
3. **驗證表把兩種不同病因混成一格** → 「DSCI 有開但 Dashboard 沒資料源」與「DSCI 級聯沒收斂」被寫在同一條原因裡，
   排查時無法分辨是「沒填 metrics」還是「operator 缺失」。

第 3 點是本輪唯一實質的**文件缺陷**，已修；前兩點是腳本層行為，已具備。

### 4.2 已完成的變更

#### 4.2.1 `platform-config/observability/README.md`（驗證章節）

把 Step 8 驗證彙總表中「`DSCI phase`」這一列改成可操作的雙分支診斷：

| 欄位 | 通過標準 | 不通過的原因 |
|------|----------|--------------|
| `DSCI monitoring` | `phase=Ready metrics=5Gi`（有開 `--with-dsci-monitoring`） | `metrics=未設定` → Dashboard 無資料源；`phase` 非 Ready → 級聯未收斂／operator 缺失 |

**為什麼要拆**：DSCI 即使完全沒設 `spec.monitoring.metrics`，`status.phase` 依然是 `Ready`。
只看 phase 會得到「綠燈但沒有資料源」的假陽性；真正的判據是 `spec.monitoring.metrics.storage.size` 有沒有值。

#### 4.2.2 `scripts/install_observe.sh`（行為確認，非重寫）

腳本已具備下列性質，本輪逐段核對後確認無需改動：

| 性質 | 實作位置 / 機制 |
|------|----------------|
| 冪等（不重建） | PVC / Deployment / Service / Secret / LokiStack 一律 `oc apply` 更新，重跑輸出 `unchanged` |
| 所有權保護 | `guard_managed`：資源若帶其他 `managed-by` 標籤 → 直接 `die`，不覆蓋別人的資源；無標籤則補上本專案標籤 |
| Job 例外處理 | bucket Job（`minio-create-bucket` / `loki-create-bucket`）每輪先刪再建（Job spec 不可變更，且完成後不會再跑） |
| 暫時性失敗重試 | `wait_until <描述> <逾時> <cmd>`：以 `$SECONDS` 計時、每 15 秒回報進度；LokiStack 420s、DSCI cascade 600s、MinIO 300s、bucket Job 300s |
| 只讀查詢重試 | 唯讀 API 查詢有獨立重試包裝（避免 API server 抖動造成假失敗） |
| Step 8 輸出格式 | `printf '%-34s %s\n' "DSCI monitoring" "phase=${dsci_phase} metrics=${dsci_metrics:-未設定}"` |

腳本階段（`--upto N` 可只跑到第 N 階段）：

```
0 前置檢查（含 MinIO 來源判定） → 1 MinIO → 2 bucket Job + S3 Secret → 3 LokiStack（等 Ready）
→ 4 --with-dsci-monitoring（DSCI 級聯）
→ 5 --with-telemetry（tenant telemetry → 指標帶 model/subscription 標籤）
→ 6 --with-usage-logging（MaaS Config usageLogging → 日誌才會進 Loki）
→ 7 --with-limitador-redis（Redis + patch Limitador）
→ 8 驗證彙總
```

#### 4.2.3 一致性核對（本輪做的靜態檢查）

- README 驗證表的 14 列，逐列對應 Step 8 的 `printf`，**沒有「文件寫了但腳本不印」的列**。
- `bash -n scripts/install_observe.sh` → 通過。
- MinIO 來源雙模式（`shared` / `dedicated`）的欄位名稱差異（`PVC minio-volume` vs `PVC minio-data`、
  `bucket Job（minio-dev）` vs `bucket Job（succeeded/failed）`）已在 README 以 `/` 併寫涵蓋。

### 4.3 關鍵設計決策（本輪確認的口徑）

| # | 決策 | 理由 |
|---|------|------|
| 1 | Operator **不進**交付清單（`oc apply -k` 只給 operand） | operator 由平台手動管理；沒裝 loki-operator 時 `01-usage-logging` 必失敗是**刻意設計**，不是清單壞了 |
| 2 | MinIO 預設 `auto` → 偵測到 `minio-dev` 就沿用（shared） | 不重複養第二套 S3；代價是耦合（刪 `minio-dev` 會讓 LokiStack 立即失去後端）。要解耦用 `--minio-source dedicated` |
| 3 | LokiStack 用 `.tmpl` + 叢集預設 SC 渲染 | `spec.storageClassName` 是 CRD 必填（實測 loki-operator 6.6 省略會被 API server 拒絕）；硬寫 `gp3-csi` 換叢集就壞 |
| 4 | `02-telemetry/` 只作參考檔，**不 apply** | 由 `maas-controller` reconcile 產生；手動 apply 會與 operator 互搶 |
| 5 | `limitador-patch.yaml` 不進 kustomization，改用 merge patch | Limitador CR 屬 operator 管理，整份 `oc apply` 會覆蓋 operator 維護的欄位 |
| 6 | `03-limitador-redis` 的 Secret 必須在 `kuadrant-system` | Limitador 只讀同 namespace 的 Secret，key 固定 `URL` |
| 7 | 驗證要看「鏈路」，不只看「資源存在」 | LokiStack `Ready=True` 不代表有資料；缺 `usageLogging` 時 Loki 永遠是空的 |

### 4.4 待辦：A → B → C →（可選）D →（可選）E

> 前提：`oc` 在**連得到叢集的終端**執行（本工作區所在的開發機若無 `oc`/kubeconfig，只能做靜態檢查）。

#### A. 安裝（冪等，可重跑）

```bash
bash scripts/install_observe.sh --with-dsci-monitoring --with-telemetry --with-usage-logging
```

- 想先看會做什麼：`--dry-run`；只想先確保後端：加 `--upto 3`。
- 重跑預期：Step 1 `等待 2 秒`、Step 3 `unchanged`、Ready 約 `3 秒`；**bucket Job 會重建一次**（正常）。

#### B. 驗證（Step 8 驗證彙總，全綠才算完成）

必須確認的關鍵三列：

| 列 | 目標值 |
|----|--------|
| `DSCI monitoring` | `phase=Ready metrics=5Gi`（`metrics=未設定` = Dashboard 沒資料源） |
| `usageLogging` | `true` |
| `EnvoyFilter / OTel Collector` | `Exists / Exists` |

另外：`LokiStack usage` 為 `Ready=True`、`Loki Pods（instance=usage）` ≥ 4、`Secret minio-secret` = `Exists`。

#### C. 發一次模型請求（走 MaaS Gateway）

```bash
MODEL_URL="$(oc get llminferenceservice <model> -n <ns> -o jsonpath='{.status.url}')"
# status.url 可能是 http:// —— 對外只有 HTTPS 可用（HTTP 會 302 轉址，curl 不帶 -L 會「沒有輸出」）
curl -sk --url "${MODEL_URL/http:\/\//https:\/\/}/v1/chat/completions" \
  -H "Authorization: Bearer $MAAS_API_KEY" -H "Content-Type: application/json" \
  -d '{"model":"<model id>","messages":[{"role":"user","content":"ping"}],"max_tokens":8}'
```

驗證資料落地請用 §D 的 ④（查 Loki API），**不要用 `grep push`**——見該節警告。

#### D.（可選）鏈路自查：後端 Ready ≠ 有資料

```bash
# ① 開關
oc get configs.maas.opendatahub.io default -o jsonpath='{.spec.usageLogging}{"\n"}'   # 需 true
# ② 產生端（Gateway 是否被要求產 OTLP 訪問日誌）
oc get envoyfilter maas-model-access-logs -n openshift-ingress
# ③ 收集端（Pod 有 2 個容器，必須指定 -c otc-container）
oc get opentelemetrycollector usage-logs -n redhat-ods-monitoring
oc logs -n redhat-ods-monitoring deploy/usage-logs-collector -c otc-container --tail=30 | grep -iE 'error|refused|403'
# ④ 寫入端：看 collector 計數器（最直接）
oc run probe-metrics -n redhat-ods-monitoring --rm -i --restart=Never \
  --image=curlimages/curl -- \
  sh -c "curl -s http://usage-logs-collector-monitoring:8888/metrics \
    | grep -E 'receiver_accepted_log_records|exporter_sent_log_records|send_failed_log_records'"
```

判讀：① `false`/空 → 開關沒開；① true 但 ② 缺 → operator 未 reconcile；
②③ 都在但 ④ 的 `accepted` 為 0 → 沒流量進 collector；`accepted>0` 但 `sent=0` → exporter 送不出去；
`sent>0` 但儀表板空 → 查 Perses `usage-logs`（與資料落地無關）。

**實測基線（2026-10-28，發 1 次請求）**

```
otelcol_receiver_accepted_log_records{receiver="otlp",transport="grpc"} 1
otelcol_exporter_sent_log_records{exporter="otlp_http/loki",server_address="usage-gateway-http.redhat-ods-monitoring.svc",server_port="8080",url_path="/api/logs/v1/application/otlp/v1/logs"} 1
```

**重建驗證（同日，uninstall → install → 再發 3 次請求）**

- 計數器 `1 → 3`（+2），而三次請求的回應為 `500 200 200`
- 結論一：模型完全刪除再重建後，**觀測鏈路仍自動生效**（EnvoyFilter 未被 operator 移除，gateway 正常 reload）
- 結論二：**只有成功的推理請求才會產生用量日誌**（那個 500 沒有計數）→
  `accepted` / `sent` 的期望值 = **成功請求數**，不是「發出請求數」。判讀時別直接跟 curl 次數比

**由此確認的三個事實（先前都猜錯過）**

| 項目 | 實際值 |
|---|---|
| 租戶（tenant） | **`application`**（`usage` 是 LokiStack 的**資源名**，不是租戶） |
| 內部 endpoint | `usage-gateway-http:8080`、`usage-querier-http:3100`，且**只講 HTTPS**（curl 要 `https://` + `-k`） |
| Service 命名 | 沒有 `usage-gateway`；collector metrics 在 `usage-logs-collector-monitoring:8888` |

> ⚠️ **不要用 `grep push` 判斷有沒有資料**：Loki 在預設 `info` 等級下不記錄每次 push，
> log 沒有 `push` 字樣**不代表沒有資料**。可靠驗證只有兩種：④ 的計數器，或用下列查詢：
>
> ```bash
> oc run probe-loki -n redhat-ods-monitoring --rm -i --restart=Never \
>   --image=curlimages/curl -- \
>   sh -c "curl -sk https://usage-querier-http:3100/loki/api/v1/labels \
>     -H 'X-Scope-OrgID: application'; echo"
> ```
>
> 另：Loki Pod 有 `loki` + `kube-rbac-proxy` 兩個容器，`oc logs -l ...` 必須加 `-c`，
> 否則會報「container name must be specified」。實際 label：
> `app.kubernetes.io/instance=usage` + `app.kubernetes.io/component=distributor|ingester|...`。

#### E.（可選）指標維度與端到端

```bash
# tenant 層級的「使用者維度」metrics（會增加基數，預設不開）
oc patch maastenantconfig default-tenant -n models-as-a-service --type=merge \
  -p '{"spec":{"telemetry":{"metrics":{"captureUser":true}}}}'

# 端到端：控制台 Observe & monitor → Dashboard（admin / 使用者版）應有資料源與用量圖
oc get persesdashboard -n redhat-ods-monitoring | grep usage-logs
```

> 指標（metrics）走 `--with-telemetry`，逐筆日誌（logs）走 `--with-usage-logging`，是**兩條不同的資料流**，要分開確認。

### 4.5 已知風險與坑（照順序看）

1. **shared 模式的耦合**：`bash scripts/cleanup.sh minio` 或刪 `minio-dev` → LokiStack 立刻失去後端，已收集日誌一併消失。
2. **Secret key 名稱不可照抄 AWS SDK**：Loki operator `credentialMode: static` 讀 `access_key_id` / `access_key_secret` /
   `bucketnames` / `endpoint` / `region`，與 `module/00-minio` 的 `minio-info` 格式不同（shared 模式由腳本轉換）。
3. **endpoint 必須用完整 `.svc` 名稱**：`http://minio-svc.minio-dev.svc:9000`，否則跨 namespace 的 Loki Pod 解析不到。
4. **bucket 必須先存在**：否則 LokiStack 卡 `Pending`（`MissingObjectStorageSecret` / `InvalidObjectStorageSecret`）。
5. **`size: 1x.demo` 僅供 demo**：單節點、無 HA；生產改 `1x.small` 以上並確認 PVC 容量與 SC。
6. **`otlp.streamLabels` 決定用量能否聚合**：少了 `model` / `subscription` 就「有 Loki 但沒法按模型統計」。
7. **不需要 Cluster Logging Operator**：`tenants.mode: openshift-logging` 由 loki-operator 依 namespace 推導，
   認證走 LokiStack gateway 的 `TokenReview` + `SubjectAccessReview`；不要預先加 namespace 標籤／自建 RBAC。
8. **`cleanup.sh` 不含 observability**：卸載需手動 `LokiStack → MinIO/Secret →（選配）Redis/redis-config →（必要時）operator`。
9. **Step 4 的 DSCI 不覆蓋既有值**：若 `spec.monitoring.metrics` 已有值，腳本只提示不覆蓋；要重設須先手動清空。
10. **RHOAI 內建 monitoring/tracing 預設沒開**：`maas/02-rhoai/dscinitialization.yaml` 刻意省略
    `spec.monitoring.metrics/traces`（會觸發 MonitoringStack / ThanosQuerier / Perses / tracing 級聯，需 COO / tempo / otel 先就緒）。

### 4.6 一句話總結

**文件判定已拆成「metrics 未設定」與「phase 未 Ready」兩種病因，腳本冪等與重試機制已就位；
A → B → 發請求 → D 已於 2026-10-28 在叢集上跑通（`accepted=1 / sent=1`，streamLabels 齊備），
資料確實落地 Loki 且可依 model / subscription 聚合。唯一未打通的是「查詢入口」（Loki API / Perses），
屬展示層問題，不影響資料完整性。**

## 5. 歷史狀態快照（2026-11-06）

| 項目 | 狀態 | 備註 |
|------|------|------|
| 模型註冊（`models/` + `install_model.sh` + `uninstall_model.sh`） | ✅ **完成（2026-10-28）** | simulated 模式端到端：安裝 8 階段 → 就緒 17s → 呼叫 200 → 回收乾淨 → 重建再通。設定檔 schema 見 `models/_schema.md` |
| **external 模式（外部模型註冊）** | ✅ **完成（2026-10-28，2026-11-04 復測）** | 上游 `llama-32-fp8`（ai501 沙箱）：`ExternalProvider`/`ExternalModel`/`MaaSModelRef` 全 Ready → 經 MaaS 呼叫 **200**（11/04 復測 `server: uvicorn`，鏈路全通）。路徑為 `/<ns>/<alias>`（`publishers/` 形式會 403）；Secret 需 `inference.llm-d.ai/ipp-managed` label。**復測新增兩個陷阱**：① `ExternalProvider` 被刪後 `ExternalModel` 仍 Ready（狀態不聯動）；② 偶發 500 是 gateway local reply 暫態、非程式問題。詳見 `maas-api.md` §6.4④⑤ |
| internal 模式（vLLM + GPU） | 未驗證 | 本叢集無 GPU；設定檔與渲染已就緒（`models/internal/qwen25-7b.yaml`） |
| MaaS API key 自動化（`maas-key.sh`） | ✅ **完成** | `list` / `create` / `revoke` 全部實測；API 表面見 [`maas-api.md`](../maas-api.md)。唯一未解：自訂到期時間的欄位名（一律套 90 天上限） |
| Phase 6 治理負向驗證（授權 / 限流） | ✅ **完成** | 無 key → 401；20 次連發第 13 次起 → 429（`100 tokens/min` 生效）。詳見 `maas-api.md` §11 |
| Phase 7 端到端驗證（A → B → 發請求 → D → E） | ✅ **完成（2026-10-28，2026-11-04 復測）** | 實測基線：`receiver_accepted_log_records=1`、`exporter_sent_log_records=1`（對應 1 次模型請求）；`streamLabels` 含 `model` / `subscription` / `response_type` / `kubernetes_namespace_name` → 用量可按模型與訂閱聚合。**11/04 復測 `accepted=3 / sent=3 / send_failed=0`**，外部模型請求也照常落地，證明「算力在別處、用量由本叢集治理」 |
| observability 卸載流程 | ✅ **完成（2026-10-28，2026-11-04 實測）** | `cleanup.sh observe`：先還原 4 個 patch（DSCI / Config.usageLogging / tenant telemetry / Limitador redis）再刪 LokiStack / bucket Job / MinIO / Redis。patch 原值記錄在 ConfigMap `patch-module-state`（`<kind>\|<orig>\|<owners>` refcount），新增 `scripts/lib/patch-state.sh`。**11/04 叢集實測通過**：`usageLogging` 還原為 `false`、`telemetry.enabled` 還原為原值 `false`、`Limitador` 回到記憶體計數、`patch-module-state` 全空後被 `ps_state_gc` 刪除（`NotFound`）——「記錄原值 → 逐項還原 → 空即刪」閉環走通 |
| 查詢端（Loki API / Perses 儀表板） | ✅ **完成（2026-10-28）** | 「Perses=0」是誤判（實際 11 個儀表板，含 2 個 `maas-usage-logs`），原因是 `oc get … 2>/dev/null \| grep -c` 把查詢失敗算成 0。查詢端經 Perses datasource 反查確認：`https://usage-logs-tenancy-proxy:8443` + 使用者 token + **必須帶 `start`/`end`**，`query_range` 實測 200（3601 bytes）；`/loki/api/v1/labels` 被白名單擋（403，非權限問題） |
| 用量日誌的維度 | ✅ 已確認 | log stream 含 `model` / `subscription` / `user_id` / `key_id` / `response_code` / `response_type` / **`tokens_prompt` / `tokens_completion` / `tokens_total`** / `groups` → 計費級資料。注意 429 的請求也會留 log 但 tokens=0，對帳需用 `response_code` 過濾 |
| `pipeline/`（Tekton Task / Pipeline / PipelineRun） | ✅ **Phase 1 全鏈路完成（2026-11-06：M0/M1/M2/M3#8/S2）** | `00-infra/` 基建；`10-phase1-sandbox/` 最小閉環（36s、推理成功）；`20-phase1-scan/` GATE1（Trivy + waiver 例外 + `scan-status` 防假通過，報告落 S3）；`30-phase2-approval/` 人工門禁（ConfigMap / 外部審批 API 雙後端、fail-closed、plan-id 綁定）；`40-phase1-full/` 整合（掃描 → 人工門禁 → 部署 → `finally` run 級審計包 `runs/<model>/<run-id>/`，批准/拒絕/例外過期三種結局實測通過）。**未開始**：Phase 2 staging（規劃見 `docs/design/phase2-staging.md`）、Phase 3 MaaS。七個實測坑（Kubeflow 短名 / SA 用 taskRunTemplate / namespace cluster-scoped / emptyDir 不跨 TaskRun / finally 引用未執行 Task 的 result 會被跳過 / PVC 1Gi 導致 Trivy ENOSPC 且假通過 / ConfigMap 審批跨 run 殘留）記錄於 `pipeline/README.md` |
| `app/`（審批 UI + API 契約） | 未開始 | ADR D4 已定案 |
| `gitops/`（ArgoCD Application / overlay） | 未開始 | ADR D1 提到保留集成可能性 |
| `docs/`（架構、Gate、模型來源抽象等設計文檔） | 部分 | 現有：本檔、`maas-api.md`、`verification.md`、`external-model-usage-logging-runbook.md`（external + usage logging 端到端復現含 cleanup 驗證）、`models/_schema.md`；根 README 的導覽仍是願景 |

## 6. 交接/搬遷備註

- **本專案 git 狀態**：遠端 `origin` 指向 `github.com/molasun/ai_model_governance_flow`（`main`），但本機
  **只有 1 個 commit（`first commit`，僅根 `README.md`）**；`scripts/`、`platform-config/`、`rhoai-maas-guide/`
  及其餘檔案全部 **untracked**。
  搬遷必須**整包複製資料夾**，不能只靠 `git clone`，否則腳本與 yaml 全丟。
- **對話紀錄不落地**：本機只有 `globalStorage\...\genie-history\<工作區路徑 base64>\current.json`（存 `conversationId`）
  與 `todos\<id>.json`，沒有完整 transcript；正文在雲端、綁帳號。跨機請用 `History → EXPORT` 匯出 `.md`。
- **路徑敏感性**：工作區↔會話的索引以本地路徑為 key，新機路徑不同時歷史不會自動回到專案側欄，需在 History 手動找。
- **環境需求**：`oc` 必須在連得到叢集的機器上（開發機若無 `oc` / kubeconfig 只能做靜態檢查，如 `bash -n`）。
- 本設計文檔群是全專案知識底稿；原始 `project-history.md` 已拆分，入口見 [`README.md`](README.md)。

## 7. 2026-11-11 審計包與 Phase 2 開工

> 歷史紀錄。Phase 2 後來已於 2026-11-19 完成，現行契約見
> [`phase2-staging.md`](phase2-staging.md) §10.3；本節保留當時的判讀與決策。

### 7.1 `upload-run-bundle` 六個缺口

根因不是產物沒寫入，而是 **Task Results 傳遞與索引欄位不足**；Task/Pipeline DAG 沒有改。

| 缺口 | 修法 |
|---|---|
| 索引沒有 `pass` / `threshold` | 從 `test` 物件分層取值，單項優先 |
| 缺 `mean_itl_ms` | 從 `benchmark.json` 取，並加 `bench-itl-ms` 後備 |
| eval run 的 `approval.plan_id` 被塞成 run-id | 只有 `stage=phase1` 寫 `plan_id`，其餘 `n/a` + `applicable:false` |
| 空值寫法混用 `unknown` / `none` / `""` | 一律 `null` |
| `files` 是「打算傳」而非「實際成功」 | 上傳後回填；新增 `files_failed` |
| 沒有指回原始 job JSON | 新增 `raw_job_uri` |

驗證以 `gqc6w` 為新格式基準、`ktt9f` 保留為修復前證據；`benchmark.json`、`bundle.json`、
`evalhub-job.json` 的 `job_id` 與四個指標逐字符一致，`threshold` 取到單項的 `10` 而非頂層 `0.5`。

### 7.2 兩個數據事實

1. **TTFT 不可重現**：同模型同參數曾從 `98.72ms` 變 `65.02ms`（−34%），而 tps（±0.4%）、
   itl（±2%）幾乎不動。單次 TTFT 不能當 SLA，要看多次中位數。
2. **score 有兩種精度**：`score=127.73585` 是 EvalHub 截到 5 位；原始
   `output_tokens_per_second=127.73585101089367` 是同一個量。嚴格字串比較會產生假差異。

### 7.3 已知誤區

| 誤區 | 事實 |
|---|---|
| `oc apply` 後直接看舊 log | apply 只更新定義，不產生新執行；要看新 PipelineRun |
| 用 jsonpath `{.items[-1:].metadata.name}` 取最新 Pod | kubectl jsonpath 不支援負索引，會指到舊 Pod |
| 只 apply Task | Pipeline 會傳 `bench-itl-ms`，Task/Pipeline 必須成對更新 |
| 直接 `oc delete pvc` | 先確認沒有 Pod 掛載，否則 run 中途失敗 |
| repo YAML 是 CRLF | 叢集會正規化；本機 awk/sed 抽 `script:` 時要 strip `\r` |

### 7.4 Phase 2 的契約校正與決策

當時 Phase 2 還沒完成，原規劃 A → B → D，C 已完成但契約與文件不一致：

| 項目 | 原始規劃 | 實際 |
|---|---|---|
| S3 路徑 | `benchmark/<model>/<run>/` | `benchmarks/<model>/<run>/` |
| 指標 | `p99-latency`、`throughput` | `output_tokens_per_second`、`requests_per_second`、`mean_ttft_ms`、`mean_itl_ms` |
| 判定 | 未達門檻 fail，可 waiver | 預設非阻斷；`pass`/`threshold` 寫進 bundle 當證據 |

保留的決策：

- benchmark 暫不升級成 Gate，避免模擬器數字決定成敗；等真模型數字有意義再開 `benchmark-required=true`。
- staging 模型保留，`run-teardown=false`。
- 切片 B 只允許 `ai-` 前綴 namespace，subjects 白名單；驗證要用被授權者身分實測。
- 切片 D 以 `model-name + run-id` 冪等；Registry 不可用時先寫 S3 `registry/` 影子條目。
- TTFT 不作為 SLA 門檻；多次 run 的離散度留給後續需求。

後續 A/B/C/D 已全部驗證通過，實作與判據見
[`phase2-staging.md`](phase2-staging.md) §10.3 與
[`pipeline/50-phase2-staging/VERIFICATION.md`](../../pipeline/50-phase2-staging/VERIFICATION.md)。

---

## 附錄：資料來源

| 來源 | 內容 |
|------|------|
| `README.md` | 專案定位、ADR D1–D5、Pipeline 藍圖 |
| `platform-config/README.md` | 模組順序、gateway 兩個關鍵坑、maas 歸屬治理、冪等保護 |
| `platform-config/observability/README.md` | Phase 7 全量決策、MinIO 來源模式、鏈路判讀表、與 guide 的差異 |
| `scripts/README.md` | 腳本慣例、Step 0 診斷、cleanup 還原機制、Authorino CRD 必填細節 |
| YAML / TMPL 檔頭註解 | 每個「為什麼這樣寫」的第一手說明（含實測錯誤訊息） |
| `rhoai-maas-guide/` | 上游指南：階段順序、Secret/patch 不入整批 kustomize、baremetal 才需 MetalLB |
| 舊機會話整理（`project-history.md` / `session-log.md`） | 決策脈絡與 Phase 7 observability 會話結論（已併入本檔） |
| [`docs/maas-api.md`](../maas-api.md) | MaaS API 實測表面：端點、請求／回應 schema、錯誤碼、Dashboard 表單對照、待驗證清單 |
