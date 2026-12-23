#!/bin/sh
# selftest.sh - validate this repo's tooling. Runs in CI and locally.
#
#   ./tools/selftest.sh                     # offline checks only
#   ./tools/selftest.sh --with-device <ip>  # adds live read-only checks
#
# EXIT 0 only when every check PASSED or was explicitly, loudly SKIPPED for a
# reason printed in the output. Any FAIL exits 1.
#
# WHY THIS EXISTS, and why it is noisy on purpose
#
# The bugs that actually cost time in this repo were all SILENT:
#
#   * provision.sh called apply-module.sh with `>/dev/null 2>&1`, so when it
#     passed an absolute path that the destination logic could not strip, every
#     module "succeeded" while writing a junk .pyc tree into site-packages and
#     patching nothing. Green output, zero effect.
#   * drift.sh iterated with `for x in $LIST` under `IFS=$'\n'`, which stops an
#     unquoted $SSH from word-splitting. Every remote probe failed identically,
#     which the script cheerfully rendered as "could not determine state" for
#     all three modules -- indistinguishable from a real OTA revert.
#   * ssh inside a `while read` loop ate the loop's stdin, so only the first
#     item was ever checked and the run still reported success.
#
# The common thread is not a logic error, it is suppressed output plus a
# success-shaped result. So: this script never hides a command's stderr, and a
# check that cannot run says SKIP loudly rather than quietly counting as a pass.
# A silent green is treated as a bug in the test, not a property of the code.

set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"

DEVICE=""
CI=0
while [ $# -gt 0 ]; do
    case "$1" in
        --with-device) DEVICE="${2:-}"; shift 2 ;;
        --ci)          CI=1; shift ;;
        *)             shift ;;
    esac
done

PASS=0; FAIL=0; SKIP=0

