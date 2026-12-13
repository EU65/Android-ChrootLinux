#!/system/bin/sh
# 公共 RootFS 备份 / 回滚脚本
# 安装器：rootfs-bak.sh backup
# WebUI：rootfs-bak.sh --webui list
#        rootfs-bak.sh --webui rollback:<name>
#        rootfs-bak.sh --webui delete:<name>

MODE=human
if [ "${1:-}" = "--webui" ]; then
    MODE=webui
    shift
fi

# 免疫 App Freezer：WebUI 长任务（打包/解压）期间管理器一旦切后台，
# 整个 per-app cgroup 会被 Android 冻结，进程卡死在半路且无任何报错。
# root 下把自己挪到根 cgroup（不受 per-app freezer 影响），子进程自动继承。
escape_freezer() {
    [ -w /sys/fs/cgroup/cgroup.procs ] || return 0
    echo $$ >> /sys/fs/cgroup/cgroup.procs 2>/dev/null || true
}
escape_freezer

M=/data/adb/modules/ChrootLinux
[ -d "$M" ] || M=/data/adb/modules_update/ChrootLinux
LINUX_DIR=/data/local/linux
BAK_DIR="$LINUX_DIR/bak"
MNT="$LINUX_DIR/ubuntu"
rootfs_name=ubuntu
OUT=""
busybox=""

for bb in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox; do
    [ -x "$bb" ] && busybox="$bb" && break
done
[ -z "$busybox" ] && busybox=$(command -v busybox 2>/dev/null)

# 排查日志：WebUI 静默失败时看这里（宿主 /data/local/tmp/rootfs-bak.log）
LOGF=/data/local/tmp/rootfs-bak.log
blog() {
    echo "$(date '+%m-%d %H:%M:%S') [$$] $*" >> "$LOGF" 2>/dev/null
}

log() {
    [ "$MODE" = "webui" ] || printf '%s\n' "$*"
}

emit() {
    if [ "$MODE" = "webui" ] && [ -n "$WEBUI_B64" ]; then
        printf '%s\n' "$OUT" | base64 | tr -d '\n'
        printf '\n'
    else
        printf '%s\n' "$OUT"
    fi
}

die() {
    blog "die: $1"
    if [ "$MODE" = "webui" ]; then
        OUT="ERR=$1"
        emit
        exit 0
    fi
    printf '! %s\n' "$1" >&2
    exit 1
}

valid_name() {
    local n="$1"
    case "$n" in
        */*|..*) return 1 ;;
        ubuntu-*.tar.gz|pre-rollback-*.tar.gz) return 0 ;;
        *) return 1 ;;
    esac
}

read_label() {
    local n="$1" v=""
    [ -f "$BAK_DIR/$n.version" ] && v=$(tr -d '\r\n' < "$BAK_DIR/$n.version" 2>/dev/null)
    [ -n "$v" ] && { printf '%s' "$v"; return 0; }
    case "$n" in
        ubuntu-24*) printf 'Ubuntu 24.04 LTS arm64' ;;
        ubuntu-26*) printf 'Ubuntu 26.04 LTS arm64' ;;
        *) printf '未知版本' ;;
    esac
}

current_label() {
    local v=""
    if [ -r "$MNT/etc/os-release" ]; then
        v=$(grep '^PRETTY_NAME=' "$MNT/etc/os-release" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"')
    fi
    [ -z "$v" ] && v=$(tr -d '\r\n' < "$LINUX_DIR/rootfs-version.txt" 2>/dev/null)
    case "$v" in
        *arm64*) printf '%s' "$v" ;;
        *) printf '%s arm64' "$v" ;;
    esac
}

# 停止 chroot 并卸载全部挂载，stdout 只输出残留挂载数这一个值
# 优先复用 functions.sh 的成熟链路（与 stop-chroot-linux-ubuntu.sh 完全一致），
# functions.sh 或 busybox 不可用时才退回本文件内的通用循环
stop_and_unmount() {
    local p root pid round mp left
    blog "stop_and_unmount: begin mode=$MODE"
    if [ -f "$M/functions.sh" ] && [ -n "$busybox" ]; then
        mnt="$MNT"
        # shellcheck disable=SC1091
        . "$M/functions.sh"
        chroot_power off >/dev/null 2>&1 || blog "wake unlock failed"
        kill_chroot_pids >/dev/null 2>&1
        blog "stop_and_unmount: chroot processes killed"
        unmount_linux_chroot >/dev/null 2>&1
        unmount_leftover_mounts "$mnt" >/dev/null 2>&1
        left=$(leftover_mount_count "$mnt" 2>/dev/null)
        left=${left:-0}
        blog "stop_and_unmount: done left=$left (functions.sh path)"
        printf '%s' "$left"
        return 0
    fi
    blog "stop_and_unmount: functions.sh/busybox missing, fallback loop"
    for p in /proc/[0-9]*; do
        root=$(readlink "$p/root" 2>/dev/null) || continue
        case "$root" in
            "$MNT"|"$MNT"/*)
                pid=${p##*/}
                [ "$pid" = "$$" ] && continue
                kill -9 "$pid" 2>/dev/null
                ;;
        esac
    done
    sleep 1 2>/dev/null || true
    round=0
    while [ "$round" -lt 5 ]; do
        mp=$(awk -v p="$MNT" 'index($2,p)==1 { print length($2), $2 }' /proc/mounts 2>/dev/null | sort -rn | cut -d' ' -f2-)
        [ -z "$mp" ] && break
        printf '%s\n' "$mp" | while read -r m; do
            umount -l "$m" 2>/dev/null || umount "$m" 2>/dev/null
        done
        round=$((round + 1))
    done
    left=$(awk -v p="$MNT" 'index($2,p)==1 { n++ } END { print n+0 }' /proc/mounts 2>/dev/null)
    blog "stop_and_unmount: done left=${left:-0} (fallback path)"
    printf '%s' "${left:-0}"
}

