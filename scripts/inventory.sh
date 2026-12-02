#!/usr/bin/env bash
# inventory.sh — MaaS 治理鏈路的資源／容量盤點（唯讀，不變更既有資源）
#
# 目的：
#   盤點 Operator CSV、operator image、operand pod requests/limits、PVC/PV，
#   以及選配的 image 磁碟佔用與 registry 壓縮大小。
#
# 使用方式：
#   bash scripts/inventory.sh
#   bash scripts/inventory.sh --with-image-size
#   bash scripts/inventory.sh --with-registry-size
#   bash scripts/inventory.sh --with-registry-size --authfile /path/auth.json
#   bash scripts/inventory.sh --filter 'loki|maas|observability'
#   bash scripts/inventory.sh --server https://api.x:6443 --token <tkn> [--insecure]
#   bash scripts/inventory.sh --help
#
# 參數：
#   --with-image-size        另查 image 磁碟佔用；需節點 debug 權限，較慢。
#   --with-registry-size     另查 image 壓縮大小；需本機 skopeo。
#   --authfile <path>        skopeo --authfile；未給時自動從叢集 pull-secret 提取。
#   --filter <regex>         只顯示名稱／namespace 匹配的資源；空 = 全部。
#   --server <url>           Kubernetes API server；優先於 OC_SERVER。
#   --token <token>          API token；優先於 OC_TOKEN。
#   --insecure               跳過 TLS 憑證驗證；僅適用測試／示範叢集。
#   -h, --help               顯示本 header；不做認證。
#   未知參數會 FAIL 並以退出碼 1 結束。
#
# 環境變數：
#   REGISTRY_AUTHFILE        --authfile 的環境變數版本。
#   OC_SERVER / OC_TOKEN     未給 CLI 參數時的認證來源。
#   NO_COLOR                 設為非空值時停用 ANSI 顏色。
#
# 依賴：
#   oc、grep、sed、awk、sort、date、base64、mktemp、rm；
#   選配：skopeo、jq、numfmt。
#
# 副作用：
#   對叢集只做讀取；`--with-image-size` 會用 `oc debug` 建立短命節點 Pod 執行 crictl。
#   可能建立暫存 authfile，trap 於離開時刪除。不變更既有資源。
#
# 退出碼：
#   0 = 盤點完成；1 = 參數錯誤、認證失敗或無法開始。
#
# 相關文件：
#   scripts/README.md 的腳本清單
#   docs/design/script-standards.md
set -uo pipefail

WITH_IMAGE_SIZE=false
WITH_REGISTRY_SIZE=false
REGISTRY_AUTHFILE="${REGISTRY_AUTHFILE:-}"   # skopeo --authfile；留空則自動從叢集 pull-secret 提取
FILTER=""
SERVER="${OC_SERVER:-}"; TOKEN="${OC_TOKEN:-}"; INSECURE=false

# ==== 共用輸出與清理 ====
# step/info/die <message>
# 目的：統一的盤點輸出與失敗出口。
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_PASS=$'\033[0;32m'; C_WARN=$'\033[0;33m'; C_HDR=$'\033[1;36m'; C_RESET=$'\033[0m'
else
  C_PASS=''; C_WARN=''; C_HDR=''; C_RESET=''
fi
step() { printf '\n%b=== %s ===%b\n' "$C_HDR" "$1" "$C_RESET"; }
info() { printf '  %s\n' "$1"; }
die() { echo "[FAIL] $1" >&2; exit 1; }

# cleanup
# 目的：trap EXIT 時刪除 auth.sh 的臨時 kubeconfig 與 inventory 的暫存 authfile。
TMPKC=""; TMPAUTH=""
cleanup() {
  [ -n "$TMPKC" ] && rm -f "$TMPKC"
  [ -n "$TMPAUTH" ] && rm -f "$TMPAUTH"
}
trap cleanup EXIT

