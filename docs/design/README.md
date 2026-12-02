# 設計與規劃文檔索引

> 這個目錄放「為什麼這樣設計」與「當時怎麼規劃」，不重複操作手冊。
> 現行狀態與逐步驗收看 [`../status.md`](../status.md)、[`../verification.md`](../verification.md)、
> [`../phase3-closeout.md`](../phase3-closeout.md)。

## 閱讀順序

1. [`architecture.md`](architecture.md)：現行架構、模組依賴、版本相容
2. [`decisions.md`](decisions.md)：ADR、各模組決策、階段決策
3. [`conventions.md`](conventions.md)：歸屬治理、install/cleanup、腳本慣例
4. [`script-standards.md`](script-standards.md)：腳本 header / function / README 分工規範
5. [`history.md`](history.md)：專案演進、踩坑、Phase 7 observability 會話
6. [`phase1-sandbox.md`](phase1-sandbox.md)：Phase 1 歷史設計重建
7. [`phase2-staging.md`](phase2-staging.md)：Phase 2 staging 設計（現行已驗證）
8. [`phase3-guardrails.md`](phase3-guardrails.md)：Phase 3 護欄設計（現行已驗證）
9. [`roadmap.md`](roadmap.md)：後續 P1/P2 規劃

## 文件責任

| 文件 | 內容 | 狀態 |
|---|---|---|
| `architecture.md` | 現行平台與 Pipeline 架構、依賴順序 | 現行 |
| `decisions.md` | ADR、模組決策、跨階段取捨 | 現行 |
| `conventions.md` | 歸屬治理契約、腳本共通慣例 | 現行 |
| `script-standards.md` | 腳本 header / function / 頂層區塊 / README 分工 | 現行 |
| `history.md` | 時間線、踩坑、Phase 7 會話、交接備註 | 歷史，保留原文 |
| `phase1-sandbox.md` | Phase 1 設計重建 | **歷史重建**，非原始 PLAN |
| `phase2-staging.md` | Phase 2 四切片設計 | 現行設計，已驗證 |
| `phase3-guardrails.md` | Phase 3 護欄設計 | 現行已驗證設計 |
| `roadmap.md` | P1/P2 後續規劃 | 現行 |

## Phase 1 的特別說明

Phase 1 完成於 2026-11-06，當時還沒有 `PLAN.md` 慣例；`PLAN.md` 是從 Phase 2 才開始。

因此 [`phase1-sandbox.md`](phase1-sandbox.md) 是**事後重建**，不是當時的原始計畫。
重建來源：

- `pipeline/10-phase1-sandbox/README.md`
- `pipeline/20-phase1-scan/README.md`
- `pipeline/30-phase2-approval/README.md`
- `pipeline/40-phase1-full/README.md`
- `pipeline/40-phase1-full/VERIFICATION.md`
- `pipeline/README.md`
- 本目錄的 `history.md`

## 現行 vs 歷史

- **現行設計**：`architecture.md`、`decisions.md`、`conventions.md`、`phase2-staging.md`、`phase3-guardrails.md`、`roadmap.md`
- **歷史紀錄**：`history.md`、`phase1-sandbox.md`

歷史文件保留當時的日期、狀態與決策，不因現在已實作而改寫；若要更新現行狀態，改
`docs/status.md` 或對應階段的 `README.md` / `VERIFICATION.md`。

舊路徑 `docs/project-history.md`、`docs/phase3-future-plan.md`、
`pipeline/50-phase2-staging/PLAN.md`、`pipeline/85-phase3-guardrails/PLAN.md`
皆已刪除，內容以本目錄為準：

- `project-history.md` → `architecture.md` / `decisions.md` / `conventions.md` / `history.md`
- `phase3-future-plan.md` → [`roadmap.md`](roadmap.md)
- Phase 2 `PLAN.md` → [`phase2-staging.md`](phase2-staging.md)
- Phase 3 `PLAN.md` → [`phase3-guardrails.md`](phase3-guardrails.md)

## 與其他文件的關係

| 想知道 | 看 |
|---|---|
| 現在做到哪 | [`../status.md`](../status.md) |
| 怎麼逐步驗證 | [`../verification.md`](../verification.md) |
| Phase 3 怎麼跑 | [`../phase3-closeout.md`](../phase3-closeout.md) |
| 各階段操作細節 | `pipeline/<stage>/README.md` |
| 各階段測試判據 | `pipeline/<stage>/VERIFICATION.md` |
| 腳本入口 | [`../../scripts/README.md`](../../scripts/README.md) |
