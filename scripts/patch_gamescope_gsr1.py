#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
# Copyright (C) 2026 Jerry-zirui (https://github.com/Jerry-zirui/SteamOS_on_zflip5)
#
# Compile shaders/cs_nis_gsr1.comp with glslangValidator and patch both
# embedded _ZL6cs_nis and _ZL11cs_nis_fp16 SPIR-V arrays inside Gamescope's
# .rodata section, preserving every SteamOS/Deckard/sm8650 binary patch
# (including GAMESCOPE_PREFER_8BIT) bit-for-bit.
#
# Padding uses a spec-compliant SPIR-V OpSourceContinued debug instruction
# (zero GPU runtime cost) and is verified with spirv-val before writing.
import argparse
import os
import shutil
import struct
import subprocess
import sys
import tempfile

SPIRV_MAGIC = 0x07230203
OP_SOURCE = 3
OP_SOURCE_CONTINUED = 2
OP_SOURCE_EXTENSION = 4


def parse_elf_symbols(elf: bytes, target_names: set[str]) -> dict[str, tuple[int, int]]:
    if elf[:4] != b"\x7fELF" or elf[4] != 2 or elf[5] != 1:
        raise RuntimeError("Not a little-endian ELF64 binary")

    e_shoff = struct.unpack_from("<Q", elf, 40)[0]
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", elf, 58)

    sections = []
    for i in range(e_shnum):
        off = e_shoff + i * e_shentsize
        sections.append(struct.unpack_from("<IIQQQQIIQQ", elf, off))

    shstr_off = sections[e_shstrndx][4]
    sec_by_name = {}
    for idx, s in enumerate(sections):
        end = elf.index(b"\0", shstr_off + s[0])
        name = elf[shstr_off + s[0]:end].decode("ascii", errors="replace")
        sec_by_name[name] = (idx, s)

    if ".symtab" not in sec_by_name or ".strtab" not in sec_by_name:
        raise RuntimeError("ELF binary is stripped (missing .symtab/.strtab)")

    _, symtab = sec_by_name[".symtab"]
    _, strtab = sec_by_name[".strtab"]
    sym_off, sym_size, sym_entsize = symtab[4], symtab[5], symtab[9]
    str_off = strtab[4]

    found = {}
    for pos in range(sym_off, sym_off + sym_size, sym_entsize):
        st_name, st_info, st_other, st_shndx, st_value, st_size = struct.unpack_from("<IBBHQQ", elf, pos)
        end = elf.index(b"\0", str_off + st_name)
        name = elf[str_off + st_name:end].decode("ascii", errors="replace")
        if name in target_names:
            sec = sections[st_shndx]
            file_off = sec[4] + (st_value - sec[3])
            found[name] = (file_off, st_size)
    return found


def pad_spirv_exact(spv: bytes, target_size: int) -> bytes:
    if target_size % 4 != 0 or len(spv) % 4 != 0:
        raise RuntimeError("SPIR-V sizes must be multiples of 4 bytes")
    if len(spv) > target_size:
        raise RuntimeError(f"Compiled SPIR-V ({len(spv)} B) exceeds slot size ({target_size} B)")
    if len(spv) == target_size:
        return spv

    pad_words = (target_size - len(spv)) // 4
    words = list(struct.unpack(f"<{len(spv) // 4}I", spv))
    if words[0] != SPIRV_MAGIC:
        raise RuntimeError("Invalid SPIR-V magic")

    # Find end of OpSource / OpSourceContinued block (must precede OpSourceExtension)
    idx = 5
    insert_at = None
    while idx < len(words):
        wc = words[idx] >> 16
        op = words[idx] & 0xFFFF
        if wc == 0:
            raise RuntimeError("Corrupt SPIR-V instruction (word count 0)")
        if op in (OP_SOURCE, OP_SOURCE_CONTINUED):
            insert_at = idx + wc
        elif insert_at is not None:
            break
        idx += wc

    if insert_at is None:
        raise RuntimeError("No OpSource instruction found in SPIR-V for OpSourceContinued padding")

    # Emit one or more OpSourceContinued instructions totaling exactly pad_words words
    pad_insts = []
    rem = pad_words
    while rem > 0:
        # Minimum OpSourceContinued is 2 words (header + 4-byte null-terminated string).
        # If rem == 1, impossible with a single 2-word op; split previous chunk if needed.
        if rem == 1:
            raise RuntimeError("Cannot pad by exactly 1 word (adjust shader by 1 dummy op)")
        chunk = min(rem, 65530)
        if rem - chunk == 1:
            chunk -= 1
        str_bytes = b" " * ((chunk - 1) * 4 - 1) + b"\0"
        header = (chunk << 16) | OP_SOURCE_CONTINUED
        pad_insts.append(header)
        pad_insts.extend(struct.unpack(f"<{chunk - 1}I", str_bytes))
        rem -= chunk

    out_words = words[:insert_at] + pad_insts + words[insert_at:]
    out = struct.pack(f"<{len(out_words)}I", *out_words)
    assert len(out) == target_size
    return out


