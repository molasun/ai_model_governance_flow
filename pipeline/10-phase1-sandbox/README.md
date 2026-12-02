# M1 — Phase 1 Sandbox 最小閉環（simulated）

> 目標：用 CPU 模擬器（無需 GPU）跑通「**解析模型 → 部署 → 拆除**」的 Task 鏈路。
> 不做掃描（Gate1/Gate2 留 M2），不做治理（授權/訂閱留 M3）。

## 流程

```
resolve-model ──▶ deploy-model ──▶ teardown
   解析定義          LLMInferenceService    回收資源
   輸出 name/ns      + MaaSModelRef
```

| Task | 職責 | 對應原版 ModelOps |
|---|---|---|
| `resolve-model` | 從模型定義解析 name / mode / namespace，輸出 taskResults | `resolve-model` |
| `deploy-model` | 部署 LLMInferenceService + MaaSModelRef，等 Ready | `deploy-model` |
| `teardown` | 刪除 MaaSModelRef → LLMInferenceService，等 finalizer | `teardown` |

## 資源

| 檔案 | 內容 |
|---|---|
| `rbac-sandbox.yaml` | Namespace `ai-sandbox`（帶 gateway-access）+ `pipeline-runner` 的 Role/RoleBinding |
| `model-definition.yaml` | ConfigMap `model-definition`（語義上等同「模型定義倉庫」） |
| `resolve-model-task.yaml` | Task `resolve-model` |
| `deploy-model-task.yaml` | Task `deploy-model` |
| `teardown-task.yaml` | Task `teardown` |
| `phase1-pipeline.yaml` | Pipeline `phase1-sandbox` |
| `pipelinerun.yaml` | PipelineRun 範例 |

## 驗證步驟

### Step 1：套用資源

```bash
cd pipeline/10-phase1-sandbox

oc apply -f rbac-sandbox.yaml        # 建 ai-sandbox + 權限
oc apply -f model-definition.yaml    # 模型定義 ConfigMap
oc apply -f resolve-model-task.yaml
oc apply -f deploy-model-task.yaml
oc apply -f teardown-task.yaml
oc apply -f phase1-pipeline.yaml
```

確認都建在 `modelops-pipelines`（Task/Pipeline）與 `ai-sandbox`（ns）：

```bash
oc get task.tekton.dev,pipeline.tekton.dev -n modelops-pipelines
oc get namespace ai-sandbox
```

### Step 2：先跑「停在部署後」觀察（建議第一次這樣跑）

把 `run-teardown` 設為 `false`，這樣 Pipeline 跑完部署就停，方便確認模型真的起來：

```bash
oc create -f - <<'EOF'
apiVersion: tekton.dev/v1
kind: PipelineRun
metadata:
  generateName: phase1-observe-
  namespace: modelops-pipelines
spec:
  pipelineRef:
    name: phase1-sandbox
  # ⚠️ 必須用 taskRunTemplate（頂層 serviceAccountName 在 Tekton v1 已 deprecated，可能被忽略）
  taskRunTemplate:
    serviceAccountName: pipeline-runner
  workspaces:
    - name: model-src
      configMap:
        name: model-definition
  params:
    - name: run-teardown
      value: "false"
EOF
```

觀察：

```bash
# PipelineRun 狀態
oc get pipelinerun.tekton.dev -n modelops-pipelines

# 模型是否真的部署
oc get llminferenceservice -n ai-sandbox
oc get maasmodelref -n ai-sandbox
oc get pods -n ai-sandbox

# 部署 Task 的結果（url）
oc get pipelinerun.tekton.dev -n modelops-pipelines \
  -o jsonpath='{range .items[-1:].status.taskRuns}{.pipelineTaskName}{" -> "}{.status.taskResults}{"\n"}{end}'
```

**通過判據**：
1. `resolve-model` 成功且 taskResults 有 `model-name=opt-125m-sim`、`model-namespace=ai-sandbox`
2. `deploy-model` 成功，`LLMInferenceService/opt-125m-sim` 的 `Ready=True`
3. `ai-sandbox` 內有 simulator Pod `Running`

