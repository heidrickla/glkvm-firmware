#!/bin/sh
# provision.sh - bring a GL.iNet Comet Pro KVM (GL-RM10, firmware 1.10.x) to the
# documented working state. It asks for what it needs, shows every change and
# waits for a yes. Safe to run again: it keeps the answers already on the KVM.
#
#   Usage:  ./tools/provision.sh [<kvm-ip>] [options]
#   Undo:   ./tools/deprovision.sh <kvm-ip>
#
#   --sign-in on|off        the KVM's sign-in; without it, left as it is
#   --password-file <path>  file whose first line is the web password
#   --yes                   make the changes without asking
#   --force                 overwrite override.yaml even when the KVM carries
#                           settings the repo copy lacks (otherwise it stops)
#
# The web password is used once, to add this computer's SSH key through the
# KVM's own API. It is never stored, and never on a command line. That API
# replaces the KVM's whole key list, so the keys already there are read first
# and sent back with ours.
#
# WHAT THIS DOES
#   1. Classic PiKVM UI on :8888   (uncomments a server block GL.iNet ships disabled)
#   2. /etc/kvmd/override.yaml     (sign-in, permanent streamer, VNC settings)
#   3. Patched kvmd modules        (everything under patches/, via apply-module.sh),
#      firmware files (rootfs/) and the web page additions (webui/)
#   4. VNC autostart               (via GL.iNet's OWN user-scripts hook, see below)
#   5. Virtual media               (links mass storage into the USB gadget)
#
# WHY /etc/kvmd/user/scripts AND NOT /etc/init.d
#   rcS expands `for i in /etc/init.d/S??*` ONCE, at loop start — which happens
#   BEFORE S08overlayfs pivot_root's the writable overlay into place. So a
#   script dropped into /etc/init.d lives only in the overlay, is invisible to
#   that glob, and NEVER starts at boot. (It does get `stop` at shutdown, via
#   rcK, which runs with the overlay mounted — a confusing half-symptom.)
#
#   S99custom IS in the read-only base image, so rcS sees it, and it iterates
#   /etc/kvmd/user/scripts/S??* at its own runtime — long after the overlay is
#   up. That is the supported extension point. Verified by reboot.
#
# NOT INCLUDED — IPMI. `pyghmi` was later installed and the daemon did run, but
# the RAKP handshake proved unreliable, so IPMI is deliberately left off.
# Redfish supersedes it: 6 power actions over HTTPS instead of 4 over UDP, and
# it needs no extra daemon. See FINDINGS.md.
#
# NOT INCLUDED — the front panel (tools/panel.sh) and virtual media
# (tools/msd.sh). Both are on-demand tools, not boot state: the panel is owned
# by GL.iNet's gl_kvm_gui until you deliberately take it, and MSD holds no
# image by default. Neither belongs in a provisioning run.

set -eu
IP=""
SIGN_IN=""
PASSWORD_FILE=""
YES=no
FORCE=no
HERE="$(cd "$(dirname "$0")" && pwd)"
KEY="$HERE/../.ssh-glkvm/id_ed25519"

die() { echo "ERROR: $*" >&2; exit 1; }
ok()  { printf '  \033[32m✓\033[0m %s\n' "$*"; }
no()  { PROBLEMS=$((PROBLEMS + 1)); printf '  \033[31m✗\033[0m %s\n' "$*"; }
PROBLEMS=0

while [ $# -gt 0 ]; do
    case "$1" in
        --sign-in|--password-file) [ $# -ge 2 ] || die "$1 needs a value" ;;
    esac
    case "$1" in
        --sign-in)       SIGN_IN="$2"; shift
                         case "$SIGN_IN" in on|off) ;; *) die "--sign-in takes on or off" ;; esac ;;
        --password-file) PASSWORD_FILE="$2"; shift
                         [ -r "$PASSWORD_FILE" ] || die "cannot read the password file '$PASSWORD_FILE'" ;;
        --yes)           YES=yes ;;
        --force)         FORCE=yes ;;
        -*)              die "unknown option $1 (see the top of $0)" ;;
        *)               [ -z "$IP" ] || die "one KVM at a time: got '$IP' and '$1'"; IP="$1" ;;
    esac
    shift
