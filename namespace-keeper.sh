#!/system/bin/sh
# 由持锁父进程在 setsid + unshare -m 后用 BusyBox ash 调用。
unset CHROOTLINUX_LOCK_TOKEN CL_LOCK_OWNED CDPATH
umask 077
[ "$#" = 5 ] || exit 1
busybox=$1
mnt=$2
PORT=$3
keeper_nonce=$4
keeper_parent=$5
LINUX_DIR=/data/local/linux
keeper_dir=$LINUX_DIR/.runtime
case "$keeper_nonce" in ''|*[!A-Za-z0-9_.-]*) exit 1 ;; esac
[ "${#keeper_nonce}" -le 240 ] || exit 1
[ -d "$keeper_dir" ] && [ ! -L "$keeper_dir" ] || exit 1
keeper_tmp=''
keeper_failed() {
    [ -z "$keeper_tmp" ] || "$busybox" rm -f "$keeper_tmp"
    (set -C; : > "$keeper_dir/failed.$keeper_nonce")
}
# 成功 exec 不触发 EXIT；失败仅报告给父进程，不清理其他实例或进程。
trap keeper_failed EXIT
trap 'exit 1' HUP INT TERM
case "$busybox" in /*) [ -x "$busybox" ] || exit 1 ;; *) exit 1 ;; esac
case "$mnt" in "$LINUX_DIR/ubuntu"|"$LINUX_DIR/chroot-linux-ubuntu") ;; *) exit 1 ;; esac
[ "$("$busybox" readlink -f "$mnt")" = "$mnt" ] || exit 1
case "$PORT" in ''|*[!0-9]*) exit 1 ;; esac
[ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || exit 1
case "$keeper_parent" in ''|0*|*[!0-9]*) exit 1 ;; esac
keeper_script=$("$busybox" readlink -f "$0") || exit 1
MODULE_DIR=${keeper_script%/*}
[ -f "$MODULE_DIR/functions.sh" ] && [ ! -L "$MODULE_DIR/functions.sh" ] || exit 1

keeper_requested() {
    local req="$keeper_dir/request"
    [ -f "$req" ] && [ ! -L "$req" ] || return 1
    "$busybox" awk -v nonce="$keeper_nonce" 'NR == 1 {ok=(("x" $0) == ("x" nonce))} END {exit !(NR == 1 && ok)}' "$req"
}
keeper_requested || exit 1
keeper_ns=$("$busybox" stat -Lc '%i' "/proc/$$/ns/mnt") || exit 1
case "$keeper_ns" in ''|0*|*[!0-9]*) exit 1 ;; esac
[ "$keeper_ns" != "$keeper_parent" ] || exit 1
"$busybox" mount --make-rprivate / || exit 1
# 遍历所有挂载的可选字段，不能只验证根挂载。
"$busybox" awk '
    NF < 10 {bad=1; exit}
    $5 == "/" {root=1}
    {
        for (i=7; i<=NF && $i!="-"; i++)
            if ($i ~ /^(shared|master|propagate_from):/ || $i=="unbindable") bad=1
        if (i+3 > NF) bad=1
    }
    END {exit (bad || !root)}
' "/proc/$$/mountinfo" || exit 1

IFS= read -r keeper_boot < /proc/sys/kernel/random/boot_id || exit 1
case "$keeper_boot" in ''|*[!0-9a-fA-F-]*) exit 1 ;; esac
keeper_stat=$("$busybox" cat "/proc/$$/stat") || exit 1
# comm 允许包含空格及右括号。最后一个 ") " 后的第 20 项是原字段 22。
keeper_fields=${keeper_stat##*) }
[ "$keeper_fields" != "$keeper_stat" ] || exit 1
set -f
set -- $keeper_fields
set +f
keeper_start=${20}
case "$keeper_start" in ''|*[!0-9]*) exit 1 ;; esac
keeper_root=$("$busybox" stat -c '%d:%i' "$mnt") || exit 1
case "$keeper_root" in *[!0-9:]*|:*|*:|*:*:*) exit 1 ;; *:*) ;; *) exit 1 ;; esac

. "$MODULE_DIR/functions.sh" || exit 1
keeper_requested || exit 1
(umask 022; start_chroot_services) || exit 1
[ "$("$busybox" stat -c '%d:%i' "$mnt")" = "$keeper_root" ] || exit 1
keeper_tmp=$("$busybox" mktemp "$keeper_dir/.instance.XXXXXX") || exit 1
printf '%s %s %s %s %s %s\n' "$keeper_boot" "$$" "$keeper_start" "$keeper_ns" "$keeper_root" "$keeper_nonce" > "$keeper_tmp" || exit 1
[ ! -d "$keeper_dir/instance.state" ] && [ ! -L "$keeper_dir/instance.state" ] || exit 1
# 父进程超时会撤回请求；发布前最后检查，发布后父进程可立即删除 request。
keeper_requested || exit 1
"$busybox" mv -f "$keeper_tmp" "$keeper_dir/instance.state" || exit 1
keeper_tmp=''
exec "$busybox" sleep 2147483647
