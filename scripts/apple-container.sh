#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEV_POSTGRES="asobeast-dev-postgres"
DEV_REDIS="asobeast-dev-redis"
DEV_PG_VOLUME="asobeast-dev-pgdata"
DEV_REDIS_VOLUME="asobeast-dev-redisdata"
DEV_NETWORK="asobeast-dev"

PROD_POSTGRES="asobeast-postgres"
PROD_REDIS="asobeast-redis"
PROD_API="asobeast-api"
PROD_WEB="asobeast-web"
PROD_PG_VOLUME="asobeast-pgdata"
PROD_REDIS_VOLUME="asobeast-redisdata"
PROD_BACKEND_NET="asobeast-backend"
PROD_FRONTEND_NET="asobeast-frontend"
PROD_API_IMAGE="asobeast-api:local"
PROD_WEB_IMAGE="asobeast-web:local"

POSTGRES_IMAGE="postgres:18-alpine"
REDIS_IMAGE="redis:8-alpine"

TEMP_FILES=()

cleanup_temp_files() {
  if [ "${#TEMP_FILES[@]}" -gt 0 ]; then
    local f
    for f in "${TEMP_FILES[@]}"; do
      rm -f -- "${f}"
    done
  fi
}
trap cleanup_temp_files EXIT

die() {
  echo "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: scripts/apple-container.sh <command> [subcommand] [options]

Commands:
  dev up                  Start PostgreSQL (127.0.0.1:5433) and Redis (127.0.0.1:6380)
  dev down [--volumes|-v] Stop and delete dev containers (and volumes with --volumes)
  dev status              Show dev container status
  dev logs [service] [-f] Show logs for postgres or redis
  dev pull                Pull postgres and redis images

  prod up [--build]       Build local images if missing (or with --build) and start stack
  prod build              Build local API and web images with container build
  prod down [--volumes|-v] Stop and delete stack containers (and volumes/networks with --volumes)
  prod status             Show production stack status
  prod logs [service] [-f] Show logs for postgres, redis, api, or web

  pull up                 Pull published GHCR images if missing and start stack
  pull pull               Pull postgres, redis, API, and web images
  pull down [--volumes|-v] Stop and delete stack containers (and volumes/networks with --volumes)
  pull status             Show production stack status
  pull logs [service] [-f] Show logs for postgres, redis, api, or web

  status                  Show all AsoBeast Apple container instances
  help                    Show this help text
EOF
}

check_platform() {
  local os arch
  os="$(uname -s)"
  arch="$(uname -m)"
  if [ "${os}" != "Darwin" ] || [ "${arch}" != "arm64" ]; then
    die "Apple container requires macOS on Apple Silicon (Darwin arm64), found ${os} ${arch}."
  fi
}

check_dependencies() {
  command -v container >/dev/null 2>&1 || die "Apple container CLI is not installed. Install it with: brew install container"
  command -v jq >/dev/null 2>&1 || die "jq is required but was not found on PATH."
  if ! container system status >/dev/null 2>&1; then
    die "Apple container system is not running. Initialize and start it with: container system kernel set --recommended && container system start"
  fi
}

