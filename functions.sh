#!/system/bin/sh
#公共函数库 - 所有脚本共用

# 所有改变实例状态的入口使用同一目录锁；父进程的令牌通过环境变量交给子进程。
# 锁目录记录持有者 PID，异常退出遗留的锁只有在 PID 已消失时才会被回收。
cl_lock() {
    local dir lock pid token
    dir=${LINUX_DIR:-/data/local/linux}
    lock="$dir/.chrootlinux.lock.d"
    [ -x "$busybox" ] && [ -d "$dir" ] && [ ! -L "$dir" ] || return 1
    if [ -n "${CHROOTLINUX_LOCK_TOKEN:-}" ] && [ -f "$lock/token" ] && [ ! -L "$lock/token" ]; then
        [ "$(cat "$lock/token" 2>/dev/null)" = "$CHROOTLINUX_LOCK_TOKEN" ] && return 0
    fi
    if ! mkdir "$lock" 2>/dev/null; then
        pid=$(cat "$lock/pid" 2>/dev/null) || return 1
        case "$pid" in ''|*[!0-9]*) return 1 ;; esac
        [ "$pid" = "$$" ] && return 1
        kill -0 "$pid" 2>/dev/null && return 1
        rm -rf "$lock" 2>/dev/null || return 1
        mkdir "$lock" 2>/dev/null || return 1
    fi
    token="$$-$(date +%s)-$$"
    (umask 077; printf '%s\n' "$$" > "$lock/pid" && printf '%s\n' "$token" > "$lock/token") || { rm -rf "$lock"; return 1; }
    CL_LOCK_OWNED=1
    export CHROOTLINUX_LOCK_TOKEN="$token"
}
cl_unlock() {
    local dir lock
    dir=${LINUX_DIR:-/data/local/linux}
    lock="$dir/.chrootlinux.lock.d"
    [ "${CL_LOCK_OWNED:-0}" = 1 ] || return 0
    [ "$(cat "$lock/token" 2>/dev/null)" = "${CHROOTLINUX_LOCK_TOKEN:-x}" ] && rm -rf "$lock"
    CL_LOCK_OWNED=0
    unset CHROOTLINUX_LOCK_TOKEN
}
cl_busy() (
    dir=${LINUX_DIR:-/data/local/linux}; lock="$dir/.chrootlinux.lock.d"
    [ -d "$lock" ] || return 1
    pid=$(cat "$lock/pid" 2>/dev/null) || return 0
    case "$pid" in ''|*[!0-9]*) return 0 ;; esac
    kill -0 "$pid" 2>/dev/null
)

# 同时检查当前及 Android init 的挂载视图。读不到表、符号链接或路径不规范均拒绝清理。
cl_tree_clear() {
    local tree="$1" tab
    [ -d "$tree" ] && [ ! -L "$tree" ] && [ "$(readlink -f "$tree")" = "$tree" ] || return 1
    for tab in /proc/self/mountinfo /proc/1/mountinfo; do
        awk -v p="$tree" 'NF<10 || $5==p || index($5,p "/")==1 {bad=1;exit} END{exit (bad || !NR)}' "$tab" || return 1
    done
}
cl_root_valid() {
    local base="$1" d
    for d in "$base" "$base/usr" "$base/usr/bin" "$base/etc"; do
        [ -d "$d" ] && [ ! -L "$d" ] || return 1
    done
    [ ! -L "$base/usr/bin/bash" ] && [ -f "$base/usr/bin/bash" ] && [ -s "$base/usr/bin/bash" ] && [ -x "$base/usr/bin/bash" ]
}
cl_remove_tree() {
    local target="$1"
    [ "$LINUX_DIR" = /data/local/linux ] && [ "${target%/*}" = "$LINUX_DIR" ] || return 1
    case "${target##*/}" in
        ubuntu|chroot-linux-ubuntu|.rootfs_stage|.rollback_stage.??????|.ubuntu-old.??????) ;;
        *) return 1 ;;
    esac
    cl_tree_clear "$target" && "$busybox" rm -rf "$target"
}

# 只撤销旧版构建器原样写入的 APT 豁免。其他配置由用户管理。
cl_migrate_apt() {
    local base="$1" f hash d
    for d in "$base" "$base/etc" "$base/etc/apt" "$base/etc/apt/apt.conf.d"; do
        [ ! -L "$d" ] || return 1
    done
    f="$base/etc/apt/apt.conf.d/99chrootlinux-insecure"
    [ ! -L "$f" ] || return 1
    [ -e "$f" ] || return 0
    [ -f "$f" ] || return 1
    hash=$("$busybox" sha256sum "$f") || return 1
    if [ "${hash%% *}" = 1cddecc0706428950f00eb01b3fc5a439cd291a4907e44aec1618192102e8a0e ]; then
        rm -f "$f" || return 1
    else
        echo 'ChrootLinux: APT 配置已被修改，未自动删除，请检查软件源认证策略。' >&2
    fi
    return 0
}

cl_persist_ready() {
    local pair from to src_id dst_id
    for pair in $PERSIST_DIRS; do
        from="$LINUX_DIR/${pair%%:*}"; to="$mnt${pair##*:}"
        [ ! -L "$from" ] && [ ! -L "$to" ] && [ -d "$from" ] && [ -d "$to" ] && _is_mounted "$to" || return 1
        src_id=$("$busybox" stat -c '%d:%i' "$from") || return 1
        dst_id=$("$busybox" stat -c '%d:%i' "$to") || return 1
        [ -n "$src_id" ] && [ "$src_id" = "$dst_id" ] || return 1
    done
}

#日志函数
bllog() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $1"
}

#检测root方式并返回名称
detect_root() {
    if [ -f "/data/adb/magisk" ]; then
        echo "Magisk"
    elif [ -f "/data/adb/ksud" ]; then
        echo "KernelSU"
    elif [ -d "/data/adb/ap" ] || [ -f "/data/adb/ap" ]; then
        echo "APatch"
    else
        echo "unknown"
    fi
}

#检测并设置正确的busybox路径
detect_busybox() {
    if [ -f "/data/adb/magisk/busybox" ]; then
        echo "/data/adb/magisk/busybox"
    elif [ -f "/data/adb/ksu/bin/busybox" ]; then
        echo "/data/adb/ksu/bin/busybox"
    elif [ -f "/data/adb/ap/bin/busybox" ]; then
        ASH_STANDALONE=1
        echo "/data/adb/ap/bin/busybox"
    else
        # 尝试系统 PATH 中的 busybox
        local sys_bb=$(command -v busybox 2>/dev/null)
        if [ -n "$sys_bb" ] && [ -x "$sys_bb" ]; then
            echo "$sys_bb"
        else
            echo ""
        fi
    fi
}

#检查root权限
f_checkforroot() {
    if [ "$(id -u)" -ne 0 ]; then
        bllog "[-] 警告: 当前不是root用户"
    fi
}

