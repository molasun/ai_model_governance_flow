# 人工門禁（wait-approval）測試文檔

> 範圍：`pipeline/30-phase2-approval/` 的 `wait-approval` Task 與 `phase2-approval-gate` Pipeline。
> 目的：固定「測什麼、怎麼測、什麼算過」，讓任何人改了 Task 之後能照表回歸，不必重新想一遍。
>
> **L1 腳本已移出 repo**：L1 契約測試在 `local-validation/`，不在 repo；
> 本文件的 L1 矩陣是歷史紀錄，現行用戶流程請看 L2 段落。

## 1. 測試分層

| 層 | 環境 | 依賴 | 目的 | 速度 |
|---|---|---|---|---|
| **L1 邏輯層** | 本機 bash | 假 `oc`（回應 ConfigMap）、真 HTTP mock（`mock-approval-api.yaml` 的 `server.py`） | 驗證決策分支與退出碼，不碰叢集 | 秒級 |
| **L2 端到端** | 叢集 `modelops-pipelines` | Tekton、`pipeline-runner` SA、`model-definition`、`ai-sandbox` | 驗證「Pipeline 真的停住 / 真的擋住下游」 | 分鐘級 |

原則：**決策分支用 L1 全覆蓋，叢集只跑關鍵路徑**（A/B/D 各一次），避免每次改動都要等 Pod。

## 2. 判定契約（測試的 oracle）

Task 只有一個出口：`decision` + 退出碼。

| decision | 退出碼 | 下游 `deploy-model` | 觸發條件 |
|---|---|---|---|
| `approved` | 0 | 執行 | 審批結果 approved，且 `approver`/`decided_by` 非空 |
| `rejected` | 1 | 不執行 | 審批結果 rejected |
| `timeout` | 1 | 不執行 | 超過 `timeout-seconds` 仍無結果（含 ConfigMap 不存在） |
| `invalid` | 1 | 不執行 | approved 但沒留名；或狀態值是 `approve`/`ok`/`yes` 等非法值 |
| `error` | 1 | 不執行 | RBAC forbidden、取不到 token、提交失敗、API 連續失敗達 `api-fail-threshold` |

補充契約：
- `auto-approve=true` → `approved`（approver=`auto-approve`），**僅自測**。
- 重複提交同一 `plan-id` → `HTTP 409` 視為已受理，**不失敗**。
- 審批單號（plan-id）= PipelineRun 名稱（Pipeline 固定傳 `$(context.pipelineRun.name)`）。

## 3. 流程

```
                 ┌──────────────── ConfigMap 後端（approval-api-url 空）────────────────┐
resolve-model ─▶ │ 輪詢 oc get configmap approval-gate .data.{decision,approver,comment} │ ─┐
                 └──────────────────────────────────────────────────────────────────────┘  │
                 ┌──────────────── 外部審批 API 後端（approval-api-url 非空）────────────┐  │
                 │ POST /api/plans（201/409）→ 輪詢 GET /api/plans/{plan-id}              │ ─┤
                 └──────────────────────────────────────────────────────────────────────┘  │
                                                                                           ▼
                                            decision=approved ──▶ deploy-model ──▶ teardown
                                            decision≠approved ──▶ Task 失敗（下游不建立）
```

兩種後端共用同一段「決策 → 記錄 → 退出碼」邏輯，所以 L1 的判定表對兩者都適用。

## 4. L1 測試矩陣（本機，已於 2026-11-05/06 執行）

執行方式：抽出 YAML 的 `script: |` 區塊、替換 Tekton 變數（`$(params.*)`、`$(results.*.path)`、
`$(workspaces.*.path)`）後直接 `bash` 執行；ConfigMap 模式用假 `oc`、API 模式用
`mock-approval-api.yaml` 的 `server.py`（`PORT` 可換）。

