# 如果您需要更多的自定义，并且希望自己做所有事情
# 请在custom.sh中标注SKIPUNZIP=1
# 以跳过提取操作并应用默认权限/上下文上下文步骤。
# 请注意，这样做后，您的custom.sh将负责自行安装所有内容。
SKIPUNZIP=0

# 如果您需要调用Magisk内部的busybox
# 请在custom.sh中标注ASH_STANDALONE=1
ASH_STANDALONE=1

#名称
tar_name=chroot-linux-ubuntu
rootfs_dir=rootfs-ubuntu
rootfs_name=ubuntu

# 统一 PATH：必须包含 /usr/bin 与 /usr/sbin
# 否则 chroot 内的 apt / chpasswd / ssh-keygen 都无法解析（安装环境继承的是 Android 的 PATH）
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

#设置基础路径
LINUX_DIR=/data/local/linux
mnt=$LINUX_DIR/$rootfs_name
BAK_DIR="$LINUX_DIR/bak"

OLD_MODULE=/data/adb/modules/ChrootLinux
OLD_MNT="$LINUX_DIR/chroot-linux-ubuntu"
STAGE_DIR="$LINUX_DIR/.rootfs_stage"
SRC_DIR="$STAGE_DIR/payload/$rootfs_dir"
PREVIOUS="$STAGE_DIR/previous"

[ -n "${MODPATH:-}" ] && [ -d "$MODPATH" ] && [ ! -L "$MODPATH" ] || abort "! 模块路径异常"
_bb=""
for _c in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox; do
    [ -x "$_c" ] && _bb="$_c" && break
done
[ -n "$_bb" ] || _bb=$(command -v busybox) || abort "! 未找到 busybox"
busybox="$_bb"
MODULE_DIR="$MODPATH"
. "$MODPATH/functions.sh" || abort "! 无法加载安装公共函数"
[ ! -L "$LINUX_DIR" ] && mkdir -p "$LINUX_DIR" || abort "! Linux 目录异常"
cl_lock || abort "! 无法取得 Linux 操作锁"

inst_exists() { [ -e "$1" ] || [ -L "$1" ]; }
inst_file() { [ ! -L "$1" ] && [ -f "$1" ] && [ -s "$1" ]; }
inst_dir() { [ ! -L "$1" ] && [ -d "$1" ]; }

# 写入/更新 chroot.conf 的 KEY=VALUE（保留其它键）
# 密码并入 chroot.conf 后，不能再像以前那样 `echo > chroot.conf` 整体覆盖
# 用法：conf_set PORT 31415 "$MODPATH/chroot.conf"
inst_conf_set() {
    local _k="$1" _v="$2" _f="$3" _t
    [ -n "$_f" ] || return 1
    (umask 077; touch "$_f") || return 1
    _t=$(mktemp "$_f.tmp.XXXXXX") || return 1
    awk -v k="$_k" -v v="$_v" '
        index($0, k "=") == 1 { print k "=" v; done = 1; next }
        { print }
        END { if (!done) print k "=" v }
    ' "$_f" > "$_t" 2>/dev/null && mv "$_t" "$_f"
    local _status=$?
    rm -f "$_t" 2>/dev/null
    return "$_status"
}

# ── 安装模式选择 ──
# 音量下切换，音量上确认。ASH_STANDALONE=1 下用 /system/bin/getevent -qlc 1 读取一次按键；
# 无按键时 30 秒（墙钟计时）后自动采用默认项。
# 首次安装（无现有系统）不弹菜单，直接走全新安装。
# 也可预先写入 /data/local/linux/.install-mode（incremental|replace|skip）做无人值守安装。
install_mode_label() {
    case "$1" in
        incremental) echo "升级安装（保留现有系统，只补缺失文件）" ;;
        replace) echo "重装系统（旧系统打包备份后全新部署）" ;;
        skip) echo "仅更新模块（不动 Linux 系统）" ;;
        *) echo "未知" ;;
    esac
}

# ── rootfs 系列（24 / 26）──
# 跨大版本不能用「升级安装」：增量合并只补缺失文件、已有非空文件全部保留，
# 两套系统的库与 dpkg 数据库会混在一起，最后既不是旧的也不是新的。
series_of() {
    printf '%s' "$1" | sed -n 's/.*Ubuntu[ ]*\([0-9][0-9]*\)\..*/\1/p' | head -1
}
# 本包内置 rootfs 的系列
zip_series() {
    local _l=""
    [ -f "$MODPATH/rootfs-version.txt" ] && _l=$(tr -d '\r\n' < "$MODPATH/rootfs-version.txt" 2>/dev/null)
    [ -z "$_l" ] && _l="$rootfs_name"
    series_of "$_l"
}
# 已安装系统实际的系列。
# 以 os-release 为准：rootfs-version.txt 是安装器自己写的记录，
# 旧版本曾经把「zip 的版本」误写进去，拿它判断会得到错误结论。
sys_series() {
    local _l
    _l=$(actual_rootfs_label "$mnt")
    [ -z "$_l" ] && inst_file "$LINUX_DIR/rootfs-version.txt" && _l=$(tr -d '\r\n' < "$LINUX_DIR/rootfs-version.txt")
    series_of "$_l"
}
# Ubuntu 的 /etc/os-release 通常是相对链接，不能在宿主上任意跟随。
actual_rootfs_label() {
    local _r="$1" _f="$1/etc/os-release"
    inst_dir "$_r" && inst_dir "$_r/etc" || return 1
    if [ -L "$_f" ]; then
        case "$(readlink "$_f")" in
            ../usr/lib/os-release|/usr/lib/os-release) _f="$_r/usr/lib/os-release" ;;
            *) return 1 ;;
        esac
        inst_dir "$_r/usr" && inst_dir "$_r/usr/lib" || return 1
    fi
    inst_file "$_f" || return 1
    sed -n 's/^PRETTY_NAME=//p' "$_f" | head -1 | tr -d '"'
}

