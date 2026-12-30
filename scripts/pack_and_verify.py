#!/usr/bin/env python3
"""Repack compiled kernel into verified clean PE boot.img with official magiskboot and verify byte-level."""
import hashlib
import lzma
import os
from pathlib import Path
import shutil
import subprocess

ROOT = Path(__file__).resolve().parent.parent
DIST = ROOT / "dist"
MB = ROOT / "tools" / "magiskboot"
MB.chmod(0o755)

work = ROOT / "work_pack"
if work.exists():
    shutil.rmtree(work)
work.mkdir(parents=True)

# 1. Restore clean base boot.img (already stripped of Magisk, verified in build env)
clean_boot = work / "boot_clean.img"
clean_boot.write_bytes(lzma.decompress((ROOT / "base" / "boot_clean.img.xz").read_bytes()))
shutil.copy2(clean_boot, DIST / "boot_clean.img")

def run_mb(cwd: Path, *args: str):
    subprocess.run([str(MB), *args], cwd=str(cwd), check=True)

def sha256(p: Path) -> str:
    return hashlib.sha256(p.read_bytes()).hexdigest()

# 2. Unpack clean boot into separate dir
orig_dir = work / "orig_unpack"
orig_dir.mkdir()
run_mb(orig_dir, "unpack", str(clean_boot))

# 3. Unpack into target dir and replace only kernel segment
tgt_dir = work / "tgt_unpack"
tgt_dir.mkdir()
run_mb(tgt_dir, "unpack", str(clean_boot))
shutil.copy2(DIST / "Image", tgt_dir / "kernel")
run_mb(tgt_dir, "repack", str(clean_boot), str(DIST / "boot_sukisu.img"))

# 4. Verify final boot.img by unpacking again and comparing segments
ver_dir = work / "verify_unpack"
ver_dir.mkdir()
run_mb(ver_dir, "unpack", str(DIST / "boot_sukisu.img"))

assert (ver_dir / "kernel").read_bytes() == (DIST / "Image").read_bytes(), "kernel segment mismatch!"
assert sha256(ver_dir / "ramdisk.cpio") == sha256(orig_dir / "ramdisk.cpio"), "clean ramdisk changed!"
assert sha256(ver_dir / "dtb") == sha256(orig_dir / "dtb"), "dtb changed!"

# Ensure zero Magisk artifacts in clean ramdisk bytes
rd_bytes = (ver_dir / "ramdisk.cpio").read_bytes()
assert b".backup/.magisk" not in rd_bytes and b"magisk64.xz" not in rd_bytes, "Magisk artifacts found!"

out_size = (DIST / "boot_sukisu.img").stat().st_size
print(f"Verified boot_sukisu.img size = {out_size} bytes")

lines = []
for name in ["boot_sukisu.img", "boot_clean.img", "Image"]:
    lines.append(f"{sha256(DIST / name)}  {name}")
(DIST / "SHA256SUMS.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")
print("\n".join(lines))
