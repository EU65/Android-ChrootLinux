#!/system/bin/sh
#chroot Ubuntu 26.04.1 LTS 开机自启脚本

#等待系统启动完成
while [ "$(getprop sys.boot_completed)" != "1" ]; do
  sleep 3
done

#基础路径
LINUX_DIR=/data/local/linux
mnt=$LINUX_DIR/ubuntu
# 兼容旧目录名（改名前的安装）
if [ ! -d "$mnt" ] && [ -d "$LINUX_DIR/chroot-linux-ubuntu" ]; then
    mnt=$LINUX_DIR/chroot-linux-ubuntu
fi
MODULE_DIR=$(cd "$(dirname "$0")" && pwd)

#检查路径是否存在
if [ ! -d "$LINUX_DIR" ] || [ ! -d "$mnt" ]; then
    echo "[!] Linux 目录不存在，跳过启动"
    exit 0
fi

#加载公共函数库
if [ ! -f "$MODULE_DIR/functions.sh" ]; then
    echo "[!] functions.sh 不存在，跳过启动"
    exit 0
fi
. "$MODULE_DIR/functions.sh"

#检测root方式
ROOT_NAME=$(detect_root)
bllog "[*] 检测到Root方式: $ROOT_NAME"

#检测busybox
busybox=$(detect_busybox)
if [ -z "$busybox" ] || [ ! -x "$busybox" ]; then
    bllog "[-] 未找到可用的busybox，跳过启动"
    exit 0
fi
bllog "[*] 使用busybox: $busybox"


#等待存储就绪（最多90秒）
STORAGE_READY=0
for i in $(seq 1 30); do
    if [ -d "/storage/emulated/0" ] && [ -d "/data/media/0" ] && [ -d "/data/local/linux" ]; then
        STORAGE_READY=1
        bllog "[+] 存储已就绪 (${i}次检测)"
        break
    fi
    bllog "[*] 等待存储就绪... (${i}/30)"
    sleep 3
done

if [ "$STORAGE_READY" -eq 0 ]; then
    bllog "[-] 存储未就绪，尝试继续挂载"
fi

# 开机自启动开关：存在 autostart_off 时只加载模块，不拉起动服务。
if [ -f "$MODULE_DIR/autostart_off" ]; then
    bllog '[*] 已关闭开机自启动，跳过启动'
    exit 0
fi

cl_lock || { bllog '[-] 另一项操作正在运行或无法加锁'; exit 1; }
PORT=$(chroot_port_ensure) || { echo "无效的 SSH 端口"; exit 1; }
unset LD_PRELOAD PREFIX
. "$MODULE_DIR/instance.sh" || exit 1
trap cl_unlock EXIT
cl_start_instance || { bllog '[-] 启动失败'; exit 1; }
cl_unlock

#显示IP地址
IP=$(get_device_ip)
if [ -n "$IP" ]; then
    bllog "[*] SSH连接: ssh root@$IP -p $PORT"
fi

#按当前网络刷新模块描述（移动网络=127.0.0.1，局域网=实际 IP）
update_module_desc "$PORT" "$IP"
