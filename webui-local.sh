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
    local-on|local-off)
        # 运行中切换需重启 SSH 才能改变监听地址；这里只记录开关。
        if [ "$1" = local-on ]; then
            touch "$MODULE_DIR/local_only" || exit 1
        else
            rm -f "$MODULE_DIR/local_only" || exit 1
        fi ;;
    autostart-on|autostart-off)
        if [ "$1" = autostart-off ]; then touch "$MODULE_DIR/autostart_off"; else rm -f "$MODULE_DIR/autostart_off"; fi ;;
    *) exit 1 ;;
esac
echo OK
