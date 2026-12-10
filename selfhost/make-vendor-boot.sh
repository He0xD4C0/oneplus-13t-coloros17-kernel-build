#!/usr/bin/env bash
# 用本次编译的产物重新打包 vendor_boot.img。
#
# 为什么需要：官方 vendor_boot 由完整 Android 构建（mk_android.sh）产出，本机只有
# kernel_platform；直接 build 出来的 vendor_boot.img 用的是 kernel 模块布局
# （lib/modules/<ver>/kernel/...，无 modules.load），而设备 first-stage init 期望
# 扁平 /lib/modules/*.ko + modules.load/dep/alias/softdep（原厂镜像就是这样）。
#
# 输入：$DIST 下的 *.ko、vendor_boot.modules.load、vendor-bootconfig.img、
#       board_extra_bootconfig_*；原厂 fstab（FIRST_STAGE_FSTAB）。
set -euo pipefail

DIST=${DIST:?请指定产物目录（含 boot.img/vendor_boot.img/*.ko）}
KP=${KP:-$HOME/oneplus_13t_kernel/kernel_platform}
FIRST_STAGE_FSTAB=${FIRST_STAGE_FSTAB:?请指定原厂 first_stage_ramdisk/fstab.qcom}
OUT=${OUT:-$DIST/vendor_boot.repacked.img}
PART_SIZE=${PART_SIZE:-100663296}     # 与设备 vendor_boot 分区一致
KEY=${KEY:-$KP/oplus/tools/testkey_rsa4096.pem}
WORK=${WORK:-$HOME/kbuild/pack}

TOOLS="$HOME/kbuild/bin"
LZ4="$TOOLS/lz4"
[ -x "$LZ4" ] || { echo "缺少 lz4：$LZ4"; exit 1; }
STRIP="$KP/prebuilts/clang/host/linux-x86/clang-r510928/bin/llvm-strip"
MKBOOTIMG="$KP/tools/mkbootimg/mkbootimg.py"
AVBTOOL="$KP/prebuilts/kernel-build-tools/linux-x86/bin/avbtool"
for f in "$STRIP" "$MKBOOTIMG" "$AVBTOOL" "$KEY" "$FIRST_STAGE_FSTAB"; do
  [ -e "$f" ] || { echo "缺少：$f"; exit 1; }
done

rm -rf "$WORK"; mkdir -p "$WORK/root/lib/modules" "$WORK/root/first_stage_ramdisk"
ROOT="$WORK/root"

# 内核版本串（决定 lib/modules/<ver> 之外的 modules.dep 头）
VER=$(strings "$DIST/Image" 2>/dev/null | grep -m1 -oE '6\.6\.[0-9]+-android[0-9.]+-o[^ ]*' || true)
[ -n "$VER" ] || VER="6.6.118-android15-8-o-4k"
echo "内核版本串：$VER"

# 1. 复制 first-stage 名单里的模块（扁平），逐个 strip
LIST="$DIST/vendor_boot.modules.load"
[ -f "$LIST" ] || { echo "缺少 $LIST"; exit 1; }
# 全量模块来自 modules_install 的 staging（dist 只是子集）
MODULES_SRC=${MODULES_SRC:-$(find "$KP/bazel-bin" -type d -path "*sun_perf_modules_install/staging/lib/modules" -print -quit 2>/dev/null)}
[ -d "$MODULES_SRC" ] || MODULES_SRC="$DIST"
echo "模块来源：$MODULES_SRC"
copied=0; missing=0
while read -r name; do
  [ -n "$name" ] || continue
  base=$(basename "$name")
  src="$DIST/$name"
  [ -f "$src" ] || src=$(find "$MODULES_SRC" -name "$base" -print -quit 2>/dev/null || true)
  if [ -z "$src" ] || [ ! -f "$src" ]; then
    echo "  缺模块：$name"; missing=$((missing+1)); continue
  fi
  cp "$src" "$ROOT/lib/modules/$base"
  copied=$((copied+1))
done < "$LIST"
echo "first-stage 模块：复制 $copied 个，缺 $missing 个"

# 2. strip（原厂同样是 strip 过的）
"$STRIP" -S "$ROOT"/lib/modules/*.ko 2>/dev/null || true

# 3. fstab
cp "$FIRST_STAGE_FSTAB" "$ROOT/first_stage_ramdisk/fstab.qcom"

# 4. depmod 要求 lib/modules/<ver>/ 布局，生成后再扁平化并改写 dep 里的路径
mkdir -p "$ROOT/lib/modules/$VER"
mv "$ROOT"/lib/modules/*.ko "$ROOT/lib/modules/$VER/"
depmod -b "$ROOT" "$VER" 2>&1 | head -5 || true
mv "$ROOT"/lib/modules/$VER/*.ko "$ROOT/lib/modules/" 2>/dev/null || true
# depmod 把 dep/alias/softdep 写在 <ver>/ 下，需要一并搬到扁平目录
mv "$ROOT"/lib/modules/$VER/modules.* "$ROOT/lib/modules/" 2>/dev/null || true
rmdir "$ROOT/lib/modules/$VER" 2>/dev/null || true
# 首阶段加载清单与黑名单（原厂 ramdisk 里同样有这两个文件）
# modules.load 原文是带路径的名字，扁平化后必须改成 basename
sed 's#^.*/##' "$DIST/vendor_boot.modules.load" > "$ROOT/lib/modules/modules.load"
cp "$DIST/vendor_dlkm.modules.blocklist" "$ROOT/lib/modules/modules.blocklist" 2>/dev/null || true
python3 - "$ROOT/lib/modules" <<'PY'
import os,re,sys
d=sys.argv[1]
for name in ("modules.dep","modules.softdep","modules.alias","modules.symbols"):
    p=os.path.join(d,name)
    if not os.path.exists(p): continue
    out=[]
    for line in open(p,encoding="utf-8",errors="replace"):
        parts=line.rstrip("\n").split(" ")
        parts=[os.path.basename(x) if x.endswith(".ko") or ".ko:" in x else x for x in parts]
        line=" ".join(parts)
        line=re.sub(r"kernel/[\w\-./]+\.ko:", lambda m: os.path.basename(m.group(0))[:-1]+":", line)
        out.append(line+"\n")
    open(p,"w",encoding="utf-8").writelines(out)
print("已扁平化 modules.dep/softdep/alias/symbols")
PY

# 5. cpio newc + LZ4 legacy
( cd "$ROOT" && find . | cpio -o -H newc --quiet ) > "$WORK/ramdisk.cpio"
"$LZ4" -l -12 -f "$WORK/ramdisk.cpio" "$WORK/ramdisk.lz4" >/dev/null

# 6. 复用原 vendor_boot 头的 cmdline，bootconfig 用产物里的两份拼接
python3 - "$DIST/vendor_boot.img" "$WORK/cmdline.txt" <<'PY'
import struct,sys
b=open(sys.argv[1],"rb").read(2500)
cmd=b[28:28+2048].split(b"\0")[0].decode()
open(sys.argv[2],"w").write(cmd)
print("复用 cmdline:",cmd[:120])
PY
CMDLINE=${CMDLINE_OVERRIDE:-$(cat "$WORK/cmdline.txt")}
if [ -n "${BOOTCONFIG:-}" ]; then
  cp "$BOOTCONFIG" "$WORK/bootconfig.img"
else
  cat "$DIST/vendor-bootconfig.img" "$DIST"/board_extra_bootconfig_* > "$WORK/bootconfig.img" 2>/dev/null || cp "$DIST/vendor-bootconfig.img" "$WORK/bootconfig.img"
fi

python3 "$MKBOOTIMG" --header_version 4 --pagesize 4096 \
  --vendor_boot "$WORK/vendor_boot.raw" \
  --vendor_ramdisk "$WORK/ramdisk.lz4" \
  --vendor_cmdline "$CMDLINE" \
  --vendor_bootconfig "$WORK/bootconfig.img" >/dev/null

# 7. 填充到分区大小并加 AVB footer（与原厂一致：SHA256_RSA4096）
"$AVBTOOL" add_hash_footer --image "$WORK/vendor_boot.raw" \
  --partition_size "$PART_SIZE" --partition_name vendor_boot \
  --algorithm SHA256_RSA4096 --key "$KEY" >/dev/null
cp "$WORK/vendor_boot.raw" "$OUT"

echo "--- 结果 ---"
ls -l "$OUT"
"$AVBTOOL" info_image --image "$OUT" 2>/dev/null | grep -E "Image size|Algorithm|Salt|Digest|Partition name" | head -6
echo "ramdisk 大小：$(stat -c %s "$WORK/ramdisk.lz4")  模块数：$(ls "$ROOT"/lib/modules/*.ko | wc -l)"