pass() { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m  %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m  %s\n' "$*"; }

# skip <message> [structural]
#
# A skipped check is an UNVERIFIED check. Under --ci that is a failure, because
# a pipeline can install whatever the check needs — letting it skip turns the
# build green while proving nothing, which is the exact failure mode this
# script exists to prevent.
#
# Pass "structural" for the two skips CI genuinely cannot resolve: build
# artifacts are gitignored, and there is no KVM on a GitHub runner. Those stay
# skips even under --ci, and are still printed.
skip() {
    _msg="$1"; _kind="${2:-}"
    if [ "$CI" = "1" ] && [ "$_kind" != "structural" ]; then
        FAIL=$((FAIL + 1))
        printf '  \033[31mFAIL\033[0m  (skip not allowed under --ci) %s\n' "$_msg"
    else
        SKIP=$((SKIP + 1)); printf '  \033[33mSKIP\033[0m  %s\n' "$_msg"
    fi
}
head_() { printf '\n\033[1m%s\033[0m\n' "$*"; }

# Private scratch. NOT a fixed /tmp path: those are shared between sessions, so
# two runs stamp on each other and the loser silently reads the winner's data.
TMPD=$(mktemp -d 2>/dev/null) || TMPD="${TMPDIR:-/tmp}/selftest.$$"
mkdir -p "$TMPD"
trap 'rm -rf "$TMPD"' EXIT INT TERM

# floor <label> <count> <minimum>
#
# An enumerating check that finds nothing passes vacuously: `for f in *.sh`
# after a rename or a moved directory iterates zero times and every assertion
# inside it is trivially satisfied. 0 == 0 counts as agreement. So every
# enumeration states how many items it MUST have found.
floor() {
    _label="$1"; _count="$2"; _min="$3"
    if [ "$_count" -lt "$_min" ]; then
        fail "$_label: found $_count, expected at least $_min - the enumeration is broken, not the code"
    else
        pass "$_label: enumerated $_count"
    fi
}

# Run a command; on failure print its OUTPUT, never swallow it.
try() {
    _desc="$1"; shift
    if _out=$("$@" 2>&1); then
        pass "$_desc"
    else
        fail "$_desc"
        printf '%s\n' "$_out" | sed 's/^/          /' | head -15
    fi
}

# ---------------------------------------------------------------- shell syntax
head_ "[1] shell scripts parse"
NSH=0
for f in "$HERE"/*.sh; do
    [ -f "$f" ] || continue
    NSH=$((NSH + 1))
    try "sh -n $(basename "$f")" sh -n "$f"
done
floor "shell scripts" "$NSH" 8

# ---------------------------------------------------------------- shellcheck
head_ "[2] shellcheck"
if command -v shellcheck >/dev/null 2>&1; then
    NSC=0
    for f in "$HERE"/*.sh; do
        [ -f "$f" ] || continue
        NSC=$((NSC + 1))
        # SC2029 (client-side expansion in ssh) is intentional throughout:
        # we build remote commands from local variables deliberately.
        try "shellcheck $(basename "$f")" shellcheck -S warning -e SC2029 "$f"
    done
    floor "shellcheck targets" "$NSC" 8
else
    skip "shellcheck not installed - shell bugs like unquoted \$SSH under a changed IFS will NOT be caught here"
fi

# ---------------------------------------------------------------- python
head_ "[3] python sources compile"
PY=python3; command -v python3 >/dev/null 2>&1 || PY=python
if command -v "$PY" >/dev/null 2>&1; then
    NPY=0
    for f in "$HERE"/*.py; do
        [ -f "$f" ] || continue
        NPY=$((NPY + 1))
        try "compile $(basename "$f")" "$PY" -m py_compile "$f"
    done
    floor "python tools" "$NPY" 4
    if [ -d "$ROOT/patches" ]; then
        NPATCH=0
        find "$ROOT/patches" -name '*.py' > "$TMPD/patches" 2>/dev/null || true
        while IFS= read -r p; do
            [ -n "$p" ] || continue
            NPATCH=$((NPATCH + 1))
            try "compile patches/$(printf '%s' "$p" | sed 's|.*/patches/||')" "$PY" -m py_compile "$p"
        done < "$TMPD/patches"
        # If patches/ exists at all it must hold every module we ship:
        # export, info/__init__, info/health, ocr, api/streamer, api/repeater,
        # vnc/__init__, vnc/server, atx/glatx, hid/otg/device.
        floor "patched modules" "$NPATCH" 10
        try "patched modules behave (tools/tests/test_modules.py)" "$PY" "$HERE/tests/test_modules.py"
    else
        fail "patches/ is missing - provision.sh would apply nothing and still report success"
    fi
else
    fail "no python interpreter - cannot validate any of the Python tooling"
fi

# ---------------------------------------------------------------- config
head_ "[4] override.yaml.example"
if command -v "$PY" >/dev/null 2>&1; then
    if "$PY" -c "import yaml" >/dev/null 2>&1; then
        _out=$("$PY" - "$ROOT/tools/override.yaml.example" <<'PY' 2>&1
import sys, yaml

# PyYAML keeps the LAST duplicate mapping key and says nothing. A second
# top-level `kvmd:` block appended to override.yaml therefore REPLACED the
# first -- auth.enabled: false, the MSD fixes and the GPIO scheme vanished,
# auth came on, and every /streamer call returned 401 in a way that looked
# exactly like a firmware change. Refuse duplicates at any depth.
class Strict(yaml.SafeLoader):
    pass

def no_dupes(loader, node, deep=False):
    seen = set()
    for k_node, _ in node.value:
        k = loader.construct_object(k_node, deep=deep)
        if k in seen:
            raise ValueError("duplicate key %r at line %d - the later one silently wins in kvmd" % (k, k_node.start_mark.line + 1))
        seen.add(k)
    return yaml.SafeLoader.construct_mapping(loader, node, deep)

Strict.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, no_dupes)
d = yaml.load(open(sys.argv[1], encoding="utf-8"), Loader=Strict)
assert isinstance(d, dict), "not a mapping"
missing = [k for k in ("kvmd", "vnc") if k not in d]
assert not missing, "missing top-level keys: %s" % missing
# auth.enabled is deliberately false today; assert it is EXPLICIT either way so
# nobody flips the security posture of every provisioned unit by accident.
auth = (d.get("kvmd") or {}).get("auth", {})
assert "enabled" in auth, "kvmd.auth.enabled is not stated explicitly"
# kvmd's own streamer never starts on vendor firmware (GL.iNet's manager only
# raises it on demand), so without this line the classic UI has no picture,
# /api/streamer/snapshot is 503 and kvmd's OCR endpoint has nothing to read.
# Default since 2026-09-01 (Lewis). It must live INSIDE the one kvmd: block.
streamer = (d.get("kvmd") or {}).get("streamer", {})
assert streamer.get("forever") is True, "kvmd.streamer.forever is not true"
print("auth.enabled=%s streamer.forever=%s" % (auth["enabled"], streamer["forever"]))
PY
        ) && _rc=0 || _rc=$?
        if [ "$_rc" -eq 0 ]; then pass "valid YAML, required keys present ($_out)"
        else fail "override.yaml.example invalid"; printf '%s\n' "$_out" | sed 's/^/          /'; fi
    else
        skip "pyyaml not installed - override.yaml.example NOT validated"
    fi
fi

# ---------------------------------------------------------------- regressions
head_ "[5] regression tests for bugs that shipped silently"

# apply-module.sh must map BOTH a relative and an absolute patch path to the
# same in-tree destination. When it did not, provisioning wrote a junk tree
# into site-packages and reported success for every module.
derive() {
    printf '%s' "$1" | sed 's|^\./||; s|.*/patches/||; s|^patches/||'
}
EXPECT="kvmd/apps/kvmd/api/export.py"
NDERIVE=0
for input in \
    "patches/kvmd/apps/kvmd/api/export.py" \
    "./patches/kvmd/apps/kvmd/api/export.py" \
    "/d/projects/glkvm-firmware/patches/kvmd/apps/kvmd/api/export.py" \
    "/d/repo/tools/../patches/kvmd/apps/kvmd/api/export.py"
do
    NDERIVE=$((NDERIVE + 1))
    got=$(derive "$input")
    if [ "$got" = "$EXPECT" ]; then
        pass "path derivation: $(printf '%s' "$input" | tail -c 46)"
    else
        fail "path derivation gave '$got' (want '$EXPECT') for '$input'"
    fi
done
floor "path-derivation cases" "$NDERIVE" 4

# The real script must agree with the model above.
if grep -q 's|.\*/patches/||' "$HERE/apply-module.sh" 2>/dev/null; then
    pass "apply-module.sh strips any leading path before patches/"
else
    fail "apply-module.sh no longer strips absolute paths - the junk-tree bug can recur"
