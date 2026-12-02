# GuideLLM 評測（model-eval）驗證文檔

## 1. 判定契約

| state | 意義 | `benchmark-required=false`（預設） | `=true` |
|---|---|---|---|
| `completed` | job 完成，已取指標 | exit 0 | exit 0 |
| `failed` | EvalHub 回報 job 失敗 | exit 0（WARN） | **exit 1** |
| `cancelled` | 被取消 | exit 0（WARN） | **exit 1** |
| `timeout` | 輪詢超過 `timeout-minutes` | exit 0（WARN） | **exit 1** |
| `error` | 提交失敗／取不到 token／缺參數／取不到端點 | exit 0（WARN） | **exit 1** |

不論哪種 state，都必須產出：
1. `$(results.state)`、`$(results.job-id)`、三個指標、`$(results.report-uri)`
2. workspace 內的 `benchmark.json`（含 `reason` 說明失敗原因）
3. 若 S3 可用：`benchmarks/<model>/<run-id>/benchmark.json` + `evalhub-job.json`

## 2. L2：叢集端到端

### 2.0 前置：只部署 KServe

```bash
# A. 確認 Task 已含新參數
oc apply -f ../10-phase1-sandbox/deploy-model-task.yaml
oc apply -f ../10-phase1-sandbox/phase1-pipeline.yaml
oc apply -f ../40-phase1-full/phase1-full-pipeline.yaml

# B. 跑一次 Phase 1：留著模型、只建 KServe
oc create -f - <<'EOF'
apiVersion: tekton.dev/v1
kind: PipelineRun
metadata:
  generateName: phase1-full-evalmode-
  namespace: modelops-pipelines
spec:
  pipelineRef: {name: phase1-full}
  taskRunTemplate: {serviceAccountName: pipeline-runner}
  workspaces:
    - name: model-src
      configMap: {name: model-definition}
    - name: artifacts
      volumeClaimTemplate:
        spec:
          accessModes: ["ReadWriteOnce"]
          resources: {requests: {storage: 8Gi}}
  params:
    - {name: max-critical, value: "0"}
    - {name: max-high, value: "999"}
    - {name: waiver-id, value: "WAIVER-2026-011"}
    - {name: waiver-approver, value: "platform-team@example.com"}
    - {name: waiver-reason, value: "v0.7.1 尚未重建"}
    - {name: waiver-expires, value: "2026-12-31"}
    - {name: approval-timeout-seconds, value: "300"}
    - {name: create-maasmodelref, value: "false"}   # ← 關鍵：不註冊 MaaS
    - {name: run-teardown, value: "false"}          # ← 關鍵：模型留著
EOF

# C. 批准（帶 plan-id）
PLAN=$(oc get pipelinerun -n modelops-pipelines --sort-by=.metadata.creationTimestamp \
        -o jsonpath='{.items[*].metadata.name}' | tr ' ' '\n' | tail -1)
oc create configmap approval-gate -n modelops-pipelines \
  --from-literal=plan-id="$PLAN" --from-literal=decision=approved \
  --from-literal=approver="$(oc whoami)" --from-literal=comment="eval mode" \
  --dry-run=client -o yaml | oc apply -f -

# D. 確認：沒有 MaaSModelRef、有 KServe 與 workload Service
oc get maasmodelref -n ai-sandbox                    # 期望：No resources found（或不是這個模型）
oc get llminferenceservice,svc -n ai-sandbox
oc get llminferenceservice opt-125m-sim -n ai-sandbox \
  -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}{"\n"}'
```

記下 `deploy-model` 日誌裡的三行輸出（`對外 url` / `叢集內 url` / `MaaS 註冊=false`），
`叢集內 url` 就是評測要打的位置（本叢集為 `https://opt-125m-sim-kserve-workload-svc.ai-sandbox.svc.cluster.local:8000`）。

### 2.1 驗證端點協議

