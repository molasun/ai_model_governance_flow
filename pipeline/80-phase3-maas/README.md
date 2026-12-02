# Phase 3 · MaaS 對外（第一步：把已登記的模型發佈上去）

> 本目錄目前只有一件事：**把 Phase 2 已經部署、已經登記的模型版本，掛進 MaaS 治理面，並驗證它真的受保護。**
> 計量（按 key 統計 token）、key 輪換、下架屬後續範圍。
>
> 逐項驗收：[`VERIFICATION.md`](VERIFICATION.md)；API 行為與 external 陷阱：
> [`../../docs/maas-api.md`](../../docs/maas-api.md)。

## 0. 責任分工（2026-11-23 定案）

| 階段 | 做什麼 | 產出 |
|---|---|---|
| Phase 1 | 掃描 → 紅隊 → 人工批准 → 交接檔 | `handoff.json`（gate / security / approval） |
| Phase 2 | **部署到 `ai-staging`** + **登記到 Model Registry** | `Ready=True` 的實例 + `<model>/<version>` 條目 |
| **Phase 3（本目錄）** | **把已登記的版本發佈到 MaaS**（對外可達、受 API key 保護） | `MaaSModelRef` + `MaaSAuthPolicy` + `MaaSSubscription` |

Phase 3 是**獨立流水線**（`phase3-maas-pipeline.yaml`），**不在** Phase 2 內。

### 為什麼曾經寄居在 Phase 2 尾部，又為什麼拆掉

第一版為了用最少的活動部件驗證「發佈這件事能不能成立」，把 `publish-maas` 掛在 Phase 2 pipeline 尾端
（預設 `false`）。驗證期這是合理的：資料（`ai-staging` 的實例）與上下文（`gate/approval`）都在同一條 run 裡。

但它有兩個問題，所以 2026-11-23 拆掉：

1. **責任混淆**：Phase 2 的職責是「部署成功 + 登記」，不含對外。混在一起會讓人以為
   「staging 跑完就等於對外開了」。
2. **漂移風險**：Phase 2 可以每天跑，發佈不該每天做；綁在一起會出現
   「Registry 記了 v1，但 MaaS 上還是上一次部署」。

### 獨立之後，怎麼避免「又回到人抄參數」

Phase 3 的輸入不是人手抄的字串，而是 Phase 2 沉澱下來的**兩個事實**：

| 事實 | 來源 | Phase 3 怎麼用 |
|---|---|---|
| 模型跑起來了 | `ai-staging` 的 `LLMInferenceService`（`Ready=True`） | `publish-maas` 的前置檢查 |
| 這個版本被登記了 | Model Registry 的 `<model>/<version>` 條目 | `verify-registry-entry` 逐項比對 |

**只發佈「已登記」的版本**是這條 pipeline 的第一關：沒有登記就對外開，等於開了一個沒有身分、
沒有審計來源的端點。

> 未來若要「Phase 2 結束自動觸發 Phase 3」，正確做法是 Phase 2 輸出
> `publish-request.json`（model / version / run-id / gate / approval），由 Trigger 觸發本条 pipeline。
> 這樣既不回到人抄，也不必把兩件事綁在同一條 run 裡。

## 1. 為什麼不是「重跑 install_model.sh」

| | `install_model.sh` | 本 pipeline |
|---|---|---|
| 起點 | 只有 `models/*.yaml` | `ai-staging` 已有 `Ready=True` 的實例 **且 Registry 有條目** |
| 做什麼 | 建 `LLMInferenceService` + `MaaSModelRef` + 治理 | 只做「後三件」：`MaaSSubscription`、`MaaSAuthPolicy`、`MaaSModelRef` |
| 誰觸發 | 人工腳本 | 獨立 PipelineRun（或未來的 Trigger） |

三件資源都複用 `install_model.sh` 驗證過的結構（`scripts/lib/model-render.sh`），沒有新發明。

## 2. 三個關鍵設計

### ① 先裝門、再開入口

```
MaaSSubscription  ┐
MaaSAuthPolicy    ┴→ 先套用（治理生效，但還沒有入口）
MaaSModelRef      ──→ 最後才開入口
```

反過來會有一段「**可呼叫但無鑑權**」的窗口。L1 契約測試（local-validation）有斷言專門守這個順序。

### ② `MaaSModelRef` 指向 `LLMInferenceService`，**不是**明文橋

Phase 2 的 `model-url` 是 `http://<model>-http-bridge:8080`（GATE2/benchmark 的沙箱跳板）。
對外必須走 KServe 自己的 TLS 後端：

```yaml
spec:
  modelRef:
    kind: LLMInferenceService   # ← 不是 bridge
    name: <model>
```

否則等於把「跳過憑證校驗」的那一跳暴露給外部流量。L1 契約測試也斷言 `kind` 與「不含 bridge」。

### ③ 對外路徑由平台決定，不要硬編碼

```bash
oc get llminferenceservice <model> -n ai-staging -o jsonpath='{.status.url}'
# 2026-11-23 實測：http://maas.<domain>/ai-staging/opt-125m-sim
```

Task 會把 `http:` 換成 `https:`，再接 `/v1/...`。**不要**寫死 `/llm/<model>`：
同一支 MaaS 在不同部署上可能用 `/llm/...`、`/ai-staging/...` 或 `publishers/...`，
路徑不對的症狀是 **503**（被 model-routing 規則接走但沒有後端），不是 404。

需要時用 `gateway-url` 覆寫；`maas-domain` 只在讀不到 `status.url` 時當 fallback。

