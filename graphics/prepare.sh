#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
out=$root/work/gfx
mkdir -p "$out"
stage=$(mktemp -d "$out/build.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT
image=redroid/redroid@sha256:58e548d78c4854f032912757dc0782d7a86b9d602ffc10b2f09fb9e86731adf3
if [[ ! -f $out/root.tar ]]; then
    crane export --platform linux/amd64 "$image" "$stage/root.tar"
    mv "$stage/root.tar" "$out/root.tar"
fi
cd "$stage"
libs=(lib64/hw/gralloc.redroid.so lib64/hw/hwcomposer.redroid.so lib64/hw/vulkan.pastel.so
      lib64/hw/android.hardware.graphics.allocator@2.0-impl.so
      lib64/hw/android.hardware.graphics.mapper@2.0-impl-2.1.so
      bin/hw/android.hardware.graphics.composer@2.1-service
      etc/init/android.hardware.graphics.composer@2.1-service.rc
      lib64/libc++_shared.so lib64/libhwc2onfbadapter.so)
angle=(libEGL_angle.so libGLESv1_CM_angle.so libGLESv2_angle.so)
tar -xf "$out/root.tar" "${libs[@]/#/vendor/}" "${angle[@]/#/system/lib64/}" \
    system/lib64/libbinder_ndk.so system/lib64/bootstrap/libc.so system/bin/surfaceflinger
mkdir -p vendor/lib64/egl vendor/etc/vintf
for file in "${angle[@]}"; do
    cp "system/lib64/$file" vendor/lib64/egl/
    ln -s "$file" "vendor/lib64/egl/${file%angle.so}kona.so"
done
cp system/lib64/libGLESv2_angle.so vendor/lib64/
ln -s vulkan.pastel.so vendor/lib64/hw/vulkan.kona.so
ln -s gralloc.redroid.so vendor/lib64/hw/gralloc.kona.so
install -m755 system/bin/surfaceflinger vendor/surfaceflinger
gcc -O2 -fPIE -pie -nostdlib -Wl,--allow-shlib-undefined,-dynamic-linker,/system/bin/linker64 \
    "$root/graphics/nemuinit.c" -Lsystem/lib64 -Lsystem/lib64/bootstrap -lbinder_ndk -lc -o vendor/nemuinit-linux
debugfs -R 'cat /etc/vintf/manifest.xml' "$root/work/vendor.fs" >vendor/etc/vintf/manifest.xml
python3 - <<'PY'
from pathlib import Path
import xml.etree.ElementTree as ET
manifest = Path("vendor/etc/vintf/manifest.xml")
tree = ET.parse(manifest)
for hal in tree.findall("hal"):
    name = hal.findtext("name")
    if name in ("android.hardware.graphics.allocator", "android.hardware.graphics.composer"):
        transport = hal.find("transport")
        transport.attrib.clear()
        transport.text = "hwbinder"
    if name == "android.hardware.graphics.composer":
        hal.find("fqname").text = "@2.1::IComposer/default"
tree.write(manifest)
PY
debugfs -R 'cat /build.prop' "$root/work/vendor.fs" >vendor/build.prop
cat >>vendor/build.prop <<'PROPS'
ro.hardware.egl=angle
ro.hardware.vulkan=pastel
ro.hardware.gralloc=redroid
ro.hardware.hwcomposer=redroid
debug.hwui.renderer=skiagl
ro.boot.redroid_width=720
ro.boot.redroid_height=1280
ro.boot.redroid_fps=30
PROPS
chmod -R go-w vendor
truncate -s 128M vendor.img
mkfs.ext4 -q -F -d vendor vendor.img
cp "$root/work/compat.cpio" boot.cpio
cpio -iu --quiet init linux-kona.rc <boot.cpio
sed -i "/^mount --bind \/linux-kona.rc/e cat $root/graphics/mount-graphics.sh" init
sed -i 's/wlan0/mumuadb0/g; /^service nemuinput /a\    disabled' linux-kona.rc
chmod 644 linux-kona.rc
printf '%s\n' init linux-kona.rc | cpio --quiet -o -A -H newc --owner=0:0 -F boot.cpio
gzip -nc boot.cpio >initrd
mv vendor.img initrd "$out/"
