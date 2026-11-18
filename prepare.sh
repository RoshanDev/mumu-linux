#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
adb start-server
python3 extract.py
qemu-img convert -f vdi -O raw work/system.vdi work/system.raw
dd if=work/system.raw of=work/boot.fs bs=512 skip=34304 count=28634 status=none
dd if=work/system.raw of=work/vendor.fs bs=512 skip=4476357 count=260752 status=none
for x in kernel initrd cmdline; do
    debugfs -R "dump /$x work/$x" work/boot.fs
done
debugfs -R 'cat /etc/init/hw/init.kona.rc' work/vendor.fs >work/kona.rc
mkdir -p work/compat
gzip -dc work/initrd >work/compat.cpio
(
    cd work/compat
    cpio -iu --quiet init <../compat.cpio
    sed -i '/^export ANDROID_ROOT/e cat ../../guest/before-switch-root.sh' init
    sed '/^    wait_for_prop nemud.init_service 1$/{
        r ../../guest/adb.rc
        d
    }' ../kona.rc >linux-kona.rc
    cp "$HOME/.android/adbkey.pub" host-adb.pub
    chmod 0644 linux-kona.rc host-adb.pub
    printf '%s\n' init linux-kona.rc host-adb.pub | cpio --quiet -o -A -H newc --owner=0:0 -F ../compat.cpio
)
gzip -nc work/compat.cpio >work/initrd-linux
