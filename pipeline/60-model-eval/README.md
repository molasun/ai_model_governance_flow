# GuideLLM 評測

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

### 1. 使用「EvalHub 客戶端」的理由

| 自己跑 | 經 EvalHub |
|---|---|
| Task 需裝 guidellm + 依賴，鏡像肥大 | Task 只有 `curl` + `oc` + `mc`（ose-cli 映像） |
| 每條 pipeline 各自定義負載參數 | 統一由 EvalHub provider 管理、可集中看歷史 |
| 結果散落在各 Pod | EvalHub 保存 job，Task 只負責取回與歸檔 |
| 換工具要改 Task | 換 `provider-id` 即可 |

### 2. 預設「非阻斷」的理由

阻斷的後果：

- EvalHub 維護中 → 所有模型都不能上線（安全治理被品質工具綁死）；
- 壓測耗時（分鐘級）→ Phase 1 從 40 秒變成數分鐘，失去快速回饋。

預設 `benchmark-required=false`：失敗只記錄，不擋流程。要升級成 Gate 時改 `true`
（**不需要改 Task**，因為 results 已完整：`state` / 指標 / `report-uri`）。

### 3. 不併入 Phase 1 的理由

**結論：執行上分開，判斷上聚合。**

| 面向 | 做法 |
|---|---|
| 執行 | 兩條 Pipeline。Phase 1 保持快、自動、fail-closed；評測可重跑、可換負載 |
| 記錄 | 同一種 bundle schema，只差 `stage`（`phase1` / `eval`），路徑 `runs/<model>/<run-id>/` |
| 查詢 | `mc ls -r m/modelops-artifacts/runs/<model>/` 就是這個模型的所有判斷證據 |
| 最終判斷 | 落在 **Model Registry 同一筆條目**（切片 D）：gate + approval + benchmark + 狀態 |

什麼情況才合併執行：需要「評測不過就不准晉升」時——那是把 `benchmark-required=true`
放在晉升 Pipeline之前，而不是塞進 Phase 1。
在 Phase 1 加評測，會讓沙箱驗證被品質工具卡住，違背 sandbox 的目的。

## 前置

| 項目 | 檢查 |
|---|---|
| 有「正在跑」的模型 | `oc get llminferenceservice -n ai-sandbox`；Phase 1 預設會 teardown，評測時請 `run-teardown=false` |
| **不要註冊 MaaS** | Phase 1 預設 `create-maasmodelref=false`：只建 KServe，評測打 workload Service，不必先有 MaaSModelRef/授權 |
| EvalHub 就緒 | `oc get deploy -n evalhub evalhub`；`spec.providers` 需含 **guidellm** |
| EvalHub 位址 | **同集群優先用 Service** |
| EvalHub token | `oc create secret generic evalhub-token -n modelops-pipelines --from-literal=token="$(oc whoami -t)"` |
| **RBAC** | `oc apply -f rbac-eval.yaml` —— 只建 Secret 不夠，`pipeline-runner` 還需要 `get` 權限，否則 Task 會誤報「取不到 token」 |
| S3 | `minio-dev/minio-info` 可讀（沿用既有 RBAC） |

## 用 Service 還是 Route

Task 和 EvalHub 在**同一個集群**，走 Service DNS 比走 Route 更好：不經 router、不受路由逾時影響、少一層憑證問題。

```bash
# 1. 找 Service 名稱與 port（operator 產生，名稱/port 都不一定）
oc get svc -n evalhub
#   本專案叢集實測（2026-11-06）：
#     evalhub          ClusterIP   8443/TCP   ← API（TLS）
#     evalhub-metrics  ClusterIP   8081/TCP
#     evalhub-postgres ClusterIP   5432/TCP
#   → 正確 URL：https://evalhub.evalhub.svc.cluster.local:8443

# 2.
oc run curl-t -n modelops-pipelines --rm -i --restart=Never --image=curlimages/curl -- \
  curl -sk -o /dev/null -w '%{http_code}\n' \
  https://evalhub.evalhub.svc.cluster.local:8443/api/v1/evaluations/providers \
  -H "Authorization: Bearer $(oc whoami -t)" -H "X-Tenant: evalhub"
#   200 = 通了；401/403 = token/tenant 問題；000 = port 或 scheme 錯
```