read_install_key() {
    local _event _deadline
    # 参考 OpenList-Magisk 的 until_key：
    # getevent 只接受一个 device 参数，不能传 /dev/input/event*（会直接打印 usage）。
    # 不传设备时由 getevent 自行读取输入事件，再用 awk 取 EV_KEY / DOWN 的键名。
    # 用墙钟计时：getevent 每次最多阻塞 1 秒，杂散事件又会提前返回，
    # 按「循环次数×0.5 秒」算出来的实际时长会飘（原「10 秒」实测 10~30 秒）。
    _deadline=$(( $(date +%s) + ${INSTALL_KEY_TIMEOUT:-30} ))
    while [ "$(date +%s)" -lt "$_deadline" ]; do
        if [ -n "$_bb" ]; then
            _event=$("$_bb" timeout 1 getevent -qlc 1 2>/dev/null | awk '{if ($2=="EV_KEY" && $4=="DOWN") {print $3; exit}}')
        else
            _event=$(getevent -qlc 1 2>/dev/null | awk '{if ($2=="EV_KEY" && $4=="DOWN") {print $3; exit}}')
        fi
        case "$_event" in
            KEY_VOLUMEUP) echo UP; return ;;
            KEY_VOLUMEDOWN) echo DOWN; return ;;
        esac
        sleep 0.2 2>/dev/null || sleep 1
    done
    echo NONE
}

choose_install_mode() {
    local _sel=0 _key _confirmed=0 _saved="" _zs _ss _cross=0
    local _root="$mnt"
    INSTALL_MODE="skip"

    # 首次安装：没有现有 rootfs（含改名前的旧目录），没有可保留的东西，直接全新部署
    inst_exists "$_root" || _root="$OLD_MNT"
    if ! inst_exists "$_root"; then
        INSTALL_MODE="fresh"
        ui_print "- 未检测到已有系统，执行全新安装"
        return 0
    fi

    # 跨大版本检测：zip 内置 rootfs 的系列 vs 已装系统系列
    _zs=$(zip_series)
    _ss=$(series_of "$(actual_rootfs_label "$_root")")
    if [ -z "$_ss" ] || [ "$_zs" != "$_ss" ]; then
        _cross=1
        ui_print ""
        ui_print "! 系统系列不符或未知：已装 Ubuntu $_ss，本包 Ubuntu $_zs"
        ui_print "! 跨版本的「升级安装」会把两套系统文件混在一起，已禁用该选项"
        ui_print "! 只能选：重装系统（先备份旧系统）/ 仅更新模块"
    fi

    # 无人值守：/data/local/linux/.install-mode
    if inst_file "$LINUX_DIR/.install-mode"; then
        _saved=$(cat "$LINUX_DIR/.install-mode" 2>/dev/null)
        case "$_saved" in
            incremental|replace|skip)
                if [ "$_cross" = "1" ] && [ "$_saved" = "incremental" ]; then
                    ui_print "! .install-mode=incremental 与跨版本冲突，改为仅更新模块"
                    _saved="skip"
                fi
                INSTALL_MODE="$_saved"
                ui_print "- 已从 $LINUX_DIR/.install-mode 读取安装模式：$(install_mode_label "$INSTALL_MODE")"
                return 0
                ;;
        esac
    fi

    ui_print ""
    ui_print "安装模式选择："
    if [ "$_cross" = "1" ]; then
        ui_print "  1. $(install_mode_label skip)"
        ui_print "  2. $(install_mode_label replace)"
        ui_print "音量下切换，音量上确认；30 秒无操作默认：$(install_mode_label skip)"
        ui_print "> 当前：$(install_mode_label skip)"
        INSTALL_MODE="skip"
    else
        ui_print "  1. $(install_mode_label incremental)"
        ui_print "  2. $(install_mode_label replace)"
        ui_print "  3. $(install_mode_label skip)"
        ui_print "音量下切换，音量上确认；30 秒无操作默认：$(install_mode_label incremental)"
        ui_print "> 当前：$(install_mode_label incremental)"
        INSTALL_MODE="incremental"
    fi

    while [ "$_confirmed" = "0" ]; do
        _key=$(read_install_key)
        case "$_key" in
            DOWN)
                if [ "$_cross" = "1" ]; then
                    _sel=$(( (_sel + 1) % 2 ))
                    case $_sel in
                        0) INSTALL_MODE="skip" ;;
                        1) INSTALL_MODE="replace" ;;
                    esac
                else
                    _sel=$(( (_sel + 1) % 3 ))
                    case $_sel in
                        0) INSTALL_MODE="incremental" ;;
                        1) INSTALL_MODE="replace" ;;
                        2) INSTALL_MODE="skip" ;;
                    esac
                fi
                ui_print "> 当前：$(install_mode_label "$INSTALL_MODE")"
                ;;
            UP)
                _confirmed=1
                ;;
            *)
                break
                ;;
        esac
    done
    # 超时/无按键：跨版本默认仅更新模块，同版本默认增量
    if [ "$_confirmed" != "1" ]; then
        if [ "$_cross" = "1" ]; then INSTALL_MODE="skip"; else INSTALL_MODE="incremental"; fi
    fi
    ui_print "- 已选择：$(install_mode_label "$INSTALL_MODE")"
    if [ "$INSTALL_MODE" = "replace" ]; then
        ui_print "  重装会清空 rootfs 里已装的软件；/root /workspace /usr/local /opt 会保留"
    fi
}

