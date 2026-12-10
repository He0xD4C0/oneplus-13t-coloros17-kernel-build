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
# $STATE/bin 里放兼容垫片（例如把 --batch 映射为 -t 的 patch），优先于系统工具
export PATH="$STATE/bin:$KP/prebuilts/build-tools/path/linux-x86:$PATH"
# 重跑前清空 $STATE/work 的内容（上游脚本用 mkdir(exist_ok=False)，父目录必须存在）
mkdir -p "$STATE/work"
find "$STATE/work" -mindepth 1 -delete 2>/dev/null || true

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
    git -C "$KP/$r" clean -fdXq >>"$LOG" 2>&1 || true
    echo "$r @ $(git -C "$KP/$r" rev-parse --short HEAD)" >>"$LOG"
  done
  # 上次运行残留的 KSU 源码目录（安装脚本用 mkdir(exist_ok=False)）
  rm -rf "$KP/KernelSU"
fi

# 0.5 补齐 ci-assemble.py 在装配阶段会建的符号链接（bazel 加载 //build:... 需要）
for pair in "kernel_platform/build/msm_kernel_extensions.bzl:../msm-kernel/msm_kernel_extensions.bzl" \
            "kernel_platform/.source_date_epoch_dir:common" \
            "kernel_platform/build_with_bazel.py:msm-kernel/build_with_bazel.py"; do
  link=${pair%%:*}; target=${pair#*:}
  [ -e "$TREE/$link" ] && continue
  [ -e "$TREE/$(dirname "$link")/$target" ] || continue
  ln -sfn "$target" "$TREE/$link" && echo "建立软链接 $link -> $target" >>"$LOG"
done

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

# 4.5 产物与门禁配置一致性：增量构建可能留下与当前 .config 不符的旧 Image
step "产物配置一致性"
python3 - "$D/Image" "$KP/bazel-bin/msm-kernel/sun_perf_config/out_dir/.config" <<'PY' >>"$LOG" 2>&1
import gzip,io,sys
img,cfg=sys.argv[1],sys.argv[2]
b=open(img,"rb").read(); i=b.find(b"IKCFG_ST"); j=b.find(b"IKCFG_ED",i)
if i<0: print("产物无内嵌配置，跳过"); raise SystemExit(0)
emb=gzip.GzipFile(fileobj=io.BytesIO(b[i+8:j])).read().decode("utf-8","replace")
want={l.split("=")[0].strip("# "):l for l in open(cfg,encoding="utf-8",errors="replace").read().splitlines() if l.startswith("CONFIG_") or l.startswith("# CONFIG_")}
missing=[]
for line in emb.splitlines():
    if not line.startswith(("CONFIG_","# CONFIG_")): continue
    k=line.split("=")[0].strip("# ")
    w=want.get(k)
    if w is not None and w!=line and (line.startswith("CONFIG_") or w.startswith("CONFIG_")):
        missing.append((k,w,line))
print("内嵌配置与门禁配置差异项:",len(missing))
for k,w,e in missing[:10]: print(" ",k,"门禁:",w,"产物:",e)
if missing: raise SystemExit(3)
PY
if [ $? -ne 0 ]; then echo "产物与配置不一致（疑似增量缓存），本轮结果不可用" >>"$LOG"; fi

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