```bash
# 服務是 http 還是 https？看 appProtocol 最準
oc get svc opt-125m-sim-kserve-workload-svc -n ai-sandbox \
  -o jsonpath='{.spec.ports}{"\n"}'

# 集群內實打（畚箕解析不到 *.svc.cluster.local）
oc run curl-v -n ai-sandbox --rm -i --restart=Never --image=curlimages/curl -- \
  curl -sk -o /dev/null -w '%{http_code}\n' \
  https://opt-125m-sim-kserve-workload-svc:8000/v1/models
# 期望 200；用 http:// 會得到 "Empty reply from server"(52)
```

### 2.2 EvalHub 與 token

```bash
oc get deploy -n evalhub evalhub
oc get evalhub evalhub -n evalhub -o jsonpath='{.spec.providers}{"\n"}'   # 需含 guidellm

oc create secret generic evalhub-token -n modelops-pipelines \
  --from-literal=token="$(oc whoami -t)" --dry-run=client -o yaml | oc apply -f -

# 連通性（必須在集群內測）
oc run curl-t -n modelops-pipelines --rm -i --restart=Never --image=curlimages/curl -- \
  curl -sk -o /dev/null -w '%{http_code}\n' \
  https://evalhub.evalhub.svc.cluster.local:8443/api/v1/evaluations/providers \
  -H "Authorization: Bearer $(oc whoami -t)" -H "X-Tenant: evalhub"
```

### 2.3 套用本目錄

```bash
cd pipeline/60-model-eval
oc apply -f rbac-eval.yaml                 # 允許 pipeline-runner 讀 evalhub-token
oc apply -f benchmark-guidellm-task.yaml -f model-eval-pipeline.yaml
```

### 2.4 確認實際運行狀況

adapter 只在階段轉換打日誌，`Setup complete, starting benchmarks...` 之後靜默是正常的。
用這三個訊號判斷，**任兩個同時成立即可視為在跑**：

```bash
# ① 請求量是否在長（最可靠）：比較 10 秒前後的 sidecar 代理日誌行數
POD=$(oc get pods -n evalhub -o name | sed 's|^pod/||' | grep -F '<job 前 8 碼>' | head -1)
a=$(oc logs -n evalhub "$POD" -c sidecar | grep -c 'Response from model proxy')
sleep 10
b=$(oc logs -n evalhub "$POD" -c sidecar | grep -c 'Response from model proxy')
echo "10 秒內新增 $((b-a)) 個模型請求"

# ② adapter 與模型的 CPU 是否非 0
oc top pod -n evalhub | grep -E 'guidellm|<job-id 前 8 碼>'
oc top pod -n ai-sandbox | grep opt-125m-sim

# ③ EvalHub 的 job phase
#    running_evaluation = 壓測進行中（正常）；updated_at 不變也是正常，adapter 只更新事件不改資源
```

把上面三件事變成持續輸出，用 `eval-watch-progress.sh`：

```bash
cd /mnt/d/demo_project/ai_model_governance_flow
bash scripts/Pipeline/eval-watch-progress.sh                      # 自動抓最新 job
bash scripts/Pipeline/eval-watch-progress.sh <job-id> 5           # 每 5 秒取樣
# 輸出：時間 / state / phase / 區間請求數 / 備註（狀態變化、無請求警示）
```

判讀：

| ① 請求增量 | ② CPU | 結論 |
|---|---|---|
| 持續 > 0 | 兩邊都非 0 | 正常跑，等它結束 |
| 0 | ≈ 0 | 卡住（HF processor 下載或代理）→ 看 adapter pod 日誌尾部 |
| 有 | 非 0 但大量 5xx | 模型端拒絕（model id / request type / 併發上限） |

注意：**一次只跑一個 job**。多個 job 併發時，①看不出哪個 job 的流量，且數字會互相污染。

### 3.1 正常評測

```bash
oc create -f pipelinerun.yaml      # evalhub-url 換成你的 Route host
```

**通過判據**

