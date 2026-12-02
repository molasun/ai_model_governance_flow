# 驗證手冊

## 0. 前置

```bash
export API="--server https://api.<cluster>:6443 --token $(oc whoami -t)"
oc whoami          # 需有叢集管理權限
```

所有 install 腳本都走「**強制顯式認證**」：`--server` / `--token`（或 `OC_SERVER` / `OC_TOKEN`、TTY 互動），
登入到臨時 kubeconfig，不動既有 `oc` session。

---

## 1. L1 平台層

### 1.1 MetalLB

```bash
oc get metalballb -n metallb-system 2>/dev/null || oc get pods -n metallb-system
oc get ipaddresspool -n metallb-system
oc get l2advertisement -n metallb-system
```

| 判據 | 值 |
|---|---|
| `metallb-system` 的 Pod | `Running`（controller + speaker） |
| `IPAddressPool maas-pool` | 範圍與 node IP 不重疊 |
| **`serviceAllocation` 限定** | 池子只給 `openshift-ingress`，否則 NooBaa 會搶 IP（`AddressNotAssigned`） |

> **假陽性**：Pool 建好但 Gateway 卡 `AddressNotAssigned` —— 通常是池子沒設 `serviceAllocation`，
> 被 `openshift-storage` 的 NooBaa（s3/iam/sts 三個 service）在同一秒領走。

### 1.2 Gateway / Kuadrant

```bash
oc get gatewayclass openshift-default -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}{"\n"}'
oc get gateway maas-default-gateway -n openshift-ingress \
  -o jsonpath='{range .status.conditions[*]}{.type}={.status}{"\n"}{end}'
oc get kuadrant -n kuadrant-system -o jsonpath='{.items[0].status.conditions}{"\n"}'
oc get route maas-default-gateway-https -n openshift-ingress -o jsonpath='{.spec.host}{"\n"}'
```

| 判據 | 值 |
|---|---|
| GatewayClass | `Accepted=True` |
| Gateway | `Programmed=True`、有 `status.addresses` |
| Kuadrant CR | `Ready=True`（不是 `MissingDependency`） |
| Route | `Admitted=True`；`curl -sk https://maas.<domain>/` 不是 Router 的 503 |

**兩個必查的問題**（狀態全綠仍可能壞）：

```bash
# ① istio-proxy 記憶體必須 2Gi（1Gi 載不起 wasm-shim → 每個請求 503 wasm_fail_stream）
oc get configmap maas-gateway-options -n openshift-ingress -o jsonpath='{.data}'; echo
GW=$(oc get pods -n openshift-ingress -o name | grep maas-default-gateway | head -1)
oc exec -n openshift-ingress "$GW" -c istio-proxy -- \
  pilot-agent request GET config_dump 2>/dev/null | grep -c open_telemetry

# ② namespace 必須有 gateway-access 標籤，否則 HTTPRoute 掛不上
oc get ns <model-ns> --show-labels | grep gateway-access
```

### 1.3 MaaS 平台

```bash
oc get pods -n redhat-ods-applications -l app=postgres
oc get configs.maas.opendatahub.io default -o jsonpath='{.spec.usageLogging}{"\n"}'
curl -sk "https://maas.<domain>/maas-api/health" -H "Authorization: Bearer $(oc whoami -t)"; echo
```

| 判據 | 值 |
|---|---|
| PostgreSQL | `pg_isready` 通過（腳本 Step 驗證） |
| MaaS API | `GET /maas-api/health` → 200 |
| MaaS 開關 | `aigateway.modelsAsAService: Managed` 且 **`llamastackoperator: Removed`** |

> **問題**：`llamastackoperator` 保持 `Managed` 會讓 operator 拒絕 ogx 模組 → runlevel 32 整批中止，
> CRD 永不註冊、maas-api 不部署，但 `modelsAsAService` 仍顯示 `Managed`。

---

## 2. L2 治理資料面（optional `module/`）

```bash
oc get pods -n minio-dev            # 00-minio
oc get pods -n <registry-ns>        # 01-model-registry
oc get pods -n mlflow               # 02-mlflow
oc get pods -n evalhub              # 03-evalhub
```

| 判據 | 值 |
|---|---|
| 各模組 Pod | `Running`，`READY` 全綠 |
| Model Registry | Route 可達；`skipDBCreation: true` 避免重複建 DB |
| MLflow | `status.url` 非空；S3 憑證來自 `minio-info` 轉換 |

> **問題**：PVC 是 RWO，滾動更新會讓新 Pod 等舊 Pod 放卷而永久卡住 → 全部 `strategy: Recreate`。

---

## 3. L3 觀測性

> 完整安裝參數、Loki 查詢、stream labels、OTel 排查與元件細節見
> [`platform-config/observability/README.md`](../platform-config/observability/README.md) §驗證方式。
> 本節只保留一鍵入口、驗收判據與回收檢查。

### 3.1 一鍵驗證

```bash
bash scripts/install_observe.sh --with-dsci-monitoring --with-telemetry --with-usage-logging $API
```

Step 8 的驗證彙總表：

