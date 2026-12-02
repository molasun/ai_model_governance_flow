# M2 — GATE 1：合規 + 漏洞掃描

## 流程

```
resolve-model ──▶ compliance-scan(GATE1) ──▶ deploy-model ──▶ teardown
                  失敗 → Pipeline 停止        （不執行）      （不執行）
```

| Task | 職責 | 失敗後果 |
|---|---|---|
| `compliance-scan` | 定義合規 + Trivy CVE + 報告落 S3 + 閾值判定 | **Pipeline 停止**，不部署、不拆除 |

## 兩層掃描

| 層 | 檢查內容 | 工具 | 失敗條件 |
|---|---|---|---|
| **① 定義合規** | `owner` 必填、`mode` 合法、`name` 符合 DNS-1123、目標 ns 必須以 `ai-` 開頭 | awk | 任一違規 |
| **② 鏡像 CVE** | 部署鏡像的 HIGH / CRITICAL 漏洞 | **Trivy** | `critical > max-critical` 或 `high > max-high`，**且沒有有效 waiver** |

### 設計取捨

#### 例外優先於「調數字」

- 超標時**不放寬** `max-critical`，而是走 waiver。
- waiver 需要四個欄位：
  - `waiver-id`
  - `waiver-approver`
  - `waiver-reason`
  - `waiver-expires`
- 四欄缺一無效；到期後自動失效。
- 詳細模型見下方「例外（waiver）模型」。

#### 計數基準：`count-fixable-only`

- 預設 `true`：只計算「有修補版本」的漏洞，也就是 Trivy `--ignore-unfixed`。
- 若全量計數，`max-critical=0` 會讓任何真實鏡像必然紅，GATE 失去可用性。
- 全量數字仍會寫進 `trivy.json` 並印在日誌，只是不作為放行依據。
- 要回到全量嚴格計數：`count-fixable-only=false`。

#### 掃部署鏡像

- 鏡像本身是會被部署、暴露攻擊面的實體。
- 掃它能驗證 Trivy 鏈路與 Gate 語義。
- 等 internal／external 接入真實制品後，只需把 `scan-image` 換成 modelcar。

## 資源

| 檔案 | 內容 |
|---|---|
| `rbac-scan.yaml` | `minio-dev` 內讀 `minio-info` 的 Role（只給 `get` 單一 Secret） |
| `compliance-scan-task.yaml` | Task `compliance-scan`（5 個 step） |
| `phase1-gated-pipeline.yaml` | Pipeline `phase1-sandbox-gated`（含 GATE） |
| `pipelinerun.yaml` | 觸發範例 |

## 驗證步驟

### Step 1：套用

```bash
cd pipeline/20-phase1-scan

oc apply -f rbac-scan.yaml
oc apply -f compliance-scan-task.yaml
oc apply -f phase1-gated-pipeline.yaml

oc get task.tekton.dev compliance-scan -n modelops-pipelines
oc get pipeline.tekton.dev phase1-sandbox-gated -n modelops-pipelines
```

> ⚠️ 空間：Trivy 漏洞 DB 解壓約 **1GB**。`pipelinerun.yaml` 用 `emptyDir`（吃節點磁碟）；
> 若改成 PVC/`volumeClaimTemplate`，**至少給 8Gi**，否則會 `no space left on device`。

### Step 2：正常路徑（GATE 應通過）

```bash
oc create -f pipelinerun.yaml
oc get pipelinerun.tekton.dev -n modelops-pipelines
```

**通過判據**：
1. 四個 Task 全綠（`resolve-model` / `compliance-scan` / `deploy-model` / `teardown`）
2. PipelineRun results 有 `gate-result=passed`、`report-uri=s3://modelops-artifacts/scans/...`
3. `waiver-applied` 為 `WAIVER-2026-011`（因為 v0.7.1 超標，靠例外放行）或 `none`（未超標）
4. 模型照常部署成功能推理、最後被拆除

### Step 3：讓 GATE 失敗（核心驗證）

**不提供 waiver**、且把 `max-high` 設成 `0`，只要掃到任何（可修補的）HIGH 就擋下：

```bash
oc create -f - <<'EOF'
apiVersion: tekton.dev/v1
kind: PipelineRun
metadata:
  generateName: phase1-gate-fail-
  namespace: modelops-pipelines
spec:
  pipelineRef:
    name: phase1-sandbox-gated
  taskRunTemplate:
    serviceAccountName: pipeline-runner
  workspaces:
    - name: model-src
      configMap:
        name: model-definition
    - name: artifacts
      emptyDir: {}
  params:
    - name: max-critical
      value: "0"
    - name: max-high
      value: "0"
EOF
```

