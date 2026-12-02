#!/usr/bin/env bash
# scripts/lib/model-render.sh — 模型註冊設定檔的解析、驗證與渲染（供 install_model.sh source）
#
# 為什麼自己寫解析器：
#   專案慣例是「只依賴 oc」，不引入 helm；示範叢集的跳板機不一定有 yq。
#   因此這裡用 bash 實作一個**受限但嚴格**的 YAML 讀取器，只支援設定檔需要的子集，
#   遇到不支援的語法一律報錯而不是猜測（避免「看起來有設、其實沒生效」）。
#
# 支援的子集：
#   - 區塊式 mapping（縮排空白，不可用 TAB）
#   - 純量值（可加單/雙引號）、區塊式純量清單（- item）
#   - 行內註解（引號內的 # 不算）
# 不支援（會明確報錯）：
#   - flow style（{a: b} / [a, b]）、多行字串（| / >）、錨點與別名、多文件
#
# 呼叫端需先設定：
#   MR_TMP   暫存目錄（install_model.sh 以 mktemp -d 建立並 trap 清理）
#
# 對外 API：
#   mr_parse <file> <flat-out>        解析成扁平檔（path<TAB>value）
#   mr_get <dotted.path>              取純量
#   mr_has <dotted.path>              是否存在該鍵
#   mr_list <dotted.path>             取清單（每行一項）
#   mr_validate_model <file>          驗證模型設定檔，成功後設定 M_* 全域變數
#   mr_validate_policy <file>         驗證治理設定檔，成功後設定 P_* 全域變數
#   mr_render_<x>                     stdout 輸出 YAML（namespace / model / modelref / policy）
#   mr_name_audit                     列出所有衍生名稱與長度；任一 > 63 回傳 1

MR_FLAT=""
MR_FLAT_MODEL=""
MR_FLAT_POLICY=""
MR_ERRORS=0

# 每類設定檔用「各自的」扁平檔，避免驗證 policy 時把 model 的資料覆蓋掉。
# 呼叫端在渲染前需把 MR_FLAT 指回 MR_FLAT_MODEL。
_mr_flat_init() {
  local sfx="${1:-flat}"
  MR_FLAT="${MR_TMP:-/tmp}/mr-${sfx}.flat"
  mkdir -p "$(dirname "$MR_FLAT")" 2>/dev/null || true
  : > "$MR_FLAT"
}

# ── 基礎工具 ──────────────────────────────────────────────────────────
_mr_strip_comment() {
  local s="$1" out="" c q="" i
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    if [ -z "$q" ]; then
      if [ "$c" = '"' ] || [ "$c" = "'" ]; then
        q="$c"; out+="$c"
      elif [ "$c" = '#' ]; then
        break
      else
        out+="$c"
      fi
    else
      [ "$c" = "$q" ] && q=""
      out+="$c"
    fi
  done
  printf '%s' "$out"
}

