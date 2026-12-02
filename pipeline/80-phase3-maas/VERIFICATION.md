# Phase 3 · 發佈到 MaaS 驗證

## 0. 前置

```bash
oc get llminferenceservice opt-125m-sim -n ai-staging \
  -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}{"\n"}'
# True

oc get ns ai-staging \
  -o jsonpath='{.metadata.labels.maas\.opendatahub\.io/gateway-access}{"\n"}'
# true

oc get crd | grep -E "maasmodelrefs|maasauthpolicies|maassubscriptions"
```

Registry 必須已有 `opt-125m-sim` 的 `v1` 條目。

## 1. 情境：已登記版本發佈

```bash
oc create -f pipeline/80-phase3-maas/pipelinerun.yaml

RUN="$(oc get pipelinerun -n modelops-pipelines \
  --sort-by=.metadata.creationTimestamp -o name | grep phase3-maas | tail -1 | cut -d/ -f2)"

oc get pipelinerun "$RUN" -n modelops-pipelines \
  -o jsonpath='{range .status.results[*]}{.name}={.value}{"\n"}{end}'
```

**判據**

| result | 期望 |
|---|---|
| `registry-found` | `true` |
| `publish-status` | `published` |
| `modelref-ready` | `true` |
| `unauth-code` | `401` 或 `403` |
| `gateway-url` | `https://maas.../ai-staging/opt-125m-sim/v1` |

**治理物件**

- `MaaSSubscription/opt-125m-sim-basic`：`tokenRateLimits 100/1m`
- `MaaSAuthPolicy/opt-125m-sim-access`：包含 `maas-subjects` 指定的群組／使用者
- `MaaSModelRef/opt-125m-sim`：`modelRef.kind=LLMInferenceService`，不是 bridge

**端到端**

```bash
# 匿名 → 401/403
bash scripts/maas-key.sh test-unauth --model opt-125m-sim --via-pod

# 帶 key → 200
bash scripts/maas-key.sh create \
  --name k2 \
  --subscription opt-125m-sim-basic \
  --env-file .env.local

source .env.local

bash scripts/maas-key.sh test \
  --model opt-125m-sim \
  --key "$MAAS_API_KEY" \
  --via-pod
```

判據：

- 匿名呼叫不可回 200。
- 帶 key 回 200，且回應有 `usage.total_tokens`。
- 從本機呼叫若得到 500／000，先改用 `--via-pod`；本機代理與 DNS 可能干擾。

**審計包**

`bundle.json` 必須有：

- `stage=maas`
- `maas.status=published`
- `maas.unauth_verified=true`
- `maas.gateway_url`
- `files` 含 `maas.json`、`registry-check.json`、`maas-governance.yaml`、`maas-modelref.yaml`
- `files_failed=[]`

## 2. 情境：Registry 版本不存在

把 `pipelinerun.yaml` 的 `model-version` 改成不存在的版本，例如 `v9`：

```yaml
- name: model-version
  value: "v9"
```

**判據**

- [ ] `verify-registry-entry` 失敗
- [ ] `publish-maas` 的 TaskRun 沒有被建立
- [ ] 既有 `v1` 的對外服務仍可正常呼叫
- [ ] bundle 仍有 `registry-check.json`，且記錄找不到版本

## 3. 情境：入口與匿名保護

- 對外路徑以 `LLMInferenceService.status.url` 為準，不硬編碼 `/llm/<model>`。
- 錯誤路徑會得到 503（被 routing 接走但沒有後端），不是 404。
- 匿名呼叫必須 401／403；200 視為發佈失敗。
- `GET /v1/models` 在 simulator 上可能回 500；健康檢查應以實際 chat 為準。
- 多筆同名 `MaaSModelRef` 會干擾路由，先確認 `ai-staging` 沒有舊條目。

## 4. 已知限制

| 限制 | 影響 | 現況 |
|---|---|---|
| 對外路徑由平台決定 | 硬編碼 `/llm/...` 會得到 503 | 讀 `status.url`；必要時用 `gateway-url` |
| RHCL operator CPU 過低 | AuthPolicy reconcile 落後，對外 503 | `scripts/patch-rhcl-operator.sh`，或 `install_gateway.sh` Step 0.1 |
| `owner` 決定訂閱可見性 | 身份不在 owner 時，`/v1/subscriptions` 不列出該訂閱，key 可能建到別的訂閱 | `maas-subjects` 必須包含實際使用者／群組 |
| `groups`／`users` 型別不對稱 | `users` 要字串陣列，`groups` 要物件陣列 | 渲染器已分流；用 `oc explain` 複查 |
| 明文 bridge 仍在 `ai-staging` | 只用於 GATE2／benchmark | 對外 `MaaSModelRef` 指向 `LLMInferenceService` |
| 沒有 429 限流驗證 | `tokenRateLimits` 未壓測 | 屬壓測範圍 |
| MaaS 鑑權偶發 500 | wasm-shim／Authorino 競態，約 10% | 客戶端重試；不影響匿名 401 驗收 |
