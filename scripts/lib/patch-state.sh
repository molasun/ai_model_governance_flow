#!/usr/bin/env bash
# scripts/lib/patch-state.sh — 「修改既有資源」的歸屬記錄與逐項還原
#
# 為什麼需要它：
#   有些模組不是新建資源，而是 **patch 既有資源**（DSCI / MaaS Config / Tenant / Limitador）。
#   cleanup 若不知道「原值是什麼」，就只能盲目刪欄位 —— 在使用者原本有設定的叢集上會弄丟設定。
#
# 設計（與 lib/dsc.sh 同一套語義，但泛用於任何 kind + jsonpath）：
#
#   ConfigMap redhat-ods-applications/patch-module-state
#     key   = <name>.<ns 或 _cluster_>.<patch path 去掉開頭點>
#             例：default-dsci._cluster_.spec.monitoring
#                 limitador.kuadrant-system.spec.storage.redis
#     value = <kind>|<orig>|<owners>
#             例：dscinitialization|__unset__|observe
#                 limitador|{"configSecretRef":{"name":"redis-config"}}|observe
#
#   orig   = 本專案第一次修改前的實際值（JSON 片段）；欄位原本不存在 → __unset__
#   owners = 目前持有該欄位的模組（逗號分隔）；**最後一個 owner 釋放時才還原**
#
# 兩條關鍵原則（與 dsc_enable 一致）：
#   1. 若欄位「本來就已經是期望值」→ **不登記歸屬**（不是我們開的，cleanup 不該關掉它）
#   2. 查詢失敗 ≠ 沒有記錄。rc=2 一律中止，不可當成「無記錄」而覆寫歸屬
#
# 依賴呼叫端已定義：pass / fail / warn / info / run / DRY_RUN
#
# 對外 API：
#   ps_apply   <module> <kind> <name> <ns> <patch_path> <json_value> <probe_path> <probe_expect>
#   ps_release <module> <kind> <name> <ns> <patch_path>
#   ps_release_all <module>
#   ps_show
#
#   ns 傳空字串代表 **cluster-scoped**（例：DSCI）。
#   probe_path / probe_expect 用於「判斷是否已符合期望」——
#   物件型欄位無法直接比對字串，探針要指向一個葉節點（例：`.spec.storage.redis.configSecretRef.name`）。

# 讓本 lib 可獨立被 cleanup.sh / install_*.sh 使用（呼叫端若已定義 run 則沿用）
if ! declare -F run >/dev/null 2>&1; then
  run() { if [ "${DRY_RUN:-false}" = true ]; then info "[dry-run] $*"; return 0; fi; "$@"; }
fi

PS_STATE_NS="redhat-ods-applications"
PS_STATE_CM="patch-module-state"
PS_UNSET="__unset__"
PS_CLUSTER_TAG="_cluster_"
PS_MANAGED_KEY="app.kubernetes.io/managed-by"
PS_MANAGED_VAL="ai-model-governance-flow"

# ── 內部工具 ──────────────────────────────────────────────────────────
_ps_key() { printf '%s.%s.%s' "$1" "${2:-$PS_CLUSTER_TAG}" "${3#.}"; }

