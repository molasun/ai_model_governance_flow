# Phase 2 · 切片 A（deploy-staging）驗證

> 對象：`phase2-staging` pipeline 的第一個切片 —— 把已批准的模型部署到 `ai-staging`。
> 切片 B（授權）/ C（benchmark）/ D（registry）尚未接上，不在本文件範圍。

## 1. 這切片要證明什麼

| # | 要證明 | 為什麼重要 |
|---|---|---|
| 1 | 同一支 `deploy-model` 能靠參數部署到 `ai-staging` | 避免為 staging 複製一份 Task（兩份遲早分歧） |
| 2 | 資源規格可由參數控制（replicas / cpu / memory） | staging 與沙箱規格不同；也是 GPU advisor `rightsize` 的落點 |
| 3 | **不自動拆除** | staging 要能持續被評測；`run-teardown=false` 時連 finally 也不動手 |
| 4 | 審計包 `stage=staging` | 與 Phase 1 的 bundle 區分，避免混淆兩階段證據 |

## 2. L1（維護者本機，已移出 repo）

L1 契約測試（deploy-resources / pipeline-refs / bridge-render）已移到
`local-validation/`，不在 repo。本文件只保留叢集/L2 驗證步驟。

判據：

| 情形 | 期望 |
|---|---|
| 參數全空 | `replicas=1`、`cpu 100m/500m`、`memory 256Mi/512Mi`（M1/M2/M3 既有行為不變） |
| 參數全指定 | 渲染出指定值，且 YAML 合法 |
| 只指定 replicas | 其餘仍是預設（不會「改一項整組跑掉」） |

## 3. L2（叢集）

### 3.1 前置

```bash
cd pipeline/50-phase2-staging
oc apply -f rbac-staging.yaml                                   # 建 ns + Role/RoleBinding
oc apply -f ../10-phase1-sandbox/teardown-task.yaml             # finally 用到
oc apply -f ../40-phase1-full/upload-run-bundle-task.yaml
oc apply -f phase2-staging-pipeline.yaml

oc get ns ai-staging --show-labels
# 期望含 maas.opendatahub.io/gateway-access=true
```

### 3.2 觸發

```bash
oc create -f pipelinerun.yaml
oc get pr -n modelops-pipelines -w
```

### 3.3 判據

| 檢查 | 期望 | 指令 |
|---|---|---|
| 部署就緒 | `Ready=True` | `oc get llminferenceservice -n ai-staging` |
| 副本數 | 等於 `replicas`（預設 1） | `oc get deploy -n ai-staging` |
| 明文橋 | `<model>-http-bridge` 的 Deployment 可用 | `oc get deploy,svc -n ai-staging` |
| 沙箱未受影響 | `ai-sandbox` 內無此模型 | `oc get llminferenceservice -n ai-sandbox` |
| **不自動拆除** | run 結束後模型仍在，`cleanup.status=skipped` | `oc get pr ... -o jsonpath='{.status.results}'` |
| 審計包 | `stage=staging`、`cleanup.note` 說明「依參數保留」 | S3 `runs/<model>/<run>/bundle.json` |
| **審計包路徑含模型名** | `bundle-uri` **不得**出現 `runs/unknown/` | `oc get pr ... -o jsonpath='{...results}'`（2026-11-18 首次跑踩到：Pipeline 沒傳 `model-name`） |

`run-teardown=false`（本切片預設）時的 pipeline results 期望：

```
model-url          = http://<model>-http-bridge.ai-staging.svc.cluster.local:8080
model-url-cluster  = https://<model>-kserve-workload-svc.ai-staging.svc.cluster.local:8000
cleanup-status     = skipped
bundle-uri         = s3://modelops-artifacts/runs/<model>/<run>/
```

### 3.4 反向驗證（可選，5 分鐘）

把 `run-teardown` 改成 `"true"` 再跑一次，期望：

- `cleanup-status=torn-down`
- `ai-staging` 內模型與橋都被刪除

這條用來證明「保留」不是因為拆不掉，而是參數要求保留。

## 3.5 切片 B：授權（`grant-model-access`，#11）

### L1（維護者本機）

L1 契約測試（8 項：user/group、空 subjects、不合規 ns、不支援前綴、ns 不存在、RoleBinding 內容）
已移到 `local-validation/`，不在 repo。

