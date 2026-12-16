#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ODOO_DIR="${SCRIPT_DIR}/Odoo"
ERPNEXT_DIR="${SCRIPT_DIR}/ERPNext"
ODOO_DB_NAME="odoo_demo"
PLACEHOLDER_SECRET="REPLACE_WITH_16_CHAR_RANDOM_SECRET"

usage() {
  cat <<'EOF'
Usage:
  bash setup.sh odoo                 Start Odoo 20.0 with demo data
  bash setup.sh erpnext              Start ERPNext v16 with a new site
  bash setup.sh both                 Start ERPNext v16 first, then Odoo 20.0
  bash setup.sh stop [target]        Stop containers (target: odoo|erpnext|all, default: all)
  bash setup.sh reset [target]       Stop containers and delete volumes (target: odoo|erpnext|all, default: all)
  bash setup.sh status               Show container status for both stacks
  bash setup.sh -h | --help          Show this help message
EOF
}

check_docker_ready() {
  if ! command -v docker >/dev/null 2>&1; then
    echo "Error: docker command not found. Install Docker Engine first." >&2
    return 1
  fi

  local docker_err compose_err info_err
  if ! docker_err="$(docker --version 2>&1)"; then
    echo "Error: docker command failed:" >&2
    echo "$docker_err" >&2
    if [[ "$docker_err" == *"WSL"* ]]; then
      echo "Hint: On Windows PowerShell, run .\\setup.ps1 instead, or enable WSL integration in Docker Desktop settings." >&2
    fi
    return 1
  fi
  if ! compose_err="$(docker compose version 2>&1)"; then
    echo "Error: docker compose v2 plugin failed:" >&2
    echo "$compose_err" >&2
    return 1
  fi
  if ! info_err="$(docker info >/dev/null 2>&1)"; then
    echo "Error: Docker daemon is not running." >&2
    echo "$info_err" >&2
    return 1
  fi
}

check_prerequisites() {
  check_docker_ready

  local arch
  arch="$(uname -m)"
  case "$arch" in
    armv7l|armv6l|i686)
      echo "Error: 32-bit OS (${arch}) cannot run linux/arm64 images. Use a 64-bit OS." >&2
      return 1
      ;;
    aarch64|arm64)
      export DOCKER_PLATFORM="${DOCKER_PLATFORM:-linux/arm64}"
      ;;
    x86_64|amd64)
      export DOCKER_PLATFORM="${DOCKER_PLATFORM:-linux/amd64}"
      ;;
    *)
      echo "Warning: Host architecture is ${arch}. Defaulting DOCKER_PLATFORM to linux/arm64." >&2
      export DOCKER_PLATFORM="${DOCKER_PLATFORM:-linux/arm64}"
      ;;
  esac

  if command -v free >/dev/null 2>&1; then
    local mem_mib swap_mib
    mem_mib="$(free -m | awk '/^Mem:/ {print $2}')"
    swap_mib="$(free -m | awk '/^Swap:/ {print $2}')"
    if [[ -n "$mem_mib" && -n "$swap_mib" && "$mem_mib" -le 4096 && "$swap_mib" -lt 2048 ]]; then
      echo "Warning: Host RAM is ${mem_mib} MiB and swap is ${swap_mib} MiB. Configure 2048 MiB swap to prevent OOM errors." >&2
    fi
  fi
}

generate_secret() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 12
    return 0
  fi
  od -An -tx1 -N12 /dev/urandom | tr -d ' \n'
  printf '\n'
}

ensure_env_file() {
  local stack_dir="${1:-}"
  if [[ -z "$stack_dir" || ! -d "$stack_dir" ]]; then
    echo "Error: Stack directory not found: ${stack_dir}" >&2
    return 1
  fi

  local example_file="${stack_dir}/.env.example"
  local env_file="${stack_dir}/.env"
  if [[ ! -f "$example_file" ]]; then
    echo "Error: Template file missing: ${example_file}" >&2
    return 1
  fi
  if [[ -f "$env_file" ]]; then
    return 0
  fi

  local tmp_file="${env_file}.tmp.$$"
  : > "$tmp_file"
  local line secret
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" == *"$PLACEHOLDER_SECRET"* ]]; then
      secret="$(generate_secret)"
      line="${line//"$PLACEHOLDER_SECRET"/$secret}"
    fi
    printf '%s\n' "$line" >> "$tmp_file"
  done < "$example_file"

  mv "$tmp_file" "$env_file"
  chmod 600 "$env_file"
}

read_env_value() {
  local env_file="${1:-}"
  local key="${2:-}"
  if [[ -z "$env_file" || ! -f "$env_file" || -z "$key" ]]; then
    echo "Error: Invalid arguments to read_env_value." >&2
    return 1
  fi

  awk -v k="$key" '
    index($0, k "=") == 1 {
      v = substr($0, length(k) + 2)
      gsub(/\r$/, "", v)
      if ((substr(v, 1, 1) == "\"" && substr(v, length(v), 1) == "\"") ||
          (substr(v, 1, 1) == "\x27" && substr(v, length(v), 1) == "\x27")) {
        v = substr(v, 2, length(v) - 2)
      }
      print v
      exit
    }
  ' "$env_file"
}

