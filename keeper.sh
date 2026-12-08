#!/usr/bin/env bash
# keeper.sh — InstaBox 免费机器的「运行 7h50m → 停机 10min → 继续」循环
#
# 由 GitHub Actions 每 10 分钟调用一次。支持多个账号 / API key：
#   INSTABOX_API_KEYS  每行一个 key，可写成 label=key，也兼容逗号分隔
#   INSTABOX_API_KEY   旧配置，只填一个 key 时仍可使用
#
# 默认对每个 key 调用 GET /v1/machines 自动发现机器（含分页），再逐台处理：
#   A. 机器已经停着且冷却结束  → 拉起
#   B. 机器在跑且跑满 RUN_MINUTES → 停 → 等 REST_MINUTES → 起
#   C. 其它                   → 什么都不做
#
# 状态按 machine ID 记在 state.json，由 workflow 自动提交回仓库。

set -uo pipefail

API_BASE="${API_BASE:-https://api.instabox.sh}"
API_BASE="${API_BASE%/}"
RUN_MINUTES="${RUN_MINUTES:-470}"    # 7h50m
REST_MINUTES="${REST_MINUTES:-10}"
STATE_FILE="${STATE_FILE:-state.json}"
MAX_PARALLEL="${MAX_PARALLEL:-8}"
PINNED_MACHINE_ID="${MACHINE_ID:-}"
PY="${PY_BIN:-$(command -v python3 || command -v python || true)}"

[ -n "$PY" ] || { echo "::error::no python3/python on PATH"; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "::error::no curl on PATH"; exit 1; }
case "$MAX_PARALLEL" in
  ''|*[!0-9]*|0) MAX_PARALLEL=8 ;;
esac

API_CODE=000
API_BODY=""

ACCOUNT_LABELS=()
ACCOUNT_KEYS=()
JOB_ACCOUNTS=()
JOB_KEYS=()
JOB_IDS=()
JOB_NAMES=()

trim() {
  printf '%s' "$1" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

# 读取账号。优先用新变量；新变量为空时兼容旧的 INSTABOX_API_KEY。
load_accounts() {
  local raw line label key idx existing dup
  raw="${INSTABOX_API_KEYS:-}"
  if [ -z "$raw" ]; then
    raw="${INSTABOX_API_KEY:-}"
  fi
  if [ -z "$raw" ]; then
    echo "::error::INSTABOX_API_KEYS is empty — set the repo secret"
    return 1
  fi

  # API key 本身不含逗号，同时接受换行和逗号，方便在 GitHub Secret 里粘贴。
  raw="${raw//$'\r'/}"
  raw="${raw//,/$'\n'}"
  idx=0
  while IFS= read -r line || [ -n "$line" ]; do
    line="$(trim "$line")"
    [ -n "$line" ] || continue
    case "$line" in \#*) continue ;; esac

    if [[ "$line" == *=* ]]; then
      label="$(trim "${line%%=*}")"
      key="$(trim "${line#*=}")"
    else
      label=""
      key="$line"
    fi
    [ -n "$key" ] || continue

    # 同一个 key 写了两遍时只处理一次。
    dup=""
    if [ "${#ACCOUNT_KEYS[@]}" -gt 0 ]; then
      for existing in "${ACCOUNT_KEYS[@]}"; do
        [ "$existing" = "$key" ] && { dup=1; break; }
      done
    fi
    [ -z "$dup" ] || continue

    idx=$((idx + 1))
    [ -n "$label" ] || label="account-$idx"
    label="${label//$"\t"/ }"
    ACCOUNT_LABELS+=("$label")
    ACCOUNT_KEYS+=("$key")
  done <<< "$raw"

  if [ "${#ACCOUNT_KEYS[@]}" -eq 0 ]; then
    echo "::error::no usable API key found"
    return 1
  fi
}

# call METHOD PATH API_KEY —— 结果写进 API_CODE / API_BODY
call() {
  local method="$1" path="$2" key="$3" resp
  local -a args=(-sS -X "$method"
                 -H "X-API-Key: ${key}"
                 -H 'Accept: application/json'
                 -w '\n%{http_code}' --max-time 30)
  if [ "$method" = "POST" ]; then
    args+=(-H 'Content-Type: application/json' -d '{}'
           -H "Idempotency-Key: $("$PY" -c 'import uuid;print(uuid.uuid4())')")
  fi
  resp="$(curl "${args[@]}" "$API_BASE$path" 2>/dev/null)" || resp=$'\n000'
  API_CODE="${resp##*$'\n'}"
  API_BODY="${resp%$'\n'*}"
}

# jget FIELD -> 从标准输入取一个字段（支持 a.b），取不到输出空
jget() {
  "$PY" -c '
import json,sys
try:
    d=json.loads(sys.stdin.read())
except Exception:
    raise SystemExit
v=d
for p in sys.argv[1].split("."):
    v = v.get(p) if isinstance(v,dict) else None
    if v is None: break
print("" if v is None else v)
' "$1"
}

# jfirst JSON KEY1 KEY2 ... -> 依次尝试，返回第一个非空字段
jfirst() {
  local body="$1"; shift
  for k in "$@"; do
    local v; v="$(printf '%s' "$body" | jget "$k")"
    [ -n "$v" ] && { printf '%s' "$v"; return; }
  done
  printf ''
}

urlencode() {
  "$PY" -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1],safe=""))' "$1"
}

