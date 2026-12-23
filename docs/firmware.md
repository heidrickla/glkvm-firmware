# Building custom firmware

`tools/bake-image.sh` takes a GL.iNet image, puts this repository's provisioning into its root filesystem, and signs the result with your own key. `tools/flash.sh` puts it on a unit.

## What you need

- A Linux machine with `squashfs-tools` that you can reach over SSH by IP address, with the key `.ssh-buildvm/id_ed25519` in this folder. The user is `claude` unless `GLKVM_BUILD_USER` names another.
- Python 3 with the `cryptography` package on this computer.
- A signing key: the raw 32-byte Ed25519 private and public keys as `.signing-key/glkvm-signing.priv` and `.signing-key/glkvm-signing.pub`. The folder is in `.gitignore`.
- The SSH key `.ssh-glkvm/id_ed25519`, which `provision.sh` makes on its first run.

## Build

```sh
firmware/fetch.sh
./tools/bake-image.sh <build-machine-ip> --vendor firmware/glkvm-RM10-<version>-<build>.img
```

The vendor image is checked against `firmware/SHA256SUMS`. The result is `firmware/glkvm-RM10-<version>-provisioned.img`, unless `--out` names another file. It has the KVM's sign-in off, carries your public key at `/etc/firmware/key/public.raw` with GL.iNet's kept as `public.raw.glinet`, and holds your SSH key.

The two steps inside it also run alone:

```sh
python3 tools/rk_pack.py rm10.img out.img rootfs rootfs-mod.bin
python3 tools/rk_sign.py out.img .signing-key/glkvm-signing.priv
```

`tools/rk_pack.py <vendor.img> --selftest` takes a vendor image apart and reassembles it byte for byte.

## Flash

Flashing wipes everything on the unit that is not in the image, except what GL.iNet's updater carries over: `override.yaml`, `/etc/kvmd/user`, `/root/.ssh`, the passwords and the hostname. On the first boot the image's `S24glkvm-config` applies this repository's settings, SSH key and VNC hook on top.

```sh
./tools/provision.sh <ip> --sign-in off
./tools/flash.sh <ip> firmware/glkvm-RM10-<version>-provisioned.img --check
./tools/flash.sh <ip> firmware/glkvm-RM10-<version>-provisioned.img
```

Provisioning first puts the SSH key on the unit, and `flash.sh` needs the sign-in off to use the unit's API. `--check` stops before anything changes. The script has the unit check the image, waits five seconds, uploads it and waits for the unit to come back. It asks the unit to skip the signature check, because a stock unit holds GL.iNet's key.

Afterwards run `./tools/provision.sh <ip> --sign-in on` to turn the sign-in back on, and take a new checkpoint with `./tools/checkpoint.sh <ip> <label>`. A checkpoint belongs to the firmware it was taken on.

## Start a program at boot

Put its script in `/etc/kvmd/user/scripts/`, named `S` and two digits. `S99custom` in the base image runs that folder, and `provision.sh` uses it for VNC. A script added to `/etc/init.d/` does not start: `rcS` lists that folder before the writable overlay is mounted.

## Notes

- The unit's clock runs at UTC+6. Convert before matching lines in `kvmd.log` to local time.
- Firmware 1.10.0 wants a password of 10 to 63 characters with an uppercase letter, a lowercase letter, a digit and a symbol.
- An image holds the `patches/` modules but not `rootfs/` or `webui/`: run `provision.sh` after a flash.
- GL.iNet's 1.11.0 beta starts with SSH off unless `/etc/kvmd/user/ssh.conf` says `enabled=1`. `provision.sh` writes that file, and a flash keeps it.
- Vendor images are named `glkvm-RM10-<version>-<build>.img`.

## Layout

| Path | Contents |
| --- | --- |
| `tools/` | the scripts, `override.yaml.example`, and the probes that measure VNC, memory and the USB gadget |
| `patches/` | changed kvmd modules in the layout of site-packages; each carries a banner saying what it changes and why, and `MANIFEST` names the firmware each applies to |
| `rootfs/` | changed firmware files outside kvmd; the banner names the vendor file's MD5, which `apply-file.sh` checks before installing |
| `webui/` | `glkvm-extras.js`, which adds phone gestures, the free-space check and the SSH switch to GL.iNet's page; `tools/apply-webui.sh <ip>` installs it and `--revert` removes it |
| `carried/` | GL.iNet files that a newer base dropped (kvmd's VNC and IPMI apps from 1.10.0), with a hash list |
| `contrib/` | the TigerVNC decoder fix, its regression test and build notes |
| `baseline/` | the state of a unit before any change |
| `extracted/` | configuration files from GL.iNet's firmware image |
| `firmware/` | `fetch.sh` and `SHA256SUMS`; the images are fetched on demand |
| `wheels/` | prebuilt Python packages and the OCR libraries for the unit |
| `FINDINGS.md`, `PLAN.md`, `IDEAS.md` | measurements, the first plan and ideas |