### Step 3：跑完整閉環（含拆除）

```bash
# ⚠️ 用 oc create（pipelinerun.yaml 是 generateName，apply 會報 resource name may not be empty）
oc create -f pipelinerun.yaml     # run-teardown=true
oc get pipelinerun.tekton.dev -n modelops-pipelines
```

**通過判據**：
1. PipelineRun `Succeeded=True`
2. 三個 Task 全綠（`resolve-model` / `deploy-model` / `teardown`）
3. 跑完後 `ai-sandbox` 內**沒有**殘留的 LLMInferenceService / MaaSModelRef

```bash
oc get llminferenceservice,maasmodelref -n ai-sandbox
# → No resources found
```

## 失敗排查

| 現象 | 原因 | 處置 |
|---|---|---|
| `resolve-model` 失敗，`找不到模型定義檔` | ConfigMap workspace 沒掛上 | 確認 PipelineRun 的 `workspaces[].configMap.name=model-definition` |
| **`namespace ai-sandbox 不存在`，但 `oc get ns` 顯示 Active** | **`namespace` 是 cluster-scoped，SA 只有 namespace 級 Role → `oc get namespace` 回 forbidden，被誤判成不存在** | 套用 `rbac-sandbox.yaml` 裡的 `ClusterRole pipeline-namespace-reader`（只給 get/list namespace） |
| **`User "system:serviceaccount:...:pipeline" cannot get ...`（SA 名是 `pipeline` 不是 `pipeline-runner`）** | **PipelineRun 頂層 `serviceAccountName` 在 Tekton v1 已 deprecated，被忽略 → 回退到 `config-defaults` 的預設 SA `pipeline`** | 改用 `taskRunTemplate.serviceAccountName: pipeline-runner`（Pipeline 與 PipelineRun 兩層都寫最保險） |
| `deploy-model` 報 forbidden（SA 確實是 `pipeline-runner`） | `pipeline-runner` 缺 ai-sandbox 權限 | 確認 `RoleBinding pipeline-model-deployer` 存在且 subject 正確 |
| LLMInferenceService 一直不 Ready | 拉不到 `llm-d-inference-sim` 映像 / KServe 未就緒 | `oc describe llminferenceservice -n ai-sandbox`、`oc get pods -n ai-sandbox` |
| `teardown` 逾時 | finalizer 卡住 | `oc get llminferenceservice -n ai-sandbox -o yaml \| grep -A3 finalizers` |
| `oc get pipeline` 查不到 | Tekton 與 Kubeflow 短名撞車 | 用 `pipeline.tekton.dev` / `task.tekton.dev` / `pipelinerun.tekton.dev` |

## 與 M2 的界線

M1 **不做**的事（刻意留給後續）：
- **合規/CVE 掃描**（Gate1）→ M2
- **garak 紅隊掃描**（Gate2）→ M2/M3
- **治理**（MaaSAuthPolicy / MaaSSubscription）→ M3
- **呼叫 `install_model.sh`** → M2 改為 workspace 掛 repo 後接入（屆時 Task 的 params/results 契約不變）

## 設計說明：為什麼用 ConfigMap 當模型定義來源

M1 沒有 git/S3 resolver，用 ConfigMap 模擬「模型定義倉庫」。`resolve-model` 以 **workspace**
掛載它（而非直接把參數傳給下游），是為了：

1. **換來源不改下游**：日後改成 S3 / git / HTTP，只換 `resolve-model` 的 workspace 實作，
   `deploy-model` 完全不受影響（它只吃 taskResults）。
2. **提早驗證**：模型定義的必填欄位（name / mode / exposure.namespace）在第一步就檢查，
   錯誤不用等到部署才爆。

> ⚠️ 換模型時要同步改兩處：本目錄 `model-definition.yaml` 的 ConfigMap 內容，
> 以及 `models/simulated/<name>.yaml`（人工安裝用的同一份定義）。
