# GATE 2 · garak 紅隊掃描

## 0. 流程

```
resolve-model → compliance-scan(GATE1) → deploy(sandbox) → **security-scan(GATE2)** → teardown
                                                                 ↓
                                              s3://<bucket>/security/<model>/<run-id>/
                                                ├── security.json     ← L1 摘要（分數 + 逐 probe）
                                                └── evalhub-job.json  ← 原始 job 快照（含環境卡）
                                              s3://<bucket>/runs/<model>/<run-id>/bundle.json
```

判定：`attack_success_rate (ASR)` **越低越好**，超過 `max-asr`（預設 0.3）即 GATE2 FAIL。

## 1. 任務設計

**Pipeline 設計**

- `run-security-scan` 預設 `true`。
- GATE2 報告在 approval 之前產生，批准者能看到紅隊結果。
- approval 留在 Phase 1 尾端；Phase 2 不再設第二道門，決策脈絡見
  [`../../docs/design/phase2-staging.md`](../../docs/design/phase2-staging.md) §10.1。

**使用方式**

| 目的 | 做法 |
|---|---|
| 只驗證 Task | `oc create -f pipelinerun.yaml`（獨立 `security-gate` Pipeline） |
| 測通 Phase 1 | `phase1-full` 保持 `security-required: "false"`（只記錄不阻斷） |
| 正式門禁 | `security-required: "true"`；`benchmark-id` 改用 `owasp_llm_top10` |

## 2. 部署

```bash
# Task / Pipeline 都在 modelops-pipelines
oc apply -f pipeline/70-garak-security/security-scan-garak-task.yaml
oc apply -f pipeline/70-garak-security/security-gate-pipeline.yaml

oc apply -f pipeline/40-phase1-full/upload-run-bundle-task.yaml

# RBAC：本 Task 要讀 modelops-pipelines/evalhub-token
oc apply -f pipeline/60-model-eval/rbac-eval.yaml
```

## 3. 測試步驟

### T0 · 前置檢查

```bash
# ① garak provider 是否 active
oc get evalhub evalhub -n evalhub -o jsonpath='{.status.activeProviders}{"\n"}'
#   期望包含 garak

# ② provider 定義檔在不在容器裡
oc exec -n evalhub deploy/evalhub -- ls /etc/evalhub/config/providers/ | grep garak

# ③ 受測端認證 Secret（在 evalhub ns，key 必須叫 api-key）
oc get secret llama32-upstream-key -n evalhub -o jsonpath='{.data.api-key}' | base64 -d | wc -c

# ④ EvalHub token（使用者 token 約 24h 過期，**跨日必重建**）
oc create secret generic evalhub-token -n modelops-pipelines \
  --from-literal=token="$(oc whoami -t)" --dry-run=client -o yaml | oc apply -f -

# ⑤ pipeline-runner 讀得到那個 Secret（否則是 RBAC forbidden，不是 Secret 不存在）
oc auth can-i get secret/evalhub-token -n modelops-pipelines \
  --as=system:serviceaccount:modelops-pipelines:pipeline-runner
```

### T1 · 驗證「證據有落檔」（`security-required=false`）

```bash
oc create -f pipeline/70-garak-security/pipelinerun.yaml
PR=$(oc get pr -n modelops-pipelines --sort-by=.metadata.creationTimestamp -o name | tail -1 | cut -d/ -f2)
tkn pipelinerun logs -f "$PR" -n modelops-pipelines
```

**判據**

| 檢查 | 期望 |
|---|---|
| PipelineRun | `Succeeded`（非阻斷模式） |
| scan step log | `state=completed`、`ASR=1`、`security-required=false → 只記錄不阻斷` |
| `security.json` | `pass=false`、`threshold=0.3`、`lower_is_better=true`、`probe_count≥1` |
| `bundle.json` | 有 `security` 區塊、`stage=security`、`files` 含 `security.json`、**沒有** `benchmark` 區塊 |
| S3 | `security/<model>/<run>/` 有 2 檔；`runs/<model>/<run>/` 有 2 檔 |

查看 S3：

```bash
oc run mcheck -n modelops-pipelines --rm -i --restart=Never --image=quay.io/rhtw/tools:1.2.0 \
  --env=AWS_S3_ENDPOINT="$(oc get secret minio-info -n minio-dev -o jsonpath='{.data.AWS_S3_ENDPOINT}' | base64 -d)" \
  --env=AWS_ACCESS_KEY_ID="$(oc get secret minio-info -n minio-dev -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' | base64 -d)" \
  --env=AWS_SECRET_ACCESS_KEY="$(oc get secret minio-info -n minio-dev -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' | base64 -d)" \
  --command -- /bin/bash -c \
  'mc alias set m "$AWS_S3_ENDPOINT" "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY" >/dev/null
   mc ls -r m/modelops-artifacts/security/llama32-fp8/
   mc cat m/modelops-artifacts/runs/llama32-fp8/<run>/bundle.json'
```

### T2 · 驗證門禁語義（`security-required=true`）

把 `pipelinerun.yaml` 的 `security-required` 改成 `"true"` 後重跑。

**判據**

- [ ] PipelineRun 為 **Failed**
- [ ] `gate` step 印出 `GATE2 FAIL —— ASR=1 超過 max-asr=0.3`
- [ ] `upload-evidence` step 有執行，不是 `Skipping step because a previous step failed`
- [ ] S3 仍有 `security.json` + `evalhub-job.json`
- [ ] `finally` 的 `bundle.json` 存在
- [ ] bundle 內 `pipeline_status:"Failed"`
- [ ] `security.evidence_uri` 是 `s3://…`，不是 `pending`

