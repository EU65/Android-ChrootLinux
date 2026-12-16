#!/system/bin/sh
# Android Root 隔离冒烟测试；只允许在仓库下使用临时 rootfs，不启动真实 sshd。
set -e
cd "$(dirname "$0")/.." || exit 1
busybox=/data/adb/ksu/bin/busybox
export ASH_STANDALONE=1
LINUX_DIR=$(mktemp -d /data/local/tmp/cl-test.XXXXXX)
MODULE_DIR=$LINUX_DIR/mod; mnt=$LINUX_DIR/ubuntu; PORT=49122
mkdir "$MODULE_DIR" "$mnt" "$mnt/usr"
for s in functions.sh namespace-keeper.sh instance.sh; do sed "s|/data/local/linux|$LINUX_DIR|g;s/2147483647/75/g" "$s" > "$MODULE_DIR/$s"; done
cat >> "$MODULE_DIR/functions.sh" <<'END'
start_chroot_services() { mount_linux_chroot; }
chroot_power() { :; }
chroot_sshd_pid() { return 1; }
END
. "$MODULE_DIR/functions.sh"; . "$MODULE_DIR/instance.sh"
trap 'cat "$LINUX_DIR/.runtime/keeper.log" 2>/dev/null; echo temp=$LINUX_DIR' EXIT
cl_discover strict; echo before=$CL_STATE; [ "$CL_STATE" = STOPPED ]
cl_launch || exit 1
cl_discover strict; echo after=$CL_STATE pid=$CL_PID ns=$CL_NS count=$CL_COUNT
[ "$CL_STATE" = SSH_DOWN ]
[ ! -e "$mnt/dev/null" ]
[ "$(cl_enter check)" = "$CL_COUNT" ]
[ "$CL_COUNT" -gt 10 ]
cl_managed_stop "$mnt"; cl_discover strict; echo stopped=$CL_STATE
[ "$CL_STATE" = STOPPED ]
trap - EXIT
case "$LINUX_DIR" in /data/local/tmp/cl-test.??????) rm -rf "$LINUX_DIR";; esac
