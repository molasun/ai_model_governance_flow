# 多 Gateway 配置指引（選配）

## 0. 驗證結論

**MetalLB L2 下「多池 + 多 Gateway 各用各的 IP」驗證可行**

| 環節 | 結論 |
|---|---|
| 多 IPAddressPool（各自 `serviceAllocation` 隔離） | ✅ 可行 |
| 多 L2Advertisement（各自宣告自己的池） | ✅ 可行 |
| 多 Gateway（共享同一個 GatewayClass） | ✅ 可行 |
| 多 Gateway 各自獨立 IP / hostname / 流量 | ✅ 可行 |
| **單一 hostname 的多節點高可用** | ❌ L2 做不到（需 BGP） |

> ⚠️ 邊界：L2 模式每個 VIP 同一時刻只綁單一節點（leader election），
> 這是「多入口隔離」而非「橫向擴容」。要同域名多節點 ECMP 請改用 **BGP 模式**。

---

## 1. 原理：多 Gateway 靠什麼隔離

三個層次各司其職：

```
IPAddressPool    → 以 serviceAllocation 鎖定「哪個 Gateway 的 Service 能領這個池的 IP」
L2Advertisement  → 以 ipAddressPools 宣告「這個池由哪組節點宣告」
Gateway          → 獨立 name / hostname / parametersRef，共享 GatewayClass
```

**關鍵：`serviceAllocation.serviceSelectors` 用 label 精準鎖定**，與現有 `maas-pool` 同構：

```yaml
serviceAllocation:
  namespaces:
    - openshift-ingress
  serviceSelectors:
    - matchLabels:
        gateway.networking.k8s.io/gateway-name: obs-gateway   # ← 只有這個 Gateway 的 Service 能領
```

這個 label 由 OpenShift Gateway Controller **自動打**在 Gateway 產生的 Service 上
（實測 key 為 `gateway.networking.k8s.io/gateway-name`，值 = Gateway 名）。

---

## 2. 資源清單（`platform-config/gateway-extra/`）

| 檔案 | 資源 | 用途 |
|---|---|---|
| `ipaddresspool.yaml.tmpl` | `IPAddressPool/obs-pool` | 獨立位址段，`serviceAllocation` 鎖定 obs-gateway |
| `l2advertisement.yaml` | `L2Advertisement/obs-advertisement` | 只宣告 obs-pool |
| `gateway-resources.yaml` | `ConfigMap/obs-gateway-options` | istio-proxy 2Gi（wasm-shim 需要） |
| `gateway.yaml.tmpl` | `Gateway/obs-gateway` | 第二個 Gateway，獨立 hostname |
| `route.yaml.tmpl` | `Route/obs-gateway-https` | obs.<domain> → obs-gateway Service |

設計要點：

1. **不新建 GatewayClass**：複用 `openshift-default`（平台級資源），第二個 Gateway 只是多一個實例。
2. **獨立 ConfigMap**：`obs-gateway-options` 不能共用 `maas-gateway-options`
   （多 Gateway 引用同一 ConfigMap 會衝突）。
3. **獨立 L2Advertisement**：每個池要有明確宣告者，未來可各自加 `nodeSelectors`。

---

## 3. 執行步驟

### 3.1 決定 IP 段

```bash
# 看現有 maas-pool 的網段，取「同網段、不重疊」的一段
oc get ipaddresspool maas-pool -n metallb-system -o jsonpath='{.spec.addresses}{"\n"}'
# 例：["10.10.10.13"] → obs-pool 取 10.10.10.16-10.10.10.18
```

> L2 硬限制：IP 必須與 node InternalIP 同 L2 網段，否則 MetalLB 無法宣告。

### 3.2 環境變數

```bash
export OBS_IP_RANGE="10.10.10.16-10.10.10.18"     # ← 依 3.1 決定
export OBS_HOSTNAME="obs.$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')"
export CERT_NAME="$(oc get ingresscontroller default -n openshift-ingress-operator -o jsonpath='{.spec.defaultCertificate.name}')"
CERT_NAME="${CERT_NAME:-router-certs-default}"
```

