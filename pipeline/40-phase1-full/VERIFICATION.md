# 完整 Phase 1（phase1-full）驗證文檔

> ⚠️ **2026-11-12 順序已變更**：`resolve → compliance(GATE1) → deploy → security-scan(GATE2) → teardown → wait-approval`
> （原本是 `compliance → wait-approval → deploy → teardown`）。
> 本文第 3 節以後的實測記錄對應的是**舊順序**，數字與結論仍然有效（Task 行為沒變），
> 但「哪一步在哪一步之前」要照新順序讀。
> 新順序已於 2026-11-12 跑過三條（核准／逾時符合預期，**拒絕沒驗到**，並暴露 GATE2 解析與資源漏清兩個缺陷）→ 見 §4.6。
> §4.6.1 是修復後的重跑清單（A 核准／B 拒絕／C GATE2 擋下／D 逾時）。
>
> **L1 腳本已移出 repo**：L1 契約測試在 `local-validation/`，不在 repo；
> 本文件的 L1 章節是歷史紀錄，現行用戶流程請看 L2 段落。
>
> 範圍：`phase1-full` Pipeline、`upload-run-bundle` Task，以及「失敗也要留審計包」這個行為。
> 前置知識：GATE1 的驗證在 [`../20-phase1-scan/README.md`](../20-phase1-scan/README.md)（Step 5），
> 人工門禁的驗證在 [`../30-phase2-approval/VERIFICATION.md`](../30-phase2-approval/VERIFICATION.md)，
> GATE2 的驗證在 [`../70-garak-security/README.md`](../70-garak-security/README.md)。

## 1. 這條 Pipeline 額外要驗什麼

M2/M3 已各自驗過「掃描會擋」「審批會擋」。整合層只多了兩件事，測試就圍著它們轉：

| # | 要驗的行為 | 為什麼容易壞 |
|---|---|---|
| 1 | **串接正確**：掃描結果真的進到審批、部署真的在批准後 | results 名稱打錯不會報錯，只會傳空字串 |
| 2 | **失敗也留檔**：GATE1 失敗 / 拒絕 / 逾時，`finally` 仍上傳 | 放錯位置（放 `tasks` 而非 `finally`）時，失敗情境完全不上傳 |

## 2. Pipeline 層判定表（oracle）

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

過期案例會是 `pipeline_status="Failed"`、`waiver_applied="none"`、
`waiver_status="已過期（2026-11-04 < 今天 …）"` —— 一眼看出「不是 Gate 壞了，是例外過期」。

`waiver_applied` 與 `waiver_requested` 刻意分開：過期/缺欄位的案例會是
`requested=WAIVER-…` 但 `applied=none`，一眼看得出「例外被提出但沒生效」。

> 這些欄位**全部由 Task 從 workspace 檔案推導**（`gate-result`、`critical`、`high`、`report-uri`、
> `gate-context.txt`、`approval-record.json`），不是從 Task results 傳進來。
> 原因見 §7 第一條：finally 引用「沒執行過的 Task」的 result 會被整段跳過。

## 3. L1：`upload-run-bundle` 的邏輯測試（本機，已執行）

方式：抽出 Task 的 `script: |`、替換 Tekton 變數、用假 `oc`（回 base64 的 secret）與假 `mc`
（`cp` 真的複製到暫存目錄並記錄呼叫）執行。

| # | 情境 | 期望 exit | 期望 bundle-uri | 實測（2026-11-06） |
|---|---|---|---|---|
| 1 | 正常：掃描 + 批准，5 個檔案齊備 | 0 | `s3://…/runs/<model>/<run>/` | ✅ 6 檔（含 bundle.json），JSON 合法，`model` 由 `gate-context.txt` 推導成功 |
| 2 | 拒絕：`approval.decision=rejected` | 0 | 同上 | ✅ 仍上傳，`approval.decision=rejected` |
| 3 | GATE1 失敗：approval 完全沒跑 | 0 | 同上 | ✅ 上傳 4 檔，`approval=none`、`gate.result=failed` |
| 4 | 最壞：連掃描產物都沒有（resolve-model 就失敗） | 0 | `s3://…/runs/unknown/<run>/` | ✅ 仍上傳 1 檔，欄位全為 `unknown`/`none`，不報錯 |
| 5 | `required=true` 取不到 Secret | 1 | `failed` | ✅ 明確 ERROR |
| 6 | `required=false` 取不到 Secret | 0 | `skipped` | ✅ 只 WARN |
| 7 | `mc cp` 失敗 + `required=true` | 1 | `failed` | ✅ 檔案級 WARN + 最終 ERROR |

