#!/system/bin/sh
# 公共 RootFS 备份 / 回滚脚本
# 安装器：rootfs-bak.sh backup:replace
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

MODULE_DIR=$(CDPATH='' cd -P "$(dirname "$0")" && pwd) || exit 1
LINUX_DIR=/data/local/linux
BAK_DIR="$LINUX_DIR/bak"
MNT="$LINUX_DIR/ubuntu"
OUT=""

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
        *[!A-Za-z0-9._-]*|..*) return 1 ;;
        ubuntu-*.tar.gz|pre-rollback-*.tar.gz) return 0 ;;
        *) return 1 ;;
    esac
}

read_label() {
    local n="$1" v=""
    [ ! -L "$BAK_DIR/$n.version" ] && [ -f "$BAK_DIR/$n.version" ] && v=$(tr -d '\r\n' < "$BAK_DIR/$n.version" 2>/dev/null)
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
    [ -z "$v" ] && [ -f "$LINUX_DIR/rootfs-version.txt" ] && v=$(tr -d '\r\n' < "$LINUX_DIR/rootfs-version.txt" 2>/dev/null)
    case "$v" in
        *arm64*) printf '%s' "$v" ;;
        *) printf '%s arm64' "$v" ;;
    esac
}


# 所有递归删除均由公共白名单和实时挂载检查把关。OLD 永远不作为临时目录清扫。
rb_stage='' rb_old='' rb_part='' rb_index='' rb_progress='' rb_commit=0
rb_stop_progress() {
    [ -n "$rb_progress" ] || return 0
    kill "$rb_progress" 2>/dev/null
    wait "$rb_progress" 2>/dev/null
    rb_progress=''
    rm -f /data/local/tmp/rootfs-bak.size /data/local/tmp/rootfs-bak.prog
}

rb_recover() {
    [ -n "$rb_old" ] && [ -d "$rb_old" ] || return 0
    cl_tree_clear "$rb_old" && cl_root_valid "$rb_old" || return 1
    # mv 成功后复检失败：只移回本次部署的新树，不覆盖任何意外出现的路径。
    if [ -e "$MNT" ] || [ -L "$MNT" ]; then
        [ ! -e "$rb_stage/ubuntu" ] && [ ! -L "$rb_stage/ubuntu" ] &&
            cl_tree_clear "$rb_stage" && cl_tree_clear "$MNT" &&
            mv "$MNT" "$rb_stage/ubuntu" || return 1
    fi
    mv "$rb_old" "$MNT" && cl_tree_clear "$MNT" && cl_root_valid "$MNT"
}

rb_cleanup() {
    trap - EXIT
    trap '' HUP INT TERM
    rb_stop_progress
    if [ "$rb_commit" != 1 ] && ! rb_recover; then
        blog "自动恢复未完成，保留现场：$rb_old $rb_stage"
        return 1
    fi
    if [ -n "$rb_stage" ]; then
        cl_tree_clear "$rb_stage" && cl_remove_tree "$rb_stage" || blog "保留暂存目录：$rb_stage"
    fi
    if [ -n "$rb_part$rb_index" ] && cl_tree_clear "$BAK_DIR"; then
        [ -z "$rb_part" ] || rm -f "$rb_part" "$rb_part.version"
        [ -z "$rb_index" ] || rm -f "$rb_index"
    fi
}

# gzip 校验到流末尾；tar 必须完整可读且包含必需成员，不能仅凭文件非空发布。
check_archive() {
    local rb_file="$1"
    [ ! -L "$rb_file" ] && [ -s "$rb_file" ] && [ -f "$rb_file" ] || return 1
    [ -n "$rb_index" ] || rb_index=$(mktemp "$BAK_DIR/.index.XXXXXX") || return 1
    "$busybox" gunzip -t < "$rb_file" &&
        "$busybox" tar -tzf "$rb_file" > "$rb_index" &&
        awk '
            !/^ubuntu(\/|$)/ || /\/\.\.(\/|$)/ { bad=1 }
            $0 == "ubuntu/usr/bin/bash" { bash=1 }
            $0 == "ubuntu/etc/" || $0 == "ubuntu/etc" { etc=1 }
            END { exit bad || !bash || !etc }
        ' "$rb_index"
}

