#!/system/bin/sh
# 移除模块只考虑删除已确认安全的 rootfs，不清扫其他任务的暂存区、旧树或备份。
# 可设置模块目录的 .keep_rootfs_on_uninstall 或手动传 --keep-rootfs。
MODULE_DIR=$(CDPATH='' cd -P "$(dirname "$0")" && pwd) || exit 1
LINUX_DIR=/data/local/linux
un_log() {
    printf '%s\n' "$*"
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> /data/local/tmp/chrootlinux-uninstall.log 2>/dev/null
}
un_abort() {
    un_log "[!] $*；停止清理，请检查保留的 rootfs"
    exit 1
}


# 安装器可能只复制而不清空底层目录。逐项确认持久区包含相同副本，允许
# 持久区有新增项。不可读、类型不明或软链接一律保留；不以 ls 空输出推断成功。
un_copied() {
    local un_src="$1" un_dst="$2" un_depth="$3" un_child
    [ "$un_depth" -lt 64 ] && [ ! -L "$un_src" ] && [ ! -L "$un_dst" ] || return 1
    if [ -f "$un_src" ]; then
        [ -f "$un_dst" ] && "$busybox" cmp -s "$un_src" "$un_dst"
        return $?
    fi
    [ -d "$un_src" ] && [ -x "$un_src" ] && "$busybox" ls -A "$un_src" >/dev/null || return 1
    for un_child in "$un_src"/* "$un_src"/.[!.]* "$un_src"/..?*; do
        [ -e "$un_child" ] || [ -L "$un_child" ] || continue
        [ -d "$un_dst" ] && un_copied "$un_child" "$un_dst/${un_child##*/}" "$((un_depth + 1))" || return 1
    done
    return 0
}

un_persist_safe() {
    local un_root="$1" un_pair un_from un_to un_key
    [ ! -L "$un_root/usr" ] && [ ! -L "$un_root/etc" ] || return 1
    for un_pair in root:root_home workspace:workspace usr/local:usr_local opt:opt; do
        un_from="$un_root/${un_pair%:*}"
        un_to="$LINUX_DIR/${un_pair#*:}"
        [ ! -L "$un_from" ] || return 1
        [ -e "$un_from" ] || continue
        if [ -e "$un_to" ] || [ -L "$un_to" ]; then
            [ -d "$un_to" ] && cl_tree_clear "$un_to" || return 1
        fi
        [ -d "$un_from" ] && un_copied "$un_from" "$un_to" 0 || return 1
    done
    # etc_ssh 只保存 host key，并非整个 /etc/ssh 的镜像。
    [ ! -L "$un_root/etc/ssh" ] && [ ! -L "$LINUX_DIR/etc_ssh" ] || return 1
    if [ -d "$un_root/etc/ssh" ]; then
        "$busybox" ls -A "$un_root/etc/ssh" >/dev/null || return 1
        for un_key in "$un_root"/etc/ssh/ssh_host_*; do
            [ -e "$un_key" ] || [ -L "$un_key" ] || continue
            cl_tree_clear "$LINUX_DIR/etc_ssh" && un_copied "$un_key" "$LINUX_DIR/etc_ssh/${un_key##*/}" 0 || return 1
        done
    fi
    return 0
}

un_keep=0
for un_arg in "$@"; do [ "$un_arg" != --keep-rootfs ] || un_keep=1; done
for un_mod in "$MODULE_DIR" /data/adb/modules/ChrootLinux /data/adb/modules_update/ChrootLinux; do
    [ ! -f "$un_mod/.keep_rootfs_on_uninstall" ] || un_keep=1
done
if [ ! -f "$MODULE_DIR/functions.sh" ]; then
    MODULE_DIR=/data/adb/modules/ChrootLinux
fi
[ -f "$MODULE_DIR/functions.sh" ] || un_abort '缺少公共函数库'
. "$MODULE_DIR/functions.sh" || un_abort '公共函数库加载失败'
[ ! -L "$LINUX_DIR" ] || un_abort '系统目录为链接'
[ -d "$LINUX_DIR" ] || exit 0
busybox=$(detect_busybox)
cl_lock || un_abort '系统正忙或无法加锁'
[ -x "$busybox" ] || un_abort '缺少 busybox'

# kill_chroot_pids 按精确 root 执行 TERM、等待、复核后 KILL；失败不得继续卸载。
# 两种布局同时存在时不猜测归属，也不在父目录范围内卸载其他实例的挂载。
un_root=''
for un_candidate in "$LINUX_DIR/ubuntu" "$LINUX_DIR/chroot-linux-ubuntu"; do
    [ ! -L "$un_candidate" ] || un_abort "rootfs 路径异常：$un_candidate"
    [ -e "$un_candidate" ] || continue
    [ -d "$un_candidate" ] && [ -z "$un_root" ] || un_abort 'rootfs 不是目录或新旧目录同时存在'
    un_root=$un_candidate
done
[ -n "$un_root" ] || exit 0
cl_stop_instance "$un_root" || un_abort '进程未退出、挂载表异常或仍有挂载'
if [ "$un_keep" = 1 ]; then
    un_log "[*] 按要求保留 $un_root"
    exit 0
fi
cl_offline_guard "$un_root" && cl_root_valid "$un_root" || un_abort 'rootfs 结构或挂载状态异常'
set +f
un_persist_safe "$un_root" || un_abort '无法确认底层持久数据均已迁移'
cl_tree_clear "$un_root" && cl_remove_tree "$un_root" || un_abort "未能安全删除 $un_root"
rm -f "$LINUX_DIR/rootfs-version.txt" "$LINUX_DIR/.install-mode" "$LINUX_DIR/.no_auto_stop"
un_log "[+] 已删除 $un_root；持久目录、备份与其他任务的恢复现场已保留"
exit 0
