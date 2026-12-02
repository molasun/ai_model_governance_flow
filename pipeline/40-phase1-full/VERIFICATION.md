# 完整 Phase 1（phase1-full）驗證文檔

## 1. Pipeline 層判定表

| 情境 | compliance-scan | wait-approval | deploy/teardown | finally | bundle 內容 |
|---|---|---|---|---|---|
| 全部通過 | passed | approved | 執行 | 執行 | gate=passed + approval=approved |
| 超標且無 waiver | **failed** | 不執行 | 不執行 | 執行 | gate=failed + approval=none |
| 人工拒絕 | passed | **failed**(rejected) | 不執行 | 執行 | gate=passed + approval=rejected |
| 審批逾時 | passed | **failed**(timeout) | 不執行 | 執行 | approval=timeout |
| 批准但部署失敗 | passed | approved | deploy **failed** | 執行 | approval=approved（可區分「批了沒部署成功」） |

`bundle.json` 是唯一需要逐欄核對的產物：

```json
{"schema":"modelops.run-bundle/v1","model":"opt-125m-sim","run_id":"phase1-full-run-xxxxx",
 "pipeline_status":"Succeeded",
 "gate":{"result":"passed","scan":"ok","critical":"10","high":"133","critical_total":"10","high_total":"148",
         "waiver_applied":"WAIVER-2026-011","waiver_requested":"WAIVER-2026-011",
         "waiver_status":"生效中（至 2026-12-31）","waiver_expires":"2026-12-31",
         "report_uri":"s3://…/scans/…","scan_error":null},
 "approval":{"decision":"approved","approver":"alice","plan_id":"phase1-full-run-xxxxx"},
 "cleanup":{"status":"nothing-to-do","target":"ai-sandbox/opt-125m-sim"},
 "files":["gate-context.txt","config-violations","trivy.txt","approval-record.txt","approval-record.json","bundle.json"],
 "files_failed":[]}
```

**過期案例的判讀**

- `pipeline_status="Failed"`
- `waiver_applied="none"`
- `waiver_status="已過期（2026-11-04 < 今天 …）"`

**`waiver_applied` 與 `waiver_requested` 分開的原因**

- 過期或欄位缺失時：`requested=WAIVER-…`，但 `applied=none`。
- 判讀：例外有被提出，但沒有生效。
- 兩個欄位分開才能區分「沒申請」與「申請了但無效」。

**欄位來源**

- 全部由 Task 從 workspace 檔案推導，不是從 Task results 傳進來
- 來源檔案：`gate-result`、`critical`、`high`、`report-uri`、`gate-context.txt`、`approval-record.json`。

## 2. 集群端到端驗證

> **收證據用 `scripts/Pipeline/collect-phase1-evidence.sh`**：它把最近 3 條 run 的狀態、TaskRun 清單、results、
> `wait-approval` 日誌、GATE1/GATE2 判定、審批 ConfigMap 分檔寫到 `verify-out/<ts>/`。。
>
> ```bash
> bash scripts/Pipeline/collect-phase1-evidence.sh
> # 要一起抓 bundle.json：WITH_S3=true bash scripts/Pipeline/collect-phase1-evidence.sh
> ```

前置：

```bash
cd pipeline/40-phase1-full
oc apply -f rbac-full.yaml
oc apply -f upload-run-bundle-task.yaml
oc apply -f phase1-full-pipeline.yaml
```

### 3.1 全部通過（approved）

```bash
oc create -f pipelinerun.yaml
# 停在 wait-approval 後（plan-id 必填，否則視為舊審批不算數）：
PLAN=$(oc get pipelinerun -n modelops-pipelines --sort-by=.metadata.creationTimestamp \
        -o jsonpath='{.items[*].metadata.name}' | tr ' ' '\n' | tail -1)
oc create configmap approval-gate -n modelops-pipelines \
  --from-literal=plan-id="$PLAN" \
  --from-literal=decision=approved --from-literal=approver="$(oc whoami)" \
  --from-literal=comment=LGTM --dry-run=client -o yaml | oc apply -f -
```

**通過判據**

1. 5 個 PipelineTask 皆成功；`wait-approval` 日誌有 `evidence-gate-result=passed`（在 record 內）與 `APPROVED by …`
2. `deploy-model` 的啟動時間 **晚於**批准時間
3. PipelineRun results：`gate-result=passed`、`approval-decision=approved`、`approver=<你>`、`bundle-uri=s3://…`
4. S3 有 `runs/<model>/<run-id>/` 的 6 個檔案；`bundle.json` 的 `approval.decision=approved`

