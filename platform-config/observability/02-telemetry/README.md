# 02-telemetry/ — Gateway 遙測（**參考用，不要 apply**）

本目錄的兩個資源由 RHOAI 的 `maas-controller` 在 **`spec.telemetry.enabled: true`** 時自動建立，
不是本專案交付的清單。保留它們只是為了「知道 operator 會建出什麼」，方便對照與排障。

| 檔案 | operator 建立的資源 | 作用 |
|------|--------------------|------|
| `gateway-telemetry-policy.yaml` | `TelemetryPolicy maas-telemetry`（`openshift-ingress`） | 為 Gateway 指標加上 `model` / `subscription` 等標籤 |
| `istio-gateway-telemetry.yaml` | `Telemetry latency-per-subscription`（`openshift-ingress`） | 為 `REQUEST_DURATION` 加上 `subscription` tag |

## 啟用方式（patch tenant，不 apply 本目錄）

```bash
# RHOAI 3.5+
oc patch maastenantconfig default-tenant -n models-as-a-service \
  --type=merge -p '{"spec":{"telemetry":{"enabled":true}}}'

# RHOAI 3.4
oc patch tenant default-tenant -n models-as-a-service \
  --type=merge -p '{"spec":{"telemetry":{"enabled":true}}}'
```

## 可選維度（MaasTenantConfig / Tenant CRD）

| 欄位 | 預設 | 說明 |
|------|------|------|
| `captureModelUsage` | `true` | 指標帶模型名稱 |
| `captureOrganization` | `true` | 組織 ID / 成本中心 |
| `captureUser` | `false` | 使用者 ID（opt-in，有 GDPR 顧慮） |
| `captureGroup` | `false` | 群組歸屬 |

> 這裡只產生**指標**；要保留逐筆呼叫記錄（可查詢的日誌）仍需 `../01-usage-logging` 的 LokiStack。