# 安装器不再自己实现备份，只调用公共 rootfs-bak.sh，并把输出转成 ui_print
# 流式输出：备份要跑几分钟，若等结束再一次性打印，安装界面会像卡死。
# 这里后台跑 + 轮询日志新增行，边跑边 ui_print（含脚本自己打的百分比进度）。
run_rootfs_bak() {
    local _log="$STAGE_DIR/backup.log"
    local _line _rc _pid _n=0 _new
    : > "$_log" 2>/dev/null || return 1
    # 用 sh 拉起：安装器解压 zip 不保留执行位（全 644），不能依赖 x 位
    sh "$MODPATH/rootfs-bak.sh" backup:replace > "$_log" 2>&1 &
    _pid=$!
    while kill -0 "$_pid" 2>/dev/null; do
        _new=$(sed -n "$((_n + 1)),\$p" "$_log" 2>/dev/null)
        if [ -n "$_new" ]; then
            printf '%s\n' "$_new" | while IFS= read -r _line; do ui_print "$_line"; done
            _n=$(wc -l < "$_log" 2>/dev/null | tr -d ' ')
            [ -z "$_n" ] && _n=0
        fi
        sleep 0.5
    done
    wait "$_pid"
    _rc=$?
    # 收尾：把循环退出后写入的最后几行也打出来
    _new=$(sed -n "$((_n + 1)),\$p" "$_log" 2>/dev/null)
    [ -n "$_new" ] && printf '%s\n' "$_new" | while IFS= read -r _line; do ui_print "$_line"; done
    rm -f "$_log" 2>/dev/null
    return "$_rc"
}

# 不允许根目录本身被覆盖；只停正式/旧版目标，绝不对暂存目录派发信号。
inst_stop() {
    local mnt="$1" _left _p
    inst_dir "$mnt" || return 1
    _left=$(leftover_mount_count "$mnt") || return 1
    case "$_left" in ''|*[!0-9]*) return 1 ;; esac
    # 部分旧版卸载器按字符串前缀匹配。遇到同名前缀的兄弟挂载也拒绝操作。
    awk -v p="$mnt" 'index($5,p)==1 && index($5,p "/")!=1 {bad=1}
        END {exit (!NR || bad)}' /proc/self/mountinfo || return 1
    if inst_exists "$LINUX_DIR/.no_auto_stop"; then
        [ "$_left" = 0 ] || return 1
    else
        kill_chroot_pids || return 1
        chroot_power off || :
    fi
    for _p in /proc/[0-9]*/root; do
        [ "$(readlink "$_p" 2>/dev/null)" != "$mnt" ] || return 1
    done
    if [ "$_left" != 0 ]; then
        cl_stop_instance "$mnt" || return 1
    fi
    cl_tree_clear "$mnt" && cl_root_valid "$mnt"
}

# 检查本次确实新增了一个可读、CRC 正常且含完整基础结构的备份。
# 不依据面向用户的日志文本做判断；备份子进程继承父进程的锁令牌。
inst_backup() {
    local _f _new=""
    [ ! -L "$BAK_DIR" ] && mkdir -p "$BAK_DIR" && cl_tree_clear "$BAK_DIR" || return 1
    mkdir "$STAGE_DIR/before" || return 1
    for _f in "$BAK_DIR"/ubuntu-*.tar.gz; do
        inst_exists "$_f" || continue
        inst_file "$_f" && mkdir "$STAGE_DIR/before/${_f##*/}" || return 1
    done
    cl_tree_clear "$mnt" && cl_root_valid "$mnt" && run_rootfs_bak || return 1
    cl_tree_clear "$BAK_DIR" || return 1
    for _f in "$BAK_DIR"/ubuntu-*.tar.gz; do
        [ ! -d "$STAGE_DIR/before/${_f##*/}" ] || continue
        [ -z "$_new" ] && inst_file "$_f" || return 1
        _new="$_f"
    done
    # backup:replace 在发布前已做 gunzip -t 和 tar 成员检查，避免大系统重复解压。
    [ -n "$_new" ] && inst_file "$_new.version"
}

