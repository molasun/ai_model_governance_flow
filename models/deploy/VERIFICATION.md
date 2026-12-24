# 模型部署驗證手冊（Runbook）

> 適用：在 **GPU 叢集**用 KServe 部署一個自定義模型，並證明它「真的可用」且「能被其他叢集呼叫」。
> 對應示例：[`examples/qwen2-5-3b-instruct/`](examples/qwen2-5-3b-instruct/)
> CPU 模擬器（無 GPU）的部署與驗證見 [`examples/simulator/README.md`](examples/simulator/README.md)。
> 最後校準：2026-11-30（GPU 集群 `vdbjx`，含實測基線）
>
> **驗證腳本**：通用工具 `scripts/verify-model-endpoint.sh`、`scripts/gpu-cluster-precheck.sh`
> 已納入 repo；範例專用的 `verify.sh` 仍在 gitignored 的 `local-validation/`，
> 以下指令請從 repo root 執行。

## 使用方式

從上往下照做，每節都有「通過長什麼樣」。
**第 4 節（負向驗證）不可跳過** —— 只驗正例的探測，可能在真實環境給出反向結論。

```
□ 1 前置檢查
□ 2 部署
□ 3 正向驗證（三層）
□ 4 負向驗證（必須失敗）
□ 5 跨叢集驗證
□ 6 出問題時查對照表
```

---

## 1. 前置檢查

```bash
cd /mnt/d/demo_project/ai_model_governance_flow
export KUBECONFIG=~/.kube/gpu          # 或已 oc login 到 GPU 叢集
bash scripts/gpu-cluster-precheck.sh
```

| 要看的 | 通過標準 |
|---|---|
| GPU 節點 | 至少一行 `gpu=1`，並記下 `type=`（決定 dtype：`g5`→A10G 可 bf16；`g4dn`→T4 只能 half） |
| GPU operator | 有 `nvidia-gpu-operator` 的 Running Pod |
| KServe | `inferenceservices` + `servingruntimes` CRD ✅ |
| Gateway | 有 `data-science-gateway` 且 `PROGRAMMED=True` |
| Storage | 有預設 StorageClass（`gp3-csi`） |

> ⚠️ 若看到「讀不到 Pod 清單」= RBAC/連線問題，**不是**「沒裝」。

## 2. 部署

```bash
cd models/deploy/examples/qwen2-5-3b-instruct
oc apply -f 01-servingruntime.yaml     # 必須先於 IS
oc apply -f 02-inferenceservice.yaml
oc apply -f 03-route.yaml              # 含自建 ClusterIP Service + Route
```

觀察（預期 5–12 分鐘）：

```bash
oc get inferenceservice qwen25-3b -n ai501 -w
oc get pods -n ai501 -l serving.kserve.io/inferenceservice=qwen25-3b
```

| 階段 | 徵兆 | 時長 |
|---|---|---|
| 調度 | Pod `Pending` → `ContainerCreating` | 10–30s |
| 拉權重 | initContainer `storage-initializer` Running | 3–8 分鐘（6.2GB） |
| 載入顯存 | 容器 Running 但 `Ready=False` | 1–3 分鐘 |
| 就緒 | Pod `Ready`，IS `Ready=True` | — |

## 3. 正向驗證（三層）

```bash
cd /mnt/d/demo_project/ai_model_governance_flow
bash local-validation/run-archived.sh \
  models/deploy/examples/qwen2-5-3b-instruct/verify.sh; echo "rc=$?"
```

| 層 | 判據 | 期望輸出 |
|---|---|---|
| 0 | 資源存在 | `✅ ServingRuntime/…`、`✅ InferenceService/…` |
| 1 | CR 就緒 | `✅ Ready=True` |
| 2 | Pod 就緒 **且** 有 GPU | `✅ Pod … Ready｜node=…｜gpu=1` |
| 3 | 推理可用 | `✅ 叢集內 /v1/models → 200`、`✅ Route 端點可用` |

通用工具（對任意已部署模型都能用）：

```bash
bash scripts/verify-model-endpoint.sh \
  https://qwen25-3b-ai501.apps.<domain>
# 期望：✅ 可用｜model-id=qwen25-3b｜base=…
```

## 4. 負向驗證（**必須失敗**）

| # | 命令 | 期望 | 抓什麼 |
|---|---|---|---|
| 4a | `bash scripts/verify-model-endpoint.sh https://<route> llama32; echo rc=$?` | `❌ 端點沒有 model id 'llama32'` + chat 404 + `rc=1` | 探測是否會把「錯的 model」當成功 |
| 4b | `MODEL_NAME=not-exist bash local-validation/run-archived.sh models/deploy/examples/qwen2-5-3b-instruct/verify.sh; echo rc=$?` | `❌ 找不到 ServingRuntime/not-exist` + `rc=1`，**立即**退出 | 探測是否會空等 / 靜默通過 |

