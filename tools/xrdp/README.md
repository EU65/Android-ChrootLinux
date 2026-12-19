# Ubuntu Chroot 内的 XRDP（可选）

适用：Ubuntu 26.04 arm64、xrdp 0.10.1、xorgxrdp、XFCE，本机客户端连接。此目录不会自动装入模块或覆盖现有配置。以下命令在 Ubuntu 内以 root 执行。

## Xorg 冷启动卡住

sesman 在 Xorg 创建套接字之前调用 `waitforx -d :N`。此时 Xlib 可能回退到 localhost TCP 6000+N，尽管 Xorg 已设 `-nolisten tcp`。如果 connect 阻塞，waitforx 可能报 RandR 超时。包装器仅把 `-d :N`（数字显示号）改为 `-d unix/:N`，仍由发行版程序执行认证、重试、超时和 RandR 检查。`unix:N` 不是这里的写法。

从此目录执行 `sh ./install-waitforx.sh`，新会话生效。dpkg-divert 让软件包继续维护实际执行的 `waitforx.xrdp`。验证时用桌面用户执行 `strace -e connect /usr/lib/aarch64-linux-gnu/xrdp/waitforx -d :10`（换成实际显示号）；对不存在的显示号应仅有 AF_UNIX 重试，最终失败。

撤销包装器（从同版本目录执行）：

```sh
h=/usr/lib/aarch64-linux-gnu/xrdp/waitforx
[ "$(dpkg-divert --truename "$h")" = "$h.xrdp" ] &&
    [ "$(dpkg-divert --listpackage "$h")" = LOCAL ] && [ -x "$h.xrdp" ] &&
    cmp -s ./waitforx "$h" && rm "$h" &&
    dpkg-divert --local --rename --divert "$h.xrdp" --remove "$h"
```

## 登录后只有背景

- 若服务进程组为 xrdp，确保 `/etc/xrdp/sesman.ini` 的 `[Security]` 有 `SessionSockdirGroup=xrdp`，日志级别 `LogLevel=INFO`。重载 `xrdp-sesman --reload`；已有会话的错误属组不会自动修正，先保存工作再注销重连。检查 `/run/xrdp/sockdir/<uid>/xrdp_display_<N>` 的组和读写权限，不要放宽整个目录。
- 仅供手机本机访问时，将 `/etc/xrdp/xrdp.ini` 的 `[Globals]` 设置为 `port=tcp://127.0.0.1:3389`；其他段的端口不改。更改监听需要重启监听进程。使用强密码，避免给临时账户授予 sudo。
- 需要自启动时，检查已有脚本后执行 `install -m 0755 ./xrdp-autostart /run/chrootlinux/xrdp-autostart`。Ubuntu 的 init 脚本已经负责 socksetup。
- 登录后检查 `/var/log/xrdp.log` 的 `connected to Xorg_pid=`、`Connecting to chansrv`、`memory_allocation_complete`，并在客户端确认面板、桌面图标与窗口可见。已有桌面重连不会测试 waitforx，冷启动需另建会话。

## XFCE 中文显示为带数字的方框

若 `locale` 已是 `zh_CN.UTF-8`，但桌面用户执行 `fc-list :lang=zh-cn family` 没有输出，说明缺少中文字体。若 Ubuntu 可读取 Android 的 Noto CJK，可在 Ubuntu 内以 root 建立持久链接，不必复制字体：

```sh
d=/usr/local/share/fonts/android-cjk
mkdir -p "$d"
for f in /system/fonts/NotoSansCJK-Regular.ttc /system/fonts/NotoSerifCJK-Regular.ttc; do
    [ -r "$f" ] || continue
    [ -e "$d/${f##*/}" ] || ln -s "$f" "$d/"
done
fc-cache -f /usr/local/share/fonts
fc-list :lang=zh-cn family | sort -u
```

若没有可用的系统字体，可改用 `apt install fonts-noto-cjk`。在 XFCE 会话内以桌面用户执行 `xfce4-panel --restart` 刷新菜单，其他已启动的应用可能也需要重新打开。