| 給法 | Task 的行為 | 適用 |
|---|---|---|
| `http://evalhub.evalhub.svc.cluster.local:8080` | 直接用（含 port） | **同集群首選** |
| `https://evalhub-redhat-ods-applications.apps.<cluster>` | 直接用 | 跨集群走 Route |
| `evalhub-redhat-ods-applications.apps.<cluster>`（只有 host） | 自動補 `https://` | Route 的簡寫 |

其他注意事項：

- **認證**：內部 Service 仍可能要求 Bearer + `X-Tenant`；不要因為是內網就不用 token。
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
| `scripts/Pipeline/eval-watch-progress.sh` | 在本機上觀察評測過程（state / phase / 實際請求速率） |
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

## 套用注意事項及參數說明

### 端點選擇

`target-url` 有值時優先使用；留空時依序嘗試：

| 順序 | 來源 | `endpoint-source` |
|---|---|---|
| 1 | `params.target-url` | `pipeline` |
| 2 | `<model>-http-bridge` Service | `auto:bridge` |
| 3 | `LLMInferenceService.status.address.url` | `auto:address` |
| 4 | 同 namespace 內名稱含模型名的 Service | `auto:service` |
| 5 | `LLMInferenceService.status.url` | `auto:external` |

- 建議由 Pipeline 傳入 `$(tasks.deploy-model.results.model-url)`，讓 `url-preference` 生效。
- 走到 `auto:*` 時 Task 會 WARN：`url-preference` 沒有生效，評測可能和 GATE2 打不同端點。
- `endpoint-source` 會寫進 `benchmark.json` 與 PipelineRun result，事後可查。
- scheme 由 `spec.ports[0].appProtocol` 判斷
- 用 `http://` 打 TLS Service 會得到 `curl: (52) Empty reply from server`；需要時用 `target-scheme` 覆蓋。

查實際 Service／HTTPRoute：

```bash
oc get svc -n ai-sandbox
oc get httproute -n ai-sandbox \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.rules[*].backendRefs[*].name}{":"}{.spec.rules[*].backendRefs[*].port}{"\n"}{end}'
```

建議直接指定，避免自動解析猜錯：

```yaml
- name: target-url
  value: "https://opt-125m-sim-kserve-workload-svc.ai-sandbox.svc.cluster.local:8000/v1"
```

### HTTPS／自簽憑證注意事項

- workload Service 使用 `appProtocol: https`；TLS 握手由 EvalHub adapter 執行。
- 即使 adapter 設定 `verify: False`，client 仍可能拒絕自簽憑證，模型端會出現 `tls: bad certificate`。
- 症狀：`state` 停在 `running_evaluation`，最後變成 `failed` 或 `timeout`。
- 解決方案：使用公開憑證端點，例如 MaaS Gateway 或直打上游 vLLM。
- 若必須評測叢集內自簽端點，前面要放一個 TLS 終結代理
- 先從集群內驗證端點：

```bash
oc run curl-probe -n modelops-pipelines --rm -i --restart=Never --image=curlimages/curl -- \
  curl -sk -o /dev/null -w '%{http_code}\n' \
  https://<endpoint>/v1/models
# 期望 200
```

### 常用參數

| 參數 | 預設 | 說明 |
|---|---|---|
| `model-name` | 必填 | 受測模型；通常等於 KServe 資源名 |
| `model-id` | `auto` | 推理 API 的 `model` 欄位；`auto` 取 `/v1/models` 第一個 id。KServe 名稱可能與模型 id 不同 |
| `target-url` | `""` | 完整端點（含 `/v1`）；留空時走自動解析 |
| `evalhub-url` | `""` | 可只給 host，Task 自動補 `https://` |
| `evalhub-token-secret` | `""` | `ns/name`（key=`token`）；留空使用 SA token 並 WARN |
| `benchmark-id` | `auto` | 必須是 benchmark id，不是 provider 名；常用 `constant`、`sweep`、`quick_perf_test` |
| `profile` / `rate` / `max-seconds` / `max-requests` | `constant` / `1` / `30` / `20` | 冒煙設定，不是容量評估 |
| `timeout-minutes` | `45` | 輪詢上限；逾時記 `state=timeout` 並自動刪除 job |
| `benchmark-required` | `false` | `true` = 非 completed 即失敗（升級成 Gate） |
| `insecure-tls` | `true` | 集群 Route 多自簽；嚴格驗證時設 `false` |

Results：`job-id`、`state`、`output-tps`、`requests-per-sec`、`mean-ttft-ms`、`report-uri`。

