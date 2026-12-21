#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# GitHub-hosted ARM64 runner. The host checkout contains just the CI recipe.
set -euo pipefail
[[ ${GITHUB_ACTIONS:-} == true && $(uname -m) == aarch64 ]]
work=$(mktemp -d "$RUNNER_TEMP/spx.XXXXXXXX")
report_failure() {
    local line=$1
    echo "::error::SPX kernel CI failed in $stage at line $line"
    if [[ -s $work/build.log ]]; then
        # The build container only sees public inputs. Keep its last error
        # visible in the check even without an authenticated log viewer.
        python3 - "$work/build.log" <<'PY'
import re
import sys
from collections import deque
with open(sys.argv[1], errors='replace') as log:
    tail = ''.join(deque(log, 24))[-2600:]
tail = re.sub(r'\x1b\[[0-9;]*[a-zA-Z]', '', tail)
print('::error::' + tail.replace('%', '%25').replace('\r', '%0D').replace('\n', '%0A'))
PY
    fi
}
stage=checkout
trap 'report_failure "$LINENO"' ERR
mkdir "$work/build" dist
cp -a packaging/archlinux/. "$work/build/"
target=${SPX_TARGET:-kernel}
case "$target" in
observe|venus|audio) base=d2d015477aefb81c9cc1cd11d59dd8fc5f766316 ;;
kernel) base=$(sed -n 's/^_commit=//p' "$work/build/PKGBUILD") ;;
*) exit 2 ;;
esac
[[ $base =~ ^[a-f0-9]{40}$ ]]

# Use a fresh repository to avoid including the workflow commit in the tree
# or depending on the state of a runner cache.
git init -q --bare "$work/source"
git -C "$work/source" fetch --depth=1 --no-tags \
    "https://github.com/$GITHUB_REPOSITORY.git" "$base"
[[ $(git -C "$work/source" rev-parse FETCH_HEAD) == "$base" ]]
git -C "$work/source" archive --prefix=linux/ "$base" |
    zstd -T0 -3 -qo "$work/build/linux-spx-${base:0:12}.tar.zst"

# Use the upstream Arch Linux ARM build key, pinned independently of the
# mirror. Verify the signed rootfs before importing it into Docker.
stage=bootstrap
cd "$work"
keyrev=ae2857c9688a4bf41b0e26358aeb3ee096baee66
curl -fsSL --retry 3 -o archlinuxarm.gpg \
    "https://raw.githubusercontent.com/archlinuxarm/PKGBUILDs/$keyrev/core/archlinuxarm-keyring/archlinuxarm.gpg"
echo '6ce771e853f04a38a5b533cb33e61f877b9b06b58b6db051eb8a15d737a2332f  archlinuxarm.gpg' | sha256sum -c -
# The upstream .gpg is ASCII-armored. gpgv needs a binary keyring.
gpg --batch --dearmor --output archlinuxarm-binary.gpg archlinuxarm.gpg
rootfs=ArchLinuxARM-aarch64-latest.tar.gz
for mirror in ca.us.mirror.archlinuxarm.org de3.mirror.archlinuxarm.org; do
    if curl -fsSL --retry 2 --max-time 600 -o "$rootfs" "https://$mirror/os/$rootfs" &&
       curl -fsSL --retry 2 -o "$rootfs.sig" "https://$mirror/os/$rootfs.sig" &&
       gpgv --keyring "$work/archlinuxarm-binary.gpg" "$rootfs.sig" "$rootfs"; then
        verified=$mirror
        break
    fi
done
[[ -n ${verified:-} ]]
sha256sum "$rootfs" > rootfs.sha256
image=$(docker import "$rootfs")
rm "$rootfs"

# No host devices, credentials or Docker socket are passed to the build.
stage=container
docker run --rm -i --security-opt no-new-privileges \
    --mount "type=bind,source=$work/build,target=/build" \
    -e "ALARM_MIRROR=$verified" -e "SPX_TARGET=$target" "$image" /bin/bash -euo pipefail 2>&1 <<'CONTAINER' | tee "$work/build.log"
