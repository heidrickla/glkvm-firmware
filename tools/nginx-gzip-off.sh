#!/bin/sh
# Disable Nginx response compression in the firmware's KVMD configs.
# GL.iNet sets gzip once at http scope, so both web listeners inherit it.
# A config with no gzip directive already has Nginx's default of off.
set -eu

[ "$#" -gt 0 ] || { echo "usage: $0 <conf> [<conf> ...]" >&2; exit 2; }
for conf in "$@"; do
    sed -i 's/^\([[:space:]]*gzip[[:space:]]\{1,\}\)on\([[:space:]]*;\)/\1off\2/' "$conf"
done
