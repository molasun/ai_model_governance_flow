# Pipeline 索引與跨階段約定

> `pipeline/` 的入口文件。個別階段的參數、流程與實測放在各模組 README／VERIFICATION；
> 本文只保留模組索引、跨階段介面、共同 Tekton 約定與目前狀態。

## 模組索引

| 目錄 | 內容 | 入口 |
|---|---|---|
| `00-infra/` | Tekton 基建與最小 PipelineRun | [`00-infra/README.md`](00-infra/README.md) |
| `10-phase1-sandbox/` | Phase 1 最小閉環：resolve → deploy → teardown | [`10-phase1-sandbox/README.md`](10-phase1-sandbox/README.md) |
| `20-phase1-scan/` | GATE1：Trivy + 定義合規 + waiver | [`20-phase1-scan/README.md`](20-phase1-scan/README.md) |
| `30-phase2-approval/` | 人工門禁 `wait-approval`（ConfigMap／外部 API） | [`30-phase2-approval/README.md`](30-phase2-approval/README.md) |
| `40-phase1-full/` | 完整 Phase 1：GATE1 → deploy → GATE2 → teardown → approval → handoff | [`40-phase1-full/README.md`](40-phase1-full/README.md) |
| `50-phase2-staging/` | Phase 2：部署 → 授權 → 評測 → 註冊 | [`50-phase2-staging/README.md`](50-phase2-staging/README.md) |
| `60-model-eval/` | GuideLLM／EvalHub 評測 | [`60-model-eval/README.md`](60-model-eval/README.md) |
| `70-garak-security/` | GATE2：garak 紅隊與 ASR 判定 | [`70-garak-security/README.md`](70-garak-security/README.md) |
| `80-phase3-maas/` | Phase 3：Registry 校驗 → 發佈 → 匿名 401 | [`80-phase3-maas/README.md`](80-phase3-maas/README.md) |
| `85-phase3-guardrails/` | Phase 3：NeMo Guardrails 部署與驗證 | [`85-phase3-guardrails/README.md`](85-phase3-guardrails/README.md) |

## 跨階段介面

```text
Phase 1（40-phase1-full）
  resolve → GATE1 → deploy → GATE2 → teardown → approval
  → handoff.json（gate / security / approval / bundle_uri）

Phase 2（50-phase2-staging）
  verify-handoff → deploy-staging → grant-access → benchmark → register
  → 同一筆 Registry 條目（registered / updated）

Phase 3（80 / 85）
  verify-registry-entry → publish-maas → 匿名 401
  → deploy-guardrails → verify-guardrails
```

關鍵契約：

- Phase 1 approval 是推進 staging 的唯一人工門；Phase 2 不重複批准。
- Phase 2 的 `verify-handoff` 從 S3 取 `handoff.json`，不靠人抄 `gate-result`／`approval-decision`。
- Phase 3 只發佈「已登記」的版本；匿名呼叫必須 401/403。
- 護欄是額外一跳，不改 MaaS 發佈；可獨立回滾。

## 共同 Tekton 約定

- Pipeline 與 PipelineRun 都用 `taskRunTemplate.serviceAccountName: pipeline-runner`。
- `finally` 內的 Task 只能平行執行，不能使用 `runAfter`；需要同步時用 workspace 檔案。
- `finally` 不引用「可能沒執行」的 Task result；狀態由 workspace 檔案推導。
- 跨 Task 共用的 workspace 用 `volumeClaimTemplate`，不要用 `emptyDir`。
- Task 儘量複用 `scripts/install_model.sh` / `uninstall_model.sh` 等既有腳本，不重寫部署邏輯。
- 中間產物落 S3；每次 run 的證據進 `bundle.json`。

## 常見跨階段坑

