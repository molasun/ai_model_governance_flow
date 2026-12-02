# GuideLLM 評測（Eval as a Service，非阻斷）

> 目標：對**已部署**的模型跑 GuideLLM 壓測，產出效能報告並留下審計記錄；
> **不阻斷**流程（預設），需要時可一鍵升級成 Gate。
>
> 對應原版 `#12 benchmark（GuideLLM）`，但把「執行」交給 EvalHub，本目錄只做客戶端。
>
> 逐項驗收：[`VERIFICATION.md`](VERIFICATION.md)；Phase 2 設計：
> [`../../docs/design/phase2-staging.md`](../../docs/design/phase2-staging.md)。

## 流程

```
model-eval ─▶ benchmark-guidellm ─▶（finally）upload-run-bundle（stage=eval）
                    │
                    ├─ POST   {evalhub}/api/v1/evaluations/jobs      （提交，X-Tenant）
                    ├─ GET    {evalhub}/api/v1/evaluations/jobs/{id} （輪詢到終態）
                    ├─ 解析   status.results.*（tps / rps / ttft）
                    └─ 上傳   s3://<bucket>/benchmarks/<model>/<run-id>/
```

`state` 的五種可能：`completed` / `failed` / `cancelled` / `timeout` / `error`。
只有 `completed` 代表「有可用數字」；其餘都會被記錄，但（預設）不讓 run 失敗。

## 設計決策

### 1. 為什麼是「EvalHub 客戶端」而不是自己跑 GuideLLM

| 自己跑 | 經 EvalHub（本實作） |
|---|---|
| Task 需裝 guidellm + 依賴，映像肥大 | Task 只有 `curl` + `oc` + `mc`（ose-cli 映像） |
| 每條 pipeline 各自定義負載參數 | 統一由 EvalHub provider 管理、可集中看歷史 |
| 結果散落在各 Pod | EvalHub 保存 job，Task 只負責取回與歸檔 |
| 換工具要改 Task | 換 `provider-id` 即可 |

代價：多一跳網路與一個外部依賴（EvalHub 掛掉時拿不到數字——但非阻斷，只留 `state=error`）。

### 2. 為什麼預設「非阻斷」

評測回答「**好不好**」，Gate 回答「**能不能**」。混在一起會導致：

- EvalHub 維護中 → 所有模型都不能上線（安全治理被品質工具綁死）；
- 壓測耗時（分鐘級）→ Phase 1 從 40 秒變成數分鐘，失去快速回饋。

預設 `benchmark-required=false`：失敗只記錄，不擋流程。要升級成 Gate 時改 `true`
（**不需要改 Task**，因為 results 已完整：`state` / 指標 / `report-uri`）。

### 3. 要不要跟 Phase 1 合併成「以 model 為單位的完整判斷」

**結論：執行上分開，判斷上聚合。**

| 面向 | 做法 |
|---|---|
| 執行 | 兩條 Pipeline。Phase 1 保持快、自動、fail-closed；評測可重跑、可換負載 |
| 記錄 | 同一種 bundle schema，只差 `stage`（`phase1` / `eval`），路徑 `runs/<model>/<run-id>/` |
| 查詢 | `mc ls -r m/modelops-artifacts/runs/<model>/` 就是這個模型的所有判斷證據 |
| 最終判斷 | 落在 **Model Registry 同一筆條目**（切片 D）：gate + approval + benchmark + 狀態 |

什麼情況才合併執行：需要「評測不過就不准晉升」時——那是把 `benchmark-required=true`
放在**晉升 Pipeline（Phase 2 起點）**之前，而不是塞進 Phase 1。
在 Phase 1 加評測，會讓沙箱驗證被品質工具卡住，違背 sandbox 的目的。

## 前置

