# Phase 2 staging 驗證

## 0. 前置

```bash
cd pipeline/50-phase2-staging

oc apply -f rbac-model-viewer.yaml
oc apply -f rbac-staging.yaml
oc apply -f grant-model-access-task.yaml
oc apply -f register-model-task.yaml
oc apply -f ../10-phase1-sandbox/teardown-task.yaml
oc apply -f ../10-phase1-sandbox/deploy-model-task.yaml
oc apply -f ../40-phase1-full/upload-run-bundle-task.yaml
oc apply -f ../60-model-eval/benchmark-guidellm-task.yaml
oc apply -f ../70-garak-security/check-evalhub-token-task.yaml
oc apply -f phase2-staging-pipeline.yaml
```

- `ai-staging` 必須有 `maas.opendatahub.io/gateway-access=true`。
- 跨日先重建 EvalHub token：

```bash
bash scripts/refresh-evalhub-token.sh
```

- 準備 Phase 1 的 run id，供 handoff 校驗：

```bash
export PHASE1_RUN="$(oc get pipelinerun -n modelops-pipelines \
  --sort-by=.metadata.creationTimestamp -o name | grep phase1-full | tail -1 | cut -d/ -f2)"
echo "$PHASE1_RUN"
```

## 1. 情境：staging 部署並保留

**目的**：同一支 `deploy-model` 能以參數部署到 `ai-staging`，且不自動拆除。

```bash
# pipelinerun.yaml：run-teardown=false
oc create -f pipelinerun.yaml
```

**判據**

- [ ] `LLMInferenceService` 為 `Ready=True`
- [ ] Deployment 副本數等於 `replicas`（預設 1）
- [ ] `<model>-http-bridge` Deployment／Service 可用
- [ ] `ai-sandbox` 內沒有同名模型
- [ ] `cleanup-status=skipped`
- [ ] `bundle-uri` 路徑含模型名，不是 `runs/unknown/`
- [ ] bundle 的 `stage=staging`

`run-teardown=false` 的結果期望：

```text
model-url          = http://<model>-http-bridge.ai-staging.svc.cluster.local:8080
model-url-cluster  = https://<model>-kserve-workload-svc.ai-staging.svc.cluster.local:8000
cleanup-status     = skipped
bundle-uri         = s3://modelops-artifacts/runs/<model>/<run>/
```

## 2. 情境：開啟 teardown

**目的**：確認 staging 在 `run-teardown=true` 時能完整回收。

```bash
# pipelinerun.yaml：run-teardown=true
oc create -f pipelinerun.yaml
```

**判據**

- [ ] `cleanup-status=torn-down`
- [ ] `ai-staging` 內的模型與 bridge 都被刪除
- [ ] PipelineRun 結束後沒有殘留 `LLMInferenceService`

## 3. 情境：授權

**目的**：確認 `grant-model-access` 只授權指定使用者／群組，且不誤授權。

```bash
oc apply -f rbac-model-viewer.yaml
oc apply -f rbac-staging.yaml
oc apply -f grant-model-access-task.yaml
```

`pipelinerun.yaml`：

```yaml
- name: access-subjects
  value: "alice,group:ml-reviewers"
```

**正向判據**

- [ ] `access-grants=2`
- [ ] `access-binding=opt-125m-sim-access`
- [ ] RoleBinding 的 subjects 為 `User/alice` + `Group/ml-reviewers`
- [ ] `oc auth can-i get llminferenceservices -n ai-staging --as alice` → `yes`
- [ ] `oc auth can-i get llminferenceservices -n ai-staging --as mallory` → `no`

**反向判據**

- [ ] `access-subjects` 留空 → `access-grants=0`、`access-status=skipped`
- [ ] 沒有建立 RoleBinding
- [ ] 命名空間不是 `ai-*` → Task 直接失敗
- [ ] 不支援的前綴（`user:`／`serviceaccount:`）→ 明確失敗

> `modelops-model-viewer` 只給 LLMInferenceService／Service／Pod 狀態；
> 刻意不給 `pods/log`、Secret、Deployment。

## 4. 情境：benchmark

**目的**：確認非阻斷評測能取得數字，且端點不是 `auto:*`。

前置：

