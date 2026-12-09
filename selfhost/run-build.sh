#!/usr/bin/env bash
# 在自建机器上跑与 CI 等价的构建。SSH 断联不影响：进程用 setsid+nohup 脱离会话，
# 日志与状态写在 $STATE 下，用 status.sh 随时回看。
#
#   ./run-build.sh                 # 内核 + kpm,container 配置组（默认）
#   KERNEL_EXTRAS=none ./run-build.sh
#   RECOMPILE_EXT_MODULE=1 ./run-build.sh   # 连 vendor 模块一起编（耗时长）
#
# 环境变量：TREE（源码树根）、REPO（本仓库路径）、STATE（日志/状态目录）
set -uo pipefail

TREE=${TREE:-$HOME/build/official-13t}
REPO=${REPO:-$HOME/oneplus-13t-coloros17-kernel-build}
STATE=${STATE:-$HOME/kbuild}
KERNEL_EXTRAS=${KERNEL_EXTRAS:-kpm,container}
RECOMPILE_EXT_MODULE=${RECOMPILE_EXT_MODULE:-0}
EXTRA_KBUILD_ARGS=${EXTRA_KBUILD_ARGS:-}
ALLOW_ANY_TREE_ROOT=1
export ALLOW_ANY_TREE_ROOT TREE_ROOT="$TREE"

mkdir -p "$STATE/logs"
ts=$(date -u +%Y%m%dT%H%M%SZ)
LOG="$STATE/logs/$ts.log"
echo "$LOG" > "$STATE/current-log"
printf '{"log":"%s","started":"%s","extras":"%s","ext_modules":"%s"}\n' \
  "$LOG" "$(date -u +%FT%TZ)" "$KERNEL_EXTRAS" "$RECOMPILE_EXT_MODULE" > "$STATE/current.json"

step() { printf '\n===== [%s] %s =====\n' "$(date -u +%H:%M:%S)" "$*" >>"$LOG"; }
run() { step "$*"; "$@" >>"$LOG" 2>&1; local rc=$?; echo "[exit=$rc] $*" >>"$LOG"; return $rc; }

KP="$TREE/kernel_platform"
export PATH="$KP/prebuilts/build-tools/path/linux-x86:$PATH"

step "开始：extras=$KERNEL_EXTRAS ext_modules=$RECOMPILE_EXT_MODULE tree=$TREE"
if [ ! -f "$KP/oplus/build/oplus_build_kernel.sh" ]; then
  echo "源码树不完整：$KP/oplus/build/oplus_build_kernel.sh 不存在" >>"$LOG"; exit 2
fi

# 0. 可选：把两棵树恢复到干净基线（默认开；保留 out/ 以复用增量构建）
if [ "${RESET_TREE:-1}" = "1" ]; then
  step "恢复源码基线"
  for r in common msm-kernel; do
    git -C "$KP/$r" checkout -- . >>"$LOG" 2>&1 || true
    git -C "$KP/$r" clean -fdq >>"$LOG" 2>&1 || true
    echo "$r @ $(git -C "$KP/$r" rev-parse --short HEAD)" >>"$LOG"
  done
fi

# 1. 打入原生 SUSFS + SukiSU（阶段失败即停）
python3 "$REPO/ci-install-susfs.py" >>"$LOG" 2>&1 || { echo "SUSFS/KSU 安装失败" >>"$LOG"; exit 3; }
# 2. 注入配置组（defconfig 一致性校验降级、KMI 校验关闭都在这一步）
python3 "$REPO/ci-install-extras.py" >>"$LOG" 2>&1 || { echo "配置组注入失败" >>"$LOG"; exit 4; }

# 3. 双配置门禁
cd "$KP" || exit 5
step "双配置门禁"
./tools/bazel build //common:kernel_aarch64_config //msm-kernel:sun_perf_config >>"$LOG" 2>&1 || {
  echo "配置目标构建失败" >>"$LOG"; exit 6; }
python3 "$REPO/ci-check-susfs-config.py" >>"$LOG" 2>&1 || { echo "配置门禁未通过" >>"$LOG"; exit 7; }

# 4. 编译
cd "$TREE" || exit 8
export RECOMPILE_EXT_MODULE
[ -n "$EXTRA_KBUILD_ARGS" ] && export EXTRA_KBUILD_ARGS
mkdir -p out/target/product/sun
step "编译内核（RECOMPILE_EXT_MODULE=$RECOMPILE_EXT_MODULE）"
bash kernel_platform/oplus/build/oplus_build_kernel.sh sun perf >>"$LOG" 2>&1
rc=$?
echo "[exit=$rc] oplus_build_kernel.sh" >>"$LOG"

D="$KP/out/msm-kernel-sun-perf/dist"
if [ ! -f "$D/Image" ] || [ ! -f "$D/boot.img" ]; then
  echo "构建未产出 boot.img/Image" >>"$LOG"; exit 9
fi

# 5. 产物复验 + 模块 CRC 门禁
python3 "$REPO/ci-verify-susfs-artifacts.py" >>"$LOG" 2>&1 || echo "产物复验未通过" >>"$LOG"
KO=$(find "$KP" -name "*.ko" -path "*dist*" | head -1 || true)
if [ -n "$KO" ]; then
  python3 "$REPO/ci-check-module-crc.py" --system-map "$D/System.map" --image "$D/Image" \
    --modules-dir "$(dirname "$KO")" --report "$STATE/module-crc-report.json" >>"$LOG" 2>&1 \
    || echo "模块 CRC 门禁未通过" >>"$LOG"
fi

step "完成：产物在 $D"
ls -l "$D" >>"$LOG" 2>&1
echo DONE >>"$LOG"
