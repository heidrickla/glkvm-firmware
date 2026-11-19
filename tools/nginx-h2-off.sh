#!/bin/sh
# nginx-h2-off.sh - turn HTTP/2 off in the KVM's nginx configs while its nginx
# predates the fix for CVE-2026-123007.
#
#   nginx-h2-off.sh <nginx-version> <conf> [<conf> ...]
#   nginx-h2-off.sh --fixed <nginx-version>     # exit 0 if fixed, 1 if not
#
# CVE-2026-123007 (published 2026-11-18): heap overflow in ngx_http_v2_module
# flow control, remote code execution where ASLR can be bypassed. Vulnerable
# 1.9.5 to 1.31.8 with HTTP/2 on; fixed in 1.31.9 and 1.30.7. GL.iNet's 1.10.0
# image ships nginx 1.31.2 with `http2 on;` on 443 and 8888 (Lewis, 2026-11-19:
# "Yes keep it off until there is a patch/fix").
#
# A fixed nginx leaves every config untouched, so a GL.iNet release with a
# patched nginx brings HTTP/2 back without a change here. On a vulnerable one,
# `http2 on;` becomes `http2 off;` and the old `listen ... http2` flag is
# dropped. Exit 1 if any HTTP/2 switch is still on afterwards.
#
# Runs under busybox sh on the unit and under dash/bash on the build VM.

set -u

# fixed <version>: 0 when <version> carries the fix.
fixed() {
    _v="$1"
    _maj=$(echo "$_v" | cut -d. -f1)
    _min=$(echo "$_v" | cut -d. -f2)
    _pat=$(echo "$_v" | cut -d. -f3)
    for _part in "$_maj" "$_min" "$_pat"; do
        case "$_part" in
            *[!0-9]*|'') echo "nginx-h2-off: unreadable nginx version '$_v'" >&2; return 2 ;;
        esac
    done
    [ "$_maj" -gt 1 ] && return 0
    [ "$_maj" -lt 1 ] && return 1
    [ "$_min" -gt 31 ] && return 0
    [ "$_min" -eq 31 ] && [ "$_pat" -ge 9 ] && return 0
    [ "$_min" -eq 30 ] && [ "$_pat" -ge 7 ] && return 0
    return 1
}

# h2_on <conf>: prints the lines that still switch HTTP/2 on.
h2_on() {
    grep -nE '^[[:space:]]*(http2[[:space:]]+on[[:space:]]*;|listen[^;#]*[[:space:]]http2([[:space:]]|;))' "$1"
}

if [ "${1:-}" = "--fixed" ]; then
    [ $# -eq 2 ] || { echo "usage: $0 --fixed <nginx-version>" >&2; exit 2; }
    fixed "$2"
    exit $?
fi

[ $# -ge 2 ] || { echo "usage: $0 <nginx-version> <conf> [<conf> ...]" >&2; exit 2; }
VER="$1"; shift

fixed "$VER"
case $? in
    0) echo "nginx $VER has the CVE-2026-123007 fix; HTTP/2 left as configured"; exit 0 ;;
    1) ;;
    *) exit 2 ;;
esac

rc=0
for conf in "$@"; do
    [ -f "$conf" ] || { echo "nginx-h2-off: $conf: no such file" >&2; rc=1; continue; }
    sed -i \
        -e 's/^\([[:space:]]*\)http2[[:space:]]\{1,\}on[[:space:]]*;/\1http2 off;/' \
        -e '/^[[:space:]]*listen[^;#]*[[:space:]]http2[[:space:];]/s/[[:space:]]http2\([[:space:];]\)/\1/' \
        "$conf"
    if left=$(h2_on "$conf"); then
        echo "nginx-h2-off: $conf still switches HTTP/2 on:" >&2
        echo "$left" >&2
        rc=1
    else
        echo "nginx $VER is vulnerable to CVE-2026-123007; HTTP/2 off in $conf"
    fi
done
exit $rc