| 症狀 | 根因 | 處置 |
|---|---|---|
| `oc get pipeline` 查不到，但 `oc create` 說已存在 | Tekton 與 Kubeflow 的 `pipeline` 短名衝突 | 用 `pipeline.tekton.dev` / `task.tekton.dev` / `pipelinerun.tekton.dev` |
| SA 是 `pipeline` 而不是自訂的 | Tekton v1 忽略頂層 `serviceAccountName` | 用 `taskRunTemplate.serviceAccountName` |
| `oc get namespace` 回 NotFound 但 ns 存在 | namespace 是 cluster-scoped，namespace Role 給不了 `get` | 加只讀 ClusterRole，並區分 forbidden 與 NotFound |
| `finally` 完全沒跑 | finally 引用了未執行 Task 的 result | finally 參數與執行無關；狀態改讀 workspace |
| bundle 只有 `bundle.json` | `emptyDir` 不跨 TaskRun | 改用 `volumeClaimTemplate` |
| Trivy `no space left on device` 卻 GATE1 PASS | PVC 小於 Trivy DB，掃描失敗被記成 0 漏洞 | PVC ≥ 8Gi；`require-scan-success=true` |
| 失敗後 sandbox 還留著模型 | `teardown` 在 tasks 被上游失敗短路 | `finally` 的 `teardown-fallback` 兜底 |
| `no runAfter allowed under spec.finally` | finally 內不允許排序 | 用檔案當同步點，不用 `runAfter` |
| GATE2 的 `/v1/models` 穩定 503 | 沙箱打了 MaaS 對外位址，但沒有後端 | 沙箱走 `url-preference=cluster` 或 `bridge` |
| GATE2 卡 600 秒才 failed | Service 只服務 TLS，EvalHub 無法注入 CA | 沙箱走明文 bridge；preflight 帶／不帶 `-k` 各驗一次 |
| Registry 一直 HTTP 000 | `rhoai-model-registries` NetworkPolicy 只放行 router | 走 Route + Bearer token，直連 ClusterIP 會被丟包 |
| 新模型對外 503 `wasm_fail_stream` | RHCL operator CPU 200m，reconcile 落後 | `scripts/patch-rhcl-operator.sh` 拉到 1 核 |

## 目前狀態

| 能力 | 狀態 | 位置 |
|---|---|---|
| GATE1（Trivy + 定義合規 + waiver） | ✅ | [`20-phase1-scan/`](20-phase1-scan/) |
| GATE2（garak 紅隊，ASR 可追溯） | ✅ | [`70-garak-security/`](70-garak-security/) |
| 人工門禁（approved/rejected/timeout） | ✅ | [`30-phase2-approval/`](30-phase2-approval/) |
| 資源回收（`nothing-to-do`/`torn-down`/`skipped`） | ✅ | [`10-phase1-sandbox/`](10-phase1-sandbox/) |
| Phase 2 四切片（部署／授權／評測／註冊） | ✅ | [`50-phase2-staging/`](50-phase2-staging/) |
| 晉級憑據自動化（handoff + verify） | ✅ | [`50-phase2-staging/`](50-phase2-staging/) |
| Phase 3 MaaS 發佈（`published` + 匿名 401） | ✅ | [`80-phase3-maas/`](80-phase3-maas/) |
| Phase 3 護欄（input/output rails、deterministic、policy catalog） | ✅ | [`85-phase3-guardrails/`](85-phase3-guardrails/) |
| GPU advisor `admit` / `rightsize` | ⬜ 待建 | — |
| Phase 3 計量／key 輪換／下架／自動觸發 | ⬜ 未做 | — |

刻意保留的限制：

- `ai-staging`／`ai-sandbox` 沒有 NetworkPolicy；沙箱明文 bridge 對整個叢集可達。
- Registry 是軟刪除，且 `customProperties` 不可用；證據存 `description`。
- 共享叢集的最小權限只能做到「不額外授予」，無法回收平台基線。

## 相關文件

- [`../README.md`](../README.md) — 三階段流水線藍圖與 ADR
- [`../docs/status.md`](../docs/status.md) — 專案現況與下一步
- [`../docs/verification.md`](../docs/verification.md) — 逐階段驗收手冊
- [`../docs/design/phase2-staging.md`](../docs/design/phase2-staging.md) — Phase 2 設計
- [`../docs/design/phase3-guardrails.md`](../docs/design/phase3-guardrails.md) — Guardrails 設計
- [`../scripts/README.md`](../scripts/README.md) — 可複用 install／uninstall 腳本
