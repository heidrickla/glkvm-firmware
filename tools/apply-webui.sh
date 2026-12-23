#!/bin/sh
# apply-webui.sh - put webui/glkvm-extras.js on a Comet KVM, or take it off.
#
#   ./tools/apply-webui.sh <device-ip>
#   ./tools/apply-webui.sh <device-ip> --revert
#   ./tools/apply-webui.sh <device-ip> --status     current, old or absent
#
# The script adds phone gestures and the SSH switch to GL.iNet's page. No
# restart is needed; reload the page. A firmware flash restores the vendor page,
# and provision.sh adds the script again.
set -eu

IP="${1:-}"
MODE="${2:-}"

HERE="$(cd "$(dirname "$0")" && pwd)"
KEY="$HERE/../.ssh-glkvm/id_ed25519"
JS="$HERE/../webui/glkvm-extras.js"
GLWEB=/usr/share/kvmd/glweb

die() { echo "ERROR: $*" >&2; exit 1; }

[ -n "$IP" ] || die "usage: $0 <device-ip> [--revert|--status]"
echo "$IP" | grep -qE '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' \
  || die "'$IP' is not a bare IPv4 address (refusing hostnames - mDNS can hit the wrong unit)"
[ -f "$KEY" ] || die "device key missing: $KEY"

SSH="ssh -i $KEY -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 root@$IP"
REMOTE=/tmp/glkvm-webui-extras.sh

case "$MODE" in
  --status)
    want=$(tr -d '\r' < "$JS" | md5sum | cut -c1-8)
    have=$($SSH -n "sed -n 's/.*glkvm-extras\.js?v=\([0-9a-f]*\).*/\1/p' $GLWEB/index.html; [ ! -f $GLWEB/glkvm-extras.js ] || md5sum < $GLWEB/glkvm-extras.js | cut -c1-8")
    case "$have" in
        "$want
$want") echo current ;;
        "") echo absent ;;
        *)  echo old ;;
    esac
    ;;
  --revert)
    tr -d '\r' < "$HERE/webui-extras.sh" | $SSH "cat > $REMOTE"
    $SSH -n "sh $REMOTE remove $GLWEB; rc=\$?; rm -f $REMOTE; exit \$rc"
    ;;
  "")
    tr -d '\r' < "$HERE/webui-extras.sh" | $SSH "cat > $REMOTE"
    tr -d '\r' < "$JS" | $SSH "sh $REMOTE install $GLWEB; rc=\$?; rm -f $REMOTE; exit \$rc"
    ;;
  *)
    die "unknown mode: $MODE"
    ;;
esac
