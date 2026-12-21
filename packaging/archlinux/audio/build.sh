#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Build matched q6asm modules for the exact promoted perf-20261101 kernel.
# baseline: the installed cursor fix. candidate: also rewinds the parked
# playback ring on reopen. Both modules must be deployed together.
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
make LOCALVERSION=+ Image modules
release=$(cat include/config/kernel.release)
[[ $release == 7.3.0-rc2-spx-perf-20261101+ ]]

dir=sound/soc/qcom/qdsp6
build_set() {
    make LOCALVERSION=+ M="$dir" W=1 modules 2>&1 | tee "../$1.log"
    grep -E 'warning:' "../$1.log" | sed 's/:[0-9]*:[0-9]*:/:/' | sort -u > "../$1.warnings" || true
    mkdir -p "../out/$1"
    for m in q6asm q6asm-dai; do
        [[ $(modinfo -F vermagic "$dir/$m.ko") == "$release "* ]]
        cp "$dir/$m.ko" "../out/$1/"
        nm -u "$dir/$m.ko" | awk '{print $NF}' | sort -u > "../out/$1/$m.imports"
    done
}
patch -p1 -F0 --no-backup-if-mismatch < ../0002-spx-pcm-cursor.patch
build_set baseline
patch -p1 -F0 --no-backup-if-mismatch < ../0002-spx-retained-pcm.patch
make LOCALVERSION=+ M="$dir" clean
build_set candidate
if comm -13 ../baseline.warnings ../candidate.warnings | grep .; then exit 1; fi
grep -qx q6asm_rewind_playback ../out/candidate/q6asm-dai.imports
cd ..
cp baseline.warnings candidate.warnings out/
tar -C out -cf audio-modules.tar baseline candidate baseline.warnings candidate.warnings
printf 'release %s\n' "$release" > build-info.txt
pacman -Q gcc binutils kmod >> build-info.txt
sha256sum config abi.config 0002-spx-pcm-cursor.patch 0002-spx-retained-pcm.patch audio/build.sh >> build-info.txt
(cd out && sha256sum baseline/*.ko candidate/*.ko) >> build-info.txt