| 項目 | 檢查 |
|---|---|
| 有「正在跑」的模型 | `oc get llminferenceservice -n ai-sandbox`；Phase 1 預設會 teardown，評測時請 `run-teardown=false` |
| **不要註冊 MaaS** | Phase 1 預設 `create-maasmodelref=false`：只建 KServe，評測打 workload Service，不必先有 MaaSModelRef/授權 |
| EvalHub 就緒 | `oc get deploy -n evalhub evalhub`；`spec.providers` 需含 **guidellm** |
| EvalHub 位址 | **同叢集優先用 Service**（見下方「用 Service 還是 Route」） |
| EvalHub token | `oc create secret generic evalhub-token -n modelops-pipelines --from-literal=token="$(oc whoami -t)"` |
| **RBAC（常忘）** | `oc apply -f rbac-eval.yaml` —— 只建 Secret 不夠，`pipeline-runner` 還需要 `get` 權限，否則 Task 會誤報「取不到 token」 |
| S3 | `minio-dev/minio-info` 可讀（沿用既有 RBAC） |

## 用 Service 還是 Route（`evalhub-url` 給什麼）

Task 和 EvalHub 在**同一個叢集**，走 Service DNS 比走 Route 更好：不經 router、不受路由逾時影響、少一層憑證問題。

```bash
# 1. 找 Service 名稱與 port（operator 產生，名稱/port 都不一定）
oc get svc -n evalhub
#   本專案叢集實測（2026-11-06）：
#     evalhub          ClusterIP   8443/TCP   ← API（TLS）
#     evalhub-metrics  ClusterIP   8081/TCP
#     evalhub-postgres ClusterIP   5432/TCP
#   → 正確 URL：https://evalhub.evalhub.svc.cluster.local:8443

# 2. 不要在筆電上測：*.svc.cluster.local 只在叢集內解析（本機 curl 一定是 000）
oc run curl-t -n modelops-pipelines --rm -i --restart=Never --image=curlimages/curl -- \
  curl -sk -o /dev/null -w '%{http_code}\n' \
  https://evalhub.evalhub.svc.cluster.local:8443/api/v1/evaluations/providers \
  -H "Authorization: Bearer $(oc whoami -t)" -H "X-Tenant: evalhub"
#   200 = 通了；401/403 = token/tenant 問題；000 = port 或 scheme 錯
#   本叢集實測 2026-11-06：200（evalhub 8443/TLS，NetworkPolicy 為空）
```

> `oc run … --rm -i` 若出現 `couldn't attach to pod/…` 是 attach 失敗後改走 streaming logs，
> 不影響輸出；看到 `200` 就代表 DNS + TLS + 認證 + tenant 全部通過。

| 給法 | Task 的行為 | 適用 |
|---|---|---|
| `http://evalhub.evalhub.svc.cluster.local:8080` | 直接用（含 port） | **同叢集首選** |
| `https://evalhub-redhat-ods-applications.apps.<cluster>` | 直接用 | 跨叢集 / 走 Route |
| `evalhub-redhat-ods-applications.apps.<cluster>`（只有 host） | 自動補 `https://` | Route 的簡寫 |
| `evalhub.evalhub.svc.cluster.local`（只有 host） | 會補成 `https://…`，對純 HTTP Service **連不上** | ❌ 別這樣給 |

> 所以規則很簡單：**只給 host 一定是 https**。走叢集 Service 就老實把 `http://` 與 `:port` 寫上。
> 連不上時 Task 的錯誤訊息會直接把這條規則印出來。

其他注意：

- **認證**：內部 Service 仍可能要求 Bearer + `X-Tenant`；不要因為是內網就省 token。
- **NetworkPolicy**：若 `evalhub` ns 有 ingress 限制，需允許 `modelops-pipelines` 的 Pod 連線（`oc get networkpolicy -n evalhub`）。
- **PVC/資源**：走 Service 不需要對外 egress，離線叢集也能用。

## 資源

| 檔案 | 內容 |
|---|---|
| `benchmark-guidellm-task.yaml` | Task `benchmark-guidellm`（提交 → 輪詢 → 解析 → 上傳） |
| `model-eval-pipeline.yaml` | Pipeline `model-eval`（benchmark + `finally` 審計包，`stage=eval`） |
| `pipelinerun.yaml` | 觸發範例 |
| `scripts/Pipeline/eval-smoke.sh` | 單一入口冒煙（CLI 優先、curl 後備）+ `--benchmarks` / `--provider-yaml` 診斷 |
| `scripts/Pipeline/eval-job-status.sh` | 對執行中的 job 做全身檢查（pod/日誌/sidecar 流量/結果目錄） |
| `scripts/Pipeline/eval-watch-progress.sh` | 在筆電上觀察評測過程（state / phase / 實際請求速率） |
| [`VERIFICATION.md`](VERIFICATION.md) | L2 步驟、歷史 L1 矩陣、觀測方法、S3 檢查 |

