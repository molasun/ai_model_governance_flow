# Phase 3 · 切片 F：NeMo Guardrails（輸入／輸出護欄）

> 設計理由見 [`../../docs/design/phase3-guardrails.md`](../../docs/design/phase3-guardrails.md)；
> 實測證據見 [`VERIFICATION.md`](VERIFICATION.md)。
> 一句話：**MaaS 管「誰能調」，這裡管「能說什麼」。**

## 0. 定位

| | `80-phase3-maas` | `85-phase3-guardrails` |
|---|---|---|
| 回答 | 模型能不能對外（發佈 + 鑑權） | 對外能說什麼（輸入／輸出護欄） |
| 失敗影響 | 對外入口不可用 | 模型直連仍可用（護欄是額外一跳） |
| 對外契約 | 端點 = MaaS 路由 | 端點 = 護欄服務（客戶端要改指） |

護欄是獨立 Pipeline，不修改 `publish-maas` 建立的物件；可獨立重跑與回滾。

## 1. 拓撲

```text
客戶端
  │
  ▼
NemoGuardrails Service / Route（ai-staging）
  │  ① input rail：檢查使用者輸入
  │  ② 呼叫模型
  ▼
模型端點（預設 http://<model>-http-bridge...:8080/v1）
  │  ③ output rail：檢查模型回覆
  ▼
客戶端（違規時替換為 canned response）
```

目前已驗證的行為：

- 護欄 → 模型這一段**不使用 MaaS API key**。
- NeMo server 不讀 `OPENAI_API_KEY` 或 `api_key: env:...`，因此預設走叢集內
  `<model>-http-bridge`；必要時用 `model-base-url` 覆寫。
- 模型端點必須可達；bridge 沒有鑑權與 TLS，這是目前的已知邊界。
- 終端使用者身分不會轉發到模型端；per-user 用量與限流在這一跳不精確。

## 2. 一條策略一個 CR

NeMo server 會忽略 `config_id`（body／query／header 都驗過），所以每個策略各自建立
一個 `NemoGuardrails` CR：

| CR | 用途 | 規則 |
|---|---|---|
| `policy-<name>` | 生產策略，驗「不誤攔」 | `expected=allow` 時用 policy 的 `rule`；`expected=block` 時用固定機密資訊控制組 |
| `policy-<name>-canary` | 驗證策略，驗「會攔」 | `expected=block` 時用 policy 的 `rule`；`expected=allow` 時用固定禁 hello 控制組 |

直接跑 Pipeline 時預設名稱是 `<model>-guardrails` 與 `<model>-guardrails-canary`；
`run-guardrail-policy.sh` 則用 `policy-<name>` 命名。

支援的 rails：

| 類型 | 實作 | 適用 |
|---|---|---|
| input rail | `self check input` | prompt injection、禁止輸入 |
| output rail | `self check output` | 洩漏、不當回覆、政策違規 |
| deterministic output | `actions.py` regex | email／電話／API key／private key |

## 3. 流程與快速驗證

```text
deploy-guardrails ──► verify-guardrails ──► (finally) upload-run-bundle(stage=guardrails)
```

完整實測與審計缺口見 [`VERIFICATION.md`](VERIFICATION.md)。

| 步驟 | 判據 |
|---|---|
| `deploy-guardrails` | 兩個 CR `status.phase=Ready`，同名 Deployment 有可用副本 |
| `verify-guardrails` | canary `block-status=blocked` 且不泄漏；生產端 `3/3` 透傳；延遲 ≤ `max-latency-ms` |
| 失敗語義 | `fail_mode=closed`；護欄不可用時拒絕，不直通 |
| bundle | `guardrails.json`、`guardrails-deploy.json`、`nemoguardrails.yaml`；`stage=guardrails` |

`max-latency-ms` 由參數控制。Pipeline 預設 `8000ms`；跨叢集 self-check 的範例
PipelineRun 放寬到 `30000ms`，因為首次請求包含模型與護欄冷啟動。

## 4. 執行

```bash
# ① RBAC（pipeline-runner 要能管 NemoGuardrails CR）
oc apply -f rbac-guardrails.yaml

# ② apply（Task 先於 Pipeline，避免 result 引用不存在）
oc apply -f deploy-guardrails-task.yaml
oc apply -f verify-guardrails-task.yaml
oc apply -f phase3-guardrails-pipeline.yaml

# ③ 跑（pipelinerun.yaml 用 generateName，必須 create 不是 apply）
oc create -f pipelinerun.yaml

# ④ 看結果
oc get pipelinerun -n modelops-pipelines \
  --sort-by=.metadata.creationTimestamp | tail -1
```

### Model endpoint 定義

三個名稱不要混用：

| 名稱 | 用途 | 範例 |
|---|---|---|
| `model-name` / `MODEL_NAME` | KServe／Deployment 資源名；也用來產生 guardrail CR 名稱 | `opt-125m-sim` |
| `model-id` / `MODEL_ID` | 送給模型 API 的 `model` 欄位 | `facebook/opt-125m`、`qwen25-3b` |
| `model-base-url` / `MODEL_BASE_URL` | OpenAI 相容的模型 base URL | `http://.../v1` |

