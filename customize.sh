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

# 展示用 rootfs 版本：优先取 zip 内 rootfs-version.txt，其次取已安装 rootfs 的 os-release
get_rootfs_label() {
    local _label="" _f="${1:-$mnt}/etc/os-release"
    [ -f "$MODPATH/rootfs-version.txt" ] && _label=$(tr -d '\r\n' < "$MODPATH/rootfs-version.txt" 2>/dev/null)
    [ -z "$_label" ] && [ -f "$LINUX_DIR/rootfs-version.txt" ] && _label=$(tr -d '\r\n' < "$LINUX_DIR/rootfs-version.txt" 2>/dev/null)
    [ -z "$_label" ] && [ -r "$_f" ] && _label=$(grep '^PRETTY_NAME=' "$_f" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"')
    [ -z "$_label" ] && _label="Ubuntu 26.04.1 LTS arm64"
    printf '%s' "$_label"
}
ROOTFS_LABEL=$(get_rootfs_label "$mnt")

#创建目录
mkdir -p $LINUX_DIR

# 取展示用 IP：优先局域网地址（wlan0/eth0），移动网络或无连接时回退 127.0.0.1
get_chroot_ip() {
    local _ip="" _dev=""
    for _dev in wlan0 eth0; do
        _ip=$(ip -4 addr show dev "$_dev" 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | head -1)
        [ -n "$_ip" ] && break
    done
    case "$_ip" in
        192.168.*|10.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) echo "$_ip" ;;
        *) echo "127.0.0.1" ;;
    esac
}

#按挂载表逆序兜底卸载（不依赖固定清单，避免漏项）
unmount_leftover_mounts() {
    local _base="$1"
    local _round=0
    [ -d "$_base" ] || return 0
    while [ $_round -lt 5 ]; do
        local _list
        _list=$(awk -v p="$_base" 'index($2, p) == 1 { print length($2), $2 }' /proc/mounts \
            | sort -rn | cut -d' ' -f2-)
        [ -z "$_list" ] && break
        echo "$_list" | while read -r _mp; do
            umount -l "$_mp" 2>/dev/null || umount "$_mp" 2>/dev/null
        done
        _round=$((_round + 1))
    done
    return 0
}

#统计残留挂载数量
leftover_mount_count() {
    awk -v p="$1" 'index($2, p) == 1' /proc/mounts 2>/dev/null | wc -l
}

# 写入/更新 chroot.conf 的 KEY=VALUE（保留其它键）
# 密码并入 chroot.conf 后，不能再像以前那样 `echo > chroot.conf` 整体覆盖
# 用法：conf_set PORT 31415 "$MODPATH/chroot.conf"
conf_set() {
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

# 自动停止运行中的 chroot（重装/升级免手动 stop）
# 策略 C：默认自动停；若存在 $LINUX_DIR/.no_auto_stop 标记则中止，保护长任务
stop_running_chroot() {
    local _mnt="$1" _p _root _pid _killed=0 _i=0
    if [ -f "$LINUX_DIR/.no_auto_stop" ]; then
        ui_print "! 检测到保护开关 $LINUX_DIR/.no_auto_stop"
        ui_print "! 按你的要求不自动停止 chroot，安装中止"
        ui_print "! 请先运行 /data/adb/modules/ChrootLinux/stop-chroot-linux-ubuntu.sh（或在 WebUI 点「停止」）再重装"
        abort "! 安装中止（保护开关生效）"
    fi
    # 遍历 /proc/*/root，杀掉 root 指向 $_mnt 的进程；安装器自身 root 是 /，不会误伤
    for _p in /proc/[0-9]*; do
        _root=$(readlink "$_p/root" 2>/dev/null) || continue
        case "$_root" in
            "$_mnt"|"$_mnt"/*)
                _pid=${_p##*/}
                [ "$_pid" = "$$" ] && continue
                [ "$_pid" = "$PPID" ] && continue
                kill -9 "$_pid" 2>/dev/null && _killed=$((_killed + 1))
                ;;
        esac
    done
    [ "$_killed" != "0" ] && ui_print "- 已停止 $_killed 个 chroot 进程"
    # 等进程退出、释放挂载引用（最多约 3 秒）
    while [ $_i -lt 10 ]; do
        [ "$(leftover_mount_count "$_mnt" | tr -d ' ')" = "0" ] && break
        sleep 0.3 2>/dev/null || sleep 1
        _i=$((_i + 1))
    done
}

