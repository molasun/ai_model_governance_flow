# Phase 1 · Sandbox

## 1. 目標與範圍

Phase 1 要證明一件事：

> 一個模型在進入 staging 之前，必須先通過合規掃描、沙箱部署、紅隊掃描與人工批准，
> 而且整個過程留下可追溯的審計包。

包含：

- 沙箱 namespace 隔離
- GATE1：Trivy 合規／漏洞掃描 + waiver 例外
- 沙箱部署（KServe / vLLM）
- GATE2：garak 紅隊 ASR
- teardown 與 finally 保證清理
- 人工審批（ConfigMap / 外部 API 雙後端）
- run bundle 與 `handoff.json`

不包含：

- Phase 2 staging 的 benchmark 與 Registry 登記
- Phase 3 MaaS 發佈與護欄

## 2. 完整驗證位置

| 階段 | 目錄 | 內容 |
|---|---|---|
| M0 | `pipeline/00-infra/` | Tekton 基建 |
| M1 | `pipeline/10-phase1-sandbox/` | sandbox 最小閉環 |
| M2 | `pipeline/20-phase1-scan/` | GATE1 掃描 |
| M3 | `pipeline/30-phase2-approval/` | 人工門禁 |
| S2 | `pipeline/40-phase1-full/` | 整合成完整 Phase 1 |

歷史上的順序是「先平台層、再 Tekton」

## 3. 流程

```text
resolve-model
  → compliance-scan（GATE1）
  → deploy-model
  → security-scan（GATE2 / garak）
  → teardown
  → wait-approval（HITL）
  → finally: teardown-fallback + upload-run-bundle
       → s3://<bucket>/runs/<model>/<run-id>/
```

順序理由：

- GATE2 需要活的 endpoint，所以在 deploy 之後。
- 人工審批批准的是「推進到 staging」，放在 teardown 之後，避免為了一個可能被拒絕的決定佔著沙箱。
- `finally` 一定執行，所以失敗路徑也會留下審計包。

## 4. Gates 與 fail-closed

| Gate | 判定 | 失敗行為 |
|---|---|---|
| GATE1 | Trivy 掃描 + waiver 例外 + `scan-status` | 超標且無 waiver → 停在上游，不部署 |
| GATE2 | garak ASR ≤ 門檻 | 超標或掃描失敗 → 不進入審批 |
| 人工門禁 | approved / rejected / timeout / invalid | 非 approved → 不產生可晉級的 handoff |

設計原則是「**不能把不確定當成通過**」：

- 掃描失敗不是 0 漏洞。
- GATE2 取不到 ASR 不是安全。
- 沒有 approver 的 approved 不算批准。
- 舊 run 的審批 ConfigMap 殘留不算本次批准。

## 5. 關鍵設計決策

### 5.1 為什麼用 ConfigMap 當模型定義來源

沙箱階段要能快速替換模型與來源，不把模型定義寫死在 Pipeline 參數裡。
ConfigMap 讓同一個 Task 可以吃不同模型，也讓 run 的輸入可追溯。

### 5.2 為什麼沙箱走叢集內明文橋，不走 MaaS

沙箱要驗證的是「模型本身能不能跑」，不是「MaaS 入口能不能通」。
走叢集內 Service 可以避開 Gateway / AuthPolicy / Subscription 的變數；
MaaS 對外入口留到 Phase 3。

### 5.3 為什麼 teardown 放 `finally`

Tekton 的失敗是短路的：Task 失敗後，後續 Task 不會建立。
如果把清理放在 `tasks` 最後，最需要清理的失敗路徑反而不會清。
`finally` 的 `teardown-fallback` 與正常 `teardown` 共用同一個 Task，避免兩份刪除邏輯。

### 5.4 為什麼 approval 放在 Phase 1 尾端

批准的是「這個模型可以進 staging」，不是「這個模型可以部署到沙箱」。
沙箱本來就允許失敗與重跑；把審批放在最後，才不會為了等一個可能被拒絕的決定而占資源。

### 5.5 為什麼審批單綁 `plan-id`

審批 ConfigMap 可能跨 run 殘留。`plan-id` 必須等於 PipelineRun 名，
否則視為舊審批，不能讓新 run 直接通過。

## 6. 驗證矩陣

Phase 1 的完整驗證不是只看 `Succeeded`，而是四種結局都要跑：

| 情境 | 預期 |
|---|---|
| A 核准 | 全鏈路成功，`handoff.json` 可被 Phase 2 驗證 |
| B 拒絕 | 停在 `wait-approval`，下游不建立，bundle 仍有 approval=rejected |
| C GATE2 擋下 | 停在 `security-scan`，不進入審批，`cleanup.status=torn-down` |
| D 逾時 | `wait-approval` timeout，下游不建立，bundle 留證 |

另外要驗：

- GATE1 超標且無 waiver → 不部署
- GATE1 掃描失敗 → 不能假通過
- 部署失敗 → `finally` 仍清理並上傳 bundle
- `bundle-required=true` 時上傳失敗要讓 run 失敗

## 7. 已知限制

- 沙箱只驗證推論可用與紅隊分數，不代表 staging 的容量／延遲。
- GATE2 的證據是分數加逐個 probe，沒有原始 garak 報告。
- 人工審批是 Phase 1 的唯一授權點；approval API 的可用性會影響流程。
- 沙箱資源與 PVC 需要 cleanup；量大時要注意 namespace 配額。
- 這些限制保留在 Phase 1 的 VERIFICATION，不在本文重複操作細節。

## 8. 與 Phase 2 / Phase 3 的集成點

| 介面 | 內容 |
|---|---|
| `handoff.json` | Phase 1 產出，Phase 2 `verify-handoff` 讀取並比對 model / run-id / gate / approval |
| `bundle.json` | `stage=sandbox` 的審計包，Phase 2 可追溯 |
| `approval-record.json` | 人工批准／拒絕的機器可讀證據 |
| `security.json` | GATE2 的 ASR 與 probe 摘要 |
| Registry | Phase 1 不寫 Registry（Phase 2 才 register） |

來源：

- [`../../pipeline/10-phase1-sandbox/README.md`](../../pipeline/10-phase1-sandbox/README.md)
- [`../../pipeline/20-phase1-scan/README.md`](../../pipeline/20-phase1-scan/README.md)
- [`../../pipeline/30-phase2-approval/README.md`](../../pipeline/30-phase2-approval/README.md)
- [`../../pipeline/40-phase1-full/README.md`](../../pipeline/40-phase1-full/README.md)
- [`../../pipeline/40-phase1-full/VERIFICATION.md`](../../pipeline/40-phase1-full/VERIFICATION.md)
- [`../../pipeline/README.md`](../../pipeline/README.md)
- [`history.md`](history.md)