to_epoch() { # ISO8601 -> epoch（解析失败输出空）
  [ -n "$1" ] || { printf ''; return; }
  date -u -d "$1" +%s 2>/dev/null || printf ''
}

# 列出当前 key 下的所有机器，输出：machine_id<TAB>name
discover_machines() {
  local key="$1" cursor="" next_cursor page parsed kind value name
  page=0
  while :; do
    local path="/v1/machines?limit=100"
    if [ -n "$cursor" ]; then
      path="$path&cursor=$(urlencode "$cursor")"
    fi
    call GET "$path" "$key"
    if [ "$API_CODE" != "200" ]; then
      echo "::error::list machines failed http=$API_CODE body=$(printf '%s' "$API_BODY" | head -c 300)" >&2
      return 1
    fi

    parsed="$(printf '%s' "$API_BODY" | "$PY" -c '
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    print("ERR\tinvalid JSON")
    raise SystemExit
if isinstance(d,dict):
    machines=d.get("machines",[])
    cursor=d.get("nextCursor") or d.get("next_cursor") or ""
elif isinstance(d,list):
    machines=d
    cursor=""
else:
    print("ERR\tunexpected response")
    raise SystemExit
if not isinstance(machines,list):
    print("ERR\tmissing machines list")
    raise SystemExit
for m in machines:
    if not isinstance(m,dict):
        continue
    mid=m.get("id") or m.get("machineId") or m.get("machine_id") or ""
    name=m.get("name") or ""
    if mid:
        print("M\t%s\t%s" % (mid,name))
print("C\t%s" % cursor)
')"
    case "$parsed" in
      ERR*)
        echo "::error::list machines returned ${parsed#ERR$"\t"}" >&2
        return 1
        ;;
    esac

    next_cursor=""
    while IFS=$'\t' read -r kind value name; do
      case "$kind" in
        M) printf '%s\t%s\n' "$value" "${name:-}" ;;
        C) next_cursor="$value" ;;
      esac
    done <<< "$parsed"

    [ -n "$next_cursor" ] || break
    cursor="$next_cursor"
    page=$((page + 1))
    if [ "$page" -ge 100 ]; then
      echo "::error::machine list pagination exceeded 100 pages" >&2
      return 1
    fi
  done
}

