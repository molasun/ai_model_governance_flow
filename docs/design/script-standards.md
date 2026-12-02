# 腳本註解與文件規範

> 適用範圍：`scripts/` 與 `scripts/Pipeline/` 下的使用者入口 shell 腳本。
> 目的：讓讀者不必讀完整個檔案，就能知道「這支腳本做什麼、怎麼用、依賴什麼、會改什麼」。
> 已套用於所有使用者入口腳本；`scripts/lib/` 是共用模組，不套用入口 header 規則。
> 本文只保留規則與檢查方式；逐支修正不在此記錄，從 git history 查。

## 1. Header 與 README 的分工

| 位置 | 負責 | 不負責 |
|---|---|---|
| 腳本 header | 執行契約：目的、用法、參數、環境變數、依賴、副作用、退出碼、輸出格式 | 長篇背景、判定表、排查故事 |
| `scripts/README.md` | 概念、判定規則、使用範例、排查方式、與其他腳本的關係 | 重複列出所有參數與依賴 |
| `docs/design/` | 為什麼這樣設計、歷史脈絡、跨階段取捨 | 逐行操作指令 |

原則：

- **Header 是 contract；README 是 guide。**
- 同一件事只寫一次；需要時互相連結。
- Header 的「相關文件」指向 README 對應章節。
- README 不再重複 header 的參數表、依賴清單與退出碼。

## 2. Header 必備欄位

每支腳本開頭至少包含：

```text
目的
使用方式
參數
環境變數
依賴（source-time / runtime / optional / global state）
副作用
輸出
退出碼
相關文件
```

### 參數分類

只說明這四類，不逐行註解 local variable：

| 類型 | 說明 |
|---|---|
| CLI 參數 | `--server`、`--token`、`--list`、`--help` |
| 環境變數 | `OC_SERVER`、`OC_TOKEN`、`NO_COLOR` |
| 函式參數 | `func <arg>` 的 `$1`、`$2` |
| 資料格式 | 陣列元素格式、設定檔 schema、分隔符 |

local variable 只在「非顯而易見」時說明，例如快照、暫存檔、計數器。

### 依賴分類

| 類型 | 範例 |
|---|---|
| source-time | `lib/auth.sh`、`lib/k8s-check.sh` |
| runtime commands | `oc`、`awk`、`sed`、`jq` |
| optional | 存在才呼叫的 helper script |
| global state | `CSV_SNAP`、`OPGS`、`TMPKC` |

依賴要寫「哪個函式／哪個變數」，不要只寫「依賴 lib」。

## 3. Function 註解

### 完整契約

```bash
# managed_ns_of <namespace>
# 目的：由 OperatorGroup 的 targetNamespaces 推導 Managed Namespace 顯示字串。
# 參數：$1 = CSV/Subscription 所在 namespace。
# 輸出：stdout；空 namespace → "-"；查無 → "Unknown"；空 targets → "All Namespaces"。
# 依賴：$OPGS、awk、sed、tr。
# 注意：jsonpath 的 targetNamespaces 形如 ["ns1","ns2"]，需同時去掉 [] 與 ""。
# 呼叫者：主檢查迴圈。
managed_ns_of() {
```

### 精簡契約

```bash
# die <message>
# 目的：印出 [FAIL] 並以 1 結束；auth.sh 與參數解析都依賴此函式。
# 參數：$1 = 錯誤訊息。
die() {
```

## 4. 頂層區塊

```bash
# ==== 參數解析 ====
# ==== 顏色與 CLI 前置 ====
# ==== 認證 ====
# ==== 批量快照 ====
# ==== 主檢查迴圈 ====
# ==== 排查提示 ====
# ==== 結論與退出碼 ====
```

每個 banner 下面用 1–3 行寫：

- 目的
- 依賴
- 重要副作用或注意事項

## 5. Inline 註解規則

分成四類：

| 類型 | 處理 |
|---|---|
| 契約型 | 搬到 function / 區塊前 |
| 為什麼（why） | 搬到區塊前；若與單行邏輯強耦合，可在原處留一行 |
| 資料型 | 留在資料列旁，例如 `REQUIRED` 陣列中的 CRD 註解 |
| 安全型 | 留在原處，例如 SIGPIPE + `pipefail`、fail-closed、刪除順序 |