resolve_env_file() {
  local stack_dir="${1:-}"
  if [[ -f "${stack_dir}/.env" ]]; then
    printf '%s\n' "${stack_dir}/.env"
    return 0
  fi
  printf '%s\n' "${stack_dir}/.env.example"
}

get_lan_ip() {
  local ip=""
  if command -v hostname >/dev/null 2>&1; then
    ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
  fi
  if [[ -n "$ip" ]]; then
    printf '%s\n' "$ip"
    return 0
  fi
  printf '127.0.0.1\n'
}

http_status_code() {
  local url="${1:-}"
  if [[ -z "$url" ]]; then
    printf '000\n'
    return 0
  fi
  if command -v curl >/dev/null 2>&1; then
    curl -sS -o /dev/null -w '%{http_code}' --max-time 5 "$url" 2>/dev/null || printf '000\n'
    return 0
  fi
  if command -v python3 >/dev/null 2>&1; then
    python3 -c '
import sys, urllib.request, urllib.error
try:
    with urllib.request.urlopen(sys.argv[1], timeout=5) as r:
        print(r.status)
except urllib.error.HTTPError as e:
    print(e.code)
except Exception:
    print("000")
' "$url"
    return 0
  fi
  printf '000\n'
}

wait_for_http() {
  local url="${1:-}"
  local max_attempts="${2:-36}"
  local sleep_seconds="${3:-5}"
  if [[ -z "$url" ]]; then
    echo "Error: URL required for wait_for_http." >&2
    return 1
  fi

  local attempt code
  for ((attempt = 1; attempt <= max_attempts; attempt++)); do
    code="$(http_status_code "$url")"
    case "$code" in
      200|301|302|303)
        return 0
        ;;
    esac
    sleep "$sleep_seconds"
  done

  echo "Error: Timed out waiting for HTTP readiness at ${url} (last status: ${code:-000})." >&2
  return 1
}

verify_container_exited_zero() {
  local stack_dir="${1:-}"
  local service_name="${2:-}"
  local max_attempts="${3:-180}"
  local sleep_seconds="${4:-5}"
  if [[ -z "$stack_dir" || -z "$service_name" ]]; then
    echo "Error: stack_dir and service_name are required." >&2
    return 1
  fi

  local env_file cid state status exit_code attempt
  env_file="$(resolve_env_file "$stack_dir")"
  for ((attempt = 1; attempt <= max_attempts; attempt++)); do
    cid="$(docker compose -f "${stack_dir}/compose.yaml" --env-file "$env_file" ps -aq "$service_name")"
    if [[ -n "$cid" ]]; then
      state="$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' "$cid")"
      status="${state%% *}"
      exit_code="${state##* }"
      if [[ "$status" == "exited" ]]; then
        if [[ "$exit_code" == "0" ]]; then
          return 0
        fi
        echo "Error: Service ${service_name} exited with code ${exit_code}." >&2
        docker compose -f "${stack_dir}/compose.yaml" --env-file "$env_file" logs --tail 40 "$service_name" || true
        return 1
      fi
    fi
    sleep "$sleep_seconds"
  done

  echo "Error: Timed out waiting for ${service_name} to finish." >&2
  docker compose -f "${stack_dir}/compose.yaml" --env-file "$env_file" logs --tail 40 "$service_name" || true
  return 1
}

compose_pull_with_retry() {
  local stack_dir="${1:-}"
  local max_attempts="${2:-3}"
  local sleep_seconds="${3:-5}"
  if [[ -z "$stack_dir" || ! -d "$stack_dir" ]]; then
    echo "Error: Stack directory not found: ${stack_dir}" >&2
    return 1
  fi

  local attempt
  for ((attempt = 1; attempt <= max_attempts; attempt++)); do
    if (cd "$stack_dir" && docker compose pull); then
      return 0
    fi
    if [[ "$attempt" -lt "$max_attempts" ]]; then
      echo "Image pull attempt ${attempt} of ${max_attempts} failed. Retrying in ${sleep_seconds} seconds..." >&2
      sleep "$sleep_seconds"
    fi
  done

  echo "Error: Failed to pull Docker images in ${stack_dir} after ${max_attempts} attempts." >&2
  return 1
}

