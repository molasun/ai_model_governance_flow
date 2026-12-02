# MaaS API

## 1. 端點與認證

### 1.1 Base URL

```
https://maas.<CLUSTER_DOMAIN>/maas-api
```

- `<CLUSTER_DOMAIN>` 例：`apps.cluster-xcjsv.dyn.redhatworkshops.io`
- Gateway 會**剝除 `/maas-api` 前綴**再轉給後端 → 後端看到的 path 是 `/v1/...`、`/health`
- `maas-api-route` 是 **HTTPRoute**（Gateway API），不是 OpenShift `Route`；不要用 `oc get route` 找它

取得 base 的可靠方式：

```bash
oc get route maas-default-gateway-https -n openshift-ingress -o jsonpath='{.spec.host}'
# → maas.apps.cluster-xcjsv.dyn.redhatworkshops.io  （搭配 /maas-api 使用）
```

### 1.2 認證

| 用途 | 憑證 | 取得方式 |
|---|---|---|
| **管理端點**（本文件 §2–§5） | OpenShift/OIDC token | `oc whoami -t` |
| **模型呼叫**（§6） | MaaS API key `sk-oai-…` | `POST /v1/api-keys`（本文件 §4） |

`maas-api` 的存取日誌顯示，Gateway 會從 OIDC token 注入 `X-MaaS-Username` / `X-MaaS-Group`，
並帶上 `tenant_name=models-as-a-service`。實測 Dashboard 的操作全部以這條路徑完成。

> ⚠️ 兩個 token 不可混用：
> - **管理 token**（`oc whoami -t`，OIDC，≈50 字元）→ 呼叫 `maas-api`
> - **MaaS API key**（`sk-oai-…`，67 字元）→ 呼叫模型（`/v1/chat/completions`）
> - **上游 provider token**（模式 3 外部模型的 `api-key` Secret）→ MaaS 呼叫外部服務時使用，
>   由外部服務擁有者核發，與上面兩者無關

---

## 2. 端點總表

| Method | Path | 狀態 | 用途 | 驗證 |
|---|---|---|---|---|
| GET | `/maas-api/health` | 200 | 健康檢查 | [實測] |
| GET | `/maas-api/v1/subscriptions` | 200 | 列出訂閱（含可存取的模型與限流） | [實測] |
| POST | `/maas-api/v1/api-keys/search` | 200 | 查詢 API key（body `{}` 即可） | [實測] |
| POST | `/maas-api/v1/api-keys` | 201 | 建立 API key | [實測] |
| DELETE | `/maas-api/v1/api-keys/{id}` | 200 | 撤銷 API key（回傳 `status: revoked`） | [實測] |

---

## 3. `GET /v1/subscriptions`

**回應**（實測原文）：

```json
[
  {
    "subscription_id_header": "opt-125m-sim-free",
    "subscription_description": "",
    "display_name": "opt-125m-sim free tier",
    "priority": 10,
    "model_refs": [
      {
        "name": "opt-125m-sim",
        "model_name": "publishers/llm/models/facebook/opt-125m",
        "display_name": "Facebook OPT 125M (Simulated)",
        "description": "CPU-only simulator for testing MaaS without a real LLM",
        "source": "internal",
        "token_rate_limits": [ { "limit": 100, "window": "1m" } ]
      }
    ]
  }
]
```

欄位對照到本專案的 CRD：

| API 欄位 | 來源 CRD | 說明 |
|---|---|---|
| `subscription_id_header` | `MaaSSubscription/<name>-<tier>` 的 `metadata.name` | **建立 key 時 `subscription` 要填這個值** |
| `display_name` | `openshift.io/display-name` annotation | Dashboard 顯示用 |
| `priority` | `spec.priority` | 本專案固定 10 |
| `model_refs[].name` | `MaaSModelRef/<name>` | 治理用的模型名 |
| `model_refs[].model_name` | `LLMInferenceService.status.addresses[].models[]` | `publishers/<ns>/models/<model-id>` 形式 |
| `model_refs[].source` | — | `internal` / `external`（對應本專案的三種模式） |
| `model_refs[].token_rate_limits` | `spec.modelRefs[].tokenRateLimits` | 限流規則（供 Limitador 使用） |

