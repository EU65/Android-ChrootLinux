# ChrootLinux

在 Android 上以真 chroot 方式运行 **Ubuntu 24.04.5 LTS / 26.04.1 LTS (arm64)**，通过 SSH 使用，并把 Android 的命令行能力（`am` / `pm` / `cmd` / `dumpsys` / `input` / `screencap` / `logcat`）桥接进 Linux。

- 支持 Magisk / KernelSU / APatch
- 共享 Android 内核与 binder，无 proot 拦截开销
- rootfs 可整体替换，用户数据放在 rootfs 之外，升级不丢

启动时保留已有 DNS、hosts、时区、语言与 SSH 配置。Android 工具环境由 `/etc/profile.d/zz-chroot-android.sh` 提供。运行时保持唤醒默认关闭，不禁用 Android Doze，不改宿主机名或 IP 转发设置。

**仅更新模块：** `python3 tools/build-zip.py --module-only` 可生成不带 RootFS 的更新包。仅适用于已有完整 Ubuntu 及模块连接配置的设备，不重装系统。模块启动时会清理旧版原样写入的 APT 宽松认证配置。已有主机密钥没有明确构建机标记时不会自动替换。

管理操作使用文件锁互斥。安装时发现残留挂载、异常系统目录或未完成的暂存目录会中止，请检查后再处理。建议仍保留独立的数据备份。

**WebUI 开关：** 「状态」页可切换「仅本机 SSH」（开启后只监听 `127.0.0.1`）与「开机自动启动」（关闭后不影响手动启动）。两项开关改完需重启 SSH 或重启手机才改变实际监听；仅本机模式不会自动修改 `sshd_config`，只影响模块拉起的 sshd。

## 特性

- 持久化：`/root`、`/workspace`、`/usr/local`、`/opt` 绑定到 `/data/local/linux/` 下，重装不丢
- 设备本地生成并持久化 SSH 主机密钥。旧版带构建机标记的密钥会更新，请先在设备端核对新指纹再信任。
- 端口随机（20000–59999）、root 密码 12 位随机；连接信息（`PORT`/`USER`/`PASS`）统一存 `chroot.conf`，模块描述不含密码
- 密码可随时在 WebUI 里改（状态页「密码」行右侧「修改」），改完立即生效、无需重启 SSH
- `/data` 白名单挂载：应用目录只读，仅 `media`、`local/tmp` 可写
- chroot 内自动补 `/dev/fd` 与 `/dev/stdin|stdout|stderr` 软链（`/dev` 是 tmpfs，重启重建后由 `create_chroot_fd` 补回，Ghidra、bash 进程替换等依赖它）
- GPU 设备节点（`kgsl-3d0` / `dri` / `dma_heap`）自动创建，Adreno 硬件加速可用；Mesa Turnip/zink 驱动需按 `docs/04.挂载体系.md` 自行编译
- 厂商分区（`system_ext` / `product` / `my_*` / `*_dlkm`）只读挂载，`screencap`、`app_process` 可用
- 首次安装直接部署（不询问）；已有系统时音量键选择「升级 / 重装 / 仅更新模块」：跨版本建议重装系统，旧 rootfs 自动打包为 bak
- WebUI 四页：仪表盘（CPU / GPU / 内存 / 磁盘曲线）、状态（地址 / 账号 / 日志）、文件管理、进程管理
- 仪表盘顶部实时显示 SoC、温度、负载、开机时长，另有磁盘读写速率与网络上下行速率
- 进程管理支持「chroot 内 / 全部进程」两种范围，选中后先 TERM 再 KILL
- WebUI 显示当前 chroot 系统版本，并可管理 RootFS 备份（删除 / 回滚）
- RootFS 备份/回滚统一由 `rootfs-bak.sh` 处理，安装器与 WebUI 共用同一套逻辑；WebUI 也支持手动立即备份
- 安装时自动停止运行中的 chroot，支持 `/data/local/linux/.no_auto_stop` 保护长任务
- `set.sh` 一键修复 DNS / SSH / Android 兼容组