## 快速驗證（`eval-smoke.sh`）

- [ ] `eval-smoke.sh` 回應 `completed`
- [ ] `rps`／`tps`／`ttft` 至少一項非 0
- [ ] 同一組參數能重跑 Task
- [ ] 完整矩陣與失敗案例見 [`VERIFICATION.md`](VERIFICATION.md)

**用 `eval-smoke.sh` 確認數字是存在的**，再進 Pipeline。它是單一入口，預設走 EvalHub CLI，沒有 CLI（或 `USE_CURL=1`）時自動退回 curl：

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

## 實測經驗

### 可用參數

```yaml
benchmarks:
  - id: constant
    provider_id: guidellm
    parameters:                    # 是 parameters，不是 config
      profile: constant
      rate: 1
      max_seconds: 60
      max_requests: 60
      processor: unsloth/Llama-3.2-3B-Instruct
```

- 參數必須放在 `parameters`；用 `config` 會被 adapter 靜默忽略，改成預設 `sweep`，跑 10 段且超過 20 分鐘。
- `processor` 要指定與模型同家族的 tokenizer；留空會用 gpt2，產生亂碼 prompt，請求全部報錯。
- `processor: meta-llama/*` 是 gated repo，會出現 `not a valid model identifier`；改用公開鏡像，或提供 `hf-token`。
- 模型端需要認證時用 `model.auth.secret_ref`，Secret 內的 key 必須叫 `api-key`。

> benchmark 參數相關的錯誤統一列在下方「失敗排查」，避免同一問題重複維護。

### 量測結果

- 實測成功一輪（3 requests、`RATE=1`）：
  - `rps=0.36`
  - `output_tps=48.1`
  - `mean_ttft=202ms`
  - `mean_itl=10.0ms`
  - `Err=0`
- `rate=1` 量到的是供給速率，不是容量上限；要測容量請提高 `rate`，或改用 `concurrent`／`throughput` profile。

### 審計包

`bundle.json` 的 `stage=eval`，主要欄位：

- `benchmark.state`
- `benchmark.job_id`
- `benchmark.output_tokens_per_second`
- `benchmark.requests_per_second`
- `benchmark.mean_ttft_ms`
- `benchmark.mean_itl_ms`
- `benchmark.pass` / `threshold` / `score` / `score_metric`
- `benchmark.report_uri`
- `benchmark.raw_job_uri`
- `files`：`benchmark.json`、`bundle.json`
- `files_failed`：應為空

原始證據另存於：

```text
benchmarks/<model>/<run-id>/benchmark.json
benchmarks/<model>/<run-id>/evalhub-job.json
```

## 失敗排查

