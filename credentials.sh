#!/usr/bin/env bash
# Logs in to OpenBao with the job's GitHub OIDC token and prints the
# application's database login and password to $GITHUB_OUTPUT, and with a host
# and a database, the postgres:// URL they make.
set -euo pipefail

fail() {
  echo "::error::$*" >&2
  exit 1
}

# The address input, else BAO_ADDR from the job's environment, as the bao CLI reads it.
INPUT_ADDRESS=${INPUT_ADDRESS:-${BAO_ADDR:-}}
[ -n "$INPUT_ADDRESS" ] || fail "no OpenBao address: set the address input or BAO_ADDR"
for name in INPUT_ROLE INPUT_MOUNT INPUT_ACCOUNT INPUT_AUTH_MOUNT INPUT_AUDIENCE; do
  [ -n "${!name:-}" ] || fail "${name#INPUT_} is required"
done
[[ $INPUT_ACCOUNT =~ ^[a-z_][a-z0-9_]*$ ]] || fail "account '$INPUT_ACCOUNT' is not a role name"
# Path segments of plain characters, so neither mount can step elsewhere with .. or a query.
mount_path='^[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*$'
[[ $INPUT_MOUNT =~ $mount_path ]] || fail "mount '$INPUT_MOUNT' is not a mount path"
[[ $INPUT_AUTH_MOUNT =~ $mount_path ]] || fail "auth-mount '$INPUT_AUTH_MOUNT' is not a mount path"
[[ $INPUT_AUDIENCE =~ ^[A-Za-z0-9._:/-]+$ ]] || fail "audience '$INPUT_AUDIENCE' is not an audience"
# Checked before anything is fetched, so a typo costs no token.
if [ -n "${INPUT_HOST:-}${INPUT_DATABASE:-}" ]; then
  [ -n "${INPUT_HOST:-}" ] && [ -n "${INPUT_DATABASE:-}" ] || fail "host and database are set together, or neither"
  [[ $INPUT_HOST =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || fail "host '$INPUT_HOST' is not a host name"
  [[ ${INPUT_PORT:-} =~ ^[1-9][0-9]{0,4}$ ]] || fail "port '${INPUT_PORT:-}' is not a port"
  [[ $INPUT_DATABASE =~ ^[A-Za-z0-9_-]+$ ]] || fail "database '$INPUT_DATABASE' is not a database name"
fi
[ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || fail "no GitHub OIDC token: the job needs permissions: id-token: write"

# One line, or ::add-mask:: would hide only the first and $GITHUB_OUTPUT would take the rest as keys.
single_line() {
  [[ $2 != *$'\n'* && $2 != *$'\r'* ]] || fail "$1 contains a line break"
}

jwt=$(curl -fsS -H @<(printf 'Authorization: bearer %s\n' "$ACTIONS_ID_TOKEN_REQUEST_TOKEN") \
  "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=$INPUT_AUDIENCE" | jq -er .value) ||
  fail "could not get a GitHub OIDC token"
single_line "the GitHub OIDC token" "$jwt"
echo "::add-mask::$jwt"

# Values travel through the environment and stdin, never a command line.
token=$(JWT=$jwt jq -n '{role: env.INPUT_ROLE, jwt: env.JWT}' |
  curl -fsS --data @- "$INPUT_ADDRESS/v1/auth/$INPUT_AUTH_MOUNT/login" | jq -er .auth.client_token) ||
  fail "OpenBao refused the login as $INPUT_AUTH_MOUNT role $INPUT_ROLE"
single_line "the OpenBao token" "$token"
echo "::add-mask::$token"
unset jwt

bao() {
  curl -fsS -H @<(printf 'X-Vault-Token: %s\n' "$token") "$@"
}
trap 'bao -X POST "$INPUT_ADDRESS/v1/auth/token/revoke-self" >/dev/null || echo "::warning::could not revoke the OpenBao token" >&2' EXIT

path="$INPUT_MOUNT/static-creds/$INPUT_ACCOUNT"
creds=$(bao "$INPUT_ADDRESS/v1/$path") || fail "could not read $path"
username=$(jq -er .data.username <<<"$creds") || fail "$path has no username"
password=$(jq -er .data.password <<<"$creds") || fail "$path has no password"
unset creds
single_line "the password" "$password"
echo "::add-mask::$password"

[ "$username" = "$INPUT_ACCOUNT" ] || fail "OpenBao returned $username for $INPUT_ACCOUNT"

url=
if [ -n "${INPUT_HOST:-}" ]; then
  # Percent-encoded, as a URL's userinfo must be: a generated password may hold
  # @, : or /. Through the environment, like every other secret here.
  encoded=$(PASSWORD=$password jq -rn 'env.PASSWORD | @uri')
  echo "::add-mask::$encoded"
  url="postgres://$username:$encoded@$INPUT_HOST:$INPUT_PORT/$INPUT_DATABASE"
  echo "::add-mask::$url"
fi

{
  echo "username=$username"
  echo "password=$password"
  [ -z "$url" ] || echo "url=$url"
} >>"$GITHUB_OUTPUT"
