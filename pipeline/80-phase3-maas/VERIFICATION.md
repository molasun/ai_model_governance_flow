# Phase 3 · 第一步驗收（發佈到 MaaS）

> 範圍：`verify-registry-entry` → `publish-maas` → 審計包。
> 設計取捨見 [`README.md`](README.md)；本檔只記**判據與實測**。

## 1. 這一版驗的是什麼

| 命题 | 判據 |
|---|---|
| 只發佈「已登記」的版本 | Registry 沒有該 model/version → `verify-registry` 失敗，`publish-maas` 不建立 |
| 發佈後**對外真的受保護** | 匿名呼叫必須 401/403；200 視為失敗 |
| 入口指向 KServe，不是明文橋 | `maas-modelref.yaml` 的 `modelRef.kind=LLMInferenceService` |
| 先裝門再開入口 | `MaaSAuthPolicy`/`MaaSSubscription` 先於 `MaaSModelRef` 套用 |
| 證據可追溯 | `maas.json`、`registry-check.json`、兩份 YAML 進審計包，`bundle.maas` 段可查 |

## 2. L1（維護者本機，已移出 repo）

MaaS 的 L1 契約測試（registry / publish）已移到 `local-validation/`，
不在 repo。本文件只保留叢集/L2 驗證。

## 3. L2 實測（2026-11-23，run `phase3-maas-run-trspn`）

### 3.1 pipeline results

| result | 值 |
|---|---|
| `registry-found` | `true` |
| `publish-status` | **`published`** |
| `modelref-ready` | `true` |
| `unauth-code` | **`401`** |
| `gateway-url` | `https://maas.apps.cluster-xcjsv.dyn.redhatworkshops.io/ai-staging/opt-125m-sim/v1` |

### 3.2 審計包

```json
// bundle.json
"stage": "maas",
"pipeline_status": "Succeeded",
"cleanup": {"status": "n/a", "note": "stage=maas：本階段沒有沙箱資源可拆（拆除屬 Phase 1/2）"},
"maas": {"status": "published", "modelref_ready": "True",
         "unauth_code": "401", "unauth_verified": "true",
         "gateway_url": "https://maas.../ai-staging/opt-125m-sim/v1", "tier": "basic", "reason": "ok"},
"files": ["maas.json","registry-check.json","maas-governance.yaml","maas-modelref.yaml","bundle.json"],
"files_failed": []
```

```json
// maas.json
"tier": "basic", "rate_limit": {"limit": 100, "window": "1m"},
"subjects": {"groups": 1, "users": 0},
"modelref_kind": "LLMInferenceService",
"unauth_code": "401", "unauth_verified": "true", "status": "published"
```

```json
// registry-check.json
"found": true, "registered_model_id": "3", "model_version_id": "4"
```

### 3.3 套用的治理物件

`maas-governance.yaml`：`MaaSSubscription/opt-125m-sim-basic`（`tokenRateLimits 100/1m`、`priority 10`）+ `MaaSAuthPolicy/opt-125m-sim-access`（`groups:[modelops-consumers]`、`users:[]`），兩者都在 `models-as-a-service`。

`maas-modelref.yaml`：`MaaSModelRef/opt-125m-sim`，`modelRef.kind=LLMInferenceService`（**非** http-bridge）。

### 3.4 端到端（不依賴 Task 自述）

```bash
# 匿名 → 401
./scripts/maas-key.sh test-unauth --model opt-125m-sim --via-pod
# → HTTP 401（正確：入口受保護）

# 帶 key → 200（key 必須建在 opt-125m-sim-basic 這個訂閱下）
./scripts/maas-key.sh create --name k2 --subscription opt-125m-sim-basic
./scripts/maas-key.sh test --model opt-125m-sim --key sk-oai-… --via-pod
# → HTTP 200
#   {"model":"facebook/opt-125m","usage":{"prompt_tokens":1,"completion_tokens":8,"total_tokens":9}}
```

兩個實測細節（容易誤判，記下來）：

| 現象 | 真相 |
|---|---|
| Error: 從**本機**呼叫得到 `500 Internal Server Error.`（或 `code=000 time=0`） | 不是平台問題：本機到網關的代理/DNS 路徑有問題。**同一個請求從叢集內送是 200**。用 `--via-pod` 才是可信結果 |
| `GET /v1/models` 回 500 | 模擬器只實作了 `/chat/completions`，沒有 `/models`。用它當健康檢查會誤判 |