_mr_unquote() {
  local v="$1"
  case "$v" in
    \"*\") v="${v#\"}"; v="${v%\"}" ;;
    \'*\') v="${v#\'}"; v="${v%\'}" ;;
  esac
  printf '%s' "$v"
}

_mr_rtrim() {
  local s="$1"
  printf '%s' "${s%"${s##*[![:space:]]}"}"
}

_mr_err() {
  printf '  ✗ %s\n' "$1" >&2
  MR_ERRORS=$((MR_ERRORS + 1))
}

_mr_note() {
  printf '  → %s\n' "$1" >&2
}

# ── 解析 ──────────────────────────────────────────────────────────────
# mr_parse <file> <flat-out>
mr_parse() {
  local file="$1" out="$2"
  if [ ! -f "$file" ]; then
    printf '設定檔不存在：%s\n' "$file" >&2
    return 1
  fi
  : > "$out"

  local -a si=() sp=()
  local lineno=0 raw line ind key val path item parent

  while IFS= read -r raw || [ -n "$raw" ]; do
    lineno=$((lineno + 1))
    raw="${raw%$'\r'}"

    case "$raw" in
      *$'\t'*)
        printf '第 %d 行：縮排不可使用 TAB\n' "$lineno" >&2
        return 1 ;;
    esac

    line="$(_mr_strip_comment "$raw")"
    line="$(_mr_rtrim "$line")"
    [ -z "$line" ] && continue

    ind=0
    while [ "${line:$ind:1}" = " " ]; do ind=$((ind + 1)); done
    line="${line:$ind}"

    # 彈出縮排 >= 當前層級的堆疊
    while [ ${#si[@]} -gt 0 ] && [ "${si[$(( ${#si[@]} - 1 ))]}" -ge "$ind" ]; do
      unset "si[$(( ${#si[@]} - 1 ))]"
      unset "sp[$(( ${#sp[@]} - 1 ))]"
    done

    # 清單項目
    if [ "${line:0:2}" = "- " ] || [ "$line" = "-" ]; then
      item="${line#- }"
      [ "$item" = "-" ] && item=""
      if [ ${#sp[@]} -eq 0 ]; then
        printf '第 %d 行：清單項目找不到父鍵\n' "$lineno" >&2
        return 1
      fi
      parent="${sp[$(( ${#sp[@]} - 1 ))]}"
      printf '%s[]\t%s\n' "$parent" "$(_mr_unquote "$item")" >> "$out"
      continue
    fi

    case "$line" in
      *:*) : ;;
      *) printf '第 %d 行：無法解析（應為 key: value）：%s\n' "$lineno" "$line" >&2; return 1 ;;
    esac

    key="$(_mr_unquote "${line%%:*}")"
    val="${line#*:}"
    val="${val#"${val%%[![:space:]]*}"}"
    val="$(_mr_rtrim "$val")"

    # 允許 /：資源鍵名如 nvidia.com/gpu 會出現在 resources 下
    case "$key" in
      ''|*[!A-Za-z0-9_./-]*)
        printf '第 %d 行：鍵名不合法：%s\n' "$lineno" "$key" >&2
        return 1 ;;
    esac

    if [ ${#sp[@]} -gt 0 ]; then
      path="${sp[$(( ${#sp[@]} - 1 ))]}.$key"
    else
      path="$key"
    fi

    # 空區塊 / 空清單 / 空 map 一律視為「存在但沒有值」
    if [ -z "$val" ] || [ "$val" = "[]" ] || [ "$val" = "{}" ]; then
      printf '%s\t\n' "$path" >> "$out"
      si+=("$ind"); sp+=("$path")
    else
      case "$val" in
        \{*|\[*)
          printf '第 %d 行：不支援 flow style（%s），請改用區塊寫法\n' "$lineno" "$val" >&2
          return 1 ;;
        \|*|\>*)
          printf '第 %d 行：不支援多行字串（%s）\n' "$lineno" "$val" >&2
          return 1 ;;
      esac
      printf '%s\t%s\n' "$path" "$(_mr_unquote "$val")" >> "$out"
      si+=("$ind"); sp+=("$path")
    fi
  done < "$file"

  # 重複鍵：同一 path 出現兩次（YAML 允許但通常是人為錯誤）
  local dup
  dup="$(cut -f1 "$out" | sort | uniq -d || true)"
  if [ -n "$dup" ]; then
    printf '重複的鍵（同一層寫了兩次）：%s\n' "$(printf '%s' "$dup" | tr '\n' ' ')" >&2
    return 1
  fi
  return 0
}

mr_get() {
  local p="$1" k v
  while IFS=$'\t' read -r k v; do
    [ "$k" = "$p" ] && { printf '%s' "$v"; return 0; }
  done < "$MR_FLAT"
  return 0
}

mr_has() {
  local p="$1" k v
  while IFS=$'\t' read -r k v; do
    [ "$k" = "$p" ] && return 0
  done < "$MR_FLAT"
  return 1
}

mr_list() {
  local p="$1" k v
  while IFS=$'\t' read -r k v; do
    [ "$k" = "${p}[]" ] && printf '%s\n' "$v"
  done < "$MR_FLAT"
  return 0
}

_mr_paths() { cut -f1 "$MR_FLAT" | sed 's/\[\]$//' | sort -u; }

# 設定檔是否含疑似憑證（只檢查「值」，避免誤判鍵名）
_mr_scan_secrets() {
  local file="$1" hit
  hit="$(grep -nEi '(api[-_]?key|token|password|secret)[[:space:]]*:[[:space:]]*[^"'"'"'[:space:]]{12,}' "$file" 2>/dev/null \
        | grep -vEi 'secretName|secretRef|secret-key|secretName:' || true)"
  if [ -n "$hit" ]; then
    _mr_err "檔案內疑似出現憑證實際值（只允許 Secret 名稱）"
    printf '%s\n' "$hit" | sed 's/^/      /' >&2
    return 1
  fi
  return 0
}

# ── 驗證：模型設定檔 ──────────────────────────────────────────────────
# 成功後設定：M_NAME M_DISPLAY M_DESC M_OWNER M_MODE M_NS M_GW M_GWNS
mr_validate_model() {
  local file="$1" p

  MR_ERRORS=0
  _mr_flat_init model
  if ! mr_parse "$file" "$MR_FLAT"; then
    _mr_err "解析失敗：$file"
    return 1
  fi
  _mr_scan_secrets "$file" || true

  # 根鍵
  if ! mr_has "model"; then
    _mr_err "缺少根鍵 model:"
  fi
  while IFS= read -r p; do
    case "$p" in
      model|model.*) : ;;
      *) _mr_err "根層級出現未知鍵：$(printf '%s' "$p" | cut -d. -f1)（只能是 model）" ;;
    esac
  done < <(_mr_paths)

  M_NAME="$(mr_get model.name)"
  M_DISPLAY="$(mr_get model.displayName)"
  M_DESC="$(mr_get model.description)"
  M_OWNER="$(mr_get model.owner)"
  M_MODE="$(mr_get model.mode)"

  # name
  if [ -z "$M_NAME" ]; then
    _mr_err "model.name 必填"
  else
    local len=${#M_NAME}
    if ! printf '%s' "$M_NAME" | grep -qE '^[a-z0-9]([-a-z0-9]*[a-z0-9])?$'; then
      _mr_err "model.name 必須是 DNS-1123（小寫英數與 -，不可開頭/結尾為 -）：$M_NAME"
    fi
    if [ "$len" -gt 50 ]; then
      _mr_err "model.name 長度 $len 超過上限 50（後綴 -provider/-access 後需留在 63 內）"
    elif [ "$len" -gt 43 ]; then
      _mr_note "model.name 長度 $len 落在 44–50 風險帶：KServe 衍生子資源可能超過 63（建議 ≤ 43）"
    fi
    # 本腳本自己產生的最長名稱：<name>-provider（+9）或 <name>-premium（+8）
    if [ $((len + 9)) -gt 63 ]; then
      _mr_err "衍生名稱 <name>-provider 長度 $((len + 9)) 超過 63"
    fi
  fi

  # mode
  case "$M_MODE" in
    simulated|internal|external) : ;;
    '') _mr_err "model.mode 必填（simulated | internal | external）" ;;
    *)  _mr_err "model.mode 不合法：$M_MODE（simulated | internal | external）" ;;
  esac

  # 模式互斥（以「區塊是否出現」判斷，連空區塊也視為殘留）
  local has_sim=0 has_src=0 has_srv=0 has_ext=0
  mr_has model.simulated && has_sim=1
  mr_has model.source && has_src=1
  mr_has model.serving && has_srv=1
  mr_has model.external && has_ext=1

  case "$M_MODE" in
    simulated)
      [ "$has_src" = 1 ] && _mr_err "mode=simulated 不可有 source: 區塊"
      [ "$has_srv" = 1 ] && _mr_err "mode=simulated 不可有 serving: 區塊"
      [ "$has_ext" = 1 ] && _mr_err "mode=simulated 不可有 external: 區塊"
      [ -z "$(mr_get model.simulated.modelName)" ] && _mr_err "mode=simulated 需要 simulated.modelName"
      ;;
    internal)
      [ "$has_sim" = 1 ] && _mr_err "mode=internal 不可有 simulated: 區塊"
      [ "$has_ext" = 1 ] && _mr_err "mode=internal 不可有 external: 區塊"
      [ -z "$(mr_get model.source.type)" ] && _mr_err "mode=internal 需要 source.type"
      [ -z "$(mr_get model.source.uri)" ] && _mr_err "mode=internal 需要 source.uri"
      ;;
    external)
      [ "$has_sim" = 1 ] && _mr_err "mode=external 不可有 simulated: 區塊"
      [ "$has_src" = 1 ] && _mr_err "mode=external 不可有 source: 區塊"
      [ "$has_srv" = 1 ] && _mr_err "mode=external 不可有 serving: 區塊"
      local e
      for e in provider endpoint apiFormat path targetModel auth.type; do
        [ -z "$(mr_get "model.external.$e")" ] && _mr_err "mode=external 需要 external.$e"
      done
      ;;
  esac

  # 每個模式下允許的欄位（未知欄位 = 打錯字，必須擋）
  local -a allowed=(
    model model.name model.displayName model.description model.owner model.mode
    model.exposure model.exposure.namespace model.exposure.gateway model.exposure.gatewayNamespace
  )
  case "$M_MODE" in
    simulated) allowed+=(model.simulated model.simulated.modelName model.simulated.image) ;;
    internal)  allowed+=(model.source model.source.type model.source.uri model.source.secretName
                         model.serving model.serving.replicas model.serving.image
                         model.serving.resources
                         model.serving.resources.cpu model.serving.resources.memory
                         "model.serving.resources.nvidia.com/gpu") ;;
    external)  allowed+=(model.external model.external.provider model.external.endpoint
                         model.external.apiFormat model.external.path model.external.targetModel
                         model.external.auth model.external.auth.type model.external.auth.secretName) ;;
  esac

  while IFS= read -r p; do
    [ "$p" = "model" ] && continue
    local ok=0 a
    for a in "${allowed[@]}"; do [ "$p" = "$a" ] && { ok=1; break; }; done
    [ "$ok" = 0 ] && _mr_err "未知欄位：$p（拼字錯誤或該模式不支援）"
  done < <(_mr_paths)

  # internal：source.type 與 uri scheme 一致；s3 需 secretName
  if [ "$M_MODE" = internal ]; then
    local st su
    st="$(mr_get model.source.type)"
    su="$(mr_get model.source.uri)"
    case "$st" in
      hf)  case "$su" in hf://*) : ;; *) _mr_err "source.type=hf 但 uri 不是 hf:// ：$su" ;; esac ;;
      oci) case "$su" in oci://*) : ;; *) _mr_err "source.type=oci 但 uri 不是 oci:// ：$su" ;; esac ;;
      s3)  case "$su" in s3://*) : ;; *) _mr_err "source.type=s3 但 uri 不是 s3:// ：$su" ;; esac
           [ -z "$(mr_get model.source.secretName)" ] && _mr_err "source.type=s3 需要 source.secretName" ;;
      *) _mr_err "source.type 不合法：$st（hf | oci | s3）" ;;
    esac
    local r; r="$(mr_get model.serving.replicas)"
    if [ -n "$r" ] && ! printf '%s' "$r" | grep -qE '^[1-9][0-9]*$'; then
      _mr_err "serving.replicas 必須是正整數：$r"
    fi
  fi

  # external：endpoint 只放 host
  if [ "$M_MODE" = external ]; then
    local ep
    ep="$(mr_get model.external.endpoint)"
    # 兩個問題分開報（case 只會命中第一個分支，這裡刻意拆成兩段）
    case "$ep" in
      *'://'*) _mr_err "external.endpoint 不可含 scheme（去掉 https://）：$ep" ;;
    esac
    case "$ep" in
      */*) _mr_err "external.endpoint 不可含路徑：$ep" ;;
    esac
    if [ "$(mr_get model.external.auth.type)" = apikey ] && [ -z "$(mr_get model.external.auth.secretName)" ]; then
      _mr_err "external.auth.type=apikey 需要 auth.secretName"
    fi
  fi

  # 預設值
  M_DISPLAY="${M_DISPLAY:-$M_NAME}"
  if [ "$M_MODE" = external ]; then
    M_NS="$(mr_get model.exposure.namespace)"; M_NS="${M_NS:-external-models}"
  else
    M_NS="$(mr_get model.exposure.namespace)"; M_NS="${M_NS:-llm}"
  fi
  M_GW="$(mr_get model.exposure.gateway)";          M_GW="${M_GW:-maas-default-gateway}"
  M_GWNS="$(mr_get model.exposure.gatewayNamespace)"; M_GWNS="${M_GWNS:-openshift-ingress}"

  [ "$MR_ERRORS" -gt 0 ] && return 1
  MR_FLAT_MODEL="$MR_FLAT"
  return 0
}

# ── 驗證：治理設定檔 ──────────────────────────────────────────────────
# 成功後設定：P_MODEL P_TIER P_LIMIT P_WINDOW P_GROUPS(陣列) P_USERS(陣列)
mr_validate_policy() {
  local file="$1" want_model="$2" p

  MR_ERRORS=0
  _mr_flat_init policy
  if ! mr_parse "$file" "$MR_FLAT"; then
    _mr_err "解析失敗：$file"
    return 1
  fi

  if ! mr_has policy; then
    _mr_err "缺少根鍵 policy:"
  fi
  while IFS= read -r p; do
    case "$p" in
      policy|policy.*) : ;;
      *) _mr_err "根層級出現未知鍵：$(printf '%s' "$p" | cut -d. -f1)（只能是 policy）" ;;
    esac
  done < <(_mr_paths)

  local -a allowed=(policy policy.model policy.tier policy.groups policy.users
                    policy.tokenRateLimit
                    policy.tokenRateLimit.limit policy.tokenRateLimit.window)
  while IFS= read -r p; do
    [ "$p" = "policy" ] && continue
    local ok=0 a
    for a in "${allowed[@]}"; do [ "$p" = "$a" ] && { ok=1; break; }; done
    [ "$ok" = 0 ] && _mr_err "未知欄位：$p"
  done < <(_mr_paths)

  P_MODEL="$(mr_get policy.model)"
  P_TIER="$(mr_get policy.tier)"
  P_LIMIT="$(mr_get policy.tokenRateLimit.limit)"
  P_WINDOW="$(mr_get policy.tokenRateLimit.window)"
  P_TIER="${P_TIER:-free}"

  [ -z "$P_MODEL" ] && _mr_err "policy.model 必填"
  if [ -n "$want_model" ] && [ -n "$P_MODEL" ] && [ "$P_MODEL" != "$want_model" ]; then
    _mr_err "policy.model=$P_MODEL 與模型的 name=$want_model 不一致"
  fi

  case "$P_TIER" in
    free)    P_LIMIT="${P_LIMIT:-100}";  P_WINDOW="${P_WINDOW:-1m}" ;;
    premium) P_LIMIT="${P_LIMIT:-1000}"; P_WINDOW="${P_WINDOW:-1m}" ;;
    custom)
      [ -z "$P_LIMIT" ] && _mr_err "tier=custom 需要 tokenRateLimit.limit"
      [ -z "$P_WINDOW" ] && _mr_err "tier=custom 需要 tokenRateLimit.window" ;;
    *) _mr_err "policy.tier 不合法：$P_TIER（free | premium | custom）" ;;
  esac

  if [ -n "$P_LIMIT" ] && ! printf '%s' "$P_LIMIT" | grep -qE '^[1-9][0-9]*$'; then
    _mr_err "tokenRateLimit.limit 必須是正整數：$P_LIMIT"
  fi
  if [ -n "$P_WINDOW" ] && ! printf '%s' "$P_WINDOW" | grep -qE '^[0-9]+[smh]$'; then
    _mr_err "tokenRateLimit.window 格式錯誤：$P_WINDOW（例 1m / 30s / 1h）"
  fi

  P_GROUPS=(); P_USERS=()
  local g
  while IFS= read -r g; do [ -n "$g" ] && P_GROUPS+=("$g"); done < <(mr_list policy.groups)
  while IFS= read -r g; do [ -n "$g" ] && P_USERS+=("$g"); done < <(mr_list policy.users)

  if [ ${#P_GROUPS[@]} -eq 0 ] && [ ${#P_USERS[@]} -eq 0 ]; then
    _mr_err "policy.groups 與 policy.users 不可同時為空（否則沒有人能使用該模型）"
  fi

  [ "$MR_ERRORS" -gt 0 ] && return 1
  MR_FLAT_POLICY="$MR_FLAT"
  return 0
}

# ── 衍生名稱稽核 ──────────────────────────────────────────────────────
mr_name_audit() {
  local n="$1" bad=0
  local -a pairs=(
    "LLMInferenceService/ExternalModel/MaaSModelRef:$n"
    "ExternalProvider:$n-provider"
    "MaaSAuthPolicy:$n-access"
    "MaaSSubscription:$n-premium"
  )
  local p kind nm
  for p in "${pairs[@]}"; do
    kind="${p%%:*}"; nm="${p#*:}"
    printf '  %-44s %-32s %2d 字元\n' "$kind" "$nm" "${#nm}"
    [ "${#nm}" -gt 63 ] && bad=1
  done
  return "$bad"
}

# ── 渲染：Namespace ───────────────────────────────────────────────────
mr_render_namespace() {
  cat <<EOF
# 由 install_model.sh 產生 —— 不建議手改
apiVersion: v1
kind: Namespace
metadata:
  name: ${M_NS}
  labels:
    maas.opendatahub.io/gateway-access: "true"
    opendatahub.io/dashboard: "true"
    opendatahub.io/generated-namespace: "true"
EOF
  if [ "$M_MODE" = external ]; then
    cat <<EOF
  annotations:
    maas.opendatahub.io/gateway-selector-labels: '{"maas.opendatahub.io/gateway-access":["${M_GW}"]}'
EOF
  fi
}

# ── 渲染：模型本體 ────────────────────────────────────────────────────
_mr_common_labels() {
  printf '    app.kubernetes.io/managed-by: ai-model-governance-flow\n'
  printf '    app.kubernetes.io/name: %s\n' "$M_NAME"
  printf '    governance.modelops/model: %s\n' "$M_NAME"
}
_mr_common_annotations() {
  printf '    governance.modelops/owner: "%s"\n' "$M_OWNER"
}

mr_render_model_simulated() {
  local mn img
  mn="$(mr_get model.simulated.modelName)"
  img="$(mr_get model.simulated.image)"
  img="${img:-ghcr.io/llm-d/llm-d-inference-sim:v0.7.1}"
  cat <<EOF
# 由 install_model.sh 產生（mode=simulated）—— 不建議手改
# 模擬器不載入權重；model.uri 為佔位值，勿當成真實來源。
apiVersion: serving.kserve.io/v1alpha1
kind: LLMInferenceService
metadata:
  name: ${M_NAME}
  namespace: ${M_NS}
  labels:
$(_mr_common_labels)
  annotations:
$(_mr_common_annotations)
    governance.modelops/mode: simulated
spec:
  model:
    uri: hf://sshleifer/tiny-gpt2
    name: ${mn}
  replicas: 1
  router:
    route: {}
    gateway:
      refs:
        - name: ${M_GW}
          namespace: ${M_GWNS}
  template:
    containers:
      - name: main
        image: "${img}"
        imagePullPolicy: Always
        command: ["/app/llm-d-inference-sim"]
        args:
          - --port
          - "8000"
          - --model
          - ${mn}
          - --mode
          - random
          - --ssl-certfile
          - /var/run/kserve/tls/tls.crt
          - --ssl-keyfile
          - /var/run/kserve/tls/tls.key
        env:
          - name: POD_NAME
            valueFrom:
              fieldRef:
                apiVersion: v1
                fieldPath: metadata.name
          - name: POD_NAMESPACE
            valueFrom:
              fieldRef:
                apiVersion: v1
                fieldPath: metadata.namespace
        ports:
          - name: https
            containerPort: 8000
            protocol: TCP
        livenessProbe:
          httpGet:
            path: /health
            port: https
            scheme: HTTPS
        readinessProbe:
          httpGet:
            path: /ready
            port: https
            scheme: HTTPS
        resources:
          requests:
            cpu: 100m
            memory: 256Mi
          limits:
            cpu: 500m
            memory: 512Mi
EOF
}

mr_render_model_internal() {
  local uri st img reps cpu mem gpu
  uri="$(mr_get model.source.uri)"
  st="$(mr_get model.source.type)"
  img="$(mr_get model.serving.image)"
  reps="$(mr_get model.serving.replicas)"; reps="${reps:-1}"
  cpu="$(mr_get model.serving.resources.cpu)";   cpu="${cpu:-4}"
  mem="$(mr_get model.serving.resources.memory)"; mem="${mem:-16Gi}"
  gpu="$(mr_get 'model.serving.resources.nvidia.com/gpu')"; gpu="${gpu:-1}"

  cat <<EOF
# 由 install_model.sh 產生（mode=internal）—— 不建議手改
# ⚠️ 本模式尚未在叢集實測（需 GPU）。容器 args / TLS 走服務執行時預設；
#    若 Pod 起不來，先確認 serving runtime 是否已由 operator 注入。
apiVersion: serving.kserve.io/v1alpha1
kind: LLMInferenceService
metadata:
  name: ${M_NAME}
  namespace: ${M_NS}
  labels:
$(_mr_common_labels)
  annotations:
$(_mr_common_annotations)
    governance.modelops/mode: internal
    governance.modelops/source: "${st}://…"
spec:
  model:
    uri: ${uri}
    name: ${M_NAME}
  replicas: ${reps}
  router:
    route: {}
    gateway:
      refs:
        - name: ${M_GW}
          namespace: ${M_GWNS}
  template:
    containers:
      - name: main
EOF
  # image 留空時整行不輸出（交給 operator 的預設 serving runtime），
  # 輸出 image: "" 會被 API server 視為空字串而拒絕
  if [ -n "$img" ]; then
    printf '        image: "%s"\n' "$img"
  fi
  cat <<EOF
        resources:
          requests:
            cpu: "${cpu}"
            memory: "${mem}"
            nvidia.com/gpu: "${gpu}"
          limits:
            cpu: "${cpu}"
            memory: "${mem}"
            nvidia.com/gpu: "${gpu}"
EOF
}

mr_render_model_external() {
  local pv ep af pa tm at sn
  pv="$(mr_get model.external.provider)"
  ep="$(mr_get model.external.endpoint)"
  af="$(mr_get model.external.apiFormat)"
  pa="$(mr_get model.external.path)"
  tm="$(mr_get model.external.targetModel)"
  at="$(mr_get model.external.auth.type)"
  sn="$(mr_get model.external.auth.secretName)"

  cat <<EOF
# 由 install_model.sh 產生（mode=external）—— 不建議手改
apiVersion: inference.opendatahub.io/v1alpha1
kind: ExternalProvider
metadata:
  name: ${M_NAME}-provider
  namespace: ${M_NS}
  labels:
$(_mr_common_labels)
  annotations:
$(_mr_common_annotations)
spec:
  auth:
    secretRef:
      name: ${sn}
    type: ${at}
  endpoint: ${ep}
  provider: ${pv}
---
apiVersion: inference.opendatahub.io/v1alpha1
kind: ExternalModel
metadata:
  name: ${M_NAME}
  namespace: ${M_NS}
  labels:
$(_mr_common_labels)
  annotations:
$(_mr_common_annotations)
spec:
  externalProviderRefs:
    - apiFormat: ${af}
      path: ${pa}
      ref:
        name: ${M_NAME}-provider
      targetModel: ${tm}
      weight: 1
  modelName: ${tm}
EOF
}

# 依 mode 分派
mr_render_model() {
  case "$M_MODE" in
    simulated) mr_render_model_simulated ;;
    internal)  mr_render_model_internal ;;
    external)  mr_render_model_external ;;
  esac
}

# ── 渲染：MaaSModelRef ────────────────────────────────────────────────
mr_render_modelref() {
  local kind="LLMInferenceService"
  [ "$M_MODE" = external ] && kind="ExternalModel"
  cat <<EOF
# 由 install_model.sh 產生 —— 不建議手改
# MaaSModelRef 是模型進入 MaaS 治理的入口（訂閱與授權都掛在它上面）
apiVersion: maas.opendatahub.io/v1alpha1
kind: MaaSModelRef
metadata:
  name: ${M_NAME}
  namespace: ${M_NS}
  labels:
$(_mr_common_labels)
  annotations:
$(_mr_common_annotations)
    openshift.io/display-name: "${M_DISPLAY}"
    openshift.io/description: "${M_DESC}"
spec:
  modelRef:
    kind: ${kind}
    name: ${M_NAME}
EOF
}

# ── 渲染：治理（policy） ──────────────────────────────────────────────
mr_render_policy() {
  local g u
  cat <<EOF
# 由 install_model.sh 產生（治理層）—— 平台維護，使用者不應修改
apiVersion: maas.opendatahub.io/v1alpha1
kind: MaaSAuthPolicy
metadata:
  name: ${P_MODEL}-access
  namespace: models-as-a-service
  labels:
    app.kubernetes.io/managed-by: ai-model-governance-flow
    governance.modelops/model: ${P_MODEL}
  annotations:
    governance.modelops/managed-by: ai-model-governance-flow
    openshift.io/display-name: "${P_MODEL} Access"
spec:
  modelRefs:
    - name: ${P_MODEL}
      namespace: ${P_NS}
  subjects:
EOF
  if [ ${#P_GROUPS[@]} -gt 0 ]; then
    printf '    groups:\n'
    for g in "${P_GROUPS[@]}"; do printf '      - name: %s\n' "$g"; done
  else
    printf '    groups: []\n'
  fi
  if [ ${#P_USERS[@]} -gt 0 ]; then
    printf '    users:\n'
    for u in "${P_USERS[@]}"; do printf '      - name: %s\n' "$u"; done
  else
    printf '    users: []\n'
  fi

  cat <<EOF
---
apiVersion: maas.opendatahub.io/v1alpha1
kind: MaaSSubscription
metadata:
  name: ${P_MODEL}-${P_TIER}
  namespace: models-as-a-service
  labels:
    app.kubernetes.io/managed-by: ai-model-governance-flow
    governance.modelops/model: ${P_MODEL}
  annotations:
    governance.modelops/managed-by: ai-model-governance-flow
    openshift.io/display-name: "${P_MODEL} ${P_TIER} tier"
spec:
  owner:
EOF
  if [ ${#P_GROUPS[@]} -gt 0 ]; then
    printf '    groups:\n'
    for g in "${P_GROUPS[@]}"; do printf '      - name: %s\n' "$g"; done
  else
    printf '    groups: []\n'
  fi
  if [ ${#P_USERS[@]} -gt 0 ]; then
    printf '    users:\n'
    for u in "${P_USERS[@]}"; do printf '      - name: %s\n' "$u"; done
  else
    printf '    users: []\n'
  fi
  cat <<EOF
  modelRefs:
    - name: ${P_MODEL}
      namespace: ${P_NS}
      tokenRateLimits:
        - limit: ${P_LIMIT}
          window: ${P_WINDOW}
  priority: 10
EOF
}