> 4b 注意：`MODEL_NAME=not-exist` **必須與命令同一行**。單獨一行只是設定 shell 變數，不會傳給後續命令。

## 5. 跨叢集驗證（護欄視角）

在**另一個叢集**（這裡是 `ai-staging` 所在叢集）執行：

```bash
oc --context=default/api-cluster-xcjsv-dyn-redhatworkshops-io:6443/admin \
  run xp-qwen-check -n ai-staging --rm -i --restart=Never \
  --image=curlimages/curl:latest -- \
  sh -c 'curl -sk -m 20 -o /dev/null -w "cross=%{http_code}\n" \
  https://qwen25-3b-ai501.apps.ocp.vdbjx.sandbox3675.opentlc.com/v1/models'
```

期望 `cross=200`。這一步決定「護欄（在另一叢集）能否直連這個模型」。

> `--rm` 必須搭配 `-i`（attached pod）；少了 `-i` 會報
> `error: --rm should only be used for attached containers`。
> 若得到 `cross=503`，先確認 GPU 集群的 Route 還在：
> `oc get route qwen25-3b -n ai501`；不見就重跑 `oc apply -f 03-route.yaml`。

## 6. 故障對照表

| 症狀 | 原因 | 處理 |
|---|---|---|
| `Pending` + `untolerated taint {nvidia.com/gpu: …}` | 缺 GPU toleration | 在 `spec.predictor.tolerations` 加 `key/value` |
| `Pending` + `Insufficient nvidia.com/gpu` | 卡被別的模型佔滿 | 縮容其它部署（`oc scale deploy … --replicas=0`） |
| Service `:80` → `connection refused` | KServe Service 是 **headless**（DNS 直回 Pod IP，Pod 只聽 8080） | 自建 ClusterIP Service（80→8080），Route 指向它 |
| 回應 `501` / `000` | 探測打錯服務（headless 或錯 port） | 先用 Pod IP `:8080` 直連對比 |
| `200` 但 `content=""` | 模型不像 chat（模擬器/對話軌解析失敗） | 換 instruct 模型 |
| `404 The model … does not exist` | `model` 欄位 ≠ served name | 以 `/v1/models` 的 `data[].id` 為準 |
| Route `503` / `404` | Route 不見，或 Service 無就緒端點 | 先 `oc get route qwen25-3b -n ai501`；缺 Route 就重套 `03-route.yaml`，再看 `oc get endpoints qwen25-3b -n ai501` |
| 腳本說 `gpu=无` 但 YAML 有 `nvidia.com/gpu: "1"` | `jsonpath` 探測失敗被當成「沒有」 | 解析 JSON；並看 `status.containerStatuses[0].allocatedResources` |
| 名稱變亂碼（如 `molacjn`） | 變數名（`NAME`/`NS`）被宿主環境覆蓋 | 用帶前綴變數（`MODEL_NAME`/`MODEL_NS`） |

## 7. 回滾

```bash
cd models/deploy/examples/qwen2-5-3b-instruct
oc delete -f 03-route.yaml      # Service + Route
oc delete -f 02-inferenceservice.yaml
oc delete -f 01-servingruntime.yaml
```

順序：先入口 → 再模型 → 最後 runtime。刪完 `oc get pods -n ai501 | grep qwen` 應為空，GPU 隨之釋放。

## 8. 本次基線（2026-11-30，GPU 集群 `vdbjx`）

```
Route    ✅ qwen25-3b-ai501.apps.ocp.vdbjx.sandbox3675.opentlc.com（admitted=True）
第 0 層  ✅ ServingRuntime/qwen25-3b、InferenceService/qwen25-3b
第 1 層  ✅ Ready=True
第 2 層  ✅ Pod qwen25-3b-predictor-… Ready｜node=ip-10-0-4-89.us-east-2.compute.internal（T4）｜gpu=1
第 3 層  ✅ 集群內 /v1/models → 200
         ✅ 外部 https://<route>/v1/models → 200（model id = qwen25-3b）
         ✅ chat → 200，content 為自然語言（實測 "Pong! Your request was …"）
負向 4a  ✅ llama32 → 404 + rc=1
負向 4b  ✅ not-exist → 立即失敗 + rc=1
跨叢集   ✅ 從 ai-staging 打外部 Route → cross=200
```

硬體：`g4dn.2xlarge`（T4 16GB）、`--dtype=half`、`--max-model-len=4096`、`--gpu-memory-utilization=0.85`。

> ⚠️ Route 曾出現「建立後又消失」的狀況（外部 503、API 404）。重跑
> `oc apply -f 03-route.yaml` 即恢復；親自驗證前先做一次 `oc get route qwen25-3b -n ai501`。

若改用 `g5.2xlarge`（A10G 24GB）：`--dtype=bfloat16`、`--max-model-len=8192`、`utilization 0.90`，並把 toleration/`nodeSelector` 改成 `g5` / `g5.2xlarge`。
