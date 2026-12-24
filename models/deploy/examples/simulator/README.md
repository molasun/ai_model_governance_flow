# 範例：CPU 模擬器（llm-d-inference-sim，無 GPU）

> 參考原 repo：[`rhoai-maas-guide/manifests/05-maas-models/simulator`](https://github.com/rh-aiservices-bu/rhoai-maas-guide/tree/main/manifests/05-maas-models/simulator)
>
> 本範例只保留 **model deployment**（`LLMInferenceService`）；MaaS 的
> `MaaSModelRef`、`MaaSAuthPolicy`、`MaaSSubscription` 由註冊腳本／MaaS 流程另外處理。
>
> 命名對齊本專案 `opt-125m-sim`（原 repo 使用 `namePrefix: facebook-opt-125m-` → `facebook-opt-125m-simulated`），
> 可直接搭配 `scripts/maas-key.sh`、護欄與 pipeline 的預設名稱使用。

用途：沒有 GPU 時快速部署一個可透過 MaaS Gateway 存取的模擬模型。
模擬器回應是隨機 token，**不可用於品質評估**；它不載入權重，`spec.model.uri` 只是佔位值。

## 檔案

```
simulator/
├── namespace.yaml                     # 建立 llm ns 並補 gateway-access 標籤（不在 kustomization 內）
├── kustomization.yaml                 # apply -k 入口（llm）
├── README.md
└── llm/
    ├── kustomization.yaml
    └── model.yaml                     # LLMInferenceService（CPU simulator）
```

## 前置

- RHOAI 已啟用 MaaS：`aigateway.modelsAsAService=Managed`
- Gateway `openshift-ingress/maas-default-gateway` 已就緒
- MaaS CRD 已存在（`install_maas.sh` 完成）

## 部署模型本體

```bash
# 1. 建立並標記模型 namespace（已存在也可安全重跑）
oc apply -f models/deploy/examples/simulator/namespace.yaml

# 2. 只套用 LLMInferenceService（不含 MaaSModelRef / AuthPolicy / Subscription）
oc apply -k models/deploy/examples/simulator
```

> `namespace.yaml` 刻意放在 kustomization 之外：`oc delete -k` 時不會刪除共用的 `llm` namespace，
> 避免影響同 namespace 的其他模型。

## 驗證模型部署

```bash
oc get llminferenceservice opt-125m-sim -n llm
oc get pods -n llm | grep opt-125m-sim
oc get llminferenceservice opt-125m-sim -n llm \
  -o jsonpath='{.status.url}{"\n"}'
```

預期：`LLMInferenceService Ready=True`，Pod Running。

MaaS 註冊與授權完成後，再依註冊流程建立 `MaaSModelRef` / `MaaSAuthPolicy` /
`MaaSSubscription`，並用 `scripts/maas-key.sh` 驗證匿名 `401/403`、帶 key `200`。

## 清理

```bash
# 只刪模型，不刪共用 namespace
oc delete -k models/deploy/examples/simulator
```

若也要移除 namespace（確認 `llm` 內沒有其他模型）：

```bash
oc delete -f models/deploy/examples/simulator/namespace.yaml
```