# 把 "spec.a.b" + JSON 值 → {"spec":{"a":{"b":<值>}}}
_ps_patch_json() {
  local path="$1" val="$2" json="" i seg rest
  local -a segs=()
  rest="$path"
  while [ -n "$rest" ]; do
    case "$rest" in
      *.*) segs+=("${rest%%.*}"); rest="${rest#*.}" ;;
      *)   segs+=("$rest"); rest="" ;;
    esac
  done
  for ((i = ${#segs[@]} - 1; i >= 0; i--)); do
    seg="${segs[i]}"
    [ -z "$seg" ] && continue
    if [ -z "$json" ]; then json="{\"$seg\":$val}"; else json="{\"$seg\":$json}"; fi
  done
  printf '%s' "$json"
}

_ps_read() {  # <kind> <name> <ns> <jsonpath>  → 輸出值；rc≠0 表示查詢失敗
  local kind="$1" name="$2" ns="$3" path="$4"
  if [ -n "$ns" ]; then
    oc get "$kind" "$name" -n "$ns" -o jsonpath="{$path}" 2>/dev/null
  else
    oc get "$kind" "$name" -o jsonpath="{$path}" 2>/dev/null
  fi
}

_ps_patch() {  # <kind> <name> <ns> <json>
  local kind="$1" name="$2" ns="$3" json="$4"
  if [ -n "$ns" ]; then
    run oc patch "$kind" "$name" -n "$ns" --type=merge -p "$json" >/dev/null
  else
    run oc patch "$kind" "$name" --type=merge -p "$json" >/dev/null
  fi
}

# ── 歸屬記錄（ConfigMap）──────────────────────────────────────────────
# ps_state_lines —— 每行 "<key>\t<value>"；rc=0 正常（含「無記錄」），rc=2 查詢失敗
ps_state_lines() {
  local out rc
  out="$(oc get configmap "$PS_STATE_CM" -n "$PS_STATE_NS" \
         -o go-template='{{range $k,$v := .data}}{{$k}}{{"\t"}}{{$v}}{{"\n"}}{{end}}' 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ]; then
    case "$out" in
      *NotFound*|*"not found"*) return 0 ;;
      *) return 2 ;;
    esac
  fi
  printf '%s\n' "$out" | awk -F'\t' 'NF >= 2 { print }'
  return 0
}

# ps_get <key> —— 輸出 "<kind>|<orig>|<owners>"；rc=1 無記錄；rc=2 查詢失敗
ps_get() {
  local want="$1" lines line rc
  lines="$(ps_state_lines)"; rc=$?
  [ "$rc" -eq 2 ] && return 2
  [ -z "$lines" ] && return 1
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    if [ "${line%%$'\t'*}" = "$want" ]; then
      printf '%s\n' "${line#*$'\t'}"
      return 0
    fi
  done <<< "$lines"
  return 1
}

ps_put() {  # <key> <kind> <orig> <owners>
  local key="$1" kind="$2" orig="$3" owners="$4" val
  val="$kind|$orig|$owners"
  if [ "$DRY_RUN" = true ]; then
    info "[dry-run] 記錄歸屬：$key = $val"
    return 0
  fi
  if oc get configmap "$PS_STATE_CM" -n "$PS_STATE_NS" >/dev/null 2>&1; then
    oc patch configmap "$PS_STATE_CM" -n "$PS_STATE_NS" --type=merge \
      -p "{\"data\":{\"$key\":\"$val\"}}" >/dev/null 2>&1
  else
    oc create configmap "$PS_STATE_CM" -n "$PS_STATE_NS" \
      --from-literal="$key=$val" >/dev/null 2>&1 || return 1
    oc label configmap "$PS_STATE_CM" -n "$PS_STATE_NS" \
      "$PS_MANAGED_KEY=$PS_MANAGED_VAL" --overwrite >/dev/null 2>&1 || true
  fi
}

ps_del() {  # <key>
  local key="$1"
  if [ "$DRY_RUN" = true ]; then
    info "[dry-run] 移除歸屬記錄：$key"
    return 0
  fi
  oc get configmap "$PS_STATE_CM" -n "$PS_STATE_NS" >/dev/null 2>&1 || return 0
  oc patch configmap "$PS_STATE_CM" -n "$PS_STATE_NS" --type=merge \
    -p "{\"data\":{\"$key\":null}}" >/dev/null 2>&1
}