**重點**：`subscription_id_header` 是 Dashboard 上「顯示名稱」背後的**真正 ID**。
例：顯示 `opt-125m-sim free tier`，但 API 要用 `opt-125m-sim-free`。

---

## 4. API key 端點

### 4.1 查詢：`POST /v1/api-keys/search`

請求（`{}` 即回全部）：

```bash
curl -sk -X POST "https://maas.<domain>/maas-api/v1/api-keys/search" \
  -H "Authorization: Bearer $(oc whoami -t)" \
  -H 'Content-Type: application/json' -d '{}'
```

回應（實測原文）：

```json
{
  "object": "list",
  "data": [
    {
      "id": "048c8cca-bd6c-428e-849a-de06b5ede1f8",
      "name": "llm-api-key",
      "username": "admin",
      "subscription": "opt-125m-sim-free",
      "tenant": "models-as-a-service",
      "creationDate": "2026-10-28T04:09:37Z",
      "expirationDate": "2027-01-26T04:09:37Z",
      "status": "active",
      "lastUsedAt": "2026-10-28T05:06:16Z",
      "ephemeral": false
    }
  ],
  "has_more": false
}
```

> 注意命名不一致：**查詢**回應用 `expirationDate`，**建立**回應用 `expiresAt`（見 4.2）。

### 4.2 建立：`POST /v1/api-keys`

請求（實測可用）：

```json
{
  "name": "cli-test-key",
  "subscription": "opt-125m-sim-free",
  "expiresAt": "2026-11-27T05:24:39Z",
  "ephemeral": false
}
```

注意 `expiresAt` 是 ISO8601（帶 `T` 與 `Z`），不是 `YYYY-MM-DD`，也不是 `30d`。

回應 **201**（實測原文）：

```json
{
  "key": "sk-oai-Eyh4vfhR2cnli3nn_lX8Q5aBgqH2pBTXsRDAmPJmg4oNMVxF2LPZF9mU5lUN",
  "keyPrefix": "sk-oai-Eyh4vfhR2cnl...",
  "id": "7117478a-98d9-4e14-85d0-bdf03b438a8f",
  "name": "cli-test-key",
  "subscription": "opt-125m-sim-free",
  "createdAt": "2026-10-28T05:24:41Z",
  "expiresAt": "2027-01-26T05:24:41Z",
  "ephemeral": false
}
```

- **`key` 只在此時回傳一次**（之後查詢只有 `keyPrefix`）→ 建立後必須立刻保存
- key 前綴 `sk-oai-`，長度 67

### 4.3 必填欄位與限制

| 規則 | 證據 |
|---|---|
| `name` 為必填（`ephemeral: false` 時） | 空 body → `400 {"error":"name is required for non-ephemeral keys"}` |
| `subscription` 必填 | Dashboard 標示 required；key 只能存取該訂閱內的模型 |
| 到期上限 **90 天** | Dashboard 驗證訊息「(今天) and (+90 天)」 |
| **`expirationDate` 被靜默忽略** | 傳 `2026-11-27`（30 天）→ 回應 `2027-01-26`（+90 天），HTTP **201 不報錯** |
| **`expiresAt` 也被忽略** | 改用 `expiresAt: "2026-11-27T05:29:21Z"` 建立 → 回應仍是 `2027-01-26T05:29:23Z` |

