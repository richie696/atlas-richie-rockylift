## What changed

## Why

## How it was verified

- [ ] `ls run-upgrade.sh scripts/*.sh scripts/lib/*.sh | xargs -n1 bash -n` passes
- [ ] No credentials, connection helpers, internal host names, internal IP addresses or customer data paths
- [ ] Step scripts stay idempotent and safe to re-run
- [ ] `README.md` and `README.zh.md` updated together and structurally identical, if behaviour changed
