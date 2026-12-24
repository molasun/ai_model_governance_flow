# `models/deploy/` —— 在 OpenShift AI 上部署自定義模型的範例

這個目錄放**模型部署範例**（不是治理流水線的一部分）。
用途：當你需要一個「真的會說話」的模型（跑 demo、驗證護欄、當評測對端）時，照這裡的範例部署；
沒有 GPU 時可先用 CPU 模擬器驗證 MaaS 鏈路。

> 治理流水線（`pipeline/`）負責「能不能上線」的判定；這裡只負責「把模型跑起來」。
> 兩者刻意分開：換模型不該改流水線，換流程也不該重裝模型。

## 為什麼需要「自定義模型」範例

RHOAI Dashboard 的「Deploy model」對常見模型很方便，但要部署**任意 HF 模型**（例如 Qwen2.5），
或要精確控制 vLLM 參數（`--dtype`、`--max-model-len`、`--served-model-name`）時，
用 YAML 反而更清楚、可版控、可重現。

## 目錄

```
models/deploy/
├── VERIFICATION.md                    # 驗證手冊（照做即可，含負向用例與故障對照）
├── README.md                          # 本檔
└── examples/
    ├── simulator/                     # CPU 模擬器（llm-d-inference-sim，無 GPU）
    │   ├── README.md
    │   ├── namespace.yaml             # llm namespace + gateway-access 標籤
    │   ├── kustomization.yaml         # apply -k 入口
    │   └── llm/                       # LLMInferenceService
    └── qwen2-5-3b-instruct/
        ├── 01-servingruntime.yaml     # vLLM 執行時（GPU）
        ├── 02-inferenceservice.yaml   # 模型本體（KServe）
        ├── 03-route.yaml              # 自建 ClusterIP Service + Route
        └── README.md                  # 這一個例子的細節
```

> `verify.sh` 已移到 gitignored 的 `local-validation/`，用
> `bash local-validation/run-archived.sh models/deploy/examples/qwen2-5-3b-instruct/verify.sh` 執行。

## 先看驗證手冊

完整操作步驟（前置 → 部署 → 正向三層 → **負向驗證** → 跨叢集 → 故障對照）見
[`VERIFICATION.md`](VERIFICATION.md)。下面是 60 秒摘要。

## CPU 模擬器（無 GPU）

沒有 GPU 時，用 `examples/simulator/` 部署 `llm-d-inference-sim`
（只有模型本體；隨機回應，不可用於品質評估）：

```bash
oc apply -f models/deploy/examples/simulator/namespace.yaml
oc apply -k models/deploy/examples/simulator
oc get llminferenceservice opt-125m-sim -n llm
```

完整說明（部署、驗證、清理）見
[`examples/simulator/README.md`](examples/simulator/README.md)。

> 此範例只負責 model deployment；MaaS 的 `MaaSModelRef` / `MaaSAuthPolicy` /
> `MaaSSubscription` 由註冊腳本另外建立。

## 60 秒跑完

```bash
cd /mnt/d/demo_project/ai_model_governance_flow/models/deploy/examples/qwen2-5-3b-instruct

export KUBECONFIG=~/.kube/gpu        # 你的 GPU 叢集
oc apply -f 01-servingruntime.yaml
oc apply -f 02-inferenceservice.yaml
oc apply -f 03-route.yaml            # 需要對外訪問才建

cd /mnt/d/demo_project/ai_model_governance_flow
bash local-validation/run-archived.sh \
  models/deploy/examples/qwen2-5-3b-instruct/verify.sh   # 等到 PASS 為止
```

首次約 5–10 分鐘（拉 ~6.2GB 權重 + 載入顯存）。

## 三個必須懂的坑（都是實測踩過的）

| 坑 | 症狀 | 對策 |
|---|---|---|
| **CR `Ready=True` ≠ 能推理** | InferenceService 顯示 Ready，但 Pod 卡 `Init:ContainerStatusUnknown`（鏡像/權重拉不到、節點重啟殘留） | 一定要看 **Pod 2/2 Running** 且 **實際 HTTP 200** |
| **`model` 欄位不是部署名** | 部署叫 `qwen25-3b`，請求送 `"model":"qwen25-3b"` 若 runtime 沒設 `--served-model-name` 會 404 | 以 `GET /v1/models` 的 `data[].id` 為準；範例已在 runtime 固定 `--served-model-name` |
| **FP8 不是萬能** | 寫 `--dtype=float8` 在 A10G/T4 上直接崩 | FP8 只有 L4/L40S/H100/H200 支援；其餘用 `bfloat16`/`half` |

驗證判據永遠是三件事，缺一不可：

```
1. CR Ready=True
2. Pod Running 且拿到 nvidia.com/gpu
3. /v1/models 有 id  +  chat 回非空自然語言
```

第 3 項可以用 `bash scripts/verify-model-endpoint.sh`
（通用工具，不綁這個範例；需從 repo root 執行）。