# ── 安装策略：升级安装只补缺失，绝不删除已有系统 ──
#
# 铁律：无论这次安装是否需要动到文件，动手前都必须先把 $mnt 下的绑定挂载
# 全部卸载。rm -rf 与 cp 都会「穿透」仍然生效的挂载点，把宿主真实目录
# （/data/data、/system、/sdcard）当成 rootfs 里的普通文件处理——
# 上一次事故正是这样把 rootfs 掏空、并波及宿主数据。
# 只要还有卸不掉的残留挂载，就直接中止，绝不在挂载未清的情况下继续。

#选一个可用的 busybox（后面 cp 需要 -a -n 语义）
_bb=""
for _c in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox; do
    [ -x "$_c" ] && _bb="$_c" && break
done
[ -z "$_bb" ] && _bb=$(command -v busybox 2>/dev/null)
if [ -n "$_bb" ]; then _CP="$_bb cp"; else _CP="cp"; fi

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
    local _l=""
    if [ -r "$mnt/etc/os-release" ]; then
        _l=$(grep '^PRETTY_NAME=' "$mnt/etc/os-release" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"')
    fi
    [ -z "$_l" ] && [ -f "$LINUX_DIR/rootfs-version.txt" ] && _l=$(tr -d '\r\n' < "$LINUX_DIR/rootfs-version.txt" 2>/dev/null)
    series_of "$_l"
}
# 实际装好的 rootfs 展示名（不看 zip，只看系统本身）
actual_rootfs_label() {
    local _f="${1:-$mnt}/etc/os-release" _l=""
    [ -r "$_f" ] && _l=$(grep '^PRETTY_NAME=' "$_f" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"')
    printf '%s' "$_l"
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
    INSTALL_MODE="incremental"

    # 首次安装：没有现有 rootfs（含改名前的旧目录），没有可保留的东西，直接全新部署
    if [ ! -d "$mnt/usr/bin" ] && [ ! -d "$LINUX_DIR/chroot-linux-ubuntu/usr/bin" ]; then
        INSTALL_MODE="incremental"
        ui_print "- 未检测到已有系统，执行全新安装"
        return 0
    fi

    # 跨大版本检测：zip 内置 rootfs 的系列 vs 已装系统系列
    _zs=$(zip_series)
    _ss=$(sys_series)
    if [ -n "$_zs" ] && [ -n "$_ss" ] && [ "$_zs" != "$_ss" ]; then
        _cross=1
        ui_print ""
        ui_print "! 检测到跨大版本：已装 Ubuntu $_ss，本包 Ubuntu $_zs"
        ui_print "! 跨版本的「升级安装」会把两套系统文件混在一起，已禁用该选项"
        ui_print "! 只能选：重装系统（先备份旧系统）/ 仅更新模块"
    fi

    # 无人值守：/data/local/linux/.install-mode
    if [ -f "$LINUX_DIR/.install-mode" ]; then
        _saved=$(tr -d '\r\n' < "$LINUX_DIR/.install-mode" 2>/dev/null)
        case "$_saved" in
            incremental|replace|skip)
                if [ "$_cross" = "1" ] && [ "$_saved" = "incremental" ]; then
                    ui_print "! .install-mode=incremental 与跨版本冲突，已改为 replace"
                    _saved="replace"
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
        ui_print "  1. $(install_mode_label replace)"
        ui_print "  2. $(install_mode_label skip)"
        ui_print "音量下切换，音量上确认；30 秒无操作默认：$(install_mode_label replace)"
        ui_print "> 当前：$(install_mode_label replace)"
        INSTALL_MODE="replace"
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
                        0) INSTALL_MODE="replace" ;;
                        1) INSTALL_MODE="skip" ;;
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
    # 超时/无按键：跨版本默认重装，同版本默认增量
    if [ "$_confirmed" != "1" ]; then
        if [ "$_cross" = "1" ]; then INSTALL_MODE="replace"; else INSTALL_MODE="incremental"; fi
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
    local _log="$LINUX_DIR/.rootfs-bak.log"
    local _line _rc _pid _n=0 _new
    : > "$_log" 2>/dev/null || return 1
    # 用 sh 拉起：安装器解压 zip 不保留执行位（全 644），不能依赖 x 位
    sh "$MODPATH/rootfs-bak.sh" "$@" > "$_log" 2>&1 &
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

