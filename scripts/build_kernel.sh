#!/usr/bin/env bash
set -euxo pipefail

KERNEL_COMMIT="b96c0ee9d4f877b684014cde1e891c34faa49e0e"
SUKISU_COMMIT="c60f21b9e00e35e898f8d21e0612465b76b9beec"
THIN_LTO="${THIN_LTO:-true}"

WS="$GITHUB_WORKSPACE"
WORK="$WS/work"
KSRC="$WORK/kernel"
SROOT="$WORK/sukisu"
mkdir -p "$WORK"

echo "==== 1. Fetch pinned kernel and SukiSU sources (tarballs, no .git) ===="
curl -fL --retry 4 --connect-timeout 20 -o "$WORK/kernel.tar.gz" \
  "https://codeload.github.com/Roynas-Android-Playground/kernel_lenovo_tb128fu/tar.gz/$KERNEL_COMMIT"
curl -fL --retry 4 --connect-timeout 20 -o "$WORK/sukisu.tar.gz" \
  "https://codeload.github.com/SukiSU-Nova/SukiSU-Nova/tar.gz/$SUKISU_COMMIT"

mkdir -p "$KSRC" "$SROOT"
tar -xzf "$WORK/kernel.tar.gz" -C "$KSRC" --strip-components=1
tar -xzf "$WORK/sukisu.tar.gz" -C "$SROOT" --strip-components=1

grep -q '^SUBLEVEL = 325' "$KSRC/Makefile" || { echo "Unexpected kernel SUBLEVEL"; exit 1; }
# Remove vendor localversion fragments (localversion-cip / localversion-st)
rm -f "$KSRC"/localversion-*

echo "==== 2. Wire SukiSU Nova v3.0.0 into kernel/drivers/kernelsu ===="
cd "$KSRC"
rm -rf drivers/kernelsu
cp -a "$SROOT/kernel" drivers/kernelsu
cp -a "$SROOT/uapi" drivers/kernelsu/uapi

grep -q "kernelsu/" drivers/Makefile || printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> drivers/Makefile
grep -q 'drivers/kernelsu/Kconfig' drivers/Kconfig || sed -i '/^endmenu/i source "drivers/kernelsu/Kconfig"' drivers/Kconfig

echo "==== 3. Backport path_umount and apply verified 4.19 shims ===="
bash "$WS/patches/path_umount_backport.sh" .
grep -q '^int path_umount' fs/namespace.c

bash "$WS/patches/compat419.sh"
# Hard verification that compat419 applied completely (not partially)
test -f drivers/kernelsu/ksu419_selinux_stub.c
grep -q 'ksu419 injector' drivers/kernelsu/runtime/ksud_integration.c
grep -q 'ksu419_sid_retry_fn' drivers/kernelsu/selinux/selinux.c

echo "==== 3a. Fix stale mmap_sem field references in huge_mm.h (mmap_lock rename) ===="
sed -i 's|&vma->vm_mm->mmap_sem|&vma->vm_mm->mmap_lock|g' include/linux/huge_mm.h

echo "==== 3b. Makefile warning-flag compatibility for clang 14 ===="
sed -i 's|KBUILD_CFLAGS += -Wno-cast-function-type-strict|KBUILD_CFLAGS += $(call cc-option,-Wno-cast-function-type-strict)|g' scripts/Makefile.extrawarn
sed -i 's|KBUILD_CFLAGS += -Wno-enum-compare-conditional|KBUILD_CFLAGS += $(call cc-option,-Wno-enum-compare-conditional)|g' scripts/Makefile.extrawarn
sed -i 's|KBUILD_CFLAGS += -Wno-enum-enum-conversion|KBUILD_CFLAGS += $(call cc-option,-Wno-enum-enum-conversion)|g' scripts/Makefile.extrawarn
sed -i 's|CLANG_FLAGS += -Werror=unknown-warning-option|CLANG_FLAGS += -Wno-error=unknown-warning-option|g' Makefile
grep -n 'cast-function-type-strict\|unknown-warning-option' scripts/Makefile.extrawarn Makefile || true

echo "==== 4. Download AOSP clang r450784d (fallback r450784e) ===="
TC=""
for rel in clang-r450784d clang-r450784e; do
  for br in master-kernel-build-2022 master-kernel-build-2023; do
    url="https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/heads/$br/$rel.tar.gz"
    echo "Trying $url"
    if curl -fL --retry 2 --connect-timeout 20 -o /tmp/clang.tar.gz "$url"; then
      rm -rf /tmp/clang-tc && mkdir -p /tmp/clang-tc
      tar -xzf /tmp/clang.tar.gz -C /tmp/clang-tc
      if [ -x /tmp/clang-tc/bin/clang ] && [ -x /tmp/clang-tc/bin/ld.lld ]; then
        TC="/tmp/clang-tc"
        break 2
      fi
    fi
  done
