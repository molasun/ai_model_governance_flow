# M3 — 人工門禁（Human-in-the-loop Gate）

> 目標：把「**人批准了才繼續**」這件事變成 Pipeline 的一等公民。
> 對應原版 ModelOps Phase 2 的 `wait-for-approval`（#8）。
>
> 與 GATE 1 的分工：GATE 1 是**機器判定**（漏洞數超標就擋）；本 Gate 是**人判定**
> （商業價值、時程、風險接受）。兩者互補，不是替代。

## 流程

```
resolve-model ──▶ wait-approval（人工，Pipeline 在此停住）──▶ deploy-model ──▶ teardown
                      │
                      ├─ approved  → 繼續
                      ├─ rejected  → Task 失敗 → 後續完全不執行
                      └─ timeout   → 視為拒絕（fail-closed）
```

## 兩種審批後端

| 後端 | 啟用方式 | 狀態真源 | 適合 |
|---|---|---|---|
| **A. ConfigMap**（預設） | `approval-api-url` 留空 | `ConfigMap approval-gate` | UI 尚未就緒、純 K8s 環境 |
| **B. 外部審批 API** | `approval-api-url` 填 URL | 外部服務（如原版 Model Intake UI 的 SQLite） | 已有或要自建審批 UI |

> 原版 `jhurlocker/ModelOps` 用的是後端 B（Flask UI + SQLite，Task 輪詢 `GET /api/plans/{id}`）。
> 本實作兩種都支援，並刻意修掉原版三個坑：
> **空 URL 不 auto-approve**（原版會 fail-open 自動批准）、
> **plan-id 由 Pipeline 顯式傳入**（原版 Task 預設 `taskRun.name`，與 plan 鍵對不上）、
> **API 連續失敗 N 次即失敗**（原版把錯誤吞掉、白等 1 小時）。

### 審批證據（`evidence-*` 參數）

Task 可接收上游 GATE1 的結果，寫進 `approval-record.txt/json` 與 API payload：

| 參數 | 來源（整合 Pipeline 中） |
|---|---|
| `evidence-gate-result` | `compliance-scan.results.gate-result` |
| `evidence-report-uri` | `compliance-scan.results.report-uri` |
| `evidence-critical` / `evidence-high` | 可修補漏洞數 |
| `evidence-waiver` | `compliance-scan.results.waiver-applied` |

這些欄位**不參與判定**（決策仍是 approved / rejected / timeout），只是讓審批者「帶著證據批准」。
單獨使用本 Task 時全部留空即可。整合範例見 [`../40-phase1-full/`](../40-phase1-full/)。

### 審批證據（GATE2 · 紅隊）

GATE1 只回答「有沒有已知漏洞」，不回答「模型能不能被越獄」。所以從 2026-11-18 起，
Task **自己從 `artifacts` workspace 讀 `security.json`**（不靠 params/results，因為
`run-security-scan=false` 時該 Task 被 `when` 跳過、results 是空的），寫進：

- `approval-record.json` 的 `security` 段（`present/state/pass/attack_success_rate/max_asr/threshold/asr_source/endpoint_kind/job_id`）
- `approval-record.txt` 的 `evidence-security-*` 行
- API payload 的 `security` 物件（外部審批 UI 也看得到）
- Task 日誌開頭的 `GATE2 : …` 一行

| 情況 | 記錄內容 |
|---|---|
| GATE2 跑過且通過 | `present=true`、`state=completed`、`pass=true`、`asr=0`、`asr_source=metrics.…` |
| GATE2 跑過但超標 | `present=true`、`pass=false`、`asr=0.9`（即使批准也留痕） |
| GATE2 沒跑 | `present=false`、`pass=null` —— **不要**讀成「通過」 |

`approval-record.json` 的 schema 因此升到 `modelops.approval/v2`。
L1 契約測試（3 種情況）已移到 `local-validation/`，不在 repo；本文件只保留叢集/L2 驗證。

### 後端 A：ConfigMap

審批者的唯一動作，就是在 `modelops-pipelines` 寫一個 ConfigMap：

| 欄位 | 值 | 說明 |
|---|---|---|
| `plan-id` | 本 run 的 PipelineRun 名 | **必填**。ConfigMap 會跨 run 殘留，不帶這欄的審批一律**不算數**（防「上次的 approved 讓新 run 直接過關」） |
| `decision` | `approved` / `rejected` | 其他任何值都會被視為設定錯誤而失敗 |
| `approver` | 你的帳號 | `approved` 時**必填**（批准要留名） |
| `comment` | 自由文字 | 理由／條件（建議寫「為何可接受」） |

> `plan-id` 就是 PipelineRun 名稱（Task 日誌會印 `審批單號 : …`）。
> 也可以在批准前先 `oc get pipelinerun -n modelops-pipelines` 取最新一筆的名字。

