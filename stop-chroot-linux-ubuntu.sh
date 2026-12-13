#!/system/bin/sh
#chroot Ubuntu 26.04.1 LTS 停止脚本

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
    exit 1
fi

#加载公共函数库
if [ ! -f "$MODULE_DIR/functions.sh" ]; then
    echo "错误: functions.sh 不存在"
    exit 1
fi
. "$MODULE_DIR/functions.sh"

#检测busybox
busybox=$(detect_busybox)
if [ -z "$busybox" ] || [ ! -x "$busybox" ]; then
    echo "错误: 未找到可用的busybox"
    exit 1
fi
bllog "[*] 使用busybox: $busybox"

#导出必要环境变量
export PATH=/usr/bin:/usr/sbin:/bin:/usr/local/bin:/usr/local/sbin:$PATH
export TERM=linux
export HOME=/root
export LOGNAME=root
unset LD_PRELOAD

chroot_power off || bllog '[-] 唤醒锁释放失败'
#杀掉所有进程
kill_chroot_pids || exit 1

#卸载所有挂载
echo ""
echo "正在卸载所有挂载..."
unmount_linux_chroot

#兜底：按挂载表清理残留（防止漏项累积，重装时被 rm -rf 穿透）
unmount_leftover_mounts "$mnt"
_left=$(leftover_mount_count "$mnt")
if [ "$_left" != "0" ]; then
    echo "警告: 仍有 $_left 个挂载点残留，请勿直接重装模块"
else
    echo "挂载已全部清理"
fi

echo ""
echo "Linux Chroot 已停止"
