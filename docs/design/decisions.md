# 決策與架構紀錄

## 1. 設計期紀錄

### 1.1 五個前期決策

| # | 決策 | 選擇 | 理由 |
|---|------|------|------|
| D1 | Pipeline 引擎 | **Tekton Pipelines** | 沿用 OpenShift 單純的 CI 工具，CD 層保留 ArgoCD GitOps 集成可能性 |
| D2 | 模型來源 | **HF / OCI modelcar / S3 三選一** | `model-source` 參數於 PipelineRun 啟動時指定，接口抽象化 |
| D3 | 平台前置 | **repo 內 `platform-config/` 目錄** | 以腳本方式交付 Model Registry、EvalHub、MinIO、MaaS 前置等 CR |
| D4 | 審批機制 | **Configmap 或 標準 API 契約** | 對外暴露 OpenAPI 契約，可被 Jira/ServiceNow/企業 SSO 替換 |
| D5 | 環境隔離 | **集群 namespace 隔離** | 預留 OpenShift Virtualization VM 強隔離升級路徑 |

## 2. 決策總表

### 2.1 MetalLB

| 主題 | 決策 | 理由 |
|------|------|----------------|
| IP 池只給 MaaS | `serviceAllocation`（namespace + `gateway-name` label） | **實測**：同 /24 上 openshift-storage 的 NooBaa（s3/iam/sts）在池子建立的**同一秒**搶走 3 個 IP → Gateway 卡 `AddressNotAssigned` |
| 池範圍不硬寫 | `.tmpl` + 由 node InternalIP 推導 `x.x.x`，使用者只輸入 `y1-y2` | 換叢集可移植；起訖須同一 `/24`、不得與 node IP 重疊（最多重輸 3 次） |
| 非互動環境 | stdin 非 TTY **必須** `--ip-range` | 腳本不套用任何隱含預設範圍 |
| Operator 不交付 | 只建 operand | 避開 operator 安裝 |

### 2.2 Gateway / Kuadrant

| 主題 | 決策 | 理由 |
|------|------|----------------|
| GatewayClass 先於 Kuadrant CR | Step 1 先確保 provider `Accepted` | 順序顛倒 → CR 固定 `Ready=False / MissingDependency`，**不會自行恢復**；腳本偵測到時自動重啟 operator Pod |
| operator Pod 名稱確認 | 讀 CSV `spec.install.spec.deployments` → ReplicaSet 前綴 → `oc get pods -A` 反查 | RHCL 1.2+ 的 Deployment 叫 `kuadrant-operator-controller-manager`；CSV 所在 ns 未必等於 Pod 所在 ns |
| **istio-proxy 記憶體 2Gi** | ConfigMap `maas-gateway-options`（1Gi → 2Gi） | 預設 1Gi 載不起 wasm-shim（`plugin.wasm` 約 5.2 MB / V8）→ 外掛 fail closed → **每個請求 503 `wasm_fail_stream`**，但 Gateway/Route/HTTPRoute status **全部正常**，極易誤判成後端或認證故障 |
| ConfigMap 必須先於 Gateway | 從 `03-gateway/` 拆出獨立 `03-gateway-resources/` | `parametersRef` 只在 Gateway **建立／重新協調**時套用；ConfigMap 晚到就是 1Gi。**重建 Pod 無效，必須重建 Gateway 本體**（腳本 Step 6 會比對 memory 並自動重做） |
| Route 必要 | 新增 `maas-default-gateway-https`（`passthrough`） | 沒有 Route → Router 找不到 host → 回預設 503「Application is not available」（**不是 MaaS 故障**）；改 terminate/reencrypt 會與 Gateway 憑證鏈衝突 |
| namespace 隔離 | 兩個 listener 用 `allowedRoutes` selector `maas.opendatahub.io/gateway-access: "true"` | 沒打標籤的 ns，其 HTTPRoute 掛不上 Gateway（`llm` / `models-as-a-service` / `redhat-ai-gateway-infra` 都要打） |
| Authorino 只 patch 不 apply | merge-patch 片段 | apply 完整 Service 會覆蓋 operator 的 `spec.ports` / `selector` |
| UWM | `enableUserWorkload: true`，**已存在即跳過** | 集群層設定，覆蓋會踩到別人的欄位；未啟用時 MaaS 狀態 Degraded |