> ⚠️ `CERT_NAME` 務必用**實際值**。本叢集 obs-gateway 用的是 `cert-manager-ingress-cert`，
> 不是 maas 的 `router-certs-default`——填錯會卡在憑證不存在。

### 3.3 套用（順序不可顛倒）

```bash
cd platform-config/gateway-extra

# 1) IP 池 + L2 宣告
sed "s|\${OBS_IP_RANGE}|${OBS_IP_RANGE}|g" ipaddresspool.yaml.tmpl | oc apply -f -
oc apply -f l2advertisement.yaml

# 2) istio-proxy 資源 ConfigMap
oc apply -f gateway-resources.yaml

# 3) 等 Service 拿到 IP
oc apply -f gateway-resources.yaml  # 已存在，冪等
# 先建 Gateway 讓 Controller 產生 Service，但不要急著判定 Programmed
sed -e "s|\${OBS_HOSTNAME}|${OBS_HOSTNAME}|g" -e "s|\${CERT_NAME}|${CERT_NAME}|g" \
    gateway.yaml.tmpl | oc apply -f -

# 4) 等 Service EXTERNAL-IP 出現（非 <pending> 狀態）
oc get svc obs-gateway-openshift-default -n openshift-ingress -w
#   → 看到 10.10.10.16 即代表 MetalLB 已分配

# 5) 若 Gateway Programmed=False（AddressNotAssigned），重建 Gateway 讓 pilot 重新解析
oc get gateway obs-gateway -n openshift-ingress -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}{"\n"}'
#   若為 False：見 §5 的「重建 Gateway」步驟

# 6) Route（等 Gateway Programmed 後）
oc wait --for=condition=Programmed gateway/obs-gateway -n openshift-ingress --timeout=300s
sed "s|\${OBS_HOSTNAME}|${OBS_HOSTNAME}|g" route.yaml.tmpl | oc apply -f -
```

---

## 4. 驗證

```bash
# IP 分離：兩個 Service 各有獨立 EXTERNAL-IP，不重疊
oc get svc -n openshift-ingress | grep -E 'maas-default-gateway|obs-gateway'

# 兩個池各就各位
oc get ipaddresspool -n metallb-system

# Gateway / Route 狀態
oc get gateway obs-gateway -n openshift-ingress -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}{"\n"}'  # → True
oc get route obs-gateway-https -n openshift-ingress -o jsonpath='{.status.ingress[0].conditions[?(@.type=="Admitted")].status}{"\n"}'  # → True

# 網路層直連 VIP（期望 404 = 有回應，代表流量到達 Gateway，只是尚無路由）
oc run ping-$RANDOM -n default --rm -it --restart=Never --image=curlimages/curl -- \
  sh -c "curl -sk -m 5 -o /dev/null -w 'obs=%{http_code}\n' http://10.10.10.16/"
# → obs=404 即代表 VIP 網路層通、流量到達 istio-proxy
```

驗證通過判據：
1. obs Service 拿到獨立 EXTERNAL-IP（不與 maas 衝突）
2. `Gateway obs-gateway` Programmed=True
3. `Route obs-gateway-https` Admitted=True
4. 直連 VIP 回 404（有響應，非 000 連線失敗）

---

## 5. 常見問題

### 問題 1：`Programmed=False` + `AddressNotAssigned`（最關鍵）

**症狀**：Gateway 建立後立即 `Programmed=False`，message 為
`Failed to assign to any requested addresses: no instances found for hostname "obs-gateway-openshift-default.openshift-ingress.svc.cluster.local"`。

**根因**：pilot-discovery（OpenShift Gateway Controller 的 istio 實現）在 Gateway 建立的**當下**
解析 Service hostname 找 instance，但此時 Service 尚未拿到 IP（MetalLB 分配有延遲）→ 解析失敗 →
**緩存了失敗結果**。之後即使 Service 拿到 IP、Endpoint 就緒、Pod Running，pilot 也不重新評估。

