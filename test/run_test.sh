#!/usr/bin/env bash
# 用假 API 把 keeper.sh 的主路径跑一遍。在 Git Bash 里执行：
#   PY_BIN="/c/.../python.exe" bash test/run_test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PORT="${PORT:-8899}"
API="http://127.0.0.1:$PORT"
export PY_BIN="${PY_BIN:-python3}"

PASS=0; FAIL=0
ok()   { echo "  PASS  $1"; PASS=$((PASS+1)); }
bad()  { echo "  FAIL  $1"; FAIL=$((FAIL+1)); }

TMP_TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/instabox-keeper-test.XXXXXX")" || exit 1
"$PY_BIN" "$ROOT/test/mock_instabox.py" "$PORT" &
MOCK_PID=$!
trap 'kill $MOCK_PID 2>/dev/null; rm -rf "$TMP_TEST_DIR"' EXIT

for _ in $(seq 1 60); do
  curl -s "$API/__body" >/dev/null 2>&1 && break
  sleep 0.2
done

reset() { # key machine state startedAgoMin cooldown
  curl -s -X POST "$API/__set?key=$1&machine=$2&state=$3&startedAgoMin=$4&cooldown=$5" >/dev/null
}
events() { curl -s "$API/__events"; }
n_events() { events | "$PY_BIN" -c 'import json,sys;print(len(json.load(sys.stdin)))'; }

run_keeper() { # run_min rest_min state_file
  INSTABOX_API_KEYS= INSTABOX_API_KEY=x MACHINE_ID=m_test API_BASE="$API" \
  RUN_MINUTES="$1" REST_MINUTES="$2" STATE_FILE="$3" MAX_PARALLEL=8 \
  PY_BIN="$PY_BIN" bash "$ROOT/keeper.sh"
}

LEGACY_STATE="$TMP_TEST_DIR/legacy-state.json"

echo "== 场景 1：跑满 471 分钟 → 应 stop → 等 → start =="
reset x m_test running 471 ""
rm -f "$LEGACY_STATE"
out1="$(run_keeper 470 0.05 "$LEGACY_STATE")"; echo "$out1" | sed 's/^/      /'
ev="$(events)"
n="$(n_events)"
[ "$n" = "2" ] && ok "产生 2 个动作（stop+start）" || bad "动作数应为 2，实际 $n"
first="$(echo "$ev" | "$PY_BIN" -c 'import json,sys;e=json.load(sys.stdin);print(e[0]["action"])')"
second="$(echo "$ev" | "$PY_BIN" -c 'import json,sys;e=json.load(sys.stdin);print(e[1]["action"])')"
[ "$first" = "stop" ] && ok "第一个动作是 stop" || bad "第一个动作是 $first"
[ "$second" = "start" ] && ok "第二个动作是 start" || bad "第二个动作是 $second"
echo "$out1" | grep -q "已重新启动" && ok "日志确认重启成功" || bad "日志没有重启成功"

echo "== 场景 2：只跑了 10 分钟 → 不应动它 =="
reset x m_test running 10 ""
before="$(n_events)"
out2="$(run_keeper 470 0.05 "$LEGACY_STATE")"; echo "$out2" | sed 's/^/      /'
after="$(n_events)"
[ "$before" = "$after" ] && ok "没有触发任何动作" || bad "不该动却被动了"
echo "$out2" | grep -q "还没到 470 分钟" && ok "日志说明未到点" || bad "日志未说明"

echo "== 场景 3：机器被平台停掉且冷却已过 → 应直接拉起 =="
reset x m_test suspended 0 ""
before="$(n_events)"
out3="$(run_keeper 470 0.05 "$LEGACY_STATE")"; echo "$out3" | sed 's/^/      /'
after="$(n_events)"
[ $((after-before)) -eq 1 ] && ok "只下发一次 start" || bad "动作数异常"
out3g="$(events | "$PY_BIN" -c 'import json,sys;e=json.load(sys.stdin);print(e[-1]["action"])')"
[ "$out3g" = "start" ] && ok "最后一个动作是 start" || bad "最后动作是 $out3g"