### 2.3 MaaS（PostgreSQL + RHOAI 3.5／3.6 開關）

| 主題 | 決策 | 理由 |
|------|------|----------------|
| `replicas: 1` + `strategy: Recreate` | 全專案的 RWO 工作負載（PG / MinIO / Redis / MLflow / EvalHub） | PVC 是 RWO，滾動更新會讓新 Pod 等舊 Pod 放卷而**永久卡住** |
| `PGDATA` 指到 subPath `userdata` | 不用卷根目錄 | RHEL postgresql 鏡像在任意 UID 下的既定做法，避免 `lost+found` 讓 initdb 失敗 |
| 鏡像以 digest 固定 | `postgresql-16@sha256:…` | 可重現 |
| PVC 不寫 `storageClassName` | 跟集群 default SC | 換集群可複用 |
| PG 與 MaaS API 不同 ns | PG 在 `redhat-ods-applications`，API 在 `redhat-ai-gateway-infra` | 連線須用完整 DNS：`postgres.redhat-ods-applications.svc:5432` |
| **同名 Secret 兩份** | `maas-db-config` 同時存在兩個 ns（檔名 `-ods` / `-gateway` 區分） | MaaS controller 依「固定名稱」查找，**不可改名** |
| **DSC 版本分支** | 3.5 ＝ `datasciencecluster.opendatahub.io/v2`（`dsc/rhoai-3.5`）；3.6 ＝ `v3`（`dsc/rhoai-3.6`） | served API version 自動判斷；3.6 的 `modelregistry`→`aiHub`、`feastoperator`→`data.featureStore` |
| **`llamastackoperator`（3.5）必須顯式 `Removed`** | 同時 `ogx: Managed` | 保持 Managed 會讓 operator 拒絕 ogx 模組 → 整批中止 → aigateway/mlflowoperator 的 CRD 永不會註冊、maas-api 不部署。3.6 v3 不再宣告此欄位 |
| 版本差異 3.4 vs 3.5／3.6 | 3.5／3.6＝`aigateway.modelsAsAService`；3.4＝`kserve.modelsAsService` | 不可混用；3.4 集群腳本明確 FAIL 並提示 |
| OdhDashboardConfig | 不用 `apply -k`，逐檔套用 + 等 120 秒，缺席則 WARN 跳過、DSC Ready 後補套用 | CRD 由 rhods-operator 在 DSC 建立後約 1–2 分鐘才註冊，`-k` 會以 `no matches for kind` **整批中止**，留下半成品 |
| DSCI 刻意省略 `monitoring.metrics/traces` | 只留 `managementState: Managed` | 填了會觸發 cascade（MonitoringStack / ThanosQuerier / Perses / tracing），需要 COO / tempo / otel 先就緒 |
| HardwareProfile `gpu` | 本專案新建（RHOAI 不會自建） | 因 `apply -k` 無法逐檔跳過，同名他人資源只能 WARN 後覆蓋 |

### 2.4 Observability