read_last_start() {
  [ -f "$STATE_FILE" ] || { printf ''; return; }
  "$PY" - "$STATE_FILE" "$MACHINE_ID" "${ALLOW_LEGACY_STATE:-0}" <<'PY' 2>/dev/null
import json,sys
path,mid,legacy=sys.argv[1],sys.argv[2],sys.argv[3]
try:
    d=json.load(open(path))
except Exception:
    print("")
    raise SystemExit
v=None
machines=d.get("machines")
if isinstance(machines,dict):
    entry=machines.get(mid)
    if isinstance(entry,dict):
        v=entry.get("lastStart")
if v is None and legacy == "1":
    v=d.get("lastStart")
print("" if v is None else v)
PY
}

# 每个 worker 写自己的状态碎片，最后由主进程统一合并，避免并行写 state.json。
save_last_start() { # epoch
  "$PY" - "$STATE_FRAGMENT" "$MACHINE_ID" "$ACCOUNT_LABEL" "$MACHINE_NAME" "$1" <<'PY'
import json,sys,time,os
path,mid,account,name,val=sys.argv[1:]
d={
    "machineId": mid,
    "account": account,
    "name": name,
    "lastStart": int(val),
    "updatedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ",time.gmtime()),
}
tmp=path+".tmp"
with open(tmp,"w") as f:
    json.dump(d,f,ensure_ascii=False,indent=2)
os.replace(tmp,path)
PY
}

merge_state_fragments() {
  "$PY" - "$STATE_FILE" "$TMP_DIR" <<'PY'
import glob,json,sys,time,os
path,tmpdir=sys.argv[1],sys.argv[2]
files=glob.glob(os.path.join(tmpdir,"state-*.json"))
if not files:
    raise SystemExit
try:
    with open(path) as f:
        d=json.load(f)
    if not isinstance(d,dict):
        d={}
except Exception:
    d={}
machines=d.get("machines")
if not isinstance(machines,dict):
    machines={}
    d["machines"]=machines
for fp in files:
    try:
        with open(fp) as f:
            frag=json.load(f)
        mid=frag["machineId"]
    except Exception:
        continue
    entry=machines.get(mid)
    if not isinstance(entry,dict):
        entry={}
    entry.update({
        "account": frag.get("account",""),
        "name": frag.get("name",""),
        "lastStart": int(frag["lastStart"]),
        "updatedAt": frag.get("updatedAt") or time.strftime("%Y-%m-%dT%H:%M:%SZ",time.gmtime()),
    })
    machines[mid]=entry
d["updatedAt"]=time.strftime("%Y-%m-%dT%H:%M:%SZ",time.gmtime())
tmp=path+".tmp"
with open(tmp,"w") as f:
    json.dump(d,f,ensure_ascii=False,indent=2)
os.replace(tmp,path)
PY
}