## 安装

1. 在 KernelSU / Magisk / APatch 中安装 `ChrootLinux-Ubuntu24.04.5-LTS-arm64.zip`（Ubuntu 24.04.5 LTS）或 `ChrootLinux-Ubuntu26.04.1-LTS-arm64.zip`（Ubuntu 26.04.1 LTS）
2. 在 WebUI 的「状态」页按需查看或复制初始密码，显示 15 秒后隐藏。无 WebUI 时，使用 root 查看模块目录下权限为 `0600` 的 `chroot.conf`。系统内自行改密后，保存的密码可能已过期。
3. 连接：

```sh
ssh root@<IP> -p <端口>
sftp -P <端口> root@<IP>
```

## 日常操作

**KernelSU / APatch**：模块卡片上的「打开」→ WebUI 里点「启动 / 停止」。界面是深色毛玻璃风格（大圆角卡片 + `backdrop-filter` 模糊 + 背景光斑），底部是悬浮胶囊导航，四个页签：

| 页签 | 内容 |
|---|---|
| 仪表盘 | CPU / GPU / 内存 / 存储四条曲线（最近 2 分钟）+ 实时卡片（CPU / GPU / 内存 / 存储 / 磁盘 I/O / 网络）+ SoC / 温度 / 负载 / 开机时长 |
| 状态 | 连接地址、按需查看密码、保持唤醒开关、系统版本、挂载点、RootFS 备份、SSH 日志 |
| 文件 | 浏览 chroot 目录，预览/编辑/新建/重命名/删除/上传 |
| 进程 | chroot 内或全部进程列表，选中后结束进程 |

**Magisk**（没有 WebUI 机制）：用模块目录里的同名脚本。

```sh
# 启动（开机也会自动启动）
su -c 'sh /data/adb/modules/ChrootLinux/start-chroot-linux-ubuntu.sh'

# 停止
su -c 'sh /data/adb/modules/ChrootLinux/stop-chroot-linux-ubuntu.sh'

# chroot 内一键修复
set.sh
```

不再往 `/sdcard` 放入口脚本（旧版本留下的会被安装过程自动清掉）。

**卸载**：在 root 管理器里直接移除模块。`uninstall.sh` 会先停 chroot、卸干净全部宿主挂载，再只删 rootfs；`root_home` / `workspace` / `usr_local` / `opt` / `etc_ssh` / `bak` 与 sdcard 用户数据都会保留。想连 rootfs 一起保留（只卸模块）：

```sh
su -c 'touch /data/adb/modules/ChrootLinux/.keep_rootfs_on_uninstall'
```

## 目录约定

```
/data/local/linux/ubuntu      rootfs（可替换）
/data/local/linux/root_home   → chroot /root
/data/local/linux/workspace   → chroot /workspace
/data/local/linux/usr_local   → chroot /usr/local
/data/local/linux/opt         → chroot /opt
/data/local/linux/etc_ssh     SSH host key 备份
/data/adb/modules/ChrootLinux 模块本体（chroot.conf 存端口）
```

## 文档

完整文档见 [`docs/`](docs/)，按结构编号，最后一篇是总结：