done
if [ -z "$TC" ]; then
  echo "::error::Failed to download AOSP clang r450784d / r450784e"
  exit 1
fi
export PATH="$TC/bin:$PATH"
echo "TC=$TC" >> "$GITHUB_ENV"
echo "$TC/bin" >> "$GITHUB_PATH"
"$TC/bin/clang" --version
"$TC/bin/ld.lld" --version

echo "==== 5. Configure with PE stock config + minimal SukiSU deltas ===="
mkdir -p out
gunzip -c "$WS/base/config.stock.gz" > out/.config

bash scripts/config --file out/.config \
  -e KPROBES -e KRETPROBES \
  -e KALLSYMS -e KALLSYMS_ALL -e EXT4_FS \
  -e ANDROID_VENDOR_HOOKS \
  --set-val KSU y \
  -d KPM \
  -d CC_WERROR \
  -d TRANSPARENT_HUGEPAGE \
  -d TRANSPARENT_HUGE_PAGECACHE \
  -d LOCALVERSION_AUTO \
  --set-str LOCALVERSION "-Grass-perf"

if [ "$THIN_LTO" = "true" ]; then
  bash scripts/config --file out/.config -e LTO -e LTO_CLANG -e THINLTO -d LTO_NONE
else
  bash scripts/config --file out/.config -d LTO -d LTO_CLANG -d THINLTO -e LTO_NONE
fi

MAKE_ARGS=(
  O=out ARCH=arm64
  CC="$TC/bin/clang"
  CLANG_TRIPLE=aarch64-linux-gnu-
  CROSS_COMPILE=aarch64-linux-gnu-
  CROSS_COMPILE_COMPAT=arm-linux-gnueabi-
  LD="$TC/bin/ld.lld"
  AR="$TC/bin/llvm-ar"
  NM="$TC/bin/llvm-nm"
  OBJCOPY="$TC/bin/llvm-objcopy"
  OBJDUMP="$TC/bin/llvm-objdump"
  STRIP="$TC/bin/llvm-strip"
)

make "${MAKE_ARGS[@]}" olddefconfig

echo "==== 6. Verify final .config ===="
grep -E '^CONFIG_(KSU|KPM|KPROBES|KRETPROBES|LTO|LTO_CLANG|THINLTO|LTO_NONE|LOCALVERSION|KALLSYMS_ALL|EROFS_FS|F2FS_FS)=' out/.config || true
grep -q '^CONFIG_KSU=y' out/.config || { echo "CONFIG_KSU is not builtin y!"; exit 1; }
grep -q '^CONFIG_KPROBES=y' out/.config || { echo "CONFIG_KPROBES not enabled!"; exit 1; }
grep -q '^CONFIG_ANDROID_VENDOR_HOOKS=y' out/.config || { echo "ANDROID_VENDOR_HOOKS not enabled!"; exit 1; }

echo "==== 7. Early compile check: drivers/kernelsu first (fast feedback) ===="
export KBUILD_BUILD_USER="nobody"
export KBUILD_BUILD_HOST="android-build"
make "${MAKE_ARGS[@]}" -j"$(nproc)" prepare
make "${MAKE_ARGS[@]}" -j"$(nproc)" security/selinux/
if ! make "${MAKE_ARGS[@]}" -k -j"$(nproc)" drivers/kernelsu/ > "$WS/work/ksu_check.log" 2>&1; then
  echo "==== drivers/kernelsu failed to compile; error lines below ===="
  grep -E "error:|fatal error" "$WS/work/ksu_check.log" | head -80 || true
  exit 1
fi
echo "drivers/kernelsu compiled OK; continuing full Image link..."

echo "==== 8. Compile full Image ===="
make "${MAKE_ARGS[@]}" -j"$(nproc)" Image 2>&1 | tee "$WS/work/build.log"

REL="$(cat out/include/config/kernel.release)"
echo "kernel.release = $REL"
if [ "$REL" != "4.19.325-Grass-perf" ]; then
  echo "::error::Unexpected kernel.release: $REL (expected 4.19.325-Grass-perf)"
  exit 1
fi

mkdir -p "$WS/dist"
cp out/arch/arm64/boot/Image "$WS/dist/Image"
cp out/.config "$WS/dist/config.used"
{
  echo "Kernel source: Roynas-Android-Playground/kernel_lenovo_tb128fu@$KERNEL_COMMIT"
  echo "SukiSU source: SukiSU-Nova/SukiSU-Nova@$SUKISU_COMMIT (tag v3.0.0, UAPI 6)"
  echo "Toolchain: $("$TC/bin/clang" --version | head -1)"
  echo "THIN_LTO=$THIN_LTO"
  echo "kernel.release=$REL"
} > "$WS/dist/build_info.txt"
