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

cl_lock || { echo '实例正忙，取消停止'; exit 1; }
cl_stop_instance "$mnt" || { echo '进程未退出或挂载未清理'; exit 1; }
cl_unlock
echo "Linux Chroot 已停止"
