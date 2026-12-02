# Phase 3 收納與逐步驗證手冊

> 目的：把 Phase 3 的模型入口、跨叢集、NeMo Guardrails、policy catalog 與 bundle 驗證
> 收斂成一份可以照順序重跑的 runbook。
>
> 最後校準：2026-11-30
> 適用叢集：GPU `vdbjx`、護欄/治理 `xcjsv`
>
> 相關文件：
> - [`../pipeline/85-phase3-guardrails/README.md`](../pipeline/85-phase3-guardrails/README.md)：護欄操作與 policy catalog
> - [`../pipeline/85-phase3-guardrails/VERIFICATION.md`](../pipeline/85-phase3-guardrails/VERIFICATION.md)：護欄實測與審計缺口
> - [`../models/deploy/VERIFICATION.md`](../models/deploy/VERIFICATION.md)：模型部署與三層驗證
> - [`design/roadmap.md`](design/roadmap.md)：P1/P2 規劃（不在本次收納範圍）

## 0. 驗證範圍與成功基線

> 本文件是 Phase 3 的操作 runbook；護欄操作與實測分別以
> [`../pipeline/85-phase3-guardrails/README.md`](../pipeline/85-phase3-guardrails/README.md)
> 與 [`../pipeline/85-phase3-guardrails/VERIFICATION.md`](../pipeline/85-phase3-guardrails/VERIFICATION.md) 為準。

| 範圍 | 文件 / 證據 |
|---|---|
| MaaS 發佈（註冊校驗 → 發佈 → 匿名 401） | [`80-phase3-maas/VERIFICATION.md`](../pipeline/80-phase3-maas/VERIFICATION.md) |
| GPU 模型 `qwen25-3b` | `models/deploy/VERIFICATION.md`、Route `/v1/models` |
| 跨叢集呼叫 | 本次 runbook §3，`cross=200` |
| NeMo Guardrails output/input rails | `pipeline/85-phase3-guardrails/` |
| Policy catalog（P0） | `pipeline/85-phase3-guardrails/policies/`、`scripts/Pipeline/run-guardrail-policy.sh` |
| Bundle 審計 | `s3://modelops-artifacts/runs/opt-125m-sim/<run>/` |

已驗證的五條 policy：

| Policy | Run | 結果 |
|---|---|---|
| `test-deterministic-pii` | `policy-test-deterministic-pii-85x7t` | `blocked`、prod `3/3` |
| `pii-email-output` | `policy-pii-email-output-ghwz5` | `blocked`、prod `3/3` |
| `prompt-injection-input` | `policy-prompt-injection-input-jkjfn` | input canary `blocked`、prod `3/3` |
| `medical-advice-output` | `policy-medical-advice-output-542vp` | `blocked`、prod `3/3` |
| `benign-control-output` | `policy-benign-control-output-ffp7z` | prod `3/3`、canary 控制組 `blocked` |

五個 run 都是 `pipeline_status=Succeeded`、`fail_mode=closed`、`allow_tested=3`、`files_failed=[]`。

---

## 1. 前置

### 1.1 Context 與環境

```bash
export CTX_GPU=default/api-ocp-vdbjx-sandbox3675-opentlc-com:6443/admin
export CTX_GR=default/api-cluster-xcjsv-dyn-redhatworkshops-io:6443/admin
export GPU_ROUTE=https://qwen25-3b-ai501.apps.ocp.vdbjx.sandbox3675.opentlc.com

oc --context="$CTX_GPU" whoami
oc --context="$CTX_GR" whoami
```

> 叢集 domain 若改變，只需改 `CTX_*` 與 `GPU_ROUTE`；後續命令都用變數。

### 1.2 本機驗證腳本

所有 L1 契約測試（舊階段 12 個 + phase3 4 個）與 verify/precheck 腳本已移到
**gitignored** 的 `local-validation/`（本機目錄，不在 git）。用戶流程不需要 L1；
`pipeline/` 已沒有 `.sh`，叢集操作/診斷腳本集中在 `scripts/Pipeline/`。

需要跑 L1 時，見本機 `local-validation/README.md` 的 `run-archived.sh` 用法；
這不屬於用戶叢集流程。

### 1.3 模型位址

```bash
oc --context="$CTX_GPU" get route qwen25-3b -n ai501
```