| 現象 | 原因 | 解決方案 |
|---|---|---|
| `state=error`、`提交失敗 HTTP 000` | EvalHub URL 錯／只給 host 但實際是 http | 給完整 URL（含 scheme）；確認 Route |
| `HTTP 401` | token 過期或不是該叢集的 OAuth | 重取 `oc whoami -t` 更新 Secret |
| `HTTP 403` / tenant 相關錯誤 | `tenant-ns` 不是 EvalHub 允許的租戶 | 對齊 EvalHub 的 tenant 命名空間 |
| `state=error`、`reason=RBAC forbidden：無法讀取 Secret` | Secret 存在但 SA 沒權限 | `oc apply -f rbac-eval.yaml`（`resourceNames` 限縮到 `evalhub-token`） |
| `state=error`、`取不到 token` 但 Secret 確實存在 | 同上（多半是 RBAC），錯誤訊息會指出 | 確認 `oc auth can-i get secret/evalhub-token --as=system:serviceaccount:modelops-pipelines:pipeline-runner -n modelops-pipelines` |
| 端點被解析成 `https://maas.<domain>/<ns>/<model>` | `status.url` 是 MaaS Gateway，不是叢集內 Service | 用 `target-url` 指到 `http://<svc>.<ns>.svc.cluster.local:<port>/v1`；Task 會先試 `status.address.url` 與同名 Service |
| `{.status.address.url}` 輸出是空的 | LLMInferenceService 沒填這個欄位（常見） | 正常；Task 會退而找同名 Service。要確認實際後端用 `oc get httproute -n <ns>` 看 `backendRefs` |
| `HTTP 400` + `The benchmark with id 'guidellm' does not exist` | `benchmarks[].id` 不是 provider 名 | 用 `benchmark-id: auto`（預設）讓 Task 向 `/benchmarks` 挑；或手動指定 `constant` |
| 請求全部錯誤、prompt 亂碼 | `processor` 留空，使用 gpt2 tokenizer | 指定與模型同家族的 tokenizer |
| `not a valid model identifier` | `processor` 指向 `meta-llama/*` gated repo | 改用公開鏡像，或提供 `hf-token` |
| 模型端回 401 | 受測模型需要認證 | 設定 `model.auth.secret_ref`，Secret 的 key 必須是 `api-key` |
| job 一直 `running_evaluation`；模型端日誌 `remote error: tls: bad certificate` | 受測端是自簽憑證（adapter 的 `verify: False` 只對 localhost 代理有效） | 改用憑證有效的端點（外部模型），或在評測端前自行架 TLS 終結代理 |
| job 卡在 `running` 想主動結束 | Task 逾時不會取消 EvalHub job | `DELETE {evalhub}/api/v1/evaluations/jobs/{id}`（soft cancel；`POST …/cancel` 會 404，見 VERIFICATION §4.9） |
| adapter 日誌每個階段都 `409 Conflict`，EvalHub 端 `The job … can not be running because it is 'cancelled'.` | **job 在 adapter 開始上報前就已取消**：adapter 映像是 `quay.io/evalhub/community-guidellm`（**6.6GB，實測首次 pull 4m11s**），拉完才啟動；這段時間 Task 的 `timeout-minutes` 或 smoke 的 `TIMEOUT` 已到期並 `DELETE`，於是 adapter 之後每個事件都 409 → GuideLLM 照跑、模型照被打，狀態卻永遠不回填 | 先 `oc describe pod -n evalhub <adapter-pod>` 看 `Events` 的 Pulling 時長；預拉映像（`oc debug node/<node> -- chroot /host crictl pull quay.io/evalhub/community-guidellm:v0.5.0`）；`timeout-minutes` 要 > 啟動 + 評測。**不是 GuideLLM 的問題** |
| `constant` 這個 benchmark id 實際跑 `--profile sweep`（`sweep_size=10`、`prompt_tokens=256,output_tokens=128`） | **參數送錯欄位**（用 `config` 而非 `parameters`）→ adapter 忽略並用內建預設 | 改 `parameters`；用 `bash scripts/Pipeline/eval-smoke.sh --benchmarks` 確認選到的 id 定義 |
| 模型端日誌 `The model \`opt-125m-sim\` does not exist.` | 送出的 `model` 是 KServe 資源名，但端點認得的是模型自稱 id | `model-id: auto`（預設）會從 `/v1/models` 取；或手動指定（如 `facebook/opt-125m`） |
| `state=error`、`evalhub-url 未設定` | 參數漏填 | 補 `evalhub-url` |
| GuiDellM pod 印到 `Setup complete, starting benchmarks...` 後長時間沒新日誌 | 正常：adapter 只在階段轉換輸出，進度條在無 tty 時不顯示；`sweep` 預設 10 段 | 看本 Task 日誌的 `pending… job=… state=running（剩餘 Ns）`（每 `poll-seconds` 一行） |
| 日誌有 `查不到 benchmark 清單（HTTP 404）` | `/benchmarks` 端點在部分版本不存在 | Task 會自動改探測 `/providers`；仍失敗才退回 `constant` |
| 日誌出現 `--profile sweep` 與你指定的 `constant`/`rate` 不一致 | EvalHub 的 **benchmark 定義**（`benchmark-id`）覆蓋了 payload 的 `config` | 用 `GET /benchmarks/{id}` 看定義；要改負載得改 benchmark 定義或 provider config |
| pod 卡住且 CPU ≈ 0、日誌有 HF Hub 未認證警告 | `--processor gpt2` 需從 HF 下載 tokenizer，叢集無外網會卡住 | 設 `HF_TOKEN`／改用本地 tokenizer，或選不需要 processor 的 benchmark |
| `state=timeout` | job 卡住或 `timeout-minutes` 太小 | 看 EvalHub job 狀態；調整上限 |
| `state=completed` 但指標都 0 | EvalHub schema 改了 | 看 `evalhub-job.json`；必要時更新 `jnum` 的鍵名 |
| `report-uri=skipped` | 取不到 MinIO 憑證或 mc 失敗 | 確認 RBAC/Secret；看日誌 WARN |