## 套用與觸發

```bash
cd pipeline/60-model-eval
oc apply -f rbac-eval.yaml              # 允許 pipeline-runner 讀 evalhub-token
oc apply -f benchmark-guidellm-task.yaml
oc apply -f model-eval-pipeline.yaml

# 前置：模型要在跑（沙箱不拆）→ 用 40-phase1-full 跑一次並設 run-teardown=false
oc create -f pipelinerun.yaml
oc logs -f -n modelops-pipelines -l tekton.dev/pipelineTask=benchmark
```

## 端點怎麼決定（`target-url` 留空時）

依序嘗試，第一個成功的就用：

| 順序 | 來源 | `endpoint-source` | 說明 |
|---|---|---|---|
| 1 | `params.target-url` | `pipeline` | **建議：由 Pipeline 傳 `$(tasks.deploy-model.results.model-url)`**，讓 `url-preference` 在此也生效 |
| 2 | `<model>-http-bridge` Service | `auto:bridge` | 沙箱明文橋（對應 `url-preference=bridge`）；沒有它，評測會挑到 TLS Service 而 guidellm 驗不了 service-ca 憑證 |
| 3 | `LLMInferenceService.status.address.url` | `auto:address` | KServe 的叢集內位址；**實測 2026-11-06 這個欄位是空的** |
| 4 | 同 ns 內名稱含模型名的 Service | `auto:service` | 優先 `<model>-kserve-workload-svc`；**scheme 依 `appProtocol`/port name 自動判斷**（實測是 `https`，port 8000） |
| 5 | `LLMInferenceService.status.url` | `auto:external` | 多半是 MaaS Gateway（`https://maas.<domain>/<ns>/<model>`）→ 需要 API key，會有 WARN |

> 只要走到 `auto:*`，Task 會印 WARN：**端點是自己解析的，`url-preference` 沒生效**，
> 評測數字可能與 GATE2 不是同一個端點（同樣 38 tps，打橋與打網關不可比）。
> `endpoint-source` 會寫進 `benchmark.json` 與 PipelineRun result，事後可查。

**scheme 很重要**：本叢集的 workload Service 是 `appProtocol: https` + `8000/TCP`。
用 `http://` 打會得到 `curl: (52) Empty reply from server`（不是連不上，是講錯協議），
所以 Task 會讀 `spec.ports[0].appProtocol` 自動用 `https`；要覆蓋用 `target-scheme`。

自己查最準：

```bash
oc get svc -n ai-sandbox
oc get httproute -n ai-sandbox \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.rules[*].backendRefs[*].name}{":"}{.spec.rules[*].backendRefs[*].port}{"\n"}{end}'
# HTTPRoute 的 backendRefs 就是 gateway 真正打到的 Service —— 最權威
```

然後直接指定（推薦，避免猜錯）：

```yaml
- name: target-url
  value: "http://opt-125m-sim-kserve-workload-svc.ai-sandbox.svc.cluster.local:8000/v1"
```

> 本叢集實測（2026-11-06）：Service 只有一個 `opt-125m-sim-kserve-workload-svc`，port **8000**；
> HTTPRoute `opt-125m-sim-kserve-route` 的 `backendRefs` 也指向它（`:8000`）。
> **不是 8080** —— 所以 Task 一律用 `spec.ports[0].port` 動態取值，不要寫死。

## 目標端點是 HTTPS（自簽憑證）時 —— 實測必踩

本叢集 `opt-125m-sim-kserve-workload-svc` 是 `appProtocol: https` + `8000/TCP`。
Task 會自動選 `https://…:8000/v1`，但**TLS 握手是 EvalHub 的 adapter 在做的**，不是我們的 Task。

**實測（2026-11-06）**：adapter 日誌顯示 `'verify': False`（那是它對本機代理的設定），
但真正打上游時 **client 仍拒絕了伺服器憑證**，模型端日誌：

```
"Server error" ... remote error: tls: bad certificate
```