**通過判據**：
1. PipelineRun `Succeeded=False`，`reason=Failed`
2. `compliance-scan` TaskRun 失敗
3. `deploy-model` / `teardown` **完全沒執行**（不是失敗，是沒被觸發）
4. `ai-sandbox` 內沒有新部署的模型

```bash
# 確認後續 Task 沒跑
oc get taskrun.tekton.dev -n modelops-pipelines | grep gate-fail
# 應只看到 resolve-model + compliance-scan
```

### Step 4：確認報告在 S3

```bash
P="mc-$RANDOM"
oc run "$P" -n minio-dev --rm -it --restart=Never --image=quay.io/rhtw/tools:1.2.0 \
  --env="E=$(oc get secret minio-info -n minio-dev -o jsonpath='{.data.AWS_S3_ENDPOINT}' | base64 -d)" \
  --env="A=$(oc get secret minio-info -n minio-dev -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' | base64 -d)" \
  --env="S=$(oc get secret minio-info -n minio-dev -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' | base64 -d)" \
  --command -- /bin/bash -c \
  'mc alias set m "$E" "$A" "$S" >/dev/null && mc ls -r m/modelops-artifacts/scans/'
```

**S3 報告檢查清單**

- [ ] `scans/opt-125m-sim/<timestamp>/` 目錄存在
- [ ] 內含 `trivy.json`：全量掃描結果
- [ ] 內含 `trivy-gate.json`：GATE 計數基準
- [ ] 內含 `trivy.txt`：人類可讀摘要
- [ ] 內含 `config-violations`：定義合規違規
- [ ] 內含 `gate-context.txt`：本次閾值與 waiver 參數

**`gate-result` 檢查**

- [ ] `gate-evaluate` 在 workspace 寫入 `gate-result`，值為 `passed` 或 `failed`
- [ ] `gate-result` 不上傳 S3
- [ ] 下游 `finally` 從 workspace 檔案讀取，不是引用 Task result

**`report-uri=skipped` 排查**

- [ ] 查看 `upload-report` TaskRun 日誌
- [ ] 在 TaskRun workspace 找 `mc-alias.log`
- [ ] 檢查 `mc` 原始錯誤：endpoint 不可達、憑證錯誤、bucket 權限不足

### Step 5：例外（waiver）機制的兩個驗證動作

#### 5.1 驗證「例外會過期」（證明不是永久鬆綁）

把到期日改到**昨天**，其餘參數照舊 → Gate 必須擋下：

```bash
oc create -f - <<'EOF'
apiVersion: tekton.dev/v1
kind: PipelineRun
metadata:
  generateName: phase1-waiver-expired-
  namespace: modelops-pipelines
spec:
  pipelineRef:
    name: phase1-sandbox-gated
  taskRunTemplate:
    serviceAccountName: pipeline-runner
  workspaces:
    - name: model-src
      configMap:
        name: model-definition
    - name: artifacts
      emptyDir: {}
  params:
    - name: max-critical
      value: "0"
    - name: max-high
      value: "999"
    - name: count-fixable-only
      value: "true"
    - name: waiver-id
      value: "WAIVER-2026-011"
    - name: waiver-approver
      value: "platform-team@example.com"
    - name: waiver-reason
      value: "故意過期，驗證例外到期後自動失效"
    - name: waiver-expires
      value: "2026-11-04"      # ← 改成「昨天」的 UTC 日期
EOF
```

**通過判據**：

1. `compliance-scan` TaskRun 失敗，`gate-evaluate` 日誌有
   `例外狀態 : 已過期（2026-11-04 < 今天 2026-11-05）`
   與 `GATE1 FAIL: 例外狀態=已過期 → 不放行`
2. `deploy-model` / `teardown` **完全沒執行**
3. PipelineRun results：`waiver-applied=none`、`gate-result` 非 `passed`

```bash
# 看最新幾筆的 results（gate-result / waiver-applied / report-uri）
oc get pipelinerun -n modelops-pipelines \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.results}{"\n"}{end}' | tail -3
```

#### 5.2 驗證「欄位缺一即無效」

同上，但刪掉 `waiver-approver`（只留 id/reason/expires）：

**通過判據**：日誌 `例外狀態 : 無效（缺少欄位: waiver-approver）` → `GATE1 FAIL`。
重點是**不靜默放行**：殘缺的例外不會被當成有效例外。

#### 5.3 回到嚴格路徑

等到上游釋出修改鏡像：

```yaml
# pipelinerun.yaml
  params:
    - name: scan-image
      value: ghcr.io/llm-d/llm-d-inference-sim:<已重建版本>
    # 四個 waiver-* 全部刪掉（或留空字串）
    - name: max-critical
      value: "0"
```

