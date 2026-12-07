# Security policy

## Reporting a vulnerability

Report vulnerabilities privately through
[GitHub's private vulnerability reporting](https://github.com/matchory/openbao-database-credentials-action/security/advisories/new),
not in a public issue or pull request. Include the release or commit, the
inputs involved and what an attacker gains.

We acknowledge a report within three working days, and publish an advisory
and a fixed release once a fix is out.

## Supported versions

Only the latest release of the latest major version gets fixes. Pin a
release by its commit SHA (see the README's "Verifying a release"), and let
Dependabot or Renovate propose updates.

## Scope

In scope: anything in this repository that lets the password, the URL or a
token leak into logs, outputs or files beyond what the README documents, lets
a job read a static role other than the `account` it was given, or leaves an
OpenBao token alive after the step.

Out of scope: the OpenBao server, its policies and roles, and GitHub's OIDC
provider. Report those to their projects or to whoever runs your OpenBao.