`remote error` 是**對端（client）送回的 alert**，也就是 GuideLLM 判定憑證不受信任。
`state` 會停在 `running_evaluation`（一直重試），最後 `failed` 或 `timeout`。

**解法**（2026-11-10 更新）：

- **首選：改用憑證有效的端點**。外部模型（MaaS Gateway、直打上游 vLLM）都是公開憑證，
  adapter 的 `verify: False` + sidecar 轉發就夠，不需要任何額外元件。
- 若非得評測叢集內自簽端點，就在評測端前面放一個代理把 TLS 終結掉（client 只講 HTTP）。
  本 repo 的 `http-to-https-bridge.yaml` 已於 2026-11-10 移除——模擬模型不再用於評測，
  留著只會讓 `target-url` 的預設值指向不存在的服務。
- 真要重建時注意非 root 容器的坑：覆蓋 `nginx.conf` 必須自己指定 `pid /tmp/nginx.pid;`，
  並把所有 `*_temp` 指到 `/tmp`，否則會 `open() "/run/nginx.pid" failed (13: Permission denied)`。

先驗端點通不通（叢集內，這才是 adapter 的真實路徑）：

```bash
oc run curl-probe -n modelops-pipelines --rm -i --restart=Never --image=curlimages/curl -- \
  curl -sk -o /dev/null -w '%{http_code}\n' \
  https://llama-32-fp8-ai501.apps.ocp.7gtzr.sandbox3759.opentlc.com/v1/models
# 期望 200（外部模型公開憑證，-k 只是保險）
```

## 參數（常用的幾個）

| 參數 | 預設 | 說明 |
|---|---|---|
| `model-name` | 必填 | 受測模型（同時決定 job 名與 S3 路徑；通常 = KServe 資源名） |
| `model-id` | `auto` | 送給推理 API 的 `model` 欄位；`auto` = `GET /v1/models` 取第一個 id。**KServe 資源名常 ≠ 模型自稱 id**（實測 `opt-125m-sim` vs `facebook/opt-125m`） |
| `target-url` | `""` | 端點（含 `/v1`）；留空則用 `model-namespace` + `status.url` |
| `evalhub-url` | `""` | 可只給 host（自動補 `https://`） |
| `evalhub-token-secret` | `""` | `ns/name`（key=`token`）；留空則用 SA token 並 WARN |
| `benchmark-id` | `auto` | `benchmarks[].id`。**provider 名（guidellm）不是合法 id**；`auto` 會 GET `/benchmarks` 挑（與 `profile` 同名優先，否則 `constant`）。本叢集實測可用的負載型 id：`constant`（定速）、`sweep`（率掃描曲線）、`throughput`、`concurrent`、`poisson`、`quick`、`quick_perf_test`、`comprehensive_perf_test` |
| `profile` / `rate` / `max-seconds` / `max-requests` | `constant` / `1` / `30` / `20` | **冒煙級**，不是容量評估 |
| `timeout-minutes` | `45` | 輪詢上限，逾時記 `state=timeout` 並自動 `DELETE` job。**`sweep` 10 段實測 >20 分鐘**，第一次驗證建議用 `benchmark-id: quick_perf_test` |
| `benchmark-required` | `false` | `true` = 非 completed 即失敗（升級成 Gate 用） |
| `insecure-tls` | `true` | 叢集 Route 多自簽；嚴格驗證時設 `false` |

Results：`job-id`、`state`、`output-tps`、`requests-per-sec`、`mean-ttft-ms`、`report-uri`。

## 快速驗證（`eval-smoke.sh`）

- [ ] `eval-smoke.sh` 回應 `completed`
- [ ] `rps`／`tps`／`ttft` 至少一項非 0
- [ ] 同一組參數能重跑 Task
- [ ] 完整矩陣與失敗案例見 [`VERIFICATION.md`](VERIFICATION.md)

Task 跑一次含 adapter 冷啟動要 1–2 分鐘，遇到設定錯誤更是白等到 `timeout`。**先用 `eval-smoke.sh` 確認數字是真的**，再進 Pipeline。它是單一入口，預設走 EvalHub CLI，沒有 CLI（或 `USE_CURL=1`）時自動退回 curl：