> 兩次實測都顯示：**無論傳哪個到期欄位，伺服器一律給 +90 天**。
> 可能原因：(a) 欄位名另有其他、(b) API 不支援自訂到期（只認 Dashboard 的 UI）。
> 由於 90 天正是上限值，自動化上**可以接受**——但仍屬「未解」。
>
> 要確定答案只需一次瀏覽器 DevTools：Dashboard → Create API key → Network →
> 看 `POST .../v1/api-keys` 的 Request Payload，那裡就是真正的欄位名。
>
> `scripts/maas-key.sh` 已內建自我檢查：建立後比對要求值與回應值，不符會印 `[WARN]`，
> 不會讓你誤以為指定生效了。

### 4.4 撤銷：`DELETE /v1/api-keys/{id}`

```bash
curl -sk -X DELETE "https://maas.<domain>/maas-api/v1/api-keys/<id>" \
  -H "Authorization: Bearer $(oc whoami -t)"
```

回應 **200**（實測原文，key 已遮罩）：

```json
{
  "id": "7117478a-98d9-4e14-85d0-bdf03b438a8f",
  "name": "cli-test-key",
  "username": "admin",
  "subscription": "opt-125m-sim-free",
  "tenant": "models-as-a-service",
  "creationDate": "2026-10-28T05:24:41Z",
  "expirationDate": "2027-01-26T05:24:41Z",
  "status": "revoked",
  "ephemeral": false
}
```

- 撤銷是**軟刪除**：記錄仍在 `search` 結果中，只是 `status` 變成 `revoked`
- 撤銷後該 key 立即失效（可重跑 §4.1 確認 status）

---

## 5. Dashboard 表單對照

Dashboard 的 *Create API key* 對話框（2026-10-28 截圖）：

| 欄位 | 必填 | API 參數 | 備註 |
|---|---|---|---|
| Name | ✅ | `name` | 使用者自訂，可重複檢查見 §8 |
| Description | — | `description` | [推定] API 接受但未驗證是否保存 |
| Subscription | ✅ | `subscription` | 填 `subscription_id_header` 的值 |
| Expiration（On date） | ✅ | `expiresAt` | 範圍：今天 ~ +90 天 |
| Expiration（After） | ✅ | `expiresAt` | 換算成絕對時間後送出 |

---

## 6. 模型呼叫

### 6.1 兩種類型

| 形式 | URL | 來源 |
|---|---|---|
| internal | `https://maas.<domain>/llm/opt-125m-sim/v1/chat/completions` | `LLMInferenceService.status.url`（實測 **200**） |
| external | `https://maas.<domain>/external-models/llama32-fp8/v1/chat/completions` | `HTTPRoute.spec.rules[].matches[].path.value`（實測 **200**） |

#### ⚠️ external 模型不能用 `publishers/` 形式

實測 `POST /publishers/external-models/models/llama32-fp8/v1/chat/completions` 會回 **403**：

```
subscription llama32-fp8-free does not include model publishers/external-models
```

授權層把路徑前兩段 `publishers/external-models` 當成模型識別，而訂閱登記的是 `llama32-fp8`。

**內部/外部模型的路徑規則不同**：

| 模式 | 正確路徑 | 判斷依據 |
|---|---|---|
| internal / simulated | `/<ns>/<model-name>/...`（`publishers/...` 也通） | `LLMInferenceService.status.url` |
| external | `/<ns>/<model-name>/...` | `HTTPRoute` 的 `PathPrefix`；`publishers/` 形式無效 |

查實際路徑：

```bash
oc get httproute <model> -n <ns> \
  -o jsonpath='{range .spec.rules[*].matches[*]}{.path.type}{" "}{.path.value}{"\n"}{end}'
```

### 6.2 請求範例（實測 200）

```bash
curl -sk "https://maas.<domain>/llm/opt-125m-sim/v1/chat/completions" \
  -H "Authorization: Bearer $MAAS_API_KEY" \
  -H 'Content-Type: application/json' \
  -d '{"model":"facebook/opt-125m","messages":[{"role":"user","content":"ping"}],"max_tokens":8}'
```