#挂载sdcard
mount_sdcard() {
    _is_mounted "$mnt/sdcard" && return 0

    for sdcard in \
        /data/media/0 \
        /storage/emulated/0 \
        /sdcard \
        /storage/emulated/legacy \
        /storage/sdcard0 \
        /mnt/user/0 \
        /mnt/runtime/full/emulated/0
    do
        if [ -d "$sdcard" ]; then
            [ ! -d "$mnt/sdcard" ] && mkdir -p "$mnt/sdcard"
            $busybox mount -o bind "$sdcard" "$mnt/sdcard" && bllog "[+] mounted sdcard from $sdcard" && return 0
        fi
    done

    bllog "[-] 未找到可用的sdcard路径"
    return 1
}

# 通用重试函数（指数退避）
_retry_with_backoff() {
    local desc="$1"
    shift
    local retries=3
    local delay=2
    local i=0
    while [ $i -lt $retries ]; do
        "$@" && return 0
        i=$((i + 1))
        if [ $i -lt $retries ]; then
            bllog "[*] ${desc}失败，${delay}秒后重试 ($i/$retries)..."
            sleep $delay
            delay=$((delay * 2))
        fi
    done
    bllog "[-] ${desc}失败，已重试${retries}次"
    return 1
}

#带重试的sdcard挂载（指数退避）
mount_sdcard_retry() {
    _retry_with_backoff "sdcard挂载" mount_sdcard
}

#挂载外部SD卡
mount_external_sd() {
    _is_mounted "$mnt/external_sd" && return 0

    for external_sd in \
        /storage/extSdCard \
        /storage/sdcard1 \
        /storage/external_sd \
        /external_sd
    do
        if [ -d "$external_sd" ]; then
            [ ! -d "$mnt/external_sd" ] && mkdir -p "$mnt/external_sd"
            $busybox mount -o bind "$external_sd" "$mnt/external_sd" && bllog "[+] mounted external_sd from $external_sd" && return 0
        fi
    done

    bllog "[-] 未找到可用的外部SD卡"
    return 1
}

#挂载USB磁盘
mount_usbdisk() {
    _is_mounted "$mnt/mnt/usbdisk" && return 0

    for usbdisk in /storage/usb*; do
        if [ -d "$usbdisk" ]; then
            [ ! -d "$mnt/mnt/usbdisk" ] && mkdir -p "$mnt/mnt/usbdisk"
            $busybox mount -o bind "$usbdisk" "$mnt/mnt/usbdisk" && bllog "[+] mounted usbdisk from $usbdisk" && return 0
        fi
    done

    bllog "[-] 未找到USB磁盘"
    return 1
}

#挂载外部存储
mount_external_storage() {
    external_sd_mounted=false
    usbdisk_mounted=false
    mount_external_sd && external_sd_mounted=true
    mount_usbdisk && usbdisk_mounted=true

    for storage in /storage/*-*; do
        $external_sd_mounted && $usbdisk_mounted && return
        if [ -d "$storage" ]; then
            if ! $external_sd_mounted; then
                $busybox mount -o bind "$storage" "$mnt/external_sd" && external_sd_mounted=true
            elif ! $usbdisk_mounted; then
                $busybox mount -o bind "$storage" "$mnt/usbdisk" && usbdisk_mounted=true
            fi
        fi
    done
}

#挂载/storage/emulated/0到chroot
mount_emulated_storage() {
    _is_mounted "$mnt/storage/emulated/0" && return 0
    mkdir -p $mnt/storage/emulated/0
    if [ -d "/data/media/0" ]; then
        $busybox mount -o bind /data/media/0 $mnt/storage/emulated/0 && bllog "[+] mounted /data/media/0 as /storage/emulated/0" && return 0
    fi
    if [ -d "/storage/emulated/0" ]; then
        $busybox mount -o bind /storage/emulated/0 $mnt/storage/emulated/0 && bllog "[+] mounted /storage/emulated/0" && return 0
    fi
    bllog "[-] 未找到可用的emulated存储"
    return 1
}

#带重试的emulated storage挂载（指数退避）
mount_emulated_storage_retry() {
    _retry_with_backoff "emulated storage挂载" mount_emulated_storage
}

# 保留用户配置；仅初始化缺失或空的普通文件，不跟随符号链接。
init_guest_file() {
    local dst="$1" tmp
    [ ! -L "$dst" ] || return 0
    if [ -e "$dst" ]; then
        [ -f "$dst" ] && [ ! -s "$dst" ] || return 0
    fi
    tmp=$("$busybox" mktemp "$dst.cl.XXXXXX") || return 1
    if cat > "$tmp" && chmod 0644 "$tmp" && [ ! -L "$dst" ] && [ ! -s "$dst" ] && mv -f "$tmp" "$dst"; then
        return 0
    fi
    rm -f "$tmp"
    return 1
}

setup_dns() {
    init_guest_file "$mnt/etc/resolv.conf" <<'DNS'
nameserver 223.5.5.5
nameserver 119.29.29.29
nameserver 1.1.1.1
options no-aaaa
DNS
}

prepare_guest_defaults() {
    [ -d "$mnt/etc" ] && [ ! -L "$mnt/etc" ] || return 1
    setup_dns || return 1
    init_guest_file "$mnt/etc/hosts" <<'HOSTS' || return 1
127.0.0.1 localhost
::1 localhost ip6-localhost ip6-loopback
HOSTS
    [ ! -L "$mnt/etc/profile.d" ] || return 1
    mkdir -p "$mnt/etc/profile.d" || return 1
    init_guest_file "$mnt/etc/profile.d/zz-chroot-android.sh" < "$MODULE_DIR/android-profile.sh"
}

#设置中文语言环境
setup_locale() {
    if [ -f "$mnt/etc/locale.gen" ]; then
        if grep -q "^zh_CN.UTF-8" $mnt/etc/locale.gen 2>/dev/null; then
            bllog "[*] zh_CN.UTF-8 已在 locale.gen 中启用"
        elif grep -q "# *zh_CN.UTF-8" $mnt/etc/locale.gen 2>/dev/null; then
            sed -i 's/^# *zh_CN.UTF-8.*/zh_CN.UTF-8 UTF-8/' $mnt/etc/locale.gen
            bllog "[*] 已取消注释 zh_CN.UTF-8"
        else
            echo "zh_CN.UTF-8 UTF-8" >> $mnt/etc/locale.gen
            bllog "[*] 已添加 zh_CN.UTF-8 到 locale.gen"
        fi
        $busybox chroot $mnt /usr/sbin/locale-gen 2>/dev/null
    elif [ -f "$mnt/usr/sbin/locale-gen" ]; then
        $busybox chroot $mnt /usr/sbin/locale-gen zh_CN.UTF-8 2>/dev/null
    else
        bllog "[-] 跳过locale配置: locale-gen不存在"
        return 1
    fi

    # 写入locale配置
    cat > $mnt/etc/default/locale << 'LOCALE_EOF'
LANG="zh_CN.UTF-8"
LANGUAGE="zh_CN:zh"
LC_ALL="zh_CN.UTF-8"
LOCALE_EOF
    bllog "[+] 中文语言环境已配置"
}