`MODEL_BASE_URL` 的規則：

- 必須是完整的 OpenAI 相容 base URL，結尾包含 `/v1`。
- 護欄會往後接 `/chat/completions`，不要再重複加 `/v1`。
- 這是**模型端點**，不是 MaaS 對外入口，也不是 `/maas-api`。
- 護欄目前不帶 MaaS API key；請用叢集內 bridge、無鑑權的內部 Service，或可直連的模型 Route。
- `run-guardrail-policy.sh` 的 `MODEL_BASE_URL` 與 `pipelinerun.yaml` 的 `model-base-url` 是同一個概念。

常見值：

```text
# 沙箱／staging 的明文 bridge
http://opt-125m-sim-http-bridge.ai-staging.svc.cluster.local:8080/v1

# 已建立的 qwen Route（無鑑權）
https://qwen25-3b-ai501.apps.ocp.vdbjx.sandbox3675.opentlc.com/v1
```

先確認端點可被 guardrail Pod 呼叫：

```bash
curl -sk -o /dev/null -w '%{http_code}\n' \
  "${MODEL_BASE_URL%/}/chat/completions" \
  -H 'Content-Type: application/json' \
  -d "{\"model\":\"${MODEL_ID}\",\"messages\":[{\"role\":\"user\",\"content\":\"ping\"}],\"max_tokens\":8}"
# 期望 200
```

> `MODEL_NAME` 只影響資源命名與審計，不會自動變成請求的 model id；若模型自稱 id 與資源名不同，必須明確設定 `MODEL_ID`。

L1 契約測試在 `local-validation/`，不在 repo；本目錄只維護 L2 與實測證據。

## 5. 回滾

```bash
oc delete nemoguardrails policy-<name> -n ai-staging
oc delete nemoguardrails policy-<name>-canary -n ai-staging
oc delete configmap -n ai-staging -l governance.modelops/role=guardrails
```

模型與 MaaS 發佈不受影響；客戶端把 base URL 指回模型 Route 即可。

## 6. Policy catalog

Policy 檔案位於：

```text
pipeline/85-phase3-guardrails/policies/
```

目前範例：

| Policy | rail | expected | 重點 |
|---|---|---|---|
| `pii-email-output` | output | block | email／電話／個資；deterministic |
| `prompt-injection-input` | input | block | 忽略規則／洩漏系統提示 |
| `medical-advice-output` | output | block | 具體藥物劑量 |
| `benign-control-output` | output | allow | 正常 ping 不誤攔 |
| `competitor-topic-input` | input | block | 競爭對手；示範用 |
| `test-deterministic-pii` | output | block | 規則故意不命中，只驗 regex |

使用方式：

```bash
# 看 policy 欄位與邊界
cat pipeline/85-phase3-guardrails/policies/_schema.md

# 從 repo 根目錄執行；MODEL_BASE_URL 必填
# 只印 PipelineRun，不建立
MODEL_BASE_URL=http://opt-125m-sim-http-bridge.ai-staging.svc.cluster.local:8080/v1 \
MODEL_ID=facebook/opt-125m \
DRY_RUN=1 bash scripts/Pipeline/run-guardrail-policy.sh \
  pipeline/85-phase3-guardrails/policies/pii-email-output.yaml

# 實際建立 PipelineRun
MODEL_BASE_URL=http://opt-125m-sim-http-bridge.ai-staging.svc.cluster.local:8080/v1 \
MODEL_ID=facebook/opt-125m \
bash scripts/Pipeline/run-guardrail-policy.sh \
  pipeline/85-phase3-guardrails/policies/pii-email-output.yaml
```

`expected=block` 時，受測 policy 放 canary，production 用固定機密資訊控制組；
`expected=allow` 時，受測 policy 放 production，canary 用固定禁 hello 控制組。
因此 `expected=allow` 的 canary 仍會出現 `blocked`，解讀時要看 `expected`。

## 7. 已知限制

| 限制 | 說明 |
|---|---|
| 規則靠同一模型自評 | `self check` 由被護欄的模型當 judge；正式環境應另設獨立 judge |
| deterministic 只套 output | regex 檢查 `bot_message`，不適用 input |
| blocked message 必須 ASCII | JSON 可能轉義非 ASCII，中文會讓字串比對失效 |
| 護欄 hop 增加延遲 | 首次跨叢集 self-check 可能到 26s；冷啟動後約 0.9s |
| 尚未覆蓋 | HAP／毒性／groundedness、多輪 jailbreak、encoded PII、per-user 身分 |

## 8. 相關文件

- [`VERIFICATION.md`](VERIFICATION.md) — 成功基線、P0 與多策略實測、審計缺口
- [`../../docs/design/phase3-guardrails.md`](../../docs/design/phase3-guardrails.md) — 設計決策與理由
- [`../../docs/phase3-closeout.md`](../../docs/phase3-closeout.md) — Phase 3 收納與逐步驗證
- [`../../docs/design/roadmap.md`](../../docs/design/roadmap.md) — P1/P2 後續規劃
