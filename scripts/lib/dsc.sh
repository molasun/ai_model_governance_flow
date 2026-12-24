#!/usr/bin/env bash
# scripts/lib/dsc.sh — DataScienceCluster 增量開關（optional 模組共用）
#
# 設計：
#   - DSC 的整份期望狀態仍由 install_maas.sh 套用（單一寫入路徑，cleanup 順序不變）。
#   - 模組需要的組件若在該檔未宣告（或宣告為 Removed），改用「欄位級 merge patch」開啟
#     —— 不會刪兄弟欄位，因此不會重演 `oc apply` 整份物件的欄位刪除問題。
#   - install_maas.sh 重跑時，`oc apply` 會把檔案裡的值（例如 Removed）打回去；
#     故 install_maas.sh 在套用後呼叫 dsc_reconcile_owned 重新斷言「模組持有的欄位」。
#     要縮小 churn：某欄位若由模組持有，就把它從 datasciencecluster.yaml 移除。
#
# 歸屬記錄（單一 ConfigMap，不用 annotation —— 欄位多時會爆量）：
#   ConfigMap <ns>/dsc-module-state
#       components.kueue.managementState: "Removed|evalhub,registry"   # orig|owners
#   orig   = 本專案第一次開啟前的實際值（非硬編碼；欄位原本未設定 → __unset__）
#   owners = 目前持有該開關的模組；最後一個 owner 釋放時才還原成 orig
#
# 依賴呼叫端已定義：pass / fail / warn / info / run / DRY_RUN
#
# 對外 API：
#   dsc_enable <module> <field> [value=Managed]   宣告需要某組件（必要時排入 patch 佇列）
#   dsc_flush                                     套用佇列中的 patch（收集完才寫，減少 reconcile）
#   dsc_wait_crd <crd> [timeout]                  等組件剛開啟後的 CRD 註冊
#   dsc_release <module> <field>                  釋放單一欄位（refcount 歸零才還原）
#   dsc_release_all <module>                      cleanup 用：釋放該模組持有的全部欄位
#   dsc_reconcile_owned                           install_maas 用：重跑後重新斷言模組持有的值
#   dsc_show                                      印出歸屬記錄與現值（驗證用）
#   dsc_profile_resolve [profile]                 判斷或驗證 rhoai-3.5／rhoai-3.6
#   內部：dsc_current / dsc_patch_json / dsc_state_lines / dsc_state_get /
#         dsc_state_put / dsc_state_del

DSC_NAME="${DSC_NAME:-default-dsc}"
DSC_STATE_NS="${DSC_STATE_NS:-redhat-ods-applications}"
DSC_STATE_CM="${DSC_STATE_CM:-dsc-module-state}"
DSC_MANAGED_KEY="${MANAGED_LABEL_KEY:-app.kubernetes.io/managed-by}"
DSC_MANAGED_VAL="${MANAGED_VAL:-${MANAGED_LABEL_VAL:-ai-model-governance-flow}}"
# 欄位原本未設定時的還原動作是「刪除該欄位」，不是寫入空字串（空字串是非法值）
DSC_UNSET="__unset__"
# false = 不主動改 DSC，只回報缺少的組件（預設；避免誤動叢集組態）
ENABLE_DSC="${ENABLE_DSC:-false}"
DSC_QUEUE=()
DSC_LAST_ACTION="noop"   # pending = dsc_enable 已排入 patch；noop = 已符合

# dsc_profile_detect —— 依 DataScienceCluster CRD 的 served API version 判斷版本分支
#   回傳：rhoai-3.6（v3）／rhoai-3.5（v2）；無法判斷回傳 1。
dsc_profile_detect() {
  local versions
  versions="$(oc get crd datascienceclusters.datasciencecluster.opendatahub.io \
    -o jsonpath='{range .spec.versions[?(@.served==true)]}{.name}{"\n"}{end}' 2>/dev/null | tr '\n' ' ' || true)"
  case " $versions " in
    *" v3 "*) printf 'rhoai-3.6\n'; return 0 ;;
    *" v2 "*) printf 'rhoai-3.5\n'; return 0 ;;
    *) return 1 ;;
  esac
}

# dsc_profile_resolve [profile] —— 驗證明確指定或自動判斷的 DSC profile
#   回傳：0 = 成功並輸出 profile；2 = profile 值無效；1 = 無法判斷。
dsc_profile_resolve() {
  local profile="${1:-}"
  if [ -z "$profile" ]; then
    profile="$(dsc_profile_detect)" || return 1
  fi
  case "$profile" in
    rhoai-3.5|rhoai-3.6) printf '%s\n' "$profile"; return 0 ;;
    *) return 2 ;;
  esac
}

