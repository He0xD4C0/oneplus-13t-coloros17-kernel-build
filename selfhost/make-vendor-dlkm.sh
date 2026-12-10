#!/usr/bin/env bash
# 用本次编出的模块重建 vendor_dlkm.img：strip + ext4 + AVB。
#
# 为什么需要：设备上 /vendor_dlkm 是 super 里的 logical 分区（挂载为 ext4），分区 139 MiB；
# 直接构建出的镜像带调试信息，233 MiB 塞不进去。官方流程（oplus_rebuild_img.sh）同样是
# 先 llvm-strip -S 再打包镜像。
set -euo pipefail

STAGING=${STAGING:?请指定 modules_install 的 staging 目录（含 lib/modules）}
KP=${KP:-$HOME/oneplus_13t_kernel/kernel_platform}
OUT=${OUT:-$(dirname "$STAGING")/vendor_dlkm.repacked.img}
PART_SIZE=${PART_SIZE:-146030592}     # 设备 vendor_dlkm 逻辑分区大小
KEY=${KEY:-$KP/oplus/tools/testkey_rsa4096.pem}
WORK=${WORK:-$HOME/kbuild/pack-dlkm}

STRIP="$KP/prebuilts/clang/host/linux-x86/clang-r510928/bin/llvm-strip"
AVBTOOL="$KP/prebuilts/kernel-build-tools/linux-x86/bin/avbtool"
for f in "$STRIP" "$AVBTOOL" "$KEY"; do [ -e "$f" ] || { echo "缺少：$f"; exit 1; }; done
command -v mke2fs >/dev/null || { echo "缺少 mke2fs"; exit 1; }

rm -rf "$WORK"; mkdir -p "$WORK/root"
cp -a "$STAGING/lib" "$WORK/root/"
ROOT="$WORK/root"
before=$(du -sm "$ROOT" | cut -f1)
mapfile -t kos < <(find "$ROOT" -name '*.ko')
echo "模块数：${#kos[@]}   strip 前：${before} MiB"
"$STRIP" -S "${kos[@]}" 2>/dev/null || true
after=$(du -sm "$ROOT" | cut -f1)
echo "strip 后：${after} MiB（分区上限 $((PART_SIZE/1024/1024)) MiB）"
if [ "$after" -ge $((PART_SIZE/1024/1024)) ]; then echo "strip 后仍超分区，需要进一步处理"; exit 2; fi

# ext4 镜像：块大小 4096；留出 64 KiB 给 AVB footer，否则 avbtool 会以
# "Image size exceeds maximum image size" 拒绝
blocks=$(( (PART_SIZE-131072)/4096 ))
rm -f "$WORK/vendor_dlkm.ext4"
mke2fs -q -t ext4 -b 4096 -F -d "$ROOT" "$WORK/vendor_dlkm.ext4" "$blocks"

# 给 AVB footer 留出空间：缩小文件系统尾部的空闲区（avbtool 要求镜像末尾有空洞）
"$AVBTOOL" add_hash_footer --image "$WORK/vendor_dlkm.ext4" \
  --partition_size "$PART_SIZE" --partition_name vendor_dlkm \
  --algorithm SHA256_RSA4096 --key "$KEY" >/dev/null
cp "$WORK/vendor_dlkm.ext4" "$OUT"

echo "--- 结果 ---"
ls -l "$OUT"
echo "模块数：$(find "$ROOT" -name '*.ko' | wc -l)"
debugfs -R "ls /lib/modules" "$OUT" 2>/dev/null | head -5
"$AVBTOOL" info_image --image "$OUT" 2>/dev/null | grep -E "Image size|Algorithm|Partition name" | head -4
