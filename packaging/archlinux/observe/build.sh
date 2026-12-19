#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Compile against the exact promoted kernel. No public device files as inputs.
set -euo pipefail
cd /build
tar --zstd -xf linux-spx-*.tar.zst
cd linux
cp ../config .config
scripts/config --set-str LOCALVERSION '-spx-perf-20261101' \
    -d ZRAM -d BLK_DEV_LOOP -d USB_VIDEO_CLASS -d VIDEO_V4L2LOOPBACK \
    -d USB_ACM -d USB_SERIAL_CH341 -d USB_SERIAL_CP210X \
    -d USB_SERIAL_FTDI_SIO -d USB_SERIAL_PL2303 -d OVERLAY_FS -d EXFAT_FS
make olddefconfig
# Rust is disabled. Omit only rustc toolchain capability lines.
grep -v '^CONFIG_RUSTC_' .config > ../abi.config
echo 'ab1cc8bec3f6dd434f6c4d6fe3327531c68325a833739bb122eb51f8146d58f2  ../abi.config' | sha256sum -c -
make LOCALVERSION=+ Image modules
release=$(cat include/config/kernel.release)
[[ $release == 7.3.0-rc2-spx-perf-20261101+ ]]
make LOCALVERSION=+ M=/build/observe modules
cd ..
module=observe/spx_bcm_observe.ko
[[ $(modinfo -F vermagic "$module") == "$release "* ]]
nm -u "$module" | awk '{print $NF}' | sort -u > imports.txt
grep -qx rpmh_read imports.txt
if grep -E '^rpmh_(write|invalidate)' imports.txt; then exit 1; fi
cp "$module" .
printf 'release %s\n' "$release" > build-info.txt
pacman -Q gcc binutils kmod >> build-info.txt
sha256sum config abi.config observe/{Kbuild,build.sh,spx_bcm_observe.c} >> build-info.txt
