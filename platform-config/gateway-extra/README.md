# gateway-extra：第二個 Gateway（observability 入口）

這個目錄提供「MetalLB L2 下多池 + 多 Gateway 各用各的 IP」的資源範例。

它是**選配能力**，不納入自動化安裝腳本；需要多入口隔離（例如 observability 入口、
staging/prod 分離）時才手動套用。

## 完整指南

套用順序、環境變數、驗證、已知踩坑與模型路由，一律以：

[`../../docs/multi-gateway.md`](../../docs/multi-gateway.md)

為準。不要在這個 README 另外維護一份步驟，避免兩份命令漂移。

## 資源清單

| 檔案 | 資源 | 用途 |
|---|---|---|
| `ipaddresspool.yaml.tmpl` | `IPAddressPool/obs-pool` | 獨立位址段，`serviceAllocation` 鎖定 obs-gateway |
| `l2advertisement.yaml` | `L2Advertisement/obs-advertisement` | 只宣告 obs-pool |
| `gateway-resources.yaml` | `ConfigMap/obs-gateway-options` | istio-proxy 2Gi（wasm-shim 需要） |
| `gateway.yaml.tmpl` | `Gateway/obs-gateway` | 第二個 Gateway，獨立 hostname |
| `route.yaml.tmpl` | `Route/obs-gateway-https` | obs.<domain> → obs-gateway Service |

## 套用前必看

- `CERT_NAME` 必須用叢集實際值，不能直接照抄 `router-certs-default`。
- Gateway 可能先出現 `Programmed=False` / `AddressNotAssigned`；需要等 Service 取得 IP，
  必要時重建 Gateway。
- 直連 VIP 回 `404` 代表網路層已通，不是失敗；`000` 才是連不上。
- L2 只提供多入口隔離，不是同 hostname 的多節點高可用；需要 ECMP 請改用 BGP。

以上細節與完整指令見 [`docs/multi-gateway.md`](../../docs/multi-gateway.md)。

## 清理

```bash
oc delete route obs-gateway-https -n openshift-ingress --ignore-not-found
oc delete gateway obs-gateway -n openshift-ingress --ignore-not-found
oc delete configmap obs-gateway-options -n openshift-ingress --ignore-not-found
oc delete l2advertisement obs-advertisement -n metallb-system --ignore-not-found
oc delete ipaddresspool obs-pool -n metallb-system --ignore-not-found
```