安全型註解的例子：

```bash
# ⚠️ 不要寫 `oc ... | grep -qi`：grep -q 命中即退出 → oc 收到 SIGPIPE →
#    pipefail 讓整條 pipeline 失敗 → 條件永遠不成立。
```

這種註解搬到很遠會失去預警效果。

## 6. 參數驗證

文件寫了參數，就要驗證參數：

- 需要值的選項：`[ $# -ge 2 ] || die "... 需要一個值"`
- 未知選項：`die "未知參數：$1"`
- 互斥或必填組合：在解析後明確檢查
- 不要默默忽略未知參數

套用時至少確認：

- `--server` / `--token` 等必要選項有缺值檢查
- 未知參數直接 FAIL
- `--help` 不需先安裝 `oc` 或完成認證

## 7. 套用規則清單

這一節是每支入口腳本套用時要逐項確認的規則：

### 7.1 Header 與 README

- Header 必須有：目的、使用方式、參數、環境變數、依賴、副作用、輸出、退出碼、相關文件。
- 參數要分類：CLI、環境變數、函式參數、資料格式；不要逐行註解 local variable。
- 依賴要寫到函式／變數層級，例如 `lib/auth.sh` 的 `oc_login_required`，不要只寫「依賴 lib」。
- `--help` 必須在認證、`oc`、platform-config、暫存目錄之前就能執行。
- README 只留概念、判定、範例、排查；參數、依賴、退出碼以 header 為準。
- 不要在 README 或 header 累積逐支修正歷史；背景留在 `docs/design/`。

### 7.2 參數契約

- 需要值的選項：`[ $# -ge 2 ] && [ -n "$2" ] || die "... 需要一個值"`。
- 未知選項／未知子命令：直接 FAIL，不默默忽略。
- 多餘位置參數：明確 FAIL；`--list` 這類唯讀模式不接收額外參數。
- 數值參數：驗證為整數或允許的浮點格式；`--upto`、`--keep`、`--repeat`、`--retries`、`--older-than` 都要有範圍或格式檢查。
- 必填組合：例如 `--server` / `--token`、`create` 的 `--subscription`、`revoke` 的 `--id`，在解析後明確檢查。
- 空字串視同未提供；`TOK` 空字串視同未登入。
- 文件寫了哪些參數，程式就要驗證哪些參數。

### 7.3 失敗與退出碼

- 任何 `oc apply`、`oc delete`、`oc label`、`oc annotate` 失敗都不可緊接著印 PASS；用 `|| die` 或明確的錯誤分支。
- 查詢失敗 ≠ 查無資源。破壞性流程遇到查詢失敗要中止，不可把空清單當成「全部可刪」。
- 5xx／000／非預期狀態不可記成成功；需要嚴格驗證的流程用 `require-*-verified=true` 這類開關。
- 判定函式要回傳退出碼，主流程用 `exit $?`；不要只印 `✗` 卻回傳 0。
- 管理 API、健康檢查、提交失敗使用文件化的退出碼；不要讓不同腳本對同類錯誤用不同語義。
- 刪除與等待類腳本要區分「失敗」「逾時」「skipped」「未驗證」，不要把 skipped 寫成 verified。

### 7.4 暫存、資源與清理

- 暫存檔一律 `mktemp`，`trap` 清除；不要用固定 `/tmp/<name>`。
- 同時清理 `TMPKC`、`TMPAUTH`、rendered manifest、response body 等所有暫存物。
- helper Pod、debug Pod、S3 清理 Pod 使用唯一名稱（`$$` + `$RANDOM`），離開時刪除。
- Pod 卡在 Terminating 時，清理用 `--wait=false --grace-period=0 --force`，避免腳本掛住。
- `--dry-run` 不得建立、修改或刪除任何資源；連 helper Pod 也不該建立。
- 不要將 token 直接放進命令列參數；需要時用 Secret／env，並在文件中標明副作用。

### 7.5 唯讀、刪除與高風險操作