| # | 後端 | 輸入 | 期望 exit | 期望 decision | 實測 |
|---|---|---|---|---|---|
| 1 | API | 外部 `POST /approve {approved_by: alice}` | 0 | approved（alice） | ✅ |
| 2 | API | 外部 `POST /reject {rejected_by: bob}` | 1 | rejected | ✅ |
| 3 | API | 無人審批，`timeout-seconds=4` | 1 | timeout | ✅ |
| 4 | API | 同 plan-id 先提交一次（409） | 1 | timeout（先受理，再等） | ✅ |
| 5 | API | `approval-api-url` 指向不存在位址 | 1 | error（提交失敗） | ✅ |
| 6 | API | 提交成功後把 API 殺掉，`api-fail-threshold=2` | 1 | error（連續 2/2） | ✅ |
| 7 | ConfigMap | `decision=approved, approver=carol` | 0 | approved（carol） | ✅ |
| 8 | ConfigMap | `oc get` 回 forbidden | 1 | error（fail fast） | ✅ |
| 9 | ConfigMap | `decision=approved` 無 approver | 1 | invalid | ✅ |
| 10 | ConfigMap | `decision=approve`（打錯） | 1 | invalid | ✅ |
| 11 | 任一 | `auto-approve=true` | 0 | approved（auto-approve） | ✅ |
| 12 | ConfigMap | ConfigMap 的 `plan-id` 不是本 run（跨 run 殘留） | 1 | timeout（忽略該審批，且日誌說明原因） | ✅ |

L1 通過標準：**退出碼與 decision 都對**；不是只看「有沒有失敗」——`timeout` 與 `rejected`
都是失敗，但語義不同，錯一個就是治理語義錯了。

## 5. L2 叢集驗證（實測通過）

前置：

```bash
cd pipeline/30-phase2-approval
oc apply -f rbac-approval.yaml -f wait-approval-task.yaml -f phase2-approval-pipeline.yaml
# 只有 API 模式需要
oc apply -f mock-approval-api.yaml && oc rollout status deploy/mock-approval-api -n modelops-pipelines
```

### 5.1 ConfigMap 後端（A/B/C）

| 情境 | 操作 | 判據 | 實測 |
|---|---|---|---|
| A 批准 | `oc create -f pipelinerun.yaml` → 寫 `decision=approved, approver=$(oc whoami)` | 日誌 `後端 : configmap` → `APPROVED by …`；`deploy-model`/`teardown` 在批准**之後**才跑 | ✅ 2026-11-06 |
| B 拒絕 | 同上 → 寫 `decision=rejected` | `REJECTED by … → Pipeline 停止`；`oc get taskrun` 只有 resolve + wait-approval | ✅ 2026-11-06 |
| C 逾時 | `approval-timeout-seconds=60`，什麼都不做 | `TIMEOUT: 60s 內沒有審批結果 → 視為拒絕`；decision=timeout | ✅ |

### 5.2 外部審批 API 後端（D）

觸發時帶 `approval-api-url=http://mock-approval-api.modelops-pipelines.svc.cluster.local:8080`，
以下為 D1–D6 操作與判據：

1. 日誌 `後端 : api（http://…）`、`審批單號 : phase2-approval-api-xxxxx`（= PipelineRun 名）、`提交 : HTTP 201`
2. 外部 `/approve` 後：`APPROVED by alice｜comment=LGTM`，`deploy-model` 接著執行
3. `/reject` 後：`REJECTED by bob → Pipeline 停止`，下游不執行
4. results：`approval-decision=approved|rejected`、`approver=<決策者>`

**D1 — 觸發 API 模式**

```bash
oc create -f - <<'EOF'
apiVersion: tekton.dev/v1
kind: PipelineRun
metadata:
  generateName: phase2-approval-api-
  namespace: modelops-pipelines
spec:
  pipelineRef:
    name: phase2-approval-gate
  taskRunTemplate:
    serviceAccountName: pipeline-runner
  workspaces:
    - name: model-src
      configMap:
        name: model-definition
    - name: artifacts
      emptyDir: {}
  params:
    - name: approval-api-url
      value: "http://mock-approval-api.modelops-pipelines.svc.cluster.local:8080"
    - name: approval-timeout-seconds
      value: "300"
    - name: run-teardown
      value: "true"
EOF
```