要點：
- #2/#3/#4 是核心——**失敗路徑也產生 bundle**，否則審計沒有意義；#4 驗證「什麼都沒有時也不能崩」。
- #5/#7 驗「審計不可信時要吵」，不是靜默跳過。
- #1 驗 `bundle.json` 是合法 JSON，且 `model` 能從檔案推導（不是靠外部傳參）。

本機重跑方式：把 Task 的 script 抽出、`export P_*=… ART=… MC_CONFIG_DIR=…`，
`PATH` 前面放假的 `oc`/`mc` 即可（實作細節見 repo 歷史的 harness 做法）。

## 4. L2：叢集端到端（三種結局都要跑）

> **收證據用 `scripts/Pipeline/collect-phase1-evidence.sh`**：它把最近 3 條 run 的狀態、TaskRun 清單、results、
> `wait-approval` 日誌、GATE1/GATE2 判定、審批 ConfigMap 分檔寫到 `verify-out/<ts>/`。
> 逐條貼 `oc` 指令的輸出會被截斷，且「Succeeded=True/False」本身判斷不出「設計如此」還是「流程壞了」。
>
> ```bash
> cd /mnt/d/demo_project/ai_model_governance_flow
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

> **必看**：`artifacts` workspace 必須可跨 TaskRun 共享（`volumeClaimTemplate` 或共用 PVC）。
> 用 `emptyDir` 時每個 TaskRun 拿到的是**各自的空目錄**，`finally` 只看得到自己寫的 `bundle.json`
> ——症狀是 `model=unknown`、`files` 只有 1 個。`pipelinerun.yaml` 已用 `volumeClaimTemplate`。
>
> **storage 至少 8Gi**：Trivy 漏洞 DB 解壓約 1GB（加 cache／報告更多）。給 1Gi 會 `no space left on device`，
> 掃描失敗 →（新版）`GATE1 FAIL: 掃描未成功`。這條是 2026-11-06 的實測事故，見 §4.4。

### 4.1 全部通過（approved）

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

### 4.2 人工拒絕（rejected）— **最重要的一條**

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

> 第 3 點就是放 `finally` 的理由。若這裡是空的，代表上傳被放進 `tasks` 了。

### 4.3 GATE1 失敗（waiver 過期）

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

### 4.4 掃描失敗（磁碟不足）— 驗證「0 漏洞不可信」

把 `volumeClaimTemplate` 的 `storage` 暫時改成 `1Gi`（小於 Trivy DB 需求）重跑。

**通過判據**

1. `trivy-scan` 日誌出現 `WARN: Trivy 掃描未成功：trivy 退出碼 1（… no space left on device …）`
   與 `SCAN_STATUS=failed`
2. `gate-evaluate` 印 `掃描狀態 : failed` → `GATE1 FAIL: 掃描未成功 → 0 漏洞不可信`，
   **即使有 waiver 也不放行**（例外只接受已知風險，不接受未知）
3. `wait-approval` 不被建立；`deploy-model` 不執行
4. S3 bundle：`gate.scan=failed`、`gate.result=failed`、`gate.scan_error` 含原因、
   `approval.decision=none`

> 這條是 2026-11-06 實測事故的回歸測試：當時 PVC 只有 1Gi，Trivy DB 寫不進去，
> 舊版把「沒掃到」記成 0 漏洞 → `GATE1 PASS（0/0）`。現在必須失敗。

### 4.5 實測記錄（2026-11-06，叢集）

| 情境 | run | `pipeline_status` | `gate.result` / `scan` | waiver | `approval` | bundle 檔案數 |
|---|---|---|---|---|---|---|
| 批准後部署 | `phase1-full-run-p5tmn` | Succeeded | passed / ok | applied=`WAIVER-2026-011` | approved / admin | 6 |
| 人工拒絕 | `phase1-full-run-ktz8j` | Failed | passed / ok | applied=`WAIVER-2026-011` | **rejected** / admin | 6 |
| 例外過期 | `phase1-full-run-g5k7v` | Failed | **failed** / ok | applied=`none`、requested=`WAIVER-2026-011`、status=`已過期（2026-11-04 < 今天 2026-11-06）` | none（plan_id 有帶） | 4 |

三組的共同點：`critical=10 / high=133（全量 10/148）`、`scan=ok`（真的掃過）、
`report_uri` 各自指向自己的 `scans/<model>/<ts>/`。

驗收結論：
1. **批准路徑**：部署在批准後才發生，審批記錄含 GATE1 證據。
2. **拒絕路徑**：`deploy-model`/`teardown` 未被建立，但 bundle 仍完整（6 檔、decision=rejected）。
3. **例外過期**：Gate 擋下、`wait-approval` 未執行、bundle 仍有 4 檔並標明「已過期」原因。

### 4.6 新順序實測（2026-11-12，三條 run）

新順序 `resolve → GATE1 → deploy → GATE2 → teardown → approval` 跑過三條，**兩個符合預期、一個沒驗到**：

| run | 想做什麼 | `pipeline_status` | `approval.decision` | `files` | 結論 |
|---|---|---|---|---|---|
| `2rzch` | 核准 | Succeeded | `approved`（admin） | 8（含 `approval-record.*`、`cleanup-status.txt`） | ✅ 預期 |
| `bg5g7` | 逾時 | Failed | `timeout`（`等待逾時 120s`，實耗 127s） | 8 | ✅ 預期（fail-closed） |
| `7rvng` | 拒絕 | Failed | **`none`** | 6（無 `approval-record.*`） | ❌ **沒驗到拒絕**：停在 GATE2 |

`7rvng` 的 TaskRun 只有 `resolve` / `compliance-scan` / `deploy-model` / `security-scan`，
`teardown` 與 `wait-approval` 都沒被建立 → `approval=none`。原因是該條 run 的
`security-required=true`，而 `security.state=failed`（ASR 解析不到），`gate` step 第 ① 條擋下。

> 三條 run 的 `security-required` 不一致（前兩條 false、第三條 true）是本輪最貴的教訓：
> 同一個 `state=failed` 的輸入，一個「只記錄」一個「擋下」，而 bundle 只看得出結果、看不出參數差異。
> **參數必須固定寫在 `pipelinerun.yaml`，不要手改。**

**同時暴露的兩個缺陷（已修）**：

| 缺陷 | 證據 | 修法 |
|---|---|---|
| GATE2 三次都取不到 ASR | 三份 `security.json` 都是 `state=failed` / `ASR=null` / `probe_count=0` / `reason="schema 可能變更"` | `parse_job` 四層解析 + `asr_source`（見 [`../70-garak-security/README.md`](../70-garak-security/README.md) §5.2）；L1 契約測試在 `local-validation/`（不在 repo） |
| GATE2 失敗時沙箱漏資源 | `7rvng` 部署的 `LLMInferenceService` 從 `06:41:32` 活到被手動發現（`teardown` 因 Tekton 短路從未建立） | `finally` 新增 `teardown-fallback`（與 tasks 的 `teardown` 是同一個 Task，冪等兜底），bundle 新增 `cleanup` 欄位；L1 契約測試在 `local-validation/`（不在 repo） |

`cleanup` 欄位的讀法（這次修復的驗收點）：

| `cleanup.status` | 意義 |
|---|---|
| `nothing-to-do` | `tasks.teardown` 已清乾淨 —— 正常路徑 |
| `torn-down` | 兜底生效 —— 有一條失敗路徑原本會漏資源（**出現這個就代表短路路徑被觸發過**） |
| `skipped` | `run-teardown=false`（刻意保留模型）→ 兜底**不動**；資源仍存在是預期 |
| `failed` / `unknown` | 清理失敗（RBAC／finalizer）或解析不到模型 —— 需要人工確認殘留 |

#### 4.6.1 重跑清單（修復後必跑）

前置：

```bash
cd pipeline/40-phase1-full
# teardown 已收斂到 10-phase1-sandbox（tasks 與 finally 共用同一個 Task）
oc apply -f ../10-phase1-sandbox/rbac-sandbox.yaml
oc apply -f ../10-phase1-sandbox/teardown-task.yaml
oc apply -f ../10-phase1-sandbox/deploy-model-task.yaml
oc apply -f ../70-garak-security/check-evalhub-token-task.yaml
oc apply -f ../70-garak-security/security-scan-garak-task.yaml
oc apply -f upload-run-bundle-task.yaml -f phase1-full-pipeline.yaml