```bash
cd /mnt/d/demo_project/ai_model_governance_flow
bash scripts/Pipeline/eval-smoke.sh                 # 跑一次最小冒煙（constant / rate=1 / 60s / 60 reqs）
DRY_RUN=1 bash scripts/Pipeline/eval-smoke.sh       # 只產生 eval.yaml（或 payload），不提交
USE_CURL=1 bash scripts/Pipeline/eval-smoke.sh      # 強制 curl 後備路徑

# 唯讀診斷（需要 oc）
bash scripts/Pipeline/eval-smoke.sh --benchmarks        # 列出負載型 benchmark 的定義（profile/sweep_size/data）
bash scripts/Pipeline/eval-smoke.sh --provider-yaml guidellm   # 讀 EvalHub server 上的 provider 定義檔
```

主要環境變數：`MODEL_URL`、`MODEL_NAME`、`MODEL_ID`、`MODEL_AUTH_SECRET`、`BENCH_ID`、`PROFILE`、`RATE`、`MAX_SECONDS`、`MAX_REQUESTS`、`PROCESSOR`、`TIMEOUT`、`OUT`。

判定邏輯（三態）：

| 結果 | 意義 | 下一步 |
|---|---|---|
| `completed` 且 `rps/tps/ttft` 非 0 | 數字可用 | 拿同一組參數去跑 Task |
| `completed` 但指標全 0 | 沒量到東西 | 查 `bash scripts/Pipeline/eval-job-status.sh <job8>`：`Running command` 是否為 constant、sidecar 狀態碼是否全 200、processor 是否為 gpt2 |
| `cancelled` / `timeout` | 被取消或超時 | 看 adapter 是否還沒啟動就被砍（會導致後續全 409） |

驗證通過後再跑 Task，用同一組參數：

```bash
tkn pipeline start model-eval -n modelops-pipelines -s pipeline-runner --showlog \
  -w name=artifacts,volumeClaimTemplateFile=/tmp/pvc.yaml \
  -p model-name=llama32-fp8 -p model-id=llama32-fp8 \
  -p target-url=https://llama-32-fp8-ai501.apps.ocp.7gtzr.sandbox3759.opentlc.com/v1 \
  -p model-auth-secret=llama32-upstream-key \
  -p processor=unsloth/Llama-3.2-3B-Instruct \
  -p benchmark-id=constant -p timeout-minutes=15
```

> 注意 `sweep`（預設 10 段）實測 >20 分鐘，只用來畫曲線；冒煙與 Gate 用 `constant` 或 `quick_perf_test`。

## 實測可用參數（2026-11-10，外部模型 llama32-fp8）

```yaml
benchmarks:
  - id: constant
    provider_id: guidellm
    parameters:                    # ⚠️ 是 parameters，不是 config（config 會被靜默忽略）
      profile: constant
      rate: 1
      max_seconds: 60
      max_requests: 60
      processor: unsloth/Llama-3.2-3B-Instruct   # Llama-3.2 家族共用 tokenizer；meta-llama/* 為 gated
```

| 踩過的坑 | 症狀 | 解法 |
|---|---|---|
| 用 `config` 傳參數 | adapter 忽略，一律跑 `--profile sweep`（10 段、>20 分鐘） | 改 `parameters` |
| `processor` 留空 | 用 gpt2 tokenizer 產生亂碼 prompt → 請求全 err | 指定與模型同家族 tokenizer |
| `processor: meta-llama/*` | `Data deserialization failed ... not a valid model identifier`（gated repo） | 用公開鏡像，或 Secret 加 `hf-token` |
| 模型端需認證 | 401 | `model.auth.secret_ref` → Secret 內 key 必須叫 `api-key` |

實測成功的一輪（3 requests，`RATE=1`）：`rps=0.36`、`output_tps=48.1`、`mean_ttft=202ms`、`mean_itl=10.0ms`、`Err=0`。

> `rate=1` 量到的是「供給速率」，不是容量上限；要測容量請提高 `rate` 或改用 `concurrent`/`throughput` profile。樣本 3 筆的 p95 沒有統計意義。

## 與原版（jhurlocker/ModelOps）的差異

