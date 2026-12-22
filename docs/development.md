# Development

| Step | Command |
| --- | --- |
| Run the offline checks | `./tools/selftest.sh --ci` |
| Prove the checks can fail | `./tools/verify-gates.sh` |
| Prove the publish guard can fail | `./tools/verify-publish-gates.sh` |
| Lint shell | `shellcheck -S warning -e SC2029 tools/*.sh` |

`gates.toml` holds the first and the last of these. Run `./tools/checkpoint.sh <ip> <label>` before and after a change that touches a unit, and `./tools/drift.sh <ip>` to see what moved. Each patched module carries a banner stating what it changes and why, and `patches/MANIFEST` scopes it to the firmware it applies to. Commit messages follow Conventional Commits.