parse_env_pairs() {
  local file="$1"
  awk '
    {
      line = $0
      sub(/\r$/, "", line)
      sub(/^[ \t]+/, "", line)
      if (line == "" || substr(line, 1, 1) == "#") next
      if (line ~ /^export[ \t]+/) sub(/^export[ \t]+/, "", line)
      eq = index(line, "=")
      if (eq == 0) next
      key = substr(line, 1, eq - 1)
      sub(/[ \t]+$/, "", key)
      if (key !~ /^[A-Za-z_][A-Za-z0-9_]*$/) next
      val = substr(line, eq + 1)
      sub(/^[ \t]+/, "", val)
      first = substr(val, 1, 1)
      len = length(val)
      if (first == "\"" && len >= 2) {
        endq = 0
        for (i = 2; i <= len; i++) {
          c = substr(val, i, 1)
          if (c == "\\" && i < len) {
            i++
            continue
          }
          if (c == "\"") {
            endq = i
            break
          }
        }
        if (endq > 0) {
          val = substr(val, 2, endq - 2)
        }
      } else if (first == "\x27" && len >= 2) {
        endq = index(substr(val, 2), "\x27")
        if (endq > 0) {
          val = substr(val, 2, endq - 1)
        }
      } else {
        sub(/[ \t]+#.*$/, "", val)
        sub(/[ \t]+$/, "", val)
      }
      printf "%s\n%s\n", key, val
    }
  ' "${file}"
}

load_env_file() {
  local file="$1"
  [ -f "${file}" ] || return 0
  local key val
  while IFS= read -r key && IFS= read -r val; do
    if [ -z "${!key+x}" ]; then
      export "${key}=${val}"
    fi
  done < <(parse_env_pairs "${file}")
}

make_temp_env_file() {
  local tmp
  tmp="$(umask 077 && mktemp "${TMPDIR:-/tmp}/asobeast-container-env.XXXXXX")"
  chmod 600 "${tmp}"
  TEMP_FILES+=("${tmp}")
  printf '%s' "${tmp}"
}

append_sanitized_env_file() {
  local src="$1"
  local dest="$2"
  [ -f "${src}" ] || return 0
  local key val
  while IFS= read -r key && IFS= read -r val; do
    printf '%s=%s\n' "${key}" "${val}" >>"${dest}"
  done < <(parse_env_pairs "${src}")
}

default_image_tag() {
  jq -r '.version' "${ROOT}/package.json"
}

container_exists() {
  local name="$1"
  container list --all -q | grep -Fxq "${name}"
}

container_running() {
  local name="$1"
  container list -q | grep -Fxq "${name}"
}

network_exists() {
  local name="$1"
  container network list -q | grep -Fxq "${name}"
}

volume_exists() {
  local name="$1"
  container volume list -q | grep -Fxq "${name}"
}

image_exists() {
  local image="$1"
  container image inspect "${image}" >/dev/null 2>&1
}

ensure_network() {
  local name="$1"
  local mode="${2:-}"
  if network_exists "${name}"; then
    return 0
  fi
  if [ "${mode}" = "internal" ]; then
    container network create --internal "${name}" >/dev/null
  else
    container network create "${name}" >/dev/null
  fi
}

ensure_volume() {
  local name="$1"
  if ! volume_exists "${name}"; then
    container volume create "${name}" >/dev/null
  fi
}

delete_network_if_exists() {
  local name="$1"
  if network_exists "${name}"; then
    container network delete "${name}" >/dev/null || true
  fi
}

delete_volume_if_exists() {
  local name="$1"
  if volume_exists "${name}"; then
    container volume delete "${name}" >/dev/null || true
  fi
}

stop_and_delete_container() {
  local name="$1"
  local timeout="${2:-10}"
  if ! container_exists "${name}"; then
    return 0
  fi
  if container_running "${name}"; then
    container stop --time "${timeout}" "${name}" >/dev/null || true
  fi
  container delete -f "${name}" >/dev/null || true
}

container_ip_on_network() {
  local name="$1"
  local network="$2"
  local cidr
  cidr="$(container inspect "${name}" | jq -r --arg net "${network}" '.[0].status.networks[] | select(.network == $net) | .ipv4Address' | head -n 1)"
  [ -n "${cidr}" ] && [ "${cidr}" != "null" ] || die "Could not resolve IPv4 address for ${name} on network ${network}."
  printf '%s' "${cidr%%/*}"
}

wait_until() {
  local label="$1"
  local timeout_sec="$2"
  shift 2
  local deadline=$((SECONDS + timeout_sec))
  while [ "${SECONDS}" -lt "${deadline}" ]; do
    if "$@" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  die "Timed out after ${timeout_sec}s waiting for ${label}."
}

wait_postgres() {
  local name="$1"
  local db="$2"
  wait_until "${name} to become healthy" 60 container exec "${name}" pg_isready -U asobeast -d "${db}"
}

wait_redis() {
  local name="$1"
  wait_until "${name} to become healthy" 45 container exec "${name}" redis-cli ping
}

wait_api() {
  local name="$1"
  wait_until "${name} to pass /health" 120 container exec "${name}" node -e "fetch('http://127.0.0.1:4000/health').then(r=>{if(!r.ok)process.exit(1)}).catch(()=>process.exit(1))"
}

wait_web() {
  local name="$1"
  wait_until "${name} to pass /api/health" 60 container exec "${name}" node -e "fetch('http://127.0.0.1:3000/api/health').then(r=>{if(!r.ok)process.exit(1)}).catch(()=>process.exit(1))"
}

print_status_for() {
  local targets="$*"
  local found=0
  local id
  for id in ${targets}; do
    if container_exists "${id}"; then
      found=1
      break
    fi
  done
  if [ "${found}" -eq 0 ]; then
    echo "No matching containers exist."
    return 0
  fi
  container list --all --format json | jq -r --arg ids "${targets}" '
    ($ids | split(" ")) as $wanted |
    ["NAME", "STATE", "IMAGE", "NETWORKS", "PORTS"],
    (.[] | select(.id as $id | $wanted | index($id)) | [
      .id,
      (.status.state // "stopped"),
      (.configuration.image.reference // "-"),
      ((.status.networks // []) | map(.network + "=" + (.ipv4Address // "-" | split("/")[0])) | join(",") | if . == "" then "-" else . end),
      ((.configuration.publishedPorts // []) | map((if .hostAddress then .hostAddress + ":" else "" end) + (.hostPort | tostring) + "->" + (.containerPort | tostring)) | join(",") | if . == "" then "-" else . end)
    ]) | @tsv
  ' | column -t -s $'\t'
}

show_logs() {
  local prefix="$1"
  shift
  local follow=0
  local service=""
  local tail_lines="${CONTAINER_LOG_TAIL:-200}"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -f|--follow)
        follow=1
        ;;
      -n)
        shift
        [ "$#" -gt 0 ] || die "-n requires a line count."
        tail_lines="$1"
        ;;
      *)
        if [ -n "${service}" ]; then
          die "Unexpected argument: $1"
        fi
        service="$1"
        ;;
    esac
    shift
  done

  if [ -n "${service}" ]; then
    local target="${prefix}-${service}"
    container_exists "${target}" || die "Container ${target} does not exist."
    if [ "${follow}" -eq 1 ]; then
      exec container logs --follow -n "${tail_lines}" "${target}"
    else
      container logs -n "${tail_lines}" "${target}"
    fi
    return 0
  fi

  if [ "${follow}" -eq 1 ]; then
    die "Specify a service name when using --follow (for example: logs api -f)."
  fi

  local names
  if [ "${prefix}" = "asobeast-dev" ]; then
    names="${DEV_POSTGRES} ${DEV_REDIS}"
  else
    names="${PROD_POSTGRES} ${PROD_REDIS} ${PROD_API} ${PROD_WEB}"
  fi

  local name
  for name in ${names}; do
    if container_exists "${name}"; then
      echo "=== ${name} ==="
      container logs -n "${tail_lines}" "${name}" || true
    fi
  done
}

dev_up() {
  ensure_network "${DEV_NETWORK}"
  ensure_volume "${DEV_PG_VOLUME}"
  ensure_volume "${DEV_REDIS_VOLUME}"

  stop_and_delete_container "${DEV_POSTGRES}" 10
  stop_and_delete_container "${DEV_REDIS}" 10

  container run -d \
    --name "${DEV_POSTGRES}" \
    --network "${DEV_NETWORK}" \
    --memory 512M \
    --publish 127.0.0.1:5433:5432 \
    --volume "${DEV_PG_VOLUME}:/var/lib/postgresql" \
    --env POSTGRES_USER=asobeast \
    --env POSTGRES_PASSWORD=asobeast \
    --env POSTGRES_DB=asobeast \
    "${POSTGRES_IMAGE}" >/dev/null

  container run -d \
    --name "${DEV_REDIS}" \
    --network "${DEV_NETWORK}" \
    --memory 320M \
    --publish 127.0.0.1:6380:6379 \
    --volume "${DEV_REDIS_VOLUME}:/data" \
    "${REDIS_IMAGE}" >/dev/null

  wait_postgres "${DEV_POSTGRES}" "asobeast"
  wait_redis "${DEV_REDIS}"

  echo "Dev services ready: PostgreSQL at 127.0.0.1:5433, Redis at 127.0.0.1:6380."
}

dev_down() {
  local remove_volumes=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --volumes|-v)
        remove_volumes=1
        ;;
      *)
        die "Unknown option for dev down: $1"
        ;;
    esac
    shift
  done

  stop_and_delete_container "${DEV_REDIS}" 10
  stop_and_delete_container "${DEV_POSTGRES}" 10

  if [ "${remove_volumes}" -eq 1 ]; then
    delete_volume_if_exists "${DEV_PG_VOLUME}"
    delete_volume_if_exists "${DEV_REDIS_VOLUME}"
    delete_network_if_exists "${DEV_NETWORK}"
  fi
}

dev_pull() {
  container image pull "${POSTGRES_IMAGE}"
  container image pull "${REDIS_IMAGE}"
}

cmd_dev() {
  local sub="${1:-}"
  [ -n "${sub}" ] || die "Missing subcommand for dev (expected: up, down, status, logs, pull)."
  shift
  case "${sub}" in
    up) dev_up "$@" ;;
    down) dev_down "$@" ;;
    status) print_status_for "${DEV_POSTGRES}" "${DEV_REDIS}" ;;
    logs) show_logs "asobeast-dev" "$@" ;;
    pull) dev_pull "$@" ;;
    *) die "Unknown dev subcommand: ${sub}" ;;
  esac
}