choose_install_mode
OLD_MODULE=/data/adb/modules/ChrootLinux
_cl_existing=0

if [ "$INSTALL_MODE" != "skip" ]; then
# ── 旧目录名兼容：chroot-linux-ubuntu → ubuntu ──
OLD_MNT="$LINUX_DIR/chroot-linux-ubuntu"
if [ -d "$OLD_MNT" ]; then
    if [ -d "$mnt" ]; then
        ui_print "! 旧目录与新目录同时存在，请手动确认后删除其一："
        ui_print "    $OLD_MNT"
        ui_print "    $mnt"
        abort "! 安装中止"
    fi
    _old_left=$(leftover_mount_count "$OLD_MNT" | tr -d ' ')
    if [ "$_old_left" != "0" ]; then
        ui_print "- 旧目录 $OLD_MNT 有 $_old_left 个挂载点，自动停止并卸载..."
        stop_running_chroot "$OLD_MNT"
        unmount_leftover_mounts "$OLD_MNT"
        _old_left=$(leftover_mount_count "$OLD_MNT" | tr -d ' ')
    fi
    if [ "$_old_left" != "0" ]; then
        ui_print "! 旧目录 $OLD_MNT 还有 $_old_left 个挂载点卸不掉"
        abort "! 安装中止（请先运行 /data/adb/modules/ChrootLinux/stop-chroot-linux-ubuntu.sh）"
    fi
    if mv "$OLD_MNT" "$mnt" 2>/dev/null; then
        ui_print "- 已把旧目录 chroot-linux-ubuntu 改名为 ubuntu"
    else
        abort "! 旧目录改名失败，请检查权限"
    fi
fi

for _d in "$mnt" "$LINUX_DIR/$rootfs_dir" "$LINUX_DIR/.rootfs_stage"; do
    [ -d "$_d" ] || continue
    _left=$(leftover_mount_count "$_d" | tr -d ' ')
    # 有残留挂载 → 先自动停掉运行中的 chroot 再卸载（方案 C，受 .no_auto_stop 保护）
    if [ "$_left" != "0" ]; then
        stop_running_chroot "$_d"
        unmount_leftover_mounts "$_d"
        _left=$(leftover_mount_count "$_d" | tr -d ' ')
    fi
    if [ "$_left" != "0" ]; then
        ui_print "! $_d 下仍有 $_left 个挂载点卸不掉"
        ui_print "! 挂载未清时做任何文件操作都会破坏宿主数据，安装中止"
        abort "! 安装中止（请先运行 /data/adb/modules/ChrootLinux/stop-chroot-linux-ubuntu.sh）"
    fi
done
ui_print "- 挂载检查通过，无残留"

if [ "$INSTALL_MODE" = "replace" ] && [ -d "$mnt/usr/bin" ]; then
    if ! run_rootfs_bak backup; then
        abort "! 旧 rootfs 备份失败，安装中止"
    fi
    rm -rf "$mnt"
fi

#解压到暂存目录（不直接铺进 $mnt，避免中途失败留下半成品）
ui_print "- 正在解压 rootfs 到暂存目录..."
STAGE_DIR="$LINUX_DIR/.rootfs_stage"
rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR"
if [ -n "$_bb" ]; then
    "$_bb" tar -xf "$MODPATH/$tar_name.tar.gz" -C "$STAGE_DIR"
else
    tar -xf "$MODPATH/$tar_name.tar.gz" -C "$STAGE_DIR"
fi
if [ $? -ne 0 ] || [ ! -d "$STAGE_DIR/$rootfs_dir/usr/bin" ]; then
    rm -rf "$STAGE_DIR"
    ui_print "! rootfs 解压失败或结构异常"
    abort "! 安装中止"
fi
SRC_DIR="$STAGE_DIR/$rootfs_dir"