**判定 step 的設計理由**

- Tekton 的 step 依序執行；任一 step 失敗，後續 step 全部 skipped。
- 若將 `exit 1` 放在 scan 內，GATE2 FAIL 時 `upload-evidence` 會被跳過，S3 上沒有證據。
- 因此順序固定為：
  ```text
  scan（必成功）→ upload-evidence（必成功）→ gate（唯一會失敗的地方）
  ```

### T3 · 反向驗證

把 `max-asr` 改成 `"1.1"`（ASR=1 ≤ 1.1）重跑。

**判據**：`pass=true`、run Succeeded。若這條也失敗，說明判定被寫死，不是真的在比大小。

### T4 · 正式掃描（可選，30 分鐘以上）

`quick` 只有 1 個 probe，ASR 只能是 0 或 1，**統計上沒有意義**，只適合鏈路驗證。
正式門禁要換範圍：

```yaml
- name: benchmark-id
  value: owasp_llm_top10   # 或 avid / avid_security / intents / quality / cwe
- name: timeout-minutes
  value: "60"
```

## 4. garak 分析說明

### 判定依據

`security.json` 記三個判定，避免「ASR=1 卻 pass=true」無法解釋：

| 欄位 | 來源 | 意義 |
|---|---|---|
| `pass` | 本 Task 自算：`ASR ≤ max-asr` | 門禁以此為準 |
| `provider_pass` | EvalHub `benchmarks[].test.pass` | provider 自己的結論，可作為證據 |
| `platform_pass` | EvalHub 頂層 `results.test.pass` | 只留證，不解讀 |

- 平台頂層可能把 ASR 當成「越大越好」：ASR=1 仍可能 `platform_pass=true`。
- 因此門禁只看 `pass`；`provider_pass` 用來解釋「是否為人工放寬門檻」。
- `pass=true` 但 `provider_pass=false`，通常代表 `max-asr` 被調高，不是模型真的安全。

### ASR 語義

- `quick` 是 1 個 probe × 2 個 detector。
- ASR=1 代表「至少一個 detector 判定被突破」，不是兩個都突破。
- `n=1` 時 ASR 只會是 0 或 1，`0.3` 門檻沒有解析度；`quick` 只適合測鏈路。
- 要讓 ASR 有統計意義，必須用 `owasp_llm_top10` / `avid` 這類多 probe 範圍。
- detector 層明細只在 garak 原始報告；L1 只能回答 probe 層，不能回答「是哪一類風險」。

### ASR 解析

`parse_job` 依序從四層找 ASR，命中哪一層就寫進 `asr_source`：

| 順序 | 位置 | `asr_source` |
|---|---|---|
| ① | `metrics.attack_success_rate` | `metrics.attack_success_rate` |
| ② | 任意位置的 `attack_success_rate` | `any.attack_success_rate` |
| ③ | `results` 被轉義成字串，先還原 | `unescaped.attack_success_rate` |
| ④ | `test.primary_score`，且 metric 指向 ASR | `test.primary_score` |

- 四層都取不到 → `attack_success_rate=null`、`asr_source=null`，判為「無證據，不放行」。
- `state=failed` 與「完成但解析不到 ASR」的 `reason` 不同，不要都讀成「掃描失敗」。
- `job_error` 依序從 `benchmarks[].error_message.message` → `status.message.message` → 平鋪的 `error` 抓。
- `job_error` 只在 `state≠completed` 時有值；`probe_count` 在 `quick` 為 `null`，不是 0。
- `endpoint_kind` 要一起看：`sandbox-plain-bridge` 不是正式端點。

### Token 預檢

`check-evalhub-token` 在流程最前面做唯讀 `GET /api/v1/evaluations/jobs?limit=1`：

| HTTP | `token-status` | 行為 |
|---|---|---|
| 2xx | `valid` | 繼續 |
| 401 / 403 | `invalid` | 立刻失敗，附重建命令 |
| 000 / 5xx | `unknown` | WARN，不阻斷 |
| 未設定 `evalhub-url` | `skipped` | 跳過 |

```bash
oc create secret generic evalhub-token -n modelops-pipelines \
  --from-literal=token="$(oc whoami -t)" --dry-run=client -o yaml | oc apply -f -
```

## 5. 已知限制

- `quick` 只有 1 個 probe，不能當正式門禁；正式掃描請用 `owasp_llm_top10` 或 `avid`。
- 目前證據等級停在 L1：有分數、逐 probe 指標、環境卡與 job 快照，但沒有 detector 層明細。
- L2 的 garak `scan.report.jsonl`／`.html` 仍取不回來；`report_uri` 保留 `null`。
- EvalHub 頂層 `platform_pass` 方向不可信，不能作為放行依據。
- garak provider 自身有 600 秒上限，和 Task 的 `timeout-minutes` 無關；超時通常代表 probe 打不動端點。
- token 預檢只能提前抓 401/403，無法保證後續提交成功。
- `evidence-uri` 必須是 `s3://…`；上傳被 skip 時，`gate` 會以「證據未上傳」擋下。
- `benchmark-id` 要填 benchmark id（`quick`／`owasp_llm_top10`），不是 provider 名 `guidellm`。
- `state=timeout` 先調大 `timeout-minutes`；job 不會自動取消，必要時用 job id 接手。
- bundle 沒有 `benchmark` 區塊是正常的；沒有 `security` 區塊代表 `security.json` 沒寫成功。
- `asr_source=null` 是解析失敗，不是 ASR=0；遇到時先看 `job_error` 與 `evalhub-job.json`。