# 直接在持锁进程内调用，避免命令替换丢失清理状态。进度子进程不继承锁。
make_backup() {
    local rb_prefix="$1" rb_label rb_ts rb_total rb_path
    cl_tree_clear "$MNT" && cl_root_valid "$MNT" && cl_tree_clear "$BAK_DIR" || return 1
    rb_label=$(current_label | sed 's/[^A-Za-z0-9._-]/_/g')
    rb_ts=$(date +%Y%m%d-%H%M%S) || return 1
    rb_part=$(mktemp "$BAK_DIR/.partial.XXXXXX") || return 1
    rb_name="$rb_prefix-$rb_label-$rb_ts-${rb_part##*.}.tar.gz"
    rb_path="$BAK_DIR/$rb_name"
    [ ! -e "$rb_path" ] && [ ! -L "$rb_path" ] &&
        [ ! -e "$rb_path.version" ] && [ ! -L "$rb_path.version" ] || return 1
    rb_total=$("$busybox" du -sk "$MNT" 2>/dev/null | cut -f1)
    case "$rb_total" in ''|*[!0-9]*) rb_total=0 ;; esac
    rb_total=$((rb_total * 1024))
    printf '%s' "$rb_total" > /data/local/tmp/rootfs-bak.size
    {
        prev=-100 last=0
        while kill -0 "$$" 2>/dev/null; do
            bytes=$(stat -c %s "$rb_part" 2>/dev/null) || break
            printf '%s' "$bytes" > /data/local/tmp/rootfs-bak.prog
            if [ "$MODE" = human ] && [ "$rb_total" -gt 0 ]; then
                pct=$((bytes * 100 / rb_total))
                now=$(date +%s)
                if [ "$pct" -ge $((prev + 5)) ] || [ "$now" -ge $((last + 3)) ]; then
                    prev=$pct last=$now
                    printf '  打包中 %d/%d MB (%d%%)\n' $((bytes / 1048576)) $((rb_total / 1048576)) "$pct" >&2
                fi
            fi
            sleep 0.7 || break
        done
    } 9>&- &
    rb_progress=$!
    cl_tree_clear "$MNT" || return 1
    PATH="/system/bin:$PATH" "$busybox" tar -czf "$rb_part" -C "$LINUX_DIR" ubuntu || return 1
    rb_stop_progress
    check_archive "$rb_part" && cl_tree_clear "$MNT" && cl_root_valid "$MNT" &&
        cl_tree_clear "$BAK_DIR" || return 1
    printf '%s\n' "$rb_label" > "$rb_part.version" &&
        mv "$rb_part.version" "$rb_path.version" && mv "$rb_part" "$rb_path" || return 1
    rb_part=''
    blog "已校验并发布 $rb_name"
    return 0
}

ACTION="${1:-list}"
# 安装期必须使用本次解压的函数库，容器内的锁令牌由安装器通过环境变量传入。
[ -f "$MODULE_DIR/functions.sh" ] || die "缺少公共函数库"
. "$MODULE_DIR/functions.sh" || die "公共函数库加载失败"
[ ! -L "$LINUX_DIR" ] && [ -d "$LINUX_DIR" ] || die "系统目录异常"
busybox=$(detect_busybox)
cl_lock || die "系统正忙或无法加锁"
trap 'rb_cleanup' EXIT
trap 'exit 1' HUP INT TERM
[ ! -L "$BAK_DIR" ] && mkdir -p "$BAK_DIR" && cl_tree_clear "$BAK_DIR" || die "备份目录或挂载状态异常"
case "$ACTION" in
    backup|backup:replace|rollback:*)
        [ -x "$busybox" ] || die "未找到 busybox"
        [ ! -L "$MNT" ] || die "rootfs 不能是符号链接"
        if [ -e "$LINUX_DIR/chroot-linux-ubuntu" ] || [ -L "$LINUX_DIR/chroot-linux-ubuntu" ]; then
            die "请先确认并迁移旧版 rootfs"
        fi
        ;;