#设置时区
setup_timezone() {
    if [ -f "$mnt/usr/share/zoneinfo/Asia/Shanghai" ]; then
        $busybox ln -sf /usr/share/zoneinfo/Asia/Shanghai $mnt/etc/localtime
        echo "Asia/Shanghai" > $mnt/etc/timezone 2>/dev/null
        bllog "[+] 时区已设置为 Asia/Shanghai"
    else
        bllog "[-] 跳过时区设置: 时区文件不存在"
    fi
}

# 获取设备 IP（仅 Wi-Fi / 有线，移动数据一律回退 127.0.0.1）
# 刻意不查移动数据接口（rmnet/ccmni/pdp）也不查默认路由源地址：
# 运营商内网地址（10.x）对端根本连不进来，显示出来只会误导用户。
get_device_ip() {
    local ip="" _dev
    for _dev in wlan0 eth0 wlan1; do
        ip=$($busybox ip addr show "$_dev" 2>/dev/null | grep 'inet ' | awk '{print $2}' | cut -d/ -f1 | head -1)
        [ -n "$ip" ] && break
    done
    # 只认私网地址；移动网络 / 未连接时统一显示 127.0.0.1
    case "$ip" in
        192.168.*|10.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) echo "$ip" ;;
        *) echo "127.0.0.1" ;;
    esac
}

# 读取模块配置项（chroot.conf），缺省值兜底
# 用法：chroot_conf_get PORT   （第二参数为可选缺省值）
chroot_conf_get() {
    local _key="$1" _def="$2" _val="" _mp
    _mp="${MODULE_DIR:-$MODPATH}/chroot.conf"
    if [ -f "$_mp" ]; then
        _val=$(grep "^${_key}=" "$_mp" 2>/dev/null | head -1 | cut -d= -f2-)
    fi
    if [ -n "$_val" ]; then echo "$_val"; else echo "$_def"; fi
}

# 写入/更新 chroot.conf 的 KEY=VALUE（保留其它键）
# 用法：chroot_conf_set PORT 31415
chroot_conf_set() {
    local _key="$1" _val="$2" _mp _tmp
    _mp="${MODULE_DIR:-$MODPATH}/chroot.conf"
    mkdir -p "$(dirname "$_mp")" 2>/dev/null
    [ ! -L "$_mp" ] || return 1
    (umask 077; touch "$_mp") || return 1
    _tmp=$("$busybox" mktemp "$_mp.tmp.XXXXXX") || return 1
    awk -v k="$_key" -v v="$_val" '
        index($0, k "=") == 1 { print k "=" v; done = 1; next }
        { print }
        END { if (!done) print k "=" v }
    ' "$_mp" > "$_tmp" 2>/dev/null && mv "$_tmp" "$_mp"
    local _status=$?
    rm -f "$_tmp" 2>/dev/null
    return "$_status"
}

# 取 SSH 端口；chroot.conf 缺失时现场随机生成并写回（不设固定兜底端口）
chroot_port_ensure() {
    local _p="" _raw="" _try=0
    _p=$(chroot_conf_get PORT)
    if [ -n "$_p" ]; then valid_ssh_port "$_p" || return 1; echo "$_p"; return 0; fi
    while [ $_try -lt 8 ]; do
        _raw=$($busybox od -An -N2 -tu2 /dev/urandom 2>/dev/null | $busybox tr -d ' \n')
        case "$_raw" in ''|*[!0-9]*) _raw=$(( $(date +%s) % 40000 )) ;; esac
        _p=$(( _raw % 40000 + 20000 ))
        $busybox netstat -tln 2>/dev/null | $busybox grep -q ":$_p " || break
        _try=$((_try + 1))
    done
    [ -n "$_p" ] || _p=$(( $(date +%s) % 40000 + 20000 ))
    chroot_conf_set PORT "$_p" || return 1
    echo "$_p"
}

update_module_desc() {
    local _port="$1" _ip="$2" _mp _tag _os _tmp _desc
    _mp="${MODULE_DIR:-$MODPATH}/module.prop"
    [ -f "$_mp" ] && [ ! -L "$_mp" ] || return 1
    [ -n "$_ip" ] || _ip=$(get_device_ip)
    if ssh_local_only; then
        _ip=127.0.0.1 _tag=仅本机
    elif [ "$_ip" = 127.0.0.1 ]; then _tag=本机地址; else _tag=局域网; fi
    _os=$(head -n 1 /data/local/linux/rootfs-version.txt 2>/dev/null)
    [ -n "$_os" ] || _os=$(head -n 1 "$MODULE_DIR/rootfs-version.txt" 2>/dev/null)
    _desc="description=SSH $_ip:$_port ($_tag) · ${_os:-Ubuntu} · 账号管理见 WebUI"
    grep -Fxq "$_desc" "$_mp" && return 0
    _tmp=$("$busybox" mktemp "$_mp.tmp.XXXXXX") || return 1
    if sed '/^description=/d' "$_mp" > "$_tmp" && printf '%s\n' "$_desc" >> "$_tmp" && chmod 0644 "$_tmp" && mv -f "$_tmp" "$_mp"; then return 0; fi
    rm -f "$_tmp"
    return 1
}

#==================== /data 挂载策略 ===================
# 只读：应用安装目录 + 应用私有数据目录（可查看结构，不可修改宿主数据）
RO_DATA_DIRS="app app-lib app-private app-asec app-ephemeral app-staging app-metadata data user user_de"
# 读写：仅文件交换与调试用途
RW_DATA_DIRS="media local/tmp"
# 其余 /data 子目录（adb system misc vendor ss nfc application local/crypto 等）一律不挂载

# 判断某个路径是否已经是挂载点
# 关键：不能用 busybox mountpoint -q —— 它对 bind 挂载会误判为“未挂载”
# （bind 到同一文件系统时 st_dev 相同，busybox 只比较 st_dev）。
# 误判的后果很严重：重复运行会层叠挂载，_is_mount_ro 看到下层仍是 rw
# 就判失败，umount 又只卸掉一层，最终表现为“全部只读挂载失败”。
# 直接查 /proc/mounts 最可靠，且 busybox/toybox 行为一致。
_is_mounted() {
    awk -v t="$1" '$2 == t { found = 1; exit } END { exit found ? 0 : 1 }' \
        /proc/mounts 2>/dev/null
}

# 从 sysfs 的 dev 文件创建字符设备节点
# GPU/DRM/dma_heap 的 major 号由内核动态分配（本机 kgsl=471、dri=226、dma_heap=248），
# 写死会在别的机型或内核版本上失效，必须从 /sys/class/*/dev 读。
add_dev_from_sysfs() {
    local _src="$1" _dst="$2" _maj _min
    [ -e "$_src/dev" ] || return 0
    set -- $(tr ':' ' ' < "$_src/dev")
    _maj=$1; _min=$2
    mkdir -p "$(dirname "$_dst")" 2>/dev/null
    if [ ! -e "$_dst" ]; then
        mknod "$_dst" c "$_maj" "$_min" 2>/dev/null || { bllog "[-] mknod $_dst 失败"; return 0; }
    fi
    chmod 666 "$_dst" 2>/dev/null
    bllog "[+] created $_dst ($_maj:$_min)"
}