# 处理一台机器。参数：API_KEY ACCOUNT_LABEL MACHINE_ID MACHINE_NAME JOB_INDEX
process_machine() {
  local key="$1" account="$2" mid="$3" name="$4" idx="$5"
  ACCOUNT_LABEL="$account"
  MACHINE_ID="$mid"
  MACHINE_NAME="$name"
  STATE_FRAGMENT="$TMP_DIR/state-$idx.json"

  local tag="[$account/${name:-$mid}]"
  local now body state cooldown started_raw cd_epoch anchor age_min
  now="$(date -u +%s)"
  echo "$tag now=$(date -u +%FT%TZ) run=${RUN_MINUTES}m rest=${REST_MINUTES}m"

  call GET "/v1/machines/$MACHINE_ID" "$key"
  body="$API_BODY"
  if [ "$API_CODE" != "200" ]; then
    echo "$tag ::error::GET machine failed http=$API_CODE body=$(printf '%s' "$body" | head -c 300)"
    return 1
  fi

  state="$(printf '%s' "$body" | jget state | tr '[:upper:]' '[:lower:]')"
  cooldown="$(jfirst "$body" cooldownUntil cooldown_until)"
  started_raw="$(jfirst "$body" runStartedAt run_started_at startedAt started_at lastStartedAt)"

  if [ -z "$state" ]; then
    echo "$tag ::error::cannot parse state; body=$(printf '%s' "$body" | head -c 300)"
    return 1
  fi

  cd_epoch="$(to_epoch "$cooldown")"
  if [ -n "$cd_epoch" ] && [ "$now" -lt "$cd_epoch" ]; then
    echo "$tag 冷却中，直到 $cooldown（还剩 $(( (cd_epoch-now)/60 )) 分钟）"
    return 0
  fi

  case "$state" in
    running|active|started)
      ;;
    suspended|stopped|hibernated|paused|off)
      echo "$tag 机器处于 $state，冷却已过 → 拉起"
      call POST "/v1/machines/$MACHINE_ID/start" "$key"
      if [ "$API_CODE" = "200" ] || [ "$API_CODE" = "202" ]; then
        echo "$tag start 已下发"
        save_last_start "$(date -u +%s)" || echo "$tag ::warning::state save failed"
        return 0
      fi
      echo "$tag ::warning::start 失败 http=$API_CODE body=$(printf '%s' "$API_BODY" | head -c 300)"
      return 0
      ;;
    starting|pending|provisioning|stopping|rebooting|restarting)
      echo "$tag 过渡态 $state，本轮跳过"
      return 0
      ;;
    *)
      echo "$tag 未知状态 '$state'，本轮跳过"
      return 0
      ;;
  esac

  # ---- 运行中：判断该不该进入循环 ----
  anchor="$(to_epoch "$started_raw")"
  if [ -z "$anchor" ]; then
    anchor="$(read_last_start)"
  fi
  if [ -z "$anchor" ] || ! [ "$anchor" -gt 0 ] 2>/dev/null; then
    echo "$tag 没有可信的启动时间，以现在重新计时"
    save_last_start "$now" || echo "$tag ::warning::state save failed"
    return 0
  fi

  age_min="$("$PY" -c "print(int(($now-$anchor)/60))")"
  echo "$tag 已连续运行 ${age_min} 分钟（锚点 $anchor）"

  if [ "$age_min" -lt "$RUN_MINUTES" ]; then
    echo "$tag 还没到 ${RUN_MINUTES} 分钟，继续跑"
    return 0
  fi

  # ---- 到点了：停 → 等 → 起 ----
  echo "$tag 已达 ${RUN_MINUTES} 分钟 → stop"
  call POST "/v1/machines/$MACHINE_ID/stop" "$key"
  echo "$tag stop http=$API_CODE"

  local settled="" s="" i
  for ((i=0; i<30; i++)); do
    call GET "/v1/machines/$MACHINE_ID" "$key"
    s="$(printf '%s' "$API_BODY" | jget state | tr '[:upper:]' '[:lower:]')"
    case "$s" in
      suspended|stopped|hibernated|paused|off) settled="$s"; break ;;
    esac
    sleep 5
  done

  if [ -z "$settled" ]; then
    echo "$tag ::warning::停止后仍未落地（state=${s:-?}），下一轮重试"
    return 0
  fi
  echo "$tag 已停止（$settled），保持 ${REST_MINUTES} 分钟"

  local rest_sec
  rest_sec="$("$PY" -c "print(max(1,int(float('$REST_MINUTES')*60)))")"
  sleep "$rest_sec"

  echo "$tag 休息结束 → start"
  call POST "/v1/machines/$MACHINE_ID/start" "$key"
  if [ "$API_CODE" = "200" ] || [ "$API_CODE" = "202" ]; then
    save_last_start "$(date -u +%s)" || echo "$tag ::warning::state save failed"
    echo "$tag 已重新启动，下次循环在 ${RUN_MINUTES} 分钟后"
    return 0
  fi
  echo "$tag ::error::休息完 start 失败 http=$API_CODE body=$(printf '%s' "$API_BODY" | head -c 300)"
  return 1
}

