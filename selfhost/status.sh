#!/usr/bin/env bash
# 回看自建机器上的构建进度：进程是否还在、进度百分比、最近日志、错误摘要。
#   ./status.sh          # 概要
#   ./status.sh -f       # 跟随日志（tail -f，Ctrl-C 退出）
set -uo pipefail
STATE=${STATE:-$HOME/kbuild}
LOG=${1:-}
if [ "$LOG" = "-f" ]; then
  exec tail -f "$(cat "$STATE/current-log")"
fi
[ -n "$LOG" ] && [ -f "$LOG" ] || LOG=$(cat "$STATE/current-log" 2>/dev/null || true)
if [ -z "$LOG" ] || [ ! -f "$LOG" ]; then echo "没有找到构建日志（$STATE/current-log）"; exit 1; fi

echo "日志：$LOG"
echo "元信息：$(cat "$STATE/current.json" 2>/dev/null)"
if pgrep -f "oplus_build_kernel.sh|tools/bazel|run-build.sh" >/dev/null 2>&1; then
  echo "状态：运行中（$(pgrep -fc "oplus_build_kernel.sh|tools/bazel|run-build.sh") 个相关进程）"
else
  echo "状态：无活跃进程"
fi
python3 - "$STATE/current.json" "$LOG" <<'PY'
import json,os,sys,datetime
meta,log=sys.argv[1],sys.argv[2]
try: st=datetime.datetime.fromisoformat(json.load(open(meta))["started"].replace("Z","+00:00"))
except Exception: st=None
now=datetime.datetime.now(datetime.timezone.utc)
age=int((now-st).total_seconds()) if st else None
idle=int(now.timestamp()-os.path.getmtime(log))
print("已运行：%s；最近写入：%d 秒前；日志 %d KB" % (
    ("%dh%02dm" % (age//3600, age%3600//60)) if age else "未知", idle, os.path.getsize(log)//1024))
PY
echo
echo "== 最后进度 =="
grep -oE '\[[0-9,]+ / [0-9,]+\]' "$LOG" | tail -3 || echo "（尚未进入 bazel 编译阶段）"
echo
echo "== 错误摘要 =="
grep -aiE 'error|failed|未通过|exit=[1-9]' "$LOG" | tail -8 || echo "（无）"
echo
echo "== 最近 15 行 =="
tail -15 "$LOG"
echo
echo "== 阶段标记 =="
grep -aE '^===== ' "$LOG" | tail -8