fi

# The executable bit must be recorded IN GIT, not just on this filesystem.
#
# This repo is authored on Windows, where chmod +x does not reach git's index.
# Every tools/*.sh was committed 100644, so on a Linux CI runner the very first
# command -- ./tools/selftest.sh -- was "Permission denied". Six CI runs failed
# that way, each producing no output at all, which looked like a broken runner
# and was entirely this repo's doing.
#
# Fix is `git update-index --chmod=+x <file>`. Checked here so it cannot recur.
if command -v git >/dev/null 2>&1 && git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1; then
    NOEXEC=$(git -C "$ROOT" ls-files -s tools/ 2>/dev/null \
             | awk '$1 == "100644" { print $4 }' \
             | grep -E '\.(sh|py)$|/S99' || true)
    if [ -n "$NOEXEC" ]; then
        fail "these are committed WITHOUT the executable bit - CI cannot run them:"
        printf '%s\n' "$NOEXEC" | sed 's/^/          /'
        printf '          fix: git update-index --chmod=+x <file>\n'
    else
        pass "every script under tools/ carries the exec bit in git"
    fi
else
    skip "not a git checkout - exec bits NOT verified"
fi

# No commit since the rule (2026-09-01, "no co-author on this repo") may carry
# a Co-Authored-By trailer or a "Generated with Claude Code" line. The harness
# reminds every session to add them; Lewis's rule wins. verify-gates points
# this at a throwaway repo through tools/.selftest-gitdir to prove it fires.
GITDIR="$ROOT"
[ -f "$HERE/.selftest-gitdir" ] && GITDIR=$(cat "$HERE/.selftest-gitdir")
if command -v git >/dev/null 2>&1 && git -C "$GITDIR" rev-parse --git-dir >/dev/null 2>&1; then
    TRAILERS=$(git -C "$GITDIR" log --since=2026-09-01 --format='%h %s%n%b%n--' 2>/dev/null \
               | awk '/^--$/{if (bad) print hdr; bad=0; next} /^[0-9a-f]{7,} /{hdr=$0} tolower($0) ~ /^co-authored-by:|generated with \[claude/{bad=1}')
    if [ -n "$TRAILERS" ]; then
        fail "commits since 2026-09-01 carry a Co-Authored-By / Generated-with line (Lewis: no co-author, anywhere):"
        printf '%s\n' "$TRAILERS" | sed 's/^/          /'
    else
        pass "no commit since 2026-09-01 carries a co-author or Generated-with line"
    fi
else
    skip "not a git checkout - commit trailers NOT verified"
fi

# ssh inside a read loop must not eat stdin.
if grep -q 'ssh -n ' "$HERE/drift.sh" 2>/dev/null; then
    pass "drift.sh uses ssh -n (will not swallow its own loop input)"
else
    fail "drift.sh lost 'ssh -n' - it will silently check only the first module"
fi

# provision.sh must not hide apply-module.sh output on failure.
if grep -q 'apply-module.sh" "\$IP" "\$p" >/dev/null 2>&1' "$HERE/provision.sh" 2>/dev/null; then
    fail "provision.sh still discards apply-module.sh output - failures will be invisible"
else
    pass "provision.sh surfaces apply-module.sh output"
fi

# Anything calling apply-module.sh from inside a `while read` loop must give it
# </dev/null. apply-module.sh runs ssh, ssh reads stdin, and stdin there is the
# patch list — so without it the first module eats the rest and the run reports
# success having applied exactly one. This shipped twice.
for caller in provision.sh deprovision.sh; do
    if grep -q 'while IFS= read -r p' "$HERE/$caller" 2>/dev/null; then
        if grep -q 'apply-module.sh".*</dev/null' "$HERE/$caller" 2>/dev/null; then
            pass "$caller feeds apply-module.sh </dev/null inside its read loop"
        else
            fail "$caller calls apply-module.sh in a read loop WITHOUT </dev/null - only the first module will be processed"
        fi
    else
        skip "$caller has no read loop to check"
    fi
done

# Setup: provision.sh and the bake both rewrite the one sign-in line.
N=$(grep -c '^        enabled: true  # sign-in$' "$ROOT/tools/override.yaml.example")
[ "$N" = 1 ] && pass "override.yaml.example has the one sign-in line, on" \
    || fail "override.yaml.example has $N lines 'enabled: true  # sign-in', want 1 - the sign-in answer would not be written"
# provision.sh refuses these before it contacts anything.
# refuses <what> <text its message must hold> <arguments...>
refuses() {
    _what="$1"; _text="$2"; shift 2
    if _out=$("$HERE/provision.sh" "$@" 2>&1 </dev/null); then fail "provision.sh accepts $_what"
    else case "$_out" in
        *"$_text"*) pass "provision.sh refuses $_what" ;;
        *) fail "provision.sh refuses $_what for another reason: $_out" ;;
    esac; fi
}
refuses "to change a KVM with nobody to ask" "nobody to ask" 192.0.2.1
refuses "a hostname" "bare IPv4" kvm.local --yes
refuses "a sign-in answer other than on or off" "on or off" 192.0.2.1 --yes --sign-in maybe