四條紅線（錯了代價最高，因為這是唯一給人權限的 Task）：

| 紅線 | 行為 |
|---|---|
| 命名空間不是 `ai-*` | **拒絕**（避免手滑授權到 `llm` / `models-as-a-service`） |
| `subjects` 為空 | **什麼都不做**（`grants-created=0`），不退化成「授權給所有人」 |
| 不支援的前綴（`user:` / `serviceaccount:`） | 明確失敗，不猜語義 |
| 權限範圍 | 預設 `modelops-model-viewer`（只讀 LLMInferenceService / Service / Pod 狀態）；`delete rolebindings` 刻意不給 pipeline（收回授權要人做） |

**為什麼不用內建 `view`**：`view` 是命名空間級的大禮包（幾乎所有資源的讀取面）。
`modelops-model-viewer`（`rbac-model-viewer.yaml`）只給三件事，且**刻意排除**：

| 不給 | 原因 |
|---|---|
| `pods/log` | 日誌可能含 prompt 與模型輸出（敏感內容），屬維運權限 |
| `secrets` | 連元資料都不給 |
| `deployments` | KServe 自管的副本，使用者不需直接操作 |

> ⚠️ 這是**控制面**權限，不是資料面隔離 —— 能否呼叫 `/v1/completions` 由網路與 Phase 3 網關
> （AuthPolicy + API key + Subscription）決定。

驗證時的兩個容易誤判（2026-11-18 實測）：

1. **`oc auth can-i get pods/log` 問的不是子資源**：`can-i` 的參數支援 `TYPE/NAME`，
   這行會被解析成「get 一個叫 `log` 的 Pod」。子資源要寫
   `oc auth can-i get pods --subresource=log`（預期 `no`）；
   `--subresource=exec` 同理（預期 `no`）。
2. **`can-i --list` 會混入平台的預設授權**：本叢集對 `system:authenticated` 另有
   `lmevaljobs`（create/delete）、`network-attachment-definitions`（CRUD）等授權。
   那些不是本角色給的 —— 判讀時只找 `pods` / `services` / `llminferenceservices` 三行，
   其餘屬平台基線（要收緊得改 RHOAI 的預設 ClusterRoleBinding，不在本切片範圍）。

### L2

```bash
oc apply -f rbac-model-viewer.yaml           # 最小控制面角色（ClusterRole，一次即可）
oc apply -f rbac-staging.yaml                # 已含 rolebindings 的 create/update
oc apply -f grant-model-access-task.yaml
oc apply -f phase2-staging-pipeline.yaml
# pipelinerun.yaml 填 access-subjects: "alice,group:ml-reviewers"
oc create -f pipelinerun.yaml
```

| 檢查 | 期望 |
|---|---|
| results | `access-grants=2`、`access-binding=opt-125m-sim-access` |
| RoleBinding | `oc get rolebinding opt-125m-sim-access -n ai-staging -o yaml`，subjects 為 `User/alice` + `Group/ml-reviewers` |
| 被授權者可讀 | `oc auth can-i get llminferenceservices -n ai-staging --as alice` → `yes` |
| 未授權者仍被拒 | `oc auth can-i get llminferenceservices -n ai-staging --as mallory` → `no` |
| 空 subjects | `access-grants=0`、`access-status=skipped`、**沒有** RoleBinding 被建立 |

## 3.6 切片 C：基準測試（`benchmark-guidellm`，#12）

### 接法

```
deploy-staging → grant-access → benchmark（target-url = deploy-staging.results.model-url）
check-evalhub（token 預檢，與 phase1-full / model-eval 共用）
finally: teardown-fallback + upload-run-bundle（stage=staging）
```

### 三個刻意的決定

| 決定 | 理由 |
|---|---|
| `benchmark-required=false` | 模擬器數字無參考價值，先當鏈路冒煙；真模型上線再改 `true` |
| `benchmark-id=auto` | 讓 Task 向 EvalHub 查可用 benchmark；查不到再用具體 id |
| **finally 不引用 `tasks.benchmark.results.*`** | benchmark 帶 `when`，被跳過時結果不存在 → finally 的 Task 會跟著被 Tekton 跳過（已知坑 #4 的變形）。數字改由 workspace 的 `benchmark.json` 取得 |

### L2 判據