```bash
bash scripts/refresh-evalhub-token.sh
```

觸發時保持：

```yaml
- name: benchmark-required
  value: "false"
```

**判據**

- [ ] `benchmark` TaskRun 為 `Succeeded`
- [ ] 非阻斷模式下 `state=error` 不會讓 Pipeline 失敗
- [ ] 日誌顯示 `端點來源 : pipeline`
- [ ] 受測端點等於 `deploy-staging.results.model-url`
- [ ] bundle 有 `benchmark.state`、`output_tokens_per_second`、`report_uri`
- [ ] `benchmark.source=workspace`
- [ ] token 失效時，`check-evalhub` 5 秒失敗、benchmark 未執行

首次執行注意：

- GuideLLM adapter 映像約 7.4 GB，冷拉可能約 4 分鐘。
- `bench-timeout-minutes` 預設需大於啟動 + 評測時間。
- 若出現 `HTTP 000`，先確認 bridge 與 KServe Pod 當下是否正在重啟。

## 5. 情境：Registry 註冊

**目的**：確認 Registry 條目可追溯，且重跑具冪等性。

```yaml
- name: registry-required
  value: "true"
```

**判據**

- [ ] `register-model` TaskRun 為 `Succeeded`
- [ ] `registry-status=registered`（首次）或 `updated`（重跑）
- [ ] 重跑同一 version 時 version id 不變
- [ ] bundle 的 `registry.status`／`model_id`／`version`／`record` 完整
- [ ] Registry 的 `description` 含 `run_id`／`gate`／`approval`／`benchmark_state`
- [ ] `registry-required=false` 且 Registry 不可用時，`status=shadow` 且 run 不失敗

注意：

- 證據寫在 `description` 的 `key=value` 串，不使用 `customProperties`。
- Registry 是軟刪除（`LIVE`／`ARCHIVED`），Task 只寫不刪。
- `model-version` 留空時，每個 run 會建立獨立 version；固定 `v1` 則重跑覆寫同一筆。

## 6. 情境：交接校驗

**目的**：確認沒有 Phase 1 handoff 就不能進 staging。

### 正向

`pipelinerun.yaml` 設定：

```yaml
- name: phase1-run-id
  value: "<PHASE1_RUN>"
- name: handoff-required
  value: "true"
```

**判據**

- [ ] `verify-handoff` TaskRun 為 `Succeeded`
- [ ] `handoff-verified=true`
- [ ] 日誌有 `gate : passed`、`approval : approved`、`交接校驗通過`
- [ ] staging bundle 有 `handoff` 段，且含 `handoff.json`、`handoff-verified.json`
- [ ] Registry `description` 含 `phase1_verified=true`

校驗條件：

| 項目 | 條件 |
|---|---|
| model | 等於本次 `model-name` |
| phase1 run-id | 等於指定的 `phase1-run-id` |
| GATE1 | `gate_result=passed` |
| 審批 | `approval.decision=approved` |
| 審批人 | `require-human-approver=true` 時不可為 `auto-approve`／空 |
| GATE2 | `security.pass` 不可為 `false`；`null` 交由 Phase 1 決定 |

### 反向

把 `phase1-run-id` 改成不存在的 run：

- [ ] `handoff-required=true` 時約 5 秒失敗
- [ ] `deploy-staging` 沒有被建立
- [ ] 錯誤訊息指出取不到 `handoff.json`

## 7. 已知限制

| 限制 | 說明 | 處理 |
|---|---|---|
| staging bundle 沒有 GATE 證據 | `gate`／`security` 段為空，證據在 Phase 1 bundle | 由 Registry 的 `description` 串回 Phase 1 |
| 使用明文 bridge | EvalHub benchmark 驗不了 service-ca 憑證 | Phase 2 引入受信憑證後改 `url-preference=cluster` |
| Registry 無 DELETE | 只有 Archive，且要先歸檔 version | Task 只寫不刪；測試用可識別名稱 |
| Registry `customProperties` 不可用 | 三種格式都回 400 | 證據寫進 `description` |
| Registry 不可用 | 只能降級 shadow | `registry-required=true` 時才硬失敗 |
| staging 保留模型 | `run-teardown=false` 不會自動拆除 | 需要回收時改 `run-teardown=true` |