# The web page additions: one line in, the same line out, and nothing on a page
# whose shape is unknown.
WEB="$TMPD/glweb"; mkdir -p "$WEB"
printf '<html>\n    <head>\n      <title>GLKVM</title>\n    </head>\n    <body></body>\n</html>\n' > "$WEB/index.html"
cp "$WEB/index.html" "$TMPD/vendor.html"
echo "// an older version" | "$HERE/webui-extras.sh" install "$WEB" >/dev/null
"$HERE/webui-extras.sh" install "$WEB" < "$ROOT/webui/glkvm-extras.js" >/dev/null
HASH=$(md5sum < "$ROOT/webui/glkvm-extras.js" | cut -c1-8)
if [ "$(grep -c "glkvm-extras.js?v=$HASH\"></script>" "$WEB/index.html")" = 1 ] \
        && cmp -s "$WEB/glkvm-extras.js" "$ROOT/webui/glkvm-extras.js"; then
    pass "webui-extras.sh replaces an older version and leaves one line"
else
    fail "webui-extras.sh did not leave exactly one line for glkvm-extras.js"
fi
"$HERE/webui-extras.sh" remove "$WEB" >/dev/null
if cmp -s "$WEB/index.html" "$TMPD/vendor.html" && [ ! -e "$WEB/glkvm-extras.js" ]; then
    pass "webui-extras.sh remove gives the vendor page back"
else
    fail "webui-extras.sh remove left something behind"
fi
printf '<html><head></head></html>\n' > "$WEB/index.html"; cp "$WEB/index.html" "$TMPD/vendor.html"
if "$HERE/webui-extras.sh" install "$WEB" < "$ROOT/webui/glkvm-extras.js" >/dev/null 2>&1 \
        || ! cmp -s "$WEB/index.html" "$TMPD/vendor.html" || [ -e "$WEB/glkvm-extras.js" ]; then
    fail "webui-extras.sh changed a page it does not know"
else
    pass "webui-extras.sh leaves a page it does not know alone"
fi

# With SSH switched off, a start of the SSH server must do nothing.
SSHCONF="$TMPD/ssh.conf"
sed "s|/etc/kvmd/user/ssh.conf|$SSHCONF|; s|start-stop-daemon|echo RAN|; s|/etc/dropbear|$TMPD/dropbear|g" \
    "$ROOT/rootfs/etc/init.d/S50dropbear" > "$TMPD/S50"
for want in 0:off 1:on none:on; do
    rm -f "$SSHCONF"; [ "${want%:*}" = none ] || echo "enabled=${want%:*}" > "$SSHCONF"
    if sh "$TMPD/S50" start 2>&1 | grep -q RAN; then got=on; else got=off; fi
    if [ "$got" = "${want#*:}" ]; then
        pass "S50dropbear with enabled=${want%:*}: $got"
    else
        fail "S50dropbear with enabled=${want%:*}: $got, want ${want#*:}"
    fi
done

# GL.iNet's dropped VNC and IPMI files must be in the tree and unchanged.
CARRIED=$(cd "$ROOT/carried/rm10-1.10.0" 2>/dev/null && sha256sum -c ../rm10-1.10.0.sha256 2>/dev/null | grep -c ': OK$')
floor "carried files matching their hash" "${CARRIED:-0}" "$(grep -c '' "$ROOT/carried/rm10-1.10.0.sha256")"

# ---------------------------------------------------------------- downloads
head_ "[5b] downloads are verified before use"

# fetch.sh: TLS stays on and every image, fetched or already present, must
# match SHA256SUMS. Run against file:// fakes so no network is needed.
FETCH="$ROOT/firmware/fetch.sh"
if [ ! -f "$FETCH" ]; then
    fail "firmware/fetch.sh is missing"
elif grep -nE '^[^#]*curl[^#]*( -[A-Za-z]*k[A-Za-z]* | --insecure)' "$FETCH" >"$TMPD/insecure"; then
    fail "fetch.sh runs curl with certificate checking off:"
    sed 's/^/          /' "$TMPD/insecure"
else
    pass "fetch.sh keeps curl certificate checking on"
fi
if [ -f "$FETCH" ] && command -v sha256sum >/dev/null 2>&1 && command -v curl >/dev/null 2>&1; then
    SRCD="$TMPD/fw-src"
    NAMES="rm10/testing/glkvm-RM10-1.10.0-0715-1784101556.img:glkvm-RM10-1.10.0-0715-1784101556.img
rm1/testing/glkvm-RM1-1.10.0-0710-1783648193.img:glkvm-RM1-1.10.0-0710-1783648193.img
rm1/testing/glkvm-RM1-1.7.0-1107-1762486370.img:glkvm-RM1-1.7.0-1107-1762486370.img
rm1/release/update.img:glkvm-RM1-1.3.0-release-update.img"
    : > "$TMPD/sums"
    NFAKE=0
    while IFS=: read -r rel name; do
        mkdir -p "$SRCD/$(dirname "$rel")"
        printf 'fake image %s\n' "$name" > "$SRCD/$rel"
        printf '%s *%s\n' "$(sha256sum "$SRCD/$rel" | cut -d' ' -f1)" "$name" >> "$TMPD/sums"
        NFAKE=$((NFAKE + 1))
    done <<EOF