**通過判據**：

1. 日誌 `例外狀態 : 無例外`、`CRITICAL : 0（上限 0，全量 N）`
2. `GATE1 PASS（CRITICAL 0/0  HIGH ...）`
3. PipelineRun results：`waiver-applied=none`
4. 若仍 FAIL → 鏡像還沒修完

#### 速查

| 目的 | 怎麼改 | 預期 GATE1 | `waiver-applied` |
|---|---|---|---|
| 正常路徑（現況） | waiver 四欄齊備、未過期 | PASS（by waiver） | `WAIVER-2026-011` |
| 證明例外會過期 | `waiver-expires` 改昨天 | FAIL | `none` |
| 證明欄位缺一無效 | 刪 `waiver-approver` | FAIL | `none` |
| 證明超標會擋 | 不給 waiver + `max-high=0` | FAIL | `none` |
| 回到嚴格路徑 | 升級 `scan-image` + 清空 waiver | PASS（無 WARN） | `none` |

## 失敗排查

| 現象 | 原因 | 處置 |
|---|---|---|
| `compliance-scan` 在 `prepare-credentials` 失敗 | ns 前綴不符（目標 ns 不是 `ai-` 開頭） | 確認模型定義 `exposure.namespace: ai-sandbox` |
| `WARN: 取不到 AWS_S3_ENDPOINT` | `rbac-scan.yaml` 未套用 / MinIO 不存在 | `oc apply -f rbac-scan.yaml`、確認 `minio-dev` 有 `minio-info` |
| `trivy-scan` 失敗 `exec: "bash"` | Trivy 鏡像無 bash | 已改 `#!/bin/sh`；若仍錯，確認鏡像版本 |
| Trivy 沒報告但 Task 過關 | 拉不到漏洞 DB（`ghcr.io/aquasecurity/trivy-db`） | 見下方「已知限制」 |
| `upload-report` 全 WARN / 報告 `skipped` | mc 無法寫設定檔（step 非 root、HOME=`/`） | 已設 `MC_CONFIG_DIR=$(workspaces.artifacts.path)/mc`；`mc-alias.log` 會有原始錯誤 |
| `GATE1 FAIL: CRITICAL N > 上限 0` | 鏡像含 CRITICAL 漏洞 | 預設只計可修補漏洞（`count-fixable-only=true`）；仍失敗代表**有修補版本**，該升基礎映像。若確認為可接受風險 → 走 waiver（見下節），不要調高 `max-critical` |
| `GATE1 FAIL: 例外狀態=無效（缺少欄位:...）` / `已過期` | waiver 四欄未齊備或到期 | 補齊 `waiver-id/approver/reason/expires`，`expires` 用 `YYYY-MM-DD` 且晚於今天（UTC） |
| `GATE1 FAIL: 掃描未成功 → 0 漏洞不可信` | Trivy 沒跑完（DB 下載/磁碟/映像） | 看 `trivy.txt` 與 `scan-error`；`no space left on device` → PVC 加大到 8Gi |

## 已知限制

**Trivy 需要下載漏洞資料庫**（來自 `ghcr.io/aquasecurity/trivy-db`，約 100MB+）。

- 若叢集**無法連外**：Trivy 會拿不到 DB，掃描結果為空 → 統計為 0 → **GATE 會「靜默通過」**。
  這是最危險的假陽性。
- 目前程式碼的處理：拿不到報告時記為 0 並印 `WARN`，不阻斷。

**正式環境規劃**：
1. 用 `TRIVY_DB_REPOSITORY` 指向內網鏡像的 DB，或
2. 預先把 DB 下載到 PVC / OCI artifact，用 `--skip-db-update` 讀本地 DB，或
3. 在 Gate 判定裡加一條「掃描必須真的有結果」（`Results` 非空）才算通過

### 掃描失敗的三種典型原因

| 現象（trivy 日誌） | 原因 | 處置 |
|---|---|---|
| `no space left on device` 寫 `trivy-cache/db/trivy.db` | workspace 太小（DB 解壓約 1GB，加上 cache） | PVC 給 ≥ 8Gi；`trivy-scan` 結束已自動清 cache |
| `failed to download ... trivy-db`（連線/憑證） | 叢集無法連外或鏡像被擋 | 設 `TRIVY_DB_REPOSITORY` 指向內網 DB |
| `報告中沒有任何掃描目標` | 映像拉不到 / 掃描目標為空 | 檢查 `scan-image` 與 pull secret |

> 這三種都會讓「漏洞數 = 0」，若沒有 `require-scan-success` 就會**靜默通過**——