esac
case "$ACTION" in
    backup|backup:replace)
        [ -d "$MNT" ] && cl_root_valid "$MNT" || die "rootfs 缺失或结构异常，拒绝备份和替换"
        if [ "$MODE" = webui ]; then
            cl_stop_instance "$MNT" >/dev/null 2>&1 || die "停止失败或挂载状态异常，备份中止"
        fi
        (mnt=$MNT; . "$MODULE_DIR/instance.sh" && cl_discover strict && [ "$CL_STATE" = STOPPED ]) || die "仍有进程或挂载使用 rootfs"
        log "正在打包旧 rootfs"
        make_backup ubuntu || die "旧 rootfs 备份或校验失败"
        log "旧 rootfs 已打包为 bak：$rb_name"
        if [ "$MODE" = webui ]; then OUT="OK=已备份 $rb_name"; emit; fi
        ;;
    list)
        OUT="EMPTY=1"
        for f in "$BAK_DIR"/*.tar.gz; do
            n=${f##*/}
            valid_name "$n" && [ -f "$f" ] && [ ! -L "$f" ] || continue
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
        [ -f "$BAK_DIR/$n" ] && [ ! -L "$BAK_DIR/$n" ] || die "备份不存在或异常"
        cl_tree_clear "$BAK_DIR" && rm -f "$BAK_DIR/$n.version" "$BAK_DIR/$n" || die "删除失败"
        OUT="OK=已删除 $n"
        emit
        ;;
    rollback:*)
        rb_target=${ACTION#rollback:}
        valid_name "$rb_target" || die "非法备份名"
        rb_existing=0
        if [ -e "$MNT" ]; then
            cl_root_valid "$MNT" || die "当前 rootfs 结构异常，拒绝替换"
            rb_existing=1
        fi
        check_archive "$BAK_DIR/$rb_target" || die "备份损坏或结构异常"
        rb_stage=$(mktemp -d "$LINUX_DIR/.rollback_stage.XXXXXX") || die "无法创建回滚暂存目录"
        cl_tree_clear "$rb_stage" &&
            "$busybox" tar -xzf "$BAK_DIR/$rb_target" -C "$rb_stage" || die "备份解压失败"
        cl_tree_clear "$rb_stage" && cl_tree_clear "$rb_stage/ubuntu" &&
            cl_root_valid "$rb_stage/ubuntu" || die "备份结构异常"
        (cl_migrate_apt "$rb_stage/ubuntu") >/dev/null || die "APT 配置迁移失败"
        if [ "$rb_existing" = 1 ]; then
            cl_stop_instance "$MNT" >/dev/null 2>&1 || die "停止失败或挂载状态异常，回滚中止"
            make_backup pre-rollback || die "回滚前备份或校验失败"
            log "已备份当前 rootfs：$rb_name"
            [ "$MODE" != webui ] || OUT="INFO=已备份当前 rootfs：$rb_name"
        fi
        cl_tree_clear "$rb_stage" && cl_root_valid "$rb_stage/ubuntu" || die "暂存目录异常"
        if [ "$rb_existing" = 1 ]; then
            rb_dest="$LINUX_DIR/.ubuntu-old.${rb_stage##*.}"
            [ ! -e "$rb_dest" ] && [ ! -L "$rb_dest" ] || die "原系统暂存路径冲突"
            cl_tree_clear "$MNT" && cl_root_valid "$MNT" || die "原系统状态已改变"
            rb_old=$rb_dest
            mv "$MNT" "$rb_old" || die "原系统暂存失败"
        fi
        if ! { [ ! -e "$MNT" ] && [ ! -L "$MNT" ] && cl_tree_clear "$rb_stage" &&
               mv "$rb_stage/ubuntu" "$MNT" && cl_tree_clear "$MNT" && cl_root_valid "$MNT"; }; then
            if ! rb_recover; then
                die "回滚失败，原系统保留在 $rb_old，请手动恢复"
            fi
            die "回滚失败，未替换原系统"
        fi
        rb_commit=1
        if [ -n "$rb_old" ]; then
            cl_tree_clear "$MNT" && cl_root_valid "$MNT" && cl_tree_clear "$rb_old" &&
                cl_remove_tree "$rb_old" || blog "保留原系统：$rb_old"
        fi
        rb_v=$(read_label "$rb_target")
        printf '%s\n' "$rb_v" > "$rb_stage/version" &&
            mv -f "$rb_stage/version" "$LINUX_DIR/rootfs-version.txt" || blog "更新版本记录失败"
        sh "$MODULE_DIR/webui-desc.sh" >/dev/null 2>&1 || :
        log "已回滚到 $rb_target"
        if [ "$MODE" = webui ]; then
            OUT="${OUT}
OK=已回滚到 $rb_target"
            emit
        fi
        ;;
    *) die "未知操作" ;;
esac
