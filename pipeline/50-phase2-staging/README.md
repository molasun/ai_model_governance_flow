# Phase 2 · Staging（已驗證的四個切片）

> 本檔是 **現況收斂**：Phase 2 到目前為止「實際在跑什麼、怎麼跑、判據是什麼、還有哪些限制」。
> 設計理由與決策過程見 [`../../docs/design/phase2-staging.md`](../../docs/design/phase2-staging.md)；
> 逐項驗收記錄見 [`VERIFICATION.md`](VERIFICATION.md)。

## 1. 定位

Phase 1 在沙箱（`ai-sandbox`）證明「模型可以上」，並由人批准推進。
Phase 2 把已批准的模型放進 staging（`ai-staging`），補上 **授權、效能基線、治理登記**，且**不自動拆除**。

```
Phase 1 ─────────────────────────────┐
  GATE1 → deploy → GATE2 → teardown   │
  → wait-approval（approved）         │  ← 「批准推進 staging」的授權在這一步
  → bundle + handoff.json             │  ← 機器可讀的交接檔（gate/security/approval）
                                      ▼
Phase 2 · phase2-staging ────────────────────────────────────────┐
  check-evalhub（token 預檢）                                    │
  → verify-handoff（取回 handoff.json 並逐項校驗）                 │  ← 沒有這一步就退回「人抄寫」
  → deploy-staging（deploy-model，ns=ai-staging，資源可調）        │
  → grant-access（grant-model-access，最小控制面角色）             │
  → benchmark（benchmark-guidellm，經 EvalHub）                   │
  → register-model（寫回 Model Registry）                        │
  finally: teardown-fallback（尊重 run-teardown=false）           │
         + upload-run-bundle（stage=staging）                     │
                                                                 ▼
                            Registry: <model> / <version> + 證據摘要
```

**Phase 2 不再設第二道人工門**（理由見 [`phase2-staging.md`](../../docs/design/phase2-staging.md) §10.1）：
Phase 1 尾端的 approval 就是推進授權。

## 2. 檔案

| 檔案 | 用途 |
|---|---|
| `phase2-staging-pipeline.yaml` | 四切片主流程 |
| `pipelinerun.yaml` | 觸發範例（含各參數註解） |
| `deploy-model`（`../10-phase1-sandbox/`） | **複用**；staging 只換 `model-namespace` 與資源參數 |
| `grant-model-access-task.yaml` | 切片 B：在 `ai-*` 命名空間建 RoleBinding |
| `rbac-model-viewer.yaml` | 切片 B 用的最小角色（只讀模型/Service/Pod 狀態） |
| `rbac-staging.yaml` | `ai-staging` ns + Role/RoleBinding（含 rolebindings 寫入權） |
| `register-model-task.yaml` | 切片 D：寫回 Registry，不可用時降級 shadow |
| `verify-handoff-task.yaml` | **交接校驗**：取回 Phase 1 的 `handoff.json`，比對 model / run-id / gate / approval |
| L1 契約測試 | 已移到 `local-validation/`（三個 Task；不在 repo） |

## 3. 怎麼跑

```bash
cd pipeline/50-phase2-staging

# 一次性（首次或改過定義）
oc apply -f rbac-model-viewer.yaml
oc apply -f rbac-staging.yaml
oc apply -f grant-model-access-task.yaml
oc apply -f register-model-task.yaml
oc apply -f ../10-phase1-sandbox/teardown-task.yaml
oc apply -f ../10-phase1-sandbox/deploy-model-task.yaml
oc apply -f ../40-phase1-full/upload-run-bundle-task.yaml
oc apply -f ../60-model-eval/benchmark-guidellm-task.yaml
oc apply -f ../70-garak-security/check-evalhub-token-task.yaml
oc apply -f phase2-staging-pipeline.yaml

# 每次跑前（跨日必做）
./scripts/refresh-evalhub-token.sh

# 跑
oc create -f pipelinerun.yaml
```

## 4. 關鍵參數

| 參數 | 預設 | 說明 |
|---|---|---|
| `model-namespace` | `ai-staging` | 目標命名空間（必須以 `ai-` 開頭才可授權） |
| `url-preference` | `bridge` | 評測由 EvalHub 發起，驗不了 service-ca 憑證 → 走明文橋 |
| `replicas` / `cpu-*` / `memory-*` | 空 = 沿用 `deploy-model` 內建 | 空值不改變既有行為 |
| `run-teardown` | `false` | staging **預設保留**；`true` 時 tasks 與 finally 都會拆 |
| `access-subjects` | 空 | 逗號分隔；`group:xxx` 表 Group。空 = 不授權任何人 |
| `access-role` | `modelops-model-viewer` | 只讀模型/Service/Pod 狀態；**不用內建 `view`** |
| `run-benchmark` / `benchmark-required` | `true` / `false` | 非阻斷：數字照記，不當門檻 |
| `bench-timeout-minutes` | `20` | 首次要含 adapter 鏡像冷拉（實測 7.4GB / 4 分鐘） |
| `model-version` | 空 = PipelineRun 名 | 填 `v1` 就固定一個語意化版本（重跑=更新那一筆） |
| `registry-url` | `https://user-registry-rest.apps.<cluster>` | **必須走 Route**：直連 ClusterIP 會被 NetworkPolicy 丟包 |
| `registry-required` | `false` | `true` = 寫不進 Registry 就讓 run 失敗 |
| `phase1-run-id` | 空 | `verify-handoff` 據此去 S3 取 `handoff.json` |
| `handoff-required` | `false` | `true` = 沒有交接檔或校驗不過就**不准進 staging**（正式環境建議開） |
| `require-human-approver` | `false` | `true` = 審批人不能是 `auto-approve`（測試捷徑的 decision 也是 approved） |
| `gate-result` / `approval-decision` | 空 | 僅在**沒有交接檔**時當 fallback；正常由 `verify-handoff` 從 `handoff.json` 帶入 |