**診斷證據**（本集群實測）：
```
Service EXTERNAL-IP = 10.10.10.16        ✅ 有
Service annotation = metallb.io/ip-allocated-from-pool: obs-pool   ✅ 有
Service status.loadBalancer.ingress = 10.10.10.16   ✅ 有
EndpointSlice = 就緒                         ✅ 有
Pod istio-proxy = Running                    ✅ 有
直連 VIP = 404（有響應）                     ✅ 網路層通
```
→ 所有層都正常，唯獨 pilot 的「no instances」判斷沒刷新。

**解法**：等 Service 拿到 IP 後，**刪掉 Gateway 再重建**，讓 pilot 重新走一遍地址解析：

```bash
oc delete gateway obs-gateway -n openshift-ingress
sleep 5
sed -e "s|\${OBS_HOSTNAME}|${OBS_HOSTNAME}|g" -e "s|\${CERT_NAME}|${CERT_NAME}|g" \
    gateway.yaml.tmpl | oc apply -f -
# 這次 Programmed 應立即 True（Service 已就緒）
```

### 問題 2：`CERT_NAME` 不能照抄 maas

maas 用 `router-certs-default`，但本集群 obs-gateway 實際用 `cert-manager-ingress-cert`
（cert-manager 簽發）。照抄會讓 Gateway 因憑證 Secret 不存在而卡住。
務必以 `oc get ingresscontroller default -n openshift-ingress-operator` 的實際值為準。

### 問題 3：診斷時別用 `deployment/speaker`

MetalLB speaker 是 **DaemonSet**，不是 Deployment。`oc logs deployment/speaker` 會報 NotFound。
正確：`oc logs -n metallb-system ds/speaker`。

### 問題 4：`oc run --rm -it` 在 `openshift-ingress` 可能超時

`openshift-ingress` 命名空間有調度限制，探測 Pod 常 `timed out waiting for the condition`。
改用 `default` 或其他普通命名空間跑探測 Pod。

### 問題 5：直連 VIP 回 404 是「正常」，不是失敗

`curl http://10.10.10.16/` 回 404 = 有 HTTP 響應 = 流量已到達 istio-proxy，只是尚無 HTTPRoute 匹配。
`000` 才是連線失敗（VIP 沒宣告成功）。**不要用 404 誤判成「VIP 不通」**。

---

## 6. 清理

```bash
oc delete route obs-gateway-https -n openshift-ingress --ignore-not-found
oc delete gateway obs-gateway -n openshift-ingress --ignore-not-found
oc delete configmap obs-gateway-options -n openshift-ingress --ignore-not-found
oc delete l2advertisement obs-advertisement -n metallb-system --ignore-not-found
oc delete ipaddresspool obs-pool -n metallb-system --ignore-not-found
```

---

## 7. 如何讓 MaaS 模型走第二個 Gateway

第二個 Gateway `Programmed=True` 後，可作為模型入口。在模型設定檔指定 `exposure.gateway`：

```yaml
# models/external/<name>.yaml
exposure:
  gateway: obs-gateway           # 預設是 maas-default-gateway
  gatewayNamespace: openshift-ingress
```

`install_model.sh` Step 0 會檢查該 Gateway 是否存在（`Programmed` 由前述步驟保證）。
安裝後會建立 MaaSAuthPolicy + MaaSSubscription，經 Kuadrant 掛到 obs-gateway 上，
`attachedRoutes` 從 0 → 1。

> 前置：obs-gateway 需帶 `security.opendatahub.io/authorino-tls-bootstrap: "true"`
> 註解（模板已含），否則治理鏈（授權/限流）掛不上。

---

## 8. 相關文件

- [`verification.md`](verification.md) — 逐階段驗收手冊（含 §1.1 MetalLB 的 NooBaa 搶 IP 坑）
- [`maas-api.md`](maas-api.md) — MaaS API 表面與 external 模式陷阱
- [`../platform-config/README.md`](../platform-config/README.md) — 平台模組安裝順序
- `platform-config/gateway-extra/` — 本指引對應的資源清單（選配，不納入自動化）
