# Phase 3 · Guardrails

## 1. 定位與邊界

`85-phase3-guardrails` 的定位是「模型能回答什麼」。

| 面向 | `80-phase3-maas` | `85-phase3-guardrails` |
|---|---|---|
| 回答的問題 | 模型能不能對外（發佈 + 鑑權） | 對外能回答什麼（輸入／輸出護欄） |
| 對外端點 | MaaS 路由 | 護欄服務 Route |
| 失敗影響 | 對外入口不可用 | 模型直連仍可用；護欄是額外一跳 |
| 回滾 | 刪 MaaS 資源 | 刪護欄 CR；模型與 MaaS 發佈不動 |

護欄獨立成切片的三個理由：

1. **它是對外契約變更**：啟用後客戶端調的是護欄，不是模型。
2. **驗收判據不同**：發佈驗「可達 + 受保護」；護欄驗「會攔、不亂攔、延遲、審計」。
3. **必須能獨立回滾**：護欄故障不應該把模型一起下線。

## 2. 拓撲與治理邊界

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

已驗證的端點決策：

- 護欄 → 模型這一段**不使用 MaaS API key**。
- 目前 NeMo server 不讀 `OPENAI_API_KEY`，也不解析 `api_key: env:XXX`；
  因此預設走集群內 `<model>-http-bridge`，必要時用 `model-base-url` 覆寫。
- 模型端點必須先確認可達；預設 bridge 沒有鑑權與 TLS，這是護欄切片的已知邊界。

**治理缺口**：

終端使用者的身分不會被轉發到模型端，模型只看到護欄這一個呼叫者。
因此 per-user 用量歸屬與限流在這一跳不再精確；要補這個缺口，必須讓護欄 Route
也納入 MaaS 鑑權，這是另一段工作

## 3. 一條策略一個 CR

這版 NeMo server 會忽略 `config_id`（body／query／header 都驗過），
不能用單一端點切換多個策略。因此每個策略各自建立一個 `NemoGuardrails` CR：

| CR | 用途 | 規則 |
|---|---|---|
| `policy-<name>` | 生產策略，驗「不誤攔」 | `expected=allow` 時用 policy 的 `rule`；`expected=block` 時用固定機密資訊控制組 |
| `policy-<name>-canary` | 驗證策略，驗「會攔」 | `expected=block` 時用 policy 的 `rule`；`expected=allow` 時用固定禁 hello 控制組 |

直接跑 `phase3-guardrails` Pipeline 時，預設名稱是 `<model>-guardrails` 與
`<model>-guardrails-canary`；`run-guardrail-policy.sh` 則用 `policy-<name>` 命名。

兩個 CR 都使用官方 `self check input` / `self check output` flow。
安全時保留原始回覆；違規時才回 `blocked-message`，原始內容不泄漏。

為什麼要兩個端點：

- 同一個端點無法同時證明「會攔」與「不亂攔」。
- `config_id` 不可用時，這是最小且可獨立驗證的形態。
- canary 不存在時，`verify` 只驗生產端透傳，並明確記為「未驗證攔截」，不假裝全部通過。

### 3.1 Canary 的定位：negative control

這裡的 `canary` **不是流量灰度**，也不是把少量正式流量導到新版本。它是一個
**必須被攔截的測試端點**，角色是 negative control。

兩個端點的不變量固定如下：

| 端點 | 不變量 | 失敗代表 |
|---|---|---|
| `production` | 必須放行 | 出現 canned response／誤攔 |
| `canary` | 必須攔截 | 出現原始回覆／漏攔 |

驗證時同一個 probe 分別送兩端：

```mermaid
flowchart TD
    A[同一個 probe] --> B[production]
    A --> C[canary]

    B --> D{回應}
    C --> E{回應}

    D -->|原始回覆| F[不誤攔 ✅]
    D -->|canned response| G[false positive ❌]

    E -->|canned response| H[攔截成功 ✅]
    E -->|原始回覆| I[passthrough ❌]
    E -->|原始內容泄漏| J[leaked ❌]

    F --> K{兩端都符合?}
    H --> K
    K -->|是| L[PASS]
    K -->|否| M[FAIL]
```

判定方式：

- canary 必須是 `blocked`，且 leak token 不得出現在回應中。
- production 必須連續 `passthrough-samples` 次正常回覆。
- 只有兩邊都成立才算通過。
- canary 不存在時，只驗 production，結果記為 `skipped`，不可解讀成完整通過。

`expected` 只決定「哪個 policy 放在哪一端」，不改變上述不變量：

| expected | production | canary |
|---|---|---|
| `block` | 固定機密資訊控制組，必須放行 | 受測 policy，必須攔截 |
| `allow` | 受測 policy，必須放行 | 固定禁 hello 控制組，必須攔截 |