### ④ 匿名呼叫 200 = 發佈失敗

最後一步不是「能呼叫就好」，而是「**不帶 key 必須被拒**」：

| 匿名結果 | 判定 |
|---|---|
| 401 / 403 | 正確 |
| **200** | **失敗**（對外無鑑權比不能呼叫更糟） |
| 其他 | WARN（路由可能還沒收斂） |
| 未給 `maas-domain` | `unauth=n/a` + WARN（不假裝驗過） |

## 3. 權限：兩把 token，不可混用

| 用途 | 憑據 | 端點 |
|---|---|---|
| 管理（建/撤 key） | OIDC（`oc whoami -t`） | `POST /maas-api/v1/api-keys` → 201 |
| 呼叫模型 | MaaS API key（`sk-oai-…`） | `POST /llm/<model>/v1/chat/completions` → 200 |
| 撤銷 | OIDC | `DELETE /maas-api/v1/api-keys/{id}` → `status: revoked` |

`MaaSAuthPolicy.subjects` 決定「誰有資格」：用 **group** 而不是 user，日後加人只改群組成員。

**key 由人建立、pipeline 只驗證**（`scripts/maas-key.sh`）。理由：建 key 需要 OIDC token（24h 過期，
和 `evalhub-token` 同類問題），而 API key 是長期憑證，塞進 pipeline 等於多一個要輪換的東西。

## 4. 怎麼跑

```bash
# ① 一次（首次）
oc apply -f pipeline/80-phase3-maas/rbac-maas.yaml          # 🔑 先給 MaaS 資源的寫入權
oc apply -f pipeline/80-phase3-maas/verify-registry-entry-task.yaml
oc apply -f pipeline/80-phase3-maas/publish-maas-task.yaml
oc apply -f pipeline/80-phase3-maas/phase3-maas-pipeline.yaml

# ② 建一把 key（人做一次；需要 OIDC token）
./scripts/maas-key.sh create --name demo-key
#   → 拿 sk-oai-…，寫進 Secret（見輸出的提示）

# ③ 確認前置（缺一項就會擋在第一步）
oc get crd | grep -E "maasmodelrefs|maasauthpolicies|maassubscriptions"
oc get ns ai-staging -o jsonpath='{.metadata.labels.maas\.opendatahub\.io/gateway-access}{"\n"}'
oc get llminferenceservice opt-125m-sim -n ai-staging -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}{"\n"}'

# ④ 跑（model-version 填 Phase 2 登記的版本，例：v1）
oc create -f pipeline/80-phase3-maas/pipelinerun.yaml

# ⑤ 驗證（人做一次，或 CI）
./scripts/maas-key.sh test-unauth --model opt-125m-sim       # 應 401/403
./scripts/maas-key.sh test --model opt-125m-sim --key sk-oai-…
```

## 5. 快速驗證

完整實測與平台阻塞記錄見 [`VERIFICATION.md`](VERIFICATION.md)。

| 檢查 | 期望 | 依據 |
|---|---|---|
| `registry-found` | `true` | `verify-registry-entry` 比對 Registry |
| `publish-status` | `published` | Task result |
| `modelref-ready` | `true` | `MaaSModelRef.status.conditions[Ready]` |
| `unauth-code` | **401 / 403** | 匿名呼叫；`200` 視為失敗 |
| 帶 key 呼叫 | `200` + `usage.total_tokens` | docs/maas-api.md §6 實測 |
| bundle | `stage=maas`，含 `maas` 段與 `registry-check.json` | 本輪新增 |

## 6. 失敗模式（都設計成「吵鬧的失敗」）

| 情況 | 行為 |
|---|---|
| Registry 沒有該模型／版本 | `required=true` → 失敗（不發佈未登記的東西） |
| Registry 401 / 連不上 | 失敗並指出 token 或連線問題 |
| 缺 MaaS API 群組 | `maas-required=false` → `skipped`；`true` → 失敗 |
| **discovery 被 RBAC 擋** | 明確報「查不到 MaaS API 群組（Forbidden）」——不會誤導成「缺 CRD」（2026-11-23 實測踩到：`oc get crd` 是 cluster-scoped，SA 沒權限） |
| `oc apply` MaaS 資源 Forbidden | 缺 `rbac-maas.yaml`（ai-staging 的 ModelRef 寫入、models-as-a-service 的 policy/subscription 寫入） |
| `LLMInferenceService` 未 Ready | 不發佈 |
| ns 缺 `gateway-access=true` | 不發佈（否則 ModelRef Ready 但呼叫 404） |
| `MaaSModelRef` 未 Ready | 等 `wait-seconds`（預設 180s）後失敗 |
| **匿名呼叫 200** | **立刻失敗** |

## 7. L1（維護者本機，已移出 repo）

MAAS 的 L1 契約測試（registry / publish）已移到 `local-validation/`，
不在 repo。本文件只保留叢集/L2 驗證；用戶不需要跑 L1。

## 8. 這一步刻意不做

| 項目 | 原因 |
|---|---|
| 自動建／輪換 API key | 需要 OIDC token；先用 `maas-key.sh` 人工管 |
| 計量（按 key 統計 token） | 下一階段；先讓「可達且受保護」成立 |
| 429 限流的強制驗證 | 要打滿 `tokenRateLimits` 才有意義，屬壓測 |
| 下架（unpublish） | 需要刪 `MaaSModelRef`；目前無需求 |
| Phase 2 自動觸發 Phase 3 | 需要 `publish-request.json` + Trigger；等有 CI 化需求再做 |