| 篇 | 内容 |
|---|---|
| [01 整体架构](docs/01.整体架构.md) | 目录布局、文件职责、三条执行链、挂载顺序 |
| [02 安装流程](docs/02.安装流程.md) | customize.sh 全流程、首次自动全新安装、升级/重装/仅更新模块三种模式、随机端口密码 |
| [03 启动与停止](docs/03.启动与停止.md) | service / start / stop 三条链路 |
| [04 挂载体系](docs/04.挂载体系.md) | dev、Android 桥接、/data 白名单、厂商分区、持久区、/dev/fd 补链 |
| [05 持久化设计](docs/05.持久化设计.md) | 五个持久目录、host key 生命周期 |
| [06 SSH 与网络](docs/06.SSH与网络.md) | 端口、密码、IP 判定、sshd 启动策略、DNS、兼容组 |
| [07 自动停止与保护开关](docs/07.自动停止与保护开关.md) | stop_running_chroot 原理与实测 |
| [08 排障手册](docs/08.排障手册.md) | 故障速查表与逐项处理 |
| [09 KernelSU WebUI](docs/09.KSU-WebUI.md) | 网页控制面板：悬浮导航四页签、仪表盘（曲线 / IO / 网速）、状态、启停、改密码、文件管理、进程管理、模块更新机制 |
| [10 发版与更新日志](docs/10.发版与更新日志.md) | Release 说明生成、双更新通道、CHANGELOG 维护约定 |
| [11 总结](docs/11.总结.md) | 设计取舍、能力清单、已知问题、演进记录 |

## 环境要求

- Android 11+（实测 Android 16 / 内核 5.15.x-android13 / aarch64）
- Root：KernelSU / Magisk / APatch
- busybox（KernelSU Manager 内置或安装 BusyBox 模块）
- aarch64

## 自动打包与发布

仓库带 GitHub Actions：推送 `v*` 标签后，自动生成两个 zip 并发布到同一个 Release：

```text
ChrootLinux-Ubuntu24.04.5-LTS-arm64.zip   Ubuntu 24.04.5 LTS arm64
ChrootLinux-Ubuntu26.04.1-LTS-arm64.zip   Ubuntu 26.04.1 LTS arm64
```

流程：

1. 打标签并推送：`git tag v1.0.0 && git push origin v1.0.0`
2. Actions 校验标签格式必须为 `vX.Y.Z`
3. Actions 根据标签自动写入 CI 工作区里的 `module.prop`：
   - `version=vX.Y.Z`
   - `versionCode=主版本×10000 + 次版本×100 + 修订号`
4. matrix 并行构建 24.04.5 / 26.04.1：从 Ubuntu 官方在线下载对应 `ubuntu-base-*-base-arm64.tar.gz`，用 `SHA256SUMS` 校验；x86_64 runner 自动安装 qemu 用户态并注册 binfmt，通过 chroot 预装 `openssh-server / openssl / python3 / ca-certificates`，最后以 sudo 打包生成 `chroot-linux-ubuntu.tar.gz`
5. 每个版本写入完整版本标记 `rootfs-version.txt`，zip 内 `module.prop` 描述会显示完整 Ubuntu 版本号
6. 构建 zip 时按 matrix 的 `ZIP_NAME` 输出对应文件（`build-zip.py` 优先读 `CHROOTLINUX_ZIP`，其次读 `ZIP_NAME`），避免两个版本互相覆盖
7. 发布任务会检出当前标签，`gh release create --verify-tag` 在本地校验标签后创建 Release，并上传两个 zip、`checksums.txt` 与 `update-24.json` / `update-26.json`
8. Release 说明的「更新内容」优先取 `CHANGELOG.md` 对应版本段落，缺失时按提交前缀自动归组，末尾附 `compare` 对比链接，用户升级前就能看到本版改了什么（见 [10 发版与更新日志](docs/10.发版与更新日志.md)）

因此不再需要把 rootfs `.tar.gz` 上传进仓库，`chroot-linux-ubuntu.tar.gz` 只在 CI 运行时生成，并已加入 `.gitignore`。

## 开源协议与出处

本项目以 **GPL-3.0** 开源，完整许可证见 [`LICENSE`](LICENSE)。

原始仓库：<https://github.com/Alien-Et/Android-ChrootLinux>  
作者：👻阿飘（Alien-Et）

Fork / 二次分发必须：

1. 在 README、模块描述或发布页注明上述原始仓库与作者；
2. 保持 GPL-3.0 开源**完整源码**，不得闭源分发；
3. 保留 `LICENSE`、`NOTICE.md` 和已有版权声明；
4. 说明你相对上游做了哪些改动。

详见 [`NOTICE.md`](NOTICE.md)。
