# 完整 Phase 1 — 掃描 + 人工門禁 + 部署 + 審計包

## 流程

```
resolve-model ─▶ compliance-scan(GATE1) ─▶ deploy-model ─▶ security-scan(GATE2) ─▶ teardown ─▶ wait-approval(HITL)
                       │                                        │                                │
                       └── gate-result / waiver ───────────────┘                                │
                                                                                                 ▼
                                     finally: teardown-fallback（兜底）─▶ upload-run-bundle（一定執行）
                                     → s3://<bucket>/runs/<model>/<run-id>/
```

| 情境 | 停在哪 | 審計包內容 |
|---|---|---|
| GATE1 失敗（超標且無 waiver） | `compliance-scan` | gate=failed、掃描摘要，**無** approval |
| GATE2 擋下（ASR 超標／掃描失敗） | `security-scan` | gate=passed + security=pass:false，**無** approval；`cleanup.status=torn-down`（teardown 被短路） |
| 人工拒絕 / 逾時 / 無效審批 | `wait-approval` | gate + security 證據 + approval=rejected/timeout/invalid |
| 部署失敗 | `deploy-model` | gate + `cleanup.status=torn-down` |

> `finally` 內的兩個 Task 是**平行**執行，而且 Tekton 禁止 `spec.finally` 用 `runAfter`
> （實測被 admission webhook 擋下：`no runAfter allowed under spec.finally`）。
> 所以同步靠檔案：`teardown-fallback` 寫 `cleanup-status.txt`，`upload-run-bundle` 等它出現
> （最多 150s）再寫索引；等不到就記 `cleanup: null` 並留 WARN。

## 前置注意事項

| # | 項目 | 為什麼 |
|---|---|---|
| 1 | **`artifacts` 的 storage 至少 8Gi** | Trivy 漏洞 DB 解壓後約 **1GB**，再加 cache、`trivy.json`、報告；給 1Gi 會在寫 `trivy.db` 時 `no space left on device`（2026-11-06 實測踩到） |
| 2 | `artifacts` 必須用 `volumeClaimTemplate` 或共用 PVC | `emptyDir` 是「每個 TaskRun 各自一個空目錄」，`finally` 只看得到自己的 `bundle.json`（`model=unknown`） |
| 3 | 集群要有預設 StorageClass（RWO 即可） | `volumeClaimTemplate` 由 Tekton 動態建立 PVC；沒預設 SC 會一直 Pending |
| 4 | 每條 run 建一張 1 張 PVC（8Gi） | Tekton 隨 PipelineRun 建立；量大時注意 namespace 儲存配額 |
| 5 | Trivy 需要能取得漏洞 DB | 無法連外時改 `TRIVY_DB_REPOSITORY`／預先快取 DB + `--skip-db-update`；掃描失敗現在會 **GATE1 FAIL**（不再假通過） |
| 6 | `bundle-required=true`（預設） | 審計包上傳失敗會讓 run 失敗；要寬鬆可設 `false`（會留 WARN） |

> 掃描結束後 `trivy-scan` 會 `rm -rf trivy-cache` 回收約 1GB，但仍建議 8Gi——
> 兩次掃描（全量 + `--ignore-unfixed`）與報告會同時存在。

## 使用 `finally` 上傳的技術選擇

Tekton 的失敗是「短路」的：Task 失敗 → 後續 Task 不建立。
如果把上傳放在最後一個 Task，**最需要留檔的失敗情境恰好不會留檔**。
`finally` 保證執行（Pipeline 失敗也跑），這是審計能成立的前提。

### 兩個 Tekton 陷阱

1. **finally 引用「沒執行過的 Task」的 result → 整個 finally 被跳過**
   GATE1 失敗時 `wait-approval` 根本沒跑，若把 `$(tasks.wait-approval.results.decision)`
   當參數傳進去，Tekton 會把它放進 `skippedTasks`
   * 本實作的 finally **只收** `run-id` 與 S3 連線參數，其餘（gate / 審批 / 模型名）
   * 全部由 Task 讀 workspace 檔案推導（`gate-result`、`critical`、`high`、`report-uri`、
   `gate-context.txt`、`approval-record.json`），讀不到就降級為 `unknown` / `none`。

2. **finally 的 result 在 Pipeline results 要用 `finally.` 前綴**
   `$(finally.upload-run-bundle.results.bundle-uri)`
   * 寫成 `$(tasks.…)` 會 `InvalidTaskResultReference`。

## S3 拓樸