# token 有效（跨日必做）
oc create secret generic evalhub-token -n modelops-pipelines \
  --from-literal=token="$(oc whoami -t)" --dry-run=client -o yaml | oc apply -f -
```

| # | 情境 | 關鍵參數 | 判據 |
|---|---|---|---|
| 0 | token 預檢 | 故意用過期 token | **5 秒內** `check-evalhub` 失敗、`token-status=invalid`、reason 附重建命令；deploy 未執行、無殘留 |
| A | 核准 | `security-required=false`、`run-teardown=true` | Succeeded；`approval-decision=approved`；`cleanup.status=nothing-to-do` |
| B | 拒絕 | `security-required=false`、`run-teardown=true`，寫 `decision=rejected` + `approver` | Failed；`approval=rejected`；**有** `approval-record.json`；`cleanup=nothing-to-do` |
| C | GATE2 擋下 | `security-required=true` 且 `security-max-asr=-1`（讓 ASR=0 也超標）、`run-teardown=true` | Failed 且 `approval` 未執行；`security.asr_source` 非 null、`pass=false`；**`cleanup.status=torn-down` 且 `ai-sandbox` 為空** |
| D | 逾時 | `security-required=false`、`run-teardown=true`，不寫 ConfigMap | Failed；`approval=timeout`；`cleanup=nothing-to-do` |

C 已於 2026-11-16 驗過一次（`4g6qd`）：`cleanup.status=torn-down`、`ai-sandbox` 清空、
bundle 在 15s 內產出 → 兜底清理這條**結案**。但 `asr_source` 仍是 null，原因是
`job_error="Scan timed out after 600 seconds"`（garak provider 側超時，端點打不動），
不是解析層的問題 —— 解析層要等一個**跑成功的 garak job** 才能驗。

同日後續兩輪把「端點打不動」追到根因：**沙箱打到了 MaaS 網關的對外位址**。
`deploy-model` 舊版優先回 `status.url`（對外），而該 run `create-maasmodelref=false`，
網關對 `/ai-sandbox/<model>` 這條路徑沒有後端 → 穩定 **503**（模型本身 `Ready=True`，
preflight 重試 300s 也不會好）。修法：

| 改動 | 內容 |
|---|---|
| `deploy-model` | 兩個位址**都算**（`model-url-external` / `model-url-cluster`），新增 `url-preference`（預設 `cluster`）；`model-url` 依偏好輸出 |
| `phase1-full` | 新增 `deploy-url-preference`（預設 `cluster`）轉發給 deploy-model |
| `security-scan-garak` | preflight 對 5xx 重試（300s）、4xx 快速失敗；連續 503 時 `reason` 直接提示「改用叢集內 Service」 |
| L1 契約測試 | 已移到 `local-validation/`（5 情形：兩者都有×2 / 缺 Service / 缺對外 / 都沒有；不在 repo） |

原則：**沙箱階段只依賴叢集內 Service，MaaS 對外（網關 + 授權 + 訂閱）屬 Phase 3**。

再往下追一層（2026-11-17）：叢集內 Service 只服務 **TLS**，憑證由 service-ca 簽發，
而 EvalHub 的 garak provider 只能注入 `env`（不能掛 CA 檔）→ client 驗證必然失敗，
表現為「整段卡住 600 秒」（SSL 錯誤被 openai client 吞進重試）。

因此 `deploy-model` 增加 `url-preference=bridge`：建一個**沙箱專用明文跳板**
（`<model>-http-bridge`，Deployment + Service + 放 proxy.py 的 ConfigMap，
監聽 8080 明文 → 對上游重加密、不校驗自簽憑證）。

| 影響面 | 內容 |
|---|---|
| 生命週期 | `teardown` 與 `finally/teardown-fallback` 都會刪橋；`run-teardown=false` 時兩者都不動 |
| RBAC | `rbac-sandbox.yaml` 增加 `apps/deployments` 與 `services`/`configmaps` 的寫入權限 |
| 判定 | 橋起不來 → `deploy-model` 直接失敗並印 bridge pod 日誌（不會讓下游打到半死的橋） |
| 過渡性 | 這是沙箱跳板；Phase 2 起應改用受信憑證，屆時 `url-preference=cluster` |
| D 逾時 | `security-required=false`、`approval-timeout-seconds=120`、不寫 ConfigMap → Failed；`approval=timeout`；`cleanup=nothing-to-do` |

> C 是這次修復的主驗收：它同時證明「ASR 解析得到」與「短路路徑不再漏資源」。
> 若 C 的 `cleanup` 是 `failed`，先看 `cleanup-status.txt` 的 `note`（`RBAC forbidden` 或卡 finalizer）。

#### 4.6.2 手動驗收卡（A/B/C/D）

> 不使用自動腳本；每次只挑要驗的情境。以下四情境固定 `run-teardown=true`。

1. 複製 `pipelinerun.yaml` 到暫存檔，依上表修改參數：
   - A：`security-required=false`
   - B：`security-required=false`，審批時寫 `decision=rejected`
   - C：`security-required=true`、`security-max-asr=-1`
   - D：`security-required=false`、`approval-timeout-seconds=3`（或 120）
2. 建立 PipelineRun：
   ```bash
   oc create -f /tmp/phase1-<case>.yaml
   ```
3. A/B 等到 `wait-approval` TaskRun 出現後，寫入審批 ConfigMap：
   ```bash
   oc create configmap approval-gate -n modelops-pipelines \
     --from-literal=plan-id="<run-name>" \
     --from-literal=decision=approved \
     --from-literal=approver="$(oc whoami)" \
     --from-literal=comment="manual A/B" \
     --dry-run=client -o yaml | oc apply -f -
   ```
   - B 將 `decision` 改為 `rejected`
   - C/D 不寫 ConfigMap
4. 等待 PipelineRun 進入 `True` / `False`，比對 `approval-decision`、`cleanup-status`、`gate-result` 與 `TaskRun` 狀態。
5. 需要完整 bundle 時再跑：
   ```bash
   scripts/Pipeline/collect-phase1-evidence.sh
   ```

> 若另驗「拒絕／逾時時保留資源」：將 B/D 的 `run-teardown` 設為 `false`，
> 此時 `cleanup-status` 應為 `skipped`。這是獨立變體，不要和本卡的四情境預期混用。

#### 4.6.3 驗收結果（2026-11-18 完成）

| run | 情境 | `pipeline_status` | `approval` | `cleanup.status` | 關鍵證據 |
|---|---|---|---|---|---|
| `qdbd5` | A 核准（`run-teardown=true`） | **Succeeded** | approved / admin | **nothing-to-do** | 正常路徑 teardown 先清，finally 只確認 |
| `x25mx` | B 拒絕（`run-teardown=false`） | Failed | rejected / admin | **skipped** | 有 `approval-record.json`；刻意保留被尊重 |
| `md7pn` | C GATE2 擋下（`max-asr=-1`、`run-teardown=true`） | Failed | none（無 approval 檔） | **torn-down** | `max_asr=-1`、`pass=false`、`provider_pass=true`；沙箱已清空 |
| `2hxf8` | D 逾時 | Failed | timeout | **skipped** | approver 空、`plan_id` 綁定正確 |

> 上表的 B/D 使用 `run-teardown=false`，屬「保留資源」變體；`cleanup=skipped`。
> 4.6.2 手動驗收卡的四情境則固定 `run-teardown=true`，B/D 應為 `nothing-to-do`。

`cleanup` 三種取值（`nothing-to-do` / `torn-down` / `skipped`）各有實例，代表：

- **正常路徑不誤報**（A 的 `nothing-to-do`）
- **短路路徑不漏資源**（C 的 `torn-down`，且 `elapsed=0`）
- **刻意保留不被告狀**（4.6.3 的 B/D 變體：`skipped` + `note`）

兩個附帶確認：

1. `max_asr=-1` 在 bundle 裡正確保留（先前被 `json_num` 吞成 `null`，已修）。
2. `pipeline_status` 的兩種值都出現過：`Succeeded`（沒有 Task 被跳過，A）與 `Completed`（有 Task 被 `when` 跳過，見 4.6.1 那批 `run-teardown=false` 的 run）。**`Completed` 不是失敗**，是「全部完成但有跳過」。

#### 4.6.4 審批證據補上 GATE2（2026-11-18）

先前 `approval-record` 只有 GATE1（掃描/waiver），等於「不知道模型能不能被越獄就批准推進 staging」。
現在 `wait-approval` 自己從 `artifacts` workspace 讀 `security.json`（不用 results，因為
`run-security-scan=false` 時該 Task 被 `when` 跳過），寫進 `approval-record.json` 的 `security`
段與 API payload。schema 升到 `modelops.approval/v2`。

驗收方式（一條 A 核准 run）：

```bash
oc get pr -n modelops-pipelines --sort-by=.metadata.creationTimestamp -o name | tail -1
# 等 approval 寫入後，看 S3 上的 approval-record.json
mc cat m/modelops-artifacts/runs/opt-125m-sim/<run>/approval-record.json
```

| 檢查 | 期望 |
|---|---|
| `security.present` | `true` |
| `security.state` / `pass` | `completed` / `true` |
| `security.attack_success_rate` / `asr_source` | `0` / `metrics.attack_success_rate` |
| `security.max_asr` / `threshold` | `0.3` / `0.3`（**必須一起記**，否則「asr=0 卻 pass=false」無法解釋） |
| `security.endpoint_kind` | `sandbox-plain-bridge` |
| `wait-approval` 日誌 | 開頭有 `GATE2 : state=completed pass=true asr=0（來源 metrics.…)` |

若該條 run 用 `run-security-scan=false`，應看到 `present=false`、`pass=null`——**不要**讀成通過。

## 5. S3 檢查指令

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

## 6. 回歸清單（改整合層或上傳邏輯後必跑）

- [ ] L1 #2（拒絕仍上傳）— 這是整個設計的目的
- [ ] L1 #4（什麼產物都沒有時不能崩）— 驗證降級路徑
- [ ] L1 #5（required=true 缺憑證要失敗）— 防止審計靜默丟失
- [ ] L2 4.1（通過）— 串接與 results
- [ ] L2 4.2（拒絕）— 失敗路徑仍留檔 + 下游沒被建立
- [ ] L2 4.3（GATE1 失敗）— approval 未跑時 bundle 仍成立（欄位為 none）
- [ ] L2 4.4（掃描失敗）— 0 漏洞不可信，waiver 也不能放行

## 7. 已知限制

| 限制 | 影響 | 處理 |
|---|---|---|
| **finally 引用「沒執行過的 Task」的 result → 整個 finally 被跳過** | 若把 gate/approval 當參數傳進 finally，GATE1 失敗時反而沒有審計包 | 已改為「Task 從 workspace 檔案推導」，finally 只收與執行無關的參數 |
| **`emptyDir` 不跨 TaskRun** | bundle 只收到自己的 `bundle.json`（`model=unknown`） | 用 `volumeClaimTemplate`；Task 會在日誌印 WARN 指出這個原因 |
| finally 的 result 必須用 `$(finally.<name>.results.<x>)` | 用 `$(tasks.…)` 會 `InvalidTaskResultReference` | 已在 Pipeline results 使用 `finally.` 前綴 |
| `resolve-model` 失敗時 model 未知 | 路徑成為 `runs/unknown/<run>` | 仍可依 run-id 找回，不丟資料 |
| 審計包不含 `trivy.json` | 需另行取大檔 | `bundle.json.gate.report_uri` 指回 `scans/` |
| 未驗證「S3 不可用 + required=true」的叢集行為 | 只做了 L1（假 mc 失敗） | 可把 `minio-info` 暫時改錯憑證實測 |
| 未做 retention/lifecycle | 物件持續累積 | MinIO lifecycle 設定（建議 `runs/` ≥ 365 天） |
