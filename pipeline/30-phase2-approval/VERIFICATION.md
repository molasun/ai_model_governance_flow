# 人工門禁（wait-approval）測試文檔

## 1. 判定契約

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

## 2. 流程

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

兩種後端共用同一段「決策 → 記錄 → 退出碼」邏輯。

## 3. 集群驗證

前置：

```bash
cd pipeline/30-phase2-approval
oc apply -f rbac-approval.yaml -f wait-approval-task.yaml -f phase2-approval-pipeline.yaml

# 只有 API 模式需要
oc apply -f mock-approval-api.yaml && oc rollout status deploy/mock-approval-api -n modelops-pipelines
```

## 4. 後端測試

### 4.1 ConfigMap 後端（A/B/C）

| 情境 | 操作 | 判據 |
|---|---|---|
| A 批准 | `oc create -f pipelinerun.yaml` → 寫 `decision=approved, approver=$(oc whoami)` | 日誌 `後端 : configmap` → `APPROVED by …`；`deploy-model`/`teardown` 在批准**之後**才跑 |
| B 拒絕 | 同上 → 寫 `decision=rejected` | `REJECTED by … → Pipeline 停止`；`oc get taskrun` 只有 resolve + wait-approval |
| C 逾時 | `approval-timeout-seconds=60`，什麼都不做 | `TIMEOUT: 60s 內沒有審批結果 → 視為拒絕`；decision=timeout |

### 4.2 外部審批 API 後端（D）

觸發時帶 `approval-api-url=http://mock-approval-api.modelops-pipelines.svc.cluster.local:8080`：

1. 日誌 `後端 : api（http://…）`、`審批單號 : phase2-approval-api-xxxxx`（= PipelineRun 名）、`提交 : HTTP 201`
2. 外部 `/approve` 後：`APPROVED by alice｜comment=LGTM`，`deploy-model` 接著執行
3. `/reject` 後：`REJECTED by bob → Pipeline 停止`，下游不執行
4. results：`approval-decision=approved|rejected`、`approver=<決策者>`

**觸發 API 模式**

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

**確認走 API 模式**

```bash
oc logs -f -n modelops-pipelines -l tekton.dev/pipelineTask=wait-approval
# 後端     : api（http://mock-approval-api...:8080）
# 審批單號 : phase2-approval-api-xxxxx
# 提交     : HTTP 201
```

**從外部批准**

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

**冪等**

同一 `plan-id` 再提交會拿到 `HTTP 409`；Task 印 `提交 : HTTP 409（plan 已受理）` 並繼續等待，不失敗。

**API 不可用 fail-fast**

把 `approval-api-url` 指到不存在的服務，並設 `api-fail-threshold=3`：

```bash
# 省略重複的 PipelineRun 內容，只改兩個 params
- name: approval-api-url
  value: "http://no-such-api.modelops-pipelines.svc.cluster.local:8080"
- name: api-fail-threshold
  value: "3"
```

判據：`ERROR: 提交審批請求失敗（HTTP 000…）` → `decision=error`，Task 立刻失敗。

## 5. 已知限制

| 限制 | 影響 | 備註 |
|---|---|---|
| Pod 被驅逐 / TaskRun 取消 | results 可能為空，`decision` 讀不到 | 下游需容忍空值；審計靠 S3 記錄補 |
| mock API 重啟即清空 | 不適合長時間審批測試 | 正式請接有持久化的審批服務 |
| 非 ASCII 審批意見 | 依 API 是否回傳 escaped unicode | 本 repo 的 mock 用 `ensure_ascii=False`；第三方服務需自行確認 |
| ConfigMap 跨 run 殘留 | 舊審批會被新 run 誤用 | 已用 `plan-id` 綁定；審批指令必須帶 `--from-literal=plan-id=<PipelineRun 名>` |