```
s3://modelops-artifacts/
├── scans/<model>/<timestamp>/        ← M2 既有：完整掃描報告（trivy.json 等，較大）
└── runs/<model>/<run-id>/            ← 本目錄新增：run 級審計包
    ├── bundle.json                   ← 索引：gate 結果 / waiver / 審批決策 / 檔案清單
    ├── gate-context.txt              ← 本次閾值與 waiver 參數
    ├── config-violations             ← 定義合規違規數
    ├── trivy.txt                     ← 人可讀掃描摘要
    ├── approval-record.txt           ← 人可讀審批記錄
    └── approval-record.json          ← 機器可讀審批記錄
```

- `run-id` = PipelineRun 名稱 = 審批單號（`plan-id`），三個地方同一個鍵，事後可對帳。
- **不重複存 `trivy.json`**：`bundle.json` 用 `gate.report_uri` 指回 `scans/`。
- 只有小檔進 bundle，所以一次 run 的額外儲存成本是 KB 級。

### `bundle.json` 的審計欄位：

| 欄位 | 意義 |
|---|---|
| `pipeline_status` | 本次 run 整體：`Succeeded` / `Failed` / `Completed` |
| `gate.result` / `gate.scan` | Gate 判定 / 掃描是否真的跑完（`ok`/`failed`） |
| `gate.waiver_applied` vs `waiver_requested` | **實際生效**的例外 vs 你**請求**的例外（過期/缺欄位時前者是 `none`） |
| `gate.waiver_status` / `waiver_expires` | 例外為何沒生效（`已過期（…）`／`無效（缺少欄位…）`／`無例外`） |
| `approval.decision` / `approver` / `plan_id` | 誰批准或拒絕、屬於哪條 run |
| `security.state` / `attack_success_rate` / `pass` / `provider_pass` / `asr_source` | GATE2 判定，以及 ASR 是從 job JSON 哪一層解析出來的（`null` = 四層都沒命中，屬「無證據」不是「安全」） |
| `cleanup.status` / `target` / `note` | 清理結果：`nothing-to-do`（teardown 已清）／`torn-down`（失敗路徑被兜底）／`skipped`（`run-teardown=false`，刻意保留）／`failed`；`note` 說明原因 |
| `security.endpoint_kind` | 呼叫端點：`sandbox-plain-bridge`（沙箱明文跳板）／`cluster-service-tls`／`maas-gateway` |

## ⚠️ workspace 必須跨 TaskRun 共用

| 綁定方式 | 跨 TaskRun 可見？ | 適用 |
|---|---|---|
| `emptyDir: {}` | ❌ 各自獨立 | 單一 Task 內多 step 共用（如 `compliance-scan` 的 5 個 step） |
| `volumeClaimTemplate` | ✅ Tekton 為這條 run 建一張 PVC，所有 TaskRun 共用 | **本 Pipeline 必需** |
| `persistentVolumeClaim`（預先建） | ✅ 但多條 run 會互踩 | 需自己做隔離/清理 |

`pipelinerun.yaml` 因此改用：

```yaml
  - name: artifacts
    volumeClaimTemplate:
      spec:
        accessModes: ["ReadWriteOnce"]
        resources:
          requests:
            # 8Gi：Trivy 漏洞 DB 解壓約 1GB，1Gi 會直接 ENOSPC（2026-11-06 實測）
            storage: 8Gi
```

## 資源

| 檔案 | 內容 |
|---|---|
| `phase1-full-pipeline.yaml` | Pipeline `phase1-full`（6 個 Task + `finally` 兜底清理與審計包） |
| `upload-run-bundle-task.yaml` | Task `upload-run-bundle`（產生 `bundle.json` 並上傳） |
| [`../10-phase1-sandbox/teardown-task.yaml`](../10-phase1-sandbox/teardown-task.yaml) | Task `teardown`（**唯一**刪除實作；tasks 路徑與 `finally` 的 `teardown-fallback` 共用，差別只在參數） |
| `rbac-full.yaml` | 讀 `minio-dev/minio-info` 的額外權限 |
| `pipelinerun.yaml` | 觸發範例（ConfigMap 後端 + waiver） |
| `scripts/Pipeline/collect-phase1-evidence.sh` | 一次收齊最近 N 條 run 的驗收證據（只讀，分檔落地） |
| [`VERIFICATION.md`](VERIFICATION.md) | A/B/C/D 手動驗收卡、測試矩陣、S3 檢查指令 |

## 套用