### 3.2 人工拒絕（rejected）

```bash
oc create -f pipelinerun.yaml
# 看到等待後：
PLAN=$(oc get pipelinerun -n modelops-pipelines --sort-by=.metadata.creationTimestamp \
        -o jsonpath='{.items[*].metadata.name}' | tr ' ' '\n' | tail -1)
oc create configmap approval-gate -n modelops-pipelines \
  --from-literal=plan-id="$PLAN" \
  --from-literal=decision=rejected --from-literal=approver="$(oc whoami)" \
  --from-literal=comment="不通過" --dry-run=client -o yaml | oc apply -f -
```

**通過判據**

1. `wait-approval` 失敗，`deploy-model` / `teardown` **完全沒被建立**（`oc get taskrun` 只有 3 個：resolve / compliance-scan / wait-approval）
2. PipelineRun `Succeeded=False`
3. **S3 仍有審計包**，且 `bundle.json` 的 `approval.decision=rejected`、`approver=<你>`
4. `approval-record.txt` 內含 `evidence-critical` / `evidence-report-uri`（證明證據有帶進去）

### 3.3 GATE1 失敗（waiver 過期）

```bash
# 用同一份 pipelinerun.yaml，但把 waiver-expires 改成昨天
oc create -f - <<'EOF'
...（同 pipelinerun.yaml，waiver-expires: "2026-11-05"，approval-timeout-seconds: "60"）
EOF
```

**通過判據**

1. `compliance-scan` 失敗（`GATE1 FAIL: 例外狀態=已過期`），`wait-approval` 不被建立
2. **S3 仍有審計包**，`bundle.json` 的 `gate.result=failed`、`approval.decision=none`、`files` 只有 4 個（沒有 approval-*）
3. results 的 `approval-decision` 為空（Task 沒跑）—— 下游需容忍

### 3.4 掃描失敗（磁碟不足）

把 `volumeClaimTemplate` 的 `storage` 暫時改成 `1Gi`（小於 Trivy DB 需求）重跑。

**通過判據**

1. `trivy-scan` 日誌出現 `WARN: Trivy 掃描未成功：trivy 退出碼 1（… no space left on device …）`
   與 `SCAN_STATUS=failed`
2. `gate-evaluate` 印 `掃描狀態 : failed` → `GATE1 FAIL: 掃描未成功 → 0 漏洞不可信`，
   **即使有 waiver 也不放行**（例外只接受已知風險，不接受未知）
3. `wait-approval` 不被建立；`deploy-model` 不執行
4. S3 bundle：`gate.scan=failed`、`gate.result=failed`、`gate.scan_error` 含原因、
   `approval.decision=none`

### 3.5 實測注意事項與檢查內容

#### 已驗證情境

| 情境 | 關鍵設定 | 預期 |
|---|---|---|
| A 核准 | `security-required=false`、`run-teardown=true`，寫 `decision=approved` + `approver` | Succeeded、`approval=approved`、`cleanup=nothing-to-do` |
| B 拒絕 | `security-required=false`、`run-teardown=true`，寫 `decision=rejected` + `approver` | Failed、`approval=rejected`、有 `approval-record.json`、`cleanup=nothing-to-do` |
| C GATE2 擋下 | `security-required=true`、`security-max-asr=-1`、`run-teardown=true` | Failed、approval 未執行、`security.asr_source` 非 null、`pass=false`、`cleanup=torn-down`、sandbox 清空 |
| D 逾時 | `security-required=false`、`run-teardown=true`，不寫 ConfigMap | Failed、`approval=timeout`、`cleanup=nothing-to-do` |

> A–D 固定 `run-teardown=true`。若改成 `false`，代表刻意保留資源，`cleanup=skipped`，不要和上面的預期混用。

#### 注意事項

- `security-required` 必須固定寫在 `pipelinerun.yaml`，不要每次手改。同一個 `state=failed` 的輸入，可能因參數不同而一邊只記錄、一邊擋下；bundle 看不出參數差異。
- GATE2 的 ASR 解析是四層解析並記錄 `asr_source`。`asr_source=null` 先看 garak provider 是否超時，不一定是解析層壞了。
- GATE2 擋下時 `teardown` 可能被 Tekton 短路；必須由 `finally` 的 `teardown-fallback` 冪等兜底。C 是同時驗證「ASR 可解析」與「短路不漏資源」的主案例。
- 沙箱階段只能打集群內 Service 或明文 bridge，不要打 MaaS 對外網關：沒有 `MaaSModelRef` 後端時會穩定 503；Service 只有 TLS 時，garak 會卡到 provider 600 秒超時。
- `cleanup.status` 判讀：

