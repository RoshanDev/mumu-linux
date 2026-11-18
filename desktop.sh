#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ $# -gt 1 || ( $# -eq 1 && $1 != --headless ) ]]; then
    echo "用法: ./desktop.sh [--headless]" >&2
    exit 2
fi
port=${MUMU_ADB_PORT:-16555}
serial=127.0.0.1:$port
state=work/desktop
mkdir -p "$state"
exec 9>"$state/session.lock"
flock -n 9 || { echo '这个 MuMu 实例已在运行。' >&2; exit 1; }
[[ -s work/gfx/initrd && -s work/gfx/vendor.img ]] || ./graphics/prepare.sh
if [[ ! -e $state/data.qcow2 ]]; then
    qemu-img create -q -f qcow2 -F vdi -b "$PWD/work/disk2.vdi" "$state/data.new"
    mv "$state/data.new" "$state/data.qcow2"
fi
qemu-system-x86_64 -machine q35,accel=kvm -cpu host -smp 4 -m 4096 \
    -kernel work/kernel -initrd work/gfx/initrd \
    -append "$(cat work/cmdline) androidboot.hardware=kona androidboot.console=ttyS0" \
    -drive if=none,id=sys,file=work/system.vdi,format=vdi,snapshot=on -device ide-hd,drive=sys,bus=ide.0 \
    -drive if=none,id=ota,file=work/disk3.vdi,format=vdi,snapshot=on -device ide-hd,drive=ota,bus=ide.1 \
    -drive if=none,id=data,file="$state/data.qcow2",format=qcow2 -device ide-hd,drive=data,bus=ide.2 \
    -drive if=none,id=gfx,file=work/gfx/vendor.img,format=raw,snapshot=on -device ide-hd,drive=gfx,bus=ide.3 \
    -display none -serial stdio -monitor none -no-reboot \
    -nic "user,model=virtio-net-pci,mac=52:54:00:ab:cd:01,restrict=on,hostfwd=tcp:127.0.0.1:$port-:5555" \
    -nic user,model=virtio-net-pci,mac=52:54:00:ab:cd:02,restrict=on,net=10.0.3.0/24 \
    -nic user,model=virtio-net-pci,mac=52:54:00:ab:cd:03,net=10.0.4.0/24 \
    >"$state/serial.log" 2>&1 &
vm=$!
connected=0
viewer=
finish() {
    if [[ -n $viewer ]]; then kill "$viewer" 2>/dev/null || true; fi
    if (( connected )); then
        timeout 5 adb -s "$serial" shell sync >/dev/null 2>&1 || true
        timeout 5 adb -s "$serial" shell reboot -p >/dev/null 2>&1 || true
        timeout 10 tail --pid="$vm" -f /dev/null || true
        adb disconnect "$serial" >/dev/null 2>&1 || true
    fi
    kill -TERM "$vm" 2>/dev/null || true
    wait "$vm" 2>/dev/null || true
}
trap finish EXIT
trap 'exit 130' INT TERM
echo "正在启动 MuMu Android 15，串口日志在 $state/serial.log"
sleep 3
deadline=$((SECONDS + 120))
while (( SECONDS < deadline )); do
    kill -0 "$vm" 2>/dev/null || { tail -8 "$state/serial.log" >&2; exit 1; }
    if (( ! connected )); then
        timeout 3 adb connect "$serial" >/dev/null 2>&1 || true
        if [[ $(adb -s "$serial" get-state 2>/dev/null) == device ]]; then connected=1; fi
    fi
    if (( connected )) && [[ $(timeout 3 adb -s "$serial" shell getprop sys.boot_completed 2>/dev/null) == 1 ]]; then
        ready=1
        break
    fi
    sleep 1
done
(( ${ready:-0} )) || { echo "启动超时，请查看 $state/serial.log" >&2; exit 1; }
echo "MuMu 已启动，ADB 地址为 $serial"
if [[ ${1:-} == --headless ]]; then
    wait "$vm"
else
    /usr/bin/python3 graphics/viewer.py "$serial" &
    viewer=$!
    wait "$viewer"
    viewer=
fi