# GPU / 图形 / dma-buf 设备节点
# kgsl-3d0  : Adreno 3D 核心（Mesa freedreno kgsl 后端、Vulkan turnip 用）
# dri/card0 : DRM 显示控制器（kmscube/直接 scanout 用，会与 SurfaceFlinger 抢显示）
# dri/renderD128 : DRM render node（EGL/GBM 无窗口渲染用）
# dma_heap  : dma-buf 堆（图形/视频硬解/相机共享缓冲区用）
create_chroot_gpu() {
    local _h _name
    add_dev_from_sysfs /sys/class/kgsl/kgsl-3d0  "$mnt/dev/kgsl-3d0"
    add_dev_from_sysfs /sys/class/drm/card0      "$mnt/dev/dri/card0"
    add_dev_from_sysfs /sys/class/drm/renderD128 "$mnt/dev/dri/renderD128"
    [ -d /sys/class/dma_heap ] || return 0
    mkdir -p "$mnt/dev/dma_heap" 2>/dev/null
    for _h in /sys/class/dma_heap/*/dev; do
        [ -e "$_h" ] || continue
        _name=$(basename "$(dirname "$_h")")
        add_dev_from_sysfs "/sys/class/dma_heap/$_name" "$mnt/dev/dma_heap/$_name"
    done
}

# 卸载某路径下的全部残留挂载（按挂载表深度逆序，不依赖固定清单）
unmount_leftover_mounts() {
    local _base="$1" _round=0 _list
    [ -d "$_base" ] || return 0
    while [ $_round -lt 3 ]; do
        _list=$(awk -v p="$_base" 'index($2, p "/") == 1 { print length($2), $2 }' /proc/mounts \
            | sort -rn | cut -d' ' -f2-)
        [ -z "$_list" ] && break
        echo "$_list" | while IFS= read -r _mp; do
            [ "$(readlink -f "$_mp")" = "$_mp" ] || return 1
            "$busybox" umount "$_mp" || return 1
        done
        _round=$((_round + 1))
    done
}

# 统计某路径下的挂载点数量
leftover_mount_count() {
    local count
    count=$(awk -v p="$1" 'NF<4 {bad=1;exit} $2==p || index($2,p "/")==1 {n++} END{if (!NR || bad) exit 1; print n+0}' /proc/self/mounts) || { echo unknown; return 1; }
    printf '%s\n' "$count"
}

#判断某挂载点在 /proc/mounts 中是否已处于只读
#存在多个同名条目时，只要有任何一个是 rw 就判定为不可信
_is_mount_ro() {
    awk -v t="$1" '
        $2 == t {
            n = split($4, o, ","); r_is = 0; w_is = 0
            for (i = 1; i <= n; i++) { if (o[i] == "ro") r_is = 1; if (o[i] == "rw") w_is = 1 }
            if (r_is && !w_is) r++; else w++
        }
        END { exit (r > 0 && w == 0) ? 0 : 1 }
    ' /proc/mounts 2>/dev/null
}

# 卸载某路径上的全部挂载层（含层叠 bind 残留），直到该路径不再是挂载点
_unmount_all_layers() {
    local target="$1" i=0
    while _is_mounted "$target" && [ $i -lt 8 ]; do
        $busybox umount "$target" 2>/dev/null || $busybox umount -l "$target" 2>/dev/null || break
        i=$((i + 1))
    done
}

#挂载 /data 下的白名单目录
mount_data_dirs() {
    local mode src dst ok sub

    # 只读组
    for sub in $RO_DATA_DIRS; do
        src="/data/$sub"
        dst="$mnt/data/$sub"
        [ -d "$src" ] || continue
        mkdir -p "$dst" 2>/dev/null

        # 已经正确处于只读状态则跳过；否则先清掉全部残留层再重挂，
        # 避免层叠 bind 让下层 rw 掩盖住上层 ro
        if _is_mounted "$dst"; then
            if _is_mount_ro "$dst"; then
                bllog "[*] /data/$sub 已是只读挂载，跳过"
                continue
            fi
            _unmount_all_layers "$dst"
        fi

        ok=0
        # 只读 bind 挂载。注意两个实测到的坑：
        #   1) busybox mount -o bind,ro 会返回 0 但实际仍是 rw（ro 被静默丢弃）
        #   2) busybox mount -o remount,bind,ro 在部分版本上直接段错误(139)
        # 因此一律走两步法，且每种写法都失败后才放弃：
        #   a) 先 bind，再用 "-o remount,ro,bind"（实测可用）
        #   b) 退路 "-o remount,bind,ro"
        #   c) 再退路 "-r -o remount"（部分内核接受）
        if $busybox mount -o bind "$src" "$dst" 2>/dev/null; then
            $busybox mount -o remount,ro,bind "$dst" 2>/dev/null \
                || $busybox mount -o remount,bind,ro "$dst" 2>/dev/null \
                || $busybox mount -r -o remount "$dst" 2>/dev/null
            _is_mount_ro "$dst" && ok=1
        fi

        # 关键：无法确认只读时直接卸掉，绝不让应用目录以可写状态暴露
        if [ "$ok" -eq 1 ]; then
            bllog "[+] mounted /data/$sub (ro)"
        else
            _unmount_all_layers "$dst"
            rmdir "$dst" 2>/dev/null
            bllog "[-] /data/$sub 无法只读挂载，已跳过"
        fi
    done

    # 读写组
    for sub in $RW_DATA_DIRS; do
        src="/data/$sub"
        dst="$mnt/data/$sub"
        [ -d "$src" ] || continue
        mkdir -p "$dst" 2>/dev/null
        _is_mounted "$dst" && continue
        $busybox mount -o bind "$src" "$dst" 2>/dev/null && bllog "[+] mounted /data/$sub (rw)"
    done

    bllog "[+] /data 子目录挂载完成"
}

#卸载 $mnt/data 下的所有挂载（从最深层开始，不依赖固定清单）
unmount_data_dirs() {
    local target
    for target in $(awk -v m="$mnt/data" '$2 == m || index($2, m "/") == 1 { print length($2), $2 }' /proc/mounts 2>/dev/null \
        | sort -rn | cut -d' ' -f2-); do
        $busybox umount "$target" 2>/dev/null || $busybox umount -l "$target" 2>/dev/null
        bllog "[*] unmounted ${target#$mnt}"
    done
    $busybox umount "$mnt/data" 2>/dev/null && bllog "[*] unmounted /data"
}

# ---------------------------------------------------------------
# Android 桥接挂载：让 chroot 内可直接使用 am/pm/cmd/settings/
# dumpsys/input/screencap/logcat 等 Android 指令
# chroot 的 /dev 是独立 tmpfs，必须把 Android 侧的关键节点单独挂进来
# ---------------------------------------------------------------
mount_android_bridge() {
    # 1) binderfs（binder/hwbinder/vndbinder，cmd/pm/am 全靠它）
    mkdir -p $mnt/dev/binderfs $mnt/dev/__properties__ $mnt/dev/log $mnt/dev/socket 2>/dev/null
    if [ -d /dev/binderfs ] && ! _is_mounted "$mnt/dev/binderfs"; then
        if $busybox mount -o bind /dev/binderfs $mnt/dev/binderfs 2>/dev/null; then
            bllog "[+] mounted /dev/binderfs"
        else
            bllog "[-] /dev/binderfs 挂载失败"
        fi
    fi
    ln -sf /dev/binderfs/binder    $mnt/dev/binder    2>/dev/null
    ln -sf /dev/binderfs/hwbinder  $mnt/dev/hwbinder  2>/dev/null
    ln -sf /dev/binderfs/vndbinder $mnt/dev/vndbinder 2>/dev/null

    # 2) 属性区（getprop/setprop 依赖）
    if [ -d /dev/__properties__ ] && ! _is_mounted "$mnt/dev/__properties__"; then
        if $busybox mount -o bind /dev/__properties__ $mnt/dev/__properties__ 2>/dev/null; then
            bllog "[+] mounted /dev/__properties__"
        else
            bllog "[-] /dev/__properties__ 挂载失败"
        fi
    fi

    # 3) logd / socket（logcat 与部分系统服务通信依赖）
    for _d in log socket; do
        [ -d "/dev/$_d" ] || continue
        if ! _is_mounted "$mnt/dev/$_d"; then
            $busybox mount -o bind "/dev/$_d" "$mnt/dev/$_d" 2>/dev/null \
                && bllog "[+] mounted /dev/$_d"
        fi
    done
}

# ---------------------------------------------------------------
# 厂商私有分区：system_ext/product/my_* 等
# screencap、app_process 等 Android 二进制依赖这些分区里的 .so
# 全部只读挂载，避免 chroot 内误写系统分区
# ---------------------------------------------------------------
VENDOR_PARTITIONS="/system_ext /product /my_product /my_stock /my_heytap /system_dlkm /vendor_dlkm /odm_dlkm"

mount_vendor_partitions() {
    local _p _dst
    for _p in $VENDOR_PARTITIONS; do
        [ -d "$_p" ] || continue
        [ -n "$(ls -A "$_p" 2>/dev/null)" ] || continue
        _dst="$mnt$_p"
        mkdir -p "$_dst" 2>/dev/null

        if _is_mounted "$_dst"; then
            _is_mount_ro "$_dst" && continue
            _unmount_all_layers "$_dst"
        fi

        if $busybox mount -o bind "$_p" "$_dst" 2>/dev/null; then
            # 只读化：busybox 的 -o bind,ro 会静默失效，沿用两步法
            $busybox mount -o remount,ro,bind "$_dst" 2>/dev/null \
                || $busybox mount -o remount,bind,ro "$_dst" 2>/dev/null \
                || $busybox mount -r -o remount "$_dst" 2>/dev/null
            if _is_mount_ro "$_dst"; then
                bllog "[+] mounted $_p (ro)"
            else
                bllog "[!] $_p 已挂载但未能设为只读"
            fi
        fi
    done
}

# ---------------------------------------------------------------
# 用户持久区：宿主目录 bind 进 chroot，升级 rootfs 不丢数据
# 布局：$LINUX_DIR/{root_home,workspace,usr_local,opt}
#   root_home → /root        HOME（.ssh、.bashrc、脚本）
#   workspace → /workspace   项目/文档
#   usr_local → /usr/local   自己编译/pip/npm 装的工具
#   opt       → /opt         第三方软件
# ---------------------------------------------------------------
PERSIST_DIRS="root_home:/root workspace:/workspace usr_local:/usr/local opt:/opt"

mount_persist_dirs() {
    local _pair _src _dst
    mkdir -p "$LINUX_DIR/root_home" "$LINUX_DIR/workspace" "$LINUX_DIR/usr_local" "$LINUX_DIR/opt" 2>/dev/null
    for _pair in $PERSIST_DIRS; do
        _src="$LINUX_DIR/${_pair%%:*}"
        _dst="$mnt${_pair##*:}"
        [ ! -L "$_src" ] && [ ! -L "$_dst" ] || return 1
        [ -d "$_src" ] || continue
        mkdir -p "$_dst" 2>/dev/null
        if _is_mounted "$_dst"; then
            bllog "[*] ${_pair##*:} 已挂载，跳过"
            continue
        fi
        if $busybox mount -o bind "$_src" "$_dst" 2>/dev/null; then
            bllog "[+] mounted ${_pair##*:} (persist)"
        else
            bllog "[-] ${_pair##*:} 持久区挂载失败"
        fi
    done
}

#主挂载函数
mount_linux_chroot() {
    sdkVer="$(getprop ro.system.build.version.sdk)"

    mkdir -p $mnt/dev $mnt/proc $mnt/sys $mnt/system $mnt/sdcard $mnt/external_sd $mnt/data

    if [ $sdkVer -ge 29 ]; then
        mkdir -p $mnt/apex
        (cd /apex && for f in *; do
            mkdir -p "$mnt/apex/$f"
        done) 2>/dev/null
    fi

    mkdir -p $mnt/data $mnt/vendor $mnt/odm $mnt/linkerconfig $mnt/storage/emulated/0

    # 检查root
    f_checkforroot

    # /dev - 使用tmpfs替代bind mount，避免chroot内/dev/null权限问题
    if ! _is_mounted "$mnt/dev"; then
        $busybox mount -t tmpfs tmpfs $mnt/dev && bllog "[+] mounted /dev (tmpfs)"
    fi

    # 创建chroot所需的设备节点
    for devnode in "null c 1 3" "zero c 1 5" "random c 1 8" "urandom c 1 9" "tty c 5 0" "console c 5 1" "ptmx c 5 2"; do
        set -- $devnode
        devname=$1; devtype=$2; devmajor=$3; devminor=$4
        if [ ! -e "$mnt/dev/$devname" ]; then
            mknod "$mnt/dev/$devname" $devtype $devmajor $devminor 2>/dev/null
            if [ $? -eq 0 ]; then
                bllog "[+] created /dev/$devname"
            else
                bllog "[-] failed to create /dev/$devname"
            fi
        fi
    done
    chmod 666 $mnt/dev/null $mnt/dev/zero $mnt/dev/random $mnt/dev/urandom $mnt/dev/tty $mnt/dev/ptmx 2>/dev/null
    chmod 600 $mnt/dev/console 2>/dev/null

    # 验证/dev/null可写
    if [ ! -w "$mnt/dev/null" ] 2>/dev/null; then
        bllog "[-] /dev/null 不可写，尝试修复..."
        rm -f $mnt/dev/null 2>/dev/null
        mknod $mnt/dev/null c 1 3 2>/dev/null
        chmod 666 $mnt/dev/null 2>/dev/null
    fi

    # 如果需要访问宿主机设备，创建特定设备节点
    [ -e "/dev/net/tun" ] && [ ! -e "$mnt/dev/net/tun" ] && mkdir -p $mnt/dev/net && mknod $mnt/dev/net/tun c 10 200 2>/dev/null

    # GPU / 图形 / dma-buf 节点（Mesa freedreno kgsl 后端、Vulkan、视频硬解用）
    create_chroot_gpu

    # /dev/pts
    if ! _is_mounted "$mnt/dev/pts"; then
        mkdir -p $mnt/dev/pts
        $busybox mount -t devpts devpts $mnt/dev/pts && bllog "[+] mounted /dev/pts"
    fi

    # /dev/shm
    if ! _is_mounted "$mnt/dev/shm"; then
        mkdir -p $mnt/dev/shm
        $busybox mount -t tmpfs tmpfs $mnt/dev/shm && bllog "[+] mounted /dev/shm"
    fi

    # Android 桥接（binder / 属性区 / logd / socket）
    mount_android_bridge

    # /proc
    if ! _is_mounted "$mnt/proc"; then
        $busybox mount -t proc proc $mnt/proc && bllog "[+] mounted /proc"
    fi

    # /sys
    if ! _is_mounted "$mnt/sys"; then
        $busybox mount -t sysfs sys $mnt/sys && bllog "[+] mounted /sys"
    fi

    # chroot 内 /dev/fd、/dev/stdin|stdout|stderr
    # /dev 是 tmpfs，重启后重建，必须挂载完 /proc 再补软链（目标 /proc/self/fd 依赖 /proc）
    # 用途：bash 进程替换 <(...)、Ghidra 的 launch.sh 等都依赖 /dev/fd
    create_chroot_fd

    # /run (tmpfs, sshd需要)
    if ! _is_mounted "$mnt/run"; then
        $busybox mount -t tmpfs tmpfs $mnt/run && bllog "[+] mounted /run"
        mkdir -p $mnt/run/sshd 2>/dev/null
    fi

    # APEX
    if [ $sdkVer -ge 29 ]; then
        if ! grep -q "$mnt/apex" /proc/mounts 2>/dev/null; then
            (cd /apex && for f in *; do
                $busybox mount --rbind "/apex/$f" "$mnt/apex/$f" && bllog "[+] mounted /apex/$f"
            done)
        fi
    fi

    # /data - 应用目录只读、文件交换目录可写，其余不挂
    mkdir -p $mnt/data 2>/dev/null
    if ! _is_mounted "$mnt/data"; then
        mount_data_dirs
    fi

    # linkerconfig
    if ! _is_mounted "$mnt/linkerconfig"; then
        $busybox mount -o bind /linkerconfig $mnt/linkerconfig && bllog "[+] mounted /linkerconfig"
    fi

    # /system
    if ! _is_mounted "$mnt/system"; then
        $busybox mount -r -o bind /system $mnt/system && bllog "[+] mounted /system"
    fi

    # /vendor - 挂载根目录/vendor
    if ! _is_mounted "$mnt/vendor"; then
        if [ -d "/vendor" ] && [ "$(ls -A /vendor 2>/dev/null)" ]; then
            $busybox mount -r -o bind /vendor $mnt/vendor && bllog "[+] mounted /vendor"
        else
            bllog "[-] /vendor 未找到或为空，跳过vendor挂载"
        fi
    fi

    # /odm - 挂载根目录/odm
    if ! _is_mounted "$mnt/odm"; then
        if [ -d "/odm" ] && [ "$(ls -A /odm 2>/dev/null)" ]; then
            $busybox mount -r -o bind /odm $mnt/odm && bllog "[+] mounted /odm"
        else
            bllog "[-] /odm 未找到或为空，跳过odm挂载"
        fi
    fi

    # 厂商私有分区（system_ext/product/my_* 等，供 screencap/app_process 用）
    mount_vendor_partitions

    # 用户持久区（rootfs 之外，升级不丢）
    mount_persist_dirs || return 1

    # /lib/modules
    if [ -d "/system/lib/modules" ]; then
        mkdir -p $mnt/lib/modules
        if ! _is_mounted "$mnt/lib/modules"; then
            $busybox mount -r -o bind /system/lib/modules $mnt/lib/modules && bllog "[+] mounted /lib/modules"
        fi
    fi

    # sdcard
    mount_sdcard_retry
    mount_external_sd

    # /storage/emulated/0
    mount_emulated_storage_retry

    bllog "[+] 所有挂载完成"
}

#卸载所有挂载
unmount_linux_chroot() {
    sdkVer="$(getprop ro.system.build.version.sdk)"

    $busybox umount $mnt/storage/emulated/0 2>/dev/null && echo "unmounted storage/emulated/0"
    # /dev 下的子挂载必须先卸，否则 /dev 本身会 busy
    for d in binderfs __properties__ log socket pts shm null zero full random urandom tty ptmx console; do
        _is_mounted "$mnt/dev/$d" && $busybox umount "$mnt/dev/$d" 2>/dev/null && echo "unmounted dev/$d"
    done
    $busybox umount $mnt/dev 2>/dev/null && echo "unmounted dev"
    $busybox umount $mnt/proc 2>/dev/null && echo "unmounted proc"
    $busybox umount $mnt/sys 2>/dev/null && echo "unmounted sys"
    $busybox umount $mnt/run 2>/dev/null && echo "unmounted run"
    $busybox umount $mnt/system 2>/dev/null && echo "unmounted system"
    # /vendor 与 /odm 也必须卸载，否则反复启动会累积挂载
    $busybox umount $mnt/vendor 2>/dev/null && echo "unmounted vendor"
    $busybox umount $mnt/odm 2>/dev/null && echo "unmounted odm"
    # 厂商私有分区（只读 bind）
    for _p in $VENDOR_PARTITIONS; do
        _is_mounted "$mnt$_p" && $busybox umount "$mnt$_p" 2>/dev/null && echo "unmounted $_p"
    done
    $busybox umount $mnt/lib/modules 2>/dev/null && echo "unmounted lib/modules"
    $busybox umount $mnt/sdcard 2>/dev/null && echo "unmounted sdcard"
    $busybox umount $mnt/external_sd 2>/dev/null && echo "unmounted external_sd"
    # 用户持久区（反序卸载，busy 时退化为 lazy）
    for _pp in /opt /workspace /root /usr/local; do
        if _is_mounted "$mnt$_pp"; then
            $busybox umount "$mnt$_pp" 2>/dev/null || $busybox umount -l "$mnt$_pp" 2>/dev/null
            echo "unmounted $_pp (persist)"
        fi
    done

    # 卸载/data子目录（含只读bind，按实际挂载表深度逆序卸载）
    unmount_data_dirs
    $busybox umount $mnt/linkerconfig 2>/dev/null && echo "unmounted linkerconfig"

    if [ $sdkVer -ge 29 ]; then
        # apex 是 rbind，可能带子挂载，按深度逆序卸
        for t in $(grep -F "$mnt/apex" /proc/mounts 2>/dev/null | awk '{print $2}' \
            | awk '{print length($0), $0}' | sort -rn | cut -d' ' -f2-); do
            $busybox umount "$t" 2>/dev/null && echo "unmounted ${t#$mnt}"
        done
    fi
}

# 仅停止本 rootfs 内的进程。再次发信号前复查 root，先给服务退出时间。
kill_chroot_pids() {
    local path pid left="" n next
    case "$mnt" in /data/local/linux/ubuntu|/data/local/linux/chroot-linux-ubuntu) ;; *) return 1 ;; esac
    for path in /proc/[0-9]*; do
        pid=${path##*/}
        [ "$pid" != 1 ] && [ "$pid" != "$$" ] || continue
        [ "$(readlink "$path/root" 2>/dev/null)" = "$mnt" ] || continue
        kill -TERM "$pid" 2>/dev/null && left="$left $pid"
    done
    for n in 1 2 3 4 5; do
        [ -n "$left" ] || break
        sleep 1; next=""
        for pid in $left; do
            if [ "$(readlink "/proc/$pid/root" 2>/dev/null)" = "$mnt" ]; then next="$next $pid"; fi
        done
        left="$next"
    done
    for pid in $left; do
        [ "$(readlink "/proc/$pid/root" 2>/dev/null)" = "$mnt" ] && kill -KILL "$pid" 2>/dev/null
    done
    [ -z "$left" ] || sleep 1
    for path in /proc/[0-9]*; do
        [ "$(readlink "$path/root" 2>/dev/null)" != "$mnt" ] || return 1
    done
    return 0
}