trap 'echo "Container setup or kernel build failed at line $LINENO"' ERR
printf 'Server = https://%s/$arch/$repo\n' "$ALARM_MIRROR" > /etc/pacman.d/mirrorlist
pacman-key --init
pacman-key --populate archlinuxarm
# The hosted ARM runner denies the nested Landlock ruleset. Limit the
# exception to pacman's downloader in this disposable container. Retain
# the alpm user, syscall filter, signature verification and Docker isolation.
pacman -Syu --disable-sandbox-filesystem --noconfirm --needed \
    base-devel bc cpio gettext libelf dtc perl python tar xz zstd openssl flex bison kmod
useradd -m builder
chown -R builder:builder /build
cd /build
runuser -u builder -- bash -euo pipefail <<'BUILDER'
trap 'echo "Kernel recipe or bundle failed at line $LINENO"' ERR
export MAKEFLAGS="-j$(nproc)" PKGEXT=.pkg.tar.xz
if [[ $SPX_TARGET == observe ]]; then
    exec bash -euo pipefail observe/build.sh
fi
if [[ $SPX_TARGET == venus || $SPX_TARGET == audio ]]; then
    exec bash -euo pipefail "$SPX_TARGET/build.sh"
fi
makepkg --cleanbuild --noconfirm
cmp config src/linux/.config
release=$(cat src/linux/include/config/kernel.release)
printf 'release %s\n' "$release" > build-info.txt
pacman -Q gcc binutils dtc kmod pacman >> build-info.txt
sha256sum PKGBUILD config >> build-info.txt
pkg=(linux-spx-mainline-*.pkg.tar.xz)
[[ ${#pkg[@]} == 1 && -s ${pkg[0]} ]]
bsdtar -tf "${pkg[0]}" > package.list
grep -Fxq "usr/lib/modules/$release/extra/spx_dp0_enable.ko" package.list
grep -Fxq "usr/lib/modules/$release/extra/spx_timer_storm.ko" package.list
if grep -E '/(venus-enc|ipa|wcd934x-wdsp)\.ko$' package.list; then exit 1; fi

# Keep the raw inputs trial.py compares byte-for-byte with the pinned
# recipe and package. Never export the full build tree or the unsafe encoder.
cd src
{
    printf '%s\n' linux/{.config,include/config/kernel.release,Module.symvers,System.map} \
        linux/{modules.order,modules.builtin,modules.builtin.modinfo} \
        linux/arch/arm64/boot/{Image,dts/qcom/sc8180x-surface-pro-x.dtb} \
        extra/{spx_dp0_enable,spx_timer_storm}.ko
    sed -e '\|/venus/venus-enc\.o$|d' -e 's|^|linux/|' -e 's/\.o$/.ko/' linux/modules.order
} | tar -cf - --verbatim-files-from -T - | zstd -T0 -5 -qo ../trial-build.tar.zst
BUILDER
CONTAINER

stage=artifacts
if [[ $target == observe ]]; then
    cp build/{spx_bcm_observe.ko,imports.txt,build-info.txt} "$GITHUB_WORKSPACE/dist/"
elif [[ $target == venus || $target == audio ]]; then
    cp "build/$target-modules.tar" build/build-info.txt "$GITHUB_WORKSPACE/dist/"
else
    cp build/{*.pkg.tar.xz,trial-build.tar.zst,build-info.txt} "$GITHUB_WORKSPACE/dist/"
fi
{
    echo "source $base"
    echo "workflow $GITHUB_SHA"
    echo "run $GITHUB_RUN_ID"
    cat rootfs.sha256
} >> "$GITHUB_WORKSPACE/dist/build-info.txt"
cd "$GITHUB_WORKSPACE/dist"
if [[ $target == observe ]]; then
    sha256sum spx_bcm_observe.ko imports.txt build-info.txt > SHA256SUMS
elif [[ $target == venus || $target == audio ]]; then
    sha256sum "$target-modules.tar" build-info.txt > SHA256SUMS
else
    sha256sum ./*.pkg.tar.xz trial-build.tar.zst build-info.txt > SHA256SUMS
fi
cat build-info.txt SHA256SUMS
