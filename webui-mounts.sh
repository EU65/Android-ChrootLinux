#!/system/bin/sh
# WebUI 列出所有 chroot 相关挂载点
# 每项：相对路径|fstype|设备，一行一项
# WEBUI_B64=1 时整段 base64 成单行（ksu.exec 只回传最后一行）
MODULE_DIR=$(cd "$(dirname "$0")" && pwd) || exit 1
LINUX_DIR=/data/local/linux
mnt=$LINUX_DIR/ubuntu
if [ ! -d "$mnt" ] && [ -d "$LINUX_DIR/chroot-linux-ubuntu" ]; then
    mnt=$LINUX_DIR/chroot-linux-ubuntu
fi
. "$MODULE_DIR/functions.sh" || exit 1
busybox=$(detect_busybox)

list_mounts() {
    [ -x "$busybox" ] && [ -r "$MODULE_DIR/instance.sh" ] || return 1
    . "$MODULE_DIR/instance.sh" || return 1
    cl_discover >/dev/null || return 1
    case "$CL_STATE" in
        STOPPED) [ "$CL_COUNT" = 0 ] || return 1; echo COUNT=0; return ;;
        RUNNING|LEGACY|RESIDUAL|ORPHANED|SSH_DOWN) ;;
        *) return 1 ;;
    esac
    # 单独检查进入命名空间的退出码，不能让后面的管道吞掉失败。
    raw=$(cl_enter list) || return 1
    [ -n "$raw" ] || return 1
    rows=$(printf '%s\n' "$raw" | awk -v base="$mnt" '
        NF < 3 { exit 1 }
        $2 == base || index($2, base "/") == 1 {
            p = substr($2, length(base) + 1)
            printf "%s|%s|%s\n", (p == "" ? "/" : p), $3, $1
        }
    ') || return 1
    rows=$(printf '%s\n' "$rows" | sort) || return 1
    count=$(printf '%s\n' "$rows" | awk 'NF { n++ } END { print n+0 }') || return 1
    [ "$count" = "$CL_COUNT" ] || return 1
    printf 'COUNT=%s\n%s\n' "$count" "$rows"
}

OUT=$(list_mounts) || OUT=COUNT=unknown

if [ -n "$WEBUI_B64" ]; then
    printf '%s' "$OUT" | base64 | tr -d '\n'
    printf '\n'
else
    printf '%s\n' "$OUT"
fi