#Sysfile创建
create_sysfiles() {
    if [ ! -e "/dev/stdin" ] || [ ! -e "/dev/stdout" ] || [ ! -e "/dev/stderr" ]; then
        [ -e "/dev/stdin" ] || ln -s /proc/self/fd/0 /dev/stdin
        [ -e "/dev/stdout" ] || ln -s /proc/self/fd/1 /dev/stdout
        [ -e "/dev/stderr" ] || ln -s /proc/self/fd/2 /dev/stderr
    fi
}

# chroot 内 /dev/fd、/dev/stdin|stdout|stderr 软链
# /dev 在 chroot 里是 tmpfs，每次挂载都是全新的空目录，内核不会自动建这几项
# 必须在 $mnt/proc 挂载之后调用，否则软链目标 /proc/self/fd 不可解析
# 用途：bash 进程替换 <(...)、Ghidra 12.x 的 launch.sh（用 /dev/fd/63）等
create_chroot_fd() {
    local _dev="$mnt/dev"
    [ -d "$_dev" ] || return 0
    if [ ! -e "$_dev/fd" ]; then
        ln -sfn /proc/self/fd "$_dev/fd" 2>/dev/null && bllog "[+] created /dev/fd"
    fi
    [ -e "$_dev/stdin" ]  || ln -sfn /proc/self/fd/0 "$_dev/stdin"  2>/dev/null
    [ -e "$_dev/stdout" ] || ln -sfn /proc/self/fd/1 "$_dev/stdout" 2>/dev/null
    [ -e "$_dev/stderr" ] || ln -sfn /proc/self/fd/2 "$_dev/stderr" 2>/dev/null
}


