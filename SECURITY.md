# Security policy

## Reporting a vulnerability

Please report security problems privately, not in a public issue or pull request.

Use GitHub's private vulnerability reporting for this repository:
**Security** tab of [lynjsx/lyn-perl](https://github.com/lynjsx/lyn-perl/security) > **Report a vulnerability**.

Include what you found, the affected version or commit, and steps or a small `.lynp` app that reproduces it.
We aim to acknowledge a report within 3 working days and to agree on a disclosure date with you once a fix is
ready.

## Supported versions

Lyn Perl is pre-1.0. Security fixes go into the latest release and the `main` branch only.

| Version | Supported |
|---------|-----------|
| latest 0.x release, `main` | Yes |
| older releases | No: upgrade to the latest release |

## Scope

In scope: the framework (`lib/Lyn/**`), the browser runtime (`runtime/*.js`, `runtime/dist`), the `lynp` CLI,
the DevServer, Lyn Studio and Lyn Admin. Apps built with Lyn Perl, and vulnerabilities that need a
misconfiguration the documentation warns against (for example `"studio_remote": true` on a public host), are out
of scope.

Security settings are described in [docs/security.md](docs/security.md), and the audits behind them in
`feedback/`.
