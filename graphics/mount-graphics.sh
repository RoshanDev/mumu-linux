mkdir -p /gfx
mount -t ext4 -o ro /dev/sdd /gfx || exit 2
mount -t overlay overlay -o lowerdir=/gfx:/android/vendor /android/vendor || exit 2
mount --bind /gfx/surfaceflinger /android/system/bin/surfaceflinger || exit 2
mount --bind /gfx/nemuinit-linux /android/system/bin/nemuinit || exit 2
# Keep Android's Wi-Fi manager away from the ADB control connection.
for item in /sys/class/net/*; do
    case "$(cat "$item/address")" in
        52:54:00:ab:cd:01) name=mumuadb0 ;;
        *) continue ;;
    esac
    /bin/busybox ip link set "${item##*/}" down
    /bin/busybox ip link set "${item##*/}" name "$name" || exit 2
done
for item in /sys/class/net/*; do
    case "$(cat "$item/address")" in
        52:54:00:ab:cd:02) name=wlan0 ;;
        52:54:00:ab:cd:03) name=eth0 ;;
        *) continue ;;
    esac
    /bin/busybox ip link set "${item##*/}" down
    /bin/busybox ip link set "${item##*/}" name "$name" || exit 2
done