## 4. 平台阻塞與根因（這次花最多時間的一段）

### 症狀

新掛上 MaaS 的模型，對外一律 **503**；但所有前置都是綠的：

| 檢查 | 結果 |
|---|---|
| `LLMInferenceService` | `Ready=True`，`status.url` 正常 |
| `MaaSModelRef` | `Ready=True`、`GovernanceAttached`、`RuntimeReady` |
| HTTPRoute | `Accepted=True`、`ResolvedRefs=True` |
| 後端 Service | `appProtocol: https`，endpoints 有 IP |
| 兩個候選路徑（`/llm/...`、`/publishers/...`） | 都 503 |

### 定位過程

| 線索 | 排除的可能 |
|---|---|
| 網關 access log：`503 - wasm_fail_stream` | 不是連不上後端（那會是 UF/UH），是**鑑權 WASM 自己失敗** |
| `BackendTLSPolicy` CRD 不存在、`appProtocol=https` | 不是後端 TLS 問題 |
| `oc get maasmodelref -A` 有兩條同名（`llm` 舊的 Pending） | 同重名會干擾，但刪掉後仍 503 → 只是次要因素 |
| `MaaSAuthPolicy` status：`Waiting for gateway AuthPolicy ... observed generation 7, current generation is 9` | **AuthPolicy 沒 reconcile 完** |
| `kuadrant-operator` pod：`0/1`、RESTARTS 924/14d | reconcile 的執行者本身不健康 |
| `lastState`：`exitCode 137`、reason **`Error`** | 不是 OOMKilled，是被 kubelet 殺 |
| events：`Container manager failed liveness probe`、`/readyz: context deadline exceeded` | 探針超時 |
| Deployment resources：`limits cpu=200m`、`requests cpu=200m` | **CPU 無彈性，根因** |

### 根因

```
RHCL 1.4.3 operator 預設 cpu limit=200m 且 request=limit
  → 30+ watcher + wasm server 週期性打滿 CPU
  → /readyz 超時 → liveness 失敗 → SIGKILL(137) → 重啟
  → reconcile 跑不完 → authpolicy observedGeneration 停在 7
  → 網關 WASM 仍是舊配置，新模型路由查不到策略
  → 請求 fail_stream → 503
```

### 修法與結果

```bash
./scripts/patch-rhcl-operator.sh        # 改 CSV 的 install.spec.deployments，CPU limit → 1
```

| | 修前 | 修後 |
|---|---|---|
| operator | 200m、924 次重啟、CSV `InstallCheckFailed` | 1 核、穩定、CSV `Succeeded` |
| `authpolicy maas-gateway-auth` | `gen=9 / observed=7` | **`gen=9 / observed=9`** |
| 匿名呼叫 | 503 `wasm_fail_stream` | **401** |

**為什麼改 CSV 而不是 Deployment**：Deployment 由 OLM 依 CSV 的 install strategy reconcile，直接改會被覆蓋（事件裡還出現 `NeedsReinstall` 循環）。`Kuadrant` CR 沒有 operator 資源欄位，改它無效。

**調整時機**：裝完 rhcl-operator、建立 Gateway 之前。已整合進 `install_gateway.sh` 的 **Step 0.1**（冪等：合規就直接返回）。

**升級會被覆蓋**：CSV 版本變更後需重跑；`./scripts/patch-rhcl-operator.sh --check` 可放進巡檢（退出碼非 0 = 不合規）。

## 4.5 反向驗證（2026-11-23，run `phase3-maas-badver-nbtkb`）

指定 `model-version: "v9"`（Registry 不存在）：

```
== 註冊校驗：opt-125m-sim / v9 ==
  registered_model : 3
ERROR: Registry 有 opt-125m-sim 但沒有版本 v9 → 版本對不上就不該發佈
```

三點都成立：

| 預期 | 實測 |
|---|---|
| 認出正確的模型（多筆時挑對目標） | `registered_model : 3` ✅ |
| 擋在發佈之前 | TaskRun 只有 `verify-registry`(StepFailed) 與 `upload-run-bundle`(finally)，**`publish-maas` 根本沒建立** ✅ |
| 既有服務不受影響 | 失敗後 `v1` 仍可正常呼叫 ✅ |

