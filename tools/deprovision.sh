#!/bin/sh
# deprovision.sh — revert everything provision.sh did, on one unit.
#
#   Usage:  ./tools/deprovision.sh <device-ip> [--keep-key]
#
# Restores the nginx configs and override.yaml (the sign-in with it) from the
# backups the provisioning took, stops and removes the VNC hook and app, reverts
# every patched kvmd module and firmware file to the vendor's, and (unless
# --keep-key) removes our SSH key and no other. Idempotent: safe to re-run.
# Exits 1 when something could not be put back.
#
# It does NOT touch anything else on the device. In particular it leaves MSD
# images, the front panel and the WoL list alone — those are on-demand state,
# not things provisioning created. The virtual-media link in the USB gadget
# goes at the KVM's next restart.

set -eu
IP="${1:-}"
KEEP_KEY="${2:-}"
HERE="$(cd "$(dirname "$0")" && pwd)"
KEY="$HERE/../.ssh-glkvm/id_ed25519"
PUB="$HERE/../.ssh-glkvm/id_ed25519.pub"

die() { echo "ERROR: $*" >&2; exit 1; }
ok()  { printf '  \033[32m✓\033[0m %s\n' "$*"; }
skip(){ printf '  - %s\n' "$*"; }
bad() { PROBLEMS=$((PROBLEMS + 1)); printf '  ! %s\n' "$*"; }
PROBLEMS=0
RESTART=no

[ -n "$IP" ] || die "usage: $0 <device-ip> [--keep-key]"
echo "$IP" | grep -qE '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' || die "'$IP' is not a bare IPv4 address"

if [ -f "$KEY" ]; then
    SSH="ssh -i $KEY -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=accept-new root@$IP"
else
    SSH="ssh -o BatchMode=yes root@$IP"
fi

echo "=== deprovisioning $IP ==="
$SSH true 2>/dev/null || die "cannot sign in to $IP with this repository's key. If it was undone before, the key is gone and nothing is left to undo."

echo
echo "[1/5] VNC"
$SSH '
if [ -e /etc/kvmd/user/scripts/S99kvmd-vnc ]; then
    /etc/kvmd/user/scripts/S99kvmd-vnc stop >/dev/null 2>&1 || true
    rm -f /etc/kvmd/user/scripts/S99kvmd-vnc
    echo "  removed user-scripts hook"
else
    echo "  - no user-scripts hook"
fi
[ -e /etc/init.d/S99kvmd-vnc ] && { /etc/init.d/S99kvmd-vnc stop >/dev/null 2>&1 || true; rm -f /etc/init.d/S99kvmd-vnc; echo "  removed stray /etc/init.d copy"; } || true
rm -f /etc/kvmd/user/vnc.enable
# only remove the dir if WE created it and it is now empty
rmdir /etc/kvmd/user/scripts 2>/dev/null || true
'
$SSH 'netstat -ltn 2>/dev/null | grep -q ":5900"' && bad "5900 still listening" || ok "5900 closed"
VNC_APP=/usr/lib/python3.12/site-packages/kvmd/apps/vnc
if $SSH "[ -f $VNC_APP/.glkvm-carried ]"; then
    $SSH "rm -rf $VNC_APP /usr/bin/kvmd-vnc" && ok "VNC app removed (this firmware ships none)"
fi

echo
echo "[2/5] override.yaml"
if $SSH '[ -f /etc/kvmd/override.yaml.orig ]'; then
    $SSH 'cp /etc/kvmd/override.yaml.orig /etc/kvmd/override.yaml && rm -f /etc/kvmd/override.yaml.orig'
    $SSH 'kvmd --dump-config >/dev/null 2>&1' && ok "restored, validates" || bad "restored but validation failed"
    RESTART=yes
else
    skip "no .orig backup — leaving as-is"
fi

echo
echo "[3/5] classic UI on 8888"
if $SSH '[ -f /etc/kvmd/nginx-kvmd.conf.orig ]'; then
    "$HERE/enable_classic_ui.sh" "$IP" --revert >/dev/null 2>&1 || true
    if $SSH 'grep -qE "^[[:space:]]*listen[[:space:]]+8888" /etc/kvmd/nginx-kvmd.conf'; then
        bad "8888 still enabled"
    else
        # .orig predates every edit to nginx-kvmd.conf; the template has its own copy.
        $SSH 'cd /etc/kvmd && rm -f nginx-kvmd.conf.orig nginx-kvmd.conf.pre-h2off
              [ ! -f nginx/nginx.conf.mako.pre-h2off ] || mv nginx/nginx.conf.mako.pre-h2off nginx/nginx.conf.mako'
        ok "reverted"
    fi