| 原版問題 | 本實作 |
|---|---|
| 宣告 results 卻從不寫檔 → 下游拿到空字串 | 六個 results 全部寫入 |
| token 用明文 param（會落到 CR） | 只收 Secret 參照 |
| job `failed`/`cancelled` 時 Task 仍 SUCCESS（假通過） | 記 `state`，由 `benchmark-required` 決定是否失敗 |
| 靠 `{TIMESTAMP}_` 檔名 glob 傳遞結果 | 固定檔名 + results，不靠檔名約定 |
| `benchmarks[].id` 硬編 `constant`，與 profile 衝突 | `benchmark-id` 可配置，預設 `guidellm` |
| 首輪先 sleep 15s | 立即查一次再睡 |
| 缺指標時靜默記 0 | 仍記 0，但寫 `reason` 說明「取不到欄位」 |

## 審計包（stage=eval）

```json
{"schema":"modelops.run-bundle/v1","stage":"eval","model":"opt-125m-sim",
 "pipeline_status":"Succeeded",
 "approval":{"decision":"n/a","applicable":false},
 "benchmark":{"state":"completed","job_id":"…","output_tokens_per_second":"42.5",
              "requests_per_second":"3.2","mean_ttft_ms":"118.7","mean_itl_ms":"10.3",
              "pass":true,"threshold":10,"score":42.5,"score_metric":"output_tokens_per_second",
              "report_uri":"s3://…/benchmarks/<model>/<run-id>/",
              "raw_job_uri":"s3://…/benchmarks/<model>/<run-id>/evalhub-job.json"},
 "files":["benchmark.json","bundle.json"],
 "files_failed":[]}
```

另附 `benchmarks/<model>/<run-id>/` 的 `benchmark.json` + `evalhub-job.json`（原始證據）。

## 失敗排查