| 檢查 | 期望 | 怎麼看 |
|---|---|---|
| `benchmark` TaskRun | `Succeeded`（非阻斷模式下 state 可能是 error，但 Task 不失敗） | `oc get taskrun -l tekton.dev/pipelineTask=benchmark` |
| **端點來源** | `pipeline`（不是 `auto:*`） | benchmark 日誌 `端點來源 : pipeline` |
| 受測端點 | 等於 `deploy-staging` 的 `model-url`（明文橋） | 日誌 `端點 : http://…-http-bridge.ai-staging…:8080` |
| bundle 的 `benchmark` 段 | 有 `state`、`output_tokens_per_second`、`report_uri` | S3 `runs/<model>/<run>/bundle.json` |
| `benchmark.source` | `workspace`（表示讀到 `benchmark.json`，不是走參數 fallback） | 同上 |
| token 失效時 | `check-evalhub` 5 秒失敗、benchmark 不執行 | `token-status=invalid` |

### 首次跑的兩個實測坑（2026-11-19）

| 現象 | 真相 | 對策 |
|---|---|---|
| job 連續 10 分鐘 `state=pending phase=n/a` | 不是排程失敗，是 adapter 鏡像冷拉：`quay.io/evalhub/community-guidellm:v0.5.4` 約 **7.4 GB**，實測 **3m59s** | `bench-timeout-minutes` 預設提到 **20**；觀察用 `oc get events -n evalhub --sort-by=.lastTimestamp \| tail` 看 `Pulling/Pulled` |
| Task 日誌 `查不到 /v1/models（HTTP 000）curl: (28) ... 30000ms` | 探測當下 KServe pod 正在滾動/重啟（`RESTARTS=1`），橋的上游握手掛住 → 單次探測誤判 | 探測改 **3 次重試、間隔 5s**；橋的上游連線超時 30s→10s，並在連上時印 `upstream ok` |

判讀提示：**橋本身是好的**（`oc run … curl http://…-http-bridge:8080/v1/models` 回 200、`endpoints` 有 IP 時），
`HTTP 000` 幾乎都是上游一瞬間不可用，不要急著改橋。

## 3.7 切片 D：註冊回 Model Registry（`register-model`，#13）

### 為什麼是「記錄」而不是「門禁」

Registry 只負責把**已經發生的判定**寫進去，不重新判斷好壞。否則 Registry 會變成第二個真相來源，
和 GATE1/GATE2/approval 的結論打架時無從判斷誰對。

### 三個設計點

| 設計 | 理由 |
|---|---|
| 數字從 `benchmark.json` 讀，不用 `tasks.benchmark.results.*` | benchmark 帶 `when`，被跳過時 result 不存在，引用它會讓 register 一起被跳過（坑 #4） |
| Registry 不可用 → 降級 `shadow`（寫 `registry-record.json` 進審計包） | 鏈路先通，等 Registry 就緒再回填；`registry-required=true` 才硬失敗 |
| 冪等鍵 = `model-name` + `version`（預設 run-id） | 重跑同一條 run 只更新，不產生第二個 model version |
| **證據放 `description`，不用 `customProperties`** | 這版 Registry（v1alpha3）對 `customProperties` 的形狀要求與公開文件不同：`{"string_value":…}`、`{"stringValue":…}`、`{"metadataType":…}` 三種都回 400「metadataType not found」（2026-11-19 實測）。改用 `key=value` 串，欄位保證接受且證據不丟，代價是不可查詢 |

### L1（維護者本機）

L1 契約測試（6 項：全新建 / 重跑更新 / 401 降級 / 000+required 硬失敗 / 無評測資料 / shadow 記錄內容）
已移到 `local-validation/`，不在 repo。

### 依賴（已確認存在，2026-11-19）

```bash
oc get svc -n rhoai-model-registries
# NAME            TYPE        CLUSTER-IP      PORT(S)
# user-registry   ClusterIP   172.31.67.236   8443/TCP
oc get crd | grep modelregistr
# modelregistries.modelregistry.opendatahub.io
```

### L2 判據

| 檢查 | 期望 |
|---|---|
| `register-model` TaskRun | `Succeeded` |
| `registry-status` | `registered`（首次）或 `updated`（重跑） |
| Registry 條目 | `customProperties` 有 `run_id` / `benchmark_tps` / `benchmark_uri` / `gate_result` / `approval_decision` |
| `bundle.registry` | `status`、`model_id`、`version`、`record=registry-record.json` |
| 重跑同一條 run | `status=updated`，Registry 不新增第二個 version |
| Registry 不可用時 | `status=shadow`、run 不失敗、`registry-record.json` 隨審計包上傳 |

