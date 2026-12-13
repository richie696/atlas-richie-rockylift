# Atlas Richie RockyLift

> English | [简体中文](README.zh.md)
>
> **CentOS 7 → Rocky Linux 8 / 9 / 10 in-place upgrade driver**: built on ELevate + leapp, advancing hop by hop, resuming across reboots, with hard gates, mirror selection and a structured audit.
> Atlas Richie is the author's personal brand; RockyLift is the project name.

> Measured baseline: **CentOS Linux 7.5.1804 → Rocky 8.10 → Rocky 9.9 → Rocky 10.3 (Red Quartz)** (the whole chain ran through on the test machine).
> This set of scripts is now **driven uniformly by `run-upgrade.sh`**: run a single command as root on the target server,
> and the driver determines which hop it is on and resumes across reboots, until the target major version is reached.
> Every step script can still be **executed individually**, and all logs land in `/root/upgrade/logs/`.

## 📖 Table of contents

- [🚀 How to use](#-how-to-use)
- [🗺️ Flow and state machine](#-flow-and-state-machine)
- [📦 Script inventory](#-script-inventory)
- [🧩 Key technical decisions](#-key-technical-decisions)
- [🚧 Blockers and remediation](#-blockers-and-remediation)
- [⚠️ Rollback key points](#-rollback-key-points)
- [🔍 Acceptance checklist](#-acceptance-checklist)
- [🐛 Script defects fixed in this round](#-script-defects-fixed-in-this-round)
- [📝 Audit log](#-audit-log)
- [⚡ Fastest mirror switch](#-fastest-mirror-switch)
- [🧩 Two things not yet automated](#-two-things-not-yet-automated)
- [🧪 Verification status (important)](#-verification-status-important)
- [📎 References](#-references)
- [🤝 Contributing](#-contributing)
- [🔐 Security reporting](#-security-reporting)
- [📄 License](#-license)

---

## 🚀 How to use

### 1. Deploy to the target server

```bash
# On the target server (root)
mkdir -p /root/upgrade/scripts
# Upload this whole directory (run-upgrade.sh, lib/, all scripts 01~13)
# For example, from the jump host: scp -r atlas-richie-rockylift/* root@<target-host>:/root/upgrade/scripts/
```

> The directory name matches the repository name: `atlas-richie-rockylift`. The old names `rocky9-upgrade` (the script set was originally written only for the 9→10 hop) and `centos-to-rocky-upgrade` are both historical leftovers.
> Key constraint: `run-upgrade.sh` must stay one level above `scripts/`; the 16 step scripts and `scripts/lib/` must stay siblings inside `scripts/` (the step scripts source the common library by relative path).

### 2. One command all the way (resuming across reboots)

```bash
cd /root/upgrade/scripts
bash run-upgrade.sh --status     # first look at the current state and what to do next (does not touch the system)
bash run-upgrade.sh --dry-run    # then look at which steps will be executed (does not touch the system)
bash run-upgrade.sh              # actually execute; it reboots by itself at the reboot point
# after the machine comes back, run the same command again to continue (the driver resumes by the actual state of the system)
```

| Argument | Effect |
|---|---|
| (none) | Execute / resume the next step |
| `--status` | Only print the current system, the pending transaction, the failure marker and the next step |
| `--dry-run` | Only print the steps that will be executed, without touching the system |
| `--audit` | Print the audit timeline, key decisions, anomalies and evidence paths |
| `--to N` | Target major version, default `10`; `--to 9` means upgrade only up to Rocky 9 and stop. When used together with `--auto-resume`, that target is written into the `ExecStart` of the resume unit (see the description below) |
| `--no-reboot` | Only warn at the reboot point instead of rebooting automatically (use it when you want to pick the reboot window yourself) |
| `--auto-resume` | **One command all the way**: after installing the systemd resume unit it **immediately starts this upgrade through it**, so the driver runs under systemd from the first hop and every later reboot resumes automatically. The unit's `ExecStart` carries `--to <currently resolved target major version>`, so after the reboot it will not go past that target |
| `--clear-failed` | Clear the failure marker written by the driver after you have investigated (the original content is kept as `FAILED.bak-<timestamp>`); it only clears the driver's own marker and never touches the leapp one |

### 3. Three execution modes

| Mode | Command | Applicable scenario |
|---|---|---|
| Fully automatic driver | `bash run-upgrade.sh` | Regular upgrade; re-run the same command after the reboot |
| Driver + auto-resume (recommended) | A single command: `bash run-upgrade.sh --auto-resume [--to N]` | Long multi-hop chains, wanting zero manual intervention; the unit starts the run right after it is installed and every later reboot resumes automatically; on failure the unit is disabled automatically and a failure marker is left, so there is no infinite reboot loop |
| Step by step manually | `bash scripts/10-prepare-el9toel10.sh`, `bash scripts/11-preupgrade-el9toel10.sh` … | Troubleshooting, only wanting to do one hop, wanting to confirm step by step |

#### Target semantics when `--auto-resume` is combined with `--to`

The unit generated by `--auto-resume` writes the **target major version resolved in this run** into `ExecStart`, in a form like:

```ini
ExecStart=/bin/bash /root/upgrade/scripts/run-upgrade.sh --to 9
```

Therefore the unit installed by `bash run-upgrade.sh --auto-resume --to 9` will, **after every reboot, resume only up to Rocky 9 and run the `09` verification**, and will not go past the target you specified and continue up to Rocky 10 (without `--to` it is the default target `10` that gets written into the unit).

| Scenario | Behaviour |
|---|---|
| `--auto-resume` (without `--to`) | The unit is written with `--to 10`, and after the reboot it resumes all the way to Rocky 10 |
| `--auto-resume --to 9` | The unit is written with `--to 9`, it stops at Rocky 9 and runs the `09` verification; a reboot will not rush ahead to Rocky 10 |
| Want to change the target later | Run `bash run-upgrade.sh --auto-resume --to <new target>` once more to overwrite the unit, then `systemctl daemon-reload` (the script itself does this) |

After the installation you can use `systemctl cat rocky-upgrade-resume.service` to confirm that the `--to` inside `ExecStart` is what you expected.

> ⚠️ There must be a **snapshot or full backup before the upgrade**: leapp does not provide an automatic rollback, and this is the only reliable way back.
> Business services must be stopped during the upgrade window (each hop reboots twice).

---

## 🗺️ Flow and state machine

```mermaid
flowchart TD
    A[run-upgrade.sh] --> B{Probe system}
    B -->|CentOS 7| C[01 Switch mirrors + upgrade to 7.9<br/>reboot if needed]
    C --> D[02 Install ELevate leapp]
    D --> E[03 Preupgrade and 03b clear blockers<br/>converge in at most 3 rounds]
    E -->|Errors=0 Inhibitors=0| F[04 leapp upgrade<br/>reboot twice]
    F --> G[05 Verify Rocky 8]
    G --> H[06 Align leapp to the self-consistent combination]
    H --> I[07 Preupgrade and 07b clear blockers]
    I -->|0/0| J[08 leapp upgrade<br/>reboot twice]
    J --> K[09 Verify Rocky 9]
    K --> L[10 Switch to the official el9toel10 stack]
    L --> M[11 Preupgrade and 11b clear blockers]
    M -->|0/0| N[12 leapp upgrade<br/>reboot twice]
    N --> O[13 Verify Rocky 10 + clean up leftovers]
    B -->|Rocky 8| H
    B -->|Rocky 9| L
    B -->|Rocky 10| O
    O --> P[Done]
```

Every time the driver starts it decides the next step by the **actual state of the system**, without relying on memory:

| Detected state | How the driver decides | Action |
|---|---|---|
| `/boot/initramfs-upgrade*.img` exists | leapp automatically removes it and its boot entry after a successful upgrade, so its existence means the transaction is ready | Reboot directly into the upgrade environment |
| `/var/lib/leapp/.leapp_upgrade_failed` exists | The upgrade transaction failed | Hard stop, handle it per the rollback key points |
| `/root/upgrade/FAILED` exists | The driver's last run failed | Hard stop, investigate and delete that file before continuing |
| A new kernel is installed but `uname -r` is still the old one | The new kernel has to be booted first (after 01) | Reboot |
| `ID=centos MAJOR=7` | Starting point | Go through 01 → 02/03/03b/04 |
| `ID=rocky MAJOR=8 / 9` | Intermediate hop | Go through the corresponding hop |
| `ID=rocky MAJOR>=target` | The target has been reached | Run the corresponding verification script (05/09/13) |

---

## 📦 Script inventory

| # | Script | Effect | Key output |
|---|---|---|---|
| — | `run-upgrade.sh` | **Generic driver**: automatically determines the hop count, the preupgrade convergence loop, resuming across reboots, hard gates | `logs/run-upgrade.log`, `state.env` |
| — | `scripts/lib/common.sh` | Common library: logging, version detection, leapp determination, target version resolution, preflight checks, reboots | — |
| — | `scripts/lib/mirror.sh` | **Mirror speed test and switching**: selects the fastest source by the speed measured on this machine, restores automatically on failure | `MIRROR` in `state.env` |
| — | `scripts/lib/audit.sh` | **Audit log**: structured event stream, step boundaries, snapshot and evidence retention, timeline summary | `audit/audit.log` and the like |
| 01 | `scripts/01-prepare-centos7.sh` | **Hard dependency precheck before switching the source (install what is missing)** + baseline backup + probe of the mirror reachability + switch to the vault source + upgrade to 7.9.2009 + **dependency completion (dnf bootstrapped with yum)** | `backup/<timestamp>/`, `logs/prereq-install.log` |
| 02 | `scripts/02-prepare-elevate-el7.sh` | Write the ELevate el7 source, install leapp / leapp-upgrade / leapp-data-rocky | leapp available |
| 03 | `scripts/03-preupgrade-el7toel8.sh` | 7→8 preupgrade, records the pre-upgrade IP baseline | `logs/03-preupgrade-el7toel8.out` |
| 03b | `scripts/03b-fix-blockers-el7toel8.sh` | Uninstall removed drivers / answer the confirmation items / remove EL7 third-party packages | Blockers cleared |
| 04 | `scripts/04-upgrade-el8.sh` | 7→8 upgrade transaction + confirm the boot entry + reboot | `logs/leapp-upgrade-el8.out` |
| 05 | `scripts/05-verify-el8.sh` | Verify Rocky 8 + compare against the IP baseline | Acceptance log |
| **06** | **`scripts/06-prepare-el8toel9.sh`** | **Align the leapp trio to the only self-consistent combination (the core blocker of 8→9)** | repomap 1.2.1 + data stream 3.0 |
| 07 | `scripts/07-preupgrade-el8toel9.sh` | 8→9 preupgrade, **the target minor version is resolved automatically** | `logs/07-preupgrade-el8toel9.out` |
| 07b | `scripts/07b-fix-blockers-el8toel9.sh` | Install vdo / add prod-certs / comment out in sshd / delete rocky-logos | Blockers cleared |
| 08 | `scripts/08-upgrade-el9.sh` | 8→9 upgrade transaction + reboot | `logs/leapp-upgrade-el9.out` |
| 09 | `scripts/09-verify-el9.sh` | Verify Rocky 9 + compare against the IP baseline | Acceptance log |
| **10** | **`scripts/10-prepare-el9toel10.sh`** | **Switch to Rocky's official el9toel10 stack: fix the exclude / disable the ELevate source / remove the el8toel9 leftovers** | leapp 0.22.0 + el9toel10 0.25.0 |
| 11 | `scripts/11-preupgrade-el9toel10.sh` | 9→10 preupgrade, **the target minor version is resolved automatically** | `logs/11-preupgrade-el9toel10.out` |
| 11b | `scripts/11b-fix-blockers-el9toel10.sh` | Move away the dhclient leftover config / **ifcfg→keyfile (interface detected dynamically)** / uninstall unsigned packages / clean up broken links / assess libdb | Blockers cleared |
| 12 | `scripts/12-upgrade-el9toel10.sh` | 9→10 upgrade transaction + reboot | `logs/leapp-upgrade-el10.out` |
| 13 | `scripts/13-verify-el10.sh` | Verify Rocky 10 + clean up three leftovers (leftover bundled packages / malformed source files / an invalid leapp stack) | Acceptance log |

## 🧩 Key technical decisions

### 1. Two-layer structure: a generic driver + individually runnable step scripts

| Layer | What it takes on | Why the split is like this |
|---|---|---|
| `run-upgrade.sh` | Decides which hop it is on, the preupgrade convergence loop, resuming across reboots, unified reboots, hard stop on failure | The hard part of the upgrade chain is not any single command, but "which step to do now" and "when it is safe to reboot". Concentrating those decisions in one place reduces the step scripts to idempotent single actions |
| `01`~`13` | Each does exactly one thing, each writes its own log | During troubleshooting you can re-run just one step; if the driver breaks you can fall back to manual step-by-step execution instead of losing the whole set |
| `scripts/lib/common.sh` | Version detection, leapp determination, target version resolution, IP baseline, reboots | If the decision logic is scattered across every script, inconsistencies like "04 checks Errors, 07 checks something else" inevitably appear; the gate idling of the previous round came about exactly that way |

### 2. The gate basis of leapp is the standard output, not the report file

leapp prints only the summary lines `Errors:` / `Inhibitors:` to standard output (`_print_reports_summary` in `leapp/utils/output.py`); those two lines are not in `/var/log/leapp/leapp-report.txt`.

Consequence: any gate that greps the report file for those two lines will always judge the run as passing — this is the most dangerous kind of defect, because it raises no error, it simply never blocks.

Therefore the decision order of `leapp_gate()` is:

1. Primary basis: the summary lines in the standard output log of the leapp command (`logs/0X-preupgrade-<hop>.out`, which must have the same name as the `OUT` actually written by the preupgrade script);
2. Fallback: count `^Risk Factor:.*(inhibitor)` and `(error)` line by line in the report body (template see `leapp/utils/report.py`, the flag values come from `leapp.reporting.Groups`);
3. If neither can be obtained → terminate immediately, do not guess.

### 3. Automatic target minor version resolution: check the official path table first, then verify the mirror really has it

The three rules of `resolve_target_release()`:

| Determination | Basis | Result |
|---|---|---|
| Officially supported path | The target list registered for the current version in `upgrade_paths.json` | Hit → do not pass any `LEAPP_DEVEL_*` variable |
| It really exists on the mirror | curl probing `<ver>/BaseOS/x86_64/os/repodata/repomd.xml` on the **distribution source currently in effect on this machine** returns 200 (official source as fallback) | Old minor versions get delisted; being in the table does not mean it can still be fetched |
| Neither hits | — | Only then pass `LEAPP_DEVEL_TARGET_RELEASE` + `LEAPP_UNSUPPORTED=1` |

The probing source must follow the source currently in effect on this machine: 06 has already used `scripts/lib/mirror.sh` to switch the Rocky source to the mirror that measured fastest, and the upgrade transaction also fetches its packages from those sources; **getting a 200 on a different source does not mean the transaction can fetch the packages**.

#### Measured conclusions (2026-12-04)

- On the mirrors, Rocky 9 has only **9.9** left: the BaseOS repomd of 9.0~9.8 **returns 404 on both Aliyun and the official sources** (the directories are still there, the contents have been delisted).
- The `upgrade_paths.json` of `leapp-upgrade-el8toel9-1:0.22.0-3.el8.elevate.1` registers only `8.10 → [9.0 … 9.6]`, **not 9.9**.
- Therefore 8→9 inevitably takes the third rule: 9.9 is selected and the devel variables are passed.

Why we cannot "let leapp pick by itself without the variables": `get_target_version()` in `leapp/cli/commands/command_utils.py` takes `target_versions[-1]`, which under 8.10 is **9.6**; and 9.6 has been delisted, so the upgrade transaction would fetch no packages at all. With `LEAPP_DEVEL_TARGET_RELEASE` set, `vet_upgrade_path()` uses the value as is and does not validate it against the path table — this is behaviour written down in the leapp source code, not a workaround.

The probe return code of every candidate is written as one `mirror_probe` audit event, the candidate list as one `target_candidates`, and the selected result as `target_release` (including the source that matched). The next time "all probes failed" happens there is no need to guess — just read the audit.

### 4. The toolchain combination differs for each hop and cannot be reused across hops

| Hop | Combination | Why |
|---|---|---|
| 7→8 | The leapp of ELevate el7 + `leapp-data-rocky` | CentOS 7 is already EOL, only the ELevate source provides the el7 build of leapp |
| 8→9 | Pinned `leapp-0.20.0-2.el8_10` / `python3-leapp-0.20.0-2.el8_10` / `leapp-deps-0.20.0-2.el8_10` + `leapp-upgrade-el8toel9-1:0.22.0-3.el8.elevate.1` | repomap has two independent dimensions that must match at the same time: the format version (compared by hardcoded values in the loader) and the data stream major version (checkconsumedassets judges the inhibitor). In measurement only 0.22.0-3 simultaneously satisfies "format 1.2.1 + data stream 3.0 + upgrade_paths contains rocky" |
| 9→10 | Rocky's official `leapp-0.22.0-1.el9` + `leapp-upgrade-el9toel10-0.25.0-2.el9_9` | The official packages ship repomap 2.0.0 / data stream 5.0, `upgrade_paths.json` (rocky 9.9 → 10.3), `prod-certs/10.x` and `RPM-GPG-KEY-Rocky-10` |

Two preparatory actions that must come first (both are in the scripts):

- When the `exclude` in `/etc/dnf/dnf.conf` contains `leapp`, dnf treats install / remove / download alike, so the leapp packages cannot be found, cannot be installed and cannot be removed → 06 and 10 first change that line back to `exclude=snactor`;
- ELevate's el9toel10 carries `epoch:1`, which overrides the official `0.25.0-2.el9_9` → 10 simply sets `enabled=0` on `ELevate.repo`, cutting it off at the source.

### 5. 9→10 needs no custom target source

In leapp's internal `_DISTRO_REPOFILES_MAP`, rocky `10` and `9` use source files with the same name, so Rocky 10's target repositories can simply be switched with dnf `--releasever 10.3`; `leapp_upgrade_repositories.repo` (ELevate's `rocky9-*` set) on the other hand has to be removed, otherwise it points at the wrong source.
`set_etc_releasever` only writes when the releasever file already exists or when RHUI is used, so not writing on this machine is actually the correct behaviour.

### 6. ifcfg → keyfile must be done before the upgrade

Rocky 10 no longer reads `/etc/sysconfig/network-scripts/ifcfg-*`. This is the only risk point on the whole chain where "the upgrade succeeds but the machine cannot connect after it boots", so 11b performs the migration already in the preupgrade phase:

- Use `nmcli connection migrate` to convert to keyfile (keeping the UUID and all parameters);
- Do not hardcode interface names: iterate over all `ifcfg-*` (skipping `lo`), which fits multi-NIC machines;
- Compare the complete IP set before and after the migration; if it changes, terminate immediately and point at the backup under `backup/network/`.

### 7. Reboots are managed by the driver; the step scripts do not reboot by themselves

After `leapp upgrade` completes it only prints `Reboot the system to continue` and does not reboot for you. The driver passes `UPGRADE_DRIVER=1`, which makes 04 / 08 / 12 only prepare the transaction, and then the driver confirms that `/boot/initramfs-upgrade*.img` exists (using glob, not a hardcoded filename) before rebooting in a unified way — otherwise the driver process would be interrupted by the reboot it triggered itself.

After a successful upgrade leapp removes the upgrade initramfs and the corresponding boot entry, so "the upgrade initramfs exists" is equivalent to "the transaction is ready and waiting for a reboot". At startup the driver looks at this first, and only then at the failure markers.

### 8. Uninstall leapp only on the last hop

After the upgrade to Rocky 10 the el9 leapp toolchain is already unusable (in measurement `leapp --version` reports `importlib StopIteration` directly, and the python3.9 interpreter is gone as well). But it cannot be removed on the intermediate hops, otherwise the next hop has no tooling. So the cleanup is placed only in 13, and the comment in 13 explicitly states "in the `--to 9` scenario use 09, do not run the cleanup of this step".

### 9. CentOS 7 base dependency precheck: install what is missing instead of waiting for a hop to fail

A minimally installed CentOS 7 often lacks `python3` / `dnf` / `grubby`. A missing one **does not raise an error, it silently degrades** — for example `mirror_switch_rocky` without `python3` only emits a `log_warn` "keeping the existing source" and carries on, and the upgrade transaction may then fail to fetch packages while building the target userspace. So the dependencies must be completed before the first hop starts, not looked into after some hop fails.

The precheck has two tiers with different boundaries:

| Tier | Call site | What is checked | What happens when something is missing |
|---|---|---|---|
| `pre` | `1.0` of 01 (**before** switching the source) | 6 hard dependencies: `bash yum rpm systemctl ip curl` | Try installing from the existing source first; if still missing, abort — **never switch the source blindly** |
| `post` | `1.6` of 01 (**after switching the source and upgrading to 7.9**) | 25 required + 4 optional | Complete from the now-ready vault source; required missing → abort, optional missing → warn only |

There are two ordering dependencies inside `post`. First, `dnf` is itself the tool used to install the rest, so when it is missing it is **bootstrapped with `yum` first** (`dnf` on CentOS 7 comes from the `extras` repository, which the sources written in 1.3 already include). Second, **this tier must run after `1.5 yum update` has brought the system to 7.9**: the dnf stack from the 7.9 vault cannot run on a userspace that has not been upgraded yet — measured on the real machine, `dnf --version` crashes with `ImportError: /lib64/libmodulemd.so.1: undefined symbol: g_log_structured_standard`; the machine had glib2 2.54.2 at the time (`nm -D --defined-only` finds 0 such symbols), while the vault `updates` provides 2.56.1-9.el7_9. So the dependency completion lives in `1.6`, not in `1.4`.

The command-to-package mapping is not guessed; it is hardcoded by the actual RPM provider: `systemctl`→`systemd`, `ip`→`iproute`, `awk`→`gawk`, `nmcli`→`NetworkManager`, `lsblk`→`util-linux`, `ping`→`iputils`, while `sort/uniq/cut/tr/wc/date/uname/df/du/tee/sha256sum/readlink` all come from `coreutils`.

The installation result **is decided by whether the command really exists**, not by the package manager exit code: after installing, everything is re-checked, and a still-missing required item calls `die`. The whole output is kept in `logs/prereq-install.log`, and the audit log records a `prereq` event.

The package manager is chosen by **whether it can actually execute**, never by whether the command exists: `dnf_usable()` really runs `dnf --version` once. If dnf is still unusable after the install, it is first repaired with `yum reinstall dnf python2-libdnf libdnf`; if it is still unusable, the remaining dependencies are installed with `yum` instead and the audit log records `dnf_state=broken`. This does not block the run: on the CentOS 7 hop only `01` and `lib/mirror.sh` use dnf, and `mirror.sh` already falls back to `yum`.

---

## 🚧 Blockers and remediation

Every row of the tables below was actually encountered in measurement and its remediation verified effective; the corresponding remediation is baked into `03b` / `07b` / `11b`, and the driver runs "preupgrade → remediate → re-check" for at most 3 rounds.

### 7→8

| Blocker | Cause | Remediation (03b) |
|---|---|---|
| A removed kernel driver is still loaded | RHEL8 removed `pata_acpi` / `ata_piix`; still loading them blocks the upgrade | Uninstall with `modprobe -r` |
| answerfile confirmation item unanswered | `remove_pam_pkcs11_module_check` | `leapp answer --section ...confirm=True` |
| EL7 third-party packages | `docker-ce` / `containerd.io` / `kubectl` and the like have no corresponding package in the target version | `yum remove` before the upgrade |

### 8→9

| Blocker | Cause | Remediation (07b) |
|---|---|---|
| Cannot perform the VDO check | The `vdo` package is missing, so the check cannot run | Install `vdo` (this machine has no VDO device, so the check naturally passes) |
| Cannot find the product certificate file | `prod-certs/9.9` is missing | Extract it from Rocky's official `leapp-upgrade-el8toel9` package and complete it (that certificate only serves RHSM; Rocky does not use subscription management, so this is a formal check) |
| Possible problems with remote login using root | `sshd_config` was not modified locally, and rpm will replace that file | Append a comment to the `PermitRootLogin yes` line → rpm no longer replaces it, and root password login is preserved |
| `rocky-logos` file conflict | The el9 `rocky-logos` turns the directory into a symlink, which conflicts with the el8 files | Remove `rocky-logos` / `rocky-backgrounds` before the upgrade |

### 9→10

| Blocker | Cause | Remediation (11b) |
|---|---|---|
| Upgrade inhibited due to usage of development variables | `LEAPP_DEVEL_TARGET_RELEASE` was passed during the preupgrade | When the target is inside the official path table, remove the variable and re-run; `LEAPP_UNSUPPORTED` is not needed |
| Deprecated DHCP plugin configured | `/usr/lib/NetworkManager/conf.d/10-dhcp-dhclient.conf` says `dhcp=dhclient`. That file was generated by leapp itself in the 7→8 hop and belongs to no RPM (`rpm -qf` returns not owned), which is why the report says it cannot be found under `/etc/NetworkManager` | Back it up and move it out of that directory (machines with a static IP never used a DHCP client anyway) |
| Legacy network configuration found | `ifcfg-*` is still there | `nmcli connection migrate` + IP comparison (see decision 6) |
| Packages not signed by the distribution vendor | Non-officially signed packages such as `elevate-release` / `kernel-workaround` | Uninstall them before the upgrade, and reinstall them from the official source afterwards |
| Broken systemd unit | `vdo.service` points at a file that no longer exists | Back it up and move the broken link out of `multi-user.target.wants/` |
| libdb dependency (MEDIUM, not blocking) | Rocky 10 no longer contains libdb | 11b scans `/opt` and `/usr/local` for business processes that link against libdb; if any is found, the data has to be migrated first (`db_converter`) |

---

## ⚠️ Rollback key points

> **leapp does not provide an automatic rollback.** There must be a snapshot or full backup before the upgrade, and this is the only reliable way back.

| Scenario | Criterion | Remediation |
|---|---|---|
| The upgrade transaction failed | `/var/lib/leapp/.leapp_upgrade_failed` exists | The driver hard-stops. Do not retry the upgrade, restore from the backup; the leapp logs are in `/var/log/leapp/` |
| A driver step failed | `/root/upgrade/FAILED` exists (with the time and rc) | Investigate, delete that file, then re-run `run-upgrade.sh`; the `--auto-resume` unit is also disabled automatically, avoiding an infinite reboot loop |
| The upgrade succeeded but the network is down | The verification step `compare_ip_baseline` reports a mismatch | `backup/network/` holds the pre-migration `ifcfg-*.orig`; restore with it — Rocky 10 only accepts keyfiles under `/etc/NetworkManager/system-connections/` |
| The business behaves abnormally after the upgrade and the old system has to be restored | — | The old el8 / el9 kernels are kept during the rollback window (13.12 lists them) and you can boot the old kernel from GRUB; but changes at the file system level are irreversible and still require a snapshot |
| The preupgrade never converges | There are still blockers after 3 consecutive rounds | The driver terminates; a human has to look at `/var/log/leapp/leapp-report.txt` |

---
## 🔍 Acceptance checklist

After each hop ends, the driver automatically runs the corresponding verification script (`05` / `09` / `13`). The measured acceptance results of the last hop (test machine):

| Item | Expected | Measured value |
|---|---|---|
| Distribution | Rocky Linux 10.x | Rocky Linux release 10.3 (Red Quartz) |
| Kernel | el10_3 | `6.12.0-264.21.1.el10_3.x86_64` |
| glibc / systemd | el10 | `2.39-147.el10_3` / `257-33.el10.rocky.0.1` |
| dnf / rpm | el10 | `4.20.0-28.el10.rocky.0.1` / `4.19.1.1-29.el10_3` |
| openssh-server | el10 | `9.9p1-34.el10_3` |
| podman | el10 | `6.1.4-1.el10_3` |
| Services | sshd / NetworkManager / chronyd all active | All active, `systemctl --failed` = 0 |
| Network | IP / gateway / DNS identical to before the upgrade | All preserved (item by item identical to the pre-upgrade IP baseline) |
| Network configuration form | Only keyfiles remain | `ens192.nmconnection` in effect, leftover ifcfg = 0 |
| Repositories | All point to Rocky 10 | baseos / appstream / extras are all Rocky Linux 10 |
| Signing | The Rocky 10 GPG key is in the keyring | `RPM-GPG-KEY-Rocky-10` ✅ |
| Dependency integrity | `dnf check` is clean | Clean, dnf has no failed loading warnings |
| Business data | Intact | The business data directories and archived files under `/opt` are all intact, unaffected by the upgrade |
| Old kernels | Kept | The old el8 / el9 kernels are all present |
| leapp toolchain | Removed after the last hop | The `leapp` command is gone |

---

## 🐛 Script defects fixed in this round

24 problems were found and fixed through the audit and the verification on the real machine. Item 1 is the most dangerous — it raises no error, it simply never blocks; items 9~24 were exposed by running the three hops on the real machine or during the wrap-up.

| # | Defect | Consequence | Fix |
|---|---|---|---|
| 1 | The gates of 03 / 07 / 08 / 11 / 12 grep the `Errors:` / `Inhibitors:` lines in `leapp-report.txt` | Those two lines are not in the report file, so the gate idles and the preupgrade never really gates anything | Uniformly switch to `leapp_gate()` in `scripts/lib/common.sh`: read the standard output log as the primary source, fall back to the report body |
| 2 | 04 only checks Errors, not Inhibitors | An upgrade transaction can start even with an inhibitor | Switch to the unified `leapp_gate` |
| 3 | 11b hardcodes `ifcfg-ens192` | Multi-NIC machines miss the migration and lose their IP after the upgrade | Iterate over all `ifcfg-*` (skipping lo) + compare the complete IP set |
| 4 | 13 hardcodes `ip -4 addr show ens192` | The other interfaces are not checked | List all interfaces + compare against the pre-upgrade IP baseline |
| 5 | 07 / 08 hardcode the target 9.9 and always carry `LEAPP_UNSUPPORTED=1` | Any change of the target version makes them fail; carrying the variable also triggers the devel inhibitor | Add `resolve_target_release()` (official path table + mirror probing) to decide automatically whether the devel variables are needed |
| 6 | 06 hardcodes the assertion that `8.10` is in the path table; `dnf install` has no failure check | A different minor version is misjudged; after a failed install it keeps going | Look up the table by the current minor version; when the pinned version cannot be fetched, first add the ELevate el8 source, and if it still cannot be fetched, terminate explicitly |
| 7 | The installs of 02 / 10 have no failure check | It keeps going even when the package cannot be installed | Verify each one with `rpm -q` |
| 8 | 13 does not check for a leftover el9 leapp toolchain | An unusable leapp stays on the system after the upgrade (`importlib StopIteration`) | 13 adds the uninstall and confirms that the `leapp` command is gone |
| 9 | `mirror_has_release` hardcodes probing `dl.rockylinux.org` | It is inconsistent with the source already switched to; "probed 200" does not mean the transaction can fetch the packages | Probe the source currently in effect first (parsing the prefix from the baseos section of `/etc/yum.repos.d`), with the official source as fallback; write the return code of every candidate into a `mirror_probe` event |
| 10 | The fallback candidates only go up to `<next>.3` | 9.0~9.8 are all delisted on the mirrors and only 9.9 is left, so 9.9 is not in the candidates at all → it directly reports "all probes failed" | Extend the fallback to `<next>.9` in descending order and deduplicate; write the candidate list as a `target_candidates` event |
| 11 | The console hint of `audit_event` goes to stdout | The return value of `$(resolve_target_release 9)` is polluted by the log, and `TARGET_RELEASE` becomes `[2026-12-04` | Send the console hint to stderr instead; the records written to `audit.log` stay unchanged |
| 12 | 07 / 11 run `leapp preupgrade` **once more unconditionally** after the if-else | The second run carries no devel variable and overwrites `$OUT`, so the gate reads the wrong log; the preupgrade time doubles | Delete the duplicated line; the official branch of 11 explicitly uses `env -u` to clear the devel variables |
| 13 | 06 uses `dnf list --available` to judge whether the pinned version can be fetched | That command only lists **not installed** packages, so on an idempotent re-run an already installed version is inevitably judged as "not fetchable" | Change it to "already installed or installable from the source"; 6.3 installs only the missing items and verifies each one with `rpm -q` |
| 14 | Before uninstalling leapp, 13.9 does not remove the exclude from `dnf.conf`, and the package name list misses the el10 dependency packages | The leapp of the third hop wrote `exclude=leapp-upgrade-el9toel10,leapp,python3-leapp,...` back during the upgrade transaction, so `dnf remove` is filtered out as a whole → `All matches were filtered out by exclude filtering` → `Nothing to do`; the leapp command stays on the system and is unusable, while 13 only does `log_warn` and still returns rc=0 | Change the exclude line back to `exclude=snactor` before the uninstall (consistent with 06 / 10); add `leapp-deps-el10` / `leapp-repository-deps-el10` to the package names; after the uninstall, print `rpm -qa | grep leapp` for easy verification |
| 15 | The `--auto-resume` resume unit only does `enable` and has no `disable` logic at all | The log claims "the unit will be disabled when the driver fails", but it does not happen; after 05/09/13 succeed the unit is still enabled and runs again on every subsequent reboot | Add `ExecStopPost=/usr/bin/systemctl disable rocky-upgrade-resume.service` to the unit: it becomes ineffective as soon as the resume ends (success or failure); and when 04/08/12 trigger the upgrade transaction reboot the service is killed by the system and `ExecStopPost` does not execute, so keeping the unit enabled is exactly what lets the resume continue after the reboot. **This fix was overturned and replaced by #18** |
| 16 | 01's `yum update -y 2>&1 | tail -8` | The pipe replaces yum's exit code with `tail`'s, so a failed transaction does not fail the step; the only fallback is the "is the version 7.9" assertion, and on an idempotent re-run the version is 7.9 anyway, so a broken source also passes silently | Change it to a triple judgement of the exit code + the `Error`/`Failed` lines in the output + the version assertion, archive the full output as `logs/01-yum-update.log`, and write a `yum_update` audit event |
| 17 | The service checks of 05 / 09 / 13 only print `systemctl is-active` and the count of failed units | The verification step takes no part in the pass/fail decision, which is the same as no gate at all; and the real reason `chronyd` shows inactive on Rocky 9/10 is that **the chrony package is not installed**, which is easily misread as a service failure | Add `service_gate()` to `scripts/lib/common.sh`: the mandatory services (sshd / NetworkManager) must be active; a unit that does not exist (package not installed) is skipped with a hint; optional services that are not active only warn; `systemctl --failed` must be 0; the result is written as a `service_gate` audit event. 05/09/13 change to `service_gate ... || die` |
| 18 | Reusing the self-disabling `ExecStopPost` of #15 | systemd still executes `ExecStopPost` when it stops a oneshot that is **still activating** (measured by a probe on the real machine + the systemd v257 `service_enter_signal()` source: the STOP_SIGTERM / STOP_SIGKILL branches go straight to `service_enter_stop_post()`, and `service.c` has no shutdown exemption at all). So when 04/08/12 trigger the upgrade transaction reboot the unit gets disabled and **the next boot no longer resumes**, and the multi-hop chain breaks right after the first hop | Remove `ExecStopPost` from the unit; the disabling is now done explicitly by the driver: after the target major version is reached and 05/09/13 have run, `systemctl disable` is executed and a `resume_unit_disabled` audit event is written; failures are still disabled by `on_exit`; the reboot path (`REBOOTING=1`) keeps it enabled |
| 19 | The `post` tier of the dependency precheck sits in `1.4` of 01 (**before** `yum update`), and picks the package manager with nothing but `command -v dnf` | After dnf is installed from the 7.9 vault, `command -v dnf` succeeds but `dnf --version` crashes outright: `ImportError: /lib64/libmodulemd.so.1: undefined symbol: g_log_structured_standard` (the machine had glib2 2.54.2 and `nm -D --defined-only` finds 0 such symbols, while the vault `updates` provides 2.56.1-9.el7_9). The precheck therefore picked an unusable package manager, and `01` failed as a whole and wrote a failure marker | Move the `post` tier to `1.6`, after `1.5` has brought the system to 7.9; add `dnf_usable()` (it really runs `dnf --version`) as the only basis for choosing the package manager; when it is unusable, first repair with `yum reinstall dnf python2-libdnf libdnf`, and if it is still unusable, fall back to `yum` and write `dnf_state=broken` |
| 20 | The `1.5` error-line gate `^(Error\|Failed\|错误\|失败)` matches a benign locale warning | In a non-interactive SSH session the first line yum prints is `Failed to set locale, defaulting to C`, which starts with `Failed`. Measured on the real machine: the transaction exit code was 0, the log ended with `Complete!`, the system had reached 7.9.2009 and the new kernel 3.10.0-1160.119.1.el7_9 was installed, yet the whole step was judged failed because of that one line and a failure marker was written | Filter out the known benign line first (`grep -v 'Failed to set locale'`) and only `die` when something still matches; the matched lines are still printed as evidence |
| 21 | The `rpm -q --qf` format string in `next_action()` is missing `\n` | With several kernels installed rpm prints them all on one line, so `sort -V \| tail -1` sees a single line: `--status` shows "installed" as `3.10.0-862.el7.x86_643.10.0-1160.119.1.el7.x86_64`, and the garbled string is written verbatim into the `decision` audit event | Add `\n` to the format string (consistent with `kernel_reboot_pending()`) |
| 22 | `dnf_usable()` runs `dnf --version` without pinning the locale | Under a Chinese locale `dnf --version` crashes: `dnf/cli/cli.py:137 print_versions` calls `sm_ui_time(pkg.installtime)`, which formats the date as "2026年12月13日" under zh_CN; the 4th byte is "年" (0xe5) and Python 2 raises `UnicodeDecodeError` while decoding it as ascii. The machine's `/etc/locale.conf` is `LANG="zh_CN.UTF-8"` and systemd passes it to the driver process inside the resume unit, so dnf was wrongly judged unusable and a pointless `yum reinstall` was run | Every dnf version probe now carries `LC_ALL=C LANG=C` (measured: it overrides `LANG=zh_CN.UTF-8` and returns 0). The boundary was measured: `repolist` / `list` / `check-update` / `makecache` already work under a Chinese locale, only `--version` crashes |
| 23 | 3b.1 of `03b` hardcodes only `pata_acpi` / `ata_piix` | On the real machine the removed driver leapp reported was `floppy` (loaded, 0 users), yet the script printed "driver status OK" while the preupgrade was still blocked by the `Leapp detected loaded kernel drivers which have been removed in RHEL 8` inhibitor, and after 3 rounds the whole chain stopped | Parse the removed-driver list from `/var/log/leapp/leapp-report.txt` instead (the two hardcoded names stay as a fallback); for every driver still loaded, first blacklist it via `/etc/modprobe.d/leapp-removed-<driver>.conf` (`floppy` is auto-loaded by udev when it detects the virtual floppy controller, so unloading alone brings it back), then `modprobe -r`, retrying after `dracut -f` when that fails |
| 26 | When the chain is interrupted, `leapp_resume.service` is left enabled + failed and `systemctl --failed` is never 0 | leapp only removes that unit in the first boot after the upgrade finishes (`FirstBootPhaseTag.After`) via the `remove_systemd_resume_service` actor. On the real machine 10.20.1.239 the 8→9 hop succeeded, but `leapp_resume.service` exited with code 1 at 21:12:20 while running `leapp3 upgrade --resume` (`ModelViolationError: The value of "distro" field is None`), so the FirstBoot phase never completed and the unit stayed behind. As a result `09`'s `service_gate` is permanently blocked by `failed units: 2` — even though the system itself is perfectly healthy (sshd / NetworkManager / chronyd all active on the real machine) | Add `cleanup_upgrade_leftovers()`: for `leapp_resume.service` it does exactly what leapp's `removeresumeservice` library does (`systemctl disable` + delete the unit file + delete the `multi-user.target.wants` / `default.target.wants` links), then adds the `daemon-reload` and `reset-failed` that leapp itself does not do (including for the driver's own resume unit). The driver calls it before the verification of every hop. **The gate is not relaxed**: `service_gate` still requires 0 failed units, and any other failed unit still blocks |
| 25 | No "target-version CPU microarchitecture" precheck at the start of the chain | Rocky 10 requires x86-64-v3, but leapp's `check_microarchitecture` actor only judges it during the preupgrade of the 9→10 hop. The real machine 10.20.1.239 is a `QEMU Virtual CPU version 2.5+` lacking avx2 / bmi1 / bmi2 / f16c / fma / abm / movbe / xsave, so both the 7→8 and 8→9 hops (about 2 hours on the real machine) were run for nothing and the chain finally stopped at round 3 of `11` (`errors=0 inhibitors=1`). That actor's source only has `missing_flags -> _inhibit_upgrade`, with no environment variable / answerfile / config branch, so there is **no switch to skip it**; forcing past it only yields a system that cannot run without the missing instructions | Add `check_target_cpu()` to `common.sh`: the criteria are 1:1 with leapp's `X86_64_BASELINE_FLAGS` / `X86_64_V2_FLAGS` / `X86_64_V3_FLAGS` constants (never stricter on our own), and the driver judges it before installing the resume unit; when unsatisfied it `die`s, writes a `cpu_gate` audit event and tells the operator to change the vCPU model on the virtualization platform to host-passthrough or Haswell and later. `--dry-run` only warns; on non-x86_64, when `/proc/cpuinfo` is unreadable, or when the target major version is neither 9 nor 10, it is skipped exactly as leapp does |
| 24 | `05` / `09` only run in the "target major version reached" branch (`OS_MAJOR >= TARGET_MAJOR`) | In a `--to 10` multi-hop chain there is no acceptance at all after 7→8 and 8→9: on the real machine, after reaching Rocky 8.10 at 20:13 the log had no "step 05" / `service_gate` / `ip_compare`, the audit only had the `pre-el7` snapshot and no `post-el8`, and the driver went straight to `06`. A hop that breaks the system (changed IP, sshd not up) is not caught on the spot, and the next hop's `record_ip_baseline` overwrites the original CentOS 7 baseline | Run the verification script of the current major version whenever the system is Rocky, and only disable the resume unit once the target major version is reached |

---

## 📝 Audit log

Every key action of every step writes one structured audit event. When something goes wrong you can trace it back with a single command, without digging through a dozen text logs.

### On-disk locations

| Path | Content |
|---|---|
| `/root/upgrade/audit/audit.log` | Event stream: single-line, pipe-separated, `key=value`, appended and never overwritten |
| `/root/upgrade/audit/snapshots/` | rpm set snapshots (with sha256), used to compare the package differences before and after the upgrade |
| `/root/upgrade/audit/evidence/` | Copies of the failure scene: the tail of the leapp report, the tail of the driver log |

`/root/upgrade` is not in the cleanup scope of the upgrade transaction, so the audit chain survives the reboot of every hop.

### Which events are recorded

| Event | Meaning |
|---|---|
| `session_start` | Every process start: host, OS, kernel, pid, target major version |
| `step_begin` / `step_end` | Step boundaries, elapsed time, `rc` (EXIT hook, `die` also leaves an rc) |
| `driver_step_begin` / `driver_step_end` | The boundaries of the driver calling a sub-script, the rc and the elapsed time |
| `decision` | The next step as determined by the driver (os / major / target / next) |
| `preupgrade_round` | The Errors and Inhibitors of each preupgrade round |
| `gate` / `gate_fail` | The leapp gate decision and the file it is based on; on failure the tail of the leapp report is kept automatically |
| `target_release` | The resolved target minor version, and whether it is official or unsupported |
| `mirror` / `mirror_fail` / `mirror_skip` | The selected mirror, the measured KB/s, the makecache verification result; when all fail, the restore path is recorded |
| `mirror_reject` | A candidate mirror is eliminated because it lacks the next-hop target release: contains `label` / `prefix` / `ver` / `reason` / `code` |
| `state` | Every change of `state.env` |
| `ip_baseline` / `ip_compare` | The pre-upgrade IP baseline and the comparison result |
| `boot_entry` / `reboot` / `upgrade_staged` | Boot entries, reboot points, upgrade transaction readiness |
| `prereq` | The base dependency precheck: tier (`pre` / `post`), the package manager actually used, the dnf state (`installed` / `present` / `repaired` / `broken`), the missing items, the installed packages, and the still-missing required and optional items |
| `clear_failed` | The driver failure marker was cleared with `--clear-failed` (the original content is kept as `FAILED.bak-*`) |
| `preflight` / `snapshot` | The preflight check results and the rpm snapshots |
| `failure` / `evidence` / `evidence_missing` | Failures and evidence retention |

Snapshot points: `pre-el7` before `01`, and one `post-el8` / `post-el9` / `post-el10` each for `05` / `09` / `13`.

### How to use it

```bash
bash run-upgrade.sh --audit                       # timeline + key decisions + anomalies + non-zero exits
grep 'event=mirror' /root/upgrade/audit/audit.log # only the source selection decisions and the measured speeds
grep 'event=step_end' /root/upgrade/audit/audit.log | grep -v 'rc=0'
```

A single event looks like:

```
2026-12-04T11:35:07+0800|sid=20261204-113504-84442|step=scripts/10-prepare-el9toel10.sh|event=mirror|kind=rocky|ver=9.9|label=aliyun|prefix=https://mirrors.aliyun.com/rockylinux|kbps=5120|verify=makecache_ok
```

---

## ⚡ Fastest mirror switch

`scripts/lib/mirror.sh` takes care of "selecting the source by the speed measured on this machine". It is sourced at the end of `scripts/lib/common.sh`, so every step script can use it automatically.

### Candidate list (each one was measured with repomd.xml returning 200)

| System | Candidate prefix | Remarks |
|---|---|---|
| CentOS 7 (already EOL, the content is in the vault) | `mirrors.aliyun.com/centos-vault`, `mirrors.tuna.tsinghua.edu.cn/centos-vault`, `mirrors.ustc.edu.cn/centos-vault`, `mirrors.nju.edu.cn/centos-vault`, `mirrors.tencent.com/centos-vault`, `mirrors.huaweicloud.com/centos-vault` | Uniformly append `/7.9.2009/{os,updates,extras}/x86_64/` |
| Rocky 8 / 9 / 10 | `mirrors.aliyun.com/rockylinux`, `mirrors.ustc.edu.cn/rocky`, `mirrors.nju.edu.cn/rocky`, `mirrors.tencent.com/rocky`, `mirrors.huaweicloud.com/rocky`, `dl.rockylinux.org/pub/rocky` | Uniformly append `/<version>/<Repo>/x86_64/os/`; the path shapes differ per mirror and cannot be mixed |

Already excluded: `vault.centos.org` (measured 403); Tsinghua's Rocky mirror (both `/rocky/` and `/rockylinux/` return 404, it only mirrors the CentOS vault); ELevate (only the single source `repo.almalinux.org` was verified, there is no switchable candidate, so the ELevate sources of 02/06 stay as they are).

### How "fastest" is decided

1. First probe whether `repomd.xml` returns 200; unreachable candidates are eliminated immediately;
2. Take the path of `primary.xml.gz` out of the repomd, pull only the first 2MB, and compute KB/s with `curl`'s `speed_download` — repomd.xml itself is only a few KB, so measuring with it basically measures latency instead of throughput;
3. Sort by speed in descending order; candidates below `MIRROR_MIN_KBPS` (default 200) are not used;
4. CentOS 7 additionally requires all three repositories `os` / `updates` / `extras` to return 200 to count as usable;
5. **06 / 10 additionally require the "next-hop target version" to return 200 on that mirror as well** — see the dedicated section below.

### Next-hop target version validation (06 / 10 pass in the next-hop major version)

Probing only the **current version** when selecting a source is not enough. The upgrade transaction does not fetch packages from another source: leapp uses `--releasever <target>` to reuse the same source files under `/etc/yum.repos.d` (`libraries/dnfplugin.py`), and the `baseurl` written by `scripts/lib/mirror.sh` keeps `$releasever`, so the mirror the transaction uses to fetch the target packages is exactly the one selected by `mirror_switch_rocky`.

Consequence (measured, not a theoretical risk): probing on the test machine on 2026-12-04, the BaseOS repomd of Rocky's 9.0~9.8 **all return 404** on Aliyun and on `dl.rockylinux.org`, and only 9.9 is left; at the same time both the 8.10 and the 8 paths return 200. As soon as the selected mirror keeps only the current version and has no target version, the upgrade transaction will fail to fetch packages during the **target user space build phase**, and the official source fallback of `resolve_target_release` cannot save it — the transaction does not fetch packages from the official source.

The decision criteria are kept consistent with `resolve_target_release` (`scripts/lib/common.sh`):

| Step | Rule |
|---|---|
| Candidate version order | `LEAPP_TARGET_RELEASE` (if set) → the official list in `upgrade_paths.json` (`-V` descending) → `<next>.9 … <next>.0`, deduplicated and order-preserving |
| How the target version is determined | Take "the first version that exists on the **candidate mirror or the official source**" — exactly the one `resolve_target_release` would select |
| Pass condition | The `BaseOS/x86_64/os/repodata/repomd.xml` of that version on the **candidate mirror** must return 200 |
| Fail | The candidate is eliminated and the next one is tried; one `mirror_reject` audit event is written |

Fields of the `mirror_reject` event: `label` / `prefix` / `ver` (the version that was judged) / `reason` / `code` (the real HTTP return code on the candidate mirror).

| `reason` | Meaning |
|---|---|
| `next_hop_missing_on_mirror` | The official source has that version but the candidate mirror does not → selecting it means the transaction can never fetch the packages |
| `no_next_hop_release` | Neither the candidate mirror nor the official source has any usable next-hop version |

Call sites: `scripts/06-prepare-el8toel9.sh` passes `9`, `scripts/10-prepare-el9toel10.sh` passes `10` (`mirror_switch_rocky "$OS_VERSION_ID" <next-hop major version>`).

Boundaries:

- When the next-hop major version is **not passed**, the behaviour is exactly the same as before the change, so the CentOS 7 vault source selection of `scripts/01-prepare-centos7.sh` is not affected at all;
- `MIRROR_OVERRIDE` is the channel for explicitly specifying a mirror by hand and it **does not take part** in this validation (you have to confirm by yourself that the target version exists on that mirror);
- The existing safety boundaries are unchanged: back up the whole `/etc/yum.repos.d` directory, verify with `makecache` after the switch, restore on failure and try the next one, restore and warn if all fail, keep `$releasever` and `$basearch` in `baseurl`, and only modify the distribution repository sections with recognizable ids without touching `gpgkey` or the third-party sources.

### Safety boundaries (this part matters more than the speed test)

| Constraint | Why |
|---|---|
| Back up the whole `/etc/yum.repos.d` directory to `backup/repos.<timestamp>/` before the switch | It can be restored exactly as it was if something goes wrong |
| After the switch `dnf makecache` (or `yum makecache`) must pass | If it does not pass, restore and try the next candidate; if all fail, restore the original configuration and warn |
| Only change the `baseurl` of the distribution repository sections, comment out `mirrorlist` / `metalink` | Do not change the repo id, do not change `gpgkey`, do not touch the third-party sources |
| Keep `$releasever` and `$basearch` in `baseurl` | **leapp relies on `--releasever` to use the Rocky 9 source files as the Rocky 10 target source**; hardcoding the version number makes the upgrade transaction fetch the wrong packages |
| Only modify the sections that are "enabled + have a recognizable id + really return 200 for that subpath on the mirror" | Unrecognizable sections are never touched; the machine may end up slower, but it will not break |
| Skip directly when there is no `curl` or no `python3` | Do not do a half-done rewrite |

### Overridable settings

| Variable | Effect |
|---|---|
| `MIRROR_OVERRIDE` | Force the use of a certain prefix, skip the speed test |
| `CENTOS7_MIRROR` | The complete vault root used by 01 only (including the version number), the highest priority |
| `MIRROR_MIN_KBPS` | Candidates slower than this value are not used, default `200` |
| `MIRROR_SKIP=1` | Skip the mirror switch completely |

The selected mirror is written into the `MIRROR` field of `state.env`, and the log also holds the measured KB/s of every candidate.

---

## 🧩 Two things not yet automated

| Item | Severity | Current state | Recommendation |
|---|---|---|---|
| The XFS `bigtime` feature | LOW | Not automated. Requires `xfs_admin -O bigtime=1` to be executed offline | Handle it in a separate maintenance window, do not stuff it into the upgrade chain |
| `/etc/dnf/vars/contentdir=altarch` | Potential risk | A leftover from CentOS 7. Measured: no enabled source uses `$contentdir`, no impact at present | Keep observing; handle it only if a newly added source comes to use `$contentdir` |

---

## 🧪 Verification status (important)

| Layer | Status |
|---|---|
| A single command / remediation technique | ✅ Verified effective on the test machine (the whole Rocky 10.3 chain ran through) |
| The syntax of all scripts | ✅ `bash -n` passes for all of them |
| The driver `run-upgrade.sh` + the rewritten step scripts | ✅ **Ran end to end through the three hops on the test machine on 2026-12-04**: CentOS 7.5.1804 → Rocky 8.10 → Rocky 9.9 → Rocky 10.3, checked hop by hop |
| The `--auto-resume` systemd unit | ⚠️ Not verified end to end on a real machine (it needs a re-run of the whole chain starting from CentOS 7). But its self-disabling mechanism was disproved and fixed on a real machine: probe measurements + the systemd v257 source prove that the assumption "ExecStopPost does not execute on an upgrade reboot" does not hold, so it has now been changed to an explicit disable by the driver (see defect #18) |
| The speed test and switching of `scripts/lib/mirror.sh` | ✅ Effective on the real machine several times: CentOS 7 selected tencent (1692 KB/s), Rocky 8.10 selected aliyun (13562 KB/s) and tencent (7366 / 11976 KB/s), Rocky 9.9 selected tencent (3020 KB/s), Rocky 10.3 selected tencent (4820 KB/s), all verified with `makecache` |
| The next-hop target version validation of `scripts/lib/mirror.sh` (`mirror_reject`) | ✅ **Effective on the real machine on the third hop**: the log says "next-hop validation enabled: the candidate must return 200 on the BaseOS repomd of the Rocky 10 target version" + "tencent's next hop Rocky 10 target version 10.3 is fetchable (BaseOS repomd 200)". All candidates passed in this round and no `mirror_reject` event was produced |
| The audit layer of `scripts/lib/audit.sh` | ✅ Ran through on the real machine over the whole chain: 386 events, 7 snapshots (`pre-el7`×3 / `post-el8` / `post-el9` / `post-el10`×2), 11 evidence files; the step boundaries, gates, source selection, target version resolution and IP baseline comparison are all traced |

Before reproducing it is recommended to run `bash run-upgrade.sh --status` and `--dry-run` once each, and then execute for real.

---

## 📎 References

| Content | Source |
|---|---|
| The leapp summary lines only go to standard output | `_print_reports_summary` in `leapp/utils/output.py` |
| Report entry template `Risk Factor: <severity> (<flag>)` | `leapp/utils/report.py`; the flag values come from `leapp.reporting.Groups` (`INHIBITOR` / `_ERROR`) |
| The official upgrade path table | `/usr/share/leapp-repository/repositories/system_upgrade/common/files/upgrade_paths.json` |
| The repomap format and the data stream versions | `/etc/leapp/files/repomap.json` (`version_format` / `provided_data_streams`); on the loader side see `VERSION_FORMAT` in `repomap_loader.py` / `repomaputils.py`, on the consumer side see `CONSUMED_DATA_STREAM_ID` in `libraries/config/__init__.py` |
| The differences in the source file layout of Rocky 8/9/10 | leapp's internal `_DISTRO_REPOFILES_MAP` |
| Rocky's official 9→10 data package | `leapp-upgrade-el9toel10-0.25.0-2.el9_9` (containing `prod-certs/10.x`, `RPM-GPG-KEY-Rocky-10`) |
| The availability of the target mirror | The source in effect on this machine `<prefix>/<ver>/BaseOS/x86_64/os/repodata/repomd.xml`; official fallback `https://dl.rockylinux.org/pub/rocky/<ver>/...` |
| Which target leapp picks without the devel variables | `get_target_version()` in `leapp/cli/commands/command_utils.py`: takes `target_versions[-1]` |
| Whether the path table is validated when the devel variables are set | `vet_upgrade_path()` in the same file: when `LEAPP_DEVEL_TARGET_RELEASE` is set it is used as is and is not validated against `upgrade_paths_map` |
| The releasever that leapp uses to fetch the packages of the target user space | `libraries/dnfplugin.py`: `--releasever api.current_actor().configuration.version.target` |
| The versions currently provided by the ELevate el8 source | `https://repo.almalinux.org/elevate/el8/x86_64/` (measured on 2026-12-04: `leapp 0.21.0-3.el8`, `leapp-upgrade-el8toel9 1:0.25.0-2.el8.elevate.2`; the old versions pinned by 06 have been delisted, so new machines need to reconfirm the combination per decision 2) |

---

## 🤝 Contributing

Issues and PRs are welcome. Please read [CONTRIBUTING.md](CONTRIBUTING.md) before submitting; the code of conduct is in [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md).

## 🔐 Security reporting

Please do not open a public issue for a vulnerability; report it privately as described in [SECURITY.md](SECURITY.md).

## 📄 License

This project is released under the **MIT License**, see the full text in [LICENSE](LICENSE): `Copyright (c) 2026 Wang Jinyang (richie696)`.

The MIT License grants copyright and related rights only and **grants no trademark rights**: the use of names and marks such as "Atlas Richie" and "RockyLift" is not covered by the license.
