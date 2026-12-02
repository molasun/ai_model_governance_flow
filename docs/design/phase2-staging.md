# Phase 2 · Staging

## 1. 目標

把「沙箱批准後的模型」推進到 **staging**：可部署、可授權、有基準測試、並在 Model Registry 留下
完整軌跡（Registry 回報 `registered` / `updated`；`PRODUCTION-READY` 是舊 PLAN 的概念）。

```
（Phase 1 已完成：掃描 → 人工批准 → sandbox 部署 → 拆除）
        │
        ▼
A. deploy-staging  →  B. grant-access  →  C. benchmark（GuideLLM）
                                            │
                                            ▼
                              D. register（同一筆 Registry → registered/updated）
```

## 2. 為什麼要拆成四個步驟

| 考量點 | 不拆開的結果 |
|---|---|
| `ai-staging` 的資源規格（GPU/副本）與 sandbox 不同 | 部署不起來時，分不清是規格問題還是 benchmark 問題 |
| EvalHub / GuideLLM 需要 OAuth token、外部服務 | 服務沒就緒會卡住整條鏈路，前面的成果無法驗證 |
| Registry 條目是「貫穿全流程的同一筆」 | 欄位映射錯，會污染審計紀錄且難回滾 |

每個步驟以 Task 交付，整合在同一條 `phase2-staging` Pipeline；驗證方式沿用 `40-phase1-full` 的結構。

## 3. 切片 A：staging 部署

**目標**：把 resolve-model 的產物部署到 `ai-staging`，資源規格與 sandbox 不同。

| 項目 | 決策 / 現況 |
|---|---|
| 命名空間 | `ai-staging`（需 `maas.opendatahub.io/gateway-access: "true"`） |
| 資源 | `replicas` 預設 1；CPU/記憶體空值沿用 sandbox（已參數化） |
| 沿用 vs 新 Task | **沿用 `deploy-model`**，靠參數注入 namespace / 資源；不新增 Task |
| 與 sandbox 的差異 | 不自動拆除（staging 要能持續對外），`run-teardown` 預設 `false` |

**契約變更**（`deploy-model` 需加參數，向後相容）：

```yaml
- name: cpu-request    # 預設 ""（用 Task 內建值）
- name: cpu-limit      # 預設 ""
- name: memory-request # 預設 ""
- name: memory-limit   # 預設 ""
- name: replicas       # 預設 "1"
```

**驗證判據**

1. `oc get llminferenceservices -n ai-staging` 出現模型且 `Ready=True`
2. `create-maasmodelref=false`（Phase 2 預設）→ 不在 staging 建 `MaaSModelRef`；Phase 3 才發佈
3. PipelineRun results 有 `model-url`
4. 沙箱資源已回收（`ai-sandbox` 內無殘留）

## 4. 切片 B：授權

**目標**：讓模型在 RHOAI Dashboard 對指定使用者/群組可見。

| 項目 | 內容 |
|---|---|
| 實作 | Task `grant-model-access`：建立 `modelops-model-viewer` 最小角色（只讀模型/Service/Pod，不含 log/secret） |
| 參數 | `model-name`、`model-namespace`、`subjects`（user/group） |
| 結果 | `grants-created`（數量）、`binding-name` |
| 安全 | **只允許 `ai-` 前綴 namespace**；subjects 白名單（避免任意授權） |

**驗證判據**：`oc get rolebinding -n ai-staging | grep <binding>`；以被授權使用者身分
`oc get llminferenceservice -n ai-staging` 可讀；未授權者 forbidden。

## 5. 切片 C：基準測試

**目標**：用 GuideLLM（經 EvalHub）量測吞吐/延遲，結果落 S3。

| 項目 | 內容 |
|---|---|
| 輸入 | `model-url`（切片 A 的 result）、`evalhub-url`、`evalhub-token`（Secret）、prompt 檔 |
| 實作 | Task `benchmark-guidellm`：提交 EvalHub job → 輪詢 → 下載結果 → 上傳 S3 |
| 結果 | `output_tokens_per_second`、`requests_per_second`、`mean_ttft_ms`、`mean_itl_ms`、`benchmark-uri` |
| 門檻 | 目前 `benchmark-required=false`；`pass`/`threshold` 寫入 bundle，但不阻斷 register |
| 失敗策略 | 服務不可用或未達門檻時，預設記錄不阻斷；`benchmark-required=true` 可讓失敗阻斷（waiver 尚未實作） |


**驗證判據**：S3 有 `benchmarks/<model>/<run>/`；results 有四個數值；
`benchmark-required=false` 時不因門檻阻斷 `register`。

## 6. 切片 D：註冊

**目標**：更新**同一筆** Registry 條目（M2 已建立的那筆），回報 `registered` / `updated`。

| 項目 | 內容 |
|---|---|
| 實作 | Task `register-model`：`PATCH` Model Registry；`PUT`/`DELETE` 不支援 |
| 欄位映射 | 掃描報告 URI、審計包 URI、benchmark URI、approval（人/時間/例外）、gate 結果 |
| 結果 | `registry-uri`、`registry-status` |
| 冪等 | 以 `model-name + run-id` 為鍵；重跑只更新不新增 |
| Registry 不可用 | 先寫 S3 `registry/` shadow 條目，待 Registry 就緒再搬 |

**驗證判據**：Registry 回報 `registered` / `updated`；三個 URI 可回溯；
同一模型重跑不會產生第二筆條目。

## 7. 依賴與前置檢查

```bash
# staging 命名空間與 Gateway 標籤
oc get ns ai-staging -o jsonpath='{.metadata.labels}{"\n"}'
# 模型可部署性（沿用 sandbox 驗證過的模擬器）
oc get llminferenceservices -n ai-sandbox
# EvalHub（切片 C）
oc get route -A | grep -i evalhub
# Model Registry（切片 D）
oc get svc -A | grep -i registry
```