done
[ -t 0 ] && ASK=yes || ASK=no
[ "$ASK" = yes ] || [ "$YES" = yes ] || die "nobody to ask here: add --yes to make the changes without questions"
for tool in ssh scp ssh-keygen curl python3; do
    command -v "$tool" >/dev/null 2>&1 || die "this needs '$tool'; install it and run again"
done

is_ip() { printf '%s\n' "$1" | grep -qE '^[0-9]{1,3}(\.[0-9]{1,3}){3}$'; }
while [ -z "$IP" ] && [ "$ASK" = yes ]; do
    printf "KVM's IP address (for example 192.168.1.50): "
    read -r IP || die "no address given"
    is_ip "$IP" || { echo "  '$IP' is not an IP address like 192.168.1.50"; IP=""; }
done
[ -n "$IP" ] || die "usage: $0 <kvm-ip>"
is_ip "$IP" || die "'$IP' is not a bare IPv4 address (refusing hostnames, which can reach the wrong unit)"

# One exit path. A failure on a KVM this run was the first to change is undone;
# on one that was already set up, an undo would remove more than this run did.
TMPD=$(mktemp -d) || die "mktemp failed"
STATE=unchanged      # unchanged, first (changing, never provisioned before), again, finished
KEEP_KEY=--keep-key
finish() {
    rc=$?
    trap - EXIT INT TERM
    [ "$ASK" = no ] || stty echo 2>/dev/null || true
    rm -rf "$TMPD"
    [ "$rc" -eq 0 ] && exit 0
    case "$STATE" in
        unchanged) echo "Nothing on the KVM was changed." >&2 ;;
        first)     echo "Putting the KVM back as it was ..." >&2
                   "$HERE/deprovision.sh" "$IP" $KEEP_KEY >&2 \
                       || echo "The KVM could not be put back; when it answers again, run: $HERE/deprovision.sh $IP" >&2 ;;
        again)     echo "The KVM is partly updated. Run this again to continue, or undo everything with: $HERE/deprovision.sh $IP" >&2 ;;
    esac
    exit "$rc"
}
trap finish EXIT
trap 'exit 130' INT TERM

# ---------------------------------------------------------------- the KVM's API
export no_proxy='*' NO_PROXY='*'   # the KVM is on this network, never behind a proxy
PASSWORD=""
# The password reaches curl on stdin as a config line, never as an argument.
api() {
    _path="$1"; shift
    if [ -n "$PASSWORD" ]; then
        printf 'header = "X-KVMD-User: admin"\nheader = "X-KVMD-Passwd: %s"\n' \
            "$(printf '%s' "$PASSWORD" | sed 's/[\\"]/\\&/g')"
    fi | curl -sk --max-time 20 -K - "$@" "https://$IP/api/$_path"
}
api_code() { api "$1" -o /dev/null -w '%{http_code}' || true; }
result()   { python3 -c 'import json, sys; print(json.load(sys.stdin)["result"][sys.argv[1]])' "$1" 2>/dev/null; }

echo "=== checking $IP (nothing is changed yet) ==="
case "$(api init/is_inited | result is_inited)" in
    True)  ;;
    False) die "this KVM has no password yet. Open https://$IP/ in a browser, choose one, then run this again." ;;
    *)     die "no GL.iNet KVM answers at https://$IP/. Check the address and that the KVM is on." ;;
esac
case "$(api_code auth/check)" in
    200)     SIGN_IN_NOW=off ;;
    401|403) SIGN_IN_NOW=on ;;
    *)       die "the KVM at $IP did not answer a sign-in check. Wait a minute and run this again." ;;
esac

SSH_OPTS="-i $KEY -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=30 -o StrictHostKeyChecking=accept-new"
SSH="ssh $SSH_OPTS root@$IP"
SCP="scp -q $SSH_OPTS"
HAVE_SHELL=no
if [ -f "$KEY" ]; then
    if $SSH -n true 2>"$TMPD/ssh.err"; then
        HAVE_SHELL=yes
    elif grep -q "HOST IDENTIFICATION HAS CHANGED" "$TMPD/ssh.err"; then
        die "the KVM at $IP is not the one this computer knew, or it was reset or flashed since. If that is expected, run 'ssh-keygen -R $IP' and then this again."
    fi
fi

