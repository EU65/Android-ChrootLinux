#!/system/bin/sh
# WebUI 修改 SSH 密码（用户名固定 root）
# 用法: sh webui-account.sh '<新密码>'
# WEBUI_B64=1 时输出单行 base64（KSU 的 ksu.exec 只回传最后一行）
# 测试用环境变量: CHROOT_ROOTFS / CHROOT_MODDIR（WebUI 正常调用时不设置）

M="${CHROOT_MODDIR:-/data/adb/modules/ChrootLinux}"
[ -d "$M" ] || M="${CHROOT_MODDIR:-/data/adb/modules_update/ChrootLinux}"
ROOTFS="${CHROOT_ROOTFS:-/data/local/linux/ubuntu}"
# PW_SELFTEST=1 时跳过 chroot，直接在本机跑（仅离线单测用）
SELFTEST=0
[ -n "$PW_SELFTEST" ] && SELFTEST=1

emit() {
    if [ -n "$WEBUI_B64" ]; then
        printf '%s' "$1" | base64 | tr -d '\n'
        printf '\n'
    else
        printf '%s\n' "$1"
    fi
}

fail() {
    emit "OK=0
ERR=$1"
    exit 0
}

if [ "$SELFTEST" != 1 ]; then
    . "$M/functions.sh" || fail '加载模块失败'
    busybox=$(detect_busybox)
    cl_lock || fail '系统正忙，稍后重试'
    trap cl_unlock EXIT
    MODULE_DIR=$M LINUX_DIR=/data/local/linux mnt=$ROOTFS
    . "$MODULE_DIR/instance.sh" && cl_discover strict || fail '实例检查失败'
    case "$CL_STATE" in RUNNING|LEGACY|SSH_DOWN) :;; *) fail '实例未就绪或存在冲突';; esac
fi

# 在 rootfs 内执行（自测时直接本机执行）
runfs() {
    if [ "$SELFTEST" = "1" ]; then
        "$@" 2>/dev/null
    else
        cl_enter account /usr/bin/env -i \
            PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
            HOME=/root TMPDIR=/tmp TMP=/tmp TEMP=/tmp \
            PYTHONWARNINGS=ignore "$@" 2>/dev/null
    fi
}

PW="$1"
[ -z "$PW" ] && fail "密码不能为空"

# shadow 的 chroot 内路径；测试时可覆盖成 /tmp/xxx 避免动真实密码
SHADOW_IN="${PW_SHADOW:-/etc/shadow}"
SHADOW_HOST="$ROOTFS$SHADOW_IN"

[ -d "$ROOTFS" ] || fail "找不到根文件系统 $ROOTFS"
[ -f "$SHADOW_HOST" ] || fail "找不到 $SHADOW_HOST"
[ -f "$ROOTFS/etc/passwd" ] || fail "找不到 $ROOTFS/etc/passwd"

