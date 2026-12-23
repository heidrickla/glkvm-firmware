#!/bin/sh
# verify-gates.sh - prove selftest.sh's checks can actually fail.
#
#   ./tools/verify-gates.sh
#
# Exit 0 only if EVERY injected violation makes selftest fail, AND an
# unmodified copy still passes.
#
# WHY
#
# A gate that cannot fail is decoration, and every check that has failed in this
# estate failed silently: it could not fail, or it checked something weaker than
# its name, or it skipped and returned success, or it enumerated nothing and
# called that agreement. Watching selftest print PASS proves none of that.
#
# So this breaks each thing selftest claims to check, one at a time, and asserts
# selftest goes red. The clean-copy run at the end is the positive control: a
# suite that fails on everything is as useless as one that fails on nothing.
#
# Work happens on a COPY under a scratch directory. The real repo is never
# modified — an earlier version of this idea that patched files in place and
# restored them afterwards is one interrupted run away from leaving the repo
# broken.

set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"

WORK=$(mktemp -d 2>/dev/null) || WORK="${TMPDIR:-/tmp}/verify-gates.$$"
mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT INT TERM

FIRED=0
MISSED=0

reset_copy() {
    rm -rf "$WORK/tools" "$WORK/patches" "$WORK/carried" "$WORK/firmware" "$WORK/rootfs" "$WORK/webui"
    cp -r "$ROOT/carried" "$ROOT/rootfs" "$ROOT/webui" "$WORK/"
    cp -r "$ROOT/tools" "$WORK/tools"
    [ -d "$ROOT/patches" ] && cp -r "$ROOT/patches" "$WORK/patches"
    # fetch.sh and its hash list only; the images are gitignored and large.
    mkdir -p "$WORK/firmware"
    cp "$ROOT/firmware/fetch.sh" "$ROOT/firmware/SHA256SUMS" "$WORK/firmware/"
}

# expect_fail <description> ... command that breaks something ...
#
# The harness needs its own floor. A malformed sed leaves the copy untouched,
# selftest passes because nothing was broken, and that is indistinguishable
# from a gate that does not work — it already happened once here. So checksum
# the tree before and after and refuse to interpret a run where the injection
# changed nothing.
expect_fail() {
    _desc="$1"; shift
    reset_copy
    _before=$(find "$WORK/tools" "$WORK/patches" "$WORK/carried" "$WORK/firmware" "$WORK/rootfs" "$WORK/webui" -type f 2>/dev/null | sort | xargs md5sum 2>/dev/null | md5sum)
    "$@" >/dev/null 2>&1 || true
    _after=$(find "$WORK/tools" "$WORK/patches" "$WORK/carried" "$WORK/firmware" "$WORK/rootfs" "$WORK/webui" -type f 2>/dev/null | sort | xargs md5sum 2>/dev/null | md5sum)

    if [ "$_before" = "$_after" ]; then
        MISSED=$((MISSED + 1))
        printf '  \033[31mINJECTION DID NOTHING\033[0m  %s\n' "$_desc"
        printf '        the test is broken, not necessarily the gate\n'
        return
    fi

    if ( cd "$WORK" && ./tools/selftest.sh ) >"$WORK/out" 2>&1; then
        MISSED=$((MISSED + 1))
        printf '  \033[31mGATE DID NOT FIRE\033[0m  %s\n' "$_desc"
    else
        FIRED=$((FIRED + 1))
        printf '  \033[32mfired\033[0m  %s\n' "$_desc"
    fi
}

echo "=== injecting violations; each must make selftest fail ==="

# Enumeration floors. Without them a rename or a moved directory turns every
# loop into zero iterations, and zero assertions all pass.
expect_fail "floor: tool scripts disappear" \
    rm -f "$WORK/tools/msd.sh" "$WORK/tools/panel.sh" "$WORK/tools/drift.sh" "$WORK/tools/checkpoint.sh"
expect_fail "floor: patches/ is empty" \
    rm -rf "$WORK/patches"