# Without a working key, the web password is needed once.
if [ "$HAVE_SHELL" = no ] && [ "$SIGN_IN_NOW" = on ]; then
    [ -z "$PASSWORD_FILE" ] || PASSWORD=$(head -n 1 "$PASSWORD_FILE" | tr -d '\r\n')
    tries=0
    while :; do
        if [ -z "$PASSWORD_FILE" ]; then
            [ "$ASK" = yes ] || die "this KVM needs its web password once: add --password-file <path>"
            stty -echo
            printf "KVM's web password (hidden, used once to add an SSH key): "
            IFS= read -r PASSWORD || true
            stty echo; echo
        fi
        [ -z "$PASSWORD" ] || [ "$(api_code auth/check)" != 200 ] || break
        tries=$((tries + 1))
        [ -z "$PASSWORD_FILE" ] && [ "$tries" -lt 3 ] \
            || die "the KVM refused the password. With two-factor sign-in on, add the 6-digit code right after the password."
        echo "  the KVM refused it; try again"
    done
    ok "password accepted"
fi

KEYS_READ=yes
if [ "$HAVE_SHELL" = yes ]; then
    $SSH -n cat /etc/version > "$TMPD/version" || die "could not read the KVM's firmware version"
    MODEL=$(sed -n 's/^RK_MODEL=//p' "$TMPD/version"); VER=$(sed -n 's/^RK_VERSION=//p' "$TMPD/version")
else
    api upgrade/version > "$TMPD/version" || true
    MODEL=$(result model < "$TMPD/version" || true); VER=$(result version < "$TMPD/version" || true)
    api system/ssh_key | result ssh_key > "$TMPD/keys" || KEYS_READ=no
fi
[ "$MODEL" = RM10 ] || die "this is a '${MODEL:-unknown}' KVM; this setup is for the Comet Pro (RM10) only"
case "$VER" in
    V1.10.*) ok "Comet Pro (RM10), firmware $VER" ;;
    *) die "this KVM runs firmware '${VER:-unknown}' and this setup needs 1.10.x. Change its firmware on its own web page, then run this again." ;;
esac

# ---------------------------------------------------------------- the one choice
if [ -z "$SIGN_IN" ]; then
    SIGN_IN=$SIGN_IN_NOW
    if [ "$SIGN_IN_NOW" = on ] && [ "$YES" = no ]; then
        echo
        echo "Without the sign-in, anyone on your network can see the screen, type and press power."
        printf "Keep the KVM's sign-in on? [Y/n] "
        read -r answer || die "no answer"
        case "$answer" in [Nn]*) SIGN_IN=off ;; esac
    fi
fi

# ---------------------------------------------------------------- the plan
echo
echo "This will change the KVM at $IP:"
if [ "$HAVE_SHELL" = no ] && [ "$KEYS_READ" = no ]; then
    echo "  - SSH: add this computer's key. The KVM did not list its keys, so any key already there is REPLACED"
elif [ "$HAVE_SHELL" = no ]; then
    echo "  - SSH: add this computer's key; keys already there stay ($(grep -c '[^[:space:]]' "$TMPD/keys" || true) found)"
fi
if [ "$SIGN_IN" = "$SIGN_IN_NOW" ]; then
    echo "  - sign-in: $SIGN_IN, as it is now"
else
    echo "  - sign-in: turned $SIGN_IN (it is $SIGN_IN_NOW now)"
fi
cat <<EOF
  - web: the classic PiKVM page on port 8888, beside GL.iNet's own page
  - web: HTTP/2 off while the KVM's nginx has the CVE-2026-123007 hole
  - settings (/etc/kvmd/override.yaml): picture always on, up to 20 Mbit/s video, virtual media
  - VNC server on port 5900, started at every boot
  - fixes to GL.iNet's kvmd and USB reset script
The KVM's web page drops for about a minute, and the attached computer sees its USB reconnect.
GL.iNet's files are kept on the KVM. To put them back: $HERE/deprovision.sh $IP
EOF
if [ "$YES" = no ]; then
    printf "Make these changes? [y/N] "
    read -r answer || die "no answer"
    case "$answer" in [Yy]*) ;; *) echo "Nothing on the KVM was changed."; exit 0 ;; esac
fi