# 只负责生成文件，成功时把文件名输出到 stdout
make_backup() {
    local prefix="$1" label ts name
    [ -d "$MNT/usr/bin" ] || return 0
    mkdir -p "$BAK_DIR" 2>/dev/null || return 1
    label=$(current_label | sed 's/[^A-Za-z0-9._-]/_/g')
    ts=$(date +%Y%m%d-%H%M%S)
    name="$prefix-$label-$ts.tar.gz"
    # 进度条分母：把 rootfs 总字节数写到临时文件，供 webui-baksize.sh 轮询
    # 分母：rootfs 总字节数。两种算法都可能返回空/0，必须显式判空且判 0，
    # 否则 total 停在 "0"（非空字符串）会让下面的 fallback 永远不生效，
    # 进度百分比恒为 0、一行都打不出来。
    total=0
    if [ -n "$busybox" ]; then
        total=$("$busybox" du -sb "$MNT" 2>/dev/null | cut -f1)
    fi
    case "${total:-0}" in ''|*[!0-9]*|0) total=0 ;; esac
    if [ "$total" -eq 0 ] 2>/dev/null; then
        total=$(du -sk "$MNT" 2>/dev/null | awk '{print $1*1024}')
        case "${total:-0}" in ''|*[!0-9]*) total=0 ;; esac
    fi
    printf '%s' "${total:-0}" > /data/local/tmp/rootfs-bak.size 2>/dev/null
    blog "make_backup: packing $name (total=${total:-0}B)"
    # 进度分子：后台每 0.7s 读当前 tar.gz 已写字节写入 .prog（百分比=prog/total 由 WebUI 轮询）
    # human 模式（安装器调用）额外向 stdout 打进度行，customize.sh 流式 ui_print；
    # 限流：每涨 5% 或每 3 秒才打一行，避免刷屏把安装日志淹没。
    rm -f /data/local/tmp/rootfs-bak.prog 2>/dev/null
    {
        pg=0
        _last_pct=-100
        _last_ts=$(date +%s)
        while [ "$pg" = "0" ] || kill -0 "$$" 2>/dev/null; do
            pz=$(stat -c %s "$BAK_DIR/$name" 2>/dev/null || echo 0)
            printf '%s' "$pz" > /data/local/tmp/rootfs-bak.prog 2>/dev/null
            if [ "$MODE" = "human" ] && [ "${total:-0}" -gt 0 ] 2>/dev/null; then
                _pct=$(( pz * 100 / total ))
                [ "$_pct" -gt 100 ] && _pct=100
                _now=$(date +%s)
                if [ "$_pct" -ge $((_last_pct + 5)) ] || [ $((_now - _last_ts)) -ge 3 ]; then
                    _last_pct=$_pct
                    _last_ts=$_now
                    # 必须写 stderr：make_backup 的 stdout 被 `name=$(make_backup ...)` 捕获成文件名，
                    # 进度行写到 stdout 会污染文件名；安装器的 `> log 2>&1` 能同时收到两路。
                    printf '  打包中 %d/%d MB (%d%%)\n' $((pz / 1048576)) $((total / 1048576)) "$_pct" >&2
                fi
            fi
            sleep 0.7
        done
    } &
    PROG_PID=$!
    if [ -n "$busybox" ]; then
        PATH="/system/bin:$PATH" "$busybox" tar -czf "$BAK_DIR/$name" -C "$LINUX_DIR" "$rootfs_name" 2>/dev/null || { blog "make_backup: busybox tar failed"; kill "$PROG_PID" 2>/dev/null; return 1; }
    else
        PATH="/system/bin:$PATH" tar -czf "$BAK_DIR/$name" -C "$LINUX_DIR" "$rootfs_name" 2>/dev/null || { blog "make_backup: tar failed"; kill "$PROG_PID" 2>/dev/null; return 1; }
    fi
    kill "$PROG_PID" 2>/dev/null
    printf '%s\n' "$label" > "$BAK_DIR/$name.version" 2>/dev/null
    blog "make_backup: done $name"
    rm -f /data/local/tmp/rootfs-bak.size /data/local/tmp/rootfs-bak.prog 2>/dev/null
    printf '%s' "$name"
}