# ==== 參數解析 ====
# 目的：解析 CLI；未知參數、缺值與無效 regex 直接 FAIL。
while [ $# -gt 0 ]; do
  case "$1" in
    --with-image-size)    WITH_IMAGE_SIZE=true; shift ;;
    --with-registry-size) WITH_REGISTRY_SIZE=true; shift ;;
    --authfile)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--authfile 需要一個檔案路徑"
      REGISTRY_AUTHFILE="$2"; shift 2 ;;
    --filter)
      [ $# -ge 2 ] && [ -n "$2" ] || die "--filter 需要一個 regex"
      FILTER="$2"; shift 2 ;;
    --server)
      [ $# -ge 2 ] || die "--server 需要一個 URL"
      SERVER="$2"; shift 2 ;;
    --token)
      [ $# -ge 2 ] || die "--token 需要一個 token"
      TOKEN="$2"; shift 2 ;;
    --insecure)           INSECURE=true; shift ;;
    -h|--help)            awk 'NR>1 { if ($0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
    *)                    die "未知參數：$1（用 --help 看用法）" ;;
  esac
done

if [ -n "$REGISTRY_AUTHFILE" ] && [ ! -f "$REGISTRY_AUTHFILE" ]; then
  die "--authfile 指定的檔案不存在：$REGISTRY_AUTHFILE"
fi
if [ -n "$FILTER" ]; then
  printf '' | grep -qE "$FILTER" 2>/dev/null; rc=$?
  [ "$rc" -le 1 ] || die "--filter 不是有效的 regex：$FILTER"
fi

# ==== 認證 ====
# 目的：載入 auth.sh，登入臨時 kubeconfig。
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/auth.sh"
oc_login_required
CLUSTER="$(oc whoami --show-server 2>/dev/null || true)"

# 與 check-operators.sh 的 REQUIRED 清單完全一致的「匹配關鍵字」（只比對 CSV 的 NAME 欄）。
# 注意：關鍵字是「子串」，不是完整名 —— 與 check-operators.sh 的 snap_csv_line 相同語義。
#   cluster-observability-operator → cluster-observability
#   openshift-pipelines-operator-rh → openshift-pipelines
OP_KWS=(cert-manager-operator gitops-operator metallb-operator rhcl-operator
        leader-worker-set loki-operator opentelemetry-operator tempo-operator
        cluster-observability openshift-pipelines rhods-operator)

# op_is_required <csv-name>
# 目的：判斷 CSV name 是否命中本專案 REQUIRED 關鍵字。
# 回傳：0 = 命中；1 = 未命中。
# 依賴：OP_KWS。
op_is_required() {
  local name="$1" kw
  for kw in "${OP_KWS[@]}"; do
    case "$name" in *"$kw"*) return 0 ;; esac
  done
  return 1
}

# op_basename <csv-name> —— 去掉 CSV 名的版本後綴，得到 operator 名（去重鍵）
#   例：rhods-operator.v2.13.0 → rhods-operator
#       cluster-observability-operator.v0.4.1 → cluster-observability-operator
#   規則：剝離最後一個「.v<數字>」段（OLM 的 CSV 名慣例：<operator>.<semver>）。
# 參數：$1 = CSV name。
# 輸出：stdout operator 名。
# 依賴：sed。
op_basename() {
  local n="$1"
  printf '%s' "$n" | sed -E 's/\.v[0-9].*$//'
}

# ── 快照 ───────────────────────────────────────────────────────────
# 排序鍵：phase 為 Succeeded 的排前面（去重時會優先取到 Succeeded 的版本）。
#   做法：抓完後用 awk 在每行前面加排序鍵（Succeeded→0，其餘→1），sort 後剝掉。
#   排序鍵格式：<rank>\t<原始行>；sort 依 rank、再依 NAME 穩定排序，最後 sed 去掉 rank。
CSV_SNAP="$(oc get csv -A --no-headers 2>/dev/null \
  -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,PHASE:.status.phase,VERSION:.spec.version' \
  | awk '{ if ($3=="Succeeded") print "0\t"$0; else print "1\t"$0 }' \
  | sort -t $'\t' -k1,1n -k2,2 \
  | sed 's/^[01]\t//' || true)"