### 實測結果（2026-11-19）

```
== 註冊：ai-staging/opt-125m-sim（version=v1）==
  registered_model id : 3
OK: 已建立 version v1（id=4）
```

重跑（冪等 + PATCH）：

```
  registered_model id : 3
OK: 已更新 version v1（id=4）      ← id 不變 = merge 更新，不是重建
```

最終 `registry-record.json`（證據齊備）：

```json
{"status":"updated","model":"opt-125m-sim","version":"v1",
 "run_id":"phase2-staging-run-7xsxp","phase1_run_id":"phase1-full-run-qz26x",
 "registered_model_id":"3","gate_result":"passed","approval_decision":"approved",
 "benchmark":{"state":"completed","output_tokens_per_second":"143.67",
              "requests_per_second":"1.1076","mean_ttft_ms":"26.8","report_uri":"s3://…/7xsxp/"}}
```

四段證據（掃描 → 紅隊 → 審批 → 評測）都可從 Registry 條目追回；原始檔案在
`s3://modelops-artifacts/runs/opt-125m-sim/<phase1-run>/`（Phase 1）與 `<run>/`（Phase 2）。

> **歷史保留的取捨**：用 `model-version=v1` 時每次 run 會覆寫同一筆，Registry 只看得見最新一次；
> 歷次演變要回到各自的 S3 bundle。需要「每 run 一筆」就把 `model-version` 留空（改用 run-id）。

| 坑 | 現象 | 修法 |
|---|---|---|
| name 過濾不精確 | `?name=<model>` 會回**其他模型**；實測回應同時含 `opt-125m-smoke`(id=1) 與目標(id=3)，舊寫法抓第一個 `id` → 版本掛到錯的模型 | 先按物件切開（`},{` → 換行）再挑「name 相符那一筆」的 id（`pick_id_by_name`）；model 與 version 兩處都用它。L1 加「多筆時挑對目標」「別名條目不可沿用」 |
| `PUT` / `DELETE` 都不支援 | 重跑同一 version 回 **405**；連 `DELETE /registered_models/{id}` 也 405 —— 這版 REST 沒有刪除端點 | 更新改用 **PATCH（merge-patch）**：實測 `200`、version id 不變（`id=4` 仍是 4），代表是合併更新而非重建。PATCH 也失敗時記 `status=unchanged` 並**照常成功** |
| 「移除」= Archive，不是刪除 | UI 只有 kebab → `Archive model`（且要先歸檔底下的 version 才可點）；`state` 是 `LIVE` / `ARCHIVED` | 本 Task **只寫不刪**，與 Registry 的軟刪除模型一致；未來要下架再加 `state` 參數（PATCH） |
| `customProperties` 不可用 | 三種形狀都 400 `metadataType not found` | 證據改寫進 `description`（`[staging] run_id=… gate=… tps=…`） |

**狀態語義的現實**：Registry `v1alpha3` 的 model version 只有 `LIVE` / `ARCHIVED`，**沒有** `PRODUCTION-READY`
這個列舉值（原 PLAN 的寫法是概念性的）。本專案的做法是：狀態一律 `LIVE`，而「已通過哪些 Gate」以
`description` 內的 `gate=` / `approval=` / `benchmark_state=` 表達。若日後 Registry 支援自訂狀態，再切換。

## 3.9 交接校驗：`verify-handoff`（晉級憑據）

### 解決什麼

Phase 2 原本靠人從 Phase 1 的 bundle **手抄** `phase1-run-id` / `gate-result` / `approval-decision`。
那是全鏈唯一「人可能抄錯」的環節，而且抄錯沒有任何機制能發現（把 rejected 抄成 approved，Registry 照收）。

現在：

```
Phase 1 尾端 → handoff.json（model / phase1_run_id / gate_result / security / approval / bundle_uri）
Phase 2 起點 → verify-handoff 取回並逐項比對 → handoff-verified.json + 傳值給 register
```

### 判據（違反任一項即擋在部署之前）