def main() -> int:
    ap = argparse.ArgumentParser(description="Patch Gamescope embedded cs_nis shaders with Snapdragon GSR 1.0")
    ap.add_argument("--shader", required=True, help="Path to cs_nis_gsr1.comp")
    ap.add_argument("--input", default="/usr/bin/gamescope.orig", help="Input original gamescope binary")
    ap.add_argument("--output", default="/usr/bin/gamescope", help="Output patched gamescope binary")
    ap.add_argument("--badge", type=int, choices=[0, 1], default=1, help="SHOW_GSR_BADGE (1=on, 0=off)")
    args = ap.parse_args()

    # Auto-create backup if patching /usr/bin/gamescope in-place and .orig doesn't exist yet
    if args.input == "/usr/bin/gamescope.orig" and not os.path.exists(args.input):
        if not os.path.exists("/usr/bin/gamescope"):
            raise RuntimeError("/usr/bin/gamescope not found")
        shutil.copy2("/usr/bin/gamescope", args.input)
        print(f"Backed up original binary to {args.input}")

    elf = bytearray(open(args.input, "rb").read())
    targets = {"_ZL6cs_nis", "_ZL11cs_nis_fp16"}
    syms = parse_elf_symbols(bytes(elf), targets)
    missing = targets - set(syms.keys())
    if missing:
        raise RuntimeError(f"Missing symbols in {args.input}: {missing}")

    with tempfile.TemporaryDirectory() as td:
        raw_spv_path = os.path.join(td, "cs_nis_gsr1.spv")
        cmd = [
            "glslangValidator", "-V", "--target-env", "vulkan1.0",
            f"-DSHOW_GSR_BADGE={args.badge}",
            "-S", "comp", "-o", raw_spv_path, args.shader,
        ]
        subprocess.run(cmd, check=True)
        subprocess.run(["spirv-val", "--target-env", "vulkan1.0", raw_spv_path], check=True)
        raw_spv = open(raw_spv_path, "rb").read()
        print(f"Compiled & validated GSR 1.0 SPIR-V: {len(raw_spv)} bytes (SHOW_GSR_BADGE={args.badge})")

        for name in ("_ZL6cs_nis", "_ZL11cs_nis_fp16"):
            foff, size = syms[name]
            orig_magic = struct.unpack_from("<I", elf, foff)[0]
            if orig_magic != SPIRV_MAGIC:
                raise RuntimeError(f"{name} at 0x{foff:x} has unexpected magic 0x{orig_magic:08x}")
            padded = pad_spirv_exact(raw_spv, size)
            val_path = os.path.join(td, f"{name}.spv")
            open(val_path, "wb").write(padded)
            subprocess.run(["spirv-val", "--target-env", "vulkan1.0", val_path], check=True)
            elf[foff:foff + size] = padded
            print(f"Patched & validated {name}: offset=0x{foff:x}, size={size} B")

    tmp_out = args.output + ".gsr1.tmp"
    st = os.stat(args.input)
    with open(tmp_out, "wb") as f:
        f.write(elf)
    os.chmod(tmp_out, st.st_mode & 0o7777)
    os.replace(tmp_out, args.output)
    # Preserve Linux file capabilities (e.g. cap_sys_nice=eip on /usr/bin/gamescope)
    if shutil.which("getcap") and shutil.which("setcap"):
        cap_out = subprocess.check_output(["getcap", args.input], text=True).strip()
        parts = cap_out.split()
        if len(parts) >= 2:
            subprocess.run(["setcap", parts[-1], args.output], check=True)
            print(f"Preserved capabilities: {parts[-1]}")
    print(f"Installed GSR 1.0 patched gamescope -> {args.output}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