## 5. 驗收判據（每項都有實測記錄）

| 切片 | 判據 | 實測 |
|---|---|---|
| 交接 | `handoff-verified=true`；`gate/approval` 取自 handoff 而非手抄 | ✅/待跑（`handoff-required=false` 時允許無據） |
| A 部署 | `LLMInferenceService Ready=True`；run 結束後**仍在** | ✅ `cleanup.status=skipped` |
| B 授權 | `access-grants=2`；被授權者 `get/list llminferenceservices=yes`、`pods --subresource=log=no`、`secrets=no` | ✅ 2026-11-19 |
| C 評測 | `benchmark.state=completed`、`tps>0`、`endpoint-source=pipeline`、`source=workspace` | ✅ tps≈144、ttft≈27ms |
| D 註冊 | `registry-status=registered/updated`；`gate_result`/`approval_decision` 有值 | ✅ `id=3`、`v1`、`status=updated` |

## 6. 證據落地

| 產物 | 位置 | 內容 |
|---|---|---|
| `bundle.json` | `s3://modelops-artifacts/runs/<model>/<run>/` | `stage=staging`、benchmark 段、registry 段、cleanup 段 |
| `registry-record.json` | 同上 | 註冊結果（含 `status`、`model_id`、`phase1_run_id`、benchmark 摘要） |
| Registry 條目 | `user-registry` | model + version，`description` 帶 `[staging] run_id=… gate=… approval=… tps=… benchmark_uri=…` |

## 7. 已知限制（都是平台能力，不是流程缺陷）

| 限制 | 影響 | 目前做法 |
|---|---|---|
| Registry **沒有 DELETE**（405），只有 Archive | 測試條目清不掉（如 `opt-125m-smoke`）；`Archive` 需先歸檔底下 version | Task 只寫不刪；測試用可識別名稱 |
| `customProperties` 不可用（400 `metadataType not found`） | 證據只能塞 `description` 字串，不可查詢 | 已寫入 `key=value` 串；待 Registry 升級再切回 |
| `PUT` 不支援（405），**`PATCH` 可用** | 更新採 merge，version id 不變 | 已在 `register-model` 實作；PATCH 失敗則記 `unchanged` 且不失敗 |
| **用 `v1` 會覆寫歷史** | Registry 只看得到「最新一次 run」的數字；歷次演變只在 S3 bundle | 需要「每 run 一筆」就把 `model-version` 留空（用 run-id） |
| 明文橋 | 評測/紅隊都走明文入口 | `endpoint_kind=sandbox-plain-bridge` 已標記為過渡；Phase 3 前應換受信憑證 |
| `ai-staging` 無 NetworkPolicy | 橋對整個叢集可達 | 你目前選擇不加（複雜度考量）；風險已記錄 |
| 無 GPU advisor | 資源規格全由人填 | 見 §8 |

## 8. 未做的部分（刻意）

| 項目 | 狀態 | 理由 |
|---|---|---|
| GPU advisor `admit` | 未做 | 現階段模型是 `simulated`（0 GPU），沒有准入問題；等切真模型時再加 |
| GPU advisor `rightsize` | 未做 | 需要真 GPU 的 benchmark 數據才有意義（本階段數字來自模擬器） |
| #11 授權到 Dashboard 群組 | 部分 | 目前只給 RoleBinding；RHOAI Dashboard 的群組可見性未接 |
| MaaS 對外（Phase 3） | 未做 | 屬 Phase 3：`MaaSModelRef` + AuthPolicy + Subscription |
| Registry `state=ARCHIVED` | 未做 | 需要 PATCH 改 `state`；等有「下架」需求再做 |

## 9. 與其他階段的接口

| 接口 | 方向 | 內容 |
|---|---|---|
| `handoff.json`（`s3://…/runs/<model>/<phase1-run>/`） | Phase 1 → Phase 2 | Phase 1 尾端自動產出；Phase 2 的 `verify-handoff` 取回並校驗（**已消除人工抄寫**） |
| `handoff-verified.json` | Phase 2 內 | 校驗結果落審計包；bundle 的 `handoff` 段可查 |
| `deploy-model.results.model-url` | Phase 2 內 | benchmark 直接吃它（`endpoint-source=pipeline`） |
| `benchmark.json` | Phase 2 內 | register 與 bundle 都從 workspace 讀，不依賴 Task results |
| Registry 條目 | Phase 2 → Phase 3 | Phase 3 以 `<model>/<version>` 為準做對外發佈 |

## 10. L1 契約測試（維護者本機）

三個 Task 的 L1 契約測試已移到 `local-validation/`，不在 repo。
用戶流程請直接套用 Task/Pipeline，並用叢集 run 驗證。