| 項 | 條件 |
|---|---|
| model | 交接檔的 `model` 必須等於本次 `model-name` |
| run-id | 交接檔的 `phase1_run_id` 必須等於指定的 `phase1-run-id` |
| GATE1 | `gate_result == passed` |
| 審批 | `approval.decision == approved` |
| 審批人 | `require-human-approver=true` 時，`approver` 不能是 `auto-approve`/空（測試捷徑的 decision 也是 approved，不區分就等於「自動批准偽裝成人批准」） |
| GATE2 | `security.pass` 不能是 `false`（`null` = 沒跑，交由 Phase 1 的 `security-required` 決定） |

`handoff-required` 只控制「**取不到交接檔**」時的行為：

| 情況 | required=false | required=true |
|---|---|---|
| 沒給 `phase1-run-id` | `verified=false`，繼續 | 失敗 |
| S3 取不到檔 / 無憑證 | `verified=false`，繼續 | 失敗 |
| 有檔但校驗不過 | **一律失敗**（有沒有 required 都一樣） | 失敗 |

### L1（維護者本機）

L1 契約測試（12 項：正常 / GATE1 failed / rejected / GATE2 pass=false / model 不符 /
run-id 不符 / 無檔(非必要) / 無檔(必要) / 未給 run-id / auto-approve 兩式 / 真人審批）
已移到 `local-validation/`，不在 repo。

### 實測（2026-11-19）

**正向**（Phase 1 run `q6knt`，`handoff.json` 內容完整）：

```
== 交接校驗：phase1-full-run-q6knt ==
  gate        : passed
  approval    : approved
  security    : pass=true asr=0
交接校驗通過：gate=passed approval=approved security_pass=true asr=0
```

`handoff.json` 實例：

```json
{"schema":"modelops.handoff/v1","model":"opt-125m-sim","phase1_run_id":"phase1-full-run-q6knt",
 "gate_result":"passed",
 "scans":{"report_uri":"s3://…/scans/opt-125m-sim/20261119T093845Z/","critical":"10","high":"157","waiver_applied":"WAIVER-2026-011"},
 "security":{"state":"completed","pass":true,"attack_success_rate":0,"asr_source":"metrics.attack_success_rate","evidence_uri":"s3://…/security/opt-125m-sim/phase1-full-run-q6knt/"},
 "approval":{"decision":"approved","approver":"auto-approve"},
 "bundle_uri":"s3://modelops-artifacts/runs/opt-125m-sim/phase1-full-run-q6knt/"}
```

**反向**（把 `phase1-run-id` 改成不存在的名字）：

```
== 交接校驗：phase1-full-run-doesnotexist ==
ERROR: 取不到 s3://…/phase1-full-run-doesnotexist/handoff.json（mc: Object does not exist.）
```

→ 在 **deploy 之前**就失敗，`deploy-staging` 的 TaskRun 根本沒建立：**沒有據，進不了 staging 的門**。

> 這次也暴露一個治理洞：`auto-approve` 的 decision 同樣是 `approved`，
> 若不檢查 `approver`，測試捷徑會被當成「人批准」帶進 staging。已加 `require-human-approver`。

### L2 判據

| 檢查 | 期望 |
|---|---|
| `verify-handoff` TaskRun | `Succeeded`（有 handoff 且通過） |
| pipeline result `handoff-verified` | `true` |
| 日誌 | `gate : passed` / `approval : approved` / `交接校驗通過…` |
| staging bundle | 有 `handoff` 段（`verified`、`phase1_run_id`、`handoff_uri`），且 `files` 含 `handoff.json`、`handoff-verified.json` |
| Registry 描述 | 含 `phase1_verified=true` |
| 故意把 `phase1-run-id` 改成不存在的 run | `handoff-required=true` 時 5 秒失敗、deploy 未執行 |

## 4. 已知限制（切片 A 刻意不處理）

| 限制 | 說明 | 何時處理 |
|---|---|---|
| 沒有 GATE 證據 | staging bundle 的 `gate` / `security` 段為空 —— 證據在 Phase 1 的 run bundle | 切片 D（registry）會把兩份 URI 串起來 |
| 打明文橋 | EvalHub 的 benchmark 同樣驗不了 service-ca 憑證 | Phase 2 引入受信憑證後改 `url-preference=cluster` |
| 無授權 | 尚未建 RoleBinding 給使用者（切片 B） | 切片 B |
| 無 Registry | 狀態還沒寫回 Model Registry（切片 D） | 切片 D |