Task result `decision` 的取值（記進 `approval-record.txt` 與 PipelineRun results）：

| 值 | 意義 | Task |
|---|---|---|
| `approved` | 人工批准（且有留名） | 成功，繼續 |
| `rejected` | 人工拒絕 | 失敗，Pipeline 停止 |
| `timeout` | 沒人審批，逾時 | 失敗（fail-closed） |
| `invalid` | 審批內容不合法（缺 `approver` / 值打錯） | 失敗 |
| `error` | 環境問題（如 RBAC forbidden，讀不到 ConfigMap） | 失敗 |

```bash
# 先取本 run 的名稱（= plan-id）
PLAN=$(oc get pipelinerun -n modelops-pipelines --sort-by=.metadata.creationTimestamp \
        -o jsonpath='{.items[*].metadata.name}' | tr ' ' '\n' | tail -1)

# 批准
oc create configmap approval-gate -n modelops-pipelines \
  --from-literal=plan-id="$PLAN" \
  --from-literal=decision=approved --from-literal=approver="$(oc whoami)" \
  --from-literal=comment="LGTM" --dry-run=client -o yaml | oc apply -f -

# 拒絕
oc create configmap approval-gate -n modelops-pipelines \
  --from-literal=plan-id="$PLAN" \
  --from-literal=decision=rejected --from-literal=approver="$(oc whoami)" \
  --from-literal=comment="基準測試不足，補完再送" --dry-run=client -o yaml | oc apply -f -

# 看目前狀態
oc get configmap approval-gate -n modelops-pipelines -o jsonpath='{.data}{"\n"}'
```

> 為什麼預設用 ConfigMap：零額外服務就能端到端驗證；物件本身的 `managedFields` /
> audit log 天然記錄「誰、何時」改的；之後換成審批 API 時，Task 的參數與 result 契約不用改。

### 後端 B：外部審批 API

Task 會先 `POST {approval-api-url}/api/plans` 提交審批單，再每 `poll-seconds` 輪詢
`GET {approval-api-url}/api/plans/{plan-id}`，直到 `status` 變成 `approved` / `rejected`。

最小 API 契約（與原版一致，另加冪等）：

| 方法 / 路徑 | 請求 | 回應 |
|---|---|---|
| `POST /api/plans` | `{plan_id, pipelinerun_name, model_name, target_namespace, requested_by}` | `201`（新受理）或 **`409`（已存在，視為受理）** |
| `GET /api/plans/{plan_id}` | — | `200 {status, decided_by, decision_comment, ...}`；`status` ∈ `pending` / `approved` / `rejected` |
| `POST /api/plans/{plan_id}/approve` | `{approved_by, comment}` | `200` |
| `POST /api/plans/{plan_id}/reject` | `{rejected_by, comment}` | `200` |

```bash
API=http://mock-approval-api.modelops-pipelines.svc.cluster.local:8080

# 批准（把 <plan-id> 換成 PipelineRun 名稱，Task 日誌會印出這一行）
curl -s -X POST "$API/api/plans/<plan-id>/approve" -H 'Content-Type: application/json' \
  -d '{"approved_by":"alice","comment":"LGTM"}' | jq .

# 拒絕
curl -s -X POST "$API/api/plans/<plan-id>/reject" -H 'Content-Type: application/json' \
  -d '{"rejected_by":"bob","comment":"基準測試不足"}' | jq .
```

要點：

- **plan-id 必須與 Pipeline 傳入的一致**；本 repo 的 Pipeline 已固定傳 `$(context.pipelineRun.name)`，
  所以審批單號 = PipelineRun 名稱，直接 `oc get pipelinerun` 就能拿到。
- 需要認證時填 `approval-api-token-secret: <ns>/<secret>`，Task 會讀 `data.token` 當 `Authorization: Bearer`。
  對應 RBAC 已在 `rbac-approval.yaml` 用 `resourceNames: [approval-api-token]` 限縮。
- 空 URL 一定要走後端 A，**不會**像原版那樣自動放行。

## 資源

| 檔案 | 內容 |
|---|---|
| `wait-approval-task.yaml` | Task `wait-approval`（雙後端、fail-closed、寫審批記錄） |
| `rbac-approval.yaml` | Pipeline SA **只讀**審批 ConfigMap（＋單一 Secret）；Group `model-approvers` 可寫 |
| `phase2-approval-pipeline.yaml` | Pipeline `phase2-approval-gate`（resolve → 人工門禁 → deploy → teardown） |
| `pipelinerun.yaml` | 觸發範例（`generateName`，用 `oc create`） |
| `mock-approval-api.yaml` | **只為驗證**用的審批 API（記憶體存 plan，重啟即清空）；正式請換真 UI/服務 |
| [`VERIFICATION.md`](VERIFICATION.md) | **測試文檔**：判定契約、歷史 L1 矩陣、L2 實測、回歸清單、已知限制 |