# 仅接受可明确辨认的原连接配置，绝不在增量模式下重置端口、账号或认证策略。
inst_keep_config() {
    local _cf="$OLD_MODULE/chroot.conf" _legacy="$OLD_MODULE/chroot-password.txt" _pw
    inst_file "$_cf" && [ ! -L "$MODPATH/chroot.conf" ] || return 1
    awk '
        /^[[:space:]]*(#|$)/ {next}
        !/^[A-Za-z_][A-Za-z0-9_]*=/ {bad=1}
        /^PORT=/ {ports++}
        /^USER=/ {if (++users>1 || $0!="USER=root") bad=1}
        /^PASS=/ {if (++passwords>1 || $0=="PASS=") bad=1}
        END {exit (bad || ports!=1)}' "$_cf" || return 1
    CHROOT_PORT=$(sed -n 's/^PORT=//p' "$_cf") || return 1
    valid_ssh_port "$CHROOT_PORT" || return 1
    if [ "$MODPATH" != "$OLD_MODULE" ]; then
        (umask 077; cp "$_cf" "$MODPATH/chroot.conf") || return 1
    fi
    if inst_file "$_legacy" && ! grep -q '^PASS=' "$_cf"; then
        _pw=$(tr -d ' \r\n' < "$_legacy") || return 1
        [ -n "$_pw" ] && inst_conf_set PASS "$_pw" "$MODPATH/chroot.conf" || return 1
    fi
    chmod 600 "$MODPATH/chroot.conf"
}

inst_layout() {
    local _r="$1" _d
    cl_tree_clear "$_r" && cl_root_valid "$_r" || return 1
    for _d in usr usr/bin usr/sbin etc etc/ssh; do inst_dir "$_r/$_d" || return 1; done
    for _d in usr/bin/apt usr/bin/dpkg usr/bin/ssh-keygen usr/sbin/sshd; do
        inst_file "$_r/$_d" && [ -x "$_r/$_d" ] || return 1
    done
    inst_file "$_r/etc/ssh/sshd_config" && inst_file "$_r/etc/passwd" && inst_file "$_r/etc/shadow" &&
        grep -q '^root:[^:]*:0:' "$_r/etc/passwd" && grep -q '^root:[^:][^:]*:' "$_r/etc/shadow"
}

# 仅为离线初始化挂载两个私有 tmpfs，不绑定宿主 /dev、/proc、/sys。
# 始终在子 shell 中卸载；挂载/卸载失败都禁止切换、禁止递归删除。
inst_offline() (
    local mnt="$1" _action="$2" _dev=0 _run=0 _node
    inst_layout "$mnt" || exit 1
    for _node in dev run tmp; do
        [ ! -L "$mnt/$_node" ] && mkdir -p "$mnt/$_node" || exit 1
    done
    trap '_rc=$?; trap - EXIT HUP INT TERM
        if [ "$_run" = 1 ]; then "$busybox" umount "$mnt/run" || _rc=1; fi
        if [ "$_dev" = 1 ]; then "$busybox" umount "$mnt/dev" || _rc=1; fi
        cl_tree_clear "$mnt" || _rc=1
        exit "$_rc"' EXIT
    trap 'exit 1' HUP INT TERM
    "$busybox" mount -t tmpfs -o nosuid,noexec,mode=755 tmpfs "$mnt/dev" || exit 1
    _dev=1
    "$busybox" mount -t tmpfs -o nosuid,noexec,nodev,mode=755 tmpfs "$mnt/run" || exit 1
    _run=1
    "$busybox" mountpoint -q "$mnt/dev" && "$busybox" mountpoint -q "$mnt/run" || exit 1
    for _node in 'null 1 3' 'zero 1 5' 'random 1 8' 'urandom 1 9' 'tty 5 0'; do
        set -- $_node
        "$busybox" mknod -m 666 "$mnt/dev/$1" c "$2" "$3" || exit 1
    done
    mkdir -m 755 "$mnt/run/sshd" || exit 1
    if [ "$_action" = prepare ]; then
        inst_keys || exit 1
        if [ "$INSTALL_MODE" != incremental ]; then
            chmod 1777 "$mnt/tmp" && inst_new_login || exit 1
        fi
    fi
    guest_exec /usr/sbin/sshd -t -p "$CHROOT_PORT" || exit 1
    exit 0
)

inst_new_login() {
    local _pw _cfg="$mnt/etc/ssh/sshd_config" _cf="$STAGE_DIR/chroot.conf"
    sed -i -e "s/^#*Port .*/Port $CHROOT_PORT/" \
        -e 's/^#*PasswordAuthentication .*/PasswordAuthentication yes/' \
        -e 's/^#*PermitRootLogin .*/PermitRootLogin yes/' "$_cfg" || return 1
    if ! grep -qE '^Subsystem[[:space:]]+sftp' "$_cfg"; then
        echo 'Subsystem sftp /usr/lib/openssh/sftp-server' >> "$_cfg" || return 1
    fi
    _pw=$("$busybox" head -c 512 /dev/urandom | "$busybox" tr -dc 'A-Za-z0-9' | "$busybox" head -c 12)
    [ "${#_pw}" = 12 ] && printf 'root:%s\n' "$_pw" | guest_exec /usr/sbin/chpasswd || return 1
    inst_conf_set USER root "$_cf" && inst_conf_set PASS "$_pw" "$_cf" && chmod 600 "$_cf"
}

# 安装包内可能带有 CI 生成的私钥。先清空整组，再按算法逐把恢复或本机生成。
# 只接受 root 独占的普通单链接私钥，绝不信任外部 .pub；从私钥重新导出验证。
inst_keys() {
    local _dir="$mnt/etc/ssh" _store="$LINUX_DIR/etc_ssh" _k _f _saved _rc
    cl_tree_clear "$_store" && inst_dir "$_dir" || return 1
    for _f in "$_dir"/ssh_host_*; do
        inst_exists "$_f" || continue
        [ ! -d "$_f" ] || return 1
        _saved="$_store/${_f##*/}"
        if [ "${_f%_key}" != "$_f" ] && inst_file "$_f" && inst_file "$_saved"; then
            "$busybox" cmp -s "$_f" "$_saved"; _rc=$?
            [ "$_rc" = 1 ] || { ui_print "! 持久密钥与包内密钥重复或不可核验，拒绝使用"; return 1; }
        fi
        rm -f "$_f" || return 1
    done
    for _k in $INST_KEYS; do
        _saved="$_store/$_k"
        cl_runner_pub "$_saved.pub" && continue
        inst_exists "$_saved" || continue
        inst_file "$_saved" || return 1
        case "$("$busybox" stat -c '%u:%a:%h' "$_saved")" in 0:400:1|0:600:1) ;; *) return 1 ;; esac
        (umask 077; cp "$_saved" "$_dir/$_k") || return 1
    done
    guest_exec /usr/bin/ssh-keygen -A || return 1
    for _k in $INST_KEYS; do
        _f="$_dir/$_k"
        inst_file "$_f" && chmod 600 "$_f" && [ ! -L "$_f.pub" ] || return 1
        guest_exec /usr/bin/ssh-keygen -y -P '' -f "/etc/ssh/$_k" > "$_f.pub" || return 1
        inst_file "$_f.pub" || return 1
        if ! inst_exists "$_store/$_k" || cl_runner_pub "$_store/$_k.pub"; then
            (umask 077; cp "$_f" "$STAGE_DIR/$_k") &&
                mv -f "$STAGE_DIR/$_k" "$_store/$_k" || return 1
        fi
        [ ! -L "$_store/$_k.pub" ] && [ ! -d "$_store/$_k.pub" ] || return 1
        cp "$_f.pub" "$STAGE_DIR/$_k.pub" && mv -f "$STAGE_DIR/$_k.pub" "$_store/$_k.pub" || return 1
    done
}