$NAMES
EOF
    floor "fetch.sh fake images" "$NFAKE" 4
    # fetchcase <label> <want: ok|fail> <setup command>
    fetchcase() {
        NFAKE=$((NFAKE + 1)); _d="$TMPD/fw-case-$NFAKE"
        mkdir -p "$_d"; cp "$FETCH" "$_d/fetch.sh"; cp "$TMPD/sums" "$_d/SHA256SUMS"
        ( cd "$_d" && eval "$3" )
        if GLKVM_FW_BASE="file://$SRCD" sh "$_d/fetch.sh" >"$_d/out" 2>&1; then _rc=ok; else _rc=fail; fi
        _stray=$(find "$_d" -name '*.part' | wc -l | tr -d ' ')
        if [ "$_rc" = "$2" ] && [ "$_stray" -eq 0 ]; then
            pass "fetch.sh: $1"
        else
            fail "fetch.sh: $1 (exit $_rc, want $2; $_stray .part left)"
            sed 's/^/          /' "$_d/out" | tail -6
        fi
    }
    fetchcase "matching images accepted" ok ":"
    fetchcase "download not matching SHA256SUMS refused" fail \
        "sed -i 's/^[0-9a-f]\{64\} \*glkvm-RM10/0000000000000000000000000000000000000000000000000000000000000000 *glkvm-RM10/' SHA256SUMS"
    if [ -f "$_d/glkvm-RM10-1.10.0-0715-1784101556.img" ]; then
        fail "fetch.sh kept an image that did not match SHA256SUMS"
    else
        pass "fetch.sh leaves no image behind when the hash does not match"
    fi
    fetchcase "image with no SHA256SUMS entry refused" fail "sed -i '/glkvm-RM1-1.7.0/d' SHA256SUMS"
    fetchcase "tampered image already present refused" fail \
        "printf 'substituted\n' > glkvm-RM10-1.10.0-0715-1784101556.img"
else
    skip "sha256sum or curl missing - fetch.sh verification NOT exercised"
fi

# bake-image.sh re-signs the vendor image with our key, so it checks the hash too.
if grep -q 'vendor image matches SHA256SUMS' "$HERE/bake-image.sh" 2>/dev/null \
   && grep -q '"$got" = "$want" ] || die' "$HERE/bake-image.sh"; then
    pass "bake-image.sh checks the vendor image against SHA256SUMS before signing"
else
    fail "bake-image.sh no longer checks the vendor image against SHA256SUMS"
fi

# ocr-fetch.py: https, signed Release, hashed indices and debs (offline stubs).
if command -v "$PY" >/dev/null 2>&1; then
    try "ocr-fetch.py --selftest (signature, index and deb hash refusals)" \
        "$PY" "$HERE/ocr-fetch.py" --selftest
else
    skip "no python - ocr-fetch.py --selftest NOT run"
fi

# ---------------------------------------------------------------- nginx HTTP/2
head_ "[5c] nginx-h2-off.sh keeps HTTP/2 off until nginx has the CVE-2026-123007 fix"
H2="$HERE/nginx-h2-off.sh"
NV=0
for _case in 1.31.2:1 1.31.8:1 1.30.6:1 1.28.3:1 1.9.5:1 1.31.9:0 1.31.10:0 1.30.7:0 1.32.0:0 2.0.0:0; do
    NV=$((NV + 1))
    _v="${_case%%:*}"; _want="${_case##*:}"
    sh "$H2" --fixed "$_v"; _got=$?
    [ "$_got" = "$_want" ] && pass "--fixed $_v exits $_got" || fail "--fixed $_v exits $_got, want $_want"
done
floor "version cases" "$NV" 10
sh "$H2" --fixed 1.31 >/dev/null 2>&1; _got=$?
[ "$_got" = 2 ] && pass "--fixed refuses a version with no patch number" || fail "--fixed 1.31 exits $_got, want 2"

# The shapes GL.iNet's configs use (1.10.0: `http2 on;` per server) and the
# pre-1.25 `listen ... http2` flag, plus lines that must stay as they are.
cat > "$TMPD/h2.conf" <<'EOF'
server {
		listen 443 ssl;
		http2 on;
		listen [::]:8888 ssl http2 default_server;
		listen 80 http2;
		# http2 on; stays a comment
		http2_max_concurrent_streams 64;
}
EOF
cp "$TMPD/h2.conf" "$TMPD/h2.fixed.conf"
_out=$(sh "$H2" 1.31.2 "$TMPD/h2.conf" 2>&1) && pass "vulnerable 1.31.2: exit 0" || { fail "vulnerable 1.31.2: nonzero exit"; printf '%s\n' "$_out" | sed 's/^/          /'; }
grep -qE '^[[:space:]]*http2 off;$' "$TMPD/h2.conf" && pass "http2 on; became http2 off;" || fail "no http2 off; line"
grep -qE '^[[:space:]]*listen \[::\]:8888 ssl default_server;$' "$TMPD/h2.conf" && pass "listen ... http2 flag dropped, other flags kept" || fail "8888 listen line not rewritten as expected: $(grep 8888 "$TMPD/h2.conf")"
grep -qE '^[[:space:]]*listen 80;$' "$TMPD/h2.conf" && pass "listen 80 http2; became listen 80;" || fail "listen 80 line not rewritten: $(grep 'listen 80' "$TMPD/h2.conf")"
grep -qE '^[[:space:]]*# http2 on; stays a comment$' "$TMPD/h2.conf" && pass "comment untouched" || fail "comment was rewritten"
grep -qE '^[[:space:]]*http2_max_concurrent_streams 64;$' "$TMPD/h2.conf" && pass "http2_* directives untouched" || fail "http2_max_concurrent_streams was rewritten"
_b1=$(tr -cd '{}' < "$TMPD/h2.fixed.conf"); _b2=$(tr -cd '{}' < "$TMPD/h2.conf")
[ "$_b1" = "$_b2" ] && pass "braces unchanged" || fail "braces changed"
sh "$H2" 1.31.9 "$TMPD/h2.fixed.conf" >/dev/null 2>&1 || fail "fixed 1.31.9: nonzero exit"
grep -qE '^[[:space:]]*http2 on;$' "$TMPD/h2.fixed.conf" && pass "fixed 1.31.9: config left with http2 on" || fail "fixed 1.31.9 changed the config"
sh "$H2" 1.31.2 "$TMPD/missing.conf" >/dev/null 2>&1 && fail "a missing config exits 0" || pass "a missing config exits nonzero"
# A rewrite that cannot happen (sed -i cannot write in a read-only directory)
# must be caught by the after-check, never reported as done.
# Root ignores the directory's mode, so as root the run drops to nobody.
# The script is copied beside it so the unprivileged user can read it wherever
# the repo copy lives.
mkdir -p "$TMPD/ro"; cp "$TMPD/h2.fixed.conf" "$TMPD/ro/h2.conf"; cp "$H2" "$TMPD/h2-off.sh"
chmod 644 "$TMPD/ro/h2.conf" "$TMPD/h2-off.sh"; chmod 555 "$TMPD/ro"; chmod 711 "$TMPD"
if [ "$(id -u)" != 0 ]; then
    _asuser=""
elif command -v setpriv >/dev/null 2>&1; then
    _asuser="setpriv --reuid=65534 --regid=65534 --clear-groups"
else
    _asuser="none"
fi
if [ "$_asuser" = "none" ]; then
    skip "running as root with no setpriv - the after-check is NOT exercised"
elif ! $_asuser sh -c "[ -r '$TMPD/h2-off.sh' ] && [ -r '$TMPD/ro/h2.conf' ]" 2>/dev/null; then
    skip "the unprivileged user cannot read the script or the config - the after-check is NOT exercised"
elif $_asuser sh "$TMPD/h2-off.sh" 1.31.2 "$TMPD/ro/h2.conf" >/dev/null 2>&1; then
    fail "a config still switching HTTP/2 on after the rewrite exits 0"
else
    grep -qE '^[[:space:]]*http2 on;$' "$TMPD/ro/h2.conf" \
        && pass "a config still switching HTTP/2 on after the rewrite exits nonzero" \
        || fail "the read-only config was rewritten anyway; the after-check was not what failed"
fi
chmod 700 "$TMPD"; chmod 755 "$TMPD/ro"

# ---------------------------------------------------------------- nginx response compression
head_ "[5d] nginx-gzip-off.sh disables the inherited gzip setting"
cat > "$TMPD/nginx-kvmd.conf" <<'EOF'
http {
    gzip on; # inherited by both web listeners
    gzip_types application/json;
    server {
        listen 443 ssl;
    }
    server {
        listen 8888 ssl;
    }
}
EOF
cat > "$TMPD/nginx.conf.mako" <<'EOF'
http {
    server {
        listen ${https_port} ssl;
    }
}
EOF
sed 's/gzip on;/gzip off;/' "$TMPD/nginx-kvmd.conf" > "$TMPD/nginx-gzip.expected"
cp "$TMPD/nginx.conf.mako" "$TMPD/nginx-mako.expected"
try "turn gzip off in the firmware configs" sh "$HERE/nginx-gzip-off.sh" \
    "$TMPD/nginx-kvmd.conf" "$TMPD/nginx.conf.mako"
try "both listeners inherit gzip off" diff -u "$TMPD/nginx-gzip.expected" "$TMPD/nginx-kvmd.conf"
try "a template with gzip already off by default is unchanged" diff -u \
    "$TMPD/nginx-mako.expected" "$TMPD/nginx.conf.mako"

# ---------------------------------------------------------------- nginx TLS cipher policy
head_ "[5e] nginx-aead-only.sh removes CBC suites from the shared TLS config"
cat > "$TMPD/ssl.conf" <<'EOF'
ssl_protocols TLSv1.3 TLSv1.2;
ssl_ciphers "EECDH+AESGCM:EDH+AESGCM:AES256+EECDH:AES256+EDH";
EOF
cat > "$TMPD/ssl.expected" <<'EOF'
ssl_protocols TLSv1.3 TLSv1.2;
ssl_ciphers "EECDH+AESGCM:EDH+AESGCM";
EOF
try "update the shared nginx TLS policy" sh "$HERE/nginx-aead-only.sh" "$TMPD/ssl.conf"
try "TLS 1.2 and TLS 1.3 remain configured with GCM-only TLS 1.2 suites" \
    diff -u "$TMPD/ssl.expected" "$TMPD/ssl.conf"

# ---------------------------------------------------------------- firmware
head_ "[6] firmware packer"
# Glob + case rather than `ls | grep` (SC2010): parsing ls breaks on unusual
# filenames, and the vendor image is the one WITHOUT "custom" in its name --
# our own signed build must not be used to selftest the packer against.
IMG=""
for _f in "$ROOT"/firmware/glkvm-RM10-*.img; do
    [ -f "$_f" ] || continue
    case "$_f" in *custom*) continue ;; esac
    IMG="$_f"; break
done
if [ -z "$IMG" ]; then
    skip "no RM10 image in firmware/ (gitignored) - rk_pack.py --selftest NOT run" structural
elif ! command -v "$PY" >/dev/null 2>&1; then
    skip "no python - rk_pack.py --selftest NOT run"
else
    try "rk_pack.py --selftest reproduces the vendor image byte-for-byte" \
        "$PY" "$HERE/rk_pack.py" "$IMG" --selftest
fi

# ---------------------------------------------------------------- device
head_ "[7] live device (read-only)"
if [ -z "$DEVICE" ]; then
    skip "no --with-device <ip> given - nothing was checked against real hardware" structural
else
    if ssh -n -i "$ROOT/.ssh-glkvm/id_ed25519" -o IdentitiesOnly=yes -o BatchMode=yes \
           -o StrictHostKeyChecking=accept-new -o ConnectTimeout=8 "root@$DEVICE" true 2>/dev/null; then
        pass "ssh to $DEVICE"
        for spec in "443:https://$DEVICE/" "8888:https://$DEVICE:8888/login/" \
                    "prometheus:https://$DEVICE/api/export/prometheus/metrics"; do
            code=$(curl -sk --max-time 12 -o /dev/null -w '%{http_code}' "${spec#*:}" 2>/dev/null || echo 000)
            [ "$code" = "200" ] && pass "${spec%%:*} HTTP $code" || fail "${spec%%:*} HTTP $code"
        done
        # CVE-2026-123007: while the unit's nginx predates the fix, no port
        # may negotiate HTTP/2 (curl offers h2 by ALPN and reports what it got).
        _nv=$(ssh -n -i "$ROOT/.ssh-glkvm/id_ed25519" -o IdentitiesOnly=yes -o BatchMode=yes \
                  -o ConnectTimeout=8 "root@$DEVICE" 'nginx -v 2>&1' 2>/dev/null | sed -n 's|.*nginx/\([0-9.]*\).*|\1|p')
        if [ -z "$_nv" ]; then
            fail "could not read the nginx version on $DEVICE"
        elif sh "$HERE/nginx-h2-off.sh" --fixed "$_nv"; then
            pass "nginx $_nv has the CVE-2026-123007 fix; HTTP/2 allowed"
        else
            for _p in 443 8888; do
                _pv=$(curl -sk --http2 --max-time 12 -o /dev/null -w '%{http_version}' "https://$DEVICE:$_p/" 2>/dev/null || echo 0)
                [ "$_pv" = "1.1" ] && pass "nginx $_nv (vulnerable): :$_p negotiates HTTP/1.1" \
                    || fail "nginx $_nv (vulnerable): :$_p negotiates HTTP/$_pv - run provision.sh"
            done
        fi

        if "$HERE/drift.sh" "$DEVICE" >/tmp/.st_drift 2>&1; then
            pass "drift.sh reports no drift"
        else
            fail "drift.sh reports drift"
            sed 's/^/          /' /tmp/.st_drift | head -20
        fi
        rm -f /tmp/.st_drift

        # VNC regressions for the two patched kvmd-vnc modules. Vendor 1.10.0
        # gave every client a black screen (JPEG sink never written, H.264
        # rejected when the sink is HEVC) and restarted ustreamer on every
        # TigerVNC re-negotiation. Each check below was red on the vendor
        # code and is green with patches/kvmd/apps/vnc/. They need a live
        # HDMI signal and the streamer in H.264 mode.
        _signal=$(curl -sk --max-time 10 "https://$DEVICE/api/streamer" 2>/dev/null | "$PY" -c 'import sys,json; s=json.load(sys.stdin)["result"]["streamer"]; print("yes" if s.get("hdmi",{}).get("signal") and s["source"]["online"] else "no")' 2>/dev/null)
        if [ "$_signal" != "yes" ]; then
            skip "no HDMI signal on $DEVICE (streamer hdmi.signal false) - the VNC picture checks need a live host and were NOT run"
        elif command -v "$PY" >/dev/null 2>&1; then
            _ssh() { ssh -n -i "$ROOT/.ssh-glkvm/id_ed25519" -o IdentitiesOnly=yes -o BatchMode=yes \
                         -o StrictHostKeyChecking=accept-new -o ConnectTimeout=8 "root@$DEVICE" "$@" 2>/dev/null; }
            _probe=$("$PY" "$HERE/vnc-probe.py" "$DEVICE" 5900 7,-26,-223,0 2>&1 | grep -E '^update' | head -3)
            _jpeg=$(printf '%s\n' "$_probe" | grep -oE 'TightJPEG +bytes=[0-9]+' | grep -oE '[0-9]+$' | sort -n | tail -1)
            if [ -n "$_jpeg" ] && [ "$_jpeg" -gt 20000 ]; then
                pass "kvmd-vnc JPEG path: Tight JPEG frame of $_jpeg bytes (a 9.5 KB frame would be the 'Waiting for stream' placeholder)"
            else
                fail "kvmd-vnc JPEG path: no real Tight JPEG frame - SnapshotStreamerClient missing or no HDMI signal"
                printf '%s\n' "$_probe" | sed 's/^/          /'
            fi
            _probe=$("$PY" "$HERE/vnc-probe.py" "$DEVICE" 5900 50,7,-26,-223,0 2>&1 | grep -E '^update' | head -3)
            if printf '%s\n' "$_probe" | grep -q 'H264 '; then
                pass "kvmd-vnc H.264 path: Open H.264 rects delivered"
            else
                fail "kvmd-vnc H.264 path: no H.264 rect - streamer in H.265 mode, or the H.264 memsink is not feeding"
                printf '%s\n' "$_probe" | sed 's/^/          /'
            fi
            _before=$(_ssh 'grep -c "Started streamer" /var/log/kvmd.log')
            "$PY" "$HERE/vnc-churn.py" "$DEVICE" 5900 4 >/dev/null 2>&1
            _after=$(_ssh 'grep -c "Started streamer" /var/log/kvmd.log')
            if [ -n "$_before" ] && [ -n "$_after" ] && [ "$_after" -eq "$_before" ]; then
                pass "kvmd-vnc re-negotiation churn: 4 quality flips, 0 ustreamer restarts (vendor: 1 per flip)"
            else
                fail "kvmd-vnc re-negotiation churn restarted ustreamer $((${_after:-0} - ${_before:-0})) times in 4 flips"
            fi
        else
            skip "no python interpreter - the VNC regressions were NOT run"
        fi

        # The SSH switch answers, and the WiFi API checks a static address. No
        # network name is sent, so no firmware acts on the second request.
        _ssh_api=$(curl -sk --max-time 10 "https://$DEVICE/api/system/ssh_status" 2>/dev/null | tr -d ' \n')
        case "$_ssh_api" in
            *'"running":true'*) pass "the SSH switch reports SSH running" ;;
            *) fail "no SSH switch on $DEVICE - api/export.py patch missing? ($_ssh_api)" ;;
        esac
        _wifi=$(curl -sk --max-time 10 -H 'Content-Type: application/json' -d '{"ip":"x"}' "https://$DEVICE/api/repeater/connect" 2>/dev/null)
        case "$_wifi" in
            *"ip must be an IPv4 address"*) pass "the WiFi API refuses an address that is not one" ;;
            *) fail "the WiFi API does not check addresses - api/repeater.py patch missing?" ;;
        esac

        # The live H.264 rate must not be 0. GL.iNet's "Auto" preset pushes
        # h264_bitrate=0, ustreamer goes to "REMB auto" and sends nothing until
        # the client's bandwidth feedback ramps; their app sat at 99% on .14
        # (2026-09-08) for exactly this. Our default is the 20000 cap.
        _rate=$(curl -sk --max-time 10 "https://$DEVICE/api/streamer" 2>/dev/null | "$PY" -c 'import sys,json; r=json.load(sys.stdin)["result"]; print(r["params"]["h264_bitrate"])' 2>/dev/null)
        case "$_rate" in
            "") skip "could not read the streamer params on $DEVICE" ;;
            0)  fail "live h264_bitrate is 0 (REMB auto) - H.264 clients wait for a first frame; set_params?h264_bitrate=20000 and fix the UI preset" ;;
            *)  pass "live h264_bitrate is $_rate kbps (not the REMB-auto 0)" ;;
        esac

        # Redfish PowerState must agree with the ATX board. Vendor glatx.py
        # hard-codes leds.power=false, which Redfish maps to "Off" while
        # /api/atx reports the board's own "on". Red on vendor code, green
        # with patches/kvmd/plugins/atx/glatx.py. Read-only: nothing is pressed.
        _atx=$(curl -sk --max-time 10 "https://$DEVICE/api/atx" 2>/dev/null | "$PY" -c 'import sys,json; r=json.load(sys.stdin)["result"]; print("%s %s" % (r.get("enabled"), r.get("power")))' 2>/dev/null)
        _rf=$(curl -sk --max-time 10 "https://$DEVICE/redfish/v1/Systems/0" 2>/dev/null | "$PY" -c 'import sys,json; print(json.load(sys.stdin).get("PowerState"))' 2>/dev/null)
        case "$_atx" in
            "True on")  [ "$_rf" = "On" ]  && pass "Redfish PowerState=$_rf agrees with the ATX board (on)"  || fail "Redfish PowerState=$_rf while the ATX board says on - glatx.py patch missing?" ;;
            "True off") [ "$_rf" = "Off" ] && pass "Redfish PowerState=$_rf agrees with the ATX board (off)" || fail "Redfish PowerState=$_rf while the ATX board says off" ;;
            *) skip "no ATX board on $DEVICE (/api/atx: $_atx) - Redfish PowerState NOT checked" ;;
        esac
    else
        fail "cannot ssh to $DEVICE (asked for --with-device, so this is a failure, not a skip)"
    fi
fi

# ---------------------------------------------------------------- summary
printf '\n\033[1m=== %d passed, %d failed, %d skipped ===\033[0m\n' "$PASS" "$FAIL" "$SKIP"
if [ "$SKIP" -gt 0 ]; then
    echo "NOTE: skipped checks are NOT passes. Each one above says what went unverified."
fi
if [ "$FAIL" -gt 0 ]; then
    echo "RESULT: FAILED"
    exit 1
fi
echo "RESULT: OK"
exit 0