# dsc_registry_component <profile> —— Model Registry 所在的 DSC 組件名稱
dsc_registry_component() {
  case "${1:-rhoai-3.5}" in
    rhoai-3.6) printf 'aiHub\n' ;;
    *)         printf 'modelregistry\n' ;;
  esac
}

# dsc_registry_field <profile> —— Model Registry 的 DSC managementState 路徑
dsc_registry_field() {
  printf 'components.%s.managementState\n' "$(dsc_registry_component "${1:-rhoai-3.5}")"
}

# dsc_read_field <field> —— 讀單一欄位（field 例：components.kueue.managementState）
#   rc=0 成功（欄位不存在 → 輸出空字串）；rc=1 查詢失敗（重試 1 次仍失敗）
#   ⚠️「讀不到」與「欄位沒設」輸出同形，但意義完全不同：前者若被記成 __unset__，
#      cleanup 就會「刪除欄位」，把使用者原本的設定弄丟 → 呼叫端必須看 rc。
dsc_read_field() {
  local field="$1" out
  out="$(oc get dsc "$DSC_NAME" -o jsonpath="{.spec.$field}" 2>/dev/null)" && { printf '%s' "$out"; return 0; }
  sleep 1
  out="$(oc get dsc "$DSC_NAME" -o jsonpath="{.spec.$field}" 2>/dev/null)" && { printf '%s' "$out"; return 0; }
  return 1
}

# dsc_current <field> —— 讀現值（失敗時輸出空字串；僅供顯示／非寫入判斷使用）
dsc_current() {
  dsc_read_field "$1" 2>/dev/null || true
}

# dsc_patch_json <field> <value> —— 產生 {"spec":{...}} merge patch JSON
#   value 傳 "null" 代表刪除該欄位
dsc_patch_json() {
  local field="$1" value="$2" jval json="" i
  local -a parts
  case "$value" in
    null) jval="null" ;;
    *)    jval="\"$value\"" ;;
  esac
  IFS='.' read -r -a parts <<< "$field"
  for ((i = ${#parts[@]} - 1; i >= 0; i--)); do
    if [ -z "$json" ]; then
      json="\"${parts[$i]}\":$jval"
    else
      json="\"${parts[$i]}\":{$json}"
    fi
  done
  printf '{"spec":{%s}}' "$json"
}

# dsc_state_lines —— 讀歸屬記錄，每行 "<field>\t<orig>|<owners>"
#   rc=0 有記錄（ConfigMap 尚不存在 = 無記錄，同樣 rc=0 + 空輸出）
#   rc=2 查詢失敗 —— 絕不可當成「無記錄」，否則會漏還原
dsc_state_lines() {
  local out rc
  out="$(oc get configmap "$DSC_STATE_CM" -n "$DSC_STATE_NS" \
         -o go-template='{{range $k,$v := .data}}{{$k}}{{"\t"}}{{$v}}{{"\n"}}{{end}}' 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ]; then
    case "$out" in
      *NotFound*|*"not found"*) return 0 ;;
      *) return 2 ;;
    esac
  fi
  printf '%s\n' "$out" | awk -F'\t' 'NF >= 2 && $1 !~ /^_/ { print }'
  return 0
}

# dsc_state_get <field> —— 輸出 "<orig>|<owners>"；rc=1 無記錄；rc=2 查詢失敗
dsc_state_get() {
  local field="$1" lines line rc
  lines="$(dsc_state_lines)"; rc=$?
  [ "$rc" -eq 2 ] && return 2
  [ -z "$lines" ] && return 1
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    if [ "${line%%$'\t'*}" = "$field" ]; then
      printf '%s\n' "${line#*$'\t'}"
      return 0
    fi
  done <<< "$lines"
  return 1
}

# dsc_state_put <field> <orig> <owners> —— 寫入/更新單筆歸屬（首次自動建立 ConfigMap）
dsc_state_put() {
  local field="$1" orig="$2" owners="$3" val
  val="$orig|$owners"
  if [ "$DRY_RUN" = true ]; then
    info "[dry-run] 記錄 DSC 歸屬：$field=$val"
    return 0
  fi
  if oc get configmap "$DSC_STATE_CM" -n "$DSC_STATE_NS" >/dev/null 2>&1; then
    oc patch configmap "$DSC_STATE_CM" -n "$DSC_STATE_NS" --type=merge \
      -p "{\"data\":{\"$field\":\"$val\"}}" >/dev/null 2>&1
  else
    oc create configmap "$DSC_STATE_CM" -n "$DSC_STATE_NS" \
      --from-literal="$field=$val" >/dev/null 2>&1 || return 1
    oc label configmap "$DSC_STATE_CM" -n "$DSC_STATE_NS" \
      "$DSC_MANAGED_KEY=$DSC_MANAGED_VAL" --overwrite >/dev/null 2>&1 || true
  fi
}

# dsc_state_del <field> —— 移除單筆歸屬（ConfigMap 不存在時視為成功）
dsc_state_del() {
  local field="$1"
  if [ "$DRY_RUN" = true ]; then
    info "[dry-run] 移除 DSC 歸屬記錄：$field"
    return 0
  fi
  oc get configmap "$DSC_STATE_CM" -n "$DSC_STATE_NS" >/dev/null 2>&1 || return 0
  oc patch configmap "$DSC_STATE_CM" -n "$DSC_STATE_NS" --type=merge \
    -p "{\"data\":{\"$field\":null}}" >/dev/null 2>&1
}

# dsc_enable <module> <field> [value=Managed]
#   1) 已符合 → 直接返回（不登記歸屬：cleanup 不該關掉不是自己開的組件）
#   2) 已有記錄 → 追加 owner（refcount +1），現值不符才重新 patch
#   3) 無記錄且未符合 → 需 ENABLE_DSC=true：記錄「原值」後排入 patch 佇列
dsc_enable() {
  local module="$1" field="$2" value="${3:-Managed}"
  local rec rc cur rc_cur orig owners
  DSC_LAST_ACTION="noop"

  rec="$(dsc_state_get "$field")"; rc=$?
  if [ "$rc" -eq 2 ]; then
    fail "DSC 歸屬記錄查詢失敗（API 暫時性錯誤）→ 不動作，避免覆蓋既有歸屬：$field"
    info "稍後重跑即可；排查：oc get configmap $DSC_STATE_CM -n $DSC_STATE_NS"
    return 1
  fi

  cur="$(dsc_read_field "$field")"; rc_cur=$?
  if [ "$rc_cur" -ne 0 ]; then
    fail "讀取 DSC 欄位失敗（API 失敗或 DSC 不存在）→ 不動作：$field"
    info "稍後重跑即可；排查：oc get dsc $DSC_NAME -o yaml | grep -A6 'components:'"
    return 1
  fi

  if [ "$rc" -eq 1 ]; then
    if [ "$cur" = "$value" ]; then
      info "$field 已為 $value（非本模組開啟 → 不登記歸屬，cleanup 不會關閉它）"
      return 0
    fi
    if [ "$ENABLE_DSC" != true ]; then
      fail "$field 目前為 ${cur:-未設定}，需要 $value"
      info "開啟方式①：加 --enable-dsc（或 ENABLE_DSC=true）重跑本腳本 —— 會記錄原值，cleanup 時自動還原"
      info "開啟方式②：手動 oc patch dsc $DSC_NAME --type=merge -p '$(dsc_patch_json "$field" "$value")'"
      info "         （手動開啟不會留下歸屬記錄 → cleanup 不會關掉它）"
      return 1
    fi
    orig="$cur"; [ -z "$orig" ] && orig="$DSC_UNSET"
    dsc_state_put "$field" "$orig" "$module" \
      || { fail "寫入 DSC 歸屬記錄失敗：$field"; return 1; }
    DSC_QUEUE+=("$field|$value")
    DSC_LAST_ACTION="pending"
    info "已登記歸屬：$field 由 $module 持有（原值=$orig，待套用 $value）"
    return 0
  fi

  orig="${rec%%|*}"; owners="${rec#*|}"
  case ",$owners," in
    *",$module,"*)
      info "本模組已持有 $field（owners=$owners）"
      ;;
    *)
      dsc_state_put "$field" "$orig" "${owners:+$owners,}$module" \
        || { fail "更新 DSC 歸屬記錄失敗：$field"; return 1; }
      info "追加歸屬：$field owners=${owners:+$owners,}$module（原值=$orig）"
      ;;
  esac
  # 有記錄＝此欄位由本專案管理：現值不符（例如 install_maas 重跑把它打回檔案值）就重新斷言
  if [ "$cur" != "$value" ]; then
    DSC_QUEUE+=("$field|$value")
    DSC_LAST_ACTION="pending"
    info "$field 現值為 ${cur:-未設定} → 排入 patch（$value）"
  fi
  return 0
}

# dsc_flush —— 套用佇列（同一欄位只 patch 一次；全部跑完才寫，減少 operator reconcile）
dsc_flush() {
  local item field value patch seen=" " failed=0
  [ "${#DSC_QUEUE[@]}" -eq 0 ] && return 0
  for item in "${DSC_QUEUE[@]}"; do
    field="${item%%|*}"; value="${item#*|}"
    case "$seen" in *" $field "*) continue ;; esac
    seen="$seen$field "
    patch="$(dsc_patch_json "$field" "$value")"
    if [ "$DRY_RUN" = true ]; then
      info "[dry-run] oc patch dsc $DSC_NAME --type=merge -p '$patch'"
      continue
    fi
    if oc patch dsc "$DSC_NAME" --type=merge -p "$patch" >/dev/null 2>&1; then
      pass "DSC 已套用：$field=$value"
    else
      fail "DSC patch 失敗：$field=$value"
      info "排查：oc get dsc $DSC_NAME -o yaml | grep -A6 'components:'"
      failed=1
    fi
  done
  DSC_QUEUE=()
  return "$failed"
}

# dsc_wait_crd <crd> [timeout=240] —— 組件剛被開啟時，CRD 註冊需要時間
dsc_wait_crd() {
  local crd="$1" timeout="${2:-240}"
  oc get crd "$crd" >/dev/null 2>&1 && return 0
  command -v wait_until >/dev/null 2>&1 || return 1
  wait_until "CRD $crd 註冊（DSC 組件啟動中）" "$timeout" oc get crd "$crd"
}

# dsc_release <module> <field> —— 移除 owner
#   仍有其他 owner → 維持現值；最後一個 owner → 還原成 orig
#   現值既非 Managed 也非 orig（被人工改過）→ 不覆蓋，僅清記錄並 WARN
dsc_release() {
  local module="$1" field="$2" rec rc orig owners new cur rc_cur target desc patch
  rec="$(dsc_state_get "$field")"; rc=$?
  if [ "$rc" -eq 2 ]; then
    fail "DSC 歸屬記錄查詢失敗 → 無法安全還原 $field（請稍後重跑 cleanup）"
    return 1
  fi
  if [ "$rc" -eq 1 ]; then
    info "$field 無歸屬記錄（非本專案開啟）→ 不動"
    return 0
  fi
  orig="${rec%%|*}"; owners="${rec#*|}"
  case ",$owners," in
    *",$module,"*) ;;
    *) info "$field 非模組 $module 持有（owners=$owners）→ 不動"; return 0 ;;
  esac

  new="$(printf '%s' "$owners" | awk -v m="$module" -F',' \
    '{ out=""; n=0; for (i=1;i<=NF;i++) if ($i != "" && $i != m) { out=(n++ ? out "," : "") $i }; print out }')"
  if [ -n "$new" ]; then
    dsc_state_put "$field" "$orig" "$new" || { fail "更新 DSC 歸屬記錄失敗：$field"; return 1; }
    info "$field 仍由 $new 持有 → 維持現值（不還原）"
    return 0
  fi

  if [ "$orig" = "$DSC_UNSET" ]; then
    target="null"; desc="移除欄位（原未設定）"
  else
    target="$orig"; desc="$orig"
  fi
  cur="$(dsc_read_field "$field")"; rc_cur=$?
  if [ "$rc_cur" -ne 0 ]; then
    fail "無法讀取 DSC $DSC_NAME → 無法安全還原 $field（保留歸屬記錄，請稍後重跑 cleanup）"
    return 1
  fi
  if [ "$cur" = "$target" ]; then
    info "$field 已為 $desc → 無需還原"
  elif [ "$cur" = "Managed" ] || [ -z "$cur" ]; then
    patch="$(dsc_patch_json "$field" "$target")"
    if [ "$DRY_RUN" = true ]; then
      info "[dry-run] 還原 DSC：$field ${cur:-未設定} → $desc"
    elif oc patch dsc "$DSC_NAME" --type=merge -p "$patch" >/dev/null 2>&1; then
      pass "DSC 已還原：$field → $desc"
    else
      fail "還原 DSC 失敗：$field → $desc"
      return 1
    fi
  else
    warn "$field 現值為 ${cur:-未設定}（非本專案設定的 Managed，也非原值 $desc）→ 視為他處已修改，不覆蓋"
  fi
  dsc_state_del "$field" || { warn "移除歸屬記錄失敗：$field"; return 1; }
  return 0
}

