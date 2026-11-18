mount --bind /linux-kona.rc /android/vendor/etc/init/hw/init.kona.rc
mkdir -p /android/data/misc/adb
cp /host-adb.pub /android/data/misc/adb/adb_keys
chmod 0640 /android/data/misc/adb/adb_keys
chown 1000:2000 /android/data/misc/adb/adb_keys
