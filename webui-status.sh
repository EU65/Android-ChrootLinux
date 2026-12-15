#!/system/bin/sh
# WebUI 状态采集
# KSU 的 ksu.exec 只回传「最后一行」，所以 WEBUI_B64=1 时整段 base64 成单行。
M=/data/adb/modules/ChrootLinux
[ -d "$M" ] || M=/data/adb/modules_update/ChrootLinux

P=$(grep '^PORT=' "$M/chroot.conf" 2>/dev/null | cut -d= -f2)
[ -z "$P" ] && P="?"

U=$(grep '^USER=' "$M/chroot.conf" 2>/dev/null | cut -d= -f2)
[ -z "$U" ] && U=root

LAN=""
for d in wlan0 eth0 wlan1; do
    ip=$(ip -4 addr show "$d" 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | head -1)
    [ -z "$ip" ] && continue
    case "$ip" in
        192.168.*|10.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) LAN="$ip"; break ;;
    esac
done

MODULE_DIR=$M
LINUX_DIR=/data/local/linux
mnt=$LINUX_DIR/ubuntu
if [ ! -d "$mnt" ] && [ -d "$LINUX_DIR/chroot-linux-ubuntu" ]; then
    mnt=$LINUX_DIR/chroot-linux-ubuntu
fi
. "$M/functions.sh" || exit 1
busybox=$(detect_busybox)
[ -x "$busybox" ] || exit 1
command -v cl_busy >/dev/null && command -v chroot_sshd_pid >/dev/null || exit 1
# 锁在采样期间释放时，本次仍按忙处理，避免把中间状态当成最终结果。
BUSY=0
cl_busy >/dev/null && BUSY=1
R=0
chroot_sshd_pid "$P" >/dev/null && R=1
KEEP=0
[ ! -f "$M/keepawake" ] || KEEP=1
LOCAL=0
[ ! -f "$M/local_only" ] || LOCAL=1
AUTO=1
[ ! -f "$M/autostart_off" ] || AUTO=0

# 仅统计根目录本身及其子挂载；读取失败不能当作已全部卸载。
N=$(awk -v base="$mnt" '$2 == base || index($2, base "/") == 1 { n++ } END { print n+0 }' /proc/mounts 2>/dev/null) || exit 1

OS=""
[ -f /data/local/linux/rootfs-version.txt ] && OS=$(tr -d '\r\n' < /data/local/linux/rootfs-version.txt 2>/dev/null)
[ -z "$OS" ] && [ -r "$mnt/etc/os-release" ] && OS=$(grep '^PRETTY_NAME=' "$mnt/etc/os-release" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"')
[ -z "$OS" ] && OS="未知"

cl_busy >/dev/null && BUSY=1
OUT="RUN=$R
BUSY=$BUSY
PORT=$P
USER=$U
KEEP=$KEEP
LOCAL=$LOCAL
AUTO=$AUTO
LAN=$LAN
MNT=$N
OS=$OS"

if [ -n "$WEBUI_B64" ]; then
    printf '%s' "$OUT" | base64 | tr -d '\n'
    printf '\n'
else
    printf '%s\n' "$OUT"
fi
