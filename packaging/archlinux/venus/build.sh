#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Build matched Venus modules for the exact promoted perf-20261101 kernel.
# 0000 reproduces the installed 2026-12-12 Venus source; later patches are
# the candidate. Both sets are exported so the baseline can be compared.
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
grep -v '^CONFIG_RUSTC_' .config > ../abi.config
echo 'ab1cc8bec3f6dd434f6c4d6fe3327531c68325a833739bb122eb51f8146d58f2  ../abi.config' | sha256sum -c -
grep -qx 'CONFIG_VIDEO_QCOM_VENUS=m' .config
make LOCALVERSION=+ Image modules
release=$(cat include/config/kernel.release)
[[ $release == 7.3.0-rc2-spx-perf-20261101+ ]]

venus=drivers/media/platform/qcom/venus
mods=(venus-core venus-dec venus-enc)
build_set() {
    make LOCALVERSION=+ M="$venus" W=1 modules 2>&1 | tee "../$1.log"
    grep -E 'warning:' "../$1.log" | sed 's/:[0-9]*:[0-9]*:/:/' | sort -u > "../$1.warnings" || true
    mkdir -p "../out/$1"
    for m in "${mods[@]}"; do
        [[ $(modinfo -F vermagic "$venus/$m.ko") == "$release "* ]]
        cp "$venus/$m.ko" "../out/$1/"
        nm -u "$venus/$m.ko" | awk '{print $NF}' >> "../out/$1/imports.raw"
    done
    sort -u "../out/$1/imports.raw" > "../out/$1/imports.txt"
    rm "../out/$1/imports.raw"
}
patch -p1 -F0 --no-backup-if-mismatch < ../venus/0000-installed-20261212.patch
build_set baseline
for p in ../venus/0[0-9][0-9][1-9]-*.patch; do
    patch -p1 -F0 --no-backup-if-mismatch < "$p"
done
make LOCALVERSION=+ M="$venus" clean
build_set candidate
# The candidate may not add warnings over the installed baseline.
if comm -13 ../baseline.warnings ../candidate.warnings | grep .; then exit 1; fi
modinfo -p "$venus/venus-core.ko" | grep -q '^spx_min_core_mhz:'
cd ..
cp baseline.warnings candidate.warnings out/
tar -C out -cf venus-modules.tar baseline candidate baseline.warnings candidate.warnings
printf 'release %s\n' "$release" > build-info.txt
pacman -Q gcc binutils kmod >> build-info.txt
sha256sum config abi.config venus/* >> build-info.txt
(cd out && sha256sum baseline/*.ko candidate/*.ko) >> build-info.txt