# ---- 1. 校验密码复杂度（用脚本内的 shell 完成，避免额外依赖）----
LEN=${#PW}
[ "$LEN" -lt 8 ] && fail "密码至少 8 位（当前 $LEN 位）"
[ "$LEN" -gt 64 ] && fail "密码最多 64 位（当前 $LEN 位）"
case "$PW" in
    *[!A-Za-z0-9._@#%+*=\!-]*) fail "只允许字母、数字和 . _ @ # % + * = ! -" ;;
esac

# ---- 2. 生成 SHA512-crypt 哈希（Python 的 crypt 不支持 yescrypt，用 openssl）----
NH=$(runfs /usr/bin/openssl passwd -6 "$PW")
if [ -z "$NH" ]; then
    NH=$(runfs /usr/bin/python3 -c 'import warnings;warnings.filterwarnings("ignore");import crypt,sys;print(crypt.crypt(sys.argv[1],crypt.mksalt(crypt.METHOD_SHA512)))' "$PW")
fi
[ -z "$NH" ] && fail "生成密码哈希失败（rootfs 里 openssl / python3 不可用）"

# ---- 3. 原子替换 shadow 的 root 行（交给 python，避免 toybox awk/sed 差异）----
PYF="$ROOTFS/tmp/_webui_pw.py"
mkdir -p "$ROOTFS/tmp" 2>/dev/null
cat > "$PYF" <<'PY_EOF'
import sys, os, shutil, time, warnings
warnings.filterwarnings("ignore")

pw, h, sh = sys.argv[1], sys.argv[2], sys.argv[3]

try:
    raw = open(sh, 'r', encoding='utf-8', errors='surrogateescape').read()
except Exception:
    print('ERR 读取 shadow 失败'); sys.exit(0)

out, found = [], False
for line in raw.splitlines():
    f = line.split(':')
    if len(f) >= 2 and f[0] == 'root':
        f[1] = h
        out.append(':'.join(f)); found = True
    else:
        out.append(line)
if not found:
    print('ERR shadow 里没有 root 条目'); sys.exit(0)

bak = sh + '.bak.' + time.strftime('%Y%m%d-%H%M%S') + '-%d' % (int(time.time() * 1e6) % 1000000)
tmp = sh + '.new'
try:
    shutil.copy2(sh, bak)
    with open(tmp, 'w', encoding='utf-8', errors='surrogateescape') as fp:
        fp.write('\n'.join(out) + '\n')
    shutil.copymode(sh, tmp)
    os.replace(tmp, sh)
    os.chmod(sh, 0o640)
    try:
        os.chown(sh, 0, 42)
    except Exception:
        pass
except Exception:
    try:
        if os.path.exists(bak):
            shutil.copy2(bak, sh)
    except Exception:
        pass
    print('ERR 写入 shadow 失败'); sys.exit(0)

# 自校验：用 openssl 复算，避免 Ubuntu 26.04 的 Python 已移除 crypt 模块
try:
    import subprocess
    parts = h.split('$')
    if len(parts) >= 4 and parts[0] == '' and parts[1] == '6':
        salt = parts[2]
        check = subprocess.check_output(
            ['/usr/bin/openssl', 'passwd', '-6', '-salt', salt, pw],
            stderr=subprocess.DEVNULL, text=True).strip()
        if check != h:
            shutil.copy2(bak, sh)
            print('ERR 密码校验失败，已回滚'); sys.exit(0)
except Exception:
    pass

print('OK %s' % bak)
PY_EOF
chmod 755 "$PYF" 2>/dev/null

if [ "$SELFTEST" = "1" ]; then
    RES=$(python3 -W ignore "$PYF" "$PW" "$NH" "$SHADOW_HOST" 2>/dev/null)
else
    RES=$(cl_enter account /usr/bin/env -i \
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        HOME=/root TMPDIR=/tmp TMP=/tmp TEMP=/tmp PYTHONWARNINGS=ignore \
        /usr/bin/python3 /tmp/_webui_pw.py "$PW" "$NH" "$SHADOW_IN" 2>/dev/null)
fi
rm -f "$PYF" 2>/dev/null

case "$RES" in
    OK\ *) BK=$(echo "$RES" | cut -d' ' -f2-) ;;
    ERR\ *) fail "${RES#ERR }" ;;
    "") fail "替换 shadow 失败（脚本无输出）" ;;
    *) fail "未知输出：$RES" ;;
esac

# ---- 4. 只保留最近 10 份 shadow 备份 ----
ls -1t "$SHADOW_HOST".bak.* 2>/dev/null | sed -n '11,$p' | while read -r f; do rm -f "$f"; done

# 更新仅 root 可读的账号设置，不将口令或散列返回页面。
umask 077
CF="$M/chroot.conf"
_tmp=$(mktemp "$M/.account.XXXXXX") || fail '创建临时文件失败'
if ! awk -v v="$PW" 'index($0,"PASS=")==1 {print "PASS=" v; d=1; next} {print} END{ if(!d) print "PASS=" v }' "$CF" > "$_tmp" || ! chmod 600 "$_tmp" || ! mv -f "$_tmp" "$CF"; then
    rm -f "$_tmp"
    fail '系统密码已改，但账号配置同步失败'
fi
emit 'OK=1'