# The three bugs that shipped silently, each now guarded.
# @ as the sed delimiter: the text being removed is itself full of | characters.
expect_fail "apply-module.sh stops stripping absolute paths" \
    sed -i 's@; s|\.\*/patches/||@@' "$WORK/tools/apply-module.sh"
expect_fail "drift.sh loses 'ssh -n' and eats its own loop input" \
    sed -i 's/ssh -n -i/ssh -i/' "$WORK/tools/drift.sh"
expect_fail "provision.sh goes back to discarding apply-module.sh output" \
    sed -i 's|if out=$("$HERE/apply-module.sh" "$IP" "$p" 2>&1 </dev/null); then|if "$HERE/apply-module.sh" "$IP" "$p" >/dev/null 2>\&1; then|' \
        "$WORK/tools/provision.sh"

# The override.yaml.example security assertion.
expect_fail "override.yaml.example stops stating kvmd.auth.enabled" \
    sed -i '/^    auth:$/,+2d' "$WORK/tools/override.yaml.example"

# kvmd.streamer.forever: true is the default since 2026-09-01; losing it
# silently takes the picture away from the classic UI and kvmd's OCR.
expect_fail "override.yaml.example loses kvmd.streamer.forever" \
    sed -i '/^    streamer:$/,+1d' "$WORK/tools/override.yaml.example"

# A duplicate top-level key silently replaces the first in kvmd's loader; on
# 2026-09-01 an appended second `kvmd:` block switched auth back on and looked
# like a firmware change. selftest must refuse the example in that state.
expect_fail "override.yaml.example gains a second top-level kvmd: block" \
    sh -c 'printf "\nkvmd:\n    streamer:\n        forever: true\n" >> "$1"' _ "$WORK/tools/override.yaml.example"

# Setup.
expect_fail "override.yaml.example loses the sign-in line's marker" \
    sed -i 's/  # sign-in$//' "$WORK/tools/override.yaml.example"
expect_fail "provision.sh changes a KVM with nobody to ask" \
    sed -i '/nobody to ask/d' "$WORK/tools/provision.sh"
expect_fail "a carried VNC file is missing" \
    rm -f "$WORK/carried/rm10-1.10.0/usr/lib/python3.12/site-packages/kvmd/apps/vnc/server.pyc"

# Downloads that end up re-signed with our key or baked into the image.
expect_fail "fetch.sh turns curl certificate checking off" \
    sed -i 's/curl -fL /curl -fkL /' "$WORK/firmware/fetch.sh"
expect_fail "fetch.sh moves a download into place without checking its hash" \
    sed -i 's/if verify "$2.part" "$2"; then/if true; then/' "$WORK/firmware/fetch.sh"
expect_fail "fetch.sh trusts an image already present" \
    sed -i 's/^        verify "$2"$/        true/' "$WORK/firmware/fetch.sh"
expect_fail "bake-image.sh stops checking the vendor image hash" \
    sed -i 's/ok "vendor image matches SHA256SUMS"/ok "vendor image present"/' "$WORK/tools/bake-image.sh"
expect_fail "ocr-fetch.py goes back to plain http" \
    sed -i 's#^MIRROR = "https://#MIRROR = "http://#' "$WORK/tools/ocr-fetch.py"
expect_fail "ocr-fetch.py skips the Release signature" \
    sed -i 's/^    verify_signature(release, fetch(f"{base}\/Release.gpg"))$/    pass/' "$WORK/tools/ocr-fetch.py"
expect_fail "ocr-fetch.py stops checking Packages.gz against Release" \
    sed -i 's/^            check_sha256(data, hashes.get(rel), url)$/            pass/' "$WORK/tools/ocr-fetch.py"
expect_fail "ocr-fetch.py stops checking .deb hashes" \
    sed -i 's/^    check_sha256(data, want, name)$/    pass/' "$WORK/tools/ocr-fetch.py"

