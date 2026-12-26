#!/usr/bin/env bash
# Steps of the app deploy (.github/workflows/deploy.yml), kept here so they can be rehearsed
# on a throwaway compose project (KEIMELION_INFRA_DIR=<dir>). Policy: docs/runbook.md
# "Deploy, migrations & rollback".
#
#   app-deploy.sh resolve <service> <channel>   pull <image>:<channel> (dev or latest) and output
#                                               the running version (prev), the version behind
#                                               the channel (next) and changed=true|false
#   app-deploy.sh migrate <version>             apply the migrations of that API image while
#                                               the current API keeps serving
#   app-deploy.sh up <service> <version>        write the version to .env, swap the container
#   app-deploy.sh check <url> [<url>...]        first URL: wait for it (~90 s); the others
#                                               (smoke tests) must answer 2xx right after
#   app-deploy.sh rollback <service> <version> <url>...
#                                               previous version back (no rebuild), checked; for
#                                               the API, if this deploy migrated the schema
#                                               (SCHEMA_CHANGED=true) and the previous release
#                                               is unhealthy on it: restore the pre-deploy
#                                               snapshot, checked again
#
# RESTORE_CMD overrides the restore (default: the <BACKUP_UNIT_PREFIX>-db-restore@pre-deploy-api unit,
# prefix keimelion unless set).
set -euo pipefail

INFRA_DIR=${KEIMELION_INFRA_DIR:-$(cd "$(dirname "$0")/../.." && pwd)}
ENV_FILE=$INFRA_DIR/.env
VERSION_LABEL='{{index .Config.Labels "org.opencontainers.image.version"}}'
compose() { docker compose --project-directory "$INFRA_DIR" "$@"; }
notice() { echo "::notice::$*"; }
warning() { echo "::warning::$*"; }
error() { echo "::error::$*"; }

# <service> -> image and version variable of docker-compose.yml
image_of() {
  case "$1" in
    api) echo ghcr.io/keimelion/api ;;
    back) echo ghcr.io/keimelion/backoffice ;;
    landing) echo ghcr.io/keimelion/landing ;;
    web) echo ghcr.io/keimelion/web ;;
    *) error "no image for service $1" >&2; return 1 ;;
  esac
}
variable_of() {
  case "$1" in
    api) echo API_VERSION ;;
    back) echo BACKOFFICE_VERSION ;;
    landing) echo LANDING_VERSION ;;
    web) echo WEB_VERSION ;;
    *) error "no version variable for service $1" >&2; return 1 ;;
  esac
}

env_version() { sed -n "s/^$1=//p" "$ENV_FILE" | tail -n 1; }

# Written in place, never replaced: .env keeps its owner and mode. Locked: each app repo has its
# own deploy queue, two services can be deployed at the same time.
set_version() {
  local variable=$1 version=$2 content
  exec 9>>"$ENV_FILE"
  flock 9
  if grep -q "^$variable=" "$ENV_FILE"; then
    content=$(sed "s|^$variable=.*|$variable=$version|" "$ENV_FILE")
  else
    content=$(cat "$ENV_FILE")$'\n'"$variable=$version"
  fi
  printf '%s\n' "$content" >"$ENV_FILE"
  exec 9>&-
}

# --no-deps: .env is also the env_file of the API, which would be recreated along with every
# other service, its configuration having changed.
start_version() {
  local service=$1 version=$2 variable
  variable=$(variable_of "$service")
  # Nothing but an image tag may reach .env
  if [[ ! $version =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]]; then
    error "invalid version '$version' for $service"
    return 1
  fi
  set_version "$variable" "$version"
  compose up -d --no-deps "$service"
}

output() {
  echo "$1"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "$1" >>"$GITHUB_OUTPUT"; fi
}