else
    skip "no .orig backup — leaving as-is"
fi

echo
echo "[4/5] patched kvmd modules"
# apply-module.sh --revert restores the vendor .pyc from the .pyc.orig it saved,
# or deletes the file outright for a module the vendor image never had. A module
# that was never applied has no marker and simply reports nothing to revert, so
# failures here are expected and not fatal.
REVERTED=0
if [ -d "$HERE/../patches" ]; then
    TMPL=$(mktemp 2>/dev/null || echo "/tmp/deprov.$$")
    find "$HERE/../patches" -name '*.py' 2>/dev/null | sort > "$TMPL"
    # read loop, not `for x in $LIST` under a changed IFS; and </dev/null on
    # the call because apply-module.sh runs ssh, which would otherwise eat the
    # rest of this list and leave later modules silently un-reverted.
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        rel=$(printf '%s' "$p" | sed 's|.*/patches/||')
        if "$HERE/apply-module.sh" "$IP" "$p" --revert >/dev/null 2>&1 </dev/null; then
            REVERTED=$((REVERTED + 1)); ok "reverted $rel"
        else
            skip "$rel — not applied"
        fi
    done < "$TMPL"
    rm -f "$TMPL"
    # "Not applied" and a dropped connection look the same above; this tells them apart.
    LEFT=$($SSH 'find /usr/lib/python3.12/site-packages/kvmd \( -name "*.pyc.orig" -o -name "*.pyc.absent" \) | wc -l' || echo unknown)
    [ "$LEFT" = 0 ] || bad "$LEFT patched module(s) still in place"
else
    skip "no patches/ directory"
fi

if [ "$REVERTED" -gt 0 ] || [ "$RESTART" = yes ]; then
    echo "      restarting kvmd ..."
    $SSH '/etc/init.d/S98kvmd restart >/dev/null 2>&1 || true'
    sleep 3
    LEFT=30
    until case "$(curl --noproxy '*' -sk --max-time 10 -o /dev/null -w '%{http_code}' "https://$IP/api/auth/check")" in
              200|401|403) true ;; *) false ;; esac; do
        LEFT=$((LEFT - 1)); [ "$LEFT" -gt 0 ] || break
        sleep 3
    done
    [ "$LEFT" -gt 0 ] \
        && ok "kvmd answers on the vendor modules" \
        || bad "kvmd does not answer; restore from a checkpoint"
fi

echo
echo "[5/5] firmware files"
for f in $(cd "$HERE/.." && find rootfs -type f | sort); do
    if $SSH "[ -f '/${f#rootfs/}.orig' ]"; then
        "$HERE/apply-file.sh" "$IP" "$f" --revert >/dev/null && ok "reverted $f" || bad "could not revert $f"
    else
        skip "$f: not applied"
    fi
done

if [ "$("$HERE/apply-webui.sh" "$IP" --status </dev/null || echo unknown)" = absent ]; then
    skip "web page additions: not applied"
else
    "$HERE/apply-webui.sh" "$IP" --revert >/dev/null </dev/null \
        && ok "removed the web page additions" || bad "could not remove the web page additions"
fi

if [ "$KEEP_KEY" = "--keep-key" ]; then
    echo
    skip "SSH key kept (--keep-key)"
else
    echo
    echo "[extra] SSH key"
    if [ -f "$PUB" ]; then
        FP=$(awk '{print $2}' "$PUB")
        $SSH "if [ -f /root/.ssh/authorized_keys ]; then
                  grep -vF '$FP' /root/.ssh/authorized_keys > /tmp/ak.new 2>/dev/null || true
                  mv /tmp/ak.new /root/.ssh/authorized_keys
                  chmod 600 /root/.ssh/authorized_keys
                  echo '  removed our key from authorized_keys'
              fi" || true
        echo "  (this was the LAST step — further ssh to $IP will now fail)"
    else
        skip "no local public key to match"
    fi
fi

$SSH sync 2>/dev/null || true
echo
[ "$PROBLEMS" -eq 0 ] || die "$PROBLEMS thing(s) marked ! above could not be put back"
echo "=== done ==="