```bash
cd pipeline/40-phase1-full

# 前置
oc apply -f ../10-phase1-sandbox/rbac-sandbox.yaml
oc apply -f ../20-phase1-scan/rbac-scan.yaml
oc apply -f ../30-phase2-approval/rbac-approval.yaml

oc apply -f ../20-phase1-scan/compliance-scan-task.yaml
oc apply -f ../30-phase2-approval/wait-approval-task.yaml

oc apply -f ../70-garak-security/security-scan-garak-task.yaml
# token 前置檢查（run 一開始就驗 EvalHub token，失效 5 秒失敗、不建任何資源）
oc apply -f ../70-garak-security/check-evalhub-token-task.yaml

# 本目錄
oc apply -f rbac-full.yaml
oc apply -f ../10-phase1-sandbox/teardown-task.yaml
oc apply -f upload-run-bundle-task.yaml
oc apply -f phase1-full-pipeline.yaml

oc get task.tekton.dev teardown check-evalhub-token upload-run-bundle -n modelops-pipelines
oc get pipeline.tekton.dev phase1-full -n modelops-pipelines
```

## 觸發與審批

```bash
oc create -f pipelinerun.yaml

# Pipeline 停在 wait-approval 後（plan-id 必填；= PipelineRun 名，見日誌「審批單號」）：
PLAN=$(oc get pipelinerun -n modelops-pipelines --sort-by=.metadata.creationTimestamp \
        -o jsonpath='{.items[*].metadata.name}' | tr ' ' '\n' | tail -1)
oc create configmap approval-gate -n modelops-pipelines \
  --from-literal=plan-id="$PLAN" \
  --from-literal=decision=approved --from-literal=approver="$(oc whoami)" \
  --from-literal=comment="LGTM" --dry-run=client -o yaml | oc apply -f -
```

**審批時會看到 GATE1 證據**（掃描結果是用來判斷的，不是只有模型名）：

```
== 人工門禁（GATE · HITL）：opt-125m-sim ==
  後端     : configmap
  審批單號 : phase1-full-run-abcde
```

`approval-record.txt` 內含 `evidence-gate-result=passed`、`evidence-critical=10`、
`evidence-waiver=WAIVER-2026-011`、`evidence-report-uri=s3://…`；
走 API 後端時同樣欄位會出現在 `/api/plans` 的 payload。

## 快速驗證

- [ ] PipelineRun `Succeeded=True`
- [ ] results 有 `gate-result=passed`、`approval-decision=approved`
- [ ] results 有 `bundle-uri` 或 `handoff-uri`
- [ ] bundle 內 `files_failed=[]`

完整四種結局與實測證據見 [`VERIFICATION.md`](VERIFICATION.md)。

```bash
# Pipeline 層結果（含審計包 URI）
oc get pipelinerun -n modelops-pipelines \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.results}{"\n"}{end}' | tail -2

# 直接看審計包
oc run mc-b -n minio-dev --rm -it --restart=Never --image=quay.io/rhtw/tools:1.2.0 \
  --env="E=$(oc get secret minio-info -n minio-dev -o jsonpath='{.data.AWS_S3_ENDPOINT}' | base64 -d)" \
  --env="A=$(oc get secret minio-info -n minio-dev -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' | base64 -d)" \
  --env="S=$(oc get secret minio-info -n minio-dev -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' | base64 -d)" \
  --command -- /bin/bash -c \
  'mc alias set m "$E" "$A" "$S" >/dev/null && mc ls -r m/modelops-artifacts/runs/'
```

## 已知限制

| 限制 | 影響 | 後續 |
|---|---|---|
| `artifacts` 必須是 PVC（`volumeClaimTemplate`） | 用 `emptyDir` 時 bundle 只有自己的檔案 | 已在 `pipelinerun.yaml` 改好；需要集群有預設 StorageClass |
| PVC 隨 PipelineRun 建立 | 每次 run 一張 8Gi PVC | Tekton 會在 run 刪除時一併清掉；量大時可改用固定 PVC + 清理 Job |
| 審計包只收小檔 | `trivy.json` 需另外去 `scans/` 取 | 由 `bundle.json` 的 `report_uri` 指路 |
| 上傳仍在 `compliance-scan` 內做一次（`scans/`） | 同一份 run 有兩處寫入 | 下一步（S3 重構）可讓 `compliance-scan` 只寫 workspace，由 bundle 統一上傳 |
| `bundle-required=true` 時 S3 掛掉會讓 run 失敗 | 審計優先於「跑完」 | 可用 `bundle-required=false` 放寬（會留 WARN） |
| 未做 retention | `runs/` 會持續累積 | MinIO lifecycle：`runs/` ≥ 1 年，`scans/` 可較短 |