# 增量只补 /usr 的发行版文件，绝不合并 etc、dpkg 数据库、用户目录或覆盖空文件。
# 不跟随旧目录中的链接；按缺失子树记账。失败时逆向移回暂存区。
inst_fill() {
    local _rel="$1" _src _dst _name
    for _src in "$SRC_DIR/$_rel"/* "$SRC_DIR/$_rel"/.[!.]* "$SRC_DIR/$_rel"/..?*; do
        inst_exists "$_src" || continue
        _name="$_rel/${_src##*/}"
        _dst="$mnt/$_name"
        case "$_name" in usr/local|usr/bin/set.sh) continue ;; *'
'*) return 1 ;; esac
        if ! inst_exists "$_dst"; then
            printf '%s\n' "$_name" >> "$STAGE_DIR/added" && mv "$_src" "$_dst" || return 1
        elif inst_dir "$_src" && inst_dir "$_dst"; then
            inst_fill "$_name" || return 1
        fi
    done
    return 0
}

inst_increment() {
    local _rel _dst _src
    inst_layout "$mnt" && mkdir "$STAGE_DIR/saved" || return 1
    _merging=1
    for _rel in $INST_FILES; do
        _dst="$mnt/$_rel"; _src="$SRC_DIR/$_rel"
        inst_file "$_src" || return 1
        if inst_exists "$_dst"; then
            [ ! -L "$_dst" ] && [ -f "$_dst" ] && mv "$_dst" "$STAGE_DIR/saved/${_rel##*/}" || return 1
        fi
        mv "$_src" "$_dst" || return 1
    done
    inst_fill usr && cl_tree_clear "$mnt" && inst_offline "$mnt" check || return 1
    cl_tree_clear "$mnt" && cl_migrate_apt "$mnt" && prepare_guest_defaults
}

inst_undo_merge() {
    local _rel _saved
    if [ -f "$STAGE_DIR/added" ]; then
        while IFS= read -r _rel; do
            case "$_rel" in usr/*) ;; *) return 1 ;; esac
            inst_exists "$SRC_DIR/$_rel" || mv "$mnt/$_rel" "$SRC_DIR/$_rel" || return 1
        done < "$STAGE_DIR/added"
    fi
    for _rel in $INST_FILES; do
        _saved="$STAGE_DIR/saved/${_rel##*/}"
        inst_exists "$SRC_DIR/$_rel" || mv "$mnt/$_rel" "$SRC_DIR/$_rel" || return 1
        if inst_exists "$_saved"; then
            ! inst_exists "$mnt/$_rel" && mv "$_saved" "$mnt/$_rel" || return 1
        fi
    done
    return 0
}