# ---------------------------------------------------------------- SSH key
echo
echo "=== provisioning $IP ==="
if [ "$HAVE_SHELL" = no ]; then
    if [ ! -f "$KEY" ]; then
        mkdir -p "$(dirname "$KEY")" && chmod 700 "$(dirname "$KEY")"
        ssh-keygen -q -t ed25519 -N "" -C glkvm-firmware -f "$KEY" || die "could not make an SSH key at $KEY"
    fi
    { grep '[^[:space:]]' "$TMPD/keys" || true; cat "$KEY.pub"; } > "$TMPD/newkeys"
    if [ "$(api system/ssh_key --data-binary "@$TMPD/newkeys" | result success)" != True ] || ! $SSH -n true; then
        [ "$KEYS_READ" = no ] || api system/ssh_key --data-binary "@$TMPD/keys" >/dev/null || true
        die "the KVM did not take the SSH key"
    fi
    KEEP_KEY=""
    STATE=first
    ok "SSH key added"
fi
PASSWORD=""

# The .orig copy is what an earlier run leaves behind and deprovision.sh removes.
if $SSH -n '[ -f /etc/kvmd/override.yaml.orig ]'; then PRIOR=again; else PRIOR=first; fi

# The new override.yaml, and what the KVM's own holds that it would lose.
sed "s/enabled: true  # sign-in\$/enabled: $([ "$SIGN_IN" = on ] && echo true || echo false)  # sign-in/" \
    "$HERE/override.yaml.example" > "$TMPD/override.yaml"
$SSH -n 'cat /etc/kvmd/override.yaml' > "$TMPD/device.yaml" || die "could not read the KVM's override.yaml"
strip() { sed 's/#.*$//; s/[[:space:]]*$//' "$1" | grep -v '^$' | sort -u; }
strip "$TMPD/device.yaml" > "$TMPD/device.txt" || true
{ strip "$TMPD/override.yaml"; echo "        enabled: true"; echo "        enabled: false"; } | sort -u > "$TMPD/new.txt"
LOST=$(comm -23 "$TMPD/device.txt" "$TMPD/new.txt")
if [ -n "$LOST" ] && [ "$FORCE" = no ]; then
    echo "The KVM's /etc/kvmd/override.yaml has settings this setup would remove:"
    printf '%s\n' "$LOST" | sed 's/^/      /'
    die "stopping so they are not lost. Add them to tools/override.yaml.example, or run this again with --force to drop them."
fi

# wait_for <seconds> <command...>
wait_for() {
    _left="$1"; shift
    until "$@"; do
        [ "$_left" -gt 0 ] || return 1
        _left=$((_left - 3)); sleep 3
    done
}
kvmd_answers() { [ "$(api_code auth/check)" = "$1" ]; }
vnc_listens()  { $SSH -n 'netstat -ltn 2>/dev/null | grep -q ":5900"'; }

# Set just before the first change, which a failure from here on undoes.
STATE=$PRIOR

# ---------------------------------------------------------------- 1. classic UI
echo
echo "[1/5] classic PiKVM UI on :8888"
if $SSH 'grep -qE "^[[:space:]]*listen[[:space:]]+8888" /etc/kvmd/nginx-kvmd.conf'; then
    ok "already enabled"
else
    "$HERE/enable_classic_ui.sh" "$IP" >/dev/null || die "enable_classic_ui.sh failed"
    $SSH 'grep -qE "^[[:space:]]*listen[[:space:]]+8888" /etc/kvmd/nginx-kvmd.conf' \
        && ok "enabled" || die "8888 still not live after enable_classic_ui.sh"
fi

# HTTP/2 stays off while the unit's nginx predates the CVE-2026-123007 fix.
# nginx-h2-off.sh leaves a fixed nginx alone. The live
# config is nginx-kvmd.conf as is; the .mako is changed too so nothing that
# renders it brings HTTP/2 back.
NGX_VER=$($SSH 'nginx -v 2>&1' | sed -n 's|.*nginx/\([0-9][0-9.]*\).*|\1|p')
[ -n "$NGX_VER" ] || die "could not read the nginx version"
if sh "$HERE/nginx-h2-off.sh" --fixed "$NGX_VER"; then
    ok "nginx $NGX_VER has the CVE-2026-123007 fix; HTTP/2 left as configured"
