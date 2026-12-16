#!/system/bin/sh
# WebUI 进程管理器：列出 / 结束进程
#   webui-procs.sh                 列出 chroot 内进程（默认，安全）
#   webui-procs.sh all             列出宿主全部进程（含 Android 系统进程）
#   webui-procs.sh kill:<pid>      结束 chroot 内进程
#   webui-procs.sh killall:<pid>   结束任意宿主进程（不限 chroot）
# 输出：首行 CNT=n，其后每行 PID|PPID|USER|RSS_KB|CPU_S|RUN_S|STATE|NAME
# WEBUI_B64=1 时整段 base64 成单行（ksu.exec 只回传最后一行）

M=/data/adb/modules/ChrootLinux
[ -d "$M" ] || M=/data/adb/modules_update/ChrootLinux
MNT=/data/local/linux/ubuntu
[ -d "$MNT" ] || MNT=/data/local/linux/chroot-linux-ubuntu
MAX=250

emit() {
    if [ -n "$WEBUI_B64" ]; then
        printf '%s' "$OUT" | base64 | tr -d '\n'
        printf '\n'
    else
        printf '%s\n' "$OUT"
    fi
}

# 进程是否仍存活（僵尸算已死）
alive() {
    [ -d "/proc/$1" ] || return 1
    read -r _s < "/proc/$1/stat" 2>/dev/null || return 1
    _s=${_s##*) }
    case "$_s" in Z*) return 1 ;; esac
    return 0
}

in_chroot() {
    # 用 test 内建的 -ef 直接比较 /proc/<pid>/root 与 $MNT 的 dev+inode。
    # 原来用 readlink 判断，每次都要 fork 一个进程：943 个进程实测 17 秒，
    # WebUI 每 4 秒刷新一次就彻底卡死。-ef 是 shell 内建，全量 62ms。
    # 只比 /proc/<pid>/root 的 dev+inode：-ef 是 shell 内建，全量扫描不需要 fork。
    # 不要求挂载命名空间相同：由 setsid/nohup 拉起的服务（如 opencode serve）会自带
    # mount namespace，但仍属于本 rootfs，漏判会让它们从列表里消失。
    [ "/proc/$1/root" -ef "$MNT" ] 2>/dev/null
}

ACTION="${1:-list}"
MODULE_DIR=$M LINUX_DIR=/data/local/linux mnt=$MNT
. "$M/functions.sh" || exit 1
. "$M/instance.sh" || exit 1
busybox=$(detect_busybox)
cl_discover >/dev/null || CL_PID=""

case "$ACTION" in
    kill:*|killall:*)
        pid="${ACTION#kill:}"
        pid="${pid#killall:}"
        case "$pid" in ''|0*|*[!0-9]*) OUT="ERR=非法 PID"; emit; exit 0 ;; esac
        if [ "$pid" = "1" ]; then OUT="ERR=拒绝结束 PID 1（init）"; emit; exit 0; fi
        if [ "$pid" = "$$" ]; then OUT="ERR=拒绝结束脚本自身"; emit; exit 0; fi
        if [ "$pid" = "$PPID" ]; then OUT="ERR=拒绝结束父进程"; emit; exit 0; fi
        if [ ! -d "/proc/$pid" ]; then OUT="ERR=进程 $pid 不存在"; emit; exit 0; fi
        case "$ACTION" in
            kill:*)
                if ! in_chroot "$pid"; then OUT="ERR=进程 $pid 不在 chroot 内"; emit; exit 0; fi
                ;;
        esac
        [ "$pid" != "$CL_K" ] || { OUT="ERR=请使用实例停止按钮"; emit; exit 0; }
        tick=$(cl_ticks "$pid") || exit 1
        _nm=$(cat "/proc/$pid/comm" 2>/dev/null)
        kill -TERM "$pid" 2>/dev/null
        _i=0
        while [ "$_i" -lt 10 ] && alive "$pid"; do
            sleep 0.2 2>/dev/null || sleep 1
            _i=$((_i + 1))
        done
        _how="TERM"
        if alive "$pid"; then
            [ "$(cl_ticks "$pid")" = "$tick" ] || exit 1
            case "$ACTION" in kill:*) in_chroot "$pid" || exit 1;; esac
            kill -9 "$pid" 2>/dev/null
            _how="TERM+KILL"
            sleep 0.3 2>/dev/null || sleep 1
        fi
        if alive "$pid"; then
            OUT="ERR=进程 $pid ($_nm) 仍在运行，可能处于 D 状态"
        else
            OUT="OK=已结束 $pid ($_nm) [$_how]"
        fi
        emit
        exit 0
        ;;