# match_f <text>
# 目的：以 $FILTER regex 過濾文字；空 filter = 全部通過。
# 參數：$1 = 要比對的文字。
# 回傳：0 = 匹配或無 filter；1 = 不匹配。
# 依賴：grep。
match_f() { [ -z "$FILTER" ] && return 0; printf '%s' "$1" | grep -qiE "$FILTER"; }

# ==== 盤點 ====
# 目的：輸出叢集、Operator、Pod、PVC/PV 與選配 image 資訊。
step "0. 叢集與時間"
info "cluster=$CLUSTER"
info "time=$(date '+%Y-%m-%d %H:%M:%S')"

# ═══════════════════════════════════════════════════════════════════
step "1. Operator 清單（CSV 快照：狀態 / 版本 / 來源命名空間）"
printf '%-9s %-38s %-12s %-10s %s\n' "TYPE" "CSV NAME" "PHASE" "VERSION" "NS"
printf '%s\n' "---------------------------------------------------------------------------------------------"
if [ -z "$CSV_SNAP" ]; then
  info "（無 CSV 快照，或查詢失敗）"
else
  # 去重鍵 = operator 名（去掉版本後綴）。同一個 operator 跨 NS 有多份 CSV（版本/來源不同）時
  # 只留一個，優先 Succeeded（與 check-operators.sh 的「優先 Succeeded 取第一個」一致）。
  # 先列「本專案 REQUIRED」operator，再列「其餘（相依）」operator。
  for mode in required rest; do
    # 用關聯式迴圈手動去重：seen 記錄已輸出的 operator 名
    seen=""
    while read -r ns name phase ver; do
      [ -z "$name" ] && continue
      match_f "$name $ns" || continue
      if [ "$mode" = required ]; then
        op_is_required "$name" || continue
      else
        op_is_required "$name" && continue
      fi
      bn="$(op_basename "$name")"
      # 已輸出過此 operator → 跳過（跨 NS 重複）
      printf '%s\n' "$seen" | grep -qxF "$bn" && continue
      seen+="$bn"$'\n'
      if [ "$mode" = required ]; then
        printf '%-9s %-38s %-12s %-10s %s\n' "REQUIRED" "$bn" "$phase" "$ver" "$ns"
      else
        printf '%-9s %-38s %-12s %-10s %s\n' "dep" "$bn" "$phase" "$ver" "$ns"
      fi
    done <<< "$CSV_SNAP"
  done
fi

# ═══════════════════════════════════════════════════════════════════
step "2. Operator 本體 image（從 CSV deployment 規格提取）"
printf '%-36s %s\n' "CSV NAME" "IMAGE"
printf '%s\n' "---------------------------------------------------------------------------------------------"
if [ -z "$CSV_SNAP" ]; then
  info "（無 CSV，略過）"
else
  # 同樣按 operator 名去重（跨 NS 同名 operator 只取一份，優先 Succeeded）
  seen=""
  while read -r ns name phase ver; do
    [ -z "$name" ] && continue
    match_f "$name $ns" || continue
    bn="$(op_basename "$name")"
    printf '%s\n' "$seen" | grep -qxF "$bn" && continue
    seen+="$bn"$'\n'
    imgs="$(oc get csv "$name" -n "$ns" \
      -o jsonpath='{range .spec.install.spec.deployments[*].spec.template.spec.containers[*]}{.image}{"\n"}{end}' 2>/dev/null || true)"
    if [ -z "$imgs" ]; then
      printf '%-36s %s\n' "$bn" "（無 deployment 或無 image 欄位）"
      continue
    fi
    while IFS= read -r img; do
      [ -z "$img" ] && continue
      printf '%-36s %s\n' "$bn" "$img"
    done <<< "$imgs"
  done <<< "$CSV_SNAP"
fi

# ═══════════════════════════════════════════════════════════════════
step "3. Operand Pod 與 requests/limits（相關命名空間）"
# 命名空間：本專案 + operator 相關 + 平台命名空間
NS_LIST="redhat-ods-applications redhat-ods-monitoring redhat-ods-operator \
  redhat-ai-gateway-infra models-as-a-service external-models kuadrant-system \
  openshift-ingress openshift-operators-redhat openshift-cluster-observability-operator \
  minio-dev redis-limitador rhoai-model-registries model-registries-db evalhub"