| 主題 | 決策 | 理由 / 踩過的坑 |
|------|------|----------------|
| `storageClassName` **必填** | `lokistack.yaml.tmpl` + `${STORAGE_CLASS}`，腳本取集群 default SC | **實測** ：loki-operator 6.6 省略會被 API server 拒：`spec.storageClassName: Required value` |
| `otlp.streamLabels` 是關鍵 | 保留 `model` / `subscription` / `service.name` | 少了它們日誌照樣寫得進去，但**無法依模型/訂閱聚合** → 「有 Loki 卻沒有 usage 資料」 |
| Secret key 不可照抄 AWS SDK | `access_key_id` / `access_key_secret` / `bucketnames` / `endpoint` / `region` | Loki operator `credentialMode: static` 專屬格式，與 `module/00-minio` 的 `AWS_*` 不可互換 |
| MinIO 沿用優先 | `--minio-source auto`（偵測 `minio-dev`）/ `shared` / `dedicated` | 不重複維運第二套 S3；但 shared 模式刪 `minio-dev` 會讓 Loki **立刻失去後端** |
| `02-telemetry/` 參考用不 apply | 只留作「operator 會建什麼」的對照 | 手動 apply 會與 maas-controller reconcile 互搶，產生無 owner 的孤兒資源 |
| Limitador patch 不進 kustomization | merge patch 只加 `spec.storage.redis` | `oc apply` 完整 CR 會覆蓋 operator 填入的欄位 |
| patch 後計數歸零 | 明示副作用 | 滾動重啟期間限流時間窗重算 |
| Redis 刻意關持久化 | `--save "" --appendonly no` | 限流計數是時間窗暫態資料，重啟歸零可接受，持久化只增 I/O |
| `redis-config` 位置與 key 固定 | 必須在 `kuadrant-system`，key 固定 `URL` | Limitador 只讀同 ns 的 Secret |
| **不需要 Cluster Logging Operator** | 不裝 CLO、不預先加 ns 標籤/建 RBAC | `tenants.mode: openshift-logging` 由 loki-operator 依 ns 推導；寫入由 MaaS operator 自建 collector / tenancy proxy 負責。真的 403 再處理 |
| Job spec 不可變更 | 每輪刪除重建 bucket Job | Job 完成後不會再跑，spec 又不能改 |
| Operator 不在交付範圍 | 只建 operand；Step 0 驗 CSV + CRD | 與 `check-operators.sh` 同一套判定規則 |

### 2.5 optional 模組 `module/`

| 主題 | 決策 | 理由 |
|------|------|------|
| 一模組＝一目錄＋一腳本 | 失敗互不影響 MaaS 驗收 | 可獨立安裝/回收 |
| PG 不共用 | 每模組獨立 NS + PVC + Secret（`_shared/postgres.yaml.tmpl`） | 生命週期不同，共用會讓 cleanup 無法分模組回收 |
| 不 patch operator 產物 | 走 CR 原生欄位（`spec.envFrom` / `passwordSecret` / `database.secret`） | 避免升級被覆蓋 |
| MLflow `spec.storage` 建後不可變 | 首次即固定 10Gi / RWO | 要改只能刪 CR |
| Model Registry `skipDBCreation: true` | 不讓 operator 再 `CREATE DATABASE` | DB 已由 PG 映像建立，再建會報錯 |
| 密碼單一變數渲染 | Registry / EvalHub 各只寫一次 | 避免密碼不一致 → 必然連不上 |
| namespace 名稱是硬限制 | Registry ns 必須等於 DSC `registriesNamespace`；EvalHub ns 需兩個 label | 對不上 operator 不佈署 / Dashboard 不顯示 |

### 2.6 Phase 2 相關

| 主題 | 決策 | 理由 |
|------|------|------|
| Phase 1 approval 的語義 | 批准推進 staging；staging 不再設第二道人工門 | 同一決策不重複批；Phase 1 已用核准／拒絕／GATE2 擋下／逾時四種結局驗證 |
| benchmark 是否當 Gate | 模擬器階段先記錄、不阻斷（`benchmark-required=false`） | 模擬器數字沒有容量參考價值，開了會變成假門禁 |
| TTFT 是否作 SLA | 不設單次門檻；要看多次中位數 | 實測同條件 TTFT 曾波動 34%，tps/itl 幾乎不動 |
| staging 資源生命週期 | 保留模型，`run-teardown=false` | staging 要能持續對外，供後續切片與註冊使用 |
| 切片 B 授權邊界 | 只允許 `ai-` 前綴 namespace；subjects 白名單；用被授權者身分實測 | 避免誤授權到生產；只看 RoleBinding 物件存在會漏掉實際不可讀 |
| 切片 D 註冊 | `model-name + run-id` 冪等；Registry 不可用時先寫 S3 `registry/` 影子條目 | 重跑不新增第二筆；Registry 故障不卡住整條鏈路 |