| 列名 | 通過判據 |
|---|---|
| `LokiStack usage` | `Ready=True size=1x.demo sc=<default SC>` |
| `Loki Pods（instance=usage）` | ≥ 4 |
| `Secret minio-secret` | `Exists`（5 個 key 齊備） |
| `DSCI monitoring` | `phase=Ready metrics=5Gi` |
| `usageLogging` | `true` |
| `EnvoyFilter / OTel Collector` | `Exists / Exists` |

> **問題**：DSCI 即使沒設 `spec.monitoring.metrics`，`status.phase` 仍是 `Ready`。
> 只看 phase 會得到「綠燈但 Dashboard 沒資料源」。真正的判據是 `metrics=5Gi`。

### 3.2 資料是否真的落地

```bash
oc run probe-metrics -n redhat-ods-monitoring --rm -i --restart=Never \
  --image=curlimages/curl -- \
  sh -c "curl -s http://usage-logs-collector-monitoring:8888/metrics \
    | grep -E 'receiver_accepted_log_records|exporter_sent_log_records|send_failed_log_records'"
```

判據：

- `accepted == sent` → 每筆日誌都成功寫入 Loki。
- `send_failed > 0` → 收到但送不出去，查 exporter endpoint／token。
- 只有成功的推理請求會計入；429／500 不算。

> Loki 查詢、stream labels、Perses 與 tenancy-proxy 的完整用法見 observability README §驗證方式。

### 3.3 回收與還原

```bash
bash scripts/cleanup.sh observe --dry-run $API     # 先看要還原/刪除什麼
bash scripts/cleanup.sh observe $API
```

| 檢查 | 判據 |
|---|---|
| 4 個 patch 還原 | `usageLogging`／tenant telemetry／Limitador redis／DSCI monitoring 回到原值 |
| `LokiStack usage` | NotFound；PVC 一併消失，日誌不可回復 |
| `redis-limitador` | Namespace NotFound |
| bucket Job／MinIO／`minio-secret` | 對應資源 NotFound；`minio-dev` 的 MinIO 不由本流程刪除 |
| `patch-module-state` | `data` 為空或 ConfigMap NotFound；查詢失敗不可當成「沒有記錄」 |

> `redhat-ods-monitoring` 由 RHOAI 建立，cleanup 會保留。

## 4. MaaS 模型註冊

### 4.1 渲染與 schema 驗證（零風險，不需要 token）

```bash
bash scripts/install_model.sh \
  --file models/simulated/opt-125m.yaml \
  --policy models/policies/opt-125m-sim.yaml \
  --dry-run $API
```

| 判據 | 說明 |
|---|---|
| Step 0 全 `[PASS]` | 設定檔語法、衍生名稱 ≤ 63、CRD 存在、Gateway 存在 |
| Step 1 印出 4 份清單 | Namespace / 模型 / MaaSModelRef / 治理 |
| **Step 1b 全 `[PASS]`** | `oc apply --dry-run=server` 通過 → 欄位名稱與結構正確 |

> **限制**：帶 namespace 的資源會先檢查 ns 是否存在，ns 未建立時該份清單會被**略過**（不是 FAIL）。
> 要完整驗證請先 `oc create ns <ns>`。

### 4.2 正式安裝

```bash
bash scripts/install_model.sh --file models/<mode>/<name>.yaml \
  --policy models/policies/<name>.yaml $API
```

| Step | 通過判據 |
|---|---|
| 2 Namespace | 已存在 → 只補標籤；新建 → 含 `gateway-access` |
| 3 模型本體 | `[PASS]`；external 會同時建 Provider + Model |
| 4 MaaSModelRef | `[PASS]` |
| 5 治理 | `MaaSAuthPolicy` + `MaaSSubscription` 存在 |
| 6 等待 | `LLMInferenceService` / `ExternalModel` / `MaaSModelRef` Ready |
| 7 用法 | 印出對外位址與 curl 範例 |

**external 模式的兩個硬性條件**（Step 0 會自動補 label，但不能幫你驗上游 id）：

```bash
oc get secret <secretName> -n <ns> --show-labels        # 需有 inference.llm-d.ai/ipp-managed=true
oc get externalmodel <name> -n <ns> \
  -o jsonpath='{.spec.externalProviderRefs[0].targetModel}{"\n"}'
```

`targetModel` 必須等於上游 `GET /v1/models` 回報的 `id`（**不是部署名稱**）。

### 4.3 呼叫驗證（401 → 200）

```bash
MODEL_URL="$(oc get llminferenceservice <name> -n <ns> -o jsonpath='{.status.url}')"
MODEL_URL="https://${MODEL_URL#http://}"      # status.url 可能是 http，對外只能 https

# ① 無 key → 401
curl -sk -o /dev/null -w 'no_key=%{http_code}\n' "$MODEL_URL/v1/chat/completions" \
  -H 'Content-Type: application/json' \
  -d '{"model":"<model id>","messages":[{"role":"user","content":"ping"}],"max_tokens":8}'

# ② 有 key → 200
curl -sk "$MODEL_URL/v1/chat/completions" \
  -H "Authorization: Bearer $MAAS_API_KEY" -H 'Content-Type: application/json' \
  -d '{"model":"<model id>","messages":[{"role":"user","content":"ping"}],"max_tokens":8}' \
  -w '\nHTTP=%{http_code}\n'
```

