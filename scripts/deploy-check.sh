#!/usr/bin/env bash
# make deploy-check: the files no Java test reads -- the workflows, the shell and Node scripts, the
# browser scripts, the compose files and Caddy's. CI runs it on every change (.github/workflows/ci.yml).
#
# Needs Docker and nothing else: every tool is an image. It reads no .env and starts no service, so
# it says the same on a fresh clone as on a machine whose stack is running. Every check runs, and
# exit 1 when any failed.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

ACTIONLINT_IMAGE=rhysd/actionlint:1.7.12@sha256:b1934ee5f1c509618f2508e6eb47ee0d3520686341fec936f3b79331f9315667
SHELLCHECK_IMAGE=koalaman/shellcheck:v0.11.0@sha256:61862eba1fcf09a484ebcc6feea46f1782532571a34ed51fedf90dd25f925a8d
NODE_IMAGE=${NODE_IMAGE:-node:24.21.0-alpine3.24@sha256:ebfe2f90462722a7a4de65e91990e97fe0d401c70e0e762c5b53302f905ec1c1}
CADDY_IMAGE=$(grep -oE 'caddy:[0-9][^ ]*' docker-compose.standalone.yml | head -n 1)

failed=0
# check WHAT COMMAND…: its output only when it fails.
check() {
  local what=$1 out
  shift
  if out=$("$@" 2>&1); then
    printf '  \033[32m✓\033[0m %s\n' "$what"
  else
    printf '  \033[31m✗\033[0m %s\n%s\n' "$what" "$out"
    failed=$((failed + 1))
  fi
}
in_repo() { docker run --rm -v "$PWD:/repo:ro" -w /repo "$@"; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

echo "Checking the deployment files"

# ---- workflows and scripts -----------------------------------------------------------------------
check "workflows (actionlint)" in_repo "$ACTIONLINT_IMAGE"
# -S warning: the notes below it are single-quoted commands that a shell in a container expands.
check "shell scripts (shellcheck)" in_repo "$SHELLCHECK_IMAGE" -x -S warning scripts/*.sh platform/postgres/*.sh
# Syntax only. The two browser scripts have no other automated check.
# shellcheck disable=SC2016 # expanded by the container's shell
check "Node and browser scripts parse" in_repo "$NODE_IMAGE" sh -c 'for f; do node --check "$f" || exit 1; done' -- \
  scripts/*.mjs pacod-cms-site/src/main/resources/static/site-assets/site.js \
  pacod-cms-studio/src/main/resources/static/mgmt-assets/mgmt.js

# ---- compose -------------------------------------------------------------------------------------
# Each environment's preset with a stand-in for every value compose insists on (${KEY:?…}). In an
# empty environment: make exports this machine's settings, and compose prefers those to its env files.
grep -ohE '\$\{[A-Z_]+:\?' docker-compose*.yml | tr -cd 'A-Z_\n' | sort -u | sed 's/$/=stand-in/' > "$tmp/env"
compose_config() {
  local preset=$1 overlay=$2
  env -i PATH="$PATH" HOME="$HOME" ${DOCKER_HOST:+DOCKER_HOST="$DOCKER_HOST"} \
    docker compose --env-file "env/$preset.env" --env-file "$tmp/env" -f docker-compose.yml -f "$overlay" \
    --profile '*' config --quiet
}
for preset in dev stage prod; do
  check "compose files, ENV=$preset" compose_config "$preset" docker-compose.standalone.yml
done
check "compose files, PROXY_MODE=external" compose_config prod docker-compose.external.yml

# ---- Caddy ---------------------------------------------------------------------------------------
# With the values compose and the Makefile give it.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=www.example.net \
  -keyout "$tmp/privkey.pem" -out "$tmp/fullchain.pem" 2>/dev/null
chmod 644 "$tmp/privkey.pem"
caddy_validate() {
  local file=$1 studio=$2 public=$3 pair=$4
  docker run --rm -e ID_HOST=id.example.com -e CMS_STUDIO_SITE="$studio" -e CMS_PUBLIC_SITE="$public" \
    -e CMS_PUBLIC_TLS="import cms-on-demand-tls" -e CADDY_SUPPLIED_PAIR="$pair" \
    -v "$PWD/docker/caddy/$file:/etc/caddy/Caddyfile:ro" \
    -v "$PWD/docker/caddy/supplied-pair.caddy:/etc/caddy/supplied-pair.caddy:ro" \
    -v "$PWD/platform/caddy:/etc/caddy/sites:ro" \
    -v "$tmp/fullchain.pem:/etc/caddy/tls/fullchain.pem:ro" -v "$tmp/privkey.pem:/etc/caddy/tls/privkey.pem:ro" \
    "$CADDY_IMAGE" caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
}
check "Caddyfile.dev" caddy_validate Caddyfile.dev \
  "http://studio.example.com, https://studio.example.com" "http://, https://" ""
check "Caddyfile" caddy_validate Caddyfile https://studio.example.com https:// ""
check "Caddyfile with a supplied pair" caddy_validate Caddyfile https://studio.example.com https:// \
  "import supplied-pair.caddy"

if [ "$failed" -gt 0 ]; then
  echo "$failed check(s) failed."
  exit 1
fi
echo "All passed."
