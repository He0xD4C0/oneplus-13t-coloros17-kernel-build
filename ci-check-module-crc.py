#!/usr/bin/env python3
"""核验 vendor 模块与内核的 modversions 兼容性（本地/CI 通用）。

CONFIG_MODVERSIONS=y 且 MODULE_REL_CRCS 时，内核导出的符号 CRC 以普通 32 位值
存放在 __kcrctab / __kcrctab_gpl，符号名在 __ksymtab / __ksymtab_gpl；每个 .ko 的
__versions 段记录它编译时依赖的 (符号, CRC)。二者逐条比对即可在刷机前判定
"这批模块能不能装进这个内核"，其中 module_layout 是所有模块都必须通过的一项。

用法：
  ci-check-module-crc.py --system-map System.map --image Image --modules-dir DIR
退出码：0 全部一致；1 存在不一致或缺符号；2 输入/解析错误。
"""
import argparse
import collections
import json
import os
import re
import struct
import sys
from pathlib import Path

KS_ENTRY = 12  # value_offset, name_offset, namespace_offset (PREL32)


def load_symbols(system_map):
    syms = {}
    for line in open(system_map, encoding="utf-8", errors="replace"):
        parts = line.split()
        if len(parts) == 3:
            try:
                syms[parts[2]] = int(parts[0], 16)
            except ValueError:
                pass
    return syms


class Image:
    def __init__(self, path, text_vaddr):
        self.data = open(path, "rb").read()
        self.v0 = text_vaddr

    def read(self, vaddr, n):
        off = vaddr - self.v0
        if off < 0 or off >= len(self.data):
            return b""
        return self.data[off:off + n]

    def cstr(self, vaddr):
        off = vaddr - self.v0
        end = self.data.find(b"\0", off)
        if off < 0 or end < 0:
            return ""
        return self.data[off:end].decode(errors="replace")


