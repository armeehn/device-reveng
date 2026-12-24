#!/usr/bin/env bash
# Build a mainline Linux boot image for the GT6-EAU that runs from RAM only: the panel shows
# the console, the bench laptop sees a USB serial shell and a network link. Nothing is
# flashed; the image is for `fastboot boot` (BENCH.md).
#
# Usage: os/mainline/build.sh LINUX_TREE STOCK_BOOT BUSYBOX OUT_DIR
#   LINUX_TREE  a v6.18 checkout (git clone --depth 1 -b v6.18 …/stable/linux.git)
#   STOCK_BOOT  the unit's stock boot.img: addresses and os_version are copied from it
#   BUSYBOX     a static aarch64 busybox (the toolbelt's, tools/tools.lock)
# Heavy: run it on the build server, not the desk host.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)

readonly BOARD=sm6125-choiceway-gt6eau
readonly LLVM_SUFFIX=${LLVM_SUFFIX:--19}   # clang-19, llvm-nm-19 … (Debian's versioned names)
# panic=10: a crash reboots instead of hanging on the splash. clk/pd_ignore_unused: keep what
# the bootloader left running (display, USB) on until a driver claims it.
readonly CMDLINE="console=tty0 loglevel=7 rdinit=/init panic=10 clk_ignore_unused pd_ignore_unused"

# Kconfig changes an option without a word when one above it says otherwise: under a =m parent,
# =y becomes =m, and the initramfs has no modules. Names each option that came out different.
check_config() { # fragment, final .config
  local want option got bad=0

  while IFS= read -r want; do
    option=${want#"# "}
    option=${option%%[= ]*}
    # An option that Kconfig left out altogether is off as well.
    got=$(grep -E "^(# )?${option}[= ]" "$2" || echo "# $option is not set")

    if [ "$got" != "$want" ]; then
      echo "$(basename "$1") asks for $want, the kernel gets $got"
      bad=1
    fi
  done < <(grep -E '^(CONFIG_\w+=|# CONFIG_\w+ is not set$)' "$1")

  return "$bad"
}

[ $# = 4 ] || { sed -n 2,11p "$0"; exit 2; }
TREE=$1 STOCK=$2 BUSYBOX=$3 OUT=$4
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)   # make -C reads a relative O= from inside the kernel tree
KBUILD="$OUT/kbuild"

# 1. the board: DTS and config fragment go into the tree, the DTB into its Makefile
cp "$HERE/$BOARD.dts" "$TREE/arch/arm64/boot/dts/qcom/"
cp "$HERE/gt6eau.config" "$TREE/arch/arm64/configs/"
MK="$TREE/arch/arm64/boot/dts/qcom/Makefile"
grep -q "$BOARD.dtb" "$MK" || echo "dtb-\$(CONFIG_ARCH_QCOM)	+= $BOARD.dtb" >> "$MK"

# 1b. our driver patches (panel variant, PM6125 PWM). An earlier run may have left them in the
# tree, and a patch that another one sits on no longer looks applied: --forward would then fail,
# or put its lines in twice. So take out what is in, last one first, and put them all in again.
patches=("$HERE"/*.patch)
for ((i = ${#patches[@]} - 1; i >= 0; i--)); do
  if patch -d "$TREE" -p1 -R --dry-run --silent < "${patches[i]}" >/dev/null 2>&1; then
    patch -d "$TREE" -p1 -R --silent --no-backup-if-mismatch < "${patches[i]}"
  fi
done
for p in "${patches[@]}"; do
  patch -d "$TREE" -p1 --forward --silent --no-backup-if-mismatch -r - < "$p" || { echo "$p does not apply"; exit 1; }
done

# 1c. the decoder tables, generated from pr2000/ and xs9922b/: the patches add the drivers,
# not the data
python3 "$HERE/pr2000-tables.py" > "$TREE/drivers/media/i2c/pr2000_tables.h"
python3 "$HERE/xs9922b-tables.py" > "$TREE/drivers/media/i2c/xs9922b_tables.h"

# 2. kernel and DTB
make -C "$TREE" -s ARCH=arm64 LLVM="$LLVM_SUFFIX" O="$KBUILD" defconfig gt6eau.config
check_config "$HERE/gt6eau.config" "$KBUILD/.config"
make -C "$TREE" -s ARCH=arm64 LLVM="$LLVM_SUFFIX" O="$KBUILD" -j"$(nproc)" Image modules "qcom/$BOARD.dtb"

# 2b. modules and the build id, for a rootfs that boots with this kernel (Riposte OS's gt6
# target): the rootfs's /lib/modules must come from the same build as the boot image.
rm -rf "$OUT/modules"
make -C "$TREE" -s ARCH=arm64 LLVM="$LLVM_SUFFIX" O="$KBUILD" INSTALL_MOD_PATH="$OUT/modules" \
  INSTALL_MOD_STRIP=1 modules_install
RELEASE=$(cat "$KBUILD/include/config/kernel.release")
echo "$RELEASE $(sha256sum "$KBUILD/arch/arm64/boot/Image" | cut -c1-12)" > "$OUT/kernel-build-id"
cp "$KBUILD/arch/arm64/boot/Image" "$KBUILD/arch/arm64/boot/dts/qcom/$BOARD.dtb" "$OUT/"

# 3. initramfs: busybox and the init script, nothing else
ROOT="$OUT/rootfs"
rm -rf "$ROOT"
mkdir -p "$ROOT"/{bin,dev,proc,sys,tmp}
install -m 755 "$BUSYBOX" "$ROOT/bin/busybox"
install -m 755 "$HERE/init" "$ROOT/init"
(cd "$ROOT" && find . | sort | cpio -o -H newc -R 0:0 --quiet | gzip -9) > "$OUT/initramfs.cpio.gz"

# 4. boot image, header v2 like the stock one
python3 "$HERE/mkboot_v2.py" "$STOCK" "$KBUILD/arch/arm64/boot/Image" "$OUT/initramfs.cpio.gz" \
  "$KBUILD/arch/arm64/boot/dts/qcom/$BOARD.dtb" "$CMDLINE" "$OUT/boot-mainline.img"
sha256sum "$OUT/boot-mainline.img" | tee "$OUT/boot-mainline.img.sha256"
echo "kernel $(cat "$OUT/kernel-build-id")"
