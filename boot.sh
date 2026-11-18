#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")"
args=()
disks=(system disk3 disk2)
for i in "${!disks[@]}"; do
    args+=(-drive "if=none,id=d$i,file=work/${disks[i]}.vdi,format=vdi,snapshot=on")
    args+=(-device "ide-hd,drive=d$i,bus=ide.$i")
done
exec qemu-system-x86_64 -machine q35,accel=kvm -cpu host -smp 4 -m 4096 \
    -kernel work/kernel -initrd work/initrd-linux \
    -append "$(cat work/cmdline) androidboot.hardware=kona androidboot.console=ttyS0 printk.devkmsg=on" \
    "${args[@]}" -display none -serial stdio -monitor none -no-reboot -nic "user,model=virtio-net-pci,restrict=on,hostfwd=tcp:127.0.0.1:${MUMU_ADB_PORT:-16555}-:5555"