load_stack_config() {
  load_env_file "${ROOT}/.env"

  [ -n "${POSTGRES_PASSWORD:-}" ] || die "POSTGRES_PASSWORD is required. Set it in .env or the environment."
  [ -n "${AUTH_SECRET:-}" ] || die "AUTH_SECRET is required. Set it in .env or the environment."
  if [ "${#AUTH_SECRET}" -lt 32 ]; then
    die "AUTH_SECRET must be at least 32 characters."
  fi

  ASOBEAST_PORT="${ASOBEAST_PORT:-3001}"
  if ! [[ "${ASOBEAST_PORT}" =~ ^[0-9]+$ ]]; then
    die "ASOBEAST_PORT must be a port number, got: ${ASOBEAST_PORT}"
  fi

  AUTH_COOKIE_SECURE="${AUTH_COOKIE_SECURE:-true}"
  WEB_PUBLIC_URL="${WEB_PUBLIC_URL:-http://localhost:${ASOBEAST_PORT}}"
  LOG_LEVEL="${LOG_LEVEL:-log}"
  TRUST_PROXY="${TRUST_PROXY:-0}"
  STATUS_PAGE_URL="${STATUS_PAGE_URL:-}"
  ASOBEAST_IMAGE_OWNER="${ASOBEAST_IMAGE_OWNER:-asobeast}"
  ASOBEAST_IMAGE_TAG="${ASOBEAST_IMAGE_TAG:-$(default_image_tag)}"
}