for ns in $NS_LIST; do
  oc get ns "$ns" >/dev/null 2>&1 || continue
  match_f "$ns" || continue
  printf '\n  [ns=%s]\n' "$ns"
  oc get pods -n "$ns" --no-headers 2>/dev/null \
    -o custom-columns='NAME:.metadata.name,READY:.status.phase,CPU:.spec.containers[0].resources.requests.cpu,MEM:.spec.containers[0].resources.requests.memory' \
    | sed 's/^/    /'
done
info ""
info "CPU/memory requests 加總（按命名空間）："
for ns in $NS_LIST; do
  oc get ns "$ns" >/dev/null 2>&1 || continue
  match_f "$ns" || continue
  cpu="$(oc get pods -n "$ns" -o jsonpath='{.items[*].spec.containers[*].resources.requests.cpu}' 2>/dev/null || true)"
  mem="$(oc get pods -n "$ns" -o jsonpath='{.items[*].spec.containers[*].resources.requests.memory}' 2>/dev/null || true)"
  printf '    %-42s cpu=%s  mem=%s\n' "$ns" "${cpu:-0}" "${mem:-0}"
done

# ═══════════════════════════════════════════════════════════════════
step "4. PVC / PV（容量與 StorageClass）"
printf '%-24s %-28s %-10s %-12s %-16s %s\n' "NAMESPACE" "PVC" "STATUS" "CAPACITY" "STORAGECLASS" "VOLUME(PV)"
printf '%s\n' "---------------------------------------------------------------------------------------------"
oc get pvc -A --no-headers 2>/dev/null \
  -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,STATUS:.status.phase,CAP:.status.capacity.storage,SC:.spec.storageClassName,VOL:.spec.volumeName' \
  | while IFS= read -r line; do
      match_f "$line" || continue
      printf '%s\n' "$line"
    done | sed 's/^/    /'

info ""
info "PV（僅列已綁定且與上列 PVC 相關）："
oc get pv --no-headers 2>/dev/null \
  -o custom-columns='NAME:.metadata.name,CAP:.spec.capacity.storage,SC:.spec.storageClassName,STATUS:.status.phase,CLAIM:.spec.claimRef.namespace/.spec.claimRef.name' \
  | while IFS= read -r line; do
      match_f "$line" || continue
      printf '%s\n' "$line"
    done | sed 's/^/    /'

# ═══════════════════════════════════════════════════════════════════
if [ "$WITH_IMAGE_SIZE" = true ]; then
  step "5. image 磁碟佔用（crictl images；需節點 debug 權限）"
  info "⚠️ 需要 cluster-admin + 節點 debug 權限；每節點各跑一次 crictl images（唯讀）"
  nodes="$(oc get nodes -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)"
  [ -z "$nodes" ] && { info "取不到節點清單 → 略過"; nodes=""; }
  for nd in $nodes; do
    info "[node=$nd]"
    oc debug "node/$nd" -- chroot /host sh -c \
      "crictl images 2>/dev/null | grep -iE 'loki|maas|observability|tempo|otel|opentelemetry|kuadrant|authorino|rhods|postgres|redis|minio|metallb|cert-manager'" \
      2>/dev/null | sed 's/^/    /' || info "    （debug 失敗或無匹配）"
  done
  info "crictl images 的 SIZE 欄 = 解壓後每層磁碟佔用（比 registry 壓縮大小更接近實際）"
else
  step "5. image 磁碟佔用（略過）"
  info "若要查實際磁碟佔用，加 --with-image-size（需節點 debug 權限，跑 crictl images）"
  info "或用 skopeo/crane 查 registry manifest：skopeo inspect docker://<image> | jq '.LayersData[].Size'"
fi