# 仅撤销本次事务的改名。任何路径不可信时宁可保留现场，也不递归删除。
inst_restore() {
    cl_tree_clear "$STAGE_DIR" || return 1
    if [ "$_switching" = 0 ] && [ "$_merging" = 0 ] && [ "$_legacy" = 0 ] && ! inst_exists "$PREVIOUS"; then return 0; fi
    if inst_exists "$mnt"; then
        cl_tree_clear "$mnt" || return 1
        if [ "$_switching" = 1 ] && ! inst_exists "$SRC_DIR"; then
            [ "$("$busybox" stat -c '%d:%i' "$mnt")" = "$_new_id" ] && mv "$mnt" "$SRC_DIR" || return 1
        fi
    fi
    if inst_exists "$PREVIOUS"; then
        ! inst_exists "$mnt" && cl_tree_clear "$PREVIOUS" && cl_root_valid "$PREVIOUS" &&
            mv "$PREVIOUS" "$mnt" && cl_root_valid "$mnt" || return 1
    fi
    if [ "$_merging" = 1 ]; then inst_undo_merge || return 1; fi
    if [ "$_legacy" = 1 ] && ! inst_exists "$OLD_MNT"; then
        cl_tree_clear "$mnt" && cl_root_valid "$mnt" && mv "$mnt" "$OLD_MNT" || return 1
    fi
    return 0
}

inst_finish() {
    if [ "$_committed" != 1 ] && ! inst_restore; then
        ui_print "! 无法安全回退，保留 $STAGE_DIR（原系统如已移出在 previous），请手动恢复"
        return 1
    fi
    cl_tree_clear "$STAGE_DIR" && cl_remove_tree "$STAGE_DIR" || ui_print "! 请检查暂存目录：$STAGE_DIR"
}

