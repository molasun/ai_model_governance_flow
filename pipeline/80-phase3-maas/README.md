# Phase 3 · MaaS 對外

## 0. 責任分工

| 階段 | 職責 | 產出 |
|---|---|---|
| Phase 1 | 掃描 → 紅隊 → 人工批准 → 交接檔 | `handoff.json` |
| Phase 2 | 部署到 `ai-staging` + 登記到 Model Registry | `Ready=True` 實例 + `<model>/<version>` |
| **Phase 3** | 把已登記版本發佈到 MaaS | `MaaSModelRef` + `MaaSAuthPolicy` + `MaaSSubscription` |

Phase 3 是獨立 Pipeline，不在 Phase 2 內；Phase 2 每天跑，不代表每天重新發佈。

## 1. 流程與設計重點

```text
verify-registry-entry → publish-maas → upload-run-bundle(stage=maas)
```

- **只發佈已登記的版本**：沒有 Registry 條目就不對外開。
- **先做框架、再開流量**：先套 Subscription／AuthPolicy，最後才套 ModelRef。
- **ModelRef 指向 `LLMInferenceService`**
- **匿名呼叫 200 視為失敗**：必須 401／403。
- 對外路徑由 `LLMInferenceService.status.url` 決定，不硬編碼 `/llm/<model>`。

## 2. 前置

```bash
# MaaS CRD
oc get crd | grep -E "maasmodelrefs|maasauthpolicies|maassubscriptions"

# staging namespace 必須允許 Gateway 掛載
oc get ns ai-staging \
  -o jsonpath='{.metadata.labels.maas\.opendatahub\.io/gateway-access}{"\n"}'

# 模型已部署
oc get llminferenceservice opt-125m-sim -n ai-staging \
  -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}{"\n"}'

# Registry 已有對應版本
bash scripts/check-registry.sh
```

預期：`true`、`True`、Registry 可達。

## 3. 套用與執行

```bash
# 首次
oc apply -f pipeline/80-phase3-maas/rbac-maas.yaml
oc apply -f pipeline/80-phase3-maas/verify-registry-entry-task.yaml
oc apply -f pipeline/80-phase3-maas/publish-maas-task.yaml
oc apply -f pipeline/80-phase3-maas/phase3-maas-pipeline.yaml

# 跑（model-version = Phase 2 登記的版本）
oc create -f pipeline/80-phase3-maas/pipelinerun.yaml
```

`maas-subjects` 必須包含「要用 key 的身份」，例如：

```yaml
- name: maas-subjects
  value: "group:modelops-consumers,user:admin"
```

## 4. 快速驗證

完整實測見 [`VERIFICATION.md`](VERIFICATION.md)。

- [ ] `registry-found=true`
- [ ] `publish-status=published`
- [ ] `modelref-ready=true`
- [ ] `unauth-code=401` 或 `403`
- [ ] 帶 key 呼叫回 `200` 且有 `usage.total_tokens`
- [ ] bundle `stage=maas`，含 `maas` 段與 `registry-check.json`

```bash
RUN="$(oc get pipelinerun -n modelops-pipelines \
  --sort-by=.metadata.creationTimestamp -o name | grep phase3-maas | tail -1 | cut -d/ -f2)"

oc get pipelinerun "$RUN" -n modelops-pipelines \
  -o jsonpath='{range .status.results[*]}{.name}={.value}{"\n"}{end}'

bash scripts/maas-key.sh test-unauth --model opt-125m-sim --via-pod
```

帶 key 驗證：

```bash
bash scripts/maas-key.sh create \
  --name demo-key \
  --subscription opt-125m-sim-basic \
  --env-file .env.local

source .env.local

bash scripts/maas-key.sh test \
  --model opt-125m-sim \
  --key "$MAAS_API_KEY" \
  --via-pod
```

## 5. 失敗模式

| 情況 | 行為 |
|---|---|
| Registry 沒有模型／版本 | `required=true` → 失敗，不發佈 |
| Registry 401／連不上 | 失敗並指出 token 或連線問題 |
| 缺 MaaS API 群組 | `maas-required=false` → skipped；`true` → 失敗 |
| discovery 被 RBAC 擋 | 明確報 Forbidden，不誤導成缺 CRD |
| `oc apply` MaaS 資源 Forbidden | 缺 `rbac-maas.yaml` |
| `LLMInferenceService` 未 Ready | 不發佈 |
| namespace 缺 `gateway-access=true` | 不發佈 |
| `MaaSModelRef` 未 Ready | 等 `wait-seconds` 後失敗 |
| 匿名呼叫 200 | 立刻失敗 |

## 6. 已知限制

| 限制 | 說明 |
|---|---|
| 對外路徑由平台決定 | 硬編碼 `/llm/...` 會得到 503；以 `status.url` 為準 |
| RHCL operator 預設 CPU 過低 | 會導致 AuthPolicy 未 reconcile、對外 503；用 `scripts/patch-rhcl-operator.sh` |
| `owner` 決定訂閱可見性 | 身份不在 `owner` 時，`/v1/subscriptions` 不會列出該訂閱 |
| `groups` 與 `users` 型別不對稱 | `groups` 是物件陣列，`users` 是字串陣列 |
| 明文 bridge 仍在 `ai-staging` | 只用於 GATE2／benchmark；對外走 KServe TLS |
| 沒有 429 限流驗證 | `tokenRateLimits` 已下發，但未壓測 |
| MaaS 鑑權偶發 500 | 平台 wasm-shim／Authorino 競態；客戶端重試即可 |

## 7. 相關文件

- [`VERIFICATION.md`](VERIFICATION.md) — 叢集驗證與已知限制
- [`../../docs/maas-api.md`](../../docs/maas-api.md) — API 認證、路徑與 external 陷阱
- [`../50-phase2-staging/README.md`](../50-phase2-staging/README.md) — Phase 2 部署與登記
- [`../../docs/design/roadmap.md`](../../docs/design/roadmap.md) — 後續 P1/P2