# CVE-2026-123007: HTTP/2 stays off while nginx predates the fix.
expect_fail "nginx-h2-off.sh calls 1.31.8 fixed" \
    sed -i 's/"$_pat" -ge 9/"$_pat" -ge 8/' "$WORK/tools/nginx-h2-off.sh"
expect_fail "nginx-h2-off.sh forgets the 1.30.7 fix" \
    sed -i '/"$_min" -eq 30/d' "$WORK/tools/nginx-h2-off.sh"
expect_fail "nginx-h2-off.sh leaves http2 on" \
    sed -i "s|http2 off;/'|http2 on;/'|" "$WORK/tools/nginx-h2-off.sh"
expect_fail "nginx-h2-off.sh keeps the listen ... http2 flag" \
    sed -i '/^        -e .\/\^\[\[:space:\]\]\*listen/d' "$WORK/tools/nginx-h2-off.sh"
expect_fail "nginx-h2-off.sh stops checking what is left on" \
    sed -i 's/if left=$(h2_on "$conf"); then/if false; then/' "$WORK/tools/nginx-h2-off.sh"
expect_fail "nginx-h2-off.sh accepts an unreadable version" \
    sed -i 's/return 2 ;;/:;;/' "$WORK/tools/nginx-h2-off.sh"

# Behaviour of the patched modules, the SSH switch and the web page additions.
expect_fail "the WiFi API passes an address on unchecked" \
    sed -i '/data = _checked_static_config(data)/d' "$WORK/patches/kvmd/apps/kvmd/api/repeater.py"
expect_fail "a sleeping computer gets the automatic key release" \
    sed -i 's/may_wake = not isinstance(event, ClearEvent)/may_wake = True/' "$WORK/patches/kvmd/plugins/hid/otg/device.py"
expect_fail "a held-back release is never written" \
    sed -i 's/if retries > 0 and (may_wake or not self.__is_host_asleep())/if retries > 0 and may_wake/' "$WORK/patches/kvmd/plugins/hid/otg/device.py"
expect_fail "the SSH switch accepts a request another site can send" \
    sed -i 's/if req.content_type != "application\/json":/if False:/' "$WORK/patches/kvmd/apps/kvmd/api/export.py"
expect_fail "S50dropbear starts SSH although it is switched off" \
    sed -i '/^\t\treturn 0$/d' "$WORK/rootfs/etc/init.d/S50dropbear"
expect_fail "webui-extras.sh does not replace an older version" \
    sed -i 's/^    grep -v .* "$INDEX" | sed /    cat "$INDEX" | sed /' "$WORK/tools/webui-extras.sh"

# A commit with a Co-Authored-By trailer must be refused. The copy has no
# .git, so point selftest at a throwaway repo holding one such commit.
inject_trailer_commit() {
    rm -rf "$WORK/trailer-repo"
    git init -q "$WORK/trailer-repo" \
        && git -C "$WORK/trailer-repo" -c user.name=t -c user.email=t@t commit -q --allow-empty \
               -m "Some change" -m "Co-Authored-By: Someone <x@y>" \
        && printf '%s\n' "$WORK/trailer-repo" > "$WORK/tools/.selftest-gitdir"
}
expect_fail "a commit since the rule carries a Co-Authored-By trailer" inject_trailer_commit

echo
echo "=== positive control: an unmodified copy must still pass ==="
reset_copy
if ( cd "$WORK" && ./tools/selftest.sh ) >"$WORK/out" 2>&1; then
    echo "  clean copy passes - the suite is not simply failing on everything"
    CONTROL=0
else
    echo "  PROBLEM: clean copy FAILS. The suite is red regardless of input, so"
    echo "  none of the results above mean anything."
    sed 's/^/      /' "$WORK/out" | grep -E 'FAIL' | head -8 || true
    CONTROL=1
fi

echo
echo "=== $FIRED fired, $MISSED did not ==="
if [ "$MISSED" -gt 0 ] || [ "$CONTROL" -ne 0 ]; then
    echo "RESULT: FAILED"
    exit 1
fi
echo "RESULT: OK - every gate above has been watched failing"
exit 0