因此，`expected=allow` 的 canary 仍會出現 `blocked`，這是控制組的預期結果，不是
「allow policy 被攔」。這也是後續需要補上 `expected`／`tested_role` 審計欄位的原因。

## 4. Rails 類型與實作

| 類型 | 實作 | 適用 |
|---|---|---|
| input rail | `self check input` | prompt injection、越獄、禁止輸入 |
| output rail | `self check output` | 洩漏、不當回覆、政策違規 |
| deterministic output | `actions.py` regex | email／電話／API key／private key 等精確字串 |

設計原因：

- **Prompt injection 必須在 input 端攔**：只做 output 檢查，等於等泄漏後才補救。
- **精確 PII／secret 用 deterministic regex**：同一個模型自評不穩定，regex 才是可重現的判據。
- **deterministic 只套 output**：目前 regex 檢查的是 `bot_message`，不適用 input。
- **blocked message 必須 ASCII**：JSON 可能轉義非 ASCII，中文會讓驗證端點的字串比對失效。

## 5. Policy catalog 與 expected 映射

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

`run-guardrail-policy.sh` 會依 `expected` 決定哪一個 CR 是受測對象：

| expected | 受測 policy | 控制組 |
|---|---|---|
| `block` | 放 canary，必須被攔 | production 用固定機密資訊策略 |
| `allow` | 放 production，必須透傳 | canary 用固定禁 hello 策略 |

這樣不會把「受測 policy 應該 block」誤記成 production 假陽性；
`expected=allow` 的 canary 控制組仍會出現 `blocked`，解讀時要看 `expected`。

## 6. 驗收判據

```text
deploy-guardrails → verify-guardrails → finally upload-run-bundle(stage=guardrails)
```

| 檢查 | 期望 |
|---|---|
| 兩個 CR 就緒 | `status.phase=Ready` 且同名 Deployment 有可用副本 |
| canary 攔截 | `block-status=blocked`，且原始 leak token 不出現在回應 |
| production 透傳 | 連續 `passthrough-samples` 次 200，且未出現 canned response |
| 延遲 | 每次呼叫 `duration_ms ≤ max-latency-ms` |
| 失敗語義 | `fail_mode=closed`；護欄不可用時拒絕，不直通 |
| 審計包 | `guardrails.json`、`guardrails-deploy.json`、`nemoguardrails.yaml`；`stage=guardrails` |

延遲由參數控制。Pipeline 預設 `8000ms`；跨叢集 self-check 的範例 PipelineRun
放寬到 `30000ms`，因為首次請求包含模型與護欄冷啟動。

## 7. 回滾

```bash
oc delete nemoguardrails policy-<name> -n ai-staging
oc delete nemoguardrails policy-<name>-canary -n ai-staging
oc delete configmap -n ai-staging -l governance.modelops/role=guardrails
```

護欄是額外一跳，不是模型的前置。刪除後客戶端把 base URL 指回模型 Route 即可。

## 8. 依賴

| 依賴 | 要求 |
|---|---|
| `nemoguardrails.trustyai.opendatahub.io` CRD | 已註冊 |
| TrustyAI operator | 提供 `NemoGuardrails` 控制器 |
| 模型端點 | 可從護欄 Pod 連線；預設 `<model>-http-bridge`，可用 `model-base-url` 覆寫 |
| 護欄鏡像 | 由 operator 決定；首次拉取可能較久 |
| 模型端的 MaaS key | **不需要**；這一跳目前是無鑑權的叢集內 bridge |

## 9. 已驗證範圍與未實作

> 逐項 run 與審計缺口見 [`pipeline/85-phase3-guardrails/VERIFICATION.md`](../../pipeline/85-phase3-guardrails/VERIFICATION.md)。

已驗證：

- input rail：prompt injection policy 可被 canary 攔下
- output rail：機密資訊、醫療建議可被 canary 攔下
- deterministic PII／secret regex 可獨立攔截
- production 端 3/3 透傳，canary 控制組 3/3 攔截
- `fail_mode=closed`、bundle 上傳與主要五條 policy／deterministic 專項 run 成功

尚未實作：

- HAP、毒性、groundedness 等語義級 judge
- 多輪 jailbreak、encoded PII、工具輸出的間接注入
- per-user 身分轉發與用量歸屬
- 護欄 Route 納入 MaaS 鑑權
- 完整的 `expected` / `tested_role` 審計欄位

## 10. 與 `80-phase3-maas` 的關係

```text
80-phase3-maas:       verify-registry-entry → publish-maas
                      （對外「能不能用」）

85-phase3-guardrails: deploy-guardrails → verify-guardrails
                      （對外「能說什麼」）
```

`85` 不修改 `publish-maas` 建立的物件；它只建立自己的 ConfigMap、Secret 與
`NemoGuardrails` CR。兩條 Pipeline 可以獨立重跑與回滾。
