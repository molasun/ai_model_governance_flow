# 範例：Qwen2.5-3B-Instruct（GPU，vLLM）

> 目標：證明「自定義模型」可以在這台 OpenShift AI 叢集上跑起來，並固化成可複製的範例。
> 最後更新：2026-11-25（含實測結果與三個踩過的坑）

## 一、這台叢集的實測前提

| 項 | 值 |
|---|---|
| GPU | `g5.2xlarge`（**A10G 24GB**）×2、`g4dn.2xlarge`（T4 16GB）×1 |
| GPU taint | `nvidia.com/gpu=g5:NoSchedule` / `=g4dn:NoSchedule` → **必須加 toleration** |
| FP8 | ❌ 不支援（Ampere/Turing 都沒有） |
| KServe 模式 | 預設 **Serverless**；Pod 是 `1/1`（RawDeployment）或帶 queue-proxy |
| 既有 runtime | `llama-32`、`llama-32-fp8`、`vllm-cpu`（每個模型一份，內含各自的 `--served-model-name`） |
| HuggingFace | 可達（`hf=200`）→ `storageUri: hf://` 可行 |

## 二、部署

```bash
export KUBECONFIG=~/.kube/gpu
cd /mnt/d/demo_project/ai_model_governance_flow/models/deploy/examples/qwen2-5-3b-instruct

oc apply -f 01-servingruntime.yaml
oc apply -f 02-inferenceservice.yaml
oc apply -f 03-route.yaml            # 含自建的 ClusterIP Service + Route

cd /mnt/d/demo_project/ai_model_governance_flow
bash local-validation/run-archived.sh \
  models/deploy/examples/qwen2-5-3b-instruct/verify.sh   # 三層驗證（最多 15 分鐘）
```

## 三、實測結果（2026-11-25）

```
第 0 層資源     ✅ ServingRuntime/qwen25-3b、InferenceService/qwen25-3b
第 1 層 CR      ✅ Ready=True
第 2 層 Pod     ✅ Ready｜node=ip-10-0-4-218（T4）｜gpu=1
第 3 層 推理    ✅ /v1/models → 200（model id = qwen25-3b）
                ✅ chat → 200（1.64s）content="Hello, how can I help you?"
✅ 可用：ai501/qwen25-3b  https://qwen25-3b-ai501.apps.ocp.tct6m.sandbox3394.opentlc.com
```

## 四、四個坑（都實際卡住過）

### ① 缺 toleration → 永遠 Pending

```
0/9 nodes are available: 2 node(s) had untolerated taint {nvidia.com/gpu: g5}
cluster-autoscaler: 3 max node group size reached
```

GPU 節點帶 taint，必須在 `spec.predictor.tolerations` 明確聲明（見 02 檔）。

### ② KServe 的 Service 是 **headless**，走 `:80` 會 connection refused

```
qwen25-3b-predictor.ai501.svc.cluster.local → 直接解析到 Pod IP
connect to 10.130.2.24 port 80 failed: Connection refused   ← Pod 只聽 8080
```

解法：**自建一個 ClusterIP Service（80 → 8080）**，Route 指向它（見 03 檔）。
這樣不管叢集是 Serverless 還是 RawDeployment 都成立，也不用改 KServe 的產物。

### ③ `jsonpath` 探測 GPU 會騙人

```bash
# 看起來對，實際回空字串（Pod 明明有 nvidia.com/gpu: "1"）
oc get pod "$P" -o jsonpath='{.spec.containers[0].resources.limits.nvidia\.com/gpu}'
```

轉義（`\.`）脆弱、而且只看 `containers[0]`。誤判後會得到「沒有分配到 GPU」這種**錯誤結論**，
而真相是探測失敗。正確做法：解析 JSON，並把「讀不到」與「真的沒有」分開：

```bash
oc get pod "$P" -o json | python3 -c '
import json,sys
d=json.load(sys.stdin)
print(sum(int((c.get("resources",{}).get("limits",{}) or {}).get("nvidia.com/gpu",0))
          for c in d["spec"]["containers"]))'
# 更強的證據：containerStatuses[0].allocatedResources  ← kubelet 實際分配，不是「宣告了但沒拿到」
```

### ④ 不要硬寫 `deploymentMode: RawDeployment`

這台叢集預設 Serverless。強制 RawDeployment 會產出「單容器 Pod + headless Service」的混合形態，
Service 沒有 queue-proxy 接 `:80`，於是 ② 的症狀出現。保持叢集預設即可。

## 五、參數怎麼調

| 參數 | 這裡的值 | 說明 |
|---|---|---|
| `--served-model-name` | `qwen25-3b` | **請求的 `model` 欄位**；改它要同步改 local-validation 內 `verify.sh` 的 `EXPECT_ID` 與所有呼叫方 |
| `--dtype` | `half` | 部署在 T4（不支援 bf16）。若用 A10G 建議改 `bfloat16` |
| `--max-model-len` | `4096` | T4 16GB 保守設定；A10G 24GB 可到 `8192` |
| `--gpu-memory-utilization` | `0.85` | 留 15% 給 CUDA context |
| `tolerations` / `nodeSelector` | `g4dn` / `g4dn.2xlarge` | 換 A10G：`g5` / `g5.2xlarge` |

想換到 A10G（24GB，效果更好）：

```bash
# 01-servingruntime.yaml: --dtype=half  →  --dtype=bfloat16
# 02-inferenceservice.yaml: value: g4dn → g5；instance-type: g5.2xlarge
#                          --max-model-len=4096 → 8192，utilization 0.85 → 0.90
```

## 六、換成別的模型

以 Llama-3.2-3B-Instruct（HF gated）為例：

```bash
oc create secret generic hf-token -n ai501 --from-literal=token='hf_xxx'
```

`02-inferenceservice.yaml` 的 `predictor.model` 下加：

```yaml
      env:
        - name: HF_TOKEN
          valueFrom:
            secretKeyRef: {name: hf-token, key: token}
      storageUri: hf://meta-llama/Llama-3.2-3B-Instruct
```

同時改 `01-servingruntime.yaml` 的 `--served-model-name`，並更新 local-validation 內 `verify.sh` 的 `EXPECT_ID`。

## 七、已知限制

| 限制 | 說明 |
|---|---|
| 沒有鑑權 | predictor 本身不驗 token；對外請用 Gateway + AuthPolicy，或開 `security.opendatahub.io/enable-auth` |
| 單副本 | `maxReplicas: 1`；機器掛了就沒了 |
| 權重每次重拉 | `hf://` 下載到 emptyDir；節點重建會重下（要省時間可做 ModelCar `oci://`） |
| GPU 容量 | 這台只有 3 張卡，兩個模型就滿了（實測：需先縮容其他部署） |