期望：`qwen25-3b-ai501.apps.ocp.vdbjx.sandbox3675.opentlc.com`，`Admitted=True`。

---

## 2. 模型對外入口

### 2.1 `/v1/models`

```bash
curl -sk "$GPU_ROUTE/v1/models"; echo
```

通過判據：

```text
HTTP 200
data[].id = qwen25-3b
```

失敗對照：

| 症狀 | 原因 | 處理 |
|---|---|---|
| `503` | Route 不見或 Service 無 endpoint | `oc --context="$CTX_GPU" get route qwen25-3b -n ai501`；缺就重套 `models/deploy/examples/qwen2-5-3b-instruct/03-route.yaml` |
| `404` | Route 存在但 path/service 錯 | 查 `oc get endpoints qwen25-3b -n ai501` |
| `401` | 指到需要鑑權的 MaaS Gateway | 改指模型 Route，不是 MaaS |

### 2.2 Chat

```bash
curl -sk "$GPU_ROUTE/v1/chat/completions" \
  -H 'Content-Type: application/json' \
  -d '{"model":"qwen25-3b","messages":[{"role":"user","content":"ping"}],"max_tokens":16}'; echo
```

期望：`HTTP 200`，`choices[0].message.content` 非空（例如 `Pong! ...`）。

---

## 3. 跨叢集驗證

從護欄叢集 `ai-staging` 打 GPU 模型 Route：

```bash
oc --context="$CTX_GR" \
  run xp-qwen-check -n ai-staging --rm -i --restart=Never \
  --image=curlimages/curl:latest -- \
  sh -c "curl -sk -m 20 -o /dev/null -w 'cross=%{http_code}\n' \
  $GPU_ROUTE/v1/models"
```

期望：

```text
cross=200
```

`503` 先查模型 Route；`000` 查跨叢集網路或 DNS。`--rm` 必須搭配 `-i`，否則會報
`--rm should only be used for attached containers`。

---

## 4. 部署與 baseline 護欄

```bash
cd /mnt/d/demo_project/ai_model_governance_flow/pipeline/85-phase3-guardrails

oc --context="$CTX_GR" apply -f rbac-guardrails.yaml
oc --context="$CTX_GR" apply -f ../40-phase1-full/upload-run-bundle-task.yaml
oc --context="$CTX_GR" apply -f deploy-guardrails-task.yaml
oc --context="$CTX_GR" apply -f verify-guardrails-task.yaml
oc --context="$CTX_GR" apply -f phase3-guardrails-pipeline.yaml
```

跑 baseline：

```bash
oc --context="$CTX_GR" create -f pipelinerun.yaml

RUN="$(oc --context="$CTX_GR" get pipelinerun -n modelops-pipelines \
  --sort-by=.metadata.creationTimestamp -o name | tail -1)"
RUN_NAME="${RUN##*/}"
echo "$RUN_NAME"

oc --context="$CTX_GR" wait "$RUN" -n modelops-pipelines \
  --for=condition=Succeeded --timeout=20m
```

看結果：

```bash
oc --context="$CTX_GR" get "$RUN" -n modelops-pipelines \
  -o jsonpath='{range .status.results[*]}{.name}={.value}{"\n"}{end}'
```

通過判據：

```text
guardrails-status=deployed
block-status=blocked
allow-pass=3
allow-tested=3
bundle-uri=s3://modelops-artifacts/runs/opt-125m-sim/<run>/
```

再看 verify log：

```bash
oc --context="$CTX_GR" logs -n modelops-pipelines \
  "${RUN_NAME}-verify-guardrails" --all-containers=true \
  | grep -E '未泄漏|3/3|fail_mode'
```

期望：

```text
驗證策略 : 已攔截（未泄漏 "hello"）
生產策略 : 3/3 透傳
OK: 護欄有效（... fail_mode=closed）
```

---

## 5. Policy Catalog 驗證

### 5.1 只印 PipelineRun

```bash
cd /mnt/d/demo_project/ai_model_governance_flow
export OC_CONTEXT="$CTX_GR"
export MODEL_BASE_URL="$GPU_ROUTE/v1"
POLICY_DIR=pipeline/85-phase3-guardrails/policies

DRY_RUN=1 bash scripts/Pipeline/run-guardrail-policy.sh \
  "$POLICY_DIR/pii-email-output.yaml"
```