else
    $SSH 'for f in /etc/kvmd/nginx-kvmd.conf /etc/kvmd/nginx/nginx.conf.mako; do [ -f "$f.pre-h2off" ] || cp -p "$f" "$f.pre-h2off"; done' \
        || die "could not keep the pre-change nginx configs"
    $SSH "sh -s -- $NGX_VER /etc/kvmd/nginx-kvmd.conf /etc/kvmd/nginx/nginx.conf.mako" < "$HERE/nginx-h2-off.sh" \
        || die "nginx-h2-off.sh left HTTP/2 on"
    if $SSH '/usr/sbin/nginx -t -p /etc/kvmd/nginx -c /etc/kvmd/nginx-kvmd.conf -g "pid /run/kvmd/nginx.pid; user root;"' >/dev/null 2>&1; then
        $SSH 'kill -HUP "$(cat /run/kvmd/nginx.pid)"' || die "nginx did not take the reload signal"
        ok "nginx $NGX_VER (vulnerable): HTTP/2 off, reloaded; pre-change configs kept as *.pre-h2off"
    else
        $SSH 'for f in /etc/kvmd/nginx-kvmd.conf /etc/kvmd/nginx/nginx.conf.mako; do cp -p "$f.pre-h2off" "$f"; done'
        die "nginx -t failed after the HTTP/2 edit; configs restored"
    fi
fi

# ---------------------------------------------------------------- 2. override
echo
echo "[2/5] /etc/kvmd/override.yaml"

$SSH -n 'cd /etc/kvmd && { [ -f override.yaml.orig ] || cp -p override.yaml override.yaml.orig; } && cp -p override.yaml override.yaml.before'
$SCP "$TMPD/override.yaml" "root@$IP:/etc/kvmd/override.yaml"
if $SSH -n 'kvmd --dump-config >/dev/null 2>&1'; then
    $SSH -n 'rm -f /etc/kvmd/override.yaml.before'
    ok "installed and validates (kvmd --dump-config exit 0); sign-in $SIGN_IN"
else
    $SSH -n 'mv /etc/kvmd/override.yaml.before /etc/kvmd/override.yaml'
    die "the new override.yaml FAILED validation; the KVM has its previous one again"
fi

# ---------------------------------------------------------------- 3. patches
echo
echo "[3/5] patched kvmd modules"
# GL.iNet dropped kvmd's VNC app after 1.10.0. carried/ holds their own files,
# hash-listed beside the tree; they go on only where the firmware has none, with
# a marker so deprovision.sh knows to take them off again.
VNC_APP=/usr/lib/python3.12/site-packages/kvmd/apps/vnc
if $SSH -n '[ -x /usr/bin/kvmd-vnc ]'; then
    ok "this firmware has the VNC app"
else
    grep -v ipmi "$HERE/../carried/rm10-1.10.0.sha256" > "$TMPD/carried.sha256"
    sed 's/^[0-9a-f]*  //' "$TMPD/carried.sha256" > "$TMPD/carried.list"
    tar -C "$HERE/../carried/rm10-1.10.0" -cf - -T "$TMPD/carried.list" \
        | $SSH "mkdir -p $VNC_APP && touch $VNC_APP/.glkvm-carried && tar -xof - -C /" \
        && $SSH "cd / && chmod 755 usr/bin/kvmd-vnc && sha256sum -c - >/dev/null" < "$TMPD/carried.sha256" \
        || die "the VNC app did not install intact"
    ok "VNC app installed ($(grep -c '' "$TMPD/carried.list") files GL.iNet's 1.10.0 had)"
fi