1. 日誌 `提交成功：job=…（HTTP 201）`、`state=completed`
2. results：`state=completed`、`job-id` 非空、三個指標非 0、`report-uri=s3://…`
3. S3：`benchmarks/<model>/<run-id>/benchmark.json` 與 `evalhub-job.json` 存在
4. `runs/<model>/<run-id>/bundle.json` 的 `stage=eval`、`benchmark.state=completed`

### 3.2 非阻斷驗證

把 `evalhub-url` 指到不存在的位址重跑：

**通過判據**：PipelineRun **仍然 Succeeded**（`state=error`、`report-uri=skipped`），
bundle 記錄 `benchmark.state=error` 與 `reason` —— 品質工具壞掉不影響治理主線。

### 3.3 升級成 Gate 的預演

同 3.2，但 `benchmark-required: "true"` → PipelineRun `Failed`。
這證明未來「評測不過不准晉升」只要改一個參數。

### 3.4 取消卡住的 job

**取消 = `DELETE /api/v1/evaluations/jobs/{id}`**（soft delete：標記 `cancelled`，紀錄保留）。
`POST /jobs/{id}/cancel` **不存在**，會回 404（2026-11-06 實測踩過）。

```bash
E=https://evalhub.evalhub.svc.cluster.local:8443/api/v1/evaluations
TOK=$(oc whoami -t)

oc run cancel -n modelops-pipelines --rm -i --restart=Never --image=curlimages/curl -- \
  curl -sk -X DELETE "$E/jobs/<job-id>" \
  -H "Authorization: Bearer $TOK" -H "X-Tenant: evalhub" -w '\n%{http_code}\n'
```

- 期望 `200/202/204`
- 要**永久刪除**紀錄（不保留審計）：`DELETE "$E/jobs/<id>?hard_delete=true"`

## 4 S3 檢查

```bash
oc run mc-e -n minio-dev --rm -it --restart=Never --image=quay.io/rhtw/tools:1.2.0 \
  --env="E=$(oc get secret minio-info -n minio-dev -o jsonpath='{.data.AWS_S3_ENDPOINT}' | base64 -d)" \
  --env="A=$(oc get secret minio-info -n minio-dev -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' | base64 -d)" \
  --env="S=$(oc get secret minio-info -n minio-dev -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' | base64 -d)" \
  --command -- /bin/bash -c \
  'mc alias set m "$E" "$A" "$S" >/dev/null \
   && mc ls -r m/modelops-artifacts/benchmarks/ \
   && mc cat m/modelops-artifacts/benchmarks/<model>/<run-id>/benchmark.json'
```

## 5. 已知限制

| 限制 | 影響 | 備註 |
|---|---|---|
| 只取 summary 指標 | sweep 的多點曲線不保留 | `evalhub-job.json` 是原始證據，可日後解析 |
| 指標鍵名靠字串匹配 | EvalHub schema 改動會導致 0 | 已把原始 job JSON 存檔，便於修正 `jnum` 鍵名 |
| `insecure-tls=true` 預設 | 關閉憑證驗證 | 內網/自簽 Route 的取捨；嚴格環境設 `false` |
| token 需使用者 OAuth | SA token 可能 401 | 建議由 Secret 注入；長期應改用 EvalHub 的服務帳號機制 |
| 未做併發/限流 | 多個 eval 同時跑會一起壓同一個模型，數字不可信 | **同一模型一次只跑一個 job**；取消方式見 §4.9 |
| 底層 job 不隨 Task 消失 | 舊 job 會持續發請求、污染日誌與指標 | 新版逾時會自動 `DELETE /jobs/{id}`；舊 run 需手動取消（實測 2026-11-06 同模型有 4 個 job 在跑） |
| 需要模型「正在跑」 | Phase 1 預設 teardown 後就沒有端點 | 評測時用 `run-teardown=false`，或對 staging（切片 A）評測 |
| `timeout-minutes` 未與 job 實際時長對齊 | 太小的話一律 timeout（非阻斷，只損失數字） | 建議 ≥ 負載時長 × 2 |