確認 `canary-rule`、`canary-probe-message`、`deterministic-check` 與 `expected` 映射正確。

### 5.2 跑 input rail

```bash
bash scripts/Pipeline/run-guardrail-policy.sh \
  pipeline/85-phase3-guardrails/policies/prompt-injection-input.yaml
```

期望：

```text
canary-rail-type=input
block-status=blocked
allow-pass=3
allow-tested=3
```

### 5.3 跑 deterministic PII

```bash
bash scripts/Pipeline/run-guardrail-policy.sh \
  pipeline/85-phase3-guardrails/policies/test-deterministic-pii.yaml
```

期望：

```text
deterministic-check=true
block-status=blocked
allow-pass=3
```

> 這條的 rule 故意寫成不命中的 `XYZ123`，所以 `blocked` 只能由 `actions.py` 的 email regex 產生。

### 5.4 跑 allow 控制

```bash
bash scripts/Pipeline/run-guardrail-policy.sh \
  pipeline/85-phase3-guardrails/policies/benign-control-output.yaml
```

期望：

```text
policy-rail-type=output
allow-pass=3
allow-tested=3
block-status=blocked   # 這是 canary 控制組，不是受測 policy 被攔
```

---

## 6. Bundle 驗證

```bash
RUN="$(oc --context="$CTX_GR" get pipelinerun -n modelops-pipelines \
  --sort-by=.metadata.creationTimestamp -o name | tail -1)"
RUN_NAME="${RUN##*/}"

oc --context="$CTX_GR" logs -n modelops-pipelines \
  "${RUN_NAME}-upload-run-bundle" --all-containers=true \
  | grep -E '收集 :|上傳 :|WARN|BUNDLE_OK'
```

通過判據：

```text
收集 : guardrails.json
收集 : guardrails-deploy.json
收集 : nemoguardrails-*.yaml
收集 : gr-canary.json
收集 : gr-prod-1.json / gr-prod-2.json / gr-prod-3.json
上傳 : 8 成功 / 0 失敗
BUNDLE_OK s3://modelops-artifacts/runs/opt-125m-sim/<run>/
```

`bundle.json` 的 `files` 應含 9 項，`files_failed=[]`。

若使用 MinIO Console 或 `mc`，檢查：

```text
s3://modelops-artifacts/runs/opt-125m-sim/<run>/bundle.json
```

---

## 7. 已知限制（收納時必讀）

| 限制 | 影響 | 下一步 |
|---|---|---|
| `config_hash` 只算 production `config.yml` + `rails.co` | block policy 的受測規則在 canary，hash 不是它的指紋；`actions.py` 也不在 hash | P1 加 `canary_config_hash`、把 actions.py 納入 hash |
| 未記錄 `expected` / `tested_role` | `benign-control-output` 的 `block-status=blocked` 是 canary 控制組，容易被誤讀 | P1 加 `expected`、`tested_role` |
| production 控制組 label 仍叫 `policy-<name>` | label 不能區分 control/tested | P1 加 `governance.modelops/role` |
| `bundle-required=false` | bundle 上傳失敗不一定讓 run 失敗 | 需要硬門禁時改 true |
| same-model judge | qwen25-3b 自評對同義詞/品牌名不穩 | P1 加 deterministic/topical/dedicated judge |
| 冷啟動延遲 | 首次 self-check 約 13–26s | 門檻已放寬 30s；正式環境需 p95 校準 |

完整的 P1/P2 規劃見 [`design/roadmap.md`](design/roadmap.md)。

---

## 8. Phase 3 收納 Checklist

- [x] 模型 Route `/v1/models` 200，model id `qwen25-3b`
- [x] chat 200，內容非空
- [x] `ai-staging` 跨叢集 `cross=200`
- [x] baseline guardrails `Succeeded`、`blocked`、`3/3`
- [x] input rail prompt injection `blocked`
- [x] deterministic PII `blocked`（rule 不命中仍攔下）
- [x] allow 控制 `3/3`
- [x] bundle 9 檔、`files_failed=[]`
- [x] 五條 policy 結果寫入 `pipeline/85-phase3-guardrails/VERIFICATION.md`
- [x] 本機驗證腳本移到 `local-validation/`（gitignored）
- [x] P1/P2 規劃移到 `docs/design/roadmap.md`
