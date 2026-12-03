# glkvm-firmware

Custom firmware and provisioning tools for the GL.iNet Comet Pro (GL-RM10) KVM: the classic PiKVM UI, VNC with a picture, OCR, Prometheus, Redfish and virtual media on top of GL.iNet's own `kvmd`.

![The patched front LCD showing the K&M, HD-IN, HD-OUT and USB cards](docs/images/lcd-cards.png)

## Quick start

Requirements: a GL-RM10 on firmware 1.10.x with root SSH, a POSIX shell, `ssh`, `curl` and Python 3 on your workstation. The tools refuse hostnames, so pass the unit's IP.

```sh
./tools/provision.sh 192.0.2.15      # example address; use your unit's
```

Expected result: every step prints `ok`, and the run ends with `=== done ===`, the GL.iNet UI at `https://<ip>/`, the classic PiKVM UI at `https://<ip>:8888/` and VNC at `<ip>:5900`.

| Check | Command |
| --- | --- |
| Offline tooling checks (what CI runs) | `./tools/selftest.sh --ci` |
| Read-only checks against a unit | `./tools/selftest.sh --with-device <ip>` |
| Prove the checks can fail | `./tools/verify-gates.sh` |
| Undo everything | `./tools/deprovision.sh <ip> [--keep-key]` |

Setup failure to expect first: `provision.sh` cannot log in because the unit has no SSH key. Install yours (`tools/flash.sh <ip> <image> --from-vault --check` proves the login; the manual route is below), then rerun.

## What it provides

| Feature | Detail |
| --- | --- |
| Classic PiKVM UI | `:8888`, enabled by uncommenting the server block GL.iNet ships disabled; the Vue UI stays on `:443` |
| Permanent streamer | `kvmd.streamer.forever: true` in `/etc/kvmd/override.yaml` gives the classic UI, `/api/streamer/snapshot` and OCR a picture |
| VNC | `:5900`, autostarts; H.264 for TigerVNC 1.13 and later, JPEG for everything else (needs the two `patches/kvmd/apps/vnc/` modules) |
| 1440p H.264 on Windows | patched TigerVNC build in `contrib/tigervnc-windows-h264/` (upstream TigerVNC PR 2153) |
| OCR | `tools/ocr.sh` reads the attached host's screen, by region |
| Prometheus | `/api/export/prometheus/metrics` works (patched `export.py`) |
| Redfish | kvmd's own `/redfish/v1`; the ATX patch makes `PowerState` agree with the ATX board |
| Virtual media | `tools/msd.sh` uploads, attaches and detaches an ISO |
| EDID | `tools/edid.sh` lists, gets and sets the EDID the unit presents, GL.iNet presets included (4K30) |
| Front LCD | `tools/panel.sh` draws on the 456x180 panel in GL.iNet's own style |
| Checkpoints | `tools/checkpoint.sh`, `drift.sh` and `restore-checkpoint.sh` snapshot, diff and roll back site-packages and `/etc/kvmd` |
| HTTP/2 off | `:443` and `:8888` while the unit's nginx predates the CVE-2026-123007 fix (1.31.9 / 1.30.7); a fixed nginx keeps `http2 on` |
| Custom images | `tools/bake-image.sh` builds a signed image with provisioning inside; `tools/flash.sh` flashes it |
| Auth | off on the LAN (`kvmd.auth.enabled: false`), so Redfish and the API need no credentials; keep the unit on a trusted segment |

## Provisioning

`provision.sh` is idempotent, verifies every step and refuses hostnames (mDNS can hit the wrong unit). It also installs everything under `patches/` and `rootfs/`, then restarts kvmd once for the batch.

- `/etc/kvmd/override.yaml` is validated with `kvmd --dump-config` before it is kept; the original is restored if validation fails.
- It **aborts** if the device's `override.yaml` holds settings the repo copy does not, and lists them. Pass `--force` to overwrite anyway.
- `deprovision.sh` restores the `.orig` backups and reverts each patched module to its vendor `.pyc`.

### SSH key

The units run dropbear with no key configured, and the web UI has no SSH-key field. `tools/flash.sh` installs the key through the unit's own API; by hand, from the browser console while logged into the KVM UI (no password is handled by any tooling):

```js
(async () => {
  const key = '<paste .ssh-glkvm/id_ed25519.pub here>';
  const p = await fetch('/api/system/ssh_key', {method:'POST', body: key + '\n'});
  console.log(p.status, await p.text());
})()
```

`POST /api/system/ssh_key` **overwrites** `authorized_keys`. The keypair lives in `.ssh-glkvm/` (gitignored); regenerate it with `ssh-keygen -t ed25519 -N "" -f .ssh-glkvm/id_ed25519`.

## The one trap worth knowing

**An init script in `/etc/init.d/` will never start at boot.** `rcS` expands
`for i in /etc/init.d/S??*` *once*, before `S08overlayfs` mounts the writable
overlay — so anything you add is invisible to it. It still gets `stop` at
shutdown via `rcK`, which is a maddening half-symptom.

Install into **`/etc/kvmd/user/scripts/`** instead. `S99custom` is in the
read-only base image and iterates that directory at its own runtime. That is
GL.iNet's supported extension point, and `provision.sh` uses it.

## Operating notes

- The unit's clock runs at UTC+6. Convert before matching `kvmd.log` lines to local time.
- A new password on 1.10.0 needs all four character classes (`validators/auth` `valid_new_passwd`); the credential applier checks before it writes.
- Take a checkpoint (`tools/checkpoint.sh`) after a milestone lands and is verified: the useful artefact is the known-good state to roll back to.

## Building custom firmware