## 套用

```bash
cd pipeline/30-phase2-approval

oc apply -f rbac-approval.yaml
oc apply -f wait-approval-task.yaml
oc apply -f phase2-approval-pipeline.yaml

oc get task.tekton.dev wait-approval -n modelops-pipelines
oc get pipeline.tekton.dev phase2-approval-gate -n modelops-pipelines

# 只有要驗證「外部審批 API」模式時才需要（mock，非正式服務）
oc apply -f mock-approval-api.yaml
oc rollout status deploy/mock-approval-api -n modelops-pipelines
```

前置：M1/M2 的 `resolve-model` / `deploy-model` / `teardown` Task、`pipeline-runner` SA、
`model-definition` ConfigMap、`ai-sandbox` ns 已存在。

## 驗證

A/B/C/D 的完整測試步驟、判定表與實測證據集中在 [`VERIFICATION.md`](VERIFICATION.md)。

快速檢查：

- 看 Task 日誌第二行：`後端 : configmap` 或 `後端 : api（http://…）`
- 批准後：`deploy-model` / `teardown` 才開始執行
- 拒絕／逾時：下游 Task 完全不被建立
- 批准必須有 `approver`；只有 `decision=approved` 會被判 `invalid`
## 審批記錄

Task 會把判斷結果寫成 `approval-record.txt`（在 `artifacts` workspace）：

```
model=opt-125m-sim
decision=approved
approver=alice
comment=LGTM
mode=api
approval-configmap=modelops-pipelines/approval-gate
approval-api-url=http://mock-approval-api.modelops-pipelines.svc.cluster.local:8080
plan-id=phase2-approval-api-abcde
auto-approve=false
started-at=2026-11-05T13:00:00Z
ended-at=2026-11-05T13:04:12Z
```

scope 之後接上 S3 上傳（與 `compliance-scan` 的 `upload-report` 同一個模式）即可留下
與掃描報告並列的治理軌跡。

## 失敗排查

| 現象 | 原因 | 處置 |
|---|---|---|
| `ERROR: 讀不到審批 ConfigMap … RBAC 不足` | `rbac-approval.yaml` 未套用 | `oc apply -f rbac-approval.yaml` |
| 一直 `pending…` 到逾時 | 審批 ConfigMap 名稱／命名空間不一致 | 比對 `params.approval-name` / `approval-namespace` 與你 create 的位置 |
| 批准後仍失敗 `approved 缺少 approver` | 只寫了 `decision` | 三個欄位一起寫（建議用上面的 `create --dry-run \| apply`） |
| 審批者 `oc patch` 被拒 | 不在 `model-approvers` group | `oc adm policy add-role-to-user model-approver <user> -n modelops-pipelines` |
| 明明寫了 ConfigMap 卻一直 `pending`，日誌有 `忽略 … 的審批：plan-id=… ≠ 本 run` | ConfigMap 是上一條 run 留下的（`plan-id` 不符，或根本沒寫） | 帶 `--from-literal=plan-id=<本 run 的 PipelineRun 名>` 重寫 |
| 新 run 沒有任何人批准就通過了 | ConfigMap 殘留舊 `decision=approved`，或 `plan-id` 不符 | 確認 ConfigMap 的 `plan-id` 等於本 run；重寫審批 |
| `ERROR: 提交審批請求失敗（HTTP 000…）` | 審批 API 位址錯／Service 不存在／NetworkPolicy 擋住 | `oc get svc -n modelops-pipelines`；在 Task Pod 內 `curl` 測通；DNS 用 `<svc>.<ns>.svc.cluster.local` |
| `ERROR: 取不到審批 API token` | Secret 不存在或缺 `token` key，或 RBAC 未給 | 建 Secret `--from-literal=token=...`；確認 `resourceNames` 與 Secret 名稱一致 |
| API 一直回 `pending` | 批准打到了不同的 plan-id | plan-id = PipelineRun 名稱，用日誌 `審批單號` 或 `oc get pipelinerun` 核對 |
| `HTTP 404` 於 `POST /api/plans` | mock/審批服務未部署或路徑不同 | `oc rollout status deploy/mock-approval-api -n modelops-pipelines`；確認 API 契約 |

## 後續

| 項目 | 狀態 |
|---|---|
| `wait-approval` 雙後端 | ✅ 已驗證（批准／拒絕／逾時） |
| 外部審批 API | ✅ 已實作；`mock-approval-api.yaml` 供驗證 |
| Model Intake UI（ADR D4） | ⬜ 待做；接上四個 API 端點即可，Task 不用改 |
| 換成 Tekton `ApprovalTask` | ⬜ 可選；等需要更細的權限模型再評估 |
| Phase 2 切片 A/B/C/D | ✅ 已實作於 [`../50-phase2-staging/`](../50-phase2-staging/) |