# ═══════════════════════════════════════════════════════════════════
# Step 6：image 壓縮大小（skopeo inspect）
if [ "$WITH_REGISTRY_SIZE" = true ]; then
  step "6. image 壓縮大小（skopeo 查 registry manifest）"
  if ! command -v skopeo >/dev/null 2>&1; then
    info "找不到 skopeo → 略過。請先安裝：https://github.com/containers/skopeo"
  elif [ -z "$CSV_SNAP" ]; then
    info "（無 CSV 快照，略過）"
  else
    # 從叢集 pull-secret 提取憑證（僅當未指定 --authfile）
    AUTHFILE="$REGISTRY_AUTHFILE"
    if [ -z "$AUTHFILE" ]; then
      AUTHFILE="$(mktemp 2>/dev/null || echo /tmp/pullsecret.$$)"
      TMPAUTH="$AUTHFILE"
      if oc get secret pull-secret -n openshift-config -o jsonpath='{.data.\.dockerconfigjson}' 2>/dev/null \
           | base64 -d > "$AUTHFILE" 2>/dev/null; then
        info "已從叢集 pull-secret 提取憑證 → $AUTHFILE"
      else
        rm -f "$AUTHFILE"; AUTHFILE=""; TMPAUTH=""
        info "取不到 pull-secret（無權限？）→ 改用匿名（公共鏡像）"
      fi
    fi

    # 收集 image 清單：按 operator 名去重（跨 NS 同名只取一份），再對 image 本身 sort -u
    imgs="$(seen=""; while read -r ns name phase ver; do
      [ -z "$name" ] && continue
      match_f "$name $ns" || continue
      bn="$(op_basename "$name")"
      printf '%s\n' "$seen" | grep -qxF "$bn" && continue
      seen+="$bn"$'\n'
      oc get csv "$name" -n "$ns" \
        -o jsonpath='{range .spec.install.spec.deployments[*].spec.template.spec.containers[*]}{.image}{"\n"}{end}' 2>/dev/null
    done <<< "$CSV_SNAP" | sort -u)"

    if [ -z "$imgs" ]; then
      info "（無 image 可查）"
    else
      total=0
      printf '%-14s %-72s %s\n' "SIZE" "IMAGE" "LAYERS"
      printf '%s\n' "---------------------------------------------------------------------------------------------"
      while IFS= read -r img; do
        [ -z "$img" ] && continue
        # 剝離可能的前綴（如 docker-pullable://）
        img="${img#docker-pullable://}"
        a=()
        [ -n "$AUTHFILE" ] && a+=(--authfile "$AUTHFILE")
        out="$(skopeo inspect "${a[@]}" "docker://$img" 2>/dev/null || true)"
        if [ -z "$out" ]; then
          printf '%-14s %-72s %s\n' "ERR" "$img" "（無法取得，可能是私有鏡像缺憑證）"
          continue
        fi
        # 加總 LayersData[].size（fallback：Layers[] 只有 digest 無 size）
        sz="$(printf '%s' "$out" | jq -r '[.LayersData[]?.size] | add // 0' 2>/dev/null || echo 0)"
        lyr="$(printf '%s' "$out" | jq -r '.LayersData | length // 0' 2>/dev/null || echo 0)"
        printf '%-14s %-72s %s\n' "$(numfmt --to=iec-i --suffix=B "$sz" 2>/dev/null || echo "$sz")" "$img" "$lyr"
        total=$((total + sz))
      done <<< "$imgs"
      info ""
      info "總計（壓縮大小）：$(numfmt --to=iec-i --suffix=B "$total" 2>/dev/null || echo "$total")"
      info "註：這是 registry 的壓縮層大小（下載/傳輸大小）；解壓後磁碟佔用見 Step 5（--with-image-size）。"
    fi
    if [ -z "$REGISTRY_AUTHFILE" ] && [ -n "${AUTHFILE:-}" ]; then
      rm -f "$AUTHFILE"; TMPAUTH=""
    fi
  fi
else
  step "6. image 壓縮大小（略過）"
  info "若要查鏡像本身多大，加 --with-registry-size（需本機 skopeo）"
fi

# ==== 結論 ====
echo ""
echo "盤點完成（唯讀，未變更既有資源）。"