valid_ssh_port() {
    case "$1" in ''|0*|*[!0-9]*|??????*) return 1 ;; esac
    [ "$1" -le 65535 ]
}

# 只认本 rootfs 的 sshd 进程实际持有的监听套接字。
chroot_sshd_pid() {
    local porthex sockets pid fd link inode
    valid_ssh_port "$1" || return 1
    porthex=$(printf '%04X' "$1")
    sockets=$(awk -v p=":$porthex" '$4=="0A" && $2 ~ (p "$") {print $10}' /proc/net/tcp /proc/net/tcp6 2>/dev/null)
    [ -n "$sockets" ] || return 1
    for pid in $("$busybox" pidof sshd 2>/dev/null); do
        [ "$(readlink "/proc/$pid/root" 2>/dev/null)" = "$mnt" ] || continue
        [ "$(readlink "/proc/$pid/exe" 2>/dev/null)" = "$mnt/usr/sbin/sshd" ] || continue
        for fd in /proc/"$pid"/fd/*; do
            link=$(readlink "$fd" 2>/dev/null)
            for inode in $sockets; do
                if [ "$link" = "socket:[$inode]" ]; then echo "$pid"; return 0; fi
            done
        done
    done
    return 1
}

chroot_power() {
    local name=ChrootLinux.keepawake
    if [ "$1" = on ]; then
        grep -qw "$name" /sys/power/wake_lock 2>/dev/null && return 0
        printf '%s\n' "$name" > /sys/power/wake_lock
    elif grep -qw "$name" /sys/power/wake_lock 2>/dev/null; then
        printf '%s\n' "$name" > /sys/power/wake_unlock
    fi
}

apply_chroot_power() {
    if [ -f "$MODULE_DIR/keepawake" ]; then chroot_power on; else chroot_power off; fi
}

guest_exec() {
    "$busybox" chroot "$mnt" /usr/bin/env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin HOME=/root TERM=dumb TMPDIR=/tmp TMP=/tmp TEMP=/tmp "$@"
}

# 仅本机模式：监听 127.0.0.1，不接受局域网连接。开关文件存在即生效。
ssh_local_only() {
    [ -f "$MODULE_DIR/local_only" ]
}

ssh_bind_address() {
    if ssh_local_only; then printf '127.0.0.1'; else printf '0.0.0.0'; fi
}

# 该监听套接字是否只绑定回环地址。
# 该 sshd 的监听地址：只绑回环输出 127.0.0.1，全部网卡输出 0.0.0.0。
# 用 ls -l 读 fd，避免 busybox readlink 不支持通配符。
chroot_sshd_bind() {
    local pid="$1" proto inode addr
    [ -d "/proc/$pid/fd" ] || return 1
    for inode in $(ls -l "/proc/$pid/fd" 2>/dev/null | sed -n 's/.*socket:\[\([0-9][0-9]*\)\].*/\1/p'); do
        for proto in tcp tcp6; do
            addr=$(awk -v ino="$inode" 'NR > 1 && $10 == ino { print $2; exit }' "/proc/net/$proto" 2>/dev/null)
            [ -n "$addr" ] || continue
            case "${addr%%:*}" in
                0100007F|00000000000000000000000001000000) echo 127.0.0.1; return 0 ;;
                00000000|00000000000000000000000000000000) echo 0.0.0.0; return 0 ;;
            esac
        done
    done
    return 1
}

