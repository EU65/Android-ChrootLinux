#!/system/bin/sh
# WebUI 刷新 module.prop 描述（仅连接地址）
# WEBUI_B64=1 时输出单行 base64（ksu.exec 只回传最后一行）
M=/data/adb/modules/ChrootLinux
[ -d "$M" ] || M=/data/adb/modules_update/ChrootLinux

P=$(grep '^PORT=' "$M/chroot.conf" 2>/dev/null | cut -d= -f2)
LAN=""
for d in wlan0 eth0 wlan1; do
    ip=$(ip -4 addr show "$d" 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | head -1)
    [ -z "$ip" ] && continue
    case "$ip" in
        192.168.*|10.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) LAN="$ip"; break ;;
    esac
done

if [ -n "$LAN" ]; then I="$LAN"; T="局域网"; else I="127.0.0.1"; T="仅本机"; fi

MODULE_DIR=$M
. "$M/functions.sh"
busybox=$(detect_busybox)
update_module_desc "$P" "$I" || exit 1

OUT="DESC=$I:$P($T)
LAN=$LAN
PORT=$P"

if [ -n "$WEBUI_B64" ]; then
    printf '%s' "$OUT" | base64 | tr -d '\n'
    printf '\n'
else
    printf '%s\n' "$OUT"
fi