| 依賴 | 缺了會怎樣 | 缺時的替代 |
|---|---|---|
| `ai-staging` ns | 切片 A 直接失敗 | 先建 ns + RBAC（照 `10-phase1-sandbox/rbac-sandbox.yaml` 複製） |
| EvalHub / GuideLLM | 切片 C 無法執行 | 先做 A/B，C 用 mock（回固定 JSON）驗證鏈路 |
| Model Registry | 切片 D 無法執行 | 先寫 S3 `registry/` 影子條目，等 Registry 就緒再搬 |

## 8. 驗證策略（沿用既有兩層）

| 層 | 內容 | 方式 |
|---|---|---|
| L1 | 每個新 Task 的決策分支 | 抽 `script: \|`、假 `oc`/`curl`，覆蓋成功/失敗/逾時 |
| L2 | 整條 Phase 2 staging Pipeline | 沿用 `40-phase1-full` 的 `finally` 審計包，bundle 增加 `staging` 欄位 |

**審計包延伸**（讓 staging 也有跡可循）：

```json
{"schema":"modelops.run-bundle/v1","stage":"staging",
 "gate":{...}, "approval":{...},
 "staging":{"namespace":"ai-staging","model_url":"...","replicas":"1"},
 "access":{"grants":2},
 "benchmark":{"output_tokens_per_second":"...","requests_per_second":"...",
              "mean_ttft_ms":"...","mean_itl_ms":"..."},
 "registry":{"status":"updated","uri":"..."}}
```

## 9. 尚未實作的設計（TODO）

以下**不是**現行 pipeline 行為，只是尚未驗證或未來才需要：

| # | 項目 | 現況 | 何時做 |
|---|---|---|---|
| 1 | 真 GPU 資源規格 | simulated 沿用 sandbox；`replicas` / `cpu` / `memory` 已參數化 | 有 GPU 環境時調參 |
| 2 | benchmark 升級為阻斷 Gate + waiver | 目前 `benchmark-required=false`；`benchmark-required=true` 可讓失敗阻斷，但尚未實測，waiver 未實作 | 真模型數字有容量參考價值時 |
| 3 | 多次 run 指標離散度 / TTFT SLA | 單次 TTFT 波動大，尚未設 SLA | 有真實 SLA 需求時 |
| 4 | staging → production 晉級門 | 目前 Phase 1 approval 即推進 staging，沒有第二道門 | 真的需要 production 晉級時 |

---

## 10. 現行已驗證設計

### 10.1 唯一人工門在 Phase 1

Phase 1 full 的順序是：

```text
resolve → GATE1 → deploy → GATE2 → teardown → approval → handoff
```

- approval 在 GATE2 之後；GATE2 失敗不會進入 approval。
- approval 的語義是「批准推進 staging」；staging 不再設第二道 `wait-approval`。
- timeout／無回應 = 拒絕，fail-closed。
- approval 與 GATE2 證據都進 `handoff.json`；Phase 2 的 `verify-handoff` 會先驗這份交接檔。
- `wait-approval` 從 workspace 的 `security.json` 讀 GATE2 證據，不依賴 Task results，
  因為 `security-scan` 可能被 `when` 跳過。

### 10.2 GATE2 位置、teardown 與端點

- GATE2 在 Phase 1 的 deploy 之後、teardown 與 approval 之前。
- 正常路徑先執行 teardown；短路或失敗路徑由 `finally` 的 `teardown-fallback` 兜底。
- `run-teardown=false` 是刻意保留（staging 需要持續對外），兜底會尊重此參數。
- 端點由 `deploy-model` 的 `url-preference` 決定：
  - `cluster`：叢集內 Service TLS（`deploy-model` 預設）
  - `bridge`：沙箱明文跳板（Phase 2 pipeline 預設；EvalHub 驗不了 service-ca 憑證）
  - `external`：MaaS 網關（Phase 3 對外才用）
- 下游 `security-scan-garak`、`benchmark-guidellm` 只吃 `model-url`，不各自解析。
  這避免 GATE2 曾遇到的 MaaS 503 與 Service TLS 憑證問題。

### 10.3 Phase 2 A/B/C/D 現行實作

| 切片 | 現行設計 | 已驗證 |
|---|---|---|
| A `#10` deploy-staging | 複用 `deploy-model`；`ai-staging`；`replicas`/`cpu`/`memory` 可調；預設不拆除 | `Ready=True`、`cleanup=skipped` |
| B `#11` grant-access | `grant-model-access` + `modelops-model-viewer` 最小角色；只允許 `ai-` 前綴 ns；subjects 白名單 | `access-grants=2`；不可讀 log/secret |
| C `#12` benchmark | `benchmark-guidellm` 吃 pipeline 的 `model-url`；`benchmark-required=false`；數字寫入 bundle | `tps≈144`、`endpoint-source=pipeline` |
| D `#13` register | `register-model` 以 `PATCH` 更新同一筆 Registry；`model-name + run-id` 冪等；Registry 不可用時寫 S3 shadow | `id=3`/`v1`、`status=updated` |

收斂後的完整說明見 [`README.md`](../../pipeline/50-phase2-staging/README.md)，
逐項判據見 [`VERIFICATION.md`](../../pipeline/50-phase2-staging/VERIFICATION.md)。

### 10.4 刻意保留的邊界

- benchmark 在模擬器階段只記數字，不當門檻。
- staging 模型預設保留，不自動拆除。
- 不在 staging 重複 approval；等真的需要 staging → production 晉級再加門。