回應包含 OpenAI 相容欄位：`id` / `object` / `choices[]` / `usage.total_tokens`。
`model` 要填**模型的 model id**（本例 `facebook/opt-125m`），不是治理名 `opt-125m-sim`。

### 6.3 認證行為

| 情況 | 結果 |
|---|---|
| 不帶 `Authorization` | **401** |
| 帶有效 API key | **200** |
| 用 `http://` 存取 | **302** 轉到 `https://` 同路徑（`curl` 不帶 `-L` 會看起來「沒有輸出」） |

### 6.4 external 模式的專屬陷阱

**① 上游憑證 Secret 必須帶 label**

少了 `inference.llm-d.ai/ipp-managed: "true"`，Secret 存在但推論代理看不到，回傳：

```
inference error: Internal - authType 'apikey' credentials not found
```

錯誤訊息完全沒提 label，極難定位。完整條件見 `models/_schema.md` §4.5。

**② `targetModel` 必須等於上游 `/v1/models` 的 `id`**

本例上游回報 `id: llama32-fp8`（無連字號）；若寫成 `llama-32-fp8`，
直打上游會得到 `404 The model llama-32-fp8 does not exist`。

驗證方式（不要只看狀態碼，要看內容）：

```bash
PT=$(oc get secret llama32-api-key -n external-models -o jsonpath='{.data.api-key}' | base64 -d)
curl -sk -H "Authorization: Bearer $PT" https://<endpoint>/v1/models
```

**③ `Ready=True` 不代表 chat 可用**

`MaaSModelRef.status` 的 `RuntimeReady / Backend is healthy` 只驗證到 `/v1/models` 的連通性。
憑證缺 label、`targetModel` 不符等問題，**在 `Ready=True` 的狀態下依然會 500**。
唯一的判據是實際發一次 chat completion。

**④ `ExternalProvider` 被刪了，`ExternalModel` 仍顯示 Ready（狀態不聯動）**

`ExternalModel` 的 `Ready` 只看 HTTPRoute 是否建立成功（`reason: Reconciled`、`message: HTTPRoute created successfully`），
**不檢查 `externalProviderRefs[].ref.name` 指向的 `ExternalProvider` 是否還存在**：

```
oc get externalprovider llama32-provider -n external-models   # NotFound（已被回收）
oc get externalmodel    llama32-fp8     -n external-models    # 仍 phase=Ready、condition Ready=True
```

所以「model 顯示 Ready」**不能反推「上游 provider 仍在」**。要確認上游是否存活，
直接打上游（見 §6.4② 的驗證方式）；`ExternalProvider` 不存在時，
`oc get externalprovider ... -o jsonpath='{.spec.endpoint}'` 會得到空字串，不要解讀成「上游掛了」。

**⑤ HTTP 500 可能是暫態（gateway local reply），不是程式問題**

偶發的 `HTTP 500 Internal Server Error`（空 body、無 JSON）通常是 gateway 層的 local reply
（後端當下沒有健康 upstream，常見於元件剛重啟／reconcile 中）。判別方式：

```bash
curl -sk -D - -o /tmp/maas500.txt -w '\nHTTP=%{http_code}\n' \
  "https://maas.<domain>/external-models/llama32-fp8/v1/chat/completions" \
  -H "Authorization: Bearer $MAAS_API_KEY" -H 'Content-Type: application/json' \
  -d '{"model":"llama32-fp8","messages":[{"role":"user","content":"ping"}],"max_tokens":8}'
```

- 回 `HTTP/2 200` + header `server: uvicorn` → 上游 vLLM 真實響應，鏈路全通（500 只是暫態）。
- 回 500 + 純文字 + header `server: istio-envoy` → gateway local reply，等 DSC/元件 Ready 後重試。
- 回 500 + `{"error":...}` JSON → maas-api / llm-d 回的，看 `oc logs -n redhat-ai-gateway-infra deploy/maas-api`。

