# 架構與依賴

## 1. 專案目的

把外部模型（HuggingFace / OCI modelcar / S3）經過
**合規掃描 → 沙箱驗證 → 人工審批 → staging 基準測試 → MaaS 生產發布** 五道關卡，
全程在 Model Registry 留下可審計軌跡，最終以「模型即服務（MaaS）」形式發布給企業使用者。

## 2. 目前三階段流程

| 階段 | namespace | 主要流程 | 現行文件 |
|---|---|---|---|
| Phase 1 Sandbox | `ai-sandbox` | resolve → GATE1 → deploy → GATE2 → teardown → approval → `handoff.json` | [`../../pipeline/40-phase1-full/README.md`](../../pipeline/40-phase1-full/README.md) |
| Phase 2 Staging | `ai-staging` | deploy → grant-access → benchmark → register | [`../../pipeline/50-phase2-staging/README.md`](../../pipeline/50-phase2-staging/README.md) |
| Phase 3 MaaS | `ai-staging` / `MaaS` | verify registry → publish → call model (anonymous 401) | [`../../pipeline/80-phase3-maas/README.md`](../../pipeline/80-phase3-maas/README.md) |
| Phase 3 Guardrails | `ai-staging` | deploy guardrails → verify input/output rails | [`../../pipeline/85-phase3-guardrails/README.md`](../../pipeline/85-phase3-guardrails/README.md) |

## 3. 架構與依賴總覽

```
                     ┌─────────────────────────────────────────────┐
                     │  Operator（一律手動安裝，專案不交付）          │
                     │  metallb / rhcl(Kuadrant) / rhods(RHOAI)    │
                     │  loki / COO / tempo / otel / cert-manager … │
                     └───────────────────┬─────────────────────────┘
                                         │ 只建 operand
 ① metallb ──→ ② gateway ──→ ③ maas ──→ ④（選配）observability
   IP pool      Kuadrant      PostgreSQL     LokiStack usage
   (MaaS 專用)   Authorino     + DSC 開關     DSCI / telemetry
                 Gateway        HardwareProfile usageLogging / Redis
                 Route
                    │
                    └──→ 獨立的 optional 資料面（與 MaaS 無依賴）
                         00-minio → 02-mlflow（依賴 minio bucket）
                         01-model-registry（獨立 PG）
                         03-evalhub（獨立 PG）
```

**硬性順序** ：

| 順序 | 模組 | 理由 |
|------|------|--------------|
| 1 | `metallb/` | Gateway 需要 LoadBalancer IP |
| 2 | `gateway/` | MaaS 的 HTTPRoute 要掛在這條 Gateway 上 |
| 3 | `maas/` | MaaS API 啟動需連 PostgreSQL |
| — | `observability/` | 選配，但依賴 RHOAI 已建立 `redhat-ods-monitoring` |

**清理逆序**（`cleanup.sh all`）：`evalhub → mlflow → registry → minio → maas → gateway → metallb`
（`mlflow` 依賴 `minio` 的 bucket，必須先刪 mlflow）。


## 4. 版本相容矩陣

| 項目 | 3.5（本專案目標） | 3.4 | 備註 |
|------|------------------|-----|------|
| MaaS 開關位置 | `aigateway.modelsAsAService` | `kserve.modelsAsService` | 混用無效 |
| ogx / llamastack | `ogx: Managed` + `llamastackoperator: Removed` | llamastack 仍為主力 | 兩者互斥 |
| tenant CR | `MaasTenantConfig` | `Tenant` | telemetry 開關掛在不同 CR |
| telemetry 欄位 | 3.4.4 之前 `organization_id` / `cost_center` 必須省略 | 同 | 否則 policy 被拒 |
| Dashboard 頁籤 | `modelAsService` / `externalModels` / `genAiStudio` | 部分欄位不存在 | 缺一頁籤就不出現 |