esac

# ── 列表 ──
# 用单个 awk 解析 /proc/*/stat、statm、status：
#   1) 避免每进程 fork 多次外部命令（250 进程就是上千次 fork，WebUI 会卡）
#   2) 必须避开 shell 层的 "${var#*(}"——mksh 会把 *( 当 extglob 开头，
#      括号不闭合就把后面整段吞掉，报 "no closing quote"（踩过）
HZ=$(getconf CLK_TCK 2>/dev/null)
case "$HZ" in ''|*[!0-9]*) HZ=100 ;; esac
PS=$(getconf PAGESIZE 2>/dev/null)
case "$PS" in ''|*[!0-9]*) PS=4096 ;; esac
UP=$(cut -d' ' -f1 /proc/uptime 2>/dev/null)
case "$UP" in ''|*[!0-9.]*) UP=0 ;; esac

if [ "$ACTION" = "all" ]; then
    _list=$(ls /proc 2>/dev/null | grep -E '^[0-9]+$')
else
    _list=""
    for _p in /proc/[0-9]*; do
        [ -d "$_p" ] || continue
        if in_chroot "${_p##*/}"; then _list="$_list ${_p##*/}"; fi
    done
fi

# shellcheck disable=SC2086
_sorted=$(printf '%s\n' $_list | awk \
    -v hz="$HZ" -v ps="$PS" -v up="$UP" -v max="$MAX" '
BEGIN { n = 0 }
{
    if (n >= max) exit
    pid = $0
    if (pid == "") next
    f = "/proc/" pid "/stat"
    if ((getline line < f) <= 0) { close(f); next }
    close(f)

    # comm 被括号包着，且可能含空格/括号，取第一个 "(" 到最后一个 ")" 之间
    p = index(line, "(")
    if (p == 0) next
    q = 0
    for (i = length(line); i > p; i--) { if (substr(line, i, 1) == ")") { q = i; break } }
    if (q == 0) next
    comm = substr(line, p + 1, q - p - 1)

    # 内核把 stat 里的 comm 截到 15 字符（com.tencent.mobileqq 会变 encent.mobileqq），
    # 用 cmdline 补全：busybox awk 把 NUL 当记录分隔符，getline 一次就是 argv[0]。
    # 内核线程 cmdline 为空，保留 comm。
    f = "/proc/" pid "/cmdline"
    if ((getline cl < f) > 0) {
        if (cl != "") comm = cl
    }
    close(f)

    # ")" 之后的字段：1=state 2=ppid ... 12=utime 13=stime ... 20=starttime
    rest = substr(line, q + 1)
    split(rest, A, " ")
    state = A[1]; ppid = A[2]; ut = A[12] + 0; st = A[13] + 0; start = A[20] + 0

    rss = 0
    f = "/proc/" pid "/statm"
    if ((getline sl < f) > 0) { close(f); split(sl, S, " "); rss = S[2] + 0 }
    else close(f)

    uid = ""
    f = "/proc/" pid "/status"
    while ((getline sl < f) > 0) {
        if (substr(sl, 1, 4) == "Uid:") { split(sl, U, /[ \t]+/); uid = U[2]; break }
    }
    close(f)
    if (uid == "0") uid = "root"
    if (uid == "") uid = "?"

    rsskb = int(rss * ps / 1024)
    cpu = int((ut + st) / hz)
    run = up - start / hz
    if (run < 0) run = 0

    # 截掉 cmdline 里带的参数部分（如 "sshd: ... [listener] 0 of 10-100 startups"）
    # 太长会把列表挤爆；保留前 60 字符已足够识别
    if (length(comm) > 60) comm = substr(comm, 1, 60)
    # 名字里可能有 | 会破坏分列，换成空格
    gsub(/\|/, " ", comm)

    printf "%s|%s|%s|%d|%d|%d|%s|%s\n", pid, ppid, uid, rsskb, cpu, int(run), state, comm
    n++
}' | sort -t'|' -k4,4 -rn)

_cnt=$(printf '%s' "$_sorted" | grep -c . 2>/dev/null)
case "$_cnt" in ''|*[!0-9]*) _cnt=0 ;; esac

# 末尾补换行：emit 用 printf '%s' 时最后一行没有 \n，base64 解出来会粘下一行
OUT="CNT=$_cnt
$_sorted
"
emit