ACTION="${1:-list}"
case "$ACTION" in
    backup|backup:replace)
        blog "action=backup mode=$MODE"
        if [ ! -d "$MNT/usr/bin" ]; then
            blog "backup: no rootfs, skip"
            log "未检测到现有 rootfs，跳过备份"
            exit 0
        fi
        if [ "$MODE" = "webui" ]; then
            left=$(stop_and_unmount)
            [ "$left" = "0" ] || die "仍有 $left 个挂载点未卸载，备份中止"
        fi
        log "重装系统：正在打包旧 rootfs"
        name=$(make_backup ubuntu) || die "旧 rootfs 备份失败"
        [ -n "$name" ] || die "旧 rootfs 备份失败"
        log "旧 rootfs 已打包为 bak：$name"
        if [ "$MODE" = "webui" ]; then
            OUT="OK=已备份 $name"
            emit
        fi
        ;;
    list)
        mkdir -p "$BAK_DIR" 2>/dev/null
        OUT="EMPTY=1"
        for f in "$BAK_DIR"/*.tar.gz; do
            [ -f "$f" ] || continue
            n=${f##*/}
            v=$(read_label "$n")
            s=$(wc -c < "$f" 2>/dev/null | tr -d ' ')
            if [ "$OUT" = "EMPTY=1" ]; then OUT="BAK=$n|$v|$s"; else OUT="$OUT
BAK=$n|$v|$s"; fi
        done
        emit
        ;;
    delete:*)
        n=${ACTION#delete:}
        valid_name "$n" || die "非法备份名"
        [ -f "$BAK_DIR/$n" ] || die "备份不存在"
        rm -f "$BAK_DIR/$n" "$BAK_DIR/$n.version" 2>/dev/null
        OUT="OK=已删除 $n"
        emit
        ;;
    rollback:*)
        n=${ACTION#rollback:}
        blog "action=rollback target=$n"
        valid_name "$n" || die "非法备份名"
        [ -f "$BAK_DIR/$n" ] || die "备份不存在"

        left=$(stop_and_unmount)
        [ "$left" = "0" ] || die "仍有 $left 个挂载点未卸载，回滚中止"

        saved=$(make_backup pre-rollback) || die "回滚前备份当前 rootfs 失败"
        if [ -n "$saved" ]; then
            log "已备份当前 rootfs：$saved"
            [ "$MODE" = "webui" ] && OUT="INFO=已备份当前 rootfs：$saved"
        fi

        STAGE="$LINUX_DIR/.rollback_stage"
        rm -rf "$STAGE" 2>/dev/null
        mkdir -p "$STAGE" 2>/dev/null || die "无法创建回滚暂存目录"
        if [ -n "$busybox" ]; then
            "$busybox" tar -xf "$BAK_DIR/$n" -C "$STAGE" 2>/dev/null || die "备份解压失败"
        else
            tar -xf "$BAK_DIR/$n" -C "$STAGE" 2>/dev/null || die "备份解压失败"
        fi
        [ -d "$STAGE/$rootfs_name/usr/bin" ] || die "备份结构异常"

        OLD="$LINUX_DIR/.ubuntu-old.$$"
        rm -rf "$OLD" 2>/dev/null
        if [ -d "$MNT" ]; then
            mv "$MNT" "$OLD" 2>/dev/null || die "当前 rootfs 暂存失败"
        fi
        if ! mv "$STAGE/$rootfs_name" "$MNT" 2>/dev/null; then
            if [ -d "$OLD" ]; then
                mv "$OLD" "$MNT" 2>/dev/null
            fi
            die "备份恢复失败，已尝试恢复原 rootfs"
        fi
        rm -rf "$OLD" "$STAGE" 2>/dev/null

        v=$(read_label "$n")
        [ -z "$v" ] && v=$(current_label)
        printf '%s\n' "$v" > "$LINUX_DIR/rootfs-version.txt" 2>/dev/null
        sh "$M/webui-desc.sh" >/dev/null 2>&1 || true
        log "已回滚到 $n"
        if [ "$MODE" = "webui" ]; then
            OUT="${OUT}
OK=已回滚到 $n"
            emit
        fi
        ;;
    *)
        die "未知操作"
        ;;
esac