start_guest_sshd() {
    local i existing bind
    bind=$(ssh_bind_address) || return 1
    valid_ssh_port "$PORT" || return 1
    mkdir -p "$mnt/run/sshd" "$mnt/var/log" "$mnt/tmp" || return 1
    chmod 755 "$mnt/run/sshd" || return 1
    chmod 1777 "$mnt/tmp" || return 1
    [ -f "$mnt/etc/ssh/sshd_config" ] || { bllog '[-] 缺少 sshd_config'; return 1; }
    if [ ! -s "$mnt/etc/ssh/ssh_host_ed25519_key" ] && [ ! -s "$mnt/etc/ssh/ssh_host_rsa_key" ] && [ ! -s "$mnt/etc/ssh/ssh_host_ecdsa_key" ]; then
        guest_exec /usr/bin/ssh-keygen -A || return 1
    fi
    cl_host_identity || return 1
    guest_exec /usr/sbin/sshd -t -p "$PORT" || return 1
    if existing=$(chroot_sshd_pid "$PORT"); then
        if [ "$(chroot_sshd_bind "$existing")" = "$bind" ]; then
            bllog "[+] 复用现有 SSH 监听进程 PID=$existing"
            return 0
        fi
        bllog '[*] 监听地址已改变，重启 SSH 以应用设置'
        stop_guest_sshd "$PORT" || return 1
    fi
    guest_exec /usr/sbin/sshd -p "$PORT" -o "ListenAddress=$bind" -E /var/log/sshd.log || return 1
    for i in 1 2 3 4 5; do
        if chroot_sshd_pid "$PORT" >/dev/null; then bllog '[+] SSH 已启动'; return 0; fi
        sleep 1
    done
    bllog '[-] SSH 未监听，请检查 /var/log/sshd.log'
    return 1
}

