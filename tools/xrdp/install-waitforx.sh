#!/bin/sh
# Optional: run inside Ubuntu as root, not in the Android installer.
set -eu
cd "$(dirname "$0")"
helper=$(dpkg-query -L xrdp | grep -E '^/usr/lib/[^/]+/xrdp/waitforx$')
[ -f ./waitforx ] && [ "$(id -u)" = 0 ] || exit 1
actual=$(dpkg-divert --truename "$helper")
staged=$(mktemp "$helper.XXXXXX")
trap 'rm -f "$staged"' EXIT
install -m 0755 ./waitforx "$staged"
case "$actual" in
    "$helper")
        [ -x "$helper" ] && [ ! -e "$helper.xrdp" ] || exit 1
        dpkg-divert --local --rename --divert "$helper.xrdp" --add "$helper" ;;
    "$helper.xrdp")
        [ "$(dpkg-divert --listpackage "$helper")" = LOCAL ] && [ -x "$actual" ] || exit 1 ;;
    *) echo "Unexpected diversion: $actual" >&2; exit 1 ;;
esac
if ! mv -fT "$staged" "$helper"; then
    if [ "$actual" = "$helper" ]; then
        dpkg-divert --local --rename --divert "$helper.xrdp" --remove "$helper"
    fi
    exit 1
fi