- 刪除類腳本預設 dry-run；真正執行要有 `--apply` 或等價的明確旗標。
- 只刪有 `managed-by` 標籤的資源；遇到其他 owner 要拒絕並中止。
- 無管理標籤的資源需要 `--force`；不可預設接管或刪除。
- 刪除前先確認歸屬標籤查詢成功；查詢失敗不可當成「沒有標籤」。
- Namespace 刪除需要獨立旗標，並警告可能影響同 namespace 的其他模型。
- 清理 S3／PVC／PipelineRun 時，保留數量、時間條件、前綴都要嚴格驗證；`--keep` 必須是非負整數。
- 唯讀腳本要標明是否建立 helper Pod、是否讀取 Secret、是否會留下暫存資源。
- 資源存在不等於功能生效；安全類流程要有負向測試（例如匿名請求必須 401/403）。

### 7.6 環境與硬編碼

- 不要在腳本內寫死示範叢集 URL、模型 ID、namespace 或 registry。
- 可推導的位址從叢集讀（Route、status.url、Service）；推導不到就 FAIL，不要默默用假值。
- 必要環境變數要在使用前檢查非空；選配變數只在功能開啟時檢查。
- 腳本路徑用 `$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)`，不要假設從 repo root 執行。
- 等待上限、重試次數、輪詢間隔要有預設值與數值驗證，並寫進 header。

### 7.7 Pipeline／診斷腳本

- job id／job 前綴只接受一個位置參數；`--foo` 不可被當成 job id。
- 查詢失敗與「沒有 job／沒有 run」要分開處理，且不可自動挑一筆假 job 繼續。
- helper Pod 要等待 Ready、設定 timeout、離開時刪除。
- 診斷腳本可以有 `WARN`，但 `verdict` 失敗（failed／cancelled／指標全 0／ASR 超標）必須回傳非 0。
- 證據收集腳本用 `set -uo pipefail`，不要用 `-e` 中斷整份收集；個別查詢失敗要留下「取不到」而不是空白。
- 不自動 DELETE EvalHub job；太早取消會讓 adapter 後續事件 409。需要取消時由人明確執行。

### 7.8 文件與審計

- Header 是 contract；README 是 guide；`docs/design/` 只放設計理由。
- 新增或移除入口腳本時，更新 `scripts/README.md` 的腳本清單；本文件只維護規則。
- 審計包／輸出檔要記錄可重現的參數、版本、hash、結果與 exit code；不要只記「成功」。
- 已知限制、未實作能力、fail-closed 語義要寫在文件與輸出，不要只留在程式註解。

### 7.9 套用流程

1. 先讀實際行為與退出碼，不先改文件。
2. 補 header 契約，確認 `--help` 不依賴環境。
3. 補參數缺值、未知參數、數值與必填組合檢查。
4. 修失敗語義：apply/delete 檢查、查詢失敗、verdict 退出碼。
5. 檢查暫存檔、helper Pod、trap cleanup。
6. 對刪除／S3／namespace 流程補安全旗標與歸屬檢查。
7. function 契約與頂層 banner。
8. 更新 README，只保留 guide 內容。
9. 執行 `bash -n`、`--help`、缺值、未知參數、`--dry-run`／`--selftest` 或最小驗證。

### 7.10 完成檢查清單

```text
[ ] Header 有目的 / 用法 / 參數 / 環境變數 / 依賴 / 副作用 / 退出碼
[ ] --help 不需要 oc、認證、platform-config 或暫存目錄
[ ] 必填參數、未知參數、多餘參數都有檢查
[ ] 數值／範圍／互斥組合有驗證
[ ] apply/delete 失敗不會印 PASS
[ ] 查詢失敗與空結果分開處理
[ ] verdict／verify 的失敗會反映在退出碼
[ ] 暫存檔用 mktemp + trap
[ ] helper Pod 名稱唯一且會清理
[ ] 刪除類預設 dry-run，具備 --apply／--force 邊界
[ ] 沒有寫死示範 URL／ID／namespace
[ ] function 有契約（trivial 可精簡）
[ ] 主要頂層區塊有 banner
[ ] README 沒有重複 header 的參數與退出碼
[ ] bash -n、--help、缺值、未知參數、dry-run 已驗證
```
