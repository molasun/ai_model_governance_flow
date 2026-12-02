# M0 — Tekton 基建驗證

> 目標：確認 Tekton Pipelines 可用，並跑通一條「參數 → Task → 結果」的最小 Pipeline。
> 不碰任何模型邏輯；這是後續 M1（simulated 閉環）的地基。

## 資源

| 檔案 | 資源 | 用途 |
|---|---|---|
| `rbac.yaml` | Namespace + ServiceAccount + Role/RoleBinding | PipelineRun 執行所需的最小權限 |
| `echo-task.yaml` | `Task echo-task` | 回顯參數 → 寫 taskResult |
| `mock-pipeline.yaml` | `Pipeline mock-pipeline` | 串接兩個 echo-task，驗證參數/結果傳遞 |
| `pipelinerun.yaml` | `PipelineRun mock-pipeline-run` | 觸發一次 run 的範例 |

## 驗證步驟

### Step 0：確認 Tekton operator 就緒

```bash
bash scripts/check-operators.sh --server https://api.<cluster>:6443 --token "$(oc whoami -t)"
```

判據：`openshift-pipelines-operator-rh` 顯示 `PASS` 或 `OPT`。
- `PASS` → CSV Succeeded 且 `clustertasks.tekton.dev` CRD 已註冊
- `OPT` → CSV Succeeded 但 operand CRD 未註冊（`TektonInstallerSet` 尚未 reconcile）

再確認 Tekton 的 CRD 是否已註冊（operand 就緒的關鍵）：

```bash
oc get crd | grep tekton.dev
# 需見 tasks.tekton.dev / pipelines.tekton.dev / pipelineruns.tekton.dev
```

若 CRD 缺失，先讓 operand reconcile：

```bash
oc get tektonconfig,tektonpipeline
oc get tektoninstallerset
```

### Step 1：套用資源

```bash
cd pipeline/00-infra
oc apply -f rbac.yaml
oc apply -f echo-task.yaml
oc apply -f mock-pipeline.yaml
```

### Step 2：觸發一次 PipelineRun

```bash
oc apply -f pipelinerun.yaml
# 或直接 tkn 啟動（若有 tkn CLI）：
# tkn pipeline start mock-pipeline -s pipeline-runner -p message=hello-modelops-m0 -n modelops-pipelines
```

### Step 3：觀察結果

```bash
# PipelineRun 狀態
oc get pipelinerun -n modelops-pipelines

# 等它跑完（Succeeded）
oc get pipelinerun mock-pipeline-run -n modelops-pipelines -o jsonpath='{.status.conditions[?(@.type=="Succeeded")].status}{"\n"}'

# 看 step1 / step2 的 taskResult（驗證參數 + 結果傳遞鏈路）
oc get pipelinerun mock-pipeline-run -n modelops-pipelines -o jsonpath='{range .status.taskRuns}{.pipelineTaskName}{"="}{.status.taskResults[0].value}{"\n"}{end}'
```

## 通過判據

1. `oc get pipelinerun` 顯示 `Succeeded=True`
2. step1 的結果 = `echoed: hello-modelops-m0 @ <timestamp>`
3. step2 的結果 = `echoed: from-step1: echoed: hello-modelops-m0 @ <timestamp> @ <timestamp>`
   （證明 `$(tasks.step1.results.echoed)` 的串接成功，參數與結果傳遞鏈路全通）

## 失敗排查

| 現象 | 原因 | 處置 |
|---|---|---|
| PipelineRun 卡 Pending | SA 權限不足 / 無 image pull 權限 | 檢查 `oc get pods -n modelops-pipelines`、`oc describe pipelinerun` |
| `CouldntGetTask` / `CouldntGetPipeline` | Task/Pipeline 未套用或 namespace 錯 | `oc get task,pipeline -n modelops-pipelines` |
| task pod ImagePullBackOff | `ubi9/ubi-minimal` 拉不到（需 registry 權限） | 換成叢集可拉的基礎映像，或確認 pull secret |
| CRD 缺失 `no matches for kind` | Tekton operand 未 reconcile | 見 Step 0 |
| **`oc get pipeline` 查不到、但 `already exists`** | **叢集同時裝了 Tekton 與 Kubeflow Pipelines，`pipeline` 短名撞車**（`pipelines.tekton.dev` vs `pipelines.pipelines.kubeflow.org`） | 一律用**完整資源名**：`oc get pipeline.tekton.dev` / `task.tekton.dev` / `pipelinerun.tekton.dev` |

> ⚠️ **本叢集實測**（2026-11-05）：`oc get pipeline`（短名）會被解析到 Kubeflow 的
> `pipelines.pipelines.kubeflow.org`，導致 Tekton 的 Pipeline「已存在但查不到」的假象。
> 查 Tekton 資源務必帶 `.tekton.dev` 後綴。

## 下一步（M1）

M0 通過後，M1 會新增：
- `resolve-model`（從 MinIO 讀模型清單，輸出 model name + mode）
- `deploy-model`（呼叫 `install_model.sh --file models/simulated/opt-125m.yaml`）
- `teardown`（呼叫 `uninstall_model.sh`）

這些 Task 沿用 M0 驗證過的「params 進、results 出」契約；M1 起 `pipeline-runner` SA 需擴充
對 `ai-sandbox` namespace 的 resource 管理權限（M0 刻意保持最小）。