| 現象 | 原因 | 處置 |
|---|---|---|
| `state=error`、`提交失敗 HTTP 000` | EvalHub URL 錯／只給 host 但實際是 http | 給完整 URL（含 scheme）；確認 Route |
| `HTTP 401` | token 過期或不是該叢集的 OAuth | 重取 `oc whoami -t` 更新 Secret |
| `HTTP 403` / tenant 相關錯誤 | `tenant-ns` 不是 EvalHub 允許的租戶 | 對齊 EvalHub 的 tenant 命名空間 |
| `state=error`、`reason=RBAC forbidden：無法讀取 Secret` | Secret 存在但 SA 沒權限 | `oc apply -f rbac-eval.yaml`（`resourceNames` 限縮到 `evalhub-token`） |
| `state=error`、`取不到 token` 但 Secret 確實存在 | 同上（多半是 RBAC），錯誤訊息會指出 | 確認 `oc auth can-i get secret/evalhub-token --as=system:serviceaccount:modelops-pipelines:pipeline-runner -n modelops-pipelines` |
| 端點被解析成 `https://maas.<domain>/<ns>/<model>` | `status.url` 是 MaaS Gateway，不是叢集內 Service | 用 `target-url` 指到 `http://<svc>.<ns>.svc.cluster.local:<port>/v1`；Task 會先試 `status.address.url` 與同名 Service |
| `{.status.address.url}` 輸出是空的 | LLMInferenceService 沒填這個欄位（常見） | 正常；Task 會退而找同名 Service。要確認實際後端用 `oc get httproute -n <ns>` 看 `backendRefs` |
| `HTTP 400` + `The benchmark with id 'guidellm' does not exist` | `benchmarks[].id` 不是 provider 名 | 用 `benchmark-id: auto`（預設）讓 Task 向 `/benchmarks` 挑；或手動指定 `constant` |
| job 一直 `running_evaluation`；模型端日誌 `remote error: tls: bad certificate` | 受測端是自簽憑證（adapter 的 `verify: False` 只對 localhost 代理有效） | 改用憑證有效的端點（外部模型），或在評測端前自行架 TLS 終結代理 |
| job 卡在 `running` 想主動結束 | Task 逾時不會取消 EvalHub job | `DELETE {evalhub}/api/v1/evaluations/jobs/{id}`（soft cancel；`POST …/cancel` 會 404，見 VERIFICATION §4.9） |
| adapter 日誌每個階段都 `409 Conflict`，EvalHub 端 `The job … can not be running because it is 'cancelled'.` | **job 在 adapter 開始上報前就已取消**：adapter 映像是 `quay.io/evalhub/community-guidellm`（**6.6GB，實測首次 pull 4m11s**），拉完才啟動；這段時間 Task 的 `timeout-minutes` 或 smoke 的 `TIMEOUT` 已到期並 `DELETE`，於是 adapter 之後每個事件都 409 → GuideLLM 照跑、模型照被打，狀態卻永遠不回填 | 先 `oc describe pod -n evalhub <adapter-pod>` 看 `Events` 的 Pulling 時長；預拉映像（`oc debug node/<node> -- chroot /host crictl pull quay.io/evalhub/community-guidellm:v0.5.0`）；`timeout-minutes` 要 > 啟動 + 評測。**不是 GuideLLM 的問題** |
| `constant` 這個 benchmark id 實際跑 `--profile sweep`（`sweep_size=10`、`prompt_tokens=256,output_tokens=128`） | **參數送錯欄位**（用 `config` 而非 `parameters`）→ adapter 忽略並用內建預設 | 改 `parameters`；用 `bash scripts/Pipeline/eval-smoke.sh --benchmarks` 確認選到的 id 定義 |
| `mc: command not found`、`report-uri=skipped` | 舊版把上傳放在 `ose-cli` step，該映像沒有 `mc` | 已修：上傳改由第二個 step（`quay.io/rhtw/tools:1.2.0`）執行，憑證以 0600 env 檔傳遞 |
| `S3 alias 設定成功` 但 `mc cp` 全部失敗 | alias 名（`b`）與路徑前綴（`s3/`）不一致 | 已修（統一用 `s3`），且 `cp` 失敗會印出 mc 的原始錯誤 |
| 模型端日誌 `The model \`opt-125m-sim\` does not exist.` | 送出的 `model` 是 KServe 資源名，但端點認得的是模型自稱 id | `model-id: auto`（預設）會從 `/v1/models` 取；或手動指定（如 `facebook/opt-125m`） |
| `state=error`、`evalhub-url 未設定` | 參數漏填 | 補 `evalhub-url` |
| GuiDellM pod 印到 `Setup complete, starting benchmarks...` 後長時間沒新日誌 | 正常：adapter 只在階段轉換輸出，進度條在無 tty 時不顯示；`sweep` 預設 10 段 | 看本 Task 日誌的 `pending… job=… state=running（剩餘 Ns）`（每 `poll-seconds` 一行） |
| 日誌有 `查不到 benchmark 清單（HTTP 404）` | `/benchmarks` 端點在部分版本不存在 | Task 會自動改探測 `/providers`；仍失敗才退回 `constant` |
| 日誌出現 `--profile sweep` 與你指定的 `constant`/`rate` 不一致 | EvalHub 的 **benchmark 定義**（`benchmark-id`）覆蓋了 payload 的 `config` | 用 `GET /benchmarks/{id}` 看定義；要改負載得改 benchmark 定義或 provider config |
| pod 卡住且 CPU ≈ 0、日誌有 HF Hub 未認證警告 | `--processor gpt2` 需從 HF 下載 tokenizer，叢集無外網會卡住 | 設 `HF_TOKEN`／改用本地 tokenizer，或選不需要 processor 的 benchmark |
| `state=timeout` | job 卡住或 `timeout-minutes` 太小 | 看 EvalHub job 狀態；調整上限 |
| `state=completed` 但指標都 0 | EvalHub schema 改了 | 看 `evalhub-job.json`；必要時更新 `jnum` 的鍵名 |
| `report-uri=skipped` | 取不到 MinIO 憑證或 mc 失敗 | 確認 RBAC/Secret；看日誌 WARN |

## 下一步

| 項目 | 狀態 |
|---|---|
| GuideLLM Task + Pipeline | ✅ 已驗證；L2 步驟與歷史 L1 矩陣見 [`VERIFICATION.md`](VERIFICATION.md) |
| `benchmark-required=true` 接入晉升 Pipeline（Gate） | ⬜ 待 staging 切片 A 完成後 |
| 指標寫進 Registry 條目（切片 D） | ⬜ 待 Registry 接入 |
| 多 profile / sweep 指標聚合 | ⬜ 目前只取單一 job 的 summary 指標 |