## 4.6 平台側已知缺陷：MaaS 鑑權間歇 500（約 10%）

| 觀察 | 證據 |
|---|---|
| 帶 key 呼叫偶發 **500 `Internal Server Error.`**（10 次中 1 次；也曾 3 次中 1 次） | 網關 access log：`500 -  - "-" … "-" outbound\|8000\|…` —— **flags 為空、upstream 為空**，代表在本地過濾鏈就被回絕，請求沒到模型 |
| 同一 request id 的 Authorino 日誌 | `"failed to evaluate CEL expression"` / `expression: "auth.identity.selected_subscription"` / `error: "no such key: selected_subscription"` |
| 排除「訂閱資料有問題」 | `maas-api` 的 `/internal/v1/subscriptions/select` **每次回應 200**；`/v1/subscriptions` 也正常列出 `opt-125m-sim-basic` |
| 排除「第一個請求」假說 | 連續三次全新 pod 各打 1 次 → 3/3 成功 |
| 排除「重複訂閱」 | 26 天前的 `opt-125m-sim-free`（Failed）已刪除，仍會復現 |

結論：**wasm-shim ⇄ Authorino 之間的 `selected_subscription` 傳遞有競態**，屬平台缺陷。

對本專案的影響與處置：

- `publish-maas` 的匿名斷言已做 5 次重試（間隔 6s），單次 10% 失敗 → 全部失敗機率約 1e-5，**驗收判定不受影響**；
- 客戶端若遇到 500，重試即可（同一請求下一次通常 200）；
- 已列入上報清單（見 `docs/status.md` §4 技術債）。

## 5. 已知限制

| 限制 | 影響 | 現況 |
|---|---|---|
| 對外路徑由平台決定（本叢集 `/ai-staging/<model>`，不是 `/llm/<model>`） | 硬編碼會拿到 **503**（被 model-routing 接走但無後端），比 404 更難查 | 已改為讀 `LLMInferenceService.status.url`；`gateway-url` 可覆寫 |
| RHCL operator 預設資源過低 | 新模型對外 503，且所有前置檢查都是綠的 | `patch-rhcl-operator.sh` + `install_gateway.sh` Step 0.1 |
| `MaaSAuthPolicy` / `MaaSSubscription` 的 `owner` 決定「誰看得到這個訂閱」 | 帳號不在 `owner`（groups/users）裡時，`GET /maas-api/v1/subscriptions` **不會列出**該訂閱 → 建 key 只能選別的訂閱 → 呼叫我們的模型得到 **403 `subscription xxx does not include model ai-staging/opt-125m-sim`**（2026-11-23 實測：`admin` 不在 `modelops-consumers`，於是 key 落到了 `llama32-fp8-free`） | 把使用者的身份放進 `maas-subjects`（如 `group:modelops-consumers,user:admin`）後重跑 Phase 3；正式環境應由群組成員管理，不要逐人列舉 |
| `subjects`/`owner` 的欄位型別**不對稱** | `groups` 是 `[]Object`（`- name: x`）、`users` 是 `[]string`（`- x`）。寫成 `- name: admin` 會回 `spec.owner.users[0] in body must be of type string: "object"`。**`users` 一直是空陣列時不會暴露**，一加人就爆 | 渲染器已按 key 分流（`groups` 帶 `name:`、`users` 純字串）；L1 斷言 `users == ["alice"]`，用 `oc explain maassubscription.spec.owner` 可複查 |
| 明文橋仍在 `ai-staging` | 橋只給 GATE2/benchmark 用；對外走 KServe TLS | `MaaSModelRef` 指向 `LLMInferenceService`，不指向橋 |
| 沒有 429 限流驗證 | `tokenRateLimits 100/1m` 已下發但未壓測 | 屬壓測而非驗收 |

## 6. 待補（非阻塞）

| 項目 | 指令 | 期望 |
|---|---|---|
| ~~帶 key 可呼叫~~ | ✅ 已完成（2026-11-23）：`create --subscription opt-125m-sim-basic` → `test --via-pod` → **200**、`total_tokens=9` | — |
| 反向：版本不存在 | `model-version: "v9"` | `verify-registry` 失敗，`publish-maas` 的 TaskRun 不建立 |
| 多環境發佈 | 同模型第二個 MaaS 實例 | 尚未支援（需 `publish-request.json` + Trigger） |
