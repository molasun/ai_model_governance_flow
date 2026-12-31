# External 模型 + Usage Logging 端到端復現手冊

## 0. 前置

```bash
export API="--server https://api.<cluster>:6443 --token $(oc whoami -t)"
oc whoami          # 需叢集管理權限
```

前提：已完成平台底座（`install_metallb.sh` → `install_gateway.sh` → `install_maas.sh`），
並已開啟觀測性寫入端（`install_observe.sh --with-usage-logging`）。

---

## 1. 安裝 external 模型（dry-run 先驗 schema）

```bash
bash scripts/install_model.sh --file models/external/llama32-fp8.yaml \
  --policy models/policies/llama32-fp8.yaml --dry-run $API
```

判據：Step 1 印出 4 份清單、Step 1b 全 `[PASS]`（`oc apply --dry-run=server` 通過）。

### 1.1 external 模式的兩個硬性條件（正式安裝前先驗）

> 完整原因、錯誤訊息與 `Ready=True` 假象見 [`maas-api.md`](maas-api.md) §6.4①–②；
> 本節只保留安裝前要跑的檢查。

```bash
# ① 上游憑證 Secret 必須帶 ipp-managed label
oc get secret llama32-api-key -n external-models --show-labels
#   需見  inference.llm-d.ai/ipp-managed=true

# ② targetModel 必須等於上游 /v1/models 回報的 id
oc get externalmodel llama32-fp8 -n external-models \
  -o jsonpath='{.spec.externalProviderRefs[0].targetModel}{"\n"}'
#   需為 llama32-fp8（無連字號）
```

### 1.2 正式安裝

```bash
bash scripts/install_model.sh --file models/external/llama32-fp8.yaml \
  --policy models/policies/llama32-fp8.yaml $API
```

判據：Step 3（Provider + Model）、Step 4（MaaSModelRef）、Step 5（AuthPolicy + Subscription）、
Step 6（`ExternalModel` / `MaaSModelRef` Ready）。

---

## 2. 取得使用者 API key

```bash
bash scripts/maas-key.sh discover
bash scripts/maas-key.sh create --name ci-key --subscription llama32-fp8-free
# 將回應印出的 sk-oai-... 填入（只顯示一次）
export MAAS_API_KEY='sk-oai-...'
```

判據：`create` 回應 201 並印出 key（只顯示一次）；自行記下或立刻存入 Secret。

---

## 3. 呼叫驗證（401 → 200）

> external 路徑規則、`publishers/` 陷阱與 401/200 的 API 語義見
> [`maas-api.md`](maas-api.md) §6.1–§6.3；本節只保留端到端復現用的呼叫。

```bash
oc get maasmodelref llama32-fp8 -n external-models -o wide
#   取 ENDPOINT 欄位，形如 https://maas.apps.<cluster>/external-models/llama32-fp8
MODEL_URL="https://maas.apps.<cluster>/external-models/llama32-fp8"
```

```bash
# ① 無 key → 401
curl -sk -o /dev/null -w 'no_key=%{http_code}\n' \
  "$MODEL_URL/v1/chat/completions" \
  -H 'Content-Type: application/json' \
  -d '{"model":"llama32-fp8","messages":[{"role":"user","content":"ping"}],"max_tokens":8}'

# ② 有 key → 200（-D 看 header，確認 server: uvicorn 才是真的打到上游）
curl -sk -D - "$MODEL_URL/v1/chat/completions" \
  -H "Authorization: Bearer $MAAS_API_KEY" -H 'Content-Type: application/json' \
  -d '{"model":"llama32-fp8","messages":[{"role":"user","content":"ping"}],"max_tokens":8}' \
  -w '\nHTTP=%{http_code}\n'
```

判據：① `401`；② `HTTP/2 200` 且 header 有 `server: uvicorn`（上游 vLLM 真實響應）。

> **500 是暫態不是程式壞**：偶發 `HTTP 500 Internal Server Error`（空 body）通常是 gateway local reply，
> 見 `maas-api.md` §6.4⑤。先重試、確認 `oc get dsc default-dsc` 是 Ready，再下結論。

---

## 4. 觀測驗證（資料有沒有落地）

```bash
# 發一次請求後，看 OTel Collector 計數器（最直接，不依賴 log 內容）
P="probe-$RANDOM"
oc delete pod probe-metrics -n redhat-ods-monitoring --ignore-not-found 2>/dev/null
oc run "$P" -n redhat-ods-monitoring --rm -i --restart=Never --image=curlimages/curl -- \
  sh -c "curl -s http://usage-logs-collector-monitoring:8888/metrics \
    | grep -E 'receiver_accepted_log_records|exporter_sent_log_records|send_failed_log_records'"
```

判據：