if [ -d "$mnt/usr/bin" ]; then
    _cl_existing=1
    # ═══ 增量安装 ═══
    # 已存在系统：只补齐缺失的文件，已存在的一律保留。
    # 用户数据、软件配置、apt 装过的包、SSH 密钥全在这里，绝不能覆盖。
    ui_print "- 检测到已有系统，升级安装（只补缺失文件，保留现有内容）"

    # 单遍受控合并。
    # 【注意】不能用 cp -n：busybox 与 toybox 的 no-clobber 都是退化实现，
    # 会把「不存在的文件」也一并跳过，等于什么都没装（已实测验证）。
    # 所以这里逐项判断：目录/链接缺失就补，文件仅在缺失或为 0 字节时补。
    _restored=0
    _kept=0
    while IFS= read -r _rel; do
        [ -z "$_rel" ] && continue
        _rel=${_rel#./}
        _src="$SRC_DIR/$_rel"
        _dst="$mnt/$_rel"
        if [ -L "$_src" ]; then
            # 符号链接（如 /lib -> usr/lib）丢失就补回
            if [ ! -e "$_dst" ] && [ ! -L "$_dst" ]; then
                mkdir -p "$(dirname "$_dst")" 2>/dev/null
                ln -s "$(readlink "$_src")" "$_dst" 2>/dev/null && _restored=$((_restored+1))
            fi
        elif [ -d "$_src" ]; then
            if [ ! -d "$_dst" ]; then
                mkdir -p "$_dst" 2>/dev/null && _restored=$((_restored+1))
            fi
        elif [ -f "$_src" ]; then
            # 已有非空文件 → 保留不动
            if [ -f "$_dst" ] && [ -s "$_dst" ]; then
                _kept=$((_kept+1))
                continue
            fi
            # 缺失，或存在但为 0 字节（上次删除留下的残骸）→ 补回
            mkdir -p "$(dirname "$_dst")" 2>/dev/null
            if $_CP -a "$_src" "$_dst" 2>/dev/null; then
                _restored=$((_restored+1))
            fi
        fi
    done <<EOF
$(cd "$SRC_DIR" 2>/dev/null && find . \( -type f -o -type l -o -type d \) 2>/dev/null)
EOF
    ui_print "- 升级安装完成：补齐 $_restored 项，保留 $_kept 项"

    _ok=0
    for _c in usr/bin/bash usr/bin/apt usr/bin/dpkg usr/sbin/sshd; do
        [ -e "$mnt/$_c" ] && _ok=$((_ok+1))
    done
    ui_print "- 基础组件自检：$_ok/4 就位"
else
    # ═══ 全新安装 ═══
    ui_print "- 未检测到已有系统，执行全新安装..."
    if [ -e "$mnt" ]; then
        # 删除前最后再确认一次：挂载必须已清空
        _left=$(leftover_mount_count "$mnt")
        if [ "$_left" != "0" ]; then
            rm -rf "$STAGE_DIR"
            ui_print "! $mnt 下仍有 $_left 个挂载点，拒绝删除"
            abort "! 安装中止"
        fi
        rm -rf "$mnt"
    fi
    mv "$SRC_DIR" "$mnt"
    if [ ! -d "$mnt/usr/bin" ]; then
        rm -rf "$STAGE_DIR"
        ui_print "! rootfs 部署失败"
        abort "! 安装中止"
    fi
fi

rm -rf "$STAGE_DIR"
rm -f "$MODPATH/$tar_name.tar.gz"

# 部署完成：按实际装好的系统重算展示版本。
# 增量安装时系统仍是旧版本，不能拿 zip 里的标签冒充（会把 24 系统标成 26）。
_actual_label=$(actual_rootfs_label "$mnt")
[ -n "$_actual_label" ] && ROOTFS_LABEL="$_actual_label"

# ── 用户持久区初始化（rootfs 之外，升级不丢）──
# 布局：$LINUX_DIR/{root_home,workspace,usr_local,opt,etc_ssh}
ui_print "- 初始化用户持久区..."
mkdir -p "$LINUX_DIR/root_home" "$LINUX_DIR/workspace" "$LINUX_DIR/usr_local" "$LINUX_DIR/opt" "$LINUX_DIR/etc_ssh" 2>/dev/null

# /root：持久区为空时，把现有 rootfs 的 /root 整体搬过去
if [ -z "$(ls -A "$LINUX_DIR/root_home" 2>/dev/null)" ] && [ -d "$mnt/root" ]; then
    cp -a "$mnt/root/." "$LINUX_DIR/root_home/" 2>/dev/null
    ui_print "- 已把 /root 迁移到持久区"
fi

# /usr/local：持久区为空时复制骨架
if [ -z "$(ls -A "$LINUX_DIR/usr_local" 2>/dev/null)" ] && [ -d "$mnt/usr/local" ]; then
    cp -a "$mnt/usr/local/." "$LINUX_DIR/usr_local/" 2>/dev/null
fi


#入口脚本不再往 /sdcard 拷：KernelSU / APatch 直接用模块卡片的 WebUI 控制，
#Magisk 用户走模块目录里的同名脚本（/data/adb/modules/ChrootLinux/start-*.sh）。
#顺手清掉旧版本留在 sdcard 上的那几个文件（含两套命名）。
#清两套命名：老版本用 $tar_name（start-chroot-linux-ubuntu.sh），新版用 $rootfs_name（start-ubuntu.sh）
rm -f /sdcard/functions.sh \
      /sdcard/start-$rootfs_name.sh /sdcard/stop-$rootfs_name.sh \
      /sdcard/start-$tar_name.sh /sdcard/stop-$tar_name.sh 2>/dev/null

#复制 set.sh 到 rootfs 内部
cp $MODPATH/set.sh $mnt/usr/bin/

#检测busybox
busybox=""
for bb in /data/adb/magisk/busybox /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox; do
    [ -x "$bb" ] && busybox="$bb" && break
done
[ -z "$busybox" ] && busybox=$(command -v busybox 2>/dev/null)
if [ -z "$busybox" ]; then
    ui_print "! 未找到 busybox，跳过 SFTP 预装"
else
    ui_print "- 正在预装 openssh-server (含 SFTP)..."

    #挂载必要的虚拟文件系统
    mkdir -p $mnt/dev $mnt/proc $mnt/sys $mnt/run
    $busybox mountpoint -q $mnt/dev 2>/dev/null || $busybox mount -t tmpfs tmpfs $mnt/dev
    for devnode in "null c 1 3" "zero c 1 5" "random c 1 8" "urandom c 1 9" "tty c 5 0"; do
        set -- $devnode
        [ ! -e "$mnt/dev/$1" ] && mknod "$mnt/dev/$1" $2 $3 $4 2>/dev/null
    done
    chmod 666 $mnt/dev/null $mnt/dev/zero $mnt/dev/random $mnt/dev/urandom $mnt/dev/tty 2>/dev/null
    mkdir -p $mnt/dev/pts
    $busybox mountpoint -q $mnt/dev/pts 2>/dev/null || $busybox mount -t devpts devpts $mnt/dev/pts
    $busybox mountpoint -q $mnt/proc 2>/dev/null || $busybox mount -t proc proc $mnt/proc
    $busybox mountpoint -q $mnt/sys 2>/dev/null || $busybox mount -t sysfs sys $mnt/sys
    $busybox mountpoint -q $mnt/run 2>/dev/null || $busybox mount -t tmpfs tmpfs $mnt/run

    # 安装时也遵循启动脚本的初始化规则，不覆盖用户配置。
    ( MODULE_DIR="$MODPATH"; . "$MODPATH/functions.sh" && prepare_guest_defaults ) || ui_print "! 请检查 hosts、DNS 和 profile.d"

    #安装openssh-server
    # 关键：必须清掉继承自 Android 的 TMPDIR/TEMP —— 它们指向
    # /data/user/0/<pkg>/cache，chroot 内根本不存在，会让 dpkg postinst
    # 里的 mktemp 直接失败，于是 openssh-server 停在 half-configured、
    # /etc/ssh/sshd_config 永远不会生成，SSH 就再也起不来。
    # 同时用 env -i 断掉其他宿主环境变量，只传必要项。
    mkdir -p $mnt/tmp
    chmod 1777 $mnt/tmp 2>/dev/null
    # Ubuntu 26.04.1 rootfs 已在 CI 里预装 openssh-server；
    # 只有老 rootfs 或缺 sshd 时才现场 apt 安装，避免每次安装都强依赖网络。
    if [ ! -x "$mnt/usr/sbin/sshd" ]; then
        $busybox chroot $mnt /usr/bin/env -i \
            PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
            HOME=/root TERM=dumb TMPDIR=/tmp TMP=/tmp TEMP=/tmp \
            DEBIAN_FRONTEND=noninteractive \
            /bin/sh -c "mkdir -p /tmp && chmod 1777 /tmp && apt-get update && apt-get install -y openssh-server && dpkg --configure -a"
    fi

    #postinst 可能因临时原因中断，补一次 configure 兜底
    if [ ! -f "$mnt/etc/ssh/sshd_config" ]; then
        $busybox chroot $mnt /usr/bin/env -i \
            PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
            HOME=/root TERM=dumb TMPDIR=/tmp TMP=/tmp TEMP=/tmp \
            DEBIAN_FRONTEND=noninteractive \
            /bin/sh -c "dpkg --configure -a" 2>/dev/null
    fi

    #检查安装结果，失败则不再继续配置
    if [ ! -x "$mnt/usr/sbin/sshd" ]; then
        ui_print "! openssh-server 安装失败（可能未联网）"
        ui_print "! 启动 chroot 后手动执行 set.sh 即可补齐"
    else
        # 增量安装只恢复模块元数据，不重置系统密码和 SSH 认证策略。
        if [ "$_cl_existing" = 1 ]; then
            if [ -s "$OLD_MODULE/chroot.conf" ] && [ "$OLD_MODULE" != "$MODPATH" ]; then
                cp -p "$OLD_MODULE/chroot.conf" "$MODPATH/chroot.conf" || abort "! 无法保留 SSH 连接配置"
            fi
            CHROOT_PORT=$(MODULE_DIR="$MODPATH"; . "$MODPATH/functions.sh" && chroot_port_ensure) || abort "! 无法获取 SSH 端口"
        else
            #随机 SSH 端口（20000-59999），避开常见服务端口；被占用则重试
            CHROOT_PORT=""
            _try=0
            while [ $_try -lt 8 ]; do
                _raw=$($busybox od -An -N2 -tu2 /dev/urandom 2>/dev/null | $busybox tr -d ' \n')
                case "$_raw" in ''|*[!0-9]*) _raw=$(( $(date +%s) % 40000 )) ;; esac
                CHROOT_PORT=$(( _raw % 40000 + 20000 ))
                $busybox netstat -tln 2>/dev/null | $busybox grep -q ":$CHROOT_PORT " || break
                _try=$((_try + 1))
            done
            [ -z "$CHROOT_PORT" ] && CHROOT_PORT=$(( $(date +%s) % 40000 + 20000 ))
            (umask 077; : > "$MODPATH/chroot.conf") || abort "! 无法创建连接配置"
            conf_set PORT "$CHROOT_PORT" "$MODPATH/chroot.conf"
            conf_set USER root "$MODPATH/chroot.conf"

            #配置sshd
            if [ -f "$mnt/etc/ssh/sshd_config" ]; then
                sed -i "s/^#*Port .*/Port $CHROOT_PORT/" $mnt/etc/ssh/sshd_config
                sed -i 's/^#*PasswordAuthentication .*/PasswordAuthentication yes/' $mnt/etc/ssh/sshd_config
                sed -i 's/^#*PermitRootLogin .*/PermitRootLogin yes/' $mnt/etc/ssh/sshd_config
                # sftp 子系统：Ubuntu 26.04.1 默认已带，缺失时补上，重复时去重（重复定义会让 sshd 拒绝启动）
                # 注意 toybox grep 的 BRE 不支持 \+，必须用 grep -E，否则永远判成「缺失」重复追加
                if grep -qE '^Subsystem[[:space:]]+sftp' $mnt/etc/ssh/sshd_config; then
                    if [ "$(grep -cE '^Subsystem[[:space:]]+sftp' $mnt/etc/ssh/sshd_config)" -gt 1 ]; then
                        awk '/^Subsystem[[:space:]]+sftp/ { if (seen++) next } { print }' \
                            $mnt/etc/ssh/sshd_config > $mnt/etc/ssh/sshd_config.new \
                            && mv $mnt/etc/ssh/sshd_config.new $mnt/etc/ssh/sshd_config
                    fi
                else
                    echo 'Subsystem sftp /usr/lib/openssh/sftp-server' >> $mnt/etc/ssh/sshd_config
                fi
            fi

            #生成随机root密码（不再使用弱密码 root/root）
            ROOT_PW=$($busybox cat /dev/urandom | $busybox tr -dc 'A-Za-z0-9' | $busybox head -c 12)
            [ "${#ROOT_PW}" = 12 ] || abort "! 无法生成随机密码"
            printf 'root:%s\n' "$ROOT_PW" | "$busybox" chroot "$mnt" /usr/bin/env -i \
                PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root TMPDIR=/tmp \
                /usr/sbin/chpasswd || abort "! 无法设置初始密码"

            #密码并入 chroot.conf（PASS=），与 PORT/USER 同一份连接配置
            #chroot.conf 在模块目录内，/data/adb 只有 root 可读；再收紧到 600
            conf_set PASS "$ROOT_PW" "$MODPATH/chroot.conf" || abort "! 无法保存初始密码"
            chmod 600 "$MODPATH/chroot.conf" 2>/dev/null
        fi
        #清理历史位置（独立密码文件 / chroot 内 / sdcard）
        rm -f "$MODPATH/chroot-password.txt" 2>/dev/null
        rm -f "$mnt/root/.chroot-password.txt" 2>/dev/null
        rm -f /sdcard/chroot-root-password.txt 2>/dev/null

        #host key 持久化：持久区已有就直接恢复，重装不再换指纹
        if [ -f "$LINUX_DIR/etc_ssh/ssh_host_ed25519_key" ]; then
            mkdir -p "$mnt/etc/ssh"
            cp -a "$LINUX_DIR/etc_ssh"/ssh_host_* "$mnt/etc/ssh/" 2>/dev/null
            chmod 600 "$mnt/etc/ssh"/ssh_host_*_key 2>/dev/null
            ui_print "- 已恢复持久 SSH host key"
        fi

        #生成host keys
        $busybox chroot $mnt /usr/bin/env -i \
            PATH=/usr/bin:/bin HOME=/root TMPDIR=/tmp \
            /bin/sh -c "ssh-keygen -A" 2>/dev/null

        #首次生成后存入持久区
        if [ ! -f "$LINUX_DIR/etc_ssh/ssh_host_ed25519_key" ] && [ -d "$mnt/etc/ssh" ]; then
            cp -a "$mnt/etc/ssh"/ssh_host_* "$LINUX_DIR/etc_ssh/" 2>/dev/null
            chmod 600 "$LINUX_DIR/etc_ssh"/ssh_host_*_key 2>/dev/null
            ui_print "- SSH host key 已存入持久区"
        fi

        ui_print "- SFTP 预装完成 (端口 $CHROOT_PORT, 用户 root)"
        ui_print "- 请在 WebUI 状态页查看连接信息，原有系统密码不重置"
        ui_print "! 登录后请尽快修改密码，建议改用密钥登录"
    fi

    #卸载（先按清单逐个卸，再用挂载表兜底，确保不残留）
    $busybox umount $mnt/dev/pts 2>/dev/null
    $busybox umount $mnt/dev 2>/dev/null
    $busybox umount $mnt/proc 2>/dev/null
    $busybox umount $mnt/sys 2>/dev/null
    $busybox umount $mnt/run 2>/dev/null
    unmount_leftover_mounts "$mnt"
    _left=$(leftover_mount_count "$mnt")
    if [ "$_left" != "0" ]; then
        ui_print "! 警告：仍有 $_left 个挂载点未卸载"
        ui_print "! 下次重装前请先运行 stop-chroot-linux-ubuntu.sh"
    fi