**D2 — 確認走 API 模式**

```bash
oc logs -f -n modelops-pipelines -l tekton.dev/pipelineTask=wait-approval
# 後端     : api（http://mock-approval-api...:8080）
# 審批單號 : phase2-approval-api-xxxxx
# 提交     : HTTP 201
```

**D3 — 從外部批准**

```bash
PLAN=$(oc get pipelinerun -n modelops-pipelines --sort-by=.metadata.creationTimestamp \
        -o jsonpath='{.items[*].metadata.name}' | tr ' ' '\n' | tail -1)
API=http://mock-approval-api.modelops-pipelines.svc.cluster.local:8080

oc exec deploy/mock-approval-api -n modelops-pipelines -- \
  python -c "import urllib.request;print(urllib.request.urlopen('http://127.0.0.1:8080/api/plans').read().decode())"

oc exec deploy/mock-approval-api -n modelops-pipelines -- \
  python -c "import urllib.request,json;req=urllib.request.Request('http://127.0.0.1:8080/api/plans/$PLAN/approve',data=json.dumps({'approved_by':'alice','comment':'LGTM'}).encode(),headers={'Content-Type':'application/json'});print(urllib.request.urlopen(req).read().decode())"
```

判據：`APPROVED by alice｜comment=LGTM`，`deploy-model` 接著執行。

**D4 — 冪等**

同一 `plan-id` 再提交會拿到 `HTTP 409`；Task 印 `提交 : HTTP 409（plan 已受理）` 並繼續等待，不失敗。

**D5 — API 不可用 fail-fast**

把 `approval-api-url` 指到不存在的服務，並設 `api-fail-threshold=3`：

```bash
# 省略重複的 PipelineRun 內容，只改兩個 params
- name: approval-api-url
  value: "http://no-such-api.modelops-pipelines.svc.cluster.local:8080"
- name: api-fail-threshold
  value: "3"
```

判據：`ERROR: 提交審批請求失敗（HTTP 000…）` → `decision=error`，Task 立刻失敗。

**D6 — 批准必須留名**

ConfigMap 只寫 `decision=approved`、不寫 `approver` → `decision=invalid`，
`deploy-model` 不執行。

> 實測結論（2026-11-06）：**ConfigMap 與 API 兩種後端皆通過**，且拒絕路徑都不會觸發部署。

## 6. 回歸清單（改動 `wait-approval` 後必跑）

- [ ] L1 #1 / #2（批准、拒絕）— 決策主幹
- [ ] L1 #3（逾時）— **fail-closed 的核心**
- [ ] L1 #9（approved 無 approver）— 防「無名批准」
- [ ] L1 #8（forbidden）— RBAC 壞掉時不能傻等
- [ ] L1 #6（API 掛掉 fail-fast）— 防白等
- [ ] L1 #12（舊 run 的審批不算數）— 防「沒人批准就通過」
- [ ] L2 情境 B（拒絕）— 確認下游真的沒被建立，而不只是「失敗」

## 7. 已知限制（測試無法覆蓋的部分）

| 限制 | 影響 | 備註 |
|---|---|---|
| L1 用替換變數的方式跑腳本 | 與 Tekton 的變數展開可能不同（如 `$(context.*)`） | 所以 L2 一定要跑一次 |
| Pod 被驅逐 / TaskRun 取消 | results 可能為空，`decision` 讀不到 | 下游需容忍空值；審計靠 S3 記錄補 |
| mock API 重啟即清空 | 不適合長時間審批測試 | 正式請接有持久化的審批服務 |
| 非 ASCII 審批意見 | 依 API 是否回傳 escaped unicode | 本 repo 的 mock 用 `ensure_ascii=False`；第三方服務需自行確認 |
| ConfigMap 跨 run 殘留 | 舊審批會被新 run 誤用 | 已用 `plan-id` 綁定；審批指令必須帶 `--from-literal=plan-id=<PipelineRun 名>` |