build_prod_images() {
  local build_memory="${CONTAINER_BUILD_MEMORY:-4G}"
  local build_cpus="${CONTAINER_BUILD_CPUS:-}"
  local builder_args=()
  builder_args+=(--memory "${build_memory}")
  if [ -n "${build_cpus}" ]; then
    builder_args+=(--cpus "${build_cpus}")
  fi

  container build "${builder_args[@]}" -f "${ROOT}/apps/api/Dockerfile" -t "${PROD_API_IMAGE}" "${ROOT}"
  container build "${builder_args[@]}" -f "${ROOT}/apps/web/Dockerfile" -t "${PROD_WEB_IMAGE}" "${ROOT}"
}

pull_published_images() {
  load_env_file "${ROOT}/.env"
  local owner="${ASOBEAST_IMAGE_OWNER:-asobeast}"
  local tag="${ASOBEAST_IMAGE_TAG:-$(default_image_tag)}"
  container image pull "${POSTGRES_IMAGE}"
  container image pull "${REDIS_IMAGE}"
  container image pull "ghcr.io/${owner}/asobeast-api:${tag}"
  container image pull "ghcr.io/${owner}/asobeast-web:${tag}"
}

stack_up() {
  local mode="$1"
  shift
  local force_build=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --build)
        force_build=1
        ;;
      *)
        die "Unknown option for ${mode} up: $1"
        ;;
    esac
    shift
  done

  load_stack_config

  local api_image web_image
  if [ "${mode}" = "prod" ]; then
    api_image="${PROD_API_IMAGE}"
    web_image="${PROD_WEB_IMAGE}"
    if [ "${force_build}" -eq 1 ] || ! image_exists "${api_image}" || ! image_exists "${web_image}"; then
      build_prod_images
    fi
  else
    api_image="ghcr.io/${ASOBEAST_IMAGE_OWNER}/asobeast-api:${ASOBEAST_IMAGE_TAG}"
    web_image="ghcr.io/${ASOBEAST_IMAGE_OWNER}/asobeast-web:${ASOBEAST_IMAGE_TAG}"
  fi

  ensure_network "${PROD_BACKEND_NET}" "internal"
  ensure_network "${PROD_FRONTEND_NET}"
  ensure_volume "${PROD_PG_VOLUME}"
  ensure_volume "${PROD_REDIS_VOLUME}"

  stop_and_delete_container "${PROD_WEB}" 10
  stop_and_delete_container "${PROD_API}" 90
  stop_and_delete_container "${PROD_REDIS}" 10
  stop_and_delete_container "${PROD_POSTGRES}" 10

  local pg_env_file
  pg_env_file="$(make_temp_env_file)"
  {
    printf 'POSTGRES_USER=asobeast\n'
    printf 'POSTGRES_PASSWORD=%s\n' "${POSTGRES_PASSWORD}"
    printf 'POSTGRES_DB=asobeast\n'
  } >"${pg_env_file}"

  container run -d \
    --name "${PROD_POSTGRES}" \
    --network "${PROD_BACKEND_NET}" \
    --memory 512M \
    --volume "${PROD_PG_VOLUME}:/var/lib/postgresql" \
    --env-file "${pg_env_file}" \
    "${POSTGRES_IMAGE}" \
    postgres \
    -c shared_buffers=96MB \
    -c hash_mem_multiplier=1 \
    -c maintenance_work_mem=32MB \
    -c autovacuum_max_workers=2 \
    -c max_parallel_workers_per_gather=0 \
    -c max_parallel_maintenance_workers=0 >/dev/null

  container run -d \
    --name "${PROD_REDIS}" \
    --network "${PROD_BACKEND_NET}" \
    --memory 320M \
    --volume "${PROD_REDIS_VOLUME}:/data" \
    "${REDIS_IMAGE}" \
    redis-server \
    --maxmemory 192mb \
    --maxmemory-policy noeviction >/dev/null

  wait_postgres "${PROD_POSTGRES}" "asobeast"
  wait_redis "${PROD_REDIS}"

  local pg_ip redis_ip
  pg_ip="$(container_ip_on_network "${PROD_POSTGRES}" "${PROD_BACKEND_NET}")"
  redis_ip="$(container_ip_on_network "${PROD_REDIS}" "${PROD_BACKEND_NET}")"

  mkdir -p "${ROOT}/apps/api/keys"

  local api_env_file
  api_env_file="$(make_temp_env_file)"
  append_sanitized_env_file "${ROOT}/apps/api/.env" "${api_env_file}"
  {
    printf 'DATABASE_URL=postgresql://asobeast:%s@%s:5432/asobeast\n' "${POSTGRES_PASSWORD}" "${pg_ip}"
    printf 'REDIS_HOST=%s\n' "${redis_ip}"
    printf 'REDIS_PORT=6379\n'
    printf 'PORT=4000\n'
    printf 'DEFAULT_COUNTRY=us\n'
    printf 'NODE_ENV=production\n'
    printf 'AUTH_SECRET=%s\n' "${AUTH_SECRET}"
    printf 'AUTH_COOKIE_SECURE=%s\n' "${AUTH_COOKIE_SECURE}"
    printf 'WEB_PUBLIC_URL=%s\n' "${WEB_PUBLIC_URL}"
    printf 'TRUST_PROXY=1\n'
    printf 'LOG_LEVEL=%s\n' "${LOG_LEVEL}"
  } >>"${api_env_file}"

  container run -d \
    --name "${PROD_API}" \
    --network "${PROD_FRONTEND_NET}" \
    --network "${PROD_BACKEND_NET}" \
    --memory 1024M \
    --volume "${ROOT}/apps/api/keys:/repo/apps/api/keys:ro" \
    --env-file "${api_env_file}" \
    "${api_image}" >/dev/null

  wait_api "${PROD_API}"

  local api_ip
  api_ip="$(container_ip_on_network "${PROD_API}" "${PROD_FRONTEND_NET}")"

  local web_env_file
  web_env_file="$(make_temp_env_file)"
  append_sanitized_env_file "${ROOT}/apps/web/.env" "${web_env_file}"
  {
    printf 'API_INTERNAL_URL=http://%s:4000\n' "${api_ip}"
    printf 'HOSTNAME=0.0.0.0\n'
    printf 'TRUST_PROXY=%s\n' "${TRUST_PROXY}"
    printf 'STATUS_PAGE_URL=%s\n' "${STATUS_PAGE_URL}"
  } >>"${web_env_file}"

  container run -d \
    --name "${PROD_WEB}" \
    --network "${PROD_FRONTEND_NET}" \
    --memory 384M \
    --publish "${ASOBEAST_PORT}:3000" \
    --env-file "${web_env_file}" \
    "${web_image}" >/dev/null

  wait_web "${PROD_WEB}"

  echo "AsoBeast is running at http://localhost:${ASOBEAST_PORT}"
}

