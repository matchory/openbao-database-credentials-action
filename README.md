# OpenBao database credentials action

Reads an application's database login and its password from an
[OpenBao](https://openbao.org) static role into a GitHub Actions job, logged
in with the job's own GitHub OIDC token. Nothing has to be stored in GitHub,
and no person needs to know the password: OpenBao sets it.

```yaml
- id: db
  uses: matchory/openbao-database-credentials-action@<sha> # v1.0.0
  with:
    role: orders
    account: orders_app
    host: db.example.com
    database: orders
# steps.db.outputs.url: postgres://orders_app:<password>@db.example.com:5432/orders
```

It pairs with [`openbao-secrets-action`](https://github.com/matchory/openbao-secrets-action),
which reads the rest of an application's secrets from OpenBao's KV store. A
database password is different: OpenBao's database secrets engine owns it,
so it lives behind a static role, not in the KV store.

## How it works

1. The action asks GitHub for an OIDC token for the job, with the audience
   `openbao` (the `audience` input).
2. It logs in to OpenBao's JWT auth method (`auth-mount`) as `role` with that
   token, and gets a short-lived OpenBao token with the role's policies.
3. It reads `<mount>/static-creds/<account>`, and checks that OpenBao answered
   with that login and a password on one line.
4. It returns the login and the password, and with `host` and `database`, the
   `postgres://` URL they make, the password percent-encoded.
5. It revokes its OpenBao token when the step ends, whether the step
   succeeded or failed.

The action only reads. It never rotates the password: that's for an admin in
OpenBao, followed by a deploy. Rotating from a deploy would change the password
under the version still running, so its new connections would fail until the
rollout finishes.

## Usage

The job needs `id-token: write` to get an OIDC token, and network access to
OpenBao. Run it in a GitHub environment, so the environment's protection rules
apply before the password is read.

```yaml
jobs:
  deploy:
    runs-on: ubuntu-latest
    environment: production
    permissions:
      contents: read
      id-token: write
    env:
      BAO_ADDR: ${{ vars.BAO_ADDR }}
    steps:
      - id: db
        uses: matchory/openbao-database-credentials-action@<sha> # v1.0.0
        with:
          role: orders
          account: orders_app

      - run: ./deploy.sh
        env:
          DB_USERNAME: ${{ steps.db.outputs.username }}
          DB_PASSWORD: ${{ steps.db.outputs.password }}
```

An application that takes a connection URL gets one with `host` and
`database`. The URL is masked like the password, and so is the password's
percent-encoded form, which is what the URL holds.

### Inputs

| Input | Default | |
|---|---|---|
| `role` | required | The JWT auth role the job logs in as. |
| `account` | required | The static role to read, which is also the database login it manages, such as `orders_app`. |
| `mount` | `database` | The path of the database secrets engine the static role is on. |
| `address` | `$BAO_ADDR` | OpenBao's address, such as `https://openbao.example.com`. Set `BAO_ADDR` once for the workflow (or from an organization variable, `${{ vars.BAO_ADDR }}`) instead of in every step. |
| `auth-mount` | `jwt` | The path of the JWT auth method the role is on. |
| `audience` | `openbao` | The audience of the GitHub OIDC token. The role's `bound_audiences` must include it. |
| `host` | empty | The database server. With `database`, the action also returns `url`. |
| `port` | `5432` | The database server's port. |
| `database` | empty | The database the URL names. Set together with `host`. |

### Outputs

| Output | |
|---|---|
| `username` | The login. Always equal to `account`: the action fails otherwise. |
| `password` | Its password, masked. |
| `url` | With `host` and `database`: `postgres://<username>:<password>@<host>:<port>/<database>`, the password percent-encoded, masked. |

### Errors

The step fails, after revoking its token, when:

- `role`, `account` or the address is empty, or `account`, a mount, the
  audience, `host`, `port` or `database` isn't valid, or only one of `host`
  and `database` is set (all checked before logging in),
- the job has no `id-token: write`,
- OpenBao refuses the login or the read, or
- OpenBao answers with another login than `account`, no password, or a value
  with a line break.

## Setting up OpenBao

The action needs a database secrets engine that manages the login, a policy
that can read only its credentials, and a JWT role that only the deploy can
log in as.

### 1. The login and the static role

Create the login in Postgres first: OpenBao sets its password when it creates
the static role, and fails on a login that doesn't exist yet.

```sh
bao secrets enable database
bao write database/config/orders-db \
  plugin_name=postgresql-database-plugin \
  connection_url='postgresql://{{username}}:{{password}}@db.example.com:5432/postgres' \
  username=openbao password=… allowed_roles=orders_app
bao write database/static-roles/orders_app \
  db_name=orders-db username=orders_app rotation_period=87600h
```

A static role must rotate on a schedule. Set the period long enough that it
never comes due, and rotate deliberately with
`bao write -f database/rotate-role/orders_app`, followed by a deploy.

### 2. The policy

```sh
bao policy write orders-database - <<'EOF'
path "database/static-creds/orders_app" {
  capabilities = ["read"]
}
EOF
```

### 3. The JWT auth method and the role

```sh
bao auth enable jwt
bao write auth/jwt/config \
  oidc_discovery_url=https://token.actions.githubusercontent.com \
  bound_issuer=https://token.actions.githubusercontent.com

bao write auth/jwt/role/orders - <<'EOF'
{
  "role_type": "jwt",
  "user_claim": "sub",
  "bound_audiences": ["openbao"],
  "bound_claims_type": "glob",
  "bound_claims": {
    "repository_id": "<the repository's ID>",
    "environment": "production",
    "job_workflow_ref": "my-org/orders/.github/workflows/deploy.yml@*"
  },
  "token_policies": ["orders-database"],
  "token_ttl": "10m"
}
EOF
```

- **Bind the repository by ID**, not by name: a name can be given up and
  claimed by someone else. Get it with `gh api repos/<owner>/<repo> --jq .id`.
- **Bind the environment**, so its protection rules (required reviewers,
  deployment branches) apply before the password is read.
- **`job_workflow_ref`** accepts the workflow at any ref, so the environment's
  deployment branch policy is what keeps a branch from reading the password.
- **`token_ttl`** only needs to cover the step: the action revokes its token
  when the step ends.

## Security model

What the action does:

- **No secret on a command line.** The GitHub and OpenBao tokens travel in
  headers read from file descriptors, and the password through the
  environment, so neither shows up in the runner's process list.
- **Masked before written.** The tokens, the password, its percent-encoded
  form and the URL are registered with the runner's masking before anything
  is written to an output.
- **Checked before logging in.** Every input is checked against a strict
  pattern, so neither mount can step out of its path with `..`, and nothing
  reaches the URL that could change what it points at.
- **The login is verified.** OpenBao must answer with the login asked for, so
  a misconfigured policy or role can't hand the deploy another application's
  credentials unnoticed.
- **Revoked on exit.** The OpenBao token is revoked when the step ends,
  successfully or not.

What it can't do, and how to limit it:

- **Every later step in the job can read the outputs.** Steps of one job run
  as the same user. Run the action after third-party steps that don't need
  the password, pass it only to the step that does, and use a separate job
  for anything you don't trust with it.
- **Masking isn't encryption.** It hides exact matches in the log. A step that
  prints the password transformed in some other way shows it.
- **The policy is the boundary.** Whatever the role's policy allows, any job
  that can log in as the role can read. Keep `bound_claims` and the policy as
  narrow as the setup above.

## Runner requirements

Linux or macOS runners with `bash` 4 or later, `curl` and `jq` on the `PATH`.
GitHub's Ubuntu runners have them all. macOS's own `/bin/bash` is 3.2, so a
macOS runner needs a newer `bash` first on the `PATH`. Windows runners aren't
supported.

## Verifying a release

Every release is [immutable](https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases):
its tag can't be moved or deleted, and GitHub signs an attestation that binds
the tag to its commit. Commits to `main` are signed, and reach it only
through a reviewed pull request.

Pin a release by its commit SHA, with the tag as a comment so Dependabot or
Renovate can propose updates:

```yaml
uses: matchory/openbao-database-credentials-action@<sha> # v1.0.0
```

Before you pin a SHA, check that it's the release's:

```sh
gh release verify v1.0.0 --repo matchory/openbao-database-credentials-action
```

The action is a single shell script, [`credentials.sh`](credentials.sh), and
calls no other actions, so the pinned commit is all the code that runs.

## Versioning

Releases follow [semantic versioning](https://semver.org). A change that
breaks an existing workflow's inputs, outputs or OpenBao setup is a new major
version.

## Development

```sh
test/credentials_test.sh                      # runs credentials.sh against a stub curl
shellcheck credentials.sh test/credentials_test.sh
```

## Security

Report vulnerabilities privately, as described in [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE)
