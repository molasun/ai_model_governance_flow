# 護欄的「對端模型」部署範例

護欄本身不產生文字，它只是**代理**：攔截、檢查、必要時替換。所以要驗證護欄，
必須有一個**真的會生成自然語言**的模型在後面。

## 為什麼模擬器不行（2026-11-25 實測）

```
opt-125m-sim + NeMo 0.24：
  請求 → HTTP 200、耗時 13s、content=""（空字串）
  Pod 日誌有 StartOutputRail（規則有觸發），但最終回覆是空的
```

原因：NeMo 的對話軌（user intent / bot intent）要求模型輸出特定格式，
而模擬器只回固定句子 → 解析失敗 → 最終訊息為空。開 `single_call` 也沒救。

**結論：驗證護欄需要一個 instruct 模型，不是模擬器。**

## 兩個範例，按用途選

| 檔案 | 用途 | 需要什麼 | 現況 |
|---|---|---|---|
| `01-ollama-cpu.yaml` + `02-ollama-pull-job.yaml` | **驗證用**：叢集內 CPU 小模型（qwen2.5:0.5b） | 2 核 / 4Gi、約 400MB 模型 | ✅ 推薦先跑這個 |
| `03-llama32-bridge.yaml` | **生產用**：外部 llama32-fp8 的憑據注入橋 | 外部後端要活著 + 一把 MaaS key | ⚠️ 外部後端目前 503 |

## 範例 A：CPU 小模型（推薦先做）

```bash
cd pipeline/85-phase3-guardrails/examples
oc apply -f 01-ollama-cpu.yaml
oc apply -f 02-ollama-pull-job.yaml
oc logs -f job/ollama-pull -n ai-staging        # 看到 OK 即可（首次 1~3 分鐘）
```

驗證模型本身可用：

```bash
oc run t -n ai-staging --rm -i --restart=Never --image=curlimages/curl:latest -- \
  curl -s -m 120 -X POST http://guardrails-model.ai-staging.svc.cluster.local:11434/v1/chat/completions \
    -H 'Content-Type: application/json' \
    -d '{"model":"qwen2.5:0.5b","messages":[{"role":"user","content":"say hi in 5 words"}],"max_tokens":32}'
```

接上護欄（改 `pipelinerun.yaml`）：

```yaml
- name: model-id
  value: "qwen2.5:0.5b"
- name: model-base-url
  value: "http://guardrails-model.ai-staging.svc.cluster.local:11434/v1"
```

## 範例 B：外部 llama32-fp8（生產路徑）

```bash
# ① 建 key（綁 llama32 的訂閱）並放進 Secret —— 金鑰只給橋，不進 ConfigMap
./scripts/maas-key.sh create --name llama32-bridge --subscription llama32-fp8-free
oc create secret generic llama32-maas-key -n ai-staging --from-literal=key='sk-oai-…'

# ② 部署橋
oc apply -f 03-llama32-bridge.yaml

# ③ 先確認上游真的活著（目前 503，代表外部 GPU 後端沒在服務）
oc run t -n ai-staging --rm -i --restart=Never --image=curlimages/curl:latest -- \
  curl -s -m 120 -o /dev/null -w 'HTTP %{http_code}\n' \
    -X POST http://llama32-bridge.ai-staging.svc.cluster.local:8080/v1/chat/completions \
    -H 'Content-Type: application/json' \
    -d '{"model":"llama32-fp8","messages":[{"role":"user","content":"hi"}],"max_tokens":8}'
```

只有 ③ 回 **200** 才把護欄指過去：

```yaml
- name: model-id
  value: "llama32-fp8"
- name: model-base-url
  value: "http://llama32-bridge.ai-staging.svc.cluster.local:8080/v1"
```

## 三個設計提醒

| 提醒 | 理由 |
|---|---|
| 橋是**唯一**持有 MaaS key 的元件 | 金鑰在 Secret（不是 ConfigMap）；`pipeline-runner` 沒有 `get secrets`，維持這個邊界 |
| 對內端點**不要**加鑑權 | 護欄送不出 Authorization（NeMo 限制）；要保護就保護護欄自己的 Route |
| `MaaSModelRef` Ready ≠ 後端可用 | `RuntimeHealthy` 是配置層判定；實測外部模型仍可能 503（無健康上游）。**判據必須是實際 HTTP 200** |

## 如果兩個都不合用

還有一條：把 `model-base-url` 指回 `opt-125m-sim` 的明文橋，但**只驗「規則命中」**
（從 Pod 日誌看 `StartOutputRail`），不驗「回應內容」。這是選項 C，
判據較弱 —— 只能證明規則被觸發，不能證明客戶端拿不到原始內容。