stack_down() {
  local remove_volumes=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --volumes|-v)
        remove_volumes=1
        ;;
      *)
        die "Unknown option for down: $1"
        ;;
    esac
    shift
  done

  stop_and_delete_container "${PROD_WEB}" 10
  stop_and_delete_container "${PROD_API}" 90
  stop_and_delete_container "${PROD_REDIS}" 10
  stop_and_delete_container "${PROD_POSTGRES}" 10

  if [ "${remove_volumes}" -eq 1 ]; then
    delete_volume_if_exists "${PROD_PG_VOLUME}"
    delete_volume_if_exists "${PROD_REDIS_VOLUME}"
    delete_network_if_exists "${PROD_FRONTEND_NET}"
    delete_network_if_exists "${PROD_BACKEND_NET}"
  fi
}

cmd_prod() {
  local sub="${1:-}"
  [ -n "${sub}" ] || die "Missing subcommand for prod (expected: up, build, down, status, logs)."
  shift
  case "${sub}" in
    up) stack_up "prod" "$@" ;;
    build) build_prod_images ;;
    down) stack_down "$@" ;;
    status) print_status_for "${PROD_POSTGRES}" "${PROD_REDIS}" "${PROD_API}" "${PROD_WEB}" ;;
    logs) show_logs "asobeast" "$@" ;;
    *) die "Unknown prod subcommand: ${sub}" ;;
  esac
}

