#!/usr/bin/env python3
"""把本仓库打包成 Magisk / KernelSU / APatch 模块 zip。"""
import os, zipfile, hashlib, argparse

parser = argparse.ArgumentParser()
parser.add_argument("--module-only", action="store_true", help="仅更新已有系统的模块，不打包 RootFS")
args = parser.parse_args()

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.environ.get('CHROOTLINUX_ZIP') or os.environ.get('ZIP_NAME') or os.path.join(HERE, 'ChrootLinux-Ubuntu26.04.1-LTS-arm64.zip')

FILES = [
    'LICENSE',
    'NOTICE.md',
    'META-INF/com/google/android/update-binary',
    'META-INF/com/google/android/updater-script',
    'chroot-linux-ubuntu.tar.gz',
    'customize.sh',
    'functions.sh',
    'instance.sh',
    'namespace-keeper.sh',
    'android-profile.sh',
    'module.prop',
    'service.sh',
    'set.sh',
    'start-chroot-linux-ubuntu.sh',
    'stop-chroot-linux-ubuntu.sh',
    'uninstall.sh',
    'system.prop',
    'README.md',
    'rootfs-version.txt',
    'webui-status.sh',
    'webui-local.sh',
    'webui-ls.sh',
    'webui-log.sh',
    'webui-mounts.sh',
    'webui-desc.sh',
    'webui-account.sh',
    'webui-baks.sh',
    'webui-dash.sh',
    'webui-procs.sh',
    'rootfs-bak.sh',
    'webroot/index.html',
    'docs/01.整体架构.md',
    'docs/02.安装流程.md',
    'docs/03.启动与停止.md',
    'docs/04.挂载体系.md',
    'docs/05.持久化设计.md',
    'docs/06.SSH与网络.md',
    'docs/07.自动停止与保护开关.md',
    'docs/08.排障手册.md',
    'docs/09.KSU-WebUI.md',
    'docs/10.发版与更新日志.md',
    'docs/11.总结.md',
]
STORE = {'chroot-linux-ubuntu.tar.gz'}

if args.module_only:
    FILES.remove('chroot-linux-ubuntu.tar.gz')
    if not os.environ.get('CHROOTLINUX_ZIP') and not os.environ.get('ZIP_NAME'):
        OUT = os.path.join(HERE, 'ChrootLinux-module-only.zip')

missing = [f for f in FILES if not os.path.isfile(os.path.join(HERE, f))]
if missing:
    if 'chroot-linux-ubuntu.tar.gz' in missing:
        raise SystemExit('MISSING rootfs: 请先运行 tools/prepare-rootfs.sh 生成 chroot-linux-ubuntu.tar.gz')
    raise SystemExit('MISSING: ' + ' '.join(missing))
if os.path.exists(OUT):
    os.remove(OUT)
with zipfile.ZipFile(OUT, 'w') as z:
    if args.module_only:
        z.writestr('module-only.flag', 'skip\n')
    for f in FILES:
        ct = zipfile.ZIP_STORED if f in STORE else zipfile.ZIP_DEFLATED
        src = os.path.join(HERE, f)
        if f.endswith('.sh'):
            # 显式写 0755：KernelSU 解压 zip 时不一定保留 Unix 权限位，
            # 安装器/WebUI 直接执行脚本时会 Permission denied
            zi = zipfile.ZipInfo.from_file(src, f)
            zi.compress_type = ct
            zi.external_attr = 0o100755 << 16
            with open(src, 'rb') as fh:
                z.writestr(zi, fh.read())
        else:
            z.write(src, f, compress_type=ct)
with zipfile.ZipFile(OUT) as z:
    bad = z.testzip()
    names = z.namelist()
    n = len(names)
    if bad or n != len(set(names)) or set(names) != set(FILES).union({'module-only.flag'} if args.module_only else set()):
        raise SystemExit(f'Invalid module ZIP: bad={bad}, entries={n}')
size = os.path.getsize(OUT)
md5 = hashlib.md5(open(OUT, 'rb').read()).hexdigest()
print('ENTRIES=%d TESTZIP=%s SIZE=%d MD5=%s' % (n, bad or 'ok', size, md5))
