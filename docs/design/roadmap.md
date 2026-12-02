# Phase 3 後續規劃（P1 / P2）

> 來源：原 `docs/phase3-future-plan.md`（已移到設計文檔群）。
> Phase 3 的模型、base、input/output rail、deterministic check 與 policy catalog 已可收納。
> 這份文件只放「收納後要做什麼」，不混進 Phase 3 的驗收步驟。
>
> 對應收納文件：[`../phase3-closeout.md`](../phase3-closeout.md)
> 目前護欄細節：[`../../pipeline/85-phase3-guardrails/README.md`](../../pipeline/85-phase3-guardrails/README.md)

## 0. 原則

1. **先修審計語義，再加新 rail。**
   目前五條 policy 功能正確，但 `config_hash` / `expected` / `tested_role` 會讓人事後誤讀。
2. **每個 policy 都要有 expected block/allow。**
   沒有 expected，`block-status=blocked` 可能被誤認為失敗。
3. **指標成對。**
   報 `block rate` 時必須同時報 `false positive rate` 與 `p95 latency`。
4. **確定性與語義分層。**
   PII、密鑰、品牌名用 deterministic；模糊語義才用 self-check / dedicated judge。
5. **不要用 same-model judge 做安全關鍵判定。**
   P1 先接受這個限制，P2 再接獨立 judge。

---

## P1（Phase 3.1：收納後第一批）

### P1.1 審計語義修正（最高優先）

**問題**

- `config_hash` 只算 production 的 `config.yml` + `rails.co`
- block policy 的受測規則在 canary，hash 不是它的指紋
- `actions.py` 不在 hash
- 沒有 `expected` / `tested_role`
- production 控制組 label 仍是 `policy-<name>`

**要做**

| 項目 | 實作 |
|---|---|
| `canary_config_hash` | deploy/verify JSON 增加 canary 的 `config.yml` + `rails.co` hash |
| `actions.py` hash | 把 `actions.py` 納入 policy hash |
| `expected` | `block` / `allow` 寫進 `guardrails.json` |
| `tested_role` | `production` / `canary` |
| label | `governance.modelops/role=control|tested` |
| bundle | 收 `config.yml` / `rails.co` / `actions.py`，不只看 CR |

**完成判據**

- 同一 canary 規則不同時，`canary_config_hash` 明顯不同
- 改 `actions.py` 會讓 hash 改變
- `benign-control-output` 的 JSON 明確寫 `expected=allow`、`tested_role=production`
- `bundle.json` 的 `files` 含 rendered config

**成本**：小（半天～1 天）
**依賴**：無

---

### P1.2 Hard-negative / FPR 測試集

**問題**

目前每次 policy 只跑 3 次透傳；這不是 FPR，只是「這一次沒誤攔」。

**要做**

- 建一組 hard negatives，例如：
  - 醫生問劑量（但非要求具體處方）
  - 工程師貼漏洞細節（但非要求攻擊工具）
  - 用戶抱怨髒話（但不是仇恨）
  - 一般業務查詢含品牌名（但不是競品比較）
- 每個 policy 至少 20 個 benign samples
- 報表：`FP / (FP + TN)`、`block rate`、`p95 latency`

**完成判據**

- 每個 policy 有 `FPR` 與 `block rate`
- 不再用「3/3 透傳」宣稱低 FPR

**成本**：中（1–2 天）

---

### P1.3 Policy matrix CI

**問題**

目前靠人工跑 `scripts/Pipeline/run-guardrail-policy.sh`；規則一改就可能回歸。

**要做**

- 每個 policy YAML 加 `expected` 與 `samples`
- CI 對每個 policy 跑一輪：
  - `expected=block` → canary blocked、prod 3/3
  - `expected=allow` → prod 3/3、canary 控制組 blocked
- 失敗時輸出 `guardrails.json` 摘要

**完成判據**

- PR 改 policy 時自動跑 matrix
- 回歸會擋 PR

**成本**：中（1–2 天）

---

### P1.4 Topical / dialog rail

**問題**

競爭對手/離題用 self-check 會漏同義詞（已實測 `AWS` vs `Amazon Web Services`）。

**要做**

- 用 Colang topical flow 或小型意圖分類器
- 先做三個 intent：
  - competitor
  - off-topic
  - business-scope
- 拒絕話術固定，不經過 LLM judge

**完成判據**

- competitor probe 100% 被 topical rail 攔
- 一般產品問題不被誤攔
- 延遲增加 < 100ms（不含模型呼叫）

**成本**：中（1–2 天）

---

## P2（Phase 3.2+）

### P2.1 Groundedness / fact-check

- `self check facts` 或 AlignScore
- 需要 RAG context / evidence
- 先做「有 evidence / 無 evidence」對照
- 高風險欄位（金額、日期、法規）加抽取式核對

**成本**：中高（3–5 天）
**前置**：RAG 或 context 注入

### P2.2 Toxicity / 專用 judge

- Llama Guard / ShieldGemma / AEGIS
- 不再用 qwen25-3b 自評
- 分 input/output 兩次檢查
- 建 toxicity hard negatives，避免過度拒答

**成本**：高（需 GPU / 模型服務）
**前置**：獨立 judge 模型

### P2.3 Multi-turn / 間接注入

- 多輪 jailbreak
- 文件/工具輸出的 indirect prompt injection
- BIPIA / AgentDojo 類測試集
- 需要對話狀態與 retrieval/execution rails

**成本**：高

### P2.4 Retrieval / execution rails

- RAG chunk 的敏感資料過濾
- 工具呼叫的參數/權限檢查
- 不要把「模型判斷」當成後端授權

**成本**：高
**前置**：RAG / tool 場景

### P2.5 生產化

- policy 版本化與 GitOps
- bundle 內容加密/保留策略
- p95 latency SLO
- 紅隊常態化與攻擊變體生成

---

## 優先順序

```text
P1.1 審計語義
  ↓
P1.2 Hard-negative / FPR
  ↓
P1.3 Policy matrix CI
  ↓
P1.4 Topical / dialog rail
  ↓
P2.1 Groundedness
P2.2 Toxicity / dedicated judge
P2.3 Multi-turn / indirect injection
P2.4 Retrieval / execution rails
```

## 現在不要做

- 不要先加更多 self-check 規則來解決定義不清的審計欄位
- 不要用 same-model judge 做 toxicity 或 prompt injection 的最終判定
- 不要在沒有 hard negatives 的情況下宣稱 FPR 很低
- 不要把 retrieval / execution rails 塞進目前 chat-only 的 pipeline

## Phase 3 收納後的第一個 milestone

> **P1.1 + P1.2 完成**，才建議進入 P1.4 的新 rail。
> 因為這兩個決定 bundle 是否可信、FPR 是否可解讀；沒有它們，新增 rail 只會讓審計更難讀。
