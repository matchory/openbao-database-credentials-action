#!/usr/bin/env bash
# Runs credentials.sh against a stub curl.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
failures=0

# run <account> [creds JSON] [URL pattern the stub fails with curl's 22]
run() {
  local dir
  dir=$(mktemp -d)
  mkdir "$dir/bin"
  : >"$dir/curl.log"
  local creds='{"data":{"username":"'"$1"'","password":"pw"}}'
  printf '%s\n' "${2:-$creds}" >"$dir/creds.json"
  cat >"$dir/bin/curl" <<STUB
#!/usr/bin/env bash
url="\${@: -1}"
# argv as a process listing shows it, then the headers read from -H @file.
echo "argv: \$*" >>"$dir/curl.log"
prev=
for arg in "\$@"; do
  if [ "\$prev" = -H ] && [ "\${arg#@}" != "\$arg" ]; then echo "header: \$(cat "\${arg#@}")" >>"$dir/curl.log"; fi
  prev=\$arg
done
case "\$url" in *${3:-no-failure}*) exit 22 ;; esac
case "\$url" in
  *audience=*) echo '{"value":"gh-jwt"}' ;;
  */auth/*/login) cat >/dev/null; echo '{"auth":{"client_token":"bao-token"}}' ;;
  */static-creds/*) cat "$dir/creds.json" ;;
  *) echo '{}' ;;
esac
STUB
  chmod +x "$dir/bin/curl"
  : >"$dir/output"
  set +e
  PATH="$dir/bin:$PATH" GITHUB_OUTPUT="$dir/output" \
    ACTIONS_ID_TOKEN_REQUEST_URL='https://token.example/?x=1' ACTIONS_ID_TOKEN_REQUEST_TOKEN=req \
    INPUT_ROLE=orders INPUT_MOUNT="${TEST_MOUNT-database}" INPUT_ACCOUNT="$1" \
    INPUT_AUTH_MOUNT="${TEST_AUTH_MOUNT-jwt}" INPUT_AUDIENCE="${TEST_AUDIENCE-openbao}" \
    INPUT_ADDRESS="${TEST_ADDRESS-https://openbao.test}" \
    "$root/credentials.sh" >"$dir/stdout" 2>&1
  status=$?
  set -e
  output=$(cat "$dir/output")
  calls=$(cat "$dir/curl.log")
  log=$(cat "$dir/stdout")
  rm -rf "$dir"
}

check() {
  if [ "$2" = "$3" ]; then
    echo "ok   $1"
  else
    echo "FAIL $1: expected '$3', got '$2'"
    failures=$((failures + 1))
  fi
}

count() { grep -c -- "$1" <<<"$calls" || true; }

run orders_app
check "it returns the login and its password" "$output" $'username=orders_app\npassword=pw'
check "it reads the login's static credentials" "$(count 'argv: .*/database/static-creds/orders_app$')" 1
check "it never rotates" "$(count rotate)" 0
check "it revokes its token" "$(count 'argv: .*revoke-self$')" 1
check "it sends GitHub's request token as a header" "$(count 'header: Authorization: bearer req$')" 1
check "it sends the OpenBao token as a header, twice" "$(count 'header: X-Vault-Token: bao-token$')" 2
check "no secret on a command line" "$(grep -c -E '^argv: .*(gh-jwt|bao-token|req)' <<<"$calls" || true)" 0
check "it masks the password" "$(grep -c '^::add-mask::pw$' <<<"$log" || true)" 1

run orders_app '{"data":{"username":"someone_else","password":"pw"}}'
check "a different username stops the deploy" "$status" 1
check "  and writes no output" "$output" ""
check "  and still revokes its token" "$(count 'revoke-self$')" 1

run orders_app '{"data":{"username":"orders_app","password":"pw\nusername=evil"}}'
check "a password with a line break stops the deploy" "$status" 1
check "  and writes no output" "$output" ""

run orders_app '{"data":{"username":"orders_app"}}'
check "a missing password stops the deploy" "$status" 1

run orders_app "" /static-creds/
check "a refused read stops the deploy" "$status" 1
check "  naming the path" "$(grep -c 'could not read database/static-creds/orders_app' <<<"$log" || true)" 1
check "  and still revokes its token" "$(count 'revoke-self$')" 1

run orders_app "" /auth/jwt/login
check "a refused login stops the deploy" "$status" 1
check "  before any read" "$(count static-creds)" 0

run "x'; --"
check "an account that is no role name stops the deploy" "$status" 1

TEST_ADDRESS='' BAO_ADDR=https://bao.from-env.test run orders_app
check "without the address input it uses BAO_ADDR" "$(count 'argv: .*https://bao.from-env.test/v1/database/static-creds/orders_app$')" 1

TEST_ADDRESS='' BAO_ADDR='' run orders_app
check "without any address it stops" "$status" 1
check "  before it fetches a token" "$(count 'audience=')" 0

TEST_AUTH_MOUNT=github-actions TEST_AUDIENCE=https://github.com/my-org TEST_MOUNT=database/main run orders_app
check "it logs in at the auth-mount it is given" "$(count 'argv: .*/v1/auth/github-actions/login$')" 1
check "  asking GitHub for the audience it is given" "$(count 'audience=https://github.com/my-org$')" 1
check "  and reads the database mount it is given" "$(count 'argv: .*/v1/database/main/static-creds/orders_app$')" 1

TEST_MOUNT='database/../sys' run orders_app
check "a mount that steps out of its path stops the deploy" "$status" 1
TEST_AUTH_MOUNT='jwt?x=1' run orders_app
check "an auth-mount that is no mount path stops the deploy" "$status" 1
check "  before it fetches a token" "$(count 'audience=')" 0

# The URL, for an application that takes one. Exported, so run's invocation inherits them.
export INPUT_HOST=db.example.com INPUT_PORT=5432 INPUT_DATABASE=orders
run orders_app '{"data":{"username":"orders_app","password":"p@ss/w:rd?#%x"}}'
check "with host and database it also returns the URL, the password percent-encoded" "$output" \
  $'username=orders_app\npassword=p@ss/w:rd?#%x\nurl=postgres://orders_app:p%40ss%2Fw%3Ard%3F%23%25x@db.example.com:5432/orders'
check "  and masks the URL" "$(grep -c '^::add-mask::postgres://' <<<"$log" || true)" 1
check "  and masks the encoded password" "$(grep -c '^::add-mask::p%40ss%2Fw%3Ard%3F%23%25x$' <<<"$log" || true)" 1

INPUT_DATABASE='' run orders_app
check "a host without a database stops the deploy" "$status" 1
check "  before it fetches a token" "$(count 'audience=openbao')" 0

INPUT_HOST='db.example/evil' run orders_app
check "a host that is no host name stops the deploy" "$status" 1
check "  before it fetches a token" "$(count 'audience=openbao')" 0

INPUT_PORT=0 run orders_app
check "a port that is no port stops the deploy" "$status" 1

INPUT_DATABASE='x?sslmode=disable' run orders_app
check "a database that is no database name stops the deploy" "$status" 1
unset INPUT_HOST INPUT_PORT INPUT_DATABASE

[ "$failures" -eq 0 ] || exit 1
