# 治理與腳本慣例

## 1. 歸屬治理契約

這是全專案核心決定「可不可以重跑、及可不可以刪」的機制。**三分法**：

| 資源類型 | 標記 | cleanup 動作 | 設計理由 |
|----------|------|--------------|--------|
| 本專案**新建** | `labels: app.kubernetes.io/managed-by: ai-model-governance-flow` | **刪除**（含 finalizer 等待） | 所有權明確 |
| 本專案**修改**的既有資源（DSC / OdhDashboardConfig / Authorino / Limitador） | `annotations: governance.modelops/modified-by: ai-model-governance-flow` | **還原**：移除流程加的欄位 + 移除標記 | 用 label 會讓 cleanup 誤刪平台資源（GatewayClass 漏洞的根源）；patch 只加欄位，annotation 安全 |
| **絕不可碰**（DSCI） | 不標記 | 不動 | DSCI 原值未記錄，且與 MaaS 拆除無關；刪 DSC 等於拆掉整個 RHOAI |

配套規則：

- 同名資源若 `managed-by` 指向**其他流程** → 一律拒絕覆蓋並中止（`apply_managed` / `guard_managed`）
- 還原用「annotation 優先 + 標記保底」雙保險（annotation 被 operator prune 時仍能判定）
- Authorino 還原**不能**把 `spec.listener.tls` 設成 `null`：CRD 把 `tls` 列為必填，merge patch 的 `null` 只刪 key → 留下 `listener: {ports: {}}` 會被 API server 拒絕。解決方案是還原成 `{enabled: false}`（等同 operator 初始值）
- **刪除順序**：`aigateway.modelsAsAService=Managed` 期間 operator 會持續維護 `redhat-ai-gateway-infra` 與 `maas-api`
  → 必須**先還原開關 → 等元件回收 → 才刪 Namespace**，否則 operator 立刻重建（且連不上已刪的 PG）

### 1. MaaS 資源的歸屬對照

| 資源 | 性質 | 標記 | cleanup maas 的動作 |
|------|------|------|---------------------|
| `01-postgresql` 全部：Namespace `redhat-ai-gateway-infra`、`postgres-creds`、2×`maas-db-config`、PVC `postgres-data`、Service/Deployment `postgres` | 流程新建 | `managed-by: ai-model-governance-flow` | **刪除**（順序：HardwareProfile → Deployment → Service → Secrets → PVC → Namespace） |
| HardwareProfile `gpu` | 流程新建 | `managed-by: ai-model-governance-flow` | **刪除** |
| DSC `default-dsc` | operator 管理的叢集核心配置，本流程僅「配置覆蓋」 | `modified-by: ai-model-governance-flow`（**不加 managed-by**，刪除即拆除整個 RHOAI） | 不刪資源；還原 `aigateway.modelsAsAService → Removed` |
| OdhDashboardConfig `odh-dashboard-config` | 同上（operator reconcile，刪除即被重建） | `modified-by: ai-model-governance-flow` | 不刪資源；還原 `modelAsService` / `externalModels → false` |
| DSCInitialization `default-dsci` | 同上（operator reconcile，刪除即被重建） | **完全不標記** | 不動（與 MaaS 資源回收無關，原值亦未記錄） |
| MaaS API（`redhat-ai-gateway-infra` 內的 Deployment/Service/HTTPRoute 等） | 間接產物：由 `aigateway.modelsAsAService=Managed` 觸發 rhods-operator 部署 | 無（operator 管理） | 隨開關還原為 `Removed` 由 operator 回收；**必須先還原開關再刪 Namespace，否則 operator 會立刻重建** |


## 2. 腳本共通慣例（`scripts/`）

| 慣例 | 內容 | 理由 |
|------|------|------|
| 認證強制顯式 | 平台層一律 `--server` / `--token`（或 `OC_SERVER` / `OC_TOKEN`、TTY 互動），寫入**臨時 kubeconfig** | 避免誤用錯誤 context/叢集；不動既有 `oc` session。optional 模組較寬鬆（先試既有 session） |
| 階段化 + `--upto` | 每階段獨立等待與驗證，可從中斷點接續 | kustomize 不保證順序 |
| `--dry-run` | 只印動作 | 先看會做什麼 |
| Step 0 分層診斷 | 區分「沒裝 / 裝一半 / phase 不對 / CRD 缺」 | 不用 `oc get csv -A \| grep -q`：無法區分這四種、依賴欄位順序、`pipefail` 下有 SIGPIPE 競態、失敗時零診斷 |
| 只讀查詢重試 | `_oc_get_retry`（3 次、間隔 1 秒） | 若集群發生連線中斷，會誤報「operator 沒裝」 |
| 等待而非 sleep | `wait_until <描述> <逾時> <cmd>`，每 15 秒回報 | 長時間靜默看起來像卡死 |
| 驗證要看功能不是狀態 | `pg_isready` / `curl /maas-api/health` / `mc ls` / `DBSIZE` 重啟前後比對 | 避免狀態全綠但實際沒通 |
| `lib/` 共用層 | `auth.sh`（登入）、`k8s-check.sh`（逐項＋批量快照）、`module-common.sh`、`dsc.sh`（DSC 開關 refcount） | 同一 operator 在 check 與 install 結論保證一致 |
| DSC 增量開關 | `--enable-dsc` 以欄位級 merge patch 開啟，原值寫入 ConfigMap `dsc-module-state`（`orig\|owners`，refcount） | 多模組共用同一開關時，**最後一個持有者**釋放才還原原值 |

> 個別腳本的 header、function 契約與 README 分工見
> [`script-standards.md`](script-standards.md)。

