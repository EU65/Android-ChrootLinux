#!/system/bin/sh
#chroot Ubuntu 26.04.1 LTS 启动脚本

#参数：--no-shell 只挂载并启动 sshd，不进入交互 shell（供 WebUI / 自动化调用）
NO_SHELL=0
for _a in "$@"; do [ "$_a" = "--no-shell" ] && NO_SHELL=1; done

#基础路径
LINUX_DIR=/data/local/linux
mnt=$LINUX_DIR/ubuntu
# 兼容旧目录名（改名前的安装）
if [ ! -d "$mnt" ] && [ -d "$LINUX_DIR/chroot-linux-ubuntu" ]; then
    mnt=$LINUX_DIR/chroot-linux-ubuntu
fi
MODULE_DIR=$(cd "$(dirname "$0")" && pwd)

# 若脚本被拷到 /sdcard 运行，回退到模块目录寻找 functions.sh
if [ ! -f "$MODULE_DIR/functions.sh" ]; then
    for d in /data/adb/modules/ChrootLinux /data/adb/modules_update/ChrootLinux; do
        if [ -f "$d/functions.sh" ]; then MODULE_DIR="$d"; break; fi
    done
fi

#检查路径是否存在
if [ ! -d "$LINUX_DIR" ] || [ ! -d "$mnt" ]; then
    echo "错误: Linux 目录不存在"
    echo "  请先安装 Magisk 模块"
    exit 1
fi

#加载公共函数库
if [ ! -f "$MODULE_DIR/functions.sh" ]; then
    echo "错误: functions.sh 不存在"
    exit 1
fi
. "$MODULE_DIR/functions.sh"

#检测root方式
ROOT_NAME=$(detect_root)
bllog "[*] 检测到Root方式: $ROOT_NAME"

#检测busybox
busybox=$(detect_busybox)
if [ -z "$busybox" ] || [ ! -x "$busybox" ]; then
    bllog "[-] 错误: 未找到可用的busybox"
    bllog "    请确保已安装以下任一root管理器的busybox模块:"
    bllog "    - Magisk: BusyBox for Android-NDK"
    bllog "    - KernelSU: KernelSU Manager 内置"
    bllog "    - APatch: APatch Manager 内置"
    exit 1
fi
bllog "[*] 使用busybox: $busybox"


cl_lock || { bllog '[-] 另一项操作正在运行或无法加锁'; exit 1; }
PORT=$(chroot_port_ensure) || { echo "无效的 SSH 端口"; exit 1; }
unset LD_PRELOAD PREFIX
. "$MODULE_DIR/instance.sh" || exit 1
trap cl_unlock EXIT
cl_start_instance || { bllog '[-] 启动失败'; exit 1; }
cl_unlock

#启动chroot
if [ "$NO_SHELL" = "1" ]; then
    bllog "[*] --no-shell：不进入交互 shell（sshd 已在后台）"
else
    echo ""
    echo "========================================="
    echo "  进入 Linux Shell"
    echo "========================================="
    cl_enter shell || exit 1
fi


#显示IP地址
IP=$(get_device_ip)
if [ -n "$IP" ]; then
    echo ""
    echo "========================================="
    echo "  SSH连接: ssh root@$IP -p $PORT"
    echo "========================================="
fi

#按当前网络刷新模块描述（移动网络=127.0.0.1，局域网=实际 IP）
update_module_desc "$PORT" "$IP"