def export_table(img, syms, ks_start, ks_stop, kc_start):
    out = {}
    for i in range((ks_stop - ks_start) // KS_ENTRY):
        ev = ks_start + i * KS_ENTRY
        _, name_off, _ = struct.unpack("<iii", img.read(ev, KS_ENTRY))
        name = img.cstr(ev + 4 + name_off)
        raw = img.read(kc_start + i * 4, 4)
        if name and len(raw) == 4:
            out[name] = struct.unpack("<I", raw)[0]
    return out


def kernel_crcs(system_map, image):
    syms = load_symbols(system_map)
    need = ["_text", "__start___ksymtab", "__stop___ksymtab", "__start___kcrctab",
            "__start___ksymtab_gpl", "__stop___ksymtab_gpl", "__start___kcrctab_gpl"]
    missing = [k for k in need if k not in syms]
    if missing:
        raise RuntimeError("System.map 缺少符号：" + ", ".join(missing))
    img = Image(image, syms["_text"])
    crc = {}
    crc.update(export_table(img, syms, syms["__start___ksymtab"], syms["__stop___ksymtab"],
                            syms["__start___kcrctab"]))
    crc.update(export_table(img, syms, syms["__start___ksymtab_gpl"], syms["__stop___ksymtab_gpl"],
                            syms["__start___kcrctab_gpl"]))
    if not crc:
        raise RuntimeError("没有解析到任何导出符号 CRC")
    return crc


def sections(path):
    """返回 (文件字节, {段名: (偏移, 长度)})，只处理 ELF64 小端。"""
    b = open(path, "rb").read()
    if b[:4] != b"\x7fELF" or b[4] != 2 or b[5] != 1:
        return None
    shoff = struct.unpack("<Q", b[0x28:0x30])[0]
    shentsize = struct.unpack("<H", b[0x3a:0x3c])[0]
    shnum = struct.unpack("<H", b[0x3c:0x3e])[0]
    shstrndx = struct.unpack("<H", b[0x3e:0x40])[0]
    o = shoff + shstrndx * shentsize
    stroff = struct.unpack("<Q", b[o + 24:o + 32])[0]
    strsize = struct.unpack("<Q", b[o + 32:o + 40])[0]
    strtab = b[stroff:stroff + strsize]
    out = {}
    for i in range(shnum):
        o = shoff + i * shentsize
        name, _typ, _flags, _addr, off, size = struct.unpack("<IIQQQQ", b[o:o + 40])
        key = strtab[name:strtab.find(b"\0", name)].decode(errors="replace")
        out[key] = (off, size)
    return b, out


def module_exports(path):
    """模块自身 .ksymtab_strings 里的名字 = 该模块导出给其它模块的符号。"""
    parsed = sections(path)
    if not parsed:
        return set()
    b, s = parsed
    out = set()
    for key in ("__ksymtab_strings", ".ksymtab_strings"):
        if key in s:
            off, size = s[key]
            out.update(x.decode(errors="replace") for x in b[off:off + size].split(b"\0") if x)
            break
    return out


def module_versions(path):
    parsed = sections(path)
    if not parsed:
        return None, None
    b, s = parsed
    vermagic = ""
    if ".modinfo" in s:
        off, size = s[".modinfo"]
        m = re.search(rb"vermagic=([^\x00]+)", b[off:off + size])
        if m:
            vermagic = m.group(1).decode(errors="replace")
    vers = []
    if "__versions" in s:
        off, size = s["__versions"]
        for k in range(size // 64):
            crc = struct.unpack("<Q", b[off + k * 64:off + k * 64 + 8])[0]
            name = b[off + k * 64 + 8:off + k * 64 + 64].split(b"\0")[0].decode(errors="replace")
            vers.append((name, crc))
    return vermagic, vers


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--system-map", required=True)
    ap.add_argument("--image", required=True)
    ap.add_argument("--modules-dir", required=True)
    ap.add_argument("--report", default="")
    args = ap.parse_args()

    crc = kernel_crcs(args.system_map, args.image)
    files = sorted(p for p in Path(args.modules_dir).rglob("*.ko"))
    if not files:
        print("错误：%s 下没有 .ko" % args.modules_dir)
        return 2
    # 模块之间可互相提供符号：由同批模块导出即视为满足（与 AOSP 的
    # check_buildtime_symbol_protection 判定一致）。
    provided = set()
    for path in files:
        provided |= module_exports(path)
    print("同批模块导出的符号 %d 个" % len(provided))

    stats = collections.Counter()
    bad_modules = []
    bad_symbols = collections.Counter()
    for path in files:
        vermagic, vers = module_versions(path)
        if vers is None:
            continue
        ok = bad = missing = 0
        for name, want in vers:
            got = crc.get(name)
            if got is None and name in provided:
                ok += 1
                continue
            if got is None:
                missing += 1
                bad_symbols[name] += 1
            elif got != want:
                bad += 1
                bad_symbols[name] += 1
            else:
                ok += 1
        stats["ok"] += ok
        stats["crc_mismatch"] += bad
        stats["not_exported"] += missing
        if bad or missing:
            bad_modules.append({"module": path.name, "vermagic": vermagic, "ok": ok,
                                "crc_mismatch": bad, "not_exported": missing})

    total_mod = len(files)
    print("内核导出符号 %d 个；模块 %d 个；符号引用 %d 条"
          % (len(crc), total_mod, stats["ok"] + stats["crc_mismatch"] + stats["not_exported"]))
    print("  匹配 %d | CRC 不符 %d | 内核未导出 %d"
          % (stats["ok"], stats["crc_mismatch"], stats["not_exported"]))
    if "module_layout" in crc:
        print("  本内核 module_layout = 0x%08x" % crc["module_layout"])
    if bad_modules:
        print("  不一致模块 %d/%d，最严重：%s" % (len(bad_modules), total_mod,
              json.dumps(sorted(bad_modules, key=lambda m: -(m["crc_mismatch"] + m["not_exported"]))[:3],
                         ensure_ascii=False)))
        print("  出现最多的不一致符号：%s" % json.dumps(bad_symbols.most_common(5), ensure_ascii=False))
    else:
        print("  全部模块与内核 CRC 一致")

    if args.report:
        report_path = Path(args.report)
        report_path.parent.mkdir(parents=True, exist_ok=True)
        report_path.write_text(json.dumps({
            "kernel_exports": len(crc),
            "module_layout_crc": "0x%08x" % crc.get("module_layout", 0),
            "modules": total_mod,
            "symbol_refs": stats["ok"] + stats["crc_mismatch"] + stats["not_exported"],
            "matched": stats["ok"],
            "crc_mismatch": stats["crc_mismatch"],
            "not_exported": stats["not_exported"],
            "bad_modules": bad_modules,
            "top_bad_symbols": bad_symbols.most_common(20),
        }, ensure_ascii=False, indent=2), encoding="utf-8")
        print("  报告：%s" % args.report)

    return 0 if not bad_modules else 1


if __name__ == "__main__":
    sys.exit(main())