不要一看到 500 就判定「程式壞了」——先重試一次、確認 DSC Ready、看 header 的 `server:` 再下結論。

---

## 7. 為什麼 `discover` 找不到 OpenAPI

```
GET /maas-api/openapi.json      404
GET /maas-api/v1/openapi.json   404
```

`maas-api` **沒有實作 OpenAPI 描述端點**，所以無法用 introspection 自動找路徑。
唯一的可靠方法是讀它的存取日誌：

```bash
oc logs -f -n redhat-ai-gateway-infra deploy/maas-api --tail=5
```

日誌格式（JSON），關鍵欄位：`method` / `path` / `status` / `auth_headers` /
`tenant_name` / `gateway_name`。**在 Dashboard 上做一次操作，就能看到對應的 API 呼叫**——
本文件的所有端點都是這樣取得的。

---

## 8. 錯誤碼對照

| 狀態 | 訊息 / 情境 | 處置 |
|---|---|---|
| 400 | `{"error":"name is required for non-ephemeral keys"}` | 補 `name`，或改 `ephemeral: true` |
| 400/422 | payload 欄位型別錯（例如日期格式） | 用 ISO8601 `YYYY-MM-DDTHH:MM:SSZ` |
| 401 | 無 token 或 token 過期 | 重新 `oc login` |
| 403 | 有 token 但無建立 key 的權限 | 需 MaaS 管理身分（本叢集為 `admin`） |
| 404 | 端點或 key id 不存在 | 用 §2 的端點表核對 |
| 201 | 建立成功 | **立刻保存回應的 `key`**，之後取不回 |
| **429** | 超過訂閱的 `token_rate_limits` | 等時間窗（本專案 `1m`）過去再重試；見 §11 |

---

## 9. 與本專案的對應關係

```
policy.yaml (平台維護)
   └─ MaaSSubscription/<model>-<tier>  →  subscription_id_header
         ├─ MaaSModelRef → 模型
         └─ API key（使用者）
                └─ 呼叫 /<ns>/<model>/v1/chat/completions
                      └─ Gateway → Authorino（驗 key 與訂閱）→ Limitador（token 限流）→ 模型
```

- 訂閱是**權限邊界**：key 只能存取該訂閱 `model_refs` 內的模型
- 限流也在訂閱層（`token_rate_limits`），由 Limitador 執行
- 因此 `install_model.sh` 建完治理資源後，還要**建 key** 才能實際呼叫 →
  `scripts/maas-key.sh create --subscription <name>-<tier>`

---

## 10. 限流實測

訂閱 `opt-125m-sim-free` 的 `token_rate_limits = 100 / 1m`，連續發出 20 次
`max_tokens: 16` 的請求：

```
200 200 200 200 200 200 200 200 200 200 200 200 429 429 429 429 429 429 429 429
                             └── 第 12 次仍 200 ──┘  └── 第 13 次起全部 429 ──┘
```

**結論**：

- `MaaSSubscription.spec.modelRefs[].tokenRateLimits` → **Limitador 實際生效**
- 觸發點約在第 12~13 次，與「100 tokens/min ÷ 每次約 8 tokens」的量級吻合
- 錯誤以 HTTP **429** 回傳，不需要解析 body

驗證腳本：

```bash
MODEL_URL="https://maas.<domain>/<ns>/<model>"
for i in $(seq 1 20); do
  curl -sk -o /dev/null -w "%{http_code} " "$MODEL_URL/v1/chat/completions" \
    -H "Authorization: Bearer $MAAS_API_KEY" -H 'Content-Type: application/json' \
    -d '{"model":"<model id>","messages":[{"role":"user","content":"ping"}],"max_tokens":16}'
done; echo
```

> 若 20 次全是 200 → Limitador 沒接上：`oc get limitador -n kuadrant-system`。
> 那是平台層問題（`install_gateway.sh` / `install_maas.sh` 的範疇），不是模型層。