echo "== 场景 4：冷却中 → 什么都不做 =="
future="$("$PY_BIN" -c 'import time;print(time.strftime("%Y-%m-%dT%H:%M:%SZ",time.gmtime(time.time()+3600)))')"
reset x m_test suspended 0 "$future"
before="$(n_events)"
out4="$(run_keeper 470 0.05 "$LEGACY_STATE")"; echo "$out4" | sed 's/^/      /'
after="$(n_events)"
[ "$before" = "$after" ] && ok "冷却期内没有动作" || bad "冷却期内仍然动了"
echo "$out4" | grep -q "冷却中" && ok "日志说明在冷却" || bad "日志未说明冷却"

echo "== 场景 5：两个 key 自动发现机器；key_b 的列表分页也要走完 =="
reset key_a m_a running 471 ""
reset key_b m_b1 running 10 ""
reset key_b m_b2 suspended 0 ""
MULTI_STATE="$TMP_TEST_DIR/multi-state.json"
out5="$(INSTABOX_API_KEYS=$'main=key_a\nsecond=key_b' INSTABOX_API_KEY= MACHINE_ID=m_b2 \
  API_BASE="$API" RUN_MINUTES=470 REST_MINUTES=0.05 STATE_FILE="$MULTI_STATE" \
  MAX_PARALLEL=8 PY_BIN="$PY_BIN" bash "$ROOT/keeper.sh")"
rc5=$?
echo "$out5" | sed 's/^/      /'
[ "$rc5" -eq 0 ] && ok "多账号运行成功" || bad "多账号返回非 0：$rc5"
echo "$out5" | grep -q "共发现 3 台机器" && ok "两个 key 下的 3 台机器都被发现" || bad "机器发现数量不对"
check5="$(events | "$PY_BIN" -c '
import json,sys
e=json.load(sys.stdin)
a=sorted(x["action"] for x in e if x.get("key")=="key_a" and x.get("machine")=="m_a")
b1=[x for x in e if x.get("key")=="key_b" and x.get("machine")=="m_b1"]
b2=[x["action"] for x in e if x.get("key")=="key_b" and x.get("machine")=="m_b2"]
print("ok" if a==["start","stop"] and not b1 and b2==["start"] else "bad")
')"
[ "$check5" = "ok" ] && ok "只处理到点的 m_a 和停机的 m_b2" || bad "多账号动作不正确：$check5"
state5="$("$PY_BIN" - "$MULTI_STATE" <<'PY'
import json,sys
try:
    d=json.load(open(sys.argv[1]))
    m=d.get("machines",{})
    print("ok" if "m_a" in m and "m_b2" in m and "m_b1" not in m else "bad")
except Exception:
    print("bad")
PY
)"
[ "$state5" = "ok" ] && ok "state.json 按 machine ID 保存" || bad "state.json 结构不正确"

echo "== 场景 6：一个 key 失效时，其它账号仍要继续 =="
reset key_a m_a running 10 ""
before="$(n_events)"
out6="$(INSTABOX_API_KEYS='bad=bad_key,main=key_a' INSTABOX_API_KEY= MACHINE_ID= \
  API_BASE="$API" RUN_MINUTES=470 REST_MINUTES=0.05 STATE_FILE="$TMP_TEST_DIR/partial.json" \
  MAX_PARALLEL=8 PY_BIN="$PY_BIN" bash "$ROOT/keeper.sh")"
rc6=$?
echo "$out6" | sed 's/^/      /'
after="$(n_events)"
[ "$rc6" -ne 0 ] && ok "失效 key 让任务返回非 0，方便 GitHub 报警" || bad "失效 key 被静默忽略"
echo "$out6" | grep -q "无法获取机器列表" && ok "日志指出账号取机器失败" || bad "缺少失败日志"
echo "$out6" | grep -q "共发现 1 台机器" && ok "后续账号仍继续处理" || bad "一个账号失败后中断了其它账号"
[ "$before" = "$after" ] && ok "未到点的正常账号没有被误操作" || bad "失败场景产生了意外动作"

echo
echo "结果：PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]