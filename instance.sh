#!/system/bin/sh
# 外层持有操作锁；通过 FD 进入目标挂载视图，绝不采用目标进程的 root。
cl_ns() { "$busybox" stat -Lc %i "/proc/$1/ns/mnt" 2>/dev/null; }
cl_id() { "$busybox" stat -Lc '%d:%i' "$1" 2>/dev/null; }
cl_ticks() {
    "$busybox" awk '{sub(/^.*\) /,""); if ($20~/^[0-9]+$/) print $20; else exit 1}' "/proc/$1/stat" 2>/dev/null
}
cl_keeper() {
    local boot pid ticks ns root tag extra
    [ -f "$CL_RT/instance.state" ] && [ ! -L "$CL_RT/instance.state" ] || return 1
    read -r boot pid ticks ns root tag extra < "$CL_RT/instance.state" || return 1
    case "$pid" in ''|0*|1|*[!0-9]*) return 1;; esac
    [ -z "$extra" ] && [ -n "$tag" ] && [ "$boot" = "$(cat /proc/sys/kernel/random/boot_id)" ] &&
    [ "$root" = "$CL_ROOT" ] && [ "$ticks" = "$(cl_ticks "$pid")" ] &&
    [ "$ns" = "$(cl_ns "$pid")" ] && {
        # KernelSU 可能原子替换同版本 BusyBox；仍要求原路径和二进制内容一致。
        [ "$(cl_id /proc/$pid/exe)" = "$(cl_id "$busybox")" ] ||
        { [ "$(readlink /proc/$pid/exe)" = "$busybox (deleted)" ] &&
          "$busybox" cmp -s "/proc/$pid/exe" "$busybox"; }
    } &&
    [ "$(tr '\000' ' ' < /proc/$pid/cmdline)" = "$busybox sleep 2147483647 " ] || return 1
    CL_K=$pid CL_KNS=$ns CL_TAG=$tag
}
# 在每个可见的宿主视图检查一次绝对路径；另以 root 设备号/inode 捕获纯 chroot 视图。
cl_scan() (
    "$busybox" stat -Lc '%n %d:%i' /proc/[0-9]*/root /proc/[0-9]*/ns/mnt 2>/dev/null |
    "$busybox" awk -v host="$(cl_id /)" -v guest="$CL_ROOT" -v base="$mnt" '
    {split($1,p,"/"); pid=p[3]}
    p[4]=="root" {root[pid]=$2;next}
    {split($2,x,":"); n=x[2]; if(!n)next
     if(root[pid]==guest){g[n]=pid;next}
     if(root[pid]!=host || done[n])next
     path="/proc/"pid"/mountinfo"; cnt=0; seen=0
     while((r=(getline l < path))>0){split(l,f," ");seen++;if(f[5]==base || index(f[5],base"/")==1)cnt++}
     close(path); if(r<0 || !seen){miss[n]=1;next}
     done[n]=1;if(cnt)hit[n]=pid}
    END{for(n in done)ok=1;if(!ok)exit 1
        for(n in miss)if(!done[n] && !g[n])exit 1
        for(n in g)hit[n]=g[n];for(n in hit)print n,hit[n]}'
)
cl_enter() (
    cd / || exit 1
    [ -n "$CL_PID" ] && [ -n "$CL_NS" ] && [ -n "$CL_ROOT" ] || exit 1
    unset CHROOTLINUX_LOCK_TOKEN CL_LOCK_OWNED
    exec "$busybox" ash -c '
        exec 8<"/proc/$1/ns/mnt" || exit 1
        [ "$("$2" stat -Lc %i /proc/self/fd/8)" = "$3" ] || exit 1
        bb=$2; shift 3
        exec "$bb" nsenter -m/proc/self/fd/8 "$bb" ash -c "$@"
    ' sh "$CL_PID" "$busybox" "$CL_NS" '
        exec 8<&-
        busybox=$1 MODULE_DIR=$2 mnt=$3 LINUX_DIR=${3%/*} expected=$4 root=$5 PORT=$6 action=$7
        shift 7
        [ "$("$busybox" stat -Lc %i /proc/self/ns/mnt)" = "$expected" ] &&
        [ "$("$busybox" stat -c "%d:%i" "$mnt")" = "$root" ] &&
        [ "$(readlink /proc/$$/root)" = / ] || exit 1
        . "$MODULE_DIR/functions.sh" || exit 1
        case "$action" in
            list) cat /proc/self/mounts; exit $?;;
        esac
        cl_persist_ready || exit 1
        for d in dev proc sys run system; do _is_mounted "$mnt/$d" || exit 1; done
        case "$action" in
            check) leftover_mount_count "$mnt";;
            start) start_chroot_services;;
            shell) guest_exec /bin/su -l;;
            account) exec "$busybox" chroot "$mnt" "$@";;
            stop) cl_stop_here "$mnt";;
            *) exit 1;;
        esac
    ' sh "$busybox" "$MODULE_DIR" "$mnt" "$CL_NS" "$CL_ROOT" "${PORT:-}" "$@"
)
cl_discover() {
    local ssh sns rows n p count conflict=0
    CL_STATE=UNKNOWN CL_COUNT=unknown CL_NS= CL_PID= CL_K= CL_KNS= CL_TAG=
    CL_RT=$LINUX_DIR/.runtime
    CL_ROOT=$(cl_id "$mnt") || return 1
    [ -n "$CL_ROOT" ] && [ "$(readlink -f "$mnt")" = "$mnt" ] || return 1
    if [ -e "$CL_RT" ] || [ -L "$CL_RT" ]; then
        [ ! -L "$CL_RT" ] && [ "$("$busybox" stat -c '%u:%a' "$CL_RT")" = 0:700 ] || return 1
        cl_keeper || :
    fi
    ssh=$(chroot_sshd_pid "${PORT:-${P:-$(awk -F= '/^PORT=/{print $2;exit}' "$MODULE_DIR/chroot.conf" 2>/dev/null)}}" 2>/dev/null) || ssh=
    sns=
    if [ -n "$ssh" ]; then sns=$(cl_ns "$ssh") || return 1; fi
    CL_PID=${CL_K:-$ssh} CL_NS=${CL_KNS:-$sns}
    if [ -n "$sns" ] && [ "$sns" != "$CL_NS" ]; then conflict=1; fi
    if [ "${1:-}" = strict ] || [ -z "$CL_PID" ]; then
        rows=$(cl_scan) || return 1
        while read -r n p; do
            [ -n "$n" ] || continue
            if [ -n "$CL_NS" ] && [ "$n" != "$CL_NS" ]; then conflict=1; fi
            CL_NS=${CL_NS:-$n} CL_PID=${CL_PID:-$p}
        done <<END_ROWS
$rows
END_ROWS
    fi
    if [ -z "$CL_PID" ]; then
        cl_tree_clear "$mnt" || return 1
        CL_STATE=STOPPED CL_COUNT=0; return 0
    fi
    if [ "$conflict" = 1 ]; then
        CL_STATE=MULTIPLE
        if [ -n "$CL_K$ssh" ]; then CL_COUNT=$(cl_enter check) || CL_COUNT=unknown; fi
        return 0
    fi
    count=$(cl_enter check) || { CL_STATE=RESIDUAL; return 0; }
    case "$count" in ''|0|*[!0-9]*) return 1;; esac
    CL_COUNT=$count
    if [ -n "$CL_K" ]; then
        if [ -n "$ssh" ]; then CL_STATE=RUNNING; else CL_STATE=SSH_DOWN; fi
    elif [ -f "$CL_RT/instance.state" ] && [ "$(awk 'NR==1{print $4}' "$CL_RT/instance.state")" = "$CL_NS" ]; then CL_STATE=ORPHANED
    elif [ -n "$ssh" ]; then CL_STATE=LEGACY
    else CL_STATE=RESIDUAL; fi
    return 0
}

# 父进程持锁直到收到同一 nonce 的就绪记录；超时不再创建第二套挂载。
cl_launch() (
    umask 077
    cd / || exit 1
    [ ! -L "$CL_RT" ] && mkdir -p "$CL_RT" &&
        [ "$("$busybox" stat -c '%u:%a' "$CL_RT")" = 0:700 ] || exit 1
    parent=$(cl_ns self) || exit 1
    read -r nonce < /proc/sys/kernel/random/uuid || exit 1
    # 仅在持有操作锁且严格扫描为空时替换已失效的请求。
    rm -f "$CL_RT/request" || exit 1
    (set -C; echo "$nonce" > "$CL_RT/request") || { echo '存在未完成的启动请求'; exit 1; }
    trap 'rm -f "$CL_RT/request" "$CL_RT/failed.$nonce"' EXIT
    rm -f "$CL_RT/keeper.log" || exit 1
    "$busybox" setsid "$busybox" unshare -m "$busybox" ash "$MODULE_DIR/namespace-keeper.sh" \
        "$busybox" "$mnt" "$PORT" "$nonce" "$parent" </dev/null >"$CL_RT/keeper.log" 2>&1 &
    i=0
    while [ "$i" -lt 300 ]; do
        [ ! -f "$CL_RT/failed.$nonce" ] || break
        if cl_keeper && [ "$CL_TAG" = "$nonce" ]; then
            exit 0
        fi
        i=$((i+1)); "$busybox" sleep 0.2
    done
    echo "启动未确认，请检查 $CL_RT/keeper.log"; exit 1
)
cl_start_instance() {
    cl_discover strict || return 1
    case "$CL_STATE" in
        STOPPED) cl_launch && cl_discover && [ "$CL_STATE" = RUNNING ];;
        RUNNING|SSH_DOWN) cl_enter start;;
        LEGACY) echo '复用旧实例，不改变共享挂载环境'; return 0;;
        *) echo "实例冲突或状态不明：$CL_STATE，拒绝重复启动"; return 1;;
    esac
}
cl_managed_stop() (
    mnt=$1
    cl_discover strict || exit 1
    case "$CL_STATE" in
        STOPPED) exit 0;;
        LEGACY|RUNNING|SSH_DOWN|ORPHANED) ;;
        *) echo "拒绝停止：$CL_STATE"; exit 1;;
    esac
    cl_enter stop || exit 1
    if [ -n "$CL_K" ]; then
        k=$CL_K tag=$CL_TAG
        cl_keeper && [ "$CL_K" = "$k" ] && [ "$CL_TAG" = "$tag" ] && [ "$CL_KNS" = "$CL_NS" ] || exit 1
        kill -TERM "$k" || exit 1
        i=0
        while [ "$(cl_ns "$k")" = "$CL_NS" ]; do
            [ "$i" -lt 25 ] || exit 1
            i=$((i+1)); "$busybox" sleep 0.2
        done
        rm -f "$CL_RT/instance.state" || exit 1
    fi
    cl_discover strict && [ "$CL_STATE" = STOPPED ]
)