external 模式的對外位址**不是** `status.url`（那只有 internal/simulated 有），要查 HTTPRoute：

```bash
oc get httproute <name> -n <ns> \
  -o jsonpath='{range .spec.rules[*].matches[*]}{.path.value}{"\n"}{end}'
# → /external-models/<alias>      ← 用這個路徑
```

### 4.4 治理驗證（負向測試）

| 測試 | 指令 | 期望 |
|---|---|---|
| 無 key | 見 4.3 ① | **401** |
| 訂閱不含該模型 | 用 A 訂閱的 key 呼叫 B 模型 | **403**（訊息會指名 model） |
| 限流 | 連發 20 次 `max_tokens:16` | 後段出現 **429** |
| 撤銷後失效 | `maas-key.sh revoke --id …` 再呼叫 | `[未驗證]` 應為 401 |

限流實測（`100 tokens/min`）：

```
simulated（3 tokens/次）：200 ×12 → 429 ×8
external（43 tokens/次）：200 ×3  → 429 ×3
```

### 4.5 觀測驗證

呼叫成功後，3.2 的 `accepted` / `sent` 應 **+1**。

> 這是 external 模式最關鍵的一項：證明「外部模型的算力在別處，但用量仍由本集群治理」。

### 4.6 回收與重建

```bash
bash scripts/uninstall_model.sh --file models/<mode>/<name>.yaml --dry-run $API   # 先看要刪什麼
bash scripts/uninstall_model.sh --file models/<mode>/<name>.yaml $API

oc get maasmodelref,llminferenceservice -n <ns>                                    # 應為空
oc get maassubscription,maasauthpolicy -n models-as-a-service | grep <name>         # 應無輸出
```

重建後再跑一次 4.3，確認**全新環境同樣可用**（實測：simulated 就緒 17s）。

---

## 5. 假陽性總表（狀態全綠但功能沒通）

| 現象 | 真因 | 判據 |
|---|---|---|
| Gateway/Route/HTTPRoute 全綠，請求 503 `wasm_fail_stream` | `istio-proxy` 停在 1Gi，wasm-shim 載不到 | ConfigMap 2Gi + **重建 Gateway 本體**（重建 Pod 無效） |
| `https://maas.<domain>/` 回 Router 503 頁 | 缺 `maas-default-gateway-https` Route（passthrough） | `oc get route -n openshift-ingress` |
| DSCI `phase=Ready` 但 Dashboard 無資料源 | 沒設 `spec.monitoring.metrics` | 看 `metrics=5Gi`，不看 phase |
| `oc rollout status` 成功但 API 沒起來 | `replicas=0` 顯示 `0/0` 也回報 rolled out | 另驗 `status.readyReplicas >= 1` |
| `LokiStack Ready=True` 但查不到日誌 | 缺 `--with-usage-logging`（Gateway 沒送） | 看 collector 的 `accepted` 計數 |
| `ExternalModel Ready=True` 但 chat 500 | 憑證缺 `ipp-managed` label、或 `targetModel` 與上游 id 不符 | 必須實際發一次 chat |
| `status.url` 是 `http://`，curl 無輸出 | Router 302 轉 https，`curl -s` 吞掉 | 加 `-sS`、或自行改 `https://` |
| `httproute -o jsonpath='{.spec.hostnames[0]}'` 取到空 | KServe 產生的 HTTPRoute 不設 hostnames（繼承 Gateway） | 讀 `status.url` 或 Gateway Route host |

---

## 6. 速查工具

```bash
# 平台
oc get gateway maas-default-gateway -n openshift-ingress
curl -sk https://maas.<domain>/maas-api/health -H "Authorization: Bearer $(oc whoami -t)"

# 觀測（資料有沒有落地）
oc run probe-metrics -n redhat-ods-monitoring --rm -i --restart=Never \
  --image=curlimages/curl -- sh -c \
  "curl -s http://usage-logs-collector-monitoring:8888/metrics | grep -E 'accepted_log_records|sent_log_records'"

# 模型
bash scripts/install_model.sh --file models/simulated/opt-125m.yaml --dry-run $API
bash scripts/maas-key.sh discover
bash scripts/maas-key.sh create --name t --subscription opt-125m-sim-free --env-file .env.local

# 治理
curl -sk -o /dev/null -w '%{http_code}\n' "$MODEL_URL/v1/chat/completions" ...   # 401
curl -sk -w '\n%{http_code}\n' "$MODEL_URL/v1/chat/completions" -H "Authorization: Bearer $MAAS_API_KEY" ...  # 200
```

> **Pipeline / GATE1 與 waiver 例外**不在本手冊重複。
> 完整步驟（含例外過期、欄位缺一無效、回到嚴格路徑三個驗證）見
> [`pipeline/20-phase1-scan/README.md`](../pipeline/20-phase1-scan/README.md) Step 5。