| 值 | 意義 |
|---|---|
| `nothing-to-do` | `tasks.teardown` 已清乾淨，正常路徑 |
| `torn-down` | `finally` 兜底生效，代表短路路徑被觸發過 |
| `skipped` | `run-teardown=false`，刻意保留模型 |
| `failed` / `unknown` | 清理失敗或解析不到模型，需要人工確認殘留 |

- `pipeline_status=Completed` 代表「全部完成但有 Task 被 `when` 跳過」，不是失敗。
- `max_asr` 必須和 `threshold` 一起記錄，否則無法解釋「ASR=0 卻 pass=false」。

#### 檢查清單

- [ ] token 預檢：過期 token 在 5 秒內失敗，`token-status=invalid`，deploy 未執行
- [ ] A：`approval=approved`、`cleanup=nothing-to-do`
- [ ] B：`approval=rejected`、有 `approval-record.json`
- [ ] C：`approval` 未執行、`cleanup=torn-down`、`ai-sandbox` 為空
- [ ] D：`approval=timeout`
- [ ] `cleanup` 三態（`nothing-to-do`／`torn-down`／`skipped`）各有案例
- [ ] bundle 有 `gate`、`approval`、`cleanup` 段，且 `files_failed=[]`

#### GATE2 審批證據

`wait-approval` 會從 workspace 的 `security.json` 讀取 GATE2 結果，寫入 `approval-record.json` 的 `security` 段與 API payload；schema 為 `modelops.approval/v2`。

| 檢查 | 期望 |
|---|---|
| `security.present` | `true` |
| `security.state` / `pass` | `completed` / `true` |
| `security.attack_success_rate` / `asr_source` | `0` / `metrics.attack_success_rate` |
| `security.max_asr` / `threshold` | `0.3` / `0.3` |
| `security.endpoint_kind` | `sandbox-plain-bridge` |
| `wait-approval` 日誌 | 開頭有 `GATE2 : state=completed pass=true asr=0（來源 metrics.…）` |

> 若該 run 使用 `run-security-scan=false`，應看到 `present=false`、`pass=null`；不要讀成「通過」。

## 4. S3 檢查指令

```bash
oc run mc-b -n minio-dev --rm -it --restart=Never --image=quay.io/rhtw/tools:1.2.0 \
  --env="E=$(oc get secret minio-info -n minio-dev -o jsonpath='{.data.AWS_S3_ENDPOINT}' | base64 -d)" \
  --env="A=$(oc get secret minio-info -n minio-dev -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' | base64 -d)" \
  --env="S=$(oc get secret minio-info -n minio-dev -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' | base64 -d)" \
  --command -- /bin/bash -c \
  'mc alias set m "$E" "$A" "$S" >/dev/null \
   && mc ls -r m/modelops-artifacts/runs/ \
   && mc cat m/modelops-artifacts/runs/<model>/<run-id>/bundle.json'
```
## 5. 已知限制

| 限制 | 影響 | 處理 |
|---|---|---|
| **finally 引用「沒執行過的 Task」的 result → 整個 finally 被跳過** | 若把 gate/approval 當參數傳進 finally，GATE1 失敗時反而沒有審計包 | 已改為「Task 從 workspace 檔案推導」，finally 只收與執行無關的參數 |
| **`emptyDir` 不跨 TaskRun** | bundle 只收到自己的 `bundle.json`（`model=unknown`） | 用 `volumeClaimTemplate`；Task 會在日誌印 WARN 指出這個原因 |
| finally 的 result 必須用 `$(finally.<name>.results.<x>)` | 用 `$(tasks.…)` 會 `InvalidTaskResultReference` | 已在 Pipeline results 使用 `finally.` 前綴 |
| `resolve-model` 失敗時 model 未知 | 路徑成為 `runs/unknown/<run>` | 仍可依 run-id 找回，不丟資料 |
| 審計包不含 `trivy.json` | 需另行取大檔 | `bundle.json.gate.report_uri` 指回 `scans/` |
| 未做 retention/lifecycle | 物件持續累積 | MinIO lifecycle 設定（建議 `runs/` ≥ 365 天） |