main() {
  load_accounts || return 1

  local account_count="${#ACCOUNT_KEYS[@]}"
  echo "now=$(date -u +%FT%TZ) accounts=$account_count run=${RUN_MINUTES}m rest=${REST_MINUTES}m"

  # MACHINE_ID 是旧的单机开关。多账号时必须自动发现，避免误把其它账号过滤掉。
  if [ -n "$PINNED_MACHINE_ID" ] && [ "$account_count" -gt 1 ]; then
    echo "::warning::多账号模式下忽略 MACHINE_ID，自动管理每个 key 下的全部机器"
    PINNED_MACHINE_ID=""
  fi

  TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/instabox-keeper.XXXXXX")" || {
    echo "::error::cannot create temp dir"
    return 1
  }
  trap 'rm -rf "$TMP_DIR"' EXIT

  local i lines mid name discovery_failed=0
  for ((i=0; i<account_count; i++)); do
    local label="${ACCOUNT_LABELS[$i]}" key="${ACCOUNT_KEYS[$i]}"

    # 保留旧行为：单账号且显式指定 MACHINE_ID 时，直接操作该机器。
    if [ -n "$PINNED_MACHINE_ID" ] && [ "$account_count" -eq 1 ]; then
      lines="$PINNED_MACHINE_ID"
    else
      echo "[$label] 正在获取机器列表"
      if ! lines="$(discover_machines "$key")"; then
        echo "[$label] ::error::无法获取机器列表，跳过这个账号"
        discovery_failed=1
        continue
      fi
      if [ -n "$PINNED_MACHINE_ID" ]; then
        lines="$(printf '%s\n' "$lines" | awk -F '\t' -v id="$PINNED_MACHINE_ID" '$1 == id')"
      fi
    fi

    if [ -z "$lines" ]; then
      echo "[$label] 没有需要管理的机器"
      continue
    fi

    while IFS=$'\t' read -r mid name; do
      [ -n "$mid" ] || continue
      JOB_ACCOUNTS+=("$label")
      JOB_KEYS+=("$key")
      JOB_IDS+=("$mid")
      JOB_NAMES+=("${name:-}")
    done <<< "$lines"
  done

  local total="${#JOB_IDS[@]}"
  if [ "$total" -eq 0 ]; then
    [ "$discovery_failed" -eq 0 ] || return 1
    echo "没有需要管理的机器"
    return 0
  fi

  # 只有一台机器或显式指定机器时，允许读取旧版扁平 state.json 的 lastStart。
  ALLOW_LEGACY_STATE=0
  if [ "$total" -eq 1 ] || [ -n "$PINNED_MACHINE_ID" ]; then
    ALLOW_LEGACY_STATE=1
  fi
  export ALLOW_LEGACY_STATE

  echo "共发现 $total 台机器，并行度 $MAX_PARALLEL"
  local start pid rc failed="$discovery_failed"
  local -a pids=() indices=()
  for ((start=0; start<total; start+=MAX_PARALLEL)); do
    pids=()
    indices=()
    for ((i=start; i<total && i<start+MAX_PARALLEL; i++)); do
      (
        process_machine "${JOB_KEYS[$i]}" "${JOB_ACCOUNTS[$i]}" \
          "${JOB_IDS[$i]}" "${JOB_NAMES[$i]}" "$i"
      ) >"$TMP_DIR/log-$i.txt" 2>&1 &
      pids+=("$!")
      indices+=("$i")
    done

    for i in "${!pids[@]}"; do
      pid="${pids[$i]}"
      wait "$pid"; rc=$?
      [ ! -s "$TMP_DIR/log-${indices[$i]}.txt" ] || cat "$TMP_DIR/log-${indices[$i]}.txt"
      if [ "$rc" -ne 0 ]; then
        failed=1
      fi
    done
  done

  merge_state_fragments || failed=1
  return "$failed"
}

main "$@"