# dsc_release_all <module> —— cleanup 用：釋放該模組持有的所有欄位（呼叫端不需知道欄位名）
dsc_release_all() {
  local module="$1" lines line field rc failed=0
  lines="$(dsc_state_lines)"; rc=$?
  if [ "$rc" -eq 2 ]; then
    fail "DSC 歸屬記錄查詢失敗 → 無法還原模組 $module 的組件開關"
    return 1
  fi
  if [ -z "$lines" ]; then
    info "無 DSC 歸屬記錄（模組 $module 未開啟任何組件）"
    return 0
  fi
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    field="${line%%$'\t'*}"
    dsc_release "$module" "$field" || failed=1
  done <<< "$lines"
  return "$failed"
}

# dsc_reconcile_owned —— install_maas 套用整份 DSC 後呼叫
#   `oc apply` 會把檔案裡的值寫回（模組開啟的欄位可能被打回 Removed）
#   → 依歸屬記錄把「模組持有」的欄位重新斷言成 Managed
dsc_reconcile_owned() {
  local lines line field rec owners cur patch rc
  lines="$(dsc_state_lines)"; rc=$?
  if [ "$rc" -eq 2 ]; then
    warn "DSC 歸屬記錄查詢失敗 → 無法確認模組持有的開關是否被打回"
    return 0
  fi
  [ -z "$lines" ] && return 0
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    field="${line%%$'\t'*}"; rec="${line#*$'\t'}"; owners="${rec#*|}"
    cur="$(dsc_current "$field")"
    [ "$cur" = "Managed" ] && continue
    patch="$(dsc_patch_json "$field" "Managed")"
    if [ "$DRY_RUN" = true ]; then
      info "[dry-run] 重新斷言模組持有的開關：$field → Managed（owners=$owners）"
      continue
    fi
    if oc patch dsc "$DSC_NAME" --type=merge -p "$patch" >/dev/null 2>&1; then
      pass "已重新斷言模組持有的開關：$field=Managed（owners=$owners）"
    else
      fail "重新斷言失敗：$field（owners=$owners）→ 該模組可能無法運作"
      info "排查：oc get dsc $DSC_NAME -o yaml"
    fi
  done <<< "$lines"
  return 0
}

# dsc_state_gc —— 歸屬記錄全部釋放完才刪 ConfigMap（仍有殘留／查詢失敗則保留）
dsc_state_gc() {
  local lines rc
  lines="$(dsc_state_lines)"; rc=$?
  if [ "$rc" -eq 2 ]; then
    warn "DSC 歸屬記錄查詢失敗 → 保留 ConfigMap $DSC_STATE_NS/$DSC_STATE_CM（稍後人工確認）"
    return 0
  fi
  if [ -n "$lines" ]; then
    info "DSC 歸屬記錄仍有殘留（$(printf '%s' "$lines" | cut -f1 | tr '\n' ' ')）→ 保留 ConfigMap"
    return 0
  fi
  oc get configmap "$DSC_STATE_CM" -n "$DSC_STATE_NS" >/dev/null 2>&1 || return 0
  if [ "$DRY_RUN" = true ]; then
    info "[dry-run] 刪除空的 DSC 歸屬記錄 ConfigMap $DSC_STATE_NS/$DSC_STATE_CM"
    return 0
  fi
  if oc delete configmap "$DSC_STATE_CM" -n "$DSC_STATE_NS" >/dev/null 2>&1; then
    pass "已刪除空的 DSC 歸屬記錄（$DSC_STATE_NS/$DSC_STATE_CM）"
  else
    warn "刪除 DSC 歸屬記錄 ConfigMap 失敗（不影響叢集功能）"
  fi
}

# dsc_show —— 印出歸屬記錄 + 現值（人工驗證用）
dsc_show() {
  local lines line field rec orig owners cur rc
  lines="$(dsc_state_lines)"; rc=$?
  if [ "$rc" -eq 2 ]; then
    fail "DSC 歸屬記錄查詢失敗（API 暫時性錯誤）"
    return 1
  fi
  if [ -z "$lines" ]; then
    info "DSC 歸屬記錄：無（沒有任何模組開啟過 DSC 組件）"
    return 0
  fi
  printf '%-48s %-14s %-20s %s\n' "DSC 欄位" "原值" "持有模組" "現值"
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    field="${line%%$'\t'*}"; rec="${line#*$'\t'}"
    orig="${rec%%|*}"; owners="${rec#*|}"
    [ "$orig" = "$DSC_UNSET" ] && orig="(未設定)"
    cur="$(dsc_current "$field")"
    printf '%-48s %-14s %-20s %s\n' "$field" "$orig" "${owners:--}" "${cur:--}"
  done <<< "$lines"
}