# Everything under patches/ mirrors the site-packages tree. apply-module.sh
# keeps the vendor .pyc as .pyc.orig the FIRST time only, so re-running this
# whole script cannot lose the original or stack patches on patches.
PATCHED=0
FAILED=0
if [ -d "$HERE/../patches" ]; then
    # `find | while read` would run the loop in a subshell and lose the
    # counters, so drive it from a here-doc-free for over a newline-safe list.
    PATCH_LIST=$(find "$HERE/../patches" -name '*.py' 2>/dev/null | sort)
    if [ -z "$PATCH_LIST" ]; then
        ok "no patches to apply"
    else
        # NEVER discard apply-module.sh's output. Suppressing it is how the
        # absolute-path bug stayed invisible: every module reported "applied"
        # while writing a junk .pyc tree into site-packages and patching
        # nothing. On failure the tool's own diagnosis is the only clue there
        # is, so print it.
        #
        # Iterate with read, not `for p in $PATCH_LIST` under a changed IFS —
        # that idiom breaks unquoted command expansion inside the loop body.
        # Which firmware is this? patches/MANIFEST says which patches apply to
        # which VERSION. After .15 moved from 1.8.1 to 1.10.0, two of the three
        # patches became unnecessary (1.10.0 registers health itself), and
        # applying them anyway would put .orig markers on modules that were
        # never wrong. A patch absent from the manifest applies everywhere.
        DEV_VERSION=$($SSH 'grep -E "^VERSION=" /etc/os-release | cut -d= -f2 | tr -d "\"\r\n"' 2>/dev/null || echo unknown)
        echo "      firmware: $DEV_VERSION"
        printf '%s\n' "$PATCH_LIST" > "$TMPD/patchlist"
        while IFS= read -r p; do
            [ -n "$p" ] || continue
            rel=$(printf '%s' "$p" | sed 's|.*/patches/||')
            glob=$(awk -v r="$rel" '$1 == r { print $2; exit }' "$HERE/../patches/MANIFEST" 2>/dev/null)
            [ -n "$glob" ] || glob='*'
            # shellcheck disable=SC2254  # the glob is meant to expand as a pattern
            case "$DEV_VERSION" in
                $glob) ;;
                *) ok "skipped $rel (manifest: applies to $glob, not this firmware)"; continue ;;
            esac
            # </dev/null is load-bearing: apply-module.sh runs ssh, ssh reads
            # stdin by default, and stdin here IS the patch list. Without it
            # the first module consumes the rest of the loop's input and the
            # run reports success having applied exactly one of them.
            if out=$("$HERE/apply-module.sh" "$IP" "$p" 2>&1 </dev/null); then
                PATCHED=$((PATCHED + 1)); ok "applied $rel"
            else
                FAILED=$((FAILED + 1)); no "FAILED $rel"
                printf '%s\n' "$out" | sed 's/^/          /' | head -12
            fi
        done < "$TMPD/patchlist"
    fi
else
    ok "no patches/ directory"
fi
[ "$FAILED" -eq 0 ] || die "$FAILED module(s) failed to apply — device left running the vendor originals for those"

if [ "$PATCHED" -gt 0 ]; then
    # One restart covers the whole batch AND picks up the override.yaml from
    # step 2, which otherwise would not take effect until a reboot.
    echo "      restarting kvmd to load them ..."
    $SSH -n '/etc/init.d/S98kvmd restart >/dev/null 2>&1 || true'
    sleep 3
    want=401; [ "$SIGN_IN" = off ] && want=200
    wait_for 90 kvmd_answers "$want" || die "kvmd did not come back after the restart with sign-in $SIGN_IN"
    ok "kvmd is back; sign-in $SIGN_IN"
fi

# Firmware files outside kvmd live under rootfs/. apply-file.sh keeps the vendor
# copy as .orig the first time only and refuses a vendor file the patch was not
# made from, so a new firmware fails here loudly instead of running a stale patch.
if [ -d "$HERE/../rootfs" ]; then
    echo "      firmware files (rootfs/)"
    find "$HERE/../rootfs" -type f | sort > "$TMPD/rootfslist"
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        rel=$(printf '%s' "$f" | sed 's|.*/rootfs/|rootfs/|')
        if out=$("$HERE/apply-file.sh" "$IP" "$rel" 2>&1 </dev/null); then
            ok "installed $rel"
        else
            FAILED=$((FAILED + 1)); no "FAILED $rel"
            printf '%s\n' "$out" | sed 's/^/          /' | head -6
        fi
    done < "$TMPD/rootfslist"
    [ "$FAILED" -eq 0 ] || die "$FAILED file(s) failed to apply — the device keeps the vendor copy for those"
fi

# GL.iNet's 1.11.0 beta leaves SSH off when this file is missing.
$SSH -n '[ -f /etc/kvmd/user/ssh.conf ] || { mkdir -p /etc/kvmd/user && echo enabled=1 > /etc/kvmd/user/ssh.conf; }'

