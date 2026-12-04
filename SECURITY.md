# Security Policy

## Supported versions

| Version | Supported |
|---|---|
| main branch | yes |
| latest release tag | yes |
| older tags and forks | no |

## Reporting a vulnerability

Please do not open a public issue for a security problem.

1. Preferred: GitHub private vulnerability reporting for this repository, under
   Security → Report a vulnerability
   (https://github.com/richie696/atlas-richie-rockylift/security/advisories/new).
   If that entry is missing, the feature is not enabled on the repository yet.
2. Fallback: open an issue that contains no exploit details and no personal data,
   and ask the maintainer for a private channel.

If you can, include the affected commit or release, the step script involved, what an
attacker gains, and a minimal reproduction.

## What to expect

This is a single-maintainer project. Reports are reviewed on a best-effort basis and
there is no guaranteed response time. The maintainer will confirm the issue, prepare a
fix, and credit you in the advisory unless you prefer to stay anonymous.

## Scope note

These scripts run as root on the target host and modify the package manager, the boot
loader, the network configuration and the upgrade transaction. Treat any input that an
untrusted party could influence (mirror URLs, repository files, environment overrides
such as MIRROR_OVERRIDE) as security relevant.