cmd_pull() {
  local sub="${1:-}"
  [ -n "${sub}" ] || die "Missing subcommand for pull (expected: up, pull, down, status, logs)."
  shift
  case "${sub}" in
    up) stack_up "pull" "$@" ;;
    pull) pull_published_images ;;
    down) stack_down "$@" ;;
    status) print_status_for "${PROD_POSTGRES}" "${PROD_REDIS}" "${PROD_API}" "${PROD_WEB}" ;;
    logs) show_logs "asobeast" "$@" ;;
    *) die "Unknown pull subcommand: ${sub}" ;;
  esac
}

main() {
  local cmd="${1:-help}"
  if [ "$#" -gt 0 ]; then
    shift
  fi

  case "${cmd}" in
    help|-h|--help)
      usage
      return 0
      ;;
    dev)
      check_platform
      check_dependencies
      cmd_dev "$@"
      ;;
    prod)
      check_platform
      check_dependencies
      cmd_prod "$@"
      ;;
    pull)
      check_platform
      check_dependencies
      cmd_pull "$@"
      ;;
    status)
      check_platform
      check_dependencies
      print_status_for "${DEV_POSTGRES}" "${DEV_REDIS}" "${PROD_POSTGRES}" "${PROD_REDIS}" "${PROD_API}" "${PROD_WEB}"
      ;;
    *)
      usage >&2
      die "Unknown command: ${cmd}"
      ;;
  esac
}

main "$@"