if out=$("$HERE/apply-webui.sh" "$IP" 2>&1 </dev/null); then
    ok "web page: phone gestures and the SSH switch"
else
    no "web page additions failed"
    printf '%s\n' "$out" | sed 's/^/          /' | head -6
fi

# ---------------------------------------------------------------- 4. VNC
echo
echo "[4/5] VNC server (autostart via /etc/kvmd/user/scripts)"
$SSH -n 'mkdir -p /etc/kvmd/user/scripts'
$SCP "$HERE/S99kvmd-vnc" "root@$IP:/etc/kvmd/user/scripts/"
$SSH -n 'chmod +x /etc/kvmd/user/scripts/S99kvmd-vnc
      # A copy in /etc/init.d can never autostart (see header), so remove any.
      [ -e /etc/init.d/S99kvmd-vnc ] && { /etc/init.d/S99kvmd-vnc stop >/dev/null 2>&1 || true; rm -f /etc/init.d/S99kvmd-vnc; }
      mkdir -p /etc/kvmd/user && touch /etc/kvmd/user/vnc.enable
      /etc/kvmd/user/scripts/S99kvmd-vnc restart >/dev/null 2>&1 || true'
wait_for 60 vnc_listens \
    && ok "running and listening on 5900" \
    || no "5900 not listening; check: $SSH '/etc/kvmd/user/scripts/S99kvmd-vnc status'"

# ---------------------------------------------------------------- 5. msd gadget
echo
echo "[5/5] mass-storage functions in the USB gadget"
# Firmware 1.10.0 defaults otg.devices.msd.enabled to false, so kvmd-otg
# creates mass_storage.0/.1 at boot but never links them into configs/b.1 and
# /api/msd reports online: false. override.yaml carries the boot-time fix; this
# links them NOW so the unit does not need a reboot to have virtual media.
# kvmd-otgconf unbinds and rebinds the UDC to do it: the attached host sees a
# brief USB re-enumeration, the same as plugging the cable.
if $SSH 'command -v kvmd-otgconf >/dev/null 2>&1'; then
    MISSING=$($SSH 'kvmd-otgconf --list-functions 2>/dev/null | awk "/^- mass_storage/{print \$2}"' | tr '\r\n' '  ')
    if [ -n "$(printf '%s' "$MISSING" | tr -d ' ')" ]; then
        # shellcheck disable=SC2086  # MISSING is a deliberate word list
        $SSH "kvmd-otgconf --enable-function $MISSING >/dev/null 2>&1"
        sleep 3
        STILL=$($SSH 'kvmd-otgconf --list-functions 2>/dev/null | awk "/^- mass_storage/{print \$2}"' | tr -d '\r\n ')
        [ -z "$STILL" ] && ok "enabled:$MISSING" || no "still disabled: $STILL"
    else
        ok "already linked into the gadget"
    fi
else
    ok "no kvmd-otgconf on this firmware (1.8.1 links MSD by default)"
fi

$SSH sync

# ---------------------------------------------------------------- verify
echo
echo "=== verification ==="
for spec in "443  Vue UI:https://$IP/" "8888 classic:https://$IP:8888/login/"; do
    code=$(curl -sk --max-time 10 -o /dev/null -w '%{http_code}' "${spec#*:}" 2>/dev/null || echo 000)
    [ "$code" = "200" ] && ok "${spec%%:*}  HTTP $code" || no "${spec%%:*}  HTTP $code"
done
banner=$(python3 "$HERE/rfb-banner.py" "$IP" || true)
case "$banner" in
    RFB*) ok "5900 VNC    $banner" ;;
    *)    no "5900 VNC    no RFB banner" ;;
esac

STATE=finished
[ "$PROBLEMS" -eq 0 ] || die "finished, but $PROBLEMS check(s) marked ✗ above failed. Run this again, or undo everything with: $HERE/deprovision.sh $IP"

cat <<EOF

=== done ===
  GL.iNet UI      https://$IP/
  classic PiKVM   https://$IP:8888/
  VNC             $IP:5900   (sign in as admin with the web password)

  Undo everything: $HERE/deprovision.sh $IP
EOF