# prev comes from the running container rather than .env, which may hold a moving tag on a new
# stack (API_VERSION=dev): rolling back to it would start the new image again.
resolve() {
  local service=$1 channel=$2 image variable cid prev="" next
  image=$(image_of "$service")
  variable=$(variable_of "$service")
  if [ ! -w "$ENV_FILE" ]; then
    error "$ENV_FILE is not writable by $(id -un) (docs/runbook.md \"App versions\")"
    return 1
  fi
  docker pull --quiet "$image:$channel"
  next=$(docker image inspect --format "$VERSION_LABEL" "$image:$channel")
  if [ -z "$next" ]; then
    error "$image:$channel has no version label"
    return 1
  fi
  # The tag itself is what .env will name: fail here, not once the container is stopped
  docker pull --quiet "$image:$next"
  cid=$(compose ps -q "$service")
  if [ -n "$cid" ]; then prev=$(docker inspect --format "$VERSION_LABEL" "$cid"); fi
  prev=${prev:-$(env_version "$variable")}
  output "prev=$prev"
  output "next=$next"
  if [ "$prev" = "$next" ] && [ "$(env_version "$variable")" = "$next" ]; then
    output "changed=false"
    notice "$service already at $next, nothing to deploy"
    return 0
  fi
  output "changed=true"
  notice "$service: ${prev:-none} -> $next"
}

# Applied migrations; 0 before the very first one.
# shellcheck disable=SC2016 # expanded inside the container
migration_count() {
  compose exec -T postgres sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -AtqX -c "SELECT count(*) FROM drizzle.__drizzle_migrations"' 2>/dev/null || echo 0
}

# Drizzle applies all pending migrations in ONE transaction: a failure leaves the schema
# untouched, and the current container was never stopped.
migrate() {
  local before after rc=0
  # The shell wins over .env, which still names the version that is serving
  export API_VERSION=$1
  before=$(migration_count)
  compose run --rm --no-deps -T api npm run --silent db:migrate || rc=$?
  after=$(migration_count)
  output "schema_changed=$([ "$before" != "$after" ] && echo true || echo false)"
  if [ "$rc" -ne 0 ]; then
    error "migration failed (exit $rc): schema unchanged ($after applied), the running API was not touched"
    return "$rc"
  fi
  notice "migrations: $before -> $after applied"
}

check() {
  local first=$1 i
  shift
  for i in $(seq 1 "${HEALTH_ATTEMPTS:-30}"); do
    if curl -fs -o /dev/null --max-time 5 "$first"; then break; fi
    if [ "$i" -eq "${HEALTH_ATTEMPTS:-30}" ]; then
      error "health check failed after $i attempts on $first"
      return 1
    fi
    sleep 3
  done
  for url in "$@"; do
    if ! curl -fsS -o /dev/null --max-time 5 --retry 2 --retry-delay 2 --retry-all-errors "$url"; then
      error "smoke test failed on $url"
      return 1
    fi
  done
  notice "healthy: $first $*"
}

rollback() {
  local service=$1 version=$2
  shift 2
  start_version "$service" "$version"
  if check "$@"; then
    warning "$service rolled back to $version"
    return 0
  fi

  if [ "$service" != api ] || [ "${SCHEMA_CHANGED:-false}" != true ]; then
    error "$service still unhealthy after the rollback: manual intervention needed"
    return 1
  fi
  warning "previous release unhealthy on the migrated schema: restoring the pre-deploy snapshot"
  if [ -n "${RESTORE_CMD:-}" ]; then
    bash -c "$RESTORE_CMD" || { error "restore failed"; return 1; }
  else
    sudo -n systemctl start --wait "${BACKUP_UNIT_PREFIX:-keimelion}-db-restore@pre-deploy-api.service" || {
      error "restore failed (journalctl -u ${BACKUP_UNIT_PREFIX:-keimelion}-db-restore@pre-deploy-api)"
      return 1
    }
  fi
  if check "$@"; then
    warning "database restored to the pre-deploy snapshot, previous release healthy (writes since the snapshot are lost; the broken state is in the pre-restore snapshot)"
    return 0
  fi
  error "API unhealthy even after the restore: manual intervention needed (docs/backup.md)"
  return 1
}

cmd=${1:?usage: $0 resolve|migrate|up|check|rollback ...}
shift
case "$cmd" in
  resolve) resolve "$@" ;;
  migrate) migrate "$@" ;;
  up) start_version "$@" ;;
  check) check "$@" ;;
  rollback) rollback "$@" ;;
  *) echo "unknown command $cmd" >&2; exit 2 ;;
esac