start_odoo() {
  echo "Starting Odoo 20.0 setup..."
  ensure_env_file "$ODOO_DIR"
  compose_pull_with_retry "$ODOO_DIR"

  local env_file="${ODOO_DIR}/.env"
  local pg_user odoo_port lan_ip db_exists
  pg_user="$(read_env_value "$env_file" "POSTGRES_USER")"
  pg_user="${pg_user:-odoo}"
  odoo_port="$(read_env_value "$env_file" "ODOO_PORT")"
  odoo_port="${odoo_port:-8069}"

  (cd "$ODOO_DIR" && docker compose up -d --wait --wait-timeout 120 db)

  db_exists="$(cd "$ODOO_DIR" && docker compose exec -T db psql -U "$pg_user" -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname='${ODOO_DB_NAME}'" | tr -d '[:space:]')"
  if [[ "$db_exists" != "1" ]]; then
    echo "Initializing Odoo database '${ODOO_DB_NAME}' with demo data..."
    (cd "$ODOO_DIR" && docker compose run --rm --no-deps odoo odoo -d "$ODOO_DB_NAME" -i base --with-demo --stop-after-init)
  else
    echo "Odoo database '${ODOO_DB_NAME}' already exists. Skipping initialization."
  fi

  (cd "$ODOO_DIR" && docker compose up -d odoo)
  echo "Waiting for Odoo web interface on port ${odoo_port}..."
  wait_for_http "http://127.0.0.1:${odoo_port}/web/health" 36 5

  lan_ip="$(get_lan_ip)"
  cat <<EOF

Odoo 20.0 is ready:
  URL:      http://${lan_ip}:${odoo_port}
  Database: ${ODOO_DB_NAME}
  Username: admin
  Password: admin
EOF
}

start_erpnext() {
  echo "Starting ERPNext v16 setup..."
  echo "First-run ERPNext provisioning takes 3 to 10 minutes on Raspberry Pi 4 or 5."
  ensure_env_file "$ERPNEXT_DIR"
  compose_pull_with_retry "$ERPNEXT_DIR"

  local env_file="${ERPNEXT_DIR}/.env"
  local erpnext_port admin_pass site_name lan_ip
  erpnext_port="$(read_env_value "$env_file" "ERPNEXT_PORT")"
  erpnext_port="${erpnext_port:-8081}"
  admin_pass="$(read_env_value "$env_file" "ERPNEXT_ADMIN_PASSWORD")"
  site_name="$(read_env_value "$env_file" "ERPNEXT_SITE_NAME")"
  site_name="${site_name:-frontend}"

  if ! (cd "$ERPNEXT_DIR" && docker compose up -d); then
    docker compose -f "${ERPNEXT_DIR}/compose.yaml" --env-file "$env_file" logs --tail 40 create-site || true
    return 1
  fi

  verify_container_exited_zero "$ERPNEXT_DIR" "create-site" 180 5
  echo "Waiting for ERPNext web interface on port ${erpnext_port}..."
  wait_for_http "http://127.0.0.1:${erpnext_port}" 36 5

  lan_ip="$(get_lan_ip)"
  cat <<EOF

ERPNext v16 is ready:
  URL:      http://${lan_ip}:${erpnext_port}
  Site:     ${site_name}
  Username: Administrator
  Password: ${admin_pass}
EOF
}

stop_single_stack() {
  local stack_dir="${1:-}"
  local remove_volumes="${2:-false}"
  local env_file
  env_file="$(resolve_env_file "$stack_dir")"

  if [[ "$remove_volumes" == "true" ]]; then
    docker compose -f "${stack_dir}/compose.yaml" --env-file "$env_file" down -v
    return 0
  fi
  docker compose -f "${stack_dir}/compose.yaml" --env-file "$env_file" down
}

stop_stacks() {
  local target="${1:-all}"
  local remove_volumes="${2:-false}"
  case "$target" in
    odoo)
      stop_single_stack "$ODOO_DIR" "$remove_volumes"
      ;;
    erpnext)
      stop_single_stack "$ERPNEXT_DIR" "$remove_volumes"
      ;;
    all)
      stop_single_stack "$ODOO_DIR" "$remove_volumes"
      stop_single_stack "$ERPNEXT_DIR" "$remove_volumes"
      ;;
    *)
      echo "Error: Invalid stop target '${target}'. Use odoo, erpnext, or all." >&2
      return 1
      ;;
  esac
}

show_status() {
  local odoo_env erpnext_env
  odoo_env="$(resolve_env_file "$ODOO_DIR")"
  erpnext_env="$(resolve_env_file "$ERPNEXT_DIR")"

  echo "=== Odoo 20.0 ==="
  docker compose -f "${ODOO_DIR}/compose.yaml" --env-file "$odoo_env" ps
  echo "=== ERPNext v16 ==="
  docker compose -f "${ERPNEXT_DIR}/compose.yaml" --env-file "$erpnext_env" ps
}

main() {
  local cmd="${1:-}"
  case "$cmd" in
    odoo)
      check_prerequisites
      start_odoo
      ;;
    erpnext)
      check_prerequisites
      start_erpnext
      ;;
    both)
      check_prerequisites
      start_erpnext
      start_odoo
      ;;
    stop)
      check_prerequisites
      stop_stacks "${2:-all}" "false"
      ;;
    reset)
      check_prerequisites
      stop_stacks "${2:-all}" "true"
      ;;
    status)
      check_prerequisites
      show_status
      ;;
    -h|--help)
      usage
      ;;
    *)
      usage >&2
      return 1
      ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