The whole RKFW container is decoded and we hold our own signing key, so custom
images verify natively on the device.

```sh
# on build-vm (192.0.2.160), which has mksquashfs:
python3 tools/rk_pack.py rm10.img out.img rootfs rootfs-mod.bin   # repack
python3 tools/rk_sign.py out.img glkvm-signing.priv               # sign + fix MD5
```

`tools/rk_pack.py <vendor.img> --selftest` reassembles the vendor image **byte-for-byte**, so
the packer is verified against ground truth before you trust it with changes.

Verified on-device: `check_image_validity` → `Valid`, and
`fwtools verify <img> <our pubkey>` → `Signature: OK`.

**Keys** are in `.signing-key/` (gitignored). The image carries our public key at
`/etc/firmware/key/public.raw`, with GL.iNet's kept as `public.raw.glinet`.

⚠ **Bootstrap:** the *first* flash still needs `?skip_verify=true`, because the
key currently installed on the device is GL.iNet's. After that, ours is in place.

⚠ **A flash wipes the overlay** (`updateEngine` runs with `--n`), but
GL.iNet's updater backs up the old unit's `override.yaml`, `/etc/kvmd/user`,
`/root/.ssh`, shadow and hostname and restores them on the first boot. Our
image's `S24glkvm-config` then re-applies our override, SSH key and VNC hook
on top. Install our SSH key on a stock unit *before* flashing it
(`flash.sh --from-vault` does, through the unit's own API).

## Supporting machine

| Host | Purpose |
| --- | --- |
| `build-vm` 192.0.2.160 | firmware repack toolchain (squashfs-tools, shellcheck); an Ubuntu 24.04 clone whose disk is non-persistent, so copy anything worth keeping off it before power-off |

The self-hosted `glkvm-cloud` relay runs as the Home Assistant add-on `local_glkvm_relay`, not as a VM.

## Layout

| Path | Contents |
| --- | --- |
| `tools/` | the scripts above plus `rk_pack.py` / `rk_sign.py` (rebuild and sign an image), `firmware-diff.py`, `ocr-fetch.py`, `vnc-probe.py` / `vnc-churn.py` / `vnc-h264-replay.py` / `vnc-h264-watch.py` (what kvmd-vnc sends), `memcheck.sh` (RSS growth under load), `hidg-kref.py`, `S24glkvm-config` (baked init script that re-applies our override, SSH key and VNC hook after GL.iNet's first-boot restore), `S99kvmd-vnc` / `S99kvmd-ipmi`, `override.yaml.example`, `publish-github.sh` and `tools/publish/` (the GitHub mirror scrub), `verify-publish-gates.sh` |
| `patches/` | modified kvmd modules mirroring the site-packages tree; each carries a banner saying what it changes and why; `MANIFEST` scopes each to the firmware it applies to |
| `rootfs/` | patched firmware files outside kvmd, mirroring the root filesystem; the banner names the vendor file's md5, which `apply-file.sh` checks before installing |
| `carried/` | GL.iNet files a newer base dropped (kvmd VNC and IPMI from 1.10.0), hash-listed beside each tree |
| `contrib/` | `tigervnc-windows-h264/`: the TigerVNC decoder fix, its regression test and build notes |
| `docs/` | `firmware-diff-1.8.1-to-1.10.0.md` (the measured delta, credentials redacted), `CONTRIBUTING.md`, `images/` |
| `baseline/` | pre-change state captured from `.15` |
| `FINDINGS.md`, `PLAN.md`, `IDEAS.md` | every claim tagged `[measured]` / `[source]` / `[untested]`; the original plan (partly superseded); ideas |
| `firmware/` | `fetch.sh` and `SHA256SUMS`; the images are gitignored and fetched on demand |
| `extracted/` | configuration files from GL.iNet's firmware image (squashfs blobs gitignored) |
| `checkpoints/`, `wheels/`, `vendor/`, `backups/` | local only, gitignored |

Images are named `glkvm-RM10-<version>-<build>.img` (vendor) and `glkvm-RM10-<version>-provisioned.img` (our signed bake, which `bake-image.sh` writes for the vendor image given by `--vendor`).

## What does not work

- **IPMI** is off: the `kvmd-ipmi` daemon proved unreliable (RAKP failures). Use Redfish. `tools/S99kvmd-ipmi` stays so re-enabling is one `touch` of `/etc/kvmd/user/ipmi.enable`.
- **Replacing the stack** with upstream PiKVM or One-KVM: neither supports this SoC. Modify the shipped GPLv3 `kvmd` instead.

## GitHub mirror

[github.com/heidrickla/glkvm-firmware](https://github.com/heidrickla/glkvm-firmware)
is a scrubbed rewrite of the forge history, produced by `tools/publish-github.sh`:
lab addresses become RFC 5737 documentation ranges, hosts get generic names, a
captured device credential is redacted and a vendor private key from the
firmware image is dropped, and so are the agent instruction files (`AGENTS.md`, `CLAUDE.md`, `.claude/`). Its SHAs differ from the forge's by design. Read the
script header before pushing anything to GitHub by hand.

## Contributing and license

See [docs/CONTRIBUTING.md](docs/CONTRIBUTING.md) for the checks to run before a change.

## License

MIT for this repository's own code and documentation ([LICENSE](LICENSE)).
Third-party material keeps its own terms: `patches/kvmd` is GL.iNet's GPLv3
fork of PiKVM's `kvmd`, `contrib/tigervnc-windows-h264` is TigerVNC
(GPL-2.0-or-later), `extracted/` holds configuration files from GL.iNet's
firmware image, and `wheels/` carries prebuilt aarch64 wheels and Ubuntu arm64
libraries under their upstream licenses.