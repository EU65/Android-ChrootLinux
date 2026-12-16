#!/system/bin/sh
# WebUI 状态采集
# KSU 的 ksu.exec 只回传「最后一行」，所以 WEBUI_B64=1 时整段 base64 成单行。
MODULE_DIR=$(cd "$(dirname "$0")" && pwd) || exit 1
LINUX_DIR=/data/local/linux
mnt=$LINUX_DIR/ubuntu
if [ ! -d "$mnt" ] && [ -d "$LINUX_DIR/chroot-linux-ubuntu" ]; then
    mnt=$LINUX_DIR/chroot-linux-ubuntu
fi
. "$MODULE_DIR/functions.sh" || exit 1
busybox=$(detect_busybox)
M=$MODULE_DIR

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

# 锁在采样期间释放时，本次仍按忙处理。
scope=strict
[ "${1:-}" != fast ] || scope=fast
BUSY=0
cl_busy >/dev/null && BUSY=1
if [ -x "$busybox" ] && [ -r "$MODULE_DIR/instance.sh" ] &&
    . "$MODULE_DIR/instance.sh" && cl_discover "$scope" >/dev/null; then
    case "$CL_STATE" in
        RUNNING|LEGACY|STOPPED|UNKNOWN|MULTIPLE|RESIDUAL|ORPHANED|SSH_DOWN) ;;
        *) CL_STATE=UNKNOWN ;;
    esac
else
    CL_STATE=UNKNOWN CL_NS= CL_PID= CL_COUNT=unknown
fi
case "$CL_COUNT" in ''|*[!0-9]*) CL_COUNT=unknown ;; esac
R=0
case "$CL_STATE" in RUNNING|LEGACY) R=1;; MULTIPLE|UNKNOWN|ORPHANED|RESIDUAL) chroot_sshd_pid "$P" >/dev/null 2>&1 && R=1;; esac
KEEP=0
[ ! -f "$M/keepawake" ] || KEEP=1
LOCAL=0
[ ! -f "$M/local_only" ] || LOCAL=1
AUTO=1
[ ! -f "$M/autostart_off" ] || AUTO=0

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
MNT=$CL_COUNT
STATE=$CL_STATE
NS=$CL_NS
PID=$CL_PID
OS=$OS"

if [ -n "$WEBUI_B64" ]; then
    printf '%s' "$OUT" | base64 | tr -d '\n'
    printf '\n'
else
    printf '%s\n' "$OUT"
fi