inst_install() (
    local _legacy=0 _switching=0 _committed=0 _merging=0 _new_id _old="$mnt" _d _k _series _label _contents _src
    local INST_KEYS='ssh_host_ed25519_key ssh_host_rsa_key ssh_host_ecdsa_key' INST_FILES='usr/bin/set.sh'
    for _k in $INST_KEYS; do INST_FILES="$INST_FILES etc/ssh/$_k etc/ssh/$_k.pub"; done
    if inst_exists "$OLD_MNT"; then
        ! inst_exists "$mnt" || { ui_print '! 新旧目录同时存在，请先人工确认'; exit 1; }
        _old="$OLD_MNT"
    fi
    case "$INSTALL_MODE" in fresh|incremental|replace) ;; *) exit 1 ;; esac
    if [ "$INSTALL_MODE" = fresh ]; then
        ! inst_exists "$_old" || exit 1
    else
        inst_dir "$_old" && cl_root_valid "$_old" || { ui_print '! 原系统结构异常，拒绝替换'; exit 1; }
    fi
    [ ! -L "$MODPATH/chroot.conf" ] && [ ! -d "$MODPATH/chroot.conf" ] || exit 1
    if [ "$INSTALL_MODE" = incremental ]; then
        inst_keep_config || { ui_print '! 原连接配置缺失或损坏，拒绝增量安装'; exit 1; }
    fi
    # 固定名称 + 排他创建：断电或上轮回退未完成时绝不覆盖救援副本。
    mkdir -m 700 "$STAGE_DIR" || { ui_print "! 无法创建 $STAGE_DIR，请检查是否有未完成的安装"; exit 1; }
    trap '_rc=$?; trap - EXIT HUP INT TERM; inst_finish || _rc=1; exit "$_rc"' EXIT
    trap 'exit 1' HUP INT TERM
    cl_tree_clear "$STAGE_DIR" && mkdir "$STAGE_DIR/payload" || exit 1
    ui_print '- 正在解压并校验暂存系统...'
    inst_file "$MODPATH/$tar_name.tar.gz" &&
        "$busybox" gunzip -t < "$MODPATH/$tar_name.tar.gz" &&
        "$busybox" tar -xzf "$MODPATH/$tar_name.tar.gz" -C "$STAGE_DIR/payload" &&
        cl_tree_clear "$STAGE_DIR" && inst_layout "$SRC_DIR" || { ui_print '! 安装包解压或结构校验失败'; exit 1; }
    _series=$(series_of "$(actual_rootfs_label "$SRC_DIR")")
    [ -n "$_series" ] && [ "$_series" = "$(zip_series)" ] || { ui_print '! 安装包版本不符'; exit 1; }
    if [ "$INSTALL_MODE" = incremental ]; then
        [ "$_series" = "$(series_of "$(actual_rootfs_label "$_old")")" ] || exit 1
    else
        (umask 077; : > "$STAGE_DIR/chroot.conf") || exit 1
        CHROOT_PORT=$(MODULE_DIR="$STAGE_DIR"; chroot_port_ensure) || exit 1
    fi
    [ ! -L "$SRC_DIR/usr/bin/set.sh" ] && [ ! -d "$SRC_DIR/usr/bin/set.sh" ] &&
        cp "$MODPATH/set.sh" "$SRC_DIR/usr/bin/set.sh" && chmod 755 "$SRC_DIR/usr/bin/set.sh" || exit 1
    cl_migrate_apt "$SRC_DIR" && (mnt="$SRC_DIR"; prepare_guest_defaults) || exit 1
    if [ "$INSTALL_MODE" != fresh ]; then
        inst_stop "$_old" || { ui_print '! 保护开关生效、停止失败或挂载状态异常'; exit 1; }
        if [ "$INSTALL_MODE" = incremental ]; then
            inst_layout "$_old" && [ "$_series" = "$(series_of "$(actual_rootfs_label "$_old")")" ] || exit 1
        fi
    fi
    for _d in root_home workspace usr_local opt etc_ssh; do
        [ ! -L "$LINUX_DIR/$_d" ] || exit 1
        if [ "$_d" = etc_ssh ]; then
            (umask 077; mkdir -p "$LINUX_DIR/$_d") || exit 1
        else
            mkdir -p "$LINUX_DIR/$_d" || exit 1
        fi
        cl_tree_clear "$LINUX_DIR/$_d" || exit 1
    done
    # 不能先 chmod 再信任曾允许他人写入的密钥目录。
    case "$("$busybox" stat -c '%u:%a' "$LINUX_DIR/etc_ssh")" in
        0:7[0145][0145]) chmod 700 "$LINUX_DIR/etc_ssh" || exit 1 ;;
        *) ui_print '! SSH 密钥目录属主或权限异常'; exit 1 ;;
    esac
    inst_offline "$SRC_DIR" prepare || { ui_print '! SSH 离线初始化或校验失败'; exit 1; }
    if [ "$_old" = "$OLD_MNT" ]; then
        _legacy=1
        ! inst_exists "$mnt" && cl_tree_clear "$OLD_MNT" && cl_root_valid "$OLD_MNT" && mv "$OLD_MNT" "$mnt" || exit 1
    fi
    if [ "$INSTALL_MODE" = incremental ]; then
        ui_print '- 保留原系统和认证配置，只补缺失的发行版文件'
        inst_increment || { ui_print '! 增量安装失败'; exit 1; }
    else
        if [ "$INSTALL_MODE" = replace ]; then
            inst_backup || { ui_print '! 旧系统备份或校验失败，未切换'; exit 1; }
            cl_tree_clear "$STAGE_DIR" && ! inst_exists "$PREVIOUS" && cl_tree_clear "$mnt" &&
                cl_root_valid "$mnt" && mv "$mnt" "$PREVIOUS" || exit 1
        fi
        _new_id=$("$busybox" stat -c '%d:%i' "$SRC_DIR") || exit 1
        _switching=1
        ! inst_exists "$mnt" && cl_tree_clear "$STAGE_DIR" && inst_layout "$SRC_DIR" && mv "$SRC_DIR" "$mnt" || exit 1
    fi
    inst_layout "$mnt" && [ "$(series_of "$(actual_rootfs_label "$mnt")")" = "$_series" ] || exit 1
    for _d in root_home usr_local; do
        case "$_d" in root_home) _src="$mnt/root" ;; usr_local) _src="$mnt/usr/local" ;; esac
        _contents=$(ls -A "$LINUX_DIR/$_d") || exit 1
        if [ -z "$_contents" ] && inst_dir "$_src"; then
            cp -a "$_src/." "$LINUX_DIR/$_d/" || exit 1
        fi
    done
    if [ "$INSTALL_MODE" != incremental ]; then
        inst_file "$STAGE_DIR/chroot.conf" && cp -p "$STAGE_DIR/chroot.conf" "$MODPATH/chroot.conf" || exit 1
    fi
    _label=$(actual_rootfs_label "$mnt") || exit 1
    [ ! -L "$LINUX_DIR/rootfs-version.txt" ] && [ ! -d "$LINUX_DIR/rootfs-version.txt" ] &&
        printf '%s\n' "$_label" > "$STAGE_DIR/version" && mv -f "$STAGE_DIR/version" "$LINUX_DIR/rootfs-version.txt" || exit 1
    _committed=1
    ui_print "- SSH 已通过校验（端口 $CHROOT_PORT），请在 WebUI 查看连接信息"
    exit 0
)

# 在改动 rootfs 前同步开关；关闭的开关也要清除更新目录中的旧标记。
inst_sync_flags() {
    local _flag _src _dst
    [ "$OLD_MODULE" != "$MODPATH" ] || return 0
    [ -d "$OLD_MODULE" ] || return 0
    for _flag in local_only autostart_off keepawake; do
        _src="$OLD_MODULE/$_flag"
        _dst="$MODPATH/$_flag"
        [ ! -L "$_src" ] && [ ! -L "$_dst" ] || return 1
        if [ -f "$_src" ]; then
            if [ ! -e "$_dst" ]; then
                (umask 077; touch "$_dst") || return 1
            fi
            [ -f "$_dst" ] || return 1
        else
            [ ! -e "$_src" ] && rm -f "$_dst" || return 1
        fi
    done
}

inst_sync_flags || abort "! 无法继承模块开关，停止安装，请检查旧模块和更新目录"

if [ -f "$MODPATH/module-only.flag" ]; then
    cl_root_valid "$mnt" || abort "! 此更新包只适用于已安装的完整 Ubuntu 系统"
    inst_keep_config || abort "! 原模块配置缺失或异常，停止更新"
    INSTALL_MODE=skip
    rm -f "$MODPATH/module-only.flag"
else
    choose_install_mode