```
otelcol_receiver_accepted_log_records{receiver="otlp",transport="grpc"} 3
otelcol_exporter_sent_log_records{exporter="otlp_http/loki",...} 3
```

- `accepted == sent` → 每筆日誌都成功寫入 Loki。
- `send_failed_log_records` 不存在（或為 0）→ 無失敗。
- 計數會隨每次成功請求 +1。

> ⚠️ 指標全名是 `otelcol_receiver_accepted_log_records`；只 `grep 'accepted_log_records'` 會對不上前綴而抓不到。

---

## 5. 治理負向驗證（可選）

> 403／429 的 API 語義與限流實測見 [`maas-api.md`](maas-api.md) §6.3、§10；
> 本節只列復現時要看的結果。

| 測試 | 期望 |
|---|---|
| 無 key | 401 |
| 用 A 訂閱的 key 呼叫 B 模型 | 403（訊息指名 model） |
| 連發 20 次 | 後段出現 429（`100 tokens/min` 生效） |

---

## 6. 回收（uninstall_model.sh）

```bash
bash scripts/uninstall_model.sh --file models/external/llama32-fp8.yaml --dry-run $API
bash scripts/uninstall_model.sh --file models/external/llama32-fp8.yaml $API

oc get maasmodelref,externalmodel,externalprovider -n external-models   # 應為空
```

判據：腳本末段 `模型 llama32-fp8 已完全回收（治理 → ModelRef → 模型本體）`。

> 陷阱（`maas-api.md` §6.4④）：`ExternalProvider` 刪掉後，`ExternalModel` 可能仍顯示 `Ready`
> （它只盯 HTTPRoute，不檢查 provider 引用），不要據此誤判「沒刪乾淨」。

---

## 7. 觀測性清理（cleanup.sh observe）驗證

這是最後一關：驗證 cleanup 能**還原對既有資源的 patch**，而非只刪新建資源。

### 7.1 清理前先記錄現值（對照用）

```bash
echo "before usageLogging = $(oc get configs.maas.opendatahub.io default -o jsonpath='{.spec.usageLogging}')"
echo "before telemetry   = $(oc get maastenantconfig -A -o jsonpath='{.items[0].spec.telemetry.enabled}')"
echo "before redis       = $(oc get limitador limitador -n kuadrant-system -o jsonpath='{.spec.storage.redis.configSecretRef.name}')"
echo "before dsci.metrics= $(oc get dsci -o jsonpath='{.items[0].spec.monitoring.metrics.storage.size}')"
```

### 7.2 執行清理

```bash
# 先 dry-run 看會動到什麼（零風險）
bash scripts/cleanup.sh observe --dry-run $API

# 正式清理
bash scripts/cleanup.sh observe $API
```

判據：末段輸出 `[PASS] cleanup 完成：observe 已清乾淨並通過驗證`，且 `FAILED=0`（無 `[FAIL]`）。

### 7.3 清理後還原驗證（關鍵）

```bash
# ① usageLogging 應回到 false（本叢集原本就是 false）
oc get configs.maas.opendatahub.io default -o jsonpath='{.spec.usageLogging}{"\n"}'
# ② tenant telemetry 應回到 false / 未設定
oc get maastenantconfig -A -o jsonpath='{.items[0].spec.telemetry.enabled}{"\n"}'
# ③ Limitador 應回到未設定 redis（記憶體計數）
oc get limitador limitador -n kuadrant-system -o jsonpath='{.spec.storage.redis.configSecretRef.name}{"\n"}'
# ④ DSCI monitoring 應回到未設定
oc get dsci -o jsonpath='{.items[0].spec.monitoring.metrics.storage.size}{"\n"}'
# ⑤ 歸屬記錄 ConfigMap 應已被 GC（全空即刪）
oc get configmap patch-module-state -n redhat-ods-applications
#   應 NotFound
```

判據：① 回到 `false`；②~④ 回到空（未設定）；⑤ ConfigMap 已刪（`ps_state_gc`）。

### 7.4 驗證資源已刪除

```bash
oc get lokistack,secret,namespace -n redhat-ods-monitoring
oc get namespace redis-limitador --ignore-not-found    # 應 NotFound
```

---

## 8. 常見問題速查

| 現象 | 真因 | 出處 |
|---|---|---|
| external chat 500、`ExternalProvider` 已刪但 `ExternalModel` 仍 Ready、`credentials not found`、上游 404 | external 模式陷阱 | [`maas-api.md`](maas-api.md) §6.4 |
| `grep accepted_log_records` 抓不到 | 前綴是 `otelcol_receiver_accepted_log_records` | §4 |
| `oc run probe-metrics` 報 AlreadyExists | 前次 `--rm` 未清，改用唯一名 | §4 |