# ── 對外 API ──────────────────────────────────────────────────────────
# ps_apply <module> <kind> <name> <ns> <patch_path> <json_value> <probe_path> <probe_expect>
ps_apply() {
  local module="$1" kind="$2" name="$3" ns="$4" path="$5" value="$6"
  local probe_path="$7" probe_expect="$8"
  local key rec rc cur rc_cur v kind_r orig_r owners

  key="$(_ps_key "$name" "$ns" "$path")"

  rec="$(ps_get "$key")"; rc=$?
  if [ "$rc" -eq 2 ]; then
    fail "歸屬記錄查詢失敗（API 暫時性錯誤）→ 不動作，避免覆蓋既有歸屬：$key"
    info "稍後重跑即可；排查：oc get configmap $PS_STATE_CM -n $PS_STATE_NS"
    return 1
  fi

  cur="$(_ps_read "$kind" "$name" "$ns" "$probe_path")"; rc_cur=$?
  if [ "$rc_cur" -ne 0 ]; then
    fail "讀取 $kind/$name 的 $probe_path 失敗 → 不動作（避免誤記原值）"
    return 1
  fi

  if [ "$rc" -eq 1 ]; then
    if [ "$cur" = "$probe_expect" ]; then
      info "$kind/$name $probe_path 已為 $probe_expect（非本模組設定 → 不登記歸屬）"
      return 0
    fi
    orig_r="$cur"; [ -z "$orig_r" ] && orig_r="$PS_UNSET"
    ps_put "$key" "$kind" "$orig_r" "$module" \
      || { fail "寫入歸屬記錄失敗：$key"; return 1; }
    info "已登記歸屬：$kind/$name $path 由 $module 持有（原值=${orig_r}）"
    _ps_patch "$kind" "$name" "$ns" "$(_ps_patch_json "$path" "$value")" \
      || { fail "patch $kind/$name $path 失敗"; return 1; }
    return 0
  fi

  # 已有記錄
  v="$rec"
  kind_r="${v%%|*}"; v="${v#*|}"
  orig_r="${v%%|*}"; owners="${v#*|}"

  case ",$owners," in
    *",$module,"*) : ;;
    *)
      ps_put "$key" "$kind_r" "$orig_r" "${owners:+$owners,}$module" \
        || { fail "更新歸屬記錄失敗：$key"; return 1; }
      info "追加歸屬：$key owners=${owners:+$owners,}$module（原值=$orig_r）" ;;
  esac

  if [ "$cur" = "$probe_expect" ]; then
    info "$kind/$name $probe_path 已符合 $probe_expect（略過 patch）"
    return 0
  fi
  _ps_patch "$kind" "$name" "$ns" "$(_ps_patch_json "$path" "$value")" \
    || { fail "patch $kind/$name $path 失敗"; return 1; }
}

# ps_release <module> <kind> <name> <ns> <patch_path>
#   移除本模組的持有權；owners 歸零時還原原值（orig=__unset__ → 刪除欄位）
ps_release() {
  local module="$1" kind="$2" name="$3" ns="$4" path="$5"
  local key rec rc v kind_r orig_r owners new_owners

  key="$(_ps_key "$name" "$ns" "$path")"
  rec="$(ps_get "$key")"; rc=$?
  case "$rc" in
    2) fail "歸屬記錄查詢失敗 → 不還原（避免誤刪設定）：$key"; return 1 ;;
    1) info "無歸屬記錄，略過：$key"; return 0 ;;
  esac

  v="$rec"
  kind_r="${v%%|*}"; v="${v#*|}"
  orig_r="${v%%|*}"; owners="${v#*|}"

  case ",$owners," in
    *",$module,"*) : ;;
    *) info "$key 非 $module 持有（owners=$owners）→ 不動"; return 0 ;;
  esac

  # 移除本模組
  new_owners=""
  local o
  local IFS=','
  for o in $owners; do
    [ "$o" = "$module" ] && continue
    new_owners="${new_owners:+$new_owners,}$o"
  done
  unset IFS

  if [ -n "$new_owners" ]; then
    ps_put "$key" "$kind_r" "$orig_r" "$new_owners" \
      || { fail "更新歸屬記錄失敗：$key"; return 1; }
    info "釋放持有權：$key（尚有 owners=$new_owners，暫不還原）"
    return 0
  fi

  if [ -z "$orig_r" ] || [ "$orig_r" = "$PS_UNSET" ]; then
    info "還原 $kind/$name $path → 刪除欄位（原值未設定）"
    _ps_patch "$kind" "$name" "$ns" "$(_ps_patch_json "$path" "null")" \
      || { fail "還原（刪除欄位）失敗：$kind/$name $path"; return 1; }
  else
    info "還原 $kind/$name $path → $orig_r"
    _ps_patch "$kind" "$name" "$ns" "$(_ps_patch_json "$path" "$orig_r")" \
      || { fail "還原失敗：$kind/$name $path"; return 1; }
  fi
  ps_del "$key"
}