fi
if [ "$INSTALL_MODE" != "skip" ]; then
    inst_install || abort "! 安装失败；请检查上面的错误，勿直接清空暂存目录"
else
    ui_print "- 仅更新模块：不停止、不卸载、不安装系统，只替换模块文件"
    OLD_MODULE=/data/adb/modules/ChrootLinux
    if [ -d "$OLD_MODULE" ] && [ "$OLD_MODULE" != "$MODPATH" ]; then
        if [ -f "$OLD_MODULE/chroot.conf" ]; then inst_keep_config || abort "! 无法保留原模块配置"; fi
        # 旧版本把密码放在独立文件：迁移进 chroot.conf 的 PASS=
        if [ -f "$OLD_MODULE/chroot-password.txt" ] && ! grep -q '^PASS=' "$MODPATH/chroot.conf" 2>/dev/null; then
            _old_pw=$(tr -d ' \r\n' < "$OLD_MODULE/chroot-password.txt" 2>/dev/null)
            [ -n "$_old_pw" ] && inst_conf_set PASS "$_old_pw" "$MODPATH/chroot.conf"
        fi
        rm -f "$MODPATH/chroot-password.txt" 2>/dev/null
        ui_print "- 已保留旧模块的连接配置"
    fi
fi

rm -f "$MODPATH/$tar_name.tar.gz" 2>/dev/null
rm -f "$MODPATH/chroot-password.txt" 2>/dev/null

# 模块更新通道按「实际装好的 rootfs 系列」写。
# zip 里的 updateJson 是按包写死的：拿 24 的包装到 26 系统上（仅更新模块）会把通道带歪，
# 之后每次更新都推 24 的包。这里统一按系统实际版本覆盖一次。
_sr=$(sys_series)
if [ -n "$_sr" ] && [ -f "$MODPATH/module.prop" ]; then
    _uj="https://github.com/Alien-Et/Android-ChrootLinux/releases/latest/download/update-${_sr}.json"
    if grep -q '^updateJson=' "$MODPATH/module.prop" 2>/dev/null; then
        sed -i "s#^updateJson=.*#updateJson=$_uj#" "$MODPATH/module.prop" 2>/dev/null
    else
        echo "updateJson=$_uj" >> "$MODPATH/module.prop"
    fi
    ui_print "- 模块更新通道：update-${_sr}.json（匹配当前 Ubuntu $_sr）"
fi

ui_print "- 安装完成！"
ui_print ""
ui_print "启动 Linux:"
ui_print "  KernelSU / APatch: 模块卡片上的「打开」→ WebUI 点「启动」"
ui_print "  命令行: su -c 'sh /data/adb/modules/ChrootLinux/start-chroot-linux-ubuntu.sh'"
ui_print ""
ui_print "重装/升级说明:"
ui_print "  安装时会自动停止并卸载运行中的 chroot，无需先手动 stop"
ui_print "  若正在跑长任务，先执行 touch /data/local/linux/.no_auto_stop 可阻止自动停止"
ui_print ""
ui_print "停止 Linux:"
ui_print "  KernelSU / APatch: WebUI 点「停止」"
ui_print "  命令行: su -c 'sh /data/adb/modules/ChrootLinux/stop-chroot-linux-ubuntu.sh'"
ui_print ""
ui_print "若 SSH 或网络问题，启动后执行 set.sh 即可"
ui_print ""
ui_print "用户数据目录（重装系统不丢）:"
ui_print "  /data/local/linux/workspace  ->  chroot /workspace"
ui_print "  /data/local/linux/root_home  ->  chroot /root"
ui_print "  /data/local/linux/usr_local  ->  chroot /usr/local"
ui_print "  /data/local/linux/opt        ->  chroot /opt"
ui_print "  /data/local/linux/etc_ssh    ->  SSH host key 备份"

ui_print "- Setting permissions"
#设置权限
set_perm $MODPATH/start-$tar_name.sh 0 0 0755
set_perm $MODPATH/stop-$tar_name.sh 0 0 0755
set_perm $MODPATH/uninstall.sh 0 0 0755
set_perm $MODPATH/functions.sh 0 0 0644
set_perm $MODPATH/android-profile.sh 0 0 0644
set_perm $MODPATH/webui-local.sh 0 0 0755
if [ -f "$MODPATH/chroot.conf" ]; then set_perm "$MODPATH/chroot.conf" 0 0 0600; fi
set_perm $MODPATH/set.sh 0 0 0755
#WebUI 辅助脚本（状态采集/列目录/同步模块描述）
set_perm $MODPATH/webui-status.sh 0 0 0755
set_perm $MODPATH/webui-ls.sh 0 0 0755
set_perm $MODPATH/webui-log.sh 0 0 0755
set_perm $MODPATH/webui-mounts.sh 0 0 0755
set_perm $MODPATH/webui-desc.sh 0 0 0755
set_perm $MODPATH/webui-account.sh 0 0 0755
set_perm $MODPATH/webui-baks.sh 0 0 0755
set_perm $MODPATH/webui-procs.sh 0 0 0755
set_perm $MODPATH/webui-dash.sh 0 0 0755
set_perm $MODPATH/rootfs-bak.sh 0 0 0755

#默认权限请勿删除
set_perm $MODPATH/service.sh 0 0 0755
cl_unlock