fi

printf '%s\n' "$ROOTFS_LABEL" > "$LINUX_DIR/rootfs-version.txt" 2>/dev/null
else
    ui_print "- 仅更新模块：不停止、不卸载、不安装系统，只替换模块文件"
    OLD_MODULE=/data/adb/modules/ChrootLinux
    if [ -d "$OLD_MODULE" ] && [ "$OLD_MODULE" != "$MODPATH" ]; then
        [ -f "$OLD_MODULE/chroot.conf" ] && cp -f "$OLD_MODULE/chroot.conf" "$MODPATH/chroot.conf" 2>/dev/null
        # 旧版本把密码放在独立文件：迁移进 chroot.conf 的 PASS=
        if [ -f "$OLD_MODULE/chroot-password.txt" ] && ! grep -q '^PASS=' "$MODPATH/chroot.conf" 2>/dev/null; then
            _old_pw=$(tr -d ' \r\n' < "$OLD_MODULE/chroot-password.txt" 2>/dev/null)
            [ -n "$_old_pw" ] && conf_set PASS "$_old_pw" "$MODPATH/chroot.conf"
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
if [ -f "$OLD_MODULE/keepawake" ]; then touch "$MODPATH/keepawake"; fi
set_perm $MODPATH/set.sh 0 0 0755
if [ "$INSTALL_MODE" != "skip" ] && [ -f "$mnt/usr/bin/set.sh" ]; then
    set_perm $mnt/usr/bin/set.sh 0 0 0755
fi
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
