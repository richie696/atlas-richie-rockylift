# Contributing

Thanks for taking the time to contribute. This is a small single-maintainer bash tool, so
the bar is simple: keep it safe, keep it idempotent, keep the documentation true.

## Before you open an issue

- Search the existing issues first.
- For a bug, use the **Bug report** template and include the output of
  `bash run-upgrade.sh --audit`, with host names, IP addresses and any credentials redacted.
- For a security problem, do **not** open an issue. See [SECURITY.md](SECURITY.md).
- For a feature, use the **Feature request** template and describe the upgrade scenario it
  applies to.

## Before you open a pull request

1. Syntax: `ls run-upgrade.sh scripts/*.sh scripts/lib/*.sh | xargs -n1 bash -n` must pass.
2. Layout: `run-upgrade.sh` stays at the repository root; the 16 step scripts and `lib/` stay
   siblings inside `scripts/`. Every step script sources `lib/common.sh` relative to its own
   directory, so moving one without the other breaks it.
3. Idempotency: every step script must be safe to re-run. The driver re-runs steps after each
   reboot and after a failure.
4. No hardcoding that only holds on one machine: no fixed NIC name, no fixed target minor
   version, no fixed mirror host. All three were real defects this project already had to fix.
5. Never commit credentials, connection helpers, internal host names, internal IP addresses
   or customer data paths.
6. Documentation: if behaviour changes, update **both** `README.md` and `README.zh.md` and
   keep them structurally identical. Commands, paths, event names, package versions and
   numbers must be byte-identical across the two languages.
7. Say how you verified it: source version, target version, which step, and what the audit log
   showed. Testing on a disposable virtual machine is strongly preferred, because these
   scripts run as root and rewrite the boot loader and the network configuration.

## Commit and pull request style

- One logical change per commit, imperative subject line.
- The pull request description states what changed, why, and how it was verified.
- Contributions are accepted under the MIT license of this repository; there is no CLA.

## Code of conduct

Participation is governed by [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md).
