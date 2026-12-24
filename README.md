# glkvm-firmware

Custom firmware and provisioning tools for the GL.iNet Comet Pro (GL-RM10) KVM: the classic PiKVM UI, VNC with a picture, OCR, Prometheus, Redfish and virtual media on top of GL.iNet's own `kvmd`.

![The patched front LCD showing the K&M, HD-IN, HD-OUT and USB cards](docs/images/lcd-cards.png)

## Quick start

You need a Comet Pro (GL-RM10) on firmware 1.10.x with its web password set, and a computer on the same network with `git`, `ssh`, `curl` and Python 3 (Linux, macOS, or Git Bash on Windows).

```sh
git clone https://github.com/heidrickla/glkvm-firmware
cd glkvm-firmware
./tools/provision.sh
```

It asks for the KVM's IP address, its web password (hidden, used once) and whether to keep the KVM's sign-in on, which is the default. It then lists every change and waits for a yes. A first setup that fails puts the KVM back as it was.

The run ends with `=== done ===` and the addresses: the GL.iNet page at `https://<ip>/`, the classic PiKVM page at `https://<ip>:8888/` and VNC at `<ip>:5900`.

| To | Run |
| --- | --- |
| Update, or repair after a firmware flash | `./tools/provision.sh <ip>` again; it keeps your answers |
| Turn the KVM's sign-in off or on | `./tools/provision.sh <ip> --sign-in off` (or `on`) |
| Set up without questions | `./tools/provision.sh <ip> --yes --password-file <file>` (the file's first line is the password) |
| Put GL.iNet's files back and remove this computer's key | `./tools/deprovision.sh <ip>` |
| Check a unit without changing it | `./tools/selftest.sh --with-device <ip>` |

The first failure to expect is `the KVM refused the password`. Sign in at `https://<ip>/` to check it. With two-factor sign-in on, type the 6-digit code right after the password. If the key cannot be added this way, [add it by hand](docs/ssh-key.md).

## What it provides

| Feature | Detail |
| --- | --- |
| Classic PiKVM UI | `:8888`, enabled by uncommenting the server block GL.iNet ships disabled; the Vue UI stays on `:443` |
| Permanent streamer | `kvmd.streamer.forever: true` in `/etc/kvmd/override.yaml` gives the classic UI, `/api/streamer/snapshot` and OCR a picture |
| VNC | `:5900`, autostarts; H.264 for TigerVNC 1.13 and later, JPEG for everything else (needs the two `patches/kvmd/apps/vnc/` modules) |
| 1440p H.264 on Windows | patched TigerVNC build in `contrib/tigervnc-windows-h264/` (upstream TigerVNC PR 2153) |
| OCR | `tools/ocr.sh` reads the attached host's screen, by region |
| Prometheus | metrics at `/api/export/prometheus/metrics`, from the patched `export.py` |
| Redfish | power control over HTTPS at kvmd's own `/redfish/v1`, in place of IPMI; the ATX patch makes `PowerState` agree with the ATX board |
| Virtual media | `tools/msd.sh` uploads, attaches and detaches an ISO; the web page refuses an image larger than the free space before sending it |
| Phone gestures | on the web page's video: tap to click, hold and drag, two fingers to scroll, two-finger tap for a right click |
| SSH switch | Settings > Security in the web page turns the KVM's SSH server off and on, and the choice survives a restart |
| Sleeping computers | opening or closing the web page no longer wakes the computer; a key or a mouse movement still does |
| WiFi setup check | the WiFi API accepts only IP addresses as a static address, which GL.iNet fixed after 1.10.3 |
| EDID | `tools/edid.sh` reads and selects [display presets](FINDINGS.md#hdmi-timings-and-edid-presets), including 1080p120, 1440p60 and 4K30. Changing presets reconnects the display. |
| Front LCD | `tools/panel.sh` draws on the 456x180 panel in GL.iNet's own style |
| Checkpoints | `tools/checkpoint.sh`, `drift.sh` and `restore-checkpoint.sh` snapshot, diff and roll back site-packages and `/etc/kvmd` |
| HTTP/2 guard | HTTP/2 is off on `:443` and `:8888` while the unit's nginx is older than 1.31.9 or 1.30.7, for CVE-2026-123007 |
| Custom images | `tools/bake-image.sh` builds a signed image with provisioning inside and `tools/flash.sh` flashes it: [building custom firmware](docs/firmware.md) |
| Sign-in | on, as GL.iNet ships it; `--sign-in off` opens the pages, API and Redfish to everyone on the network. An image from `bake-image.sh` has it off |

## Provisioning

`provision.sh` is idempotent, verifies every step and refuses hostnames (mDNS can hit the wrong unit). It installs everything under `patches/`, `rootfs/` and `webui/` and restarts kvmd once for the batch. On firmware without kvmd's VNC app (1.10.3), it adds GL.iNet's own from `carried/`.

- The SSH key is `.ssh-glkvm/id_ed25519` in this folder, made on the first run and kept after that. The KVM's API replaces its whole key list, so the keys already there are read first and sent back with it.
- `/etc/kvmd/override.yaml` is validated with `kvmd --dump-config` before it is kept; the previous one is restored if validation fails.
- It stops before changing anything else if the KVM's `override.yaml` holds settings the repo copy does not, and lists them. Pass `--force` to overwrite anyway.
- The scripts reach the KVM over SSH. If SSH is switched off, turn it on in the web page first.
- `deprovision.sh` restores GL.iNet's files from the copies kept on the KVM. `--keep-key` leaves this computer's SSH key.

## Documentation

- [docs/firmware.md](docs/firmware.md): build, sign and flash a custom image, start your own programs at boot, and what each folder holds
- [docs/ssh-key.md](docs/ssh-key.md): add the SSH key by hand
- [docs/firmware-diff-1.8.1-to-1.10.0.md](docs/firmware-diff-1.8.1-to-1.10.0.md): what GL.iNet changed between two firmware versions
- [FINDINGS.md](FINDINGS.md): how the hardware and firmware work, each claim tagged with how it was established
- [contrib/tigervnc-windows-h264](contrib/tigervnc-windows-h264/README.md): the TigerVNC decoder fix and its build
- [docs/development.md](docs/development.md): the checks to run before a change

## License

MIT for this repository's own code and documentation ([LICENSE](LICENSE)). Third-party material keeps its own terms: `patches/kvmd` and `carried/` are GL.iNet's GPLv3 fork of PiKVM's `kvmd` (source: [gl-inet/glkvm](https://github.com/gl-inet/glkvm)), `contrib/tigervnc-windows-h264` is TigerVNC (GPL-2.0-or-later), `extracted/` holds configuration files from GL.iNet's firmware image, and `wheels/` carries prebuilt aarch64 wheels and Ubuntu arm64 libraries under their upstream licenses.
