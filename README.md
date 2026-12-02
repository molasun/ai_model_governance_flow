# AI Model Governance Flow

基於 **Red Hat OpenShift AI 3.5**（on **OpenShift Container Platform 4.22**）的 LLM 模型治理部署流水線（客制化建置）。
以 `jhurlocker/ModelOps` 的 `model_onboarding_pipeline` 為參考藍本，充分利用 OpenShift AI 3.x 原生能力（Model Registry / KServe vLLM / EvalHub / MaaS API），重新設計為可生產化的治理流程。

## 核心目標

把外部模型（HuggingFace / OCI modelcar / S3 權重）經過「合規掃描 → 沙箱驗證 → 人工審批 → staging 基準測試 → MaaS 生產發布」五道關卡，全程在 Model Registry 留下可審計軌跡，最終以「模型即服務（MaaS）」形式發布給企業使用者。

## 設計決策摘要（ADR）

| # | 決策 | 選擇 | 說明 |
|---|------|------|------|
| D1 | Pipeline 引擎 | **Tekton Pipelines** | 沿用參考 repo 技術棧；CD 層保留 ArgoCD GitOps 集成可能性 |
| D2 | 模型來源 | **HF / OCI modelcar / S3 三選一** | `model-source` 參數於 PipelineRun 啟動時指定，接口抽象化 |
| D3 | 平台前置 | **repo 內 `platform-config/` 目錄** | 以 GitOps/腳本方式交付 Model Registry、EvalHub、MinIO、MaaS 前置等 CR |
| D4 | 審批機制 | **自建 UI（範例）+ 標準 API 契約** | 對外暴露 OpenAPI 契約，可被 Jira/ServiceNow/企業 SSO 等第三方替換 |
| D5 | 環境隔離 | **同集群 namespace 隔離（L1）** | 預留 OpenShift Virtualization VM 強隔離（L2）升級路徑 |

## 三階段流水線總覽

```
┌──────────────────────────────────────────────────────────────────────────┐
│                 Model Governance UI（自建審批/觸發 UI）                     │
│                 觸發 PipelineRun / 展示部署計劃 / 批准 / 拒絕              │
└───────────────────────────────┬──────────────────────────────────────────┘
                                 │ 觸發（手動 / EventListener / GitOps）
                                 ▼
┌──────────────────────────────────────────────────────────────────────────┐
│          Tekton Pipeline: model-governance-pipeline                       │
│                                                                            │
│  PHASE 1 · Sandbox（namespace: ai-sandbox，強隔離）                        │
│   resolve-model → compliance-scan(Gate1) → gpu-advisor → provision        │
│   → deploy(vLLM) → security-scan(Gate3, garak) → update-registry          │
│                                                                            │
│  PHASE 2 · Staging（namespace: ai-staging，人工審批）                      │
│   teardown-sandbox → gpu-advisor → submit-plan → wait-approval(Gate2)     │
│   → provision → deploy → grant-access ∥ benchmark(GuideLLM)              │
│   → register(Registry LIVE + 證據；此版無 PRODUCTION-READY 狀態)           │
│                                                                            │
│  PHASE 3 · MaaS（可選，namespace: llm + models-as-a-service）             │
│   production-gate → deploy-maas(LLMInferenceService+MaaSModelRef)         │
│   → configure-governance(Subscription+AuthPolicy) → smoke-test → register │
│   → guardrails(input/output rails + deterministic PII + policy catalog)   │
└──────────────────────────┬────────────────────────────────────────────────┘
        │ 註冊軌跡               │ 報告/結果             │ 評估                │ 發布
        ▼                       ▼                       ▼                     ▼
 ┌──────────────┐      ┌───────────────┐      ┌───────────────┐      ┌───────────────┐
 │ Model        │      │ MinIO (S3)    │      │ EvalHub       │      │ MaaS Gateway  │
 │ Registry     │      │ 掃描報告/基準  │      │ garak+GuideLLM│      │ (Kuadrant+    │
 │ (MLflow式)   │      │ 結果          │      │               │      │  Authorino)   │
 └──────────────┘      └───────────────┘      └───────────────┘      └───────────────┘
```

## 目錄導航（**實際結構**）

> 早期設計稿曾規劃 `docs/`、`platform/`、`pipeline/`、`app/`、`gitops/` 五個目錄；
> 實際落地的是以下目錄。`app/`、`gitops/` 尚未開始。

| 路徑 | 內容 | 狀態 |
|------|------|------|
| [`platform-config/`](platform-config/) | 平台系統配置（kustomize）：`metallb/` → `gateway/` → `maas/`，選配 `module/`（資料面）與 `observability/` | ✅ 可安裝 |
| [`scripts/`](scripts/) | 安裝／檢查／存取／維運腳本，以及 [`scripts/Pipeline/`](scripts/Pipeline/) 的 Pipeline 操作入口 | ✅ 見 [`scripts/README.md`](scripts/README.md) |
| [`models/`](models/) | 模型註冊設定（`simulated/`、`internal/`、`external/`、`policies/`）與 [`models/deploy/`](models/deploy/) 部署範例 | ✅ 規格見 [`_schema.md`](models/_schema.md) |
| [`docs/`](docs/) | 決策脈絡、API 表面、驗證手冊、Phase 3 收納與後續規劃 | ✅ |
| [`pipeline/`](pipeline/) | Tekton 流水線：Phase 1（GATE1 → deploy → GATE2 → teardown → approval → handoff）＋ Phase 2 Staging＋ Phase 3 MaaS／guardrails | ✅ Phase 1、2、3 已驗證 |
| `app/` `gitops/` | 審批 UI、ArgoCD overlay | ⬜ 未開始 |

## 文件導覽

| 文件 | 用途 |
|---|---|
| [`docs/status.md`](docs/status.md) | **專案現況**：三階段進度、端到端判據、平台限制、技術債、下一步 |
| [`docs/phase3-closeout.md`](docs/phase3-closeout.md) | **Phase 3 收納/逐步驗證**：模型、跨叢集、護欄、policy catalog、bundle |
| [`docs/design/roadmap.md`](docs/design/roadmap.md) | **Phase 3 後續規劃**：audit 語義、FPR、topical、groundedness、toxicity |
| [`docs/verification.md`](docs/verification.md) | **驗證手冊**：每個階段「指令 → 判據 → 失敗對照」，含假陽性總表 |
| [`docs/external-model-usage-logging-runbook.md`](docs/external-model-usage-logging-runbook.md) | **External 模型 + usage logging 復現手冊**：安裝、401/200、log 落地與 cleanup 驗證 |
| [`docs/multi-gateway.md`](docs/multi-gateway.md) | **多 Gateway 指引**（選配）：MetalLB L2 下新增第二個 Gateway 的配置與踩坑 |
| [`docs/design/README.md`](docs/design/README.md) | 設計文檔索引：架構、決策、慣例、歷史、階段計畫、roadmap |
| [`docs/maas-api.md`](docs/maas-api.md) | MaaS API 實測表面（端點、schema、錯誤碼） |
| [`models/_schema.md`](models/_schema.md) | 模型設定檔規格（三種模式、欄位、驗證規則） |
| [`platform-config/README.md`](platform-config/README.md) | 各模組的安裝順序與依賴 |
| [`scripts/README.md`](scripts/README.md) | 腳本用法與參數 |

## 目前進度

| 能力 | 狀態 |
|---|---|
| 平台底座（MetalLB → Gateway → MaaS） | ✅ 已驗證 |
| 治理資料面（MinIO / Registry / MLflow / EvalHub） | ✅ 腳本就緒 |
| 觀測性（usage logging） | ✅ 寫入端驗證（`accepted=sent`）；查詢端未打通 |
| 模型註冊 — simulated | ✅ 端到端（安裝 → 401/200 → 回收 → 重建） |
| 模型註冊 — external | ✅ 端到端（外部 vLLM，經 MaaS 治理） |
| 模型註冊 — internal | ⏳ 設定檔就緒，需 GPU 環境驗證 |
| 治理（授權 / 限流） | ✅ 實測 401 / 403 / 429 |
| Tekton 流水線 — Phase 1（沙箱） | ✅ GATE1（Trivy+waiver）／GATE2（garak ASR）／人工門禁／資源回收／審計包，四種結局全驗 |
| Tekton 流水線 — Phase 2（staging） | ✅ 四切片：部署（保留）／授權（最小角色）／評測（GuideLLM）／註冊（Model Registry） |
| 晉級憑據（handoff → verify） | ✅ Phase 1 產 `handoff.json`，Phase 2 逐項校驗；自動批准不可偽裝人批准 |
| Phase 3 MaaS（Registry 校驗 → 發佈 → 匿名 401） | ✅ 獨立 `phase3-maas` pipeline；已驗證 `published` + 匿名 401 |
| Phase 3 護欄（input/output rails + deterministic PII + policy catalog） | ✅ 5 條 policy 實測通過；見 [`phase3-closeout.md`](docs/phase3-closeout.md) |
| GPU advisor / Phase 3 計量與 key 輪換 | ⬜ 未開始 |
| 審批 UI（`app/`）、GitOps（`gitops/`） | ⬜ 未開始 |

## 快速開始

```bash
# 1. 確認 Operator 就緒
bash scripts/check-operators.sh

# 2. 平台底座（順序不可顛倒）
bash scripts/install_metallb.sh
bash scripts/install_gateway.sh
bash scripts/install_maas.sh

# 3.（選配）治理資料面
bash scripts/install_minio.sh
bash scripts/install_model_registry.sh

# 4.（選配）觀測性
bash scripts/install_observe.sh --with-dsci-monitoring --with-telemetry --with-usage-logging

# 5. 模型註冊（先 dry-run 驗 schema，零風險）
bash scripts/install_model.sh --file models/simulated/opt-125m.yaml \
  --policy models/policies/opt-125m-sim.yaml --dry-run

bash scripts/install_model.sh --file models/simulated/opt-125m.yaml \
  --policy models/policies/opt-125m-sim.yaml --server <api> --token <tkn>

# 6. 取得使用者 API key 後呼叫
bash scripts/maas-key.sh create --name my-key --subscription opt-125m-sim-free --env-file .env.local
```

逐步驗收請照 [`docs/verification.md`](docs/verification.md)；
Phase 3 的模型/跨叢集/護欄/policy 驗收看 [`docs/phase3-closeout.md`](docs/phase3-closeout.md)，
後續 P1/P2 規劃看 [`docs/design/roadmap.md`](docs/design/roadmap.md)。
