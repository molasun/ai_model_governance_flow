# 專案現況（2026-11-30）

> 一頁看完：做到哪、證據在哪、還欠什麼。
> 逐項判據在各自的 `VERIFICATION.md`；本檔只做索引與結論。

## 1. 三個階段

| 階段 | 狀態 | 一句話 | 證據 |
|---|---|---|---|
| **Phase 1**（`ai-sandbox`） | ✅ 閉環 | 掃描 → 部署 → 紅隊 → 拆除 → 人工批准 → 交接檔 | [`40-phase1-full/VERIFICATION.md`](../pipeline/40-phase1-full/VERIFICATION.md) |
| **Phase 2**（`ai-staging`） | ✅ 四切片 | 部署（保留）／授權（最小角色）／評測（GuideLLM）／登記（Registry） | [`50-phase2-staging/VERIFICATION.md`](../pipeline/50-phase2-staging/VERIFICATION.md) |
| **Phase 3**（MaaS） | ✅ 第一步 | 只發佈「已登記」的版本；對外受 API key 保護 | [`80-phase3-maas/VERIFICATION.md`](../pipeline/80-phase3-maas/VERIFICATION.md) |
| **Phase 3 · 切片 F**（護欄） | ✅ 已收納 | input/output rails、deterministic PII、policy catalog；5 條 policy 實測通過，bundle 完整 | [`phase3-closeout.md`](phase3-closeout.md) / [`85-phase3-guardrails/`](../pipeline/85-phase3-guardrails/README.md) |

```
Phase 1                Phase 2                      Phase 3
GATE1 ─┐               deploy-staging               verify-registry-entry
GATE2 ─┼→ handoff ───→ grant-access          ────→ publish-maas
approval┘   (S3)       benchmark                    （Subscription→AuthPolicy→ModelRef）
                       register-model               ＋ 匿名必須 401
                            │                             │
                            └──── bundle / registry-record ┴─ bundle(stage=maas)
```

## 2. 端到端判據（想驗一次就照這個跑）

| # | 判據 | 指令 | 期望 |
|---|---|---|---|
| 1 | Phase 1 四種結局 | 依 [`40-phase1-full/VERIFICATION.md`](../pipeline/40-phase1-full/VERIFICATION.md) 的手動驗收卡逐項執行 | 全部 ok |
| 2 | 交接檔校驗 | `oc get taskrun -n modelops-pipelines -l tekton.dev/pipelineTask=verify-handoff --sort-by=.metadata.creationTimestamp` | 最近一筆 `Succeeded`；細節看該 TaskRun log |
| 3 | Registry 有登記 | `oc get maasmodelref -A` / Registry REST | `opt-125m-sim` `v1` |
| 4 | 入口受保護 | `./scripts/maas-key.sh test-unauth --model opt-125m-sim --via-pod` | **401** |
| 5 | 授權後可用 | `./scripts/maas-key.sh test --model opt-125m-sim --key sk-oai-… --via-pod --repeat 5` | **5/5 次 200** |
| 6 | 平台設定合規 | `bash scripts/check-operators.sh --server … --token …` | `[OK] RHCL operator 資源合規` |

## 3. 平台限制（不是我們的 bug，但會讓人誤判）

| 限制 | 症狀 | 應對 |
|---|---|---|
| Registry 無 `DELETE`／`PUT` | 清理測試條目、更新既有 version 都 405 | 更新走 PATCH，失敗記 `unchanged`；測試條目用可識別名稱 |
| Registry 只能經 **Route** 存取 | 直連 ClusterIP 是 `Connection timed out`（NP 只放行 router） | `registry-url` 用 `https://user-registry-rest.apps.<cluster>` + Bearer token |
| `customProperties` 不可用 | 三種形狀都 400 `metadataType not found` | 證據寫 `description`（`key=value` 串） |
| MaaS 對外路徑由平台決定 | 打 `/llm/<model>` 會 **503**（不是 404） | 讀 `LLMInferenceService.status.url`（本叢集 `/ai-staging/<model>`） |
| RHCL operator 預設 CPU 200m | operator 反覆重啟 → AuthPolicy 不 reconcile → 對外 **503 wasm_fail_stream** | `scripts/patch-rhcl-operator.sh`（已接進 `install_gateway.sh` Step 0.1） |
| `groups` 與 `users` 型別不對稱 | `- name: admin` 會 422 | `groups` 用物件、`users` 用純字串 |

## 4. 技術債（有記錄、暫無解）

| 債 | 觸發時間 | 影響 |
|---|---|---|
| API key 90 天上限，`expiresAt` 被伺服器忽略 | 2027-02-21 | key 靜默失效，對外呼叫 401 |
| `patch-rhcl-operator.sh` 改的是 CSV，**升級會回退** | 每次 RHCL 升級 | 又回到 200m → 對外 503（`--check` 可巡檢） |
| Registry 沒有刪除端點，`opt-125m-smoke` 清不掉 | 隨時（審計被問時） | 只能從 Dashboard／DB 處理 |
| `ai-staging` 明文橋 + 無 NetworkPolicy | 對外流量若誤指到橋 | 目前靠 `MaaSModelRef` 指向 KServe 後端避免 |
| **MaaS 鑑權間歇 500（約 10%）** | 帶 key 呼叫偶發 `500 Internal Server Error.`；網關 flags/upstream 皆空（本地回絕），Authorino 報 `selected_subscription` 不存在；`maas-api` 的 `subscriptions/select` 每次都 200 → wasm-shim ⇄ Authorino 競態 | 客戶端重試；`publish-maas` 已內建 5 次重試（全失敗機率 ~1e-5）。**建議上報 Red Hat** |

## 5. 下一步（建議順序）

| 優先 | 事項 | 為什麼 | 成本 |
|---|---|---|---|
| 0 | **P1.1 審計語義**（canary hash / expected / tested_role） | 5 條 policy 功能正確，但 bundle 目前會讓人誤讀 | 0.5–1 天 |
| 1 | **計量**（按 key 統計 token） | 對外已開，但說不清「誰用了多少」——治理鏈最後一環是斷的 | 半天 |
| 2 | GPU advisor `admit` | 當前叢集可驗（需求 8 卡 vs 供給 0），為切真 GPU 做準備 | 半天 |
| 3 | Phase 3 `unpublish` | 現在收回入口只能手動刪 CR | 半天 |
| 4 | Phase 2 → 3 的 Trigger 化（`publish-request.json`） | 去掉「手動 oc create + 手填 version」 | 1 天 |
| 5 | 審批 UI（`app/`）／GitOps（`gitops/`） | 演示價值低於上面四項 | — |

> Phase 3 的逐步驗收已收斂到 [`phase3-closeout.md`](phase3-closeout.md)；
> P1/P2 的護欄與 audit 規劃見 [`design/roadmap.md`](design/roadmap.md)。

## 6. 名詞對照（避免誤讀舊文件）

| 舊寫法 | 實際情況 |
|---|---|
| `PRODUCTION-READY`（PLAN 裡的狀態） | 這版 Registry 只有 `LIVE` / `ARCHIVED`；「通過哪些 Gate」記在 `description` |
| `gate=n/a` | **本階段不適用**，不是「沒做」也不是「失敗」 |
| `benchmark.pass=false` 但 run 綠 | `benchmark-required=false`：數字照記、不阻斷（模擬器數字無容量參考價值） |
| `published-unverified` | 已發佈但**沒能證明**入口受保護（5xx/取不到位址）；不是成功 |
