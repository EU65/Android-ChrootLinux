#!/system/bin/sh
MODULE_DIR=$(cd "$(dirname "$0")" && pwd) || exit 1
. "$MODULE_DIR/functions.sh" || exit 1
busybox=$(detect_busybox)
mnt=/data/local/linux/ubuntu
[ -d "$mnt" ] || mnt=/data/local/linux/chroot-linux-ubuntu
case "$1" in
    show)
        [ -n "$WEBUI_B64" ] || exit 1
        chroot_conf_get PASS | "$busybox" base64 | tr -d '\n'
        printf '\n'
        exit 0 ;;
    on)
        port=$(chroot_conf_get PORT)
        if chroot_sshd_pid "$port" >/dev/null; then chroot_power on || exit 1; fi
        touch "$MODULE_DIR/keepawake" || { chroot_power off; exit 1; } ;;
    off)
        chroot_power off || exit 1
        rm -f "$MODULE_DIR/keepawake" || exit 1 ;;
    *) exit 1 ;;
esac
echo OK