# ps_release_all <module> —— 釋放該模組持有的全部欄位（cleanup 用；不需要 kind/name/ns）
ps_release_all() {
  local module="$1" lines rc line key val kind_r rest orig_r owners
  lines="$(ps_state_lines)"; rc=$?
  if [ "$rc" -eq 2 ]; then
    fail "歸屬記錄查詢失敗 → 無法還原（請稍後重跑）"
    return 1
  fi
  [ -z "$lines" ] && { info "無任何歸屬記錄"; return 0; }

  local count=0
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    key="${line%%$'\t'*}"; val="${line#*$'\t'}"
    kind_r="${val%%|*}"; rest="${val#*|}"
    orig_r="${rest%%|*}"; owners="${rest#*|}"
    case ",$owners," in
      *",$module,"*)
        # 從 key 反推 name / ns / path：<name>.<ns|_cluster_>.<path>
        local name ns path tmp
        tmp="${key#*.}"
        name="${key%%.*}"
        ns="${tmp%%.*}"
        path=".${tmp#*.}"
        [ "$ns" = "$PS_CLUSTER_TAG" ] && ns=""
        ps_release "$module" "$kind_r" "$name" "$ns" "$path" || return 1
        count=$((count + 1)) ;;
    esac
  done <<< "$lines"
  [ "$count" -eq 0 ] && info "模組 $module 未持有任何欄位"
  return 0
}

# ps_state_gc —— 所有記錄都釋放完才刪 ConfigMap；仍有殘留則保留（避免遺失還原依據）
ps_state_gc() {
  local lines rc
  lines="$(ps_state_lines)"; rc=$?
  if [ "$rc" -eq 2 ]; then
    warn "歸屬記錄查詢失敗 → 保留 ConfigMap $PS_STATE_CM（不確定是否還有殘留）"
    return 0
  fi
  if [ -z "$lines" ]; then
    if [ "$DRY_RUN" = true ]; then
      info "[dry-run] 將刪除空的 ConfigMap $PS_STATE_NS/$PS_STATE_CM"
      return 0
    fi
    oc delete configmap "$PS_STATE_CM" -n "$PS_STATE_NS" --ignore-not-found >/dev/null 2>&1
    info "已刪除空的 ConfigMap $PS_STATE_NS/$PS_STATE_CM"
  else
    info "仍有 $(printf '%s' "$lines" | grep -c .) 筆歸屬記錄 → 保留 ConfigMap $PS_STATE_CM"
  fi
}

# ps_show —— 印出歸屬記錄與現值
ps_show() {
  local lines rc line key val kind_r rest orig_r owners cur
  lines="$(ps_state_lines)"; rc=$?
  if [ "$rc" -eq 2 ]; then
    fail "查詢歸屬記錄失敗（不是「沒有記錄」）"
    return 1
  fi
  if [ -z "$lines" ]; then
    info "無歸屬記錄（ConfigMap $PS_STATE_CM 不存在或為空）"
    return 0
  fi
  printf '%-58s %-22s %-28s %s\n' "KEY" "ORIG" "OWNERS" "KIND"
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    key="${line%%$'\t'*}"; val="${line#*$'\t'}"
    kind_r="${val%%|*}"; rest="${val#*|}"
    orig_r="${rest%%|*}"; owners="${rest#*|}"
    printf '%-58s %-22s %-28s %s\n' "$key" "$orig_r" "$owners" "$kind_r"
  done <<< "$lines"
}