# 只停止本 rootfs 的 sshd，不影响其他 SSH 服务。
stop_guest_sshd() {
    local pid i
    pid=$(chroot_sshd_pid "$1") || return 0
    kill -TERM "$pid" 2>/dev/null || return 1
    for i in 1 2 3 4 5; do
        chroot_sshd_pid "$1" >/dev/null || return 0
        sleep 1
    done
    return 1
}

start_chroot_services() {
    local d ready=1
    [ -x "$mnt/usr/sbin/sshd" ] || { bllog '[-] 缺少 OpenSSH Server'; return 1; }
    cl_root_valid "$mnt" || return 1
    cl_persist_ready || ready=0
    for d in dev proc sys run system root; do _is_mounted "$mnt/$d" || ready=0; done
    if [ "$ready" != 1 ]; then mount_linux_chroot || return 1; fi
    for d in dev proc sys run system; do _is_mounted "$mnt/$d" || { bllog "[-] 未挂载 $d"; return 1; }; done
    cl_persist_ready || { bllog '[-] 持久目录未正确挂载，拒绝启动'; return 1; }
    cl_migrate_apt "$mnt" && prepare_guest_defaults || return 1
    start_guest_sshd || return 1
    apply_chroot_power || bllog '[-] 唤醒锁设置失败'
    return 0
}

# 只操作挂载表中本实例的子挂载。根本身是挂载点时不可卸掉它后操作下层目录。
# 不用固定路径 umount（可能跟随链接），不匹配 ubuntu-*，不使用 lazy 卸载。
cl_stop_instance() (
    mnt=$1
    [ ! -L "$mnt" ] && [ -d "$mnt" ] || return 1
    instance_points=$(awk -v p="$mnt" '
        NF < 4 || $2 == p { exit 1 }
        index($2,p "/") == 1 { print length($2), $2 }
        END { if (!NR) exit 1 }
    ' /proc/mounts) || return 1
    (kill_chroot_pids) || return 1
    chroot_power off || :
    if [ -n "$instance_points" ]; then
        instance_points=$(printf '%s\n' "$instance_points" | sort -rn) || return 1
        while IFS=' ' read -r depth point; do
            case "$point" in *'\'*) return 1 ;; esac
            [ "$(readlink -f "$point")" = "$point" ] || return 1
            "$busybox" umount "$point" || return 1
        done <<EOF
$instance_points
EOF
    fi
    cl_tree_clear "$mnt"
)

# 旧镜像中 ssh-keygen 生成的构建机密钥不能作为设备身份继续使用。
# 只替换公钥带有明确 GitHub runner 标识的旧密钥；本机正常密钥保持原样。
cl_runner_pub() {
    [ -f "$1" ] && [ ! -L "$1" ] && grep -Eq '[[:space:]]root@(runnervm[[:alnum:]-]+|fv-az[[:alnum:]-]+)$' "$1"
}
cl_host_identity() (
    umask 077
    dir="$mnt/etc/ssh"; store="$LINUX_DIR/etc_ssh"
    [ -d "$dir" ] && [ ! -L "$dir" ] && [ ! -L "$store" ] || exit 1
    mkdir -p "$store" || exit 1
    case "$("$busybox" stat -c '%u:%a' "$store")" in 0:7[0145][0145]) chmod 700 "$store" || exit 1 ;; *) exit 1 ;; esac
    cl_tree_clear "$store" || exit 1
    for type in ed25519 ecdsa rsa; do
        key=ssh_host_${type}_key; live="$dir/$key"; saved="$store/$key"
        for f in "$live" "$saved" "$live.pub" "$saved.pub"; do
            [ ! -L "$f" ] && { [ ! -e "$f" ] || [ -f "$f" ]; } || exit 1
        done
        if ! cl_runner_pub "$live.pub" && ! cl_runner_pub "$saved.pub"; then continue; fi
        # 持久副本若已换新（例如回滚一个旧备份），优先恢复本机身份。
        tmp=$(mktemp -d "$dir/.cl-key.XXXXXX") || exit 1
        trap 'rm -f "$tmp/key" "$tmp/key.pub"; rmdir "$tmp" 2>/dev/null || :' EXIT
        if [ -s "$saved" ] && ! cl_runner_pub "$saved.pub" && ! "$busybox" cmp -s "$saved" "$live"; then
            case "$("$busybox" stat -c '%u:%a:%h' "$saved")" in 0:600:1|0:400:1) ;; *) exit 1 ;; esac
            cp "$saved" "$tmp/key" || exit 1
        elif [ -s "$live" ] && ! cl_runner_pub "$live.pub" && ! "$busybox" cmp -s "$saved" "$live"; then
            cp "$live" "$tmp/key" || exit 1
        else
            guest_exec /usr/bin/ssh-keygen -q -t "$type" -N '' -C 'ChrootLinux' -f "/etc/ssh/${tmp##*/}/key" || exit 1
        fi
        chmod 600 "$tmp/key" || exit 1
        guest_exec /usr/bin/ssh-keygen -y -P '' -f "/etc/ssh/${tmp##*/}/key" > "$tmp/key.pub" || exit 1
        [ -s "$tmp/key.pub" ] && chmod 644 "$tmp/key.pub" || exit 1
        for ext in '' .pub; do
            t=$(mktemp "$store/.cl-key.XXXXXX") || exit 1
            cp -p "$tmp/key$ext" "$t" && mv -f "$t" "$saved$ext" || { rm -f "$t"; exit 1; }
        done
        mv -f "$tmp/key" "$live" && mv -f "$tmp/key.pub" "$live.pub" || exit 1
        rmdir "$tmp" || exit 1
        trap - EXIT
        echo "ChrootLinux: 已更换旧构建机 SSH 身份 ($type)，请核对新指纹。" >&2
    done
    exit 0
)
