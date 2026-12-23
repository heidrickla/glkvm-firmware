#!/bin/sh
# webui-extras.sh - add glkvm-extras.js to GL.iNet's web page, or take it out.
# apply-webui.sh runs it on the KVM; selftest.sh runs it on a copy.
#
#   webui-extras.sh install <glweb-dir> < glkvm-extras.js
#   webui-extras.sh remove  <glweb-dir>
#
# index.html gains one line and keeps every other, so nothing needs a backup.
# The line carries the script's hash: a browser fetches a changed script at once.
set -eu

MODE="${1:-}"
DIR="${2:-}"
INDEX="$DIR/index.html"
JS="$DIR/glkvm-extras.js"

die() { echo "ERROR: $*" >&2; exit 1; }

[ -f "$INDEX" ] || die "no $INDEX - not GL.iNet's web page?"

case "$MODE" in
  install)
    cat > "$JS.new"
    [ -s "$JS.new" ] || { rm -f "$JS.new"; die "got an empty script"; }
    hash=$(md5sum < "$JS.new" | cut -c1-8)
    line="      <script defer src=\"./glkvm-extras.js?v=$hash\"></script>"
    grep -v 'glkvm-extras\.js' "$INDEX" | sed "s|^\([[:space:]]*\)</head>|$line\n\1</head>|" > "$INDEX.new"
    if [ "$(grep -c 'glkvm-extras\.js' "$INDEX.new")" != 1 ]; then
        rm -f "$INDEX.new" "$JS.new"
        die "index.html does not have one line starting with </head>; the page is unchanged"
    fi
    chmod 644 "$INDEX.new" "$JS.new"
    mv "$JS.new" "$JS"
    mv "$INDEX.new" "$INDEX"
    echo "installed glkvm-extras.js ($hash)"
    ;;
  remove)
    grep -v 'glkvm-extras\.js' "$INDEX" > "$INDEX.new"
    chmod 644 "$INDEX.new"
    mv "$INDEX.new" "$INDEX"
    rm -f "$JS"
    echo "removed glkvm-extras.js"
    ;;
  *)
    die "usage: $0 install|remove <glweb-dir>"
    ;;
esac
