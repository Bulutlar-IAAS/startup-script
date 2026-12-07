#!/usr/bin/env bash
#
# nextcloud-full-noninteractive.sh
# Production Nextcloud automated installer for Ubuntu 24.04 and 26.04 LTS
# Includes Docker services: Imaginary, Elasticsearch, Whiteboard, Euro-Office, AppAPI

# Domain sources:
#   1. -d/--domain flag
#   2. NC_DOMAIN env var
#   3. Interactive prompt - Enter accepts the auto domain
#      <prefix>.<ip-dashed>.abrhaland.net

set -Eeuo pipefail
readonly FULL_INTERACTIVE=false


readonly SCRIPT_START_TIME=$SECONDS
INSTALL_PHASE_STARTED=$SCRIPT_START_TIME
INSTALL_TIMING_LOG=""
INSTALL_APT_WORK=""
INSTALL_APT_INDEX_READY=false

PROJECT_DIR="/opt/nextcloud"
NCWWW_DIR="/var/www/nextcloud"
NCDATA_DIR="/var/nextcloud-data"
BACKUP_DIR="${PROJECT_DIR}/backups"
LOG_DIR="/var/log/nextcloud"
SSL_CERT_DIR="/etc/ssl/nextcloud"
DOCKER_DIR="/opt/nextcloud-docker"
HPB_DIR="/opt/talk-hpb"
HPB_IMAGE="${HPB_IMAGE:-docker.io/strukturag/nextcloud-spreed-signaling:latest}"
readonly FULL_IMAGINARY_IMAGE=ghcr.io/nextcloud-releases/aio-imaginary:latest
readonly FULL_EURO_OFFICE_IMAGE=ghcr.io/euro-office/documentserver:latest
readonly FULL_EURO_OFFICE_HEALTH_START_PERIOD=360
readonly FULL_HARP_IMAGE=ghcr.io/nextcloud-releases/aio-harp:latest
readonly FULL_NATS_IMAGE=nats:latest

CLI_DOMAIN=""
CLI_EMAIL=""
CLI_ADMIN_USER=""
CLI_ADMIN_PASS=""
CLI_IP=""
SERVER_IP_OVERRIDE="${SERVER_IP_OVERRIDE:-}"
FORCE_DEPLOY=false
DO_UNINSTALL=false
ASSUME_YES=false
PURGE_BACKUPS=false
BOOTSTRAP_GATE=/etc/apache2/nextcloud-bootstrap.conf
BOOTSTRAP_ADMIN=/opt/nextcloud/.bootstrap-admin
MAINTENANCE_LOCK=/run/lock/nextcloud-maintenance/service.lock
CODE_PERMISSIONS_OPEN=false
SUBDOMAIN_PREFIX="${SUBDOMAIN_PREFIX:-nxcloud}"

# -----------------------------------------------------------------------------
# Styling & helpers
# -----------------------------------------------------------------------------
if [[ -t 1 ]]; then
  C_RESET=$(printf '\033[0m')
  C_BOLD=$(printf '\033[1m')
  C_GREEN=$(printf '\033[32m')
  C_YELLOW=$(printf '\033[33m')
  C_BLUE=$(printf '\033[34m')
  C_RED=$(printf '\033[31m')
  C_CYAN=$(printf '\033[36m')
else
  C_RESET='' C_BOLD='' C_GREEN='' C_YELLOW='' C_BLUE='' C_RED='' C_CYAN=''
fi
readonly C_RESET C_BOLD C_GREEN C_YELLOW C_BLUE C_RED C_CYAN

info()    { printf "${C_BLUE}==>${C_RESET} %s\n" "$*"; }
substep() { printf "  ${C_CYAN}->${C_RESET} %s\n" "$*"; }
ok()      { printf "  ${C_GREEN}[OK]${C_RESET} %s\n" "$*"; }
warn()    { printf "  ${C_YELLOW}! [WARNING]${C_RESET} %s\n" "$*" >&2; }
err()     { printf "  ${C_RED}[ERROR]${C_RESET} %s\n" "$*" >&2; }
die()     { err "$*"; exit 1; }

env_escape() {
  local v="$1"
  [[ "$v" != *$'\n'* && "$v" != *$'\r'* ]] \
    || die "Cannot write a multi-line value into ${PROJECT_DIR}/.env"
  if [[ "$v" != *"'"* ]]; then
    printf "'%s'" "$v"
  else
    v="${v//\\/\\\\}"
    v="${v//\"/\\\"}"
    v="${v//\$/\\\$}"
    v="${v//\`/\\\`}"
    printf '"%s"' "$v"
  fi
}

COMPONENT_OK=()
COMPONENT_FAILED=()
COMPONENT_SKIPPED=()
DOCKER_AVAILABLE_SERVICES=()
DOCKER_FAILED_SERVICES=()


HPB_PULL_NATS="unknown"
HPB_PULL_SIGNALING="unknown"
HPB_START_NATS="unknown"
HPB_START_SIGNALING="unknown"
HPB_RUNTIME="unknown"
TLS_RUNTIME_MODE=""
TLS_RUNTIME_CERT=""
TLS_RUNTIME_HTTPS=""
TLS_RUNTIME_HSTS=""
TLS_RUNTIME_LE=""
TLS_RUNTIME_WATCHER=""
TLS_RUNTIME_VERIFY=""
TLS_RUNTIME_NOTE=""
DNS_CHECK_STATUS=""

mark_ok()   { COMPONENT_OK+=("$1");     ok "${2:-$1}"; }
mark_fail() { COMPONENT_FAILED+=("$1"); warn "${2:-$1}"; }
mark_skip() { COMPONENT_SKIPPED+=("$1"); substep "SKIPPED: ${2:-$1}"; }

demote_fail_to_ok() {
  local key="$1" msg="${2:-$1}"
  local i
  for i in "${!COMPONENT_FAILED[@]}"; do
    if [[ "${COMPONENT_FAILED[$i]}" == "$key" ]]; then
      unset 'COMPONENT_FAILED[i]'
    fi
  done
  if [[ ${#COMPONENT_FAILED[@]} -gt 0 ]]; then
    COMPONENT_FAILED=("${COMPONENT_FAILED[@]}")
  fi
  for i in "${!COMPONENT_OK[@]}"; do
    if [[ "${COMPONENT_OK[$i]}" == "$key" ]]; then
      return 0
    fi
  done
  mark_ok "$key" "$msg"
}

elapsed() {
  local duration=$((SECONDS - SCRIPT_START_TIME))
  printf "%dm %ds" "$((duration / 60))" "$((duration % 60))"
}

start_install_timing() {
  local path="$LOG_DIR/install-timing.tsv"
  if printf 'phase\tduration_seconds\telapsed_seconds\n' | write_runtime_file "$path" 0600; then
    INSTALL_TIMING_LOG="$path"
  else
    warn "Could not create the installation timing log."
  fi
}

finish_install_phase() {
  local label="$1" now="$SECONDS"
  if [[ -n "$INSTALL_TIMING_LOG" ]]; then
    if ! printf '%s\t%d\t%d\n' "$label" "$((now - INSTALL_PHASE_STARTED))" \
        "$((now - SCRIPT_START_TIME))" >> "$INSTALL_TIMING_LOG"; then
      warn "Could not write the installation timing log."
      INSTALL_TIMING_LOG=""
    fi
  fi
  INSTALL_PHASE_STARTED="$now"
}

wait_for_apt() {
  local until=$((SECONDS + 180))
  while fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; do
    (( SECONDS < until )) || die "Timed out waiting for dpkg. Finish the other APT operation and retry."
    sleep 2
  done
}

wait_or_die() {
  local desc="$2" logfile="${3:-installer.log}"
  local pid="${!1:-}"
  [[ -n "$pid" ]] || return 0
  if ! wait "$pid"; then
    die "${desc} failed. See ${LOG_DIR}/${logfile}"
  fi
  printf -v "$1" '%s' ""
}

wait_le_certificate() {
  if [[ -n "${LE_PID:-}" ]]; then
    if ! wait "${LE_PID}"; then
      die "Let's Encrypt / SSL finalization failed. See ${LOG_DIR}/certbot.log"
    fi
    LE_PID=""
  fi
  if [[ -f "${PROJECT_DIR}/.ssl_status" ]]; then
    SSL_STATUS="$(cat "${PROJECT_DIR}/.ssl_status")"
    rm -f "${PROJECT_DIR}/.ssl_status"
  fi
  if [[ "${SSL_STATUS:-}" == "Trusted TLS (Certbot)" ]]; then
    ok "Trusted certificate provisioned through Certbot."
  elif [[ "${SSL_STATUS:-}" == "Trusted TLS (Existing)" ]]; then
    ok "Existing trusted TLS certificate preserved."
  elif [[ -n "${SSL_STATUS:-}" ]]; then
    warn "Let's Encrypt not active yet; auto-retry watcher will keep trying."
  fi
}

image_from_compose() {
  docker compose -f "$1" config 2>/dev/null | awk -v svc="$2" '
    /^  [A-Za-z0-9._-]+:$/ {
      name = $1; sub(/:$/, "", name);
      in_svc = (name == svc);
      next;
    }
    in_svc && $1 == "image:" { print $2; exit }
  '
}

wait_until() {
  local attempts="$1" delay="$2"
  shift 2
  local i
  for ((i = 1; i <= attempts; i++)); do
    if "$@"; then
      return 0
    fi
    sleep "$delay"
  done
  return 1
}

# Readiness has no overall deadline during a fresh install. Stop when the
# supervisor reports that the process is no longer starting or running.
wait_for_full_service() {
  local may_start="$1" target="$2" ready="$3" started="$SECONDS" next_log=30
  shift 3
  until "$ready" "$@"; do
    "$may_start" "$target" || return 1
    if (( SECONDS - started >= next_log )); then
      substep "Still waiting for $target ($((SECONDS - started))s)." >&2
      next_log=$((SECONDS - started + 30))
    fi
    sleep 1
  done
}

full_systemd_service_may_start() {
  local state
  state=$(systemctl show -p ActiveState --value -- "$1") || return 1
  case "$state" in active|activating|reloading) return 0 ;; *) return 1 ;; esac
}

full_container_may_start() {
  local state
  state=$(timeout 5s docker inspect --format '{{.State.Status}}' "$1" 2>/dev/null) || return 1
  case "$state" in created|running|restarting) return 0 ;; *) return 1 ;; esac
}

full_web_stack_may_start() {
  full_systemd_service_may_start "$1" && full_systemd_service_may_start "php${PHP_VER}-fpm"
}

full_nextcloud_http_ready() {
  full_read_http_status "$NC_DOMAIN" "$SSL_CERT_DIR/fallback.crt" 12 | full_status_is_ready
}

nc_font_magic() {
  local f="$1" sig=""
  [[ -s "$f" ]] || return 1
  sig=$(od -An -tx1 -N4 "$f" 2>/dev/null | tr -d ' \n')
  case "$sig" in
    00010000|4f54544f|74727565|774f4646) return 0 ;;
    *) return 1 ;;
  esac
}

source_env_keep() {
  local always_str="$1" optional_str="$2"
  local -A saved=()
  local n
  for n in $always_str $optional_str; do
    if [[ -n "${!n+x}" ]]; then
      saved[$n]="${!n}"
    fi
  done
  set +u
  source "${PROJECT_DIR}/.env" 2>/dev/null || true
  set -u
  for n in $always_str; do
    if [[ -v saved[$n] ]]; then
      printf -v "$n" '%s' "${saved[$n]}"
    fi
  done
  for n in $optional_str; do
    if [[ -v saved[$n] && -n "${saved[$n]}" ]]; then
      printf -v "$n" '%s' "${saved[$n]}"
    fi
  done
}

install_or_enable_app() {
  local app="$1" ok_msg="$2" fail_msg="$3"
  if nextcloud_run_app_sources install "$app" >> "${LOG_DIR}/app-install.log" 2>&1 \
    || $OCC app:enable "$app" >> "${LOG_DIR}/app-install.log" 2>&1; then
    mark_ok "app:${app}" "$ok_msg"
  else
    mark_fail "app:${app}" "$fail_msg"
  fi
}

on_exit() {
  local rc=$? pid
  for pid in ${TURN_PID:-} ${LE_PID:-} ${CRON_PID:-}; do
    kill "$pid" 2>/dev/null || true
  done
  stop_full_docker_jobs
  clean_full_core_preparation
  clean_full_office_font_job
  if [[ -n "${INSTALL_APT_WORK:-}" ]]; then rm -rf -- "$INSTALL_APT_WORK"; fi
  if $CODE_PERMISSIONS_OPEN && [[ -d "$NCWWW_DIR" ]]; then set_webroot_permissions lock || true; fi
  if (( rc != 0 && rc != 3 )); then
    err "Installation failed (exit $rc). See $LOG_DIR."
  fi
}


set_env_kv() {
  local key="$1" value="$2" file="$PROJECT_DIR/.env"
  protected_install_record "$file" || return 1
  FULL_RECORD_VALUE="$value" awk -v key="$key" '
    index($0, key "=") == 1 {
      if (!found) print key "=" ENVIRON["FULL_RECORD_VALUE"]
      found=1
      next
    }
    { print }
    END { if (!found) print key "=" ENVIRON["FULL_RECORD_VALUE"] }
  ' "$file" | write_runtime_file "$file" 0600
}

service_is_active() { systemctl is-active --quiet "$1" 2>/dev/null; }

port_is_listening() { ss -tlnH 2>/dev/null | grep -qE ":${1}([^0-9]|$)"; }

journal_has_line() {
  journalctl -u "$1" --since "$2" --no-pager 2>/dev/null | grep -qF "$3"
}

# Shared primitives used by the installer and its root-run maintenance tools.

# The privileged parent keeps the maintenance lock while the child runs.
nextcloud_without_locks() {
  "$@" 7>&- 8>&- 9>&-
}

is_valid_ipv4() {
  local ip="$1" octet
  local IFS='.'
  local -a octets
  [[ "$ip" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
  read -ra octets <<< "$ip"
  for octet in "${octets[@]}"; do
    (( 10#$octet <= 255 )) || return 1
  done
}

nextcloud_public_ipv4() {
  local ip="$1" a b rest
  is_valid_ipv4 "$ip" || return 1
  IFS=. read -r a b rest <<< "$ip"
  a=$((10#$a))
  b=$((10#$b))
  (( a > 0 && a < 224 && a != 10 && a != 127 )) || return 1
  if (( (a == 100 && b >= 64 && b <= 127) ||
        (a == 169 && b == 254) || (a == 172 && b >= 16 && b <= 31) ||
        (a == 192 && b == 168) || (a == 198 && (b == 18 || b == 19)) )); then
    return 1
  fi
  case "$ip" in 192.0.2.*|198.51.100.*|203.0.113.*) return 1 ;; esac
}

nextcloud_local_public_ipv4() {
  local route device preferred addresses address first=""
  route=$(ip -4 route show default 2>/dev/null | awk '
    $1 == "default" && !found {
      for (i=1; i<NF; i++) {
        if ($i == "dev") device=$(i+1)
        if ($i == "src") source=$(i+1)
      }
      found=1
    }
    END { if (device != "") print device, source }
  ') || return 1
  read -r device preferred <<< "$route"
  [[ -n "$device" ]] || return 1
  addresses=$(ip -br -4 addr show dev "$device" scope global 2>/dev/null | awk '
    { for (i=3; i<=NF; i++) if ($i ~ /^[0-9.]+\/[0-9]+$/) { sub(/\/.*/, "", $i); print $i } }
  ') || return 1
  while IFS= read -r address; do
    nextcloud_public_ipv4 "$address" || continue
    if [[ "$address" == "$preferred" ]]; then printf '%s\n' "$address"; return 0; fi
    if [[ -z "$first" ]]; then first="$address"; fi
  done <<< "$addresses"
  [[ -n "$first" ]] || return 1
  printf '%s\n' "$first"
}

protected_install_record() {
  local record="$1"
  [[ -f "$record" && ! -L "$record" && "$(stat -c '%u:%a' -- "$record")" == 0:600 ]]
}

full_record_value() {
  local key="$1" record="$2"
  awk -v key="$key" 'index($0, key "=") == 1 { print substr($0, length(key)+2); exit }' "$record"
}

full_load_environment() {
  local record="$1"
  if ! protected_install_record "$record"; then
    printf '%s\n' 'Full requires a root-owned .env with mode 600.' >&2
    return 1
  fi
  # shellcheck source=/dev/null
  source "$record"
}

full_timestamp() {
  date '+%Y-%m-%d %H:%M:%S'
}

full_log() {
  local file="$1"
  shift
  printf '[%s] %s\n' "$(full_timestamp)" "$*" | tee -a "$file"
}

full_read_http_status() {
  local domain="$1" fallback_cert="$2" max_time="$3"
  shift 3
  local url="https://$domain/status.php" result
  local -a args=(--noproxy '*' --silent --show-error --fail --max-time "$max_time"
    --resolve "$domain:443:127.0.0.1" "$@")
  if result=$(curl "${args[@]}" "$url"); then
    printf '%s\n' "$result"
    return
  fi
  curl "${args[@]}" --cacert "$fallback_cert" "$url"
}

full_status_is_ready() {
  jq -e '.installed == true and .maintenance == false and .needsDbUpgrade == false' >/dev/null
}

# Change only the installer-managed apps root and preserve any custom roots.
full_set_apps_writable() {
  local writable="$1" path="$2/apps" current updated effective
  shift 2
  current=$("$@" config:system:get apps_paths --output=json --default-value=lite-default) || return 1
  updated=$(jq -ce --arg path "$path" --argjson writable "$writable" '
    if . == "lite-default" then
      [{path: $path, url: "/apps", writable: $writable}]
    elif (type == "array" or type == "object") and all(.[]; type == "object") then
      map_values(if .path == $path then .writable = $writable else . end)
    else error("Invalid apps_paths configuration") end
  ' <<< "$current") || return 1
  if jq -e --argjson updated "$updated" '. == $updated' <<< "$current" >/dev/null; then return 0; fi
  "$@" config:system:set apps_paths --type=json --value="$updated" >/dev/null || return 1
  # Detect managed paths overridden by another Nextcloud configuration file.
  effective=$("$@" config:system:get apps_paths --output=json) || return 1
  jq -e --argjson updated "$updated" '. == $updated' <<< "$effective" >/dev/null
}

full_verify_data_target() {
  local setting value
  for setting in dbtype dbhost dbname dbuser datadirectory; do
    value=$("$@" config:system:get "$setting") || return 1
    case "$setting:$value" in
      dbtype:pgsql|dbhost:127.0.0.1|dbhost:127.0.0.1:5432|"dbname:$NC_DB"|"dbuser:$NC_DB_USER"|"datadirectory:$NCDATA_DIR") ;;
      *) printf '%s\n' "$setting differs from the Full installation record." >&2; return 1 ;;
    esac
  done
}

full_borg_encryption_is_supported() {
  case "$1" in
    repokey|repokey-blake2|keyfile|keyfile-blake2) return 0 ;;
    *) return 1 ;;
  esac
}

# Callers supply service order and their own state so a failed stop still
# leaves enough information for the exit handler to resume the service.
full_pause_services() {
  local -n paused="$1"
  shift
  local service
  for service in "$@"; do
    if systemctl is-active --quiet "$service"; then
      # The caller reads this assignment through the nameref.
      # shellcheck disable=SC2034
      paused[$service]=true
      systemctl stop "$service" || return 1
    fi
  done
}

full_resume_services() {
  local -n pending="$1"
  shift
  local service
  for service in "$@"; do
    [[ ${pending[$service]:-false} == true ]] || continue
    if ! systemctl start "$service"; then
      printf '%s restart failed.\n' "$service" >&2
      return 1
    fi
    unset 'pending[$service]'
  done
}

full_occ_private() (
  set +x
  cd -- "$NCWWW_DIR" || return 1
  printf '%s\0' "$@" | nextcloud_without_locks env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin \
    runuser -u www-data -- "/usr/bin/php$PHP_VER" -d zend.exception_ignore_args=1 -r '
    $root = $argv[1];
    $payload = stream_get_contents(STDIN);
    if ($payload === false || !str_ends_with($payload, "\0")) {
        exit(2);
    }
    $argv = array_merge([$root . "/occ", "--no-interaction"], explode("\0", substr($payload, 0, -1)));
    $_SERVER["SCRIPT_FILENAME"] = $_SERVER["SCRIPT_NAME"] = $argv[0];
    $_SERVER["argv"] = $argv;
    $argc = $_SERVER["argc"] = count($argv);
    require $root . "/console.php";
  ' -- "$NCWWW_DIR"
)

full_alias_image() {
  case "$1" in
    elasticsearch) printf '%s\n' localhost/nextcloud-full/elasticsearch:latest ;;
    whiteboard) printf '%s\n' localhost/nextcloud-full/whiteboard:latest ;;
    *) return 1 ;;
  esac
}

full_apply_eurooffice_egress() {
  local rules="$1/eurooffice-egress.nft"
  [[ -f "$rules" && ! -L "$rules" && "$(stat -c '%u:%a' -- "$rules")" == 0:600 ]] || return 1
  nft -f "$rules"
}

full_elasticsearch_volume_name() {
  jq -er '
    . as $model |
    [$model.services.elasticsearch.volumes[]? | select(.target == "/usr/share/elasticsearch/data")] as $mounts |
    select(($mounts | length) == 1 and $mounts[0].type == "volume" and
      $mounts[0].source == "nc-elasticsearch-data" and $mounts[0].read_only != true) |
    $model.volumes["nc-elasticsearch-data"] |
    select((.driver // "local") == "local" and ((.driver_opts // {}) | length) == 0) |
    .name | select(test("^nextcloud-docker_nc-elasticsearch-data(-[a-f0-9]{12})?$"))
  '
}

full_elasticsearch_request() {
  [[ "${ELASTIC_PASSWORD:-}" =~ ^[A-Za-z0-9]+$ ]] || return 1
  printf 'user = "elastic:%s"\n' "$ELASTIC_PASSWORD" |
    curl --disable --config - --noproxy '*' --silent --show-error --fail \
      -H 'Content-Type: application/json' "$@"
}

full_elasticsearch_healthy() {
  full_elasticsearch_request --max-time 5 http://127.0.0.1:9200/_cluster/health |
    jq -e '.timed_out == false and (.status == "green" or .status == "yellow")' >/dev/null
}

full_valid_image_mirror() {
  [[ -z "$1" || "$1" =~ ^[a-z0-9][a-z0-9.-]*\.[a-z0-9]+(:[0-9]+)?(/[a-z0-9][a-z0-9._-]*)*$ ]]
}

full_pull_registry_image() {
  local service="$1" ref="$2" source mirror="${FULL_IMAGE_MIRROR:-}"
  local mirror_image="" custom_mirror="" configured_source="" parspack="" ecr=""
  local -a sources=("$ref")
  full_valid_image_mirror "$mirror" || return 1
  case "$service:$ref" in
    elasticsearch:*)
      [[ "$ref" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
      sources=("docker.io/library/elasticsearch:$ref" "docker.elastic.co/elasticsearch/elasticsearch:$ref")
      mirror_image="elasticsearch:$ref"
      custom_mirror="$mirror_image"
      parspack="docker.abrha.net/library/elasticsearch:$ref"
      ecr="public.ecr.aws/docker/library/elasticsearch:$ref" ;;
    nats:nats:latest|nats:docker.io/library/nats:latest)
      mirror_image=nats:latest
      custom_mirror="$mirror_image"
      parspack=docker.abrha.net/library/nats:latest
      ecr=public.ecr.aws/docker/library/nats:latest ;;
    signaling:ghcr.io/strukturag/nextcloud-spreed-signaling:latest|signaling:strukturag/nextcloud-spreed-signaling:latest|signaling:docker.io/strukturag/nextcloud-spreed-signaling:latest)
      sources=(docker.io/strukturag/nextcloud-spreed-signaling:latest
        ghcr.io/strukturag/nextcloud-spreed-signaling:latest quay.io/strukturag/nextcloud-spreed-signaling:latest)
      mirror_image=talk-signaling:latest
      parspack=docker.abrha.net/strukturag/nextcloud-spreed-signaling:latest ;;
    imaginary:ghcr.io/nextcloud-releases/aio-imaginary:latest) mirror_image=imaginary:latest ;;
    whiteboard:ghcr.io/nextcloud-releases/whiteboard:release) mirror_image=whiteboard:release ;;
    euro-office:ghcr.io/euro-office/documentserver:latest) mirror_image=euro-office:latest ;;
    harp:ghcr.io/nextcloud-releases/aio-harp:latest) mirror_image=harp:latest ;;
    nats:*|signaling:*|imaginary:*|whiteboard:*|euro-office:*|harp:*) ;;
    *) return 1 ;;
  esac
  if [[ -n "$custom_mirror" && -n "$mirror" ]]; then configured_source="$mirror/$custom_mirror"; fi
  if [[ "${NC_DOWNLOAD_COUNTRY:-ZZ}" == IR && -n "$mirror_image" ]]; then
    sources=("aene.5ere.ir/nextcloud/$mirror_image" "${sources[@]}" "$parspack" "$configured_source")
  else
    sources+=("$configured_source")
    if [[ -n "$mirror_image" ]]; then sources+=("aene.5ere.ir/nextcloud/$mirror_image"); fi
    sources+=("$parspack")
  fi
  sources+=("$ecr")

  for source in "${sources[@]}"; do
    [[ -n "$source" ]] || continue
    printf 'Pulling %s from %s\n' "$service" "$source" >&2
    if nextcloud_without_locks timeout --kill-after=10s 300s docker pull --quiet "$source" >&2; then
      printf '%s\n' "$source"
      return 0
    fi
  done
  return 1
}

full_pull_managed_image() {
  local source image_id
  source=$(full_pull_registry_image "$1" "$2") || return 1
  [[ "$source" != "$2" ]] || return 0
  image_id=$(docker image inspect --format '{{.Id}}' "$source") || return 1
  [[ "$image_id" =~ ^sha256:[a-f0-9]{64}$ ]] || return 1
  docker image tag "$image_id" "$2"
}

full_pull_alias_image() {
  local service="$1" source target image_id volumes
  target=$(full_alias_image "$service") || return 1
  case "$service" in
    elasticsearch)
      # Uninstall retains data volumes. Reuse the patched alias on reinstall.
      if docker image inspect "$target" >/dev/null 2>&1; then return 0; fi
      volumes=$(docker volume ls --format '{{.Name}}') || return 1
      if grep -Eq '^nextcloud-docker_nc-elasticsearch-data(-[a-f0-9]{12})?$' <<< "$volumes"; then
        printf '%s\n' 'Elasticsearch data exists but its local image is missing. Restore the matching image before starting it.' >&2
        return 1
      fi
      source=$(full_pull_registry_image elasticsearch 9.5.3) || return 1 ;;
    whiteboard)
      source=$(full_pull_registry_image whiteboard ghcr.io/nextcloud-releases/whiteboard:release) || return 1 ;;
  esac
  image_id=$(docker image inspect --format '{{.Id}}' "$source") || return 1
  [[ "$image_id" =~ ^sha256:[a-f0-9]{64}$ ]] || return 1
  docker image tag "$image_id" "$target"
}

full_nats_authenticated() (
  local token="$1" port="${2:-4222}" greeting reply
  [[ "$token" =~ ^[A-Za-z0-9]+$ && "$port" =~ ^[0-9]+$ ]] || return 1
  exec 2>/dev/null 7<>"/dev/tcp/127.0.0.1/$port" || return 1
  IFS= read -r -t 2 greeting <&7 || return 1
  [[ "$greeting" == 'INFO '* ]] || return 1
  jq -e '.auth_required == true' <<< "${greeting#INFO }" >/dev/null || return 1
  printf 'CONNECT {"auth_token":"%s","verbose":false,"pedantic":false}\r\nPING\r\n' "$token" >&7 ||
    return 1
  IFS= read -r -t 2 reply <&7 && [[ "$reply" == $'PONG\r' ]]
)

full_set_hpb_config_permissions() {
  local image="$1" conf="$2" gid
  local -a probe=(docker run --rm --pull never --network none --read-only --cap-drop ALL --entrypoint id "$image")

  # The official image starts as root, then execs signaling as spreedbackend.
  # Images that declare their own runtime user can use that user's group.
  gid=$("${probe[@]}" -g spreedbackend 2>/dev/null) ||
    gid=$("${probe[@]}" -g) || return 1
  [[ "$gid" =~ ^[0-9]+$ ]] || return 1
  chown -- "root:$gid" "$conf" && chmod 0640 -- "$conf"
}

# curl and jq are installed by preflight. Use the same HTTPS lookup on images
# that have Python but still need to bootstrap either tool from APT.
nextcloud_geo_record() {
  local url="$1" response=""
  if command -v curl >/dev/null; then
    response=$(nextcloud_without_locks curl --disable --ipv4 --noproxy '*' --proto '=https' \
      --fail --silent --connect-timeout 3 --max-time 6 --max-filesize 8192 "$url" 2>/dev/null) || return 1
    if command -v jq >/dev/null; then
      jq -ers 'if length == 1 and (.[0] | type) == "object" then .[0] |
        select(.ip | type == "string") | [.ip, (.country | strings // "")] | @tsv else empty end' <<< "$response"
      return
    fi
    url=""
  fi

  command -v python3 >/dev/null || return 1
  nextcloud_without_locks timeout 7s python3 -c '
import json, sys, urllib.request

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None

try:
    if sys.argv[1]:
        request = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
        with request.open(sys.argv[1], timeout=6) as result:
            response = result.read(8193)
    else:
        response = sys.stdin.buffer.read(8193)
    if len(response) > 8192:
        sys.exit(1)
    data = json.loads(response)
    ip = data["ip"]
    country = data.get("country")
    if not isinstance(ip, str) or any(c in ip for c in "\t\r\n"):
        sys.exit(1)
    if not isinstance(country, str) or any(c in country for c in "\t\r\n"):
        country = ""
    print(ip, country, sep="\t")
except (ValueError, KeyError, TypeError, OSError):
    sys.exit(1)
' "$url" <<< "$response" 2>/dev/null
}

nextcloud_detect_network() {
  local url record ip country timezone
  NC_DISCOVERED_IPV4=""
  NC_DOWNLOAD_COUNTRY=ZZ
  for url in https://ipinfo.io/json https://reg.5ere.ir/ip/self; do
    record=$(nextcloud_geo_record "$url" 2>/dev/null) || continue
    IFS=$'\t' read -r ip country <<< "$record"
    nextcloud_public_ipv4 "$ip" || continue
    if [[ -z "$NC_DISCOVERED_IPV4" ]]; then NC_DISCOVERED_IPV4="$ip"; fi
    if [[ "$country" =~ ^[A-Z]{2}$ ]]; then
      NC_DISCOVERED_IPV4="$ip"
      NC_DOWNLOAD_COUNTRY="$country"
      return 0
    fi
  done

  if [[ -z "$NC_DISCOVERED_IPV4" ]]; then
    NC_DISCOVERED_IPV4=$(nextcloud_local_public_ipv4) || NC_DISCOVERED_IPV4=""
  fi
  # The host time zone is a fallback hint, after the two public lookups.
  timezone=$(nextcloud_without_locks timeout 3s timedatectl show -p Timezone --value 2>/dev/null) || timezone=""
  if [[ "$timezone" == Asia/Tehran ]]; then NC_DOWNLOAD_COUNTRY=IR; fi
}

export_pinned_key() {
  local home="$1" fingerprint="$2" output="$3"
  local keys
  keys=$(gpg --no-options --homedir "$home" --batch --with-colons --fingerprint \
    --list-keys "$fingerprint") || return 1
  awk -F: -v expected="$fingerprint" '
    $1 == "pub" { primary=1; next }
    $1 == "fpr" && primary { if ($10 == expected) found=1; primary=0 }
    END { exit !found }
  ' <<< "$keys" || return 1
  gpg --no-options --homedir "$home" --batch --export "$fingerprint" > "$output" &&
    [[ -s "$output" ]]
}

ubuntu_apt_archive_pattern() {
  printf '%s\n' '(^|[[:space:]])(https?://(archive[.]ubuntu[.]com|security[.]ubuntu[.]com|ports[.]ubuntu[.]com)/|mirror[+]file:/+var/lib/apt/nextcloud-[^[:space:]]+/ubuntu-(archive|security)[.]mirrors([[:space:]]|/|$))'
}

prepare_installer_apt() {
  [[ -z "${INSTALL_APT_WORK:-}" ]] || return 0
  local transport=https
  if [[ ! -s /etc/ssl/certs/ca-certificates.crt ]]; then transport=http; fi
  INSTALL_APT_WORK=$(mktemp -d /var/lib/apt/nextcloud-bootstrap.XXXXXXXX) || return 1
  chmod 0755 "$INSTALL_APT_WORK" && mkdir "$INSTALL_APT_WORK/lists" "$INSTALL_APT_WORK/empty" &&
    mkdir -m 0700 "$INSTALL_APT_WORK/cache" &&
    write_ubuntu_apt_sources "$INSTALL_APT_WORK" "$transport" > "$INSTALL_APT_WORK/sources.list" || return 1
  INSTALL_APT_OPTIONS=(
    -o "Dir::Etc::sourcelist=$INSTALL_APT_WORK/sources.list"
    -o "Dir::Etc::sourceparts=$INSTALL_APT_WORK/empty"
    -o Dir::Etc::preferences=/dev/null
    -o "Dir::Etc::preferencesparts=$INSTALL_APT_WORK/empty"
    -o "Dir::State::lists=$INSTALL_APT_WORK/lists"
    -o "Dir::Cache::pkgcache=$INSTALL_APT_WORK/cache/pkgcache.bin"
    -o "Dir::Cache::srcpkgcache=$INSTALL_APT_WORK/cache/srcpkgcache.bin"
    -o APT::Default-Release=
    -o APT::Get::AllowUnauthenticated=false
    -o Acquire::AllowInsecureRepositories=false
    -o Acquire::AllowDowngradeToInsecureRepositories=false
    -o Acquire::Languages=none
  )
  wait_for_apt
  installer_apt_get -o APT::Update::Error-Mode=any update -qq || return 1
  # A minimal Ubuntu image may not have HTTPS trust roots yet. Bootstrap only
  # the CA package from the signed archive before switching all other downloads to HTTPS.
  if [[ "$transport" == http ]]; then
    installer_apt_get install -y -qq --no-remove ca-certificates &&
      write_ubuntu_apt_sources "$INSTALL_APT_WORK" > "$INSTALL_APT_WORK/sources.list" &&
      installer_apt_get -o APT::Update::Error-Mode=any update -qq || return 1
  fi
}

installer_apt_get() {
  apt-get "${INSTALL_APT_OPTIONS[@]}" -o Acquire::Retries=0 \
    -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15 "$@"
}

apt_archive_matching_versions() {
  local archive="$1" wanted="$2" package version offset
  shift 2
  [[ -n "$wanted" ]] || return 0
  local -a packages=()
  while IFS=$'\t' read -r package version; do
    packages+=("$package")
  done <<< "$wanted"

  # Bound the apt-cache argument list on hosts with many installed packages.
  (
    for ((offset=0; offset<${#packages[@]}; offset+=512)); do
      LC_ALL=C apt-cache "$@" madison "${packages[@]:offset:512}" || exit 1
    done
  ) | LC_ALL=C awk -F '|' -v archive="$archive" '
    FILENAME == ARGV[1] {
      split($0, pair, "	")
      wanted[++count] = pair[1] SUBSEP pair[2]
      rows[count] = $0
      next
    }
    $3 ~ archive {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", $1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2)
      verified[$1 SUBSEP $2] = 1
    }
    END {
      for (i = 1; i <= count; i++)
        if (wanted[i] in verified) print rows[i]
    }
  ' /dev/fd/3 - 3<<< "$wanted"
}

apt_archive_has_version() {
  local package="$1" version="$2" archive="$3" matches
  shift 3
  matches=$(apt_archive_matching_versions "$archive" "$package"$'\t'"$version" "$@") || return 1
  [[ -n "$matches" ]]
}

full_php_package_names() {
  local branch="$1" module
  printf '%s\n' php-common
  for module in fpm cli common opcache readline pgsql gd curl xml zip mbstring intl \
    bcmath gmp bz2 imagick redis apcu igbinary; do
    printf 'php%s-%s\n' "$branch" "$module"
  done
}

full_can_reuse_ubuntu_apt_index() {
  local generated="$1" cached="$INSTALL_APT_WORK" expected mirror release expiry now
  [[ "$INSTALL_APT_INDEX_READY" == true && -n "$cached" && -f "$cached/sources.list" ]] || return 1
  expected=$(<"$generated/sources.list")
  [[ "$(<"$cached/sources.list")" == "${expected//"$generated"/"$cached"}" ]] || return 1
  for mirror in "$generated/"*.mirrors; do
    [[ -f "$mirror" ]] || continue
    cmp -s -- "$mirror" "$cached/${mirror##*/}" || return 1
  done

  # Only reuse InRelease metadata fetched and authenticated by this install.
  # Ubuntu's base pocket can omit Valid-Until.
  local -a releases=("$cached/lists/"*_InRelease)
  [[ -f "${releases[0]:-}" ]] || return 1
  now=$(date +%s) || return 1
  for release in "${releases[@]}"; do
    expiry=$(awk '/^Valid-Until: / {sub(/^Valid-Until: /, ""); print; exit}
                  /^-----BEGIN PGP SIGNATURE-----$/ {exit}' "$release") || return 1
    if [[ -n "$expiry" ]]; then
      expiry=$(date -u -d "$expiry" +%s) || return 1
      (( expiry > now )) || return 1
    fi
  done
}

with_signed_ubuntu_apt() (
  local work index_work status reuse_index=false ubuntu_apt_reused_index
  if [[ "$1" == --reuse-index ]]; then
    reuse_index=true
    shift
  fi
  if [[ -z "${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}" ]]; then source /etc/os-release; fi
  export LC_ALL=C
  work=$(mktemp -d /var/lib/apt/nextcloud-apt-install.XXXXXXXX) || return 1
  trap 'rm -rf -- "$work"' EXIT
  chmod 0755 "$work" || return 1
  mkdir "$work/lists" "$work/empty" && mkdir -m 0700 "$work/cache" || return 1
  write_ubuntu_apt_sources "$work" > "$work/sources.list" || return 1

  local -a index_paths=("$work") ubuntu_apt_options=()
  if $reuse_index && full_can_reuse_ubuntu_apt_index "$work"; then
    index_paths=("$INSTALL_APT_WORK" "$work")
  fi

  for index_work in "${index_paths[@]}"; do
    ubuntu_apt_reused_index=false
    # Isolate the Ubuntu archive from the host's sources and pins.
    ubuntu_apt_options=(
      -o "Dir::Etc::sourcelist=$index_work/sources.list"
      -o "Dir::Etc::sourceparts=$index_work/empty"
      -o Dir::Etc::preferences=/dev/null
      -o "Dir::Etc::preferencesparts=$index_work/empty"
      -o "Dir::State::lists=$index_work/lists"
      -o "Dir::Cache::pkgcache=$index_work/cache/pkgcache.bin"
      -o "Dir::Cache::srcpkgcache=$index_work/cache/srcpkgcache.bin"
      -o APT::Default-Release=
      -o APT::Get::AllowUnauthenticated=false
      -o APT::Get::allow-downgrades=false
      -o Acquire::AllowInsecureRepositories=false
      -o Acquire::AllowDowngradeToInsecureRepositories=false
      -o Acquire::Languages=none
      -o Acquire::http::Timeout=15
      -o Acquire::https::Timeout=15
    )
    if [[ "$index_work" == "$work" ]]; then
      apt-get "${ubuntu_apt_options[@]}" -o Acquire::Retries=2 -o APT::Update::Error-Mode=any update -qq || return 1
      "$@"
      return
    fi

    ubuntu_apt_reused_index=true
    substep "Checking packages against the signed Ubuntu index from preflight."
    if "$@"; then return 0; else status=$?; fi
    # Callbacks request a fresh index only before changing installed packages.
    (( status == 2 )) || return "$status"
    substep "Refreshing the signed Ubuntu package index."
  done
)

# Use only Ubuntu-signed indices. ParsPack mirrors the amd64 Ubuntu archive.
write_ubuntu_apt_sources() {
  local work="$1" transport="${2:-https}" series="${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}" arch archive security mirror archive_options=""
  local keyring=/usr/share/keyrings/ubuntu-archive-keyring.gpg
  [[ "$transport" == https || "$transport" == http ]] || return 1
  [[ "$series" =~ ^[a-z][a-z0-9]*$ && -r "$keyring" ]] || return 1
  arch=$(dpkg --print-architecture) || return 1
  case "$arch" in
    amd64|i386) archive=$transport://archive.ubuntu.com/ubuntu; security=$transport://security.ubuntu.com/ubuntu ;;
    *) archive=$transport://ports.ubuntu.com/ubuntu-ports; security="$archive" ;;
  esac

  if [[ "${NC_DOWNLOAD_COUNTRY:-ZZ}" == IR && "$arch" == amd64 && "$series" =~ ^(noble|resolute)$ ]]; then
    mirror=$transport://repo.abrha.net/ubuntu
    printf '%s\tpriority:1\n%s\tpriority:2\n' "$mirror/" "$archive/" > "$work/ubuntu-archive.mirrors" &&
      printf '%s\tpriority:1\n%s\tpriority:2\n' "$security/" "$mirror/" > "$work/ubuntu-security.mirrors" &&
      chmod 0644 "$work/ubuntu-archive.mirrors" "$work/ubuntu-security.mirrors" ||
      return 1
    archive="mirror+file:$work/ubuntu-archive.mirrors"
    security="mirror+file:$work/ubuntu-security.mirrors"
    # ParsPack publishes the named package indices but not their By-Hash URLs.
    # APT still verifies the index digest against the signed InRelease.
    archive_options=" by-hash=no target-=DEP-11"
    # If an identical version appears in both pockets, APT prefers the first entry.
    printf 'deb [arch=%s signed-by=%s target-=DEP-11] %s %s-security main universe\n' "$arch" "$keyring" "$security" "$series"
  fi

  printf 'deb [arch=%s signed-by=%s%s] %s %s main universe\n' "$arch" "$keyring" "$archive_options" "$archive" "$series"
  printf 'deb [arch=%s signed-by=%s%s] %s %s-updates main universe\n' "$arch" "$keyring" "$archive_options" "$archive" "$series"
  if [[ "$security" != mirror+file:* ]]; then
    printf 'deb [arch=%s signed-by=%s] %s %s-security main universe\n' "$arch" "$keyring" "$security" "$series"
  fi
}

configure_parspack_host_dep11() {
  python3 - "${1:-/etc/apt}" <<'PYTHON'
"""Exclude the optional DEP-11 index from ParsPack entries in the host APT config."""

from itertools import groupby
import os
from pathlib import Path
import re
import stat
import sys
import tempfile


PARSPACK_URI = re.compile(r"https?://repo[.]abrha[.]net/ubuntu/?", re.I)
DEB_LINE = re.compile(r"^([ \t]*deb[ \t]+)(?:\[([^\]\n]*)\]([ \t]+))?(\S+)([ \t]+.*)$", re.M)


def remove_dep11_from_list(text):
    def update(match):
        prefix, options, spacing, uri, suffix = match.groups()
        if not PARSPACK_URI.fullmatch(uri):
            return match[0]
        options = options or ""
        option = re.search(r"(?<!\S)target-=([^\s]+)", options)
        if not option:
            options = (options + " target-=DEP-11").lstrip()
        elif "DEP-11" not in option[1].split(","):
            options = options[:option.end()] + ",DEP-11" + options[option.end():]
        return f"{prefix}[{options}]{spacing or ' '}{uri}{suffix}"

    return DEB_LINE.sub(update, text)


def field(paragraph, name):
    return re.search(rf"^{name}:[ \t]*([^\n]*(?:\n[ \t]+[^\n]*)*)", paragraph, re.M | re.I)


def remove_dep11_from_sources(text):
    def update(paragraph):
        uris = field(paragraph, "URIs")
        enabled = field(paragraph, "Enabled")
        types = field(paragraph, "Types")
        if not uris or not types or "deb" not in types[1].split():
            return paragraph
        if enabled and enabled[1].strip().lower() in {"no", "false", "0"}:
            return paragraph
        addresses = uris[1].split()
        if not any(map(PARSPACK_URI.fullmatch, addresses)):
            return paragraph
        groups = []
        for parspack, group in groupby(addresses, lambda uri: bool(PARSPACK_URI.fullmatch(uri))):
            selected = list(group)
            entry = paragraph
            if selected != addresses:
                entry = paragraph[:uris.start()] + "URIs: " + " ".join(selected) + paragraph[uris.end():]
            if parspack:
                excluded = field(entry, "Targets-Remove")
                if not excluded:
                    entry += "\nTargets-Remove: DEP-11"
                elif "DEP-11" not in excluded[1].split():
                    entry = entry[:excluded.end()] + " DEP-11" + entry[excluded.end():]
            groups.append(entry)
        return "\n\n".join(groups)

    # Keep paragraph separators, including existing whitespace and the final newline.
    parts = re.split(r"(\n(?:[ \t]*\n)+|\n\Z)", text)
    parts[::2] = map(update, parts[::2])
    return "".join(parts)


def update_file(path):
    if path.is_symlink() or not path.is_file():
        return
    with path.open(encoding="utf-8", errors="surrogateescape", newline="") as source:
        original = source.read()
        metadata = os.fstat(source.fileno())
    rewrite = remove_dep11_from_sources if path.suffix == ".sources" else remove_dep11_from_list
    revised = rewrite(original)
    if revised == original:
        return
    if metadata.st_uid != os.geteuid() or metadata.st_mode & 0o022:
        raise PermissionError(f"Refusing to edit untrusted APT source {path}")
    fd, temporary = tempfile.mkstemp(prefix=".nextcloud-apt-", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", errors="surrogateescape", newline="") as target:
            target.write(revised)
            if os.fstat(target.fileno()).st_gid != metadata.st_gid:
                os.fchown(target.fileno(), -1, metadata.st_gid)
            os.fchmod(target.fileno(), stat.S_IMODE(metadata.st_mode))
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
    print(f"Disabled DEP-11 for ParsPack in {path}")


def main(root):
    for path in (root / "sources.list", *sorted((root / "sources.list.d").glob("*"))):
        if re.fullmatch(r"[a-zA-Z0-9_.-]+[.](?:list|sources)", path.name):
            update_file(path)


if __name__ == "__main__":
    main(Path(sys.argv[1]))
PYTHON
}

prepare_network_apt() {
  local had_geo_tools=false initial_country
  if [[ -s /etc/ssl/certs/ca-certificates.crt ]] && command -v curl >/dev/null && command -v jq >/dev/null; then
    had_geo_tools=true
  fi
  nextcloud_detect_network
  initial_country="$NC_DOWNLOAD_COUNTRY"
  prepare_installer_apt || die "Could not refresh signed Ubuntu packages."
  ensure_network_tools || die "Could not install network tools from the signed Ubuntu archive."

  if ! "$had_geo_tools"; then
    # Minimal images can bootstrap with the local hint before the full IP lookup is available.
    nextcloud_detect_network
    if [[ "$initial_country" != "$NC_DOWNLOAD_COUNTRY" &&
          ( "$initial_country" == IR || "$NC_DOWNLOAD_COUNTRY" == IR ) ]]; then
      write_ubuntu_apt_sources "$INSTALL_APT_WORK" > "$INSTALL_APT_WORK/sources.list" &&
        installer_apt_get -o APT::Update::Error-Mode=any update -qq ||
        die "Could not refresh signed Ubuntu packages with the detected location."
    fi
  fi
}

# Download Nextcloud releases and their verification files.

fetch_nextcloud_file() {
  local url="$1" destination="$2" deadline="$3" size="$4"
  shift 4
  curl --disable --noproxy '*' --proto '=https' --proto-redir '=https' \
    --fail --silent --show-error --location --connect-timeout 10 \
    --max-time "$deadline" --max-filesize "$size" "$@" --output "$destination" "$url"
}

nextcloud_matches_sha256() {
  local archive="$1" sums="$2" name="$3" expected actual
  expected=$(awk -v name="$name" '
    { file=$2; sub(/^[*]/, "", file); sub(/^\.\//, "", file) }
    file == name && length($1) == 64 && $1 !~ /[^0-9a-fA-F]/ { print tolower($1) }
  ' "$sums" | sort -u) || return 1
  [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || return 1
  actual=$(sha256sum -- "$archive") || return 1
  [[ "${actual%% *}" == "$expected" ]]
}

nextcloud_github_version() {
  # /releases/latest can point to a freshly published patch on an older branch.
  local releases
  releases=$(curl --disable --noproxy '*' --proto '=https' --proto-redir '=https' \
    --fail --silent --show-error --location --connect-timeout 10 --max-time 30 \
    --max-filesize 8388608 'https://api.github.com/repos/nextcloud-releases/server/releases?per_page=30') ||
    return 1
  jq -er '
    [.[] | select(.draft == false and .prerelease == false) |
     .tag_name | select(test("^v[0-9]+\\.[0-9]+\\.[0-9]+$")) | ltrimstr("v")]
    | max_by(split(".") | map(tonumber)) // empty
  ' <<< "$releases"
}

nextcloud_mirror_version() {
  local index
  index=$(fetch_nextcloud_file 'https://aene.5ere.ir/files/nextcloud/index.json' - 15 65536) || return 1
  jq -er '.latest | strings | select(test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))' <<< "$index"
}

nextcloud_mirror_release_url() {
  local version="$1" extension="$2"
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  case "$extension" in tar.bz2|zip) ;; *) return 1 ;; esac
  printf 'https://aene.5ere.ir/files/nextcloud/%s/nextcloud-%s.%s\n' "$version" "$version" "$extension"
}

nextcloud_mirror_range() {
  local url="$1" work="$2" start="$3" end="$4" deadline="$5"
  local status range total expected_end
  local range_pattern='^bytes (0|[1-9][0-9]{0,9})-(0|[1-9][0-9]{0,9})/([1-9][0-9]{0,9})$'
  status=$(fetch_nextcloud_file "$url" "$work/chunk" "$deadline" "$((end - start + 1))" \
    --range "$start-$end" --dump-header "$work/headers" --write-out '%{http_code}' \
    --speed-time 45 --speed-limit 32768) || return 1
  [[ "$status" == 206 ]] || return 1
  range=$(awk 'tolower($1) == "content-range:" { sub(/\r$/, ""); value=$2 " " $3 }
               END { print value }' "$work/headers") || return 1
  [[ "$range" =~ $range_pattern ]] || return 1
  total="${BASH_REMATCH[3]}"
  expected_end=$((end < total ? end : total - 1))
  [[ "${BASH_REMATCH[1]}" == "$start" && "${BASH_REMATCH[2]}" == "$expected_end" ]] || return 1
  [[ "$(stat -c %s -- "$work/chunk")" == "$((expected_end - start + 1))" ]] || return 1
  printf '%s\n' "$total"
}

download_nextcloud_mirror_archive() (
  local url="$1" destination="$2" budget="$3" work total observed offset=0 end remaining deadline attempt
  local -r max_size=2147483648 chunk_size=33554432
  work=$(mktemp -d "${destination%/*}/.mirror-range.XXXXXXXX") || return 1
  trap 'rm -rf -- "$work"' EXIT

  deadline=$((SECONDS + budget))
  total=$(nextcloud_mirror_range "$url" "$work" 0 0 30) || return 1
  (( total <= max_size )) || return 1
  if [[ -e "$destination" || -L "$destination" ]]; then
    [[ -f "$destination" && ! -L "$destination" ]] || return 1
    offset=$(stat -c %s -- "$destination") || return 1
  fi
  if (( offset > total )); then return 1; fi
  while (( offset < total )); do
    end=$((offset + chunk_size - 1))
    if (( end >= total )); then end=$((total - 1)); fi
    for attempt in 1 2; do
      remaining=$((deadline - SECONDS))
      (( remaining > 0 )) || return 1
      if observed=$(nextcloud_mirror_range "$url" "$work" "$offset" "$end" "$remaining") &&
         [[ "$observed" == "$total" ]]; then
        break
      fi
    done
    [[ "$observed" == "$total" ]] || return 1
    cat -- "$work/chunk" >> "$destination" || return 1
    offset=$((end + 1))
  done
)

fetch_install_release() (
  local url="$1" partial="$2" archive="$3" metadata
  metadata=$(mktemp -d "$PROJECT_DIR/.release-metadata.XXXXXXXX") || return 1
  trap 'rm -rf -- "$metadata"' EXIT
  fetch_nextcloud_file "$url.sha256" "$metadata/sha256" 30 16384 &&
    fetch_nextcloud_file "$url.asc" "$metadata/asc" 30 16384 || return 1
  if [[ "$url" == https://aene.5ere.ir/files/nextcloud/* ]]; then
    download_nextcloud_mirror_archive "$url" "$partial" 600 || return 1
  else
    timeout --kill-after=5s 600s wget -c --tries=2 --timeout=20 --waitretry=3 \
      --progress=dot:mega -O "$partial" "$url" || return 1
  fi
  if ! nextcloud_matches_sha256 "$partial" "$metadata/sha256" "${url##*/}"; then
    rm -f -- "$partial"
    printf '%s\n' "Nextcloud archive from $url failed SHA-256 verification." >&2
    return 1
  fi
  if [[ "$partial" != "$archive" ]]; then mv -fT -- "$partial" "$archive" || return 1; fi
  # Publish the signature last so the deployment step never sees a partial bundle.
  mv -fT -- "$metadata/asc" "$archive.asc"
)

download_nextcloud_installer_archive() {
  local archive="$PROJECT_DIR/latest.tar.bz2" version url source
  local -a sources=(official mirror github)
  if [[ "${NC_DOWNLOAD_COUNTRY:-ZZ}" == IR ]]; then sources=(mirror official github); fi
  rm -f -- "$archive.asc" || return 1
  for source in "${sources[@]}"; do
    case "$source" in
      official)
        printf '%s\n' 'Trying the official Nextcloud download server.' >&2
        if fetch_install_release https://download.nextcloud.com/server/releases/latest.tar.bz2 "$archive" "$archive"; then return 0; fi ;;
      mirror)
        printf '%s\n' 'Trying the aene.5ere.ir mirror.' >&2
        if version=$(nextcloud_mirror_version) && url=$(nextcloud_mirror_release_url "$version" tar.bz2) &&
           fetch_install_release "$url" "$PROJECT_DIR/.mirror-nextcloud-$version.tar.bz2.part" "$archive"; then return 0; fi ;;
      github)
        printf '%s\n' 'Trying the official GitHub release.' >&2
        version=$(nextcloud_github_version) || return 1
        url="https://github.com/nextcloud-releases/server/releases/download/v$version/nextcloud-$version.tar.bz2"
        fetch_install_release "$url" "$PROJECT_DIR/.github-nextcloud-$version.tar.bz2.part" "$archive"
        return ;;
    esac
  done
  return 1
}

# Order only the artifact sources. Ubuntu APT source selection stays independent.
nextcloud_artifact_sources() {
  if [[ "${NC_DOWNLOAD_COUNTRY:-ZZ}" == IR ]]; then
    printf '%s\n' mirror official
  else
    printf '%s\n' official mirror
  fi
}

nextcloud_mirror_font() {
  local name="$1" destination="$2" index info url sha actual
  index=$(fetch_nextcloud_file 'https://aene.5ere.ir/files/nextcloud-fonts/index.json' - 15 65536) ||
    return 1
  info=$(jq -er --arg name "$name" '
    [ .[] | .files[$name] // empty ] |
    select(length == 1) | .[0] | [.url, .sha256] | @tsv
  ' <<< "$index") || return 1
  IFS=$'\t' read -r url sha <<< "$info"
  [[ "$url" =~ ^https://aene\.5ere\.ir/files/nextcloud-fonts/[a-z0-9._-]+/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ &&
     "${url##*/}" == "$name" && "$sha" =~ ^[a-f0-9]{64}$ ]] || return 1
  fetch_nextcloud_file "$url" "$destination" 100 67108864 || return 1
  actual=$(sha256sum -- "$destination") || return 1
  [[ "${actual%% *}" == "$sha" ]]
}

nextcloud_run_app_sources() {
  nextcloud_without_locks timeout --kill-after=15s 5m runuser -u www-data -- \
    "/usr/bin/php${PHP_VER}" -- "$NCWWW_DIR" "${NC_DOWNLOAD_COUNTRY:-ZZ}" "$@" < "$PROJECT_DIR/lib/app-sources.php"
}

verify_nextcloud_archive() (
  local archive="$1" signature="$2" work source
  # Published by Nextcloud: https://nextcloud.com/install/
  local -r fingerprint="28806A878AE423A28372792ED75899B9A724937A"
  work=$(mktemp -d "${PROJECT_DIR}/.verify-nextcloud.XXXXXXXX") || return 1
  trap 'rm -rf -- "$work"' EXIT

  for source in $(nextcloud_artifact_sources); do
    mkdir -m 0700 "$work/$source" "$work/verify-$source" || return 1
    if [[ "$source" == mirror ]]; then
      fetch_nextcloud_file https://aene.5ere.ir/files/nextcloud-keys/nextcloud.asc \
        "$work/nextcloud.asc" 20 65536 &&
        gpg --no-options --homedir "$work/$source" --batch --import "$work/nextcloud.asc" || continue
    else
      timeout --kill-after=5s 45s gpg --no-options --homedir "$work/$source" --batch \
        --keyserver hkps://keyserver.ubuntu.com --recv-keys "$fingerprint" || continue
    fi
    export_pinned_key "$work/$source" "$fingerprint" "$work/$source.gpg" &&
      gpg --no-options --homedir "$work/verify-$source" --batch --import "$work/$source.gpg" &&
      gpg --no-options --homedir "$work/verify-$source" --batch --status-fd 1 \
        --verify "$signature" "$archive" > "$work/status" || continue

    if awk -v expected="$fingerprint" '
      $1 != "[GNUPG:]" { next }
      $2 == "VALIDSIG" {
        if ($3 == expected || $12 == expected) valid=1
        else rejected=1
      }
      $2 ~ /^(BADSIG|ERRSIG|EXPSIG|EXPKEYSIG|REVKEYSIG|NO_PUBKEY)$/ { rejected=1 }
      END { exit !(valid && !rejected) }
    ' "$work/status"; then
      printf 'Nextcloud signature verified with key from %s.\n' "$source"
      return 0
    fi
  done
  return 1
)

# TLS policy shared by first-time setup, the certificate watcher and the renewal hook.
HSTS_DIRECTIVE='Header always set Strict-Transport-Security "max-age=15552000; includeSubDomains"'
ACME_ROOT="/var/lib/nextcloud-acme"
SSL_VHOST_CONF="/etc/apache2/sites-available/nextcloud-ssl.conf"

enable_hsts() {
  local conf="$1"
  [[ -f "$conf" ]] || { printf 'enable_hsts: missing %s\n' "$conf" >&2; return 1; }
  sed -i '/Strict-Transport-Security/d' "$conf"
  if grep -q 'Header always set X-Content-Type-Options' "$conf"; then
    sed -i "/Header always set X-Content-Type-Options/a\\        ${HSTS_DIRECTIVE}" "$conf"
  elif grep -q '<IfModule mod_headers.c>' "$conf"; then
    sed -i "/<IfModule mod_headers.c>/a\\        ${HSTS_DIRECTIVE}" "$conf"
  else
    printf 'enable_hsts: no mod_headers block in %s\n' "$conf" >&2
    return 1
  fi
  grep -q 'Strict-Transport-Security' "$conf"
}

served_cert_is_trusted() {
  local domain="$1" code
  code=$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' --max-time 15 \
    --resolve "${domain}:443:127.0.0.1" "https://${domain}/" 2>/dev/null) || return 1
  [[ -n "$code" && "$code" != "000" ]]
}

full_notify_push_web_ready() {
  local domain="$1" code
  # This is the PHP callback the push daemon uses when reporting its version.
  code=$(curl --noproxy '*' --silent --show-error --fail --max-time 10 \
    --resolve "${domain}:443:127.0.0.1" --output /dev/null --write-out '%{http_code}' \
    "https://${domain}/index.php/apps/notify_push/test/version") || return 1
  [[ "$code" == 200 ]]
}

copy_coturn_certificate() {
  local cert="$1" key="$2"
  install -D -m 640 -g turnserver "$cert" /etc/coturn/fullchain.pem &&
    install -D -m 640 -g turnserver "$key" /etc/coturn/privkey.pem
}

configure_coturn_certificate() {
  copy_coturn_certificate "$@" || return 1
  if ! grep -q '^cert=' /etc/turnserver.conf; then
    printf '%s\n' cert=/etc/coturn/fullchain.pem pkey=/etc/coturn/privkey.pem >> /etc/turnserver.conf
  fi
}

issue_webroot_certificate() {
  local domain="$1" email="$2" webroot="$3"
  local -a flags=(certonly --webroot -w "$webroot" -d "$domain" --cert-name "$domain"
    --agree-tos --non-interactive --keep-until-expiring)
  if [[ -n "$email" ]]; then
    flags+=(-m "$email")
  else
    flags+=(--register-unsafely-without-email)
  fi
  certbot "${flags[@]}"
}

# Return 1 if the candidate was rejected and the old vhost is live again.
# Return 2 if provisioning or rollback could not be completed.
activate_vhost_certificate() {
  local conf="$1" domain="$2" cert="$3" key="$4" previous
  previous=$(mktemp "${conf%/*}/nextcloud-vhost.XXXXXXXX") || return 2
  if ! cp -p -- "$conf" "$previous"; then
    rm -f -- "$previous"
    return 2
  fi

  if sed -i "s|SSLCertificateFile .*|SSLCertificateFile $cert|" "$conf" &&
     sed -i "s|SSLCertificateKeyFile .*|SSLCertificateKeyFile $key|" "$conf" &&
     apache2ctl configtest && systemctl reload apache2 && served_cert_is_trusted "$domain"; then
    rm -f -- "$previous" || return 2
    return 0
  fi

  mv -T -- "$previous" "$conf" && systemctl reload apache2 || return 2
  return 1
}

# Talk expects STUN addresses as strings, unlike its structured TURN entries.
full_configure_talk_stun() {
  local mode="$1" address="$NC_DOMAIN:3478" current updated
  local -a occ=(nextcloud_without_locks runuser -u www-data -- "/usr/bin/php${PHP_VER}" "$NCWWW_DIR/occ")
  current=$("${occ[@]}" config:app:get spreed stun_servers --default-value=null) || return 1
  if [[ "$current" == null ]]; then
    [[ "$mode" == fresh ]] || return 0
    updated=$(jq -cn --arg address "$address" '[$address]') || return 1
  else
    updated=$(jq -ce --arg address "$address" '
      if type != "array" then error("Invalid Talk STUN list") else
        map(if . == {schemes: "stun", server: $address} then $address else . end)
      end
    ' <<< "$current") || return 1
    if jq -e --argjson updated "$updated" '. == $updated' <<< "$current" >/dev/null; then
      return 0
    fi
  fi
  "${occ[@]}" config:app:set spreed stun_servers --type=array --value="$updated" --no-interaction
}

# Reconcile the Full-owned HPB endpoint using authenticated HTTPS and Talk's
# required protocol features. Keep the package eligible for signed APT updates.
full_hpb_is_compatible() {
  local domain="$1" response body feature features
  response=$(curl --noproxy '*' --silent --fail --max-time 8 --include     --resolve "$domain:443:127.0.0.1"     "https://$domain/standalone-signaling/api/v1/welcome") || return 1
  body=$(printf '%s\n' "$response" | sed '1,/^\r$/d')
  jq -e '.version | strings | length > 0' <<< "$body" >/dev/null || return 1
  features=$(awk 'tolower($1) == "x-spreed-signaling-features:" {
    sub(/^[^:]+:/, ""); gsub(/[[:space:]]/, ""); print
  }' <<< "$response")
  for feature in audio-video-permissions federation incall-all hello-v2 switchto; do
    [[ ",$features," == *",$feature,"* ]] || return 1
  done
}

full_sync_talk_hpb() (
  local endpoint="wss://$NC_DOMAIN/standalone-signaling" state managed custom verified log
  local -a talk_occ=(nextcloud_without_locks runuser -u www-data -- "/usr/bin/php${PHP_VER}" "$NCWWW_DIR/occ")
  [[ -n "${SIGNALING_SECRET:-}" ]] || return 0
  log="${LOG_DIR:-/var/log/nextcloud}/hpb.log"
  state=$("${talk_occ[@]}" config:app:get spreed signaling_servers --default-value='{}' 2>>"$log") || return 1
  jq -e 'type == "object" and ((.servers // []) | type == "array")' <<< "$state" >/dev/null || return 1

  # Talk shares one secret across all endpoints. Never replace a manual secret.
  if FULL_SIGNALING_SECRET="$SIGNALING_SECRET" jq -e '
    ((.servers // [] | length) > 0 and .secret != env.FULL_SIGNALING_SECRET)
  ' <<< "$state" >/dev/null; then
    return 0
  fi
  managed=$(jq --arg url "$endpoint" '[.servers[]? | select(.server == $url)] | length' <<< "$state") || return 1
  custom=$(jq --arg url "$endpoint" '[.servers[]? | select(.server != $url)] | length' <<< "$state") || return 1
  verified=$(jq -r '.servers[0].verify // false' <<< "$state") || return 1

  if ! full_hpb_is_compatible "$NC_DOMAIN"; then
    if (( managed > 0 )); then
      "${talk_occ[@]}" talk:signaling:delete "$endpoint" >> "$log" 2>&1 || return 1
      full_log "$log" "Removed the unavailable or incompatible Full HPB endpoint."
    fi
    set_env_kv HPB_OK false
    return 0
  fi
  if (( custom > 0 )); then
    # Registration can change the shared secret and affect other endpoints.
    return 0
  fi
  if (( managed == 1 )) && [[ "$verified" == true ]]; then
    set_env_kv HPB_OK true
    return 0
  fi
  if (( managed > 0 )); then
    "${talk_occ[@]}" talk:signaling:delete "$endpoint" >> "$log" 2>&1 || return 1
  fi
  set_env_kv HPB_OK false || return 1
  full_occ_private talk:signaling:add --verify "$endpoint" "$SIGNALING_SECRET" >> "$log" 2>&1 || return 1
  set_env_kv HPB_OK true
)

usage() {
  cat << 'EOF'
Nextcloud Full Production Installer (non-interactive, one-shot)

Usage:
  sudo bash nextcloud-full-noninteractive.sh [options]

Options:
  -d, --domain <fqdn>       Fully qualified domain name
                            (automatic domain when omitted)
  -e, --email <email>       Admin email for Let's Encrypt
  -u, --admin-user <user>   Admin username (auto-generated if omitted)
      --admin-pass-file <file>
                            Read admin password from a root-owned mode 600 file
      --ip <address>        Override public IP (required when behind NAT
                            and external IP detection fails)
  -f, --force               Update an installed instance through the verified backup workflow
      --uninstall           Remove this Full instance and stop its Compose projects
      --purge-backups       With --uninstall, explicitly erase local Borg backups
  -y, --yes                 Non-interactive confirmation for --uninstall
  -h, --help                Show this help

Environment:
  NC_DOMAIN, NC_ADMIN_EMAIL, NC_ADMIN_USER, NC_ADMIN_PASS,
  SUBDOMAIN_PREFIX, SERVER_IP_OVERRIDE, HPB_IMAGE, NC_TALK_MCU_URL
  FULL_IMAGE_MIRROR   Optional registry prefix for elasticsearch and nats

Exit status:
  0  installed, all components OK
  1  installation failed
  3  installed, but some non-critical components failed
EOF
  exit 0
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -d|--domain)      [[ -n "${2:-}" && "$2" != -* ]] || die "Option $1 requires a domain.";      CLI_DOMAIN="$2"; shift 2 ;;
      -e|--email)       [[ -n "${2:-}" && "$2" != -* ]] || die "Option $1 requires an email.";      CLI_EMAIL="$2"; shift 2 ;;
      -u|--admin-user)  [[ -n "${2:-}" && "$2" != -* ]] || die "Option $1 requires a username.";    CLI_ADMIN_USER="$2"; shift 2 ;;
      --admin-pass-file) [[ -n "${2:-}" ]] || die "Option $1 requires a file."
                        protected_install_record "$2" || die "Password file must be root-owned with mode 600."
                        CLI_ADMIN_PASS=$(<"$2")
                        [[ -n "$CLI_ADMIN_PASS" ]] || die "Password file is empty."
                        shift 2 ;;
      -p|--admin-pass|--admin-pass=*) die "Use --admin-pass-file or NC_ADMIN_PASS for a custom password." ;;
      --ip)             [[ -n "${2:-}" && "$2" != -* ]] || die "Option $1 requires an IP.";         CLI_IP="$2"; shift 2 ;;
      -f|--force)       FORCE_DEPLOY=true; shift ;;
      --uninstall)      DO_UNINSTALL=true; shift ;;
      --purge-backups)  PURGE_BACKUPS=true; shift ;;
      -y|--yes)         ASSUME_YES=true; shift ;;
      -h|--help)        usage ;;
      *)                die "Unknown parameter: $1. Run --help." ;;
    esac
  done
}

# Host requirements shared by fresh Lite and Full installations.

check_host_requirements() {
  local edition="$1" ram disk path
  [[ $EUID -eq 0 ]] || die "Must run as root (sudo bash $0)."
  [[ -f /etc/os-release ]] || die "/etc/os-release missing."
  source /etc/os-release
  [[ "${ID:-}" == "ubuntu" ]] || die "Ubuntu required. Detected: ${ID:-unknown}"

  case "${VERSION_ID:-}:${VERSION_CODENAME:-}" in
    24.04:noble) PHP_VER=8.3 ;;
    26.04:resolute) PHP_VER=8.5 ;;
    *) die "Fresh $edition installations require Ubuntu 24.04 or 26.04 LTS with official PHP packages." ;;
  esac
  [[ "$(ps -p 1 -o comm=)" == systemd ]] || die "A running systemd is required."
  ram=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
  (( ram >= 750 * 1024 )) || die "$edition requires at least 750 MiB of RAM."

  # Installer staging uses the project and webroot filesystems.
  for path in /opt /var; do
    disk=$(df -Pk -- "$path" | awk 'NR==2 {print $4}')
    (( disk >= 2 * 1024 * 1024 )) || die "At least 2 GiB of free space is required on $path."
  done
  DETECTED_TZ=$(cat /etc/timezone 2>/dev/null || timedatectl show -p Timezone --value 2>/dev/null || echo "UTC")
}

check_fresh_host_conflicts() {
  local port package service
  for port in 80 443 3478 4222 5349 7867 8081 "$@"; do
    [[ -z "$(ss -H -lntu "sport = :$port")" ]] || die "Required port $port is already occupied."
  done
  for package in apache2 redis-server nats-server coturn postgresql-common; do
    if [[ "$(dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null || true)" == installed ]]; then
      die "Pre-existing $package installation detected. Use a dedicated Ubuntu host."
    fi
  done
  for service in apache2 redis-server nats-server coturn postgresql; do
    if service_is_active "$service"; then
      die "Existing $service is active. Use a dedicated Ubuntu host."
    fi
  done
}

ensure_network_tools() {
  local tool
  for tool in curl wget jq; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      wait_for_apt
      installer_apt_get install -y -qq ca-certificates curl wget jq
      return
    fi
  done
}

preflight_checks() {
  check_host_requirements Full
  if [[ ! -f "$PROJECT_DIR/.full-installing" && ! -f "$PROJECT_DIR/.full-uninstalled" ]]; then
    check_fresh_host_conflicts 9000 9200 3002 9980 8780 8782
    local directory
    for directory in "$DOCKER_DIR" "$HPB_DIR"; do
      [[ ! -e "$directory" && ! -L "$directory" ]] || die "Unmanaged Full Compose directory: $directory."
    done
  fi
  prepare_network_apt
  INSTALL_APT_INDEX_READY=true
}

is_private_ip() {
  local ip="$1"
  [[ "$ip" =~ ^10\. ]] && return 0
  [[ "$ip" =~ ^192\.168\. ]] && return 0
  [[ "$ip" =~ ^172\.(1[6-9]|2[0-9]|3[01])\. ]] && return 0
  [[ "$ip" =~ ^127\. ]] && return 0
  [[ "$ip" =~ ^169\.254\. ]] && return 0
  return 1
}

is_valid_domain() {
  local d="$1"
  [[ -n "$d" ]] || return 1
  [[ ${#d} -le 253 ]] || return 1
  [[ "$d" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]
}

get_local_interface_ip() {
  local ip=""

  local gw
  gw=$(ip -4 route show default 2>/dev/null | awk '/default/{print $3}' | head -1)
  if [[ -n "$gw" ]]; then
    ip=$(ip -4 route get "$gw" 2>/dev/null | awk '/src/{print $5}' | head -1)
    is_valid_ipv4 "$ip" && echo "$ip" && return 0
  fi

  local iface
  iface=$(ip -4 route show default 2>/dev/null | awk '/default/{print $5}' | head -1)
  if [[ -n "$iface" ]]; then
    ip=$(ip -4 addr show "$iface" 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | head -1)
    is_valid_ipv4 "$ip" && echo "$ip" && return 0
  fi

  ip=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -v '^127\.' | grep -E '^[0-9]+\.' | head -1)
  is_valid_ipv4 "$ip" && echo "$ip" && return 0

  return 1
}

detect_ssh_port() {
  local port=""

  if [[ -n "${SSH_CONNECTION:-}" ]]; then
    port=$(awk '{print $4}' <<< "${SSH_CONNECTION}" 2>/dev/null || true)
  fi

  if [[ -z "$port" || ! "$port" =~ ^[0-9]{1,5}$ ]]; then
    port=$(sshd -T 2>/dev/null | awk '/^port /{print $2; exit}' || true)
  fi

  if [[ -z "$port" || ! "$port" =~ ^[0-9]{1,5}$ ]]; then
    port=$(grep -hE '^[[:space:]]*Port[[:space:]]+[0-9]+' \
      /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null \
      | tail -n1 | awk '{print $2}' || true)
  fi

  if [[ ! "$port" =~ ^[0-9]{1,5}$ ]] || (( port < 1 || port > 65535 )); then
    port=22
  fi
  echo "$port"
}

detect_public_ip() {
  local override="${CLI_IP:-${SERVER_IP_OVERRIDE:-}}"
  if [[ -n "$override" ]]; then
    if is_valid_ipv4 "$override"; then
      printf '%s\n' "$override"
      return 0
    fi
    warn "Ignoring invalid --ip / SERVER_IP_OVERRIDE value: $override" >&2
  fi
  if [[ -n "${NC_DISCOVERED_IPV4:-}" ]]; then
    printf '%s\n' "$NC_DISCOVERED_IPV4"
    return 0
  fi
  die "No public IPv4 was detected. Use --ip <public-ip> if the server is behind NAT."
}

# -----------------------------------------------------------------------------
# Network + Domain (prompt when no domain given via flag/env)
# -----------------------------------------------------------------------------
PROMPTED_DOMAIN=""

prompt_for_domain() {
  local fallback="$1" input=""
  PROMPTED_DOMAIN=""
  while true; do
    printf "  ${C_CYAN}?${C_RESET} Domain for Nextcloud ${C_BOLD}(Enter = %s)${C_RESET}: " "$fallback"
    IFS= read -r input || input=""
    input="${input#"${input%%[![:space:]]*}"}"
    input="${input%"${input##*[![:space:]]}"}"
    if [[ -z "$input" ]]; then
      return 0
    fi
    if [[ "$input" == *.* ]] && is_valid_domain "$input"; then
      PROMPTED_DOMAIN="$input"
      return 0
    fi
    warn "Invalid domain: '${input}' - re-enter, or press Enter for the auto domain."
  done
}

resolve_network_and_domain() {
  info "Resolving network configuration..."

  if [[ -f "$PROJECT_DIR/.env" ]]; then
    local saved_ip saved_domain proposed_domain
    saved_ip=$(existing_install_value SERVER_IP)
    saved_domain=$(existing_install_value NC_DOMAIN)
    proposed_domain="${CLI_DOMAIN:-${NC_DOMAIN:-}}"
    [[ -z "$proposed_domain" || "$proposed_domain" == "$saved_domain" ]] || die "Changing the recorded domain requires migration."
    [[ -z "${CLI_IP:-${SERVER_IP_OVERRIDE:-}}" || "${CLI_IP:-${SERVER_IP_OVERRIDE:-}}" == "$saved_ip" ]] || die "Changing the recorded IP requires migration."
    SERVER_IP_OVERRIDE="$saved_ip"
    NC_DOMAIN="$saved_domain"
  fi
  SERVER_IP=$(detect_public_ip)
  [[ -n "$SERVER_IP" ]] || die "Unable to detect public IP."

  local ip_dashed fallback_domain
  ip_dashed=$(echo "${SERVER_IP}" | tr '.' '-')
  fallback_domain="${SUBDOMAIN_PREFIX}.${ip_dashed}.abrhaland.net"

  local domain_input="${CLI_DOMAIN:-${NC_DOMAIN:-}}"
  if [[ -n "$domain_input" ]]; then
    [[ "$domain_input" == *.* ]] && is_valid_domain "$domain_input" || die "Invalid domain: ${domain_input}"
    substep "Domain from flag/env: ${domain_input}"
  else
    if $FULL_INTERACTIVE && [[ -t 0 ]]; then
      prompt_for_domain "$fallback_domain"
      domain_input="$PROMPTED_DOMAIN"
    fi
    if [[ -z "$domain_input" ]]; then
      domain_input="$fallback_domain"
      substep "No domain entered. Auto-selected: ${fallback_domain}"
    else
      substep "Domain entered by user: ${domain_input}"
    fi
  fi

  NC_DOMAIN="$domain_input"
  NC_ADMIN_EMAIL="${CLI_EMAIL:-${NC_ADMIN_EMAIL:-}}"
  [[ -z "$NC_ADMIN_EMAIL" || "$NC_ADMIN_EMAIL" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+$ ]] \
    || die "Invalid email: ${NC_ADMIN_EMAIL}"

  ok "Host Public IP : ${SERVER_IP}"
  ok "Target Domain  : ${NC_DOMAIN}"

  check_domain_dns "${NC_DOMAIN}" "${SERVER_IP}"
  if ! awk -v host="$NC_DOMAIN" '$1 == "127.0.0.1" { for (i=2; i<=NF; i++) if ($i == host) found=1 } END { exit !found }' /etc/hosts; then
    printf '127.0.0.1 %s\n' "$NC_DOMAIN" >> /etc/hosts
  fi

  # F12: only after the domain is validated do we create the project tree.
  mkdir -p "${PROJECT_DIR}" "${BACKUP_DIR}" "${LOG_DIR}" "${SSL_CERT_DIR}" "${DOCKER_DIR}"
  chmod 750 "${PROJECT_DIR}" "${LOG_DIR}"
  chmod 700 "${DOCKER_DIR}"
}


check_domain_dns() {
  local domain="$1" ip="$2"
  local resolved=()

  # The systemd-resolved DNS stub can serve /etc/hosts entries, even with NSS bypassed.
  if command -v resolvectl >/dev/null && systemctl is-active --quiet systemd-resolved; then
    mapfile -t resolved < <(
      timeout 6 resolvectl --legend=no --protocol=dns --synthesize=no query --type=A "$domain" 2>/dev/null |
        awk '$2 == "IN" && $3 == "A" {print $4}' | sort -u
    )
  else
    mapfile -t resolved < <(
      timeout 6 getent -s dns ahostsv4 "$domain" 2>/dev/null | awk '{print $1}' | sort -u
    )
  fi

  if [[ ${#resolved[@]} -eq 0 || -z "${resolved[0]:-}" ]]; then
    warn "DNS: ${domain} returned no A record."
    warn "      Browsers cannot reach this server until one exists. Point it at ${ip}."
    DNS_CHECK_STATUS="no-record"
    return 0
  fi

  local hit=false r
  for r in "${resolved[@]}"; do
    [[ "$r" == "$ip" ]] && hit=true
  done

  if $hit; then
    ok "DNS: ${domain} -> ${ip} (matches this server)"
    DNS_CHECK_STATUS="match"
  else
    warn "DNS: ${domain} -> ${resolved[*]} but this server is ${ip}."
    warn "      Requests are going to another host, which serves ITS certificate."
    warn "      Browsers will report ERR_CERT_COMMON_NAME_INVALID and LE HTTP-01 will fail."
    warn "      Fix: set the A record for ${domain} to ${ip}, then re-run this script."
    DNS_CHECK_STATUS="mismatch"
  fi
  return 0
}

port_is_listening() { ss -tlnH 2>/dev/null | grep -qE ":${1}([^0-9]|$)"; }

setup_firewall() {
  local ssh_port rule
  ssh_port=$(detect_ssh_port)
  if ! command -v ufw >/dev/null 2>&1; then
    wait_for_apt
    installer_apt_get install -y -qq ufw || die "Could not install the firewall."
  fi

  # Allow the administrative connection before changing incoming policy.
  for rule in "${ssh_port}/tcp" 80/tcp 443/tcp 3478/tcp 3478/udp 5349/tcp 49152:65535/udp; do
    ufw allow "$rule" >> "${LOG_DIR}/firewall.log" 2>&1 ||
      die "Could not allow ${rule}. See ${LOG_DIR}/firewall.log."
  done
  # This combined rule was created by older Full installers. Separate rules
  # above keep required ports open. Independently managed rules are preserved.
  local added_rules
  added_rules=$(ufw show added 2>> "${LOG_DIR}/firewall.log") ||
    die "Could not read UFW rules."
  if grep -Fxq 'ufw allow 22,80,443,3478,5349/tcp' <<< "$added_rules"; then
    ufw --force delete allow "22,80,443,3478,5349/tcp" >> "${LOG_DIR}/firewall.log" 2>&1 ||
      die "Could not replace the old combined UFW rule."
  fi
  ufw default deny incoming >> "${LOG_DIR}/firewall.log" 2>&1 ||
    die "Could not set the incoming firewall policy."
  ufw --force enable >> "${LOG_DIR}/firewall.log" 2>&1 ||
    die "Could not enable UFW. See ${LOG_DIR}/firewall.log."
  LC_ALL=C ufw status | grep -x 'Status: active' >/dev/null ||
    die "UFW is not active. Installation stopped before starting services."
  ok "UFW active (SSH port ${ssh_port})."
}

prepare_system() {
  info "Optimizing system and installing base packages..."

  export DEBIAN_FRONTEND=noninteractive
  export NEEDRESTART_MODE=a

  cat > /etc/sysctl.d/99-nextcloud.conf <<'EOF'
fs.file-max = 2097152
fs.inotify.max_user_watches = 524288
net.core.somaxconn = 4096
vm.overcommit_memory = 1
vm.swappiness = 10
EOF
  sysctl --system >/dev/null 2>&1 || true

  if [[ ! -f /swapfile ]]; then
    substep "Creating 2G swapfile..."
    fallocate -l 2G /swapfile
    chmod 600 /swapfile
    mkswap /swapfile >/dev/null
    swapon /swapfile
    grep -q '/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  fi

  wait_for_apt
  installer_apt_get install -y -qq -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" \
    curl wget unzip bzip2 gnupg2 lsb-release ca-certificates \
    software-properties-common ufw openssl apt-transport-https \
    sudo cron git make jq dnsutils ffmpeg iproute2 rsync borgbackup \
    postgresql postgresql-contrib redis-server redis-tools certbot coturn python3

  if ! grep -qw hidepid /proc/mounts 2>/dev/null; then
    mount -o remount,hidepid=2 /proc 2>/dev/null || true
  fi
  if ! grep -qs hidepid /etc/fstab 2>/dev/null; then
    if grep -qsE '^proc[[:space:]]+/proc[[:space:]]+proc' /etc/fstab; then
      sed -i -E 's|^proc[[:space:]]+/proc[[:space:]]+proc[[:space:]]+.*|proc /proc proc defaults,hidepid=2 0 0|' /etc/fstab
    else
      printf '%s\n' 'proc /proc proc defaults,hidepid=2 0 0' >> /etc/fstab
    fi
  fi

  ok "Base packages installed."
}

install_php_from_archive() {
  local package version entry candidates verified installed
  local archive state="$PROJECT_DIR/.service-security-ubuntu"
  local -a packages=() requested=()
  local -A versions=()
  archive=$(ubuntu_apt_archive_pattern)
  while IFS= read -r package; do
    # PHP 8.5 includes OPcache in the runtime.
    [[ "$PHP_VER:$package" == 8.5:php8.5-opcache ]] && continue
    packages+=("$package")
  done < <(full_php_package_names "$PHP_VER")

  candidates=$(apt-cache "${ubuntu_apt_options[@]}" policy "${packages[@]}" | awk '
    /^[^[:space:]]+:$/ { package=$0; sub(/:$/, "", package) }
    package && $1 == "Candidate:" && NF == 2 && $2 != "(none)" {
      print package "\t" $2
    }
  ') || return 2
  verified=$(apt_archive_matching_versions "$archive" "$candidates" "${ubuntu_apt_options[@]}") || return 2
  if [[ -n "$verified" ]]; then
    while IFS=$'\t' read -r package version; do
      versions["$package"]="$version"
    done <<< "$verified"
  fi
  for package in "${packages[@]}"; do
    if [[ -z "${versions[$package]:-}" ]]; then
      warn "No verified Ubuntu candidate for $package."
      return 2
    fi
    requested+=("$package=${versions[$package]}")
  done

  wait_for_apt
  apt-get "${ubuntu_apt_options[@]}" install -y -qq --reinstall --no-remove \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "${requested[@]}" || return 1
  installed=$(dpkg-query -W -f='${Package}\t${Version}\n' "${packages[@]}") || return 1
  versions=()
  while IFS=$'\t' read -r package version; do
    [[ -n "$package" ]] || continue
    versions["$package"]="$version"
  done <<< "$installed"
  for entry in "${requested[@]}"; do
    package=${entry%%=*}
    [[ "${versions[$package]:-}" == "${entry#*=}" ]] || return 1
  done

  install -d -m 0700 "$state" || return 1
  for entry in "${requested[@]}"; do
    package=${entry%%=*}
    printf '%s\n' "${entry#*=}" | write_runtime_file "$state/$package" 0600 || return 1
  done
}

install_full_php_packages() {
  wait_for_apt
  with_signed_ubuntu_apt --reuse-index install_php_from_archive ||
    die "Could not install PHP ${PHP_VER} and its modules from the signed Ubuntu archive."
}

setup_php() {
  info "Configuring PHP ${PHP_VER}..."
  install_full_php_packages

  wait_for_apt
  local im_pkgs=(imagemagick)
  shopt -s nullglob
  im_pkgs+=(libmagickcore-*-extra)
  shopt -u nullglob
  if installer_apt_get install -y -qq "${im_pkgs[@]}" 2>/dev/null; then
    ok "ImageMagick installed."
  else
    mark_skip "imagemagick" "ImageMagick not installed - previews fall back to PHP"
  fi

  local fpm_ini="/etc/php/${PHP_VER}/fpm/php.ini"
  local cli_ini="/etc/php/${PHP_VER}/cli/php.ini"

  for ini in "$fpm_ini" "$cli_ini"; do
    [[ -f "$ini" ]] || continue
    sed -i 's/^memory_limit =.*/memory_limit = 1G/'              "$ini"
    sed -i 's/^upload_max_filesize =.*/upload_max_filesize = 16G/' "$ini"
    sed -i 's/^post_max_size =.*/post_max_size = 16G/'            "$ini"
    sed -i 's/^max_execution_time =.*/max_execution_time = 3600/'  "$ini"
    sed -i 's/^max_input_time =.*/max_input_time = 3600/'         "$ini"
    sed -i "s|^;date.timezone =.*|date.timezone = ${DETECTED_TZ}|" "$ini"
    sed -i 's/^output_buffering =.*/output_buffering = Off/'      "$ini"
  done

  if ! grep -q "opcache.interned_strings_buffer=32" "$fpm_ini"; then
    cat >> "$fpm_ini" <<'EOF'

; --- Nextcloud Production OPcache & JIT ---
opcache.enable=1
opcache.enable_cli=1
opcache.interned_strings_buffer=32
opcache.max_accelerated_files=10000
opcache.memory_consumption=256
opcache.save_comments=1
opcache.revalidate_freq=1
opcache.jit=tracing
opcache.jit_buffer_size=128M
EOF
  fi

  local apcu_ini="/etc/php/${PHP_VER}/mods-available/apcu.ini"
  if [[ -f "$apcu_ini" ]] && ! grep -q "apc.enable_cli=1" "$apcu_ini"; then
    cat >> "$apcu_ini" <<'EOF'
apc.enable_cli=1
apc.shm_size=128M
EOF
  fi

  local fpm_pool="/etc/php/${PHP_VER}/fpm/pool.d/www.conf"
  if [[ -f "$fpm_pool" ]]; then
    sed -i 's/^pm\.max_children\s*=.*/pm.max_children = 15/' "$fpm_pool"
    sed -i 's/^pm\.start_servers\s*=.*/pm.start_servers = 4/'  "$fpm_pool"
    sed -i 's/^pm\.min_spare_servers\s*=.*/pm.min_spare_servers = 3/' "$fpm_pool"
    sed -i 's/^pm\.max_spare_servers\s*=.*/pm.max_spare_servers = 6/' "$fpm_pool"
    grep -q '^pm.max_requests' "$fpm_pool" || sed -i '/^pm.max_spare_servers/a pm.max_requests = 500\nrequest_terminate_timeout = 120s' "$fpm_pool"
    grep -q '^request_terminate_timeout' "$fpm_pool" || echo 'request_terminate_timeout = 120s' >> "$fpm_pool"
  fi

  systemctl enable --now "php${PHP_VER}-fpm"
  systemctl restart "php${PHP_VER}-fpm"
  ok "PHP ${PHP_VER}-FPM ready."
}

setup_webserver() {
  info "Configuring Apache..."

  wait_for_apt
  installer_apt_get install -y -qq apache2

  a2dismod mpm_prefork "php${PHP_VER}" 2>/dev/null || true
  a2enmod mpm_event proxy proxy_fcgi proxy_http proxy_wstunnel \
          rewrite headers env dir mime ssl http2 setenvif expires deflate 2>/dev/null || true


  a2dissite 000-default default-ssl 2>/dev/null || true

  if [[ -f /etc/apache2/conf-available/security.conf ]]; then
    sed -i -E 's/^[[:space:]]*ServerTokens[[:space:]]+.*/ServerTokens Prod/' \
      /etc/apache2/conf-available/security.conf
    sed -i -E 's/^[[:space:]]*ServerSignature[[:space:]]+.*/ServerSignature Off/' \
      /etc/apache2/conf-available/security.conf
  fi

  # Bound the worker pool on lean hosts and containers.
  write_runtime_file /etc/apache2/conf-available/nextcloud-full-workers.conf 0644 <<'APACHE_WORKERS'
<IfModule mpm_event_module>
    StartServers 2
    ServerLimit 4
    ThreadsPerChild 25
    MaxRequestWorkers 100
    MinSpareThreads 25
    MaxSpareThreads 75
</IfModule>
<IfModule http2_module>
    H2MinWorkers 2
    H2MaxWorkers 8
</IfModule>
APACHE_WORKERS
  a2enconf nextcloud-full-workers >/dev/null
  systemctl enable --now apache2
  ok "Apache configured."
}

install_webroot_permissions_tool() {
  write_runtime_file "${PROJECT_DIR}/webroot-permissions.py" 0600 <<'PYTHON'
"""Change permissions using open file descriptors and never follow links."""
import os
import pwd
import stat
import sys

root = "/var/www/nextcloud"
mode = sys.argv[1]
if mode not in {"lock", "unlock"}:
    sys.exit("Expected lock or unlock.")
if os.path.realpath(root) != root:
    sys.exit("Nextcloud webroot must be a real directory.")
account = pwd.getpwnam("www-data")
directory_flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
file_flags = os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW


def change_permissions(fd, info, writable, config, push_binary=False):
    uid = account.pw_uid if writable else 0
    gid = account.pw_gid if writable else 0
    directory = stat.S_ISDIR(info.st_mode)
    new_mode = (0o750 if directory else 0o640) if config else (0o755 if directory else 0o644)
    if not directory and (push_binary or info.st_mode & stat.S_IXUSR):
        new_mode |= 0o100
        if not config:
            new_mode |= 0o011
    os.fchown(fd, uid, gid)
    os.fchmod(fd, new_mode)


root_fd = os.open(root, directory_flags)
try:
    for path, dirs, files, directory_fd in os.fwalk(".", dir_fd=root_fd, follow_symlinks=False):
        config = path == "./config" or path.startswith("./config/")
        writable = config or mode == "unlock"
        change_permissions(directory_fd, os.fstat(directory_fd), writable, config)
        for name in files:
            info = os.stat(name, dir_fd=directory_fd, follow_symlinks=False)
            if stat.S_ISLNK(info.st_mode):
                if path == "./config" and name == "config.php":
                    sys.exit("config.php must not be a link.")
                continue
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                sys.exit(f"Unsafe Nextcloud code file: {path}/{name}")
            fd = os.open(name, file_flags, dir_fd=directory_fd)
            try:
                current = os.fstat(fd)
                if not stat.S_ISREG(current.st_mode) or current.st_nlink != 1:
                    sys.exit(f"Unsafe Nextcloud code file: {path}/{name}")
                push_binary = name == "notify_push" and path in {
                    "./apps/notify_push/bin/x86_64", "./apps/notify_push/bin/aarch64"
                }
                change_permissions(fd, current, writable, config, push_binary)
            finally:
                os.close(fd)
    info = os.stat("config", dir_fd=root_fd, follow_symlinks=False)
    if not stat.S_ISDIR(info.st_mode):
        sys.exit("Nextcloud config must be a real directory.")
finally:
    os.close(root_fd)
PYTHON
}

set_webroot_permissions() {
  python3 "${PROJECT_DIR}/webroot-permissions.py" "$1"
}

seed_ubuntu_package_receipts() (
  local state="$PROJECT_DIR/.service-security-ubuntu" installed verified pkg version
  install -d -m 0700 "$state" || return 1
  installed=$(LC_ALL=C dpkg-query -W -f='${Package}\t${db:Status-Status}\t${Version}\n' |
    awk -F '\t' '$2 == "installed" && $1 ~ /^[a-z0-9][a-z0-9+.-]+$/ {print $1 "\t" $3}') ||
    return 1
  verified=$(apt_archive_matching_versions "$(ubuntu_apt_archive_pattern)" "$installed" "${INSTALL_APT_OPTIONS[@]}") ||
    return 1
  [[ -n "$verified" ]] || return 0
  umask 077
  while IFS=$'\t' read -r pkg version; do
    printf '%s\n' "$version" > "$state/$pkg" || return 1
  done <<< "$verified"
)

# PostgreSQL identity, initialization and Redis setup.

full_postgresql_ready() {
  nextcloud_without_locks timeout 8s runuser -u postgres -- psql -X -w \
    -h /var/run/postgresql -p 5432 -d postgres -c 'SELECT 1;' >/dev/null 2>&1
}

wait_for_postgres() {
  local start="$SECONDS"
  substep "Waiting for PostgreSQL to be ready..."
  wait_for_full_service full_systemd_service_may_start "$1" full_postgresql_ready ||
    die "PostgreSQL stopped before it became ready. Check: journalctl -u $1"
  ok "PostgreSQL is ready (took $((SECONDS - start))s)."
}

postgresql_password_verifier() (
  set +x
  printf '%s' "$NC_DB_PASS" | /usr/bin/python3 -c '
import base64
import hashlib
import hmac
import os
import sys

password = sys.stdin.buffer.read()
salt = os.urandom(16)
iterations = 4096
salted_password = hashlib.pbkdf2_hmac("sha256", password, salt, iterations)
client_key = hmac.digest(salted_password, b"Client Key", "sha256")
stored_key = hashlib.sha256(client_key).digest()
server_key = hmac.digest(salted_password, b"Server Key", "sha256")

def encode(value):
    return base64.b64encode(value).decode("ascii")

print("SCRAM-SHA-256" + "$" + f"{iterations}:{encode(salt)}" + "$"
      + f"{encode(stored_key)}:{encode(server_key)}")
'
)

configure_postgresql_identity() (
  set +x
  local verifier
  verifier=$(postgresql_password_verifier) || return 1
  # Treat the SCRAM verifier as sensitive and suppress logging for this session.
  "$@" -q <<EOF >/dev/null 2>&1 || return 1
SET log_statement = 'none';
SET log_min_error_statement = 'panic';
SET log_min_duration_statement = -1;
SET log_min_duration_sample = -1;
SET log_transaction_sample_rate = 0;
DO \$\$
BEGIN
   IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = '${NC_DB_USER}') THEN
      CREATE USER ${NC_DB_USER} WITH PASSWORD '${verifier}';
   ELSE
      ALTER USER ${NC_DB_USER} WITH PASSWORD '${verifier}';
   END IF;
END
\$\$;
EOF
  "$@" <<EOF 2>&1 | tee -a "${LOG_DIR}/installer.log"
SELECT 'CREATE DATABASE ${NC_DB} OWNER ${NC_DB_USER} TEMPLATE template0 ENCODING ''UTF8'''
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '${NC_DB}')\gexec
GRANT ALL PRIVILEGES ON DATABASE ${NC_DB} TO ${NC_DB_USER};
EOF
)

setup_database() {
  info "Configuring PostgreSQL..."

  systemctl enable postgresql
  systemctl start postgresql || true
  local pg_ver pg_cluster cluster_rows
  cluster_rows=$(pg_lsclusters -h)
  [[ $(awk 'NF {++n} END {print n+0}' <<< "$cluster_rows") == 1 ]] ||
    die "A fresh installation requires exactly one PostgreSQL cluster."
  pg_ver=$(pg_lsclusters -h 2>/dev/null | awk 'NR==1{print $1}')
  pg_cluster=$(pg_lsclusters -h 2>/dev/null | awk 'NR==1{print $2}')
  if [[ -n "$pg_ver" && -n "$pg_cluster" ]]; then
    pg_ctlcluster "$pg_ver" "$pg_cluster" start 2>/dev/null || true
  fi

  awk 'NF {exit !($3 == 5432)}' <<< "$cluster_rows" ||
    die "Full requires its local PostgreSQL cluster on port 5432."
  wait_for_postgres "postgresql@$pg_ver-$pg_cluster.service"

  if [[ -f "${PROJECT_DIR}/.env" ]]; then
    local _save_NC_DOMAIN="${NC_DOMAIN:-}"
    local _save_SERVER_IP="${SERVER_IP:-}"
    local _save_NC_ADMIN_EMAIL="${NC_ADMIN_EMAIL:-}"
    source "${PROJECT_DIR}/.env"
    if [[ -n "$_save_NC_DOMAIN" ]]; then NC_DOMAIN="$_save_NC_DOMAIN"; fi
    if [[ -n "$_save_SERVER_IP" ]]; then SERVER_IP="$_save_SERVER_IP"; fi
    if [[ -n "$_save_NC_ADMIN_EMAIL" ]]; then NC_ADMIN_EMAIL="$_save_NC_ADMIN_EMAIL"; fi
  fi

  NC_DB="${NC_DB:-nextcloud}"
  NC_DB_USER="${NC_DB_USER:-nextcloud_user}"
  NC_DB_PASS="${NC_DB_PASS:-$(openssl rand -hex 24)}"
  local db_record="$PROJECT_DIR/.db-created"
  if [[ -f "$db_record" ]]; then
    protected_install_record "$db_record" || die "Untrusted database installation record."
    NC_DB=$(existing_install_value NC_DB "$db_record")
    NC_DB_USER=$(existing_install_value NC_DB_USER "$db_record")
    NC_DB_PASS=$(existing_install_value NC_DB_PASS "$db_record")
  fi
  [[ "$NC_DB" =~ ^[a-z_][a-z0-9_]{0,62}$ && "$NC_DB_USER" =~ ^[a-z_][a-z0-9_]{0,62}$ &&
     "$NC_DB" != postgres && "$NC_DB" != template0 && "$NC_DB" != template1 &&
     "$NC_DB_USER" != postgres && "$NC_DB_PASS" =~ ^[A-Za-z0-9]+$ ]] ||
    die "Invalid or shared database identity in the installation record."

  if [[ ! -f "$db_record" ]]; then
    local collisions
    collisions=$(nextcloud_without_locks runuser -u postgres -- psql -X -w -h /var/run/postgresql -p 5432 -d postgres -Atqc       "SELECT 1 FROM pg_roles WHERE rolname = '${NC_DB_USER}' UNION SELECT 1 FROM pg_database WHERE datname = '${NC_DB}'")
    [[ -z "$collisions" ]] || die "The requested database or role already exists. Resolve the name conflict before retrying."
    (umask 077; printf '%s\n' "NC_DB=$NC_DB" "NC_DB_USER=$NC_DB_USER" "NC_DB_PASS=$NC_DB_PASS" > "$db_record")
  fi
  configure_postgresql_identity nextcloud_without_locks runuser -u postgres -- psql -X -w -h /var/run/postgresql \
    -p 5432 -d postgres -v ON_ERROR_STOP=1 ||
    die "PostgreSQL role or database setup failed. Check PostgreSQL connectivity and permissions."

  ok "PostgreSQL database '${NC_DB}' ready."
}

# -----------------------------------------------------------------------------
# Redis
# -----------------------------------------------------------------------------
full_redis_socket_ready() {
  timeout 4s redis-cli -s /run/redis/redis.sock ping 2>/dev/null | grep -Fxq PONG
}

setup_redis() {
  info "Configuring Redis..."

  local redis_conf="/etc/redis/redis.conf"
  [[ -f "$redis_conf" ]] || die "Redis configuration is missing after installing redis-server."
  local redis_limit=256mb
  if (( $(awk '/^MemTotal:/ {print $2}' /proc/meminfo) < 1536 * 1024 )); then redis_limit=96mb; fi
  sed -i "s/^# maxmemory <bytes>/maxmemory ${redis_limit}/"                "$redis_conf"
  sed -i 's/^# maxmemory-policy.*/maxmemory-policy noeviction/'  "$redis_conf"
  sed -i 's|^# unixsocket .*|unixsocket /run/redis/redis.sock|'  "$redis_conf"
  sed -i 's/^# unixsocketperm.*/unixsocketperm 770/'              "$redis_conf"

  systemctl enable redis-server
  systemctl restart redis-server
  usermod -aG redis www-data 2>/dev/null || true
  wait_for_full_service full_systemd_service_may_start redis-server full_redis_socket_ready ||
    die "Redis Unix socket is unavailable; refusing insecure TCP fallback."
  chown redis:redis /run/redis/redis.sock 2>/dev/null || true
  chmod 770 /run/redis/redis.sock 2>/dev/null || true

  sed -i 's/^port 6379/port 0/' "$redis_conf"
  systemctl restart redis-server
  wait_for_full_service full_systemd_service_may_start redis-server full_redis_socket_ready ||
    die "Redis Unix socket failed after disabling TCP."
  REDIS_HOST="/run/redis/redis.sock"
  REDIS_PORT=0
  systemctl restart "php${PHP_VER}-fpm"
  ok "Redis on Unix socket."
}

# Coturn installation and relay configuration.

setup_turn_server() {
  info "Configuring Coturn..."

  TURN_SECRET="${TURN_SECRET:-$(openssl rand -hex 32)}"

  local local_ip external_mapping="" relay_ip=0.0.0.0
  local_ip=$(get_local_interface_ip || true)
  if is_valid_ipv4 "$local_ip" && [[ "$local_ip" != "$SERVER_IP" ]]; then
    relay_ip="$local_ip"
    external_mapping="external-ip=${SERVER_IP}/${local_ip}"
  fi
  cat > /etc/turnserver.conf <<EOF
listening-port=3478
tls-listening-port=5349
listening-ip=0.0.0.0
relay-ip=${relay_ip}
${external_mapping}
min-port=49152
max-port=65535
fingerprint
lt-cred-mech
use-auth-secret
static-auth-secret=${TURN_SECRET}
realm=${NC_DOMAIN}
total-quota=100
denied-peer-ip=10.0.0.0-10.255.255.255
denied-peer-ip=192.168.0.0-192.168.255.255
denied-peer-ip=172.16.0.0-172.31.255.255
denied-peer-ip=0.0.0.0-0.255.255.255
denied-peer-ip=100.64.0.0-100.127.255.255
denied-peer-ip=127.0.0.0-127.255.255.255
denied-peer-ip=169.254.0.0-169.254.255.255
denied-peer-ip=::1
denied-peer-ip=fc00::-fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff
denied-peer-ip=fe80::-febf:ffff:ffff:ffff:ffff:ffff:ffff:ffff
no-multicast-peers
no-tcp-relay
no-cli
log-file=/var/log/turnserver.log
no-stdout-log
EOF

  if getent group turnserver >/dev/null 2>&1; then
    chgrp turnserver /etc/turnserver.conf
    chmod 640 /etc/turnserver.conf
  else
    chmod 600 /etc/turnserver.conf
  fi

  sed -i 's/^#TURNSERVER_ENABLED=1/TURNSERVER_ENABLED=1/' /etc/default/coturn 2>/dev/null || \
    echo "TURNSERVER_ENABLED=1" >> /etc/default/coturn

  systemctl enable --now coturn
  systemctl restart coturn 2>/dev/null || true
  if wait_for_full_service full_systemd_service_may_start coturn service_is_active coturn; then
    ok "Coturn active."
  else
    warn "Coturn is not active - check: journalctl -u coturn -n 20"
  fi
}

# Prepare a verified release privately while system packages and services install.
FULL_CORE_WORK=""
FULL_CORE_PID=""
FULL_CORE_TIMING=""

record_full_core_timing() {
  local phase="$1" started="$2" now="$SECONDS"
  if [[ -n "$FULL_CORE_TIMING" ]]; then
    printf '%s\t%d\t%d\n' "$phase" "$((now - started))" "$((now - SCRIPT_START_TIME))" \
      >> "$FULL_CORE_TIMING" || true
  fi
}

full_needs_codebase() {
  [[ ! -s "$NCWWW_DIR/config/config.php" && ! -e "$NCWWW_DIR/occ" ]]
}

prepare_full_core_archive() {
  local archive="$PROJECT_DIR/latest.tar.bz2" tree="$FULL_CORE_WORK/tree" started="$SECONDS"
  download_nextcloud_installer_archive ||
    die "Could not download and verify the SHA-256 of the Nextcloud release."
  [[ -f "$archive" && ! -L "$archive" && -s "$archive" &&
     -f "$archive.asc" && ! -L "$archive.asc" && -s "$archive.asc" ]] ||
    die "The verified Nextcloud download is incomplete."
  record_full_core_timing download-and-sha256 "$started"

  # Base packages provide GnuPG and bzip2. Start the download before they are ready.
  started="$SECONDS"
  while [[ ! -f "$FULL_CORE_WORK/tools-ready" ]]; do
    [[ -d "$FULL_CORE_WORK" ]] || return 1
    sleep 0.25
  done
  record_full_core_timing wait-base-tools "$started"

  started="$SECONDS"
  if ! verify_nextcloud_archive "$archive" "$archive.asc"; then
    rm -f -- "$archive" "$archive.sha256" "$archive.asc"
    die "Archive is not signed by the approved Nextcloud release key."
  fi
  record_full_core_timing signature "$started"

  started="$SECONDS"
  mkdir -m 0755 -- "$tree" && chown www-data:www-data -- "$tree" || return 1
  # The root-only parent stays private. The unprivileged tar process inherits
  # its working directory and reads the verified archive on standard input.
  (
    cd -- "$tree" &&
      nextcloud_without_locks runuser -u www-data -- tar -xjf - --strip-components=1
  ) < "$archive" || die "Could not extract the Nextcloud release."
  [[ -f "$tree/version.php" && ! -L "$tree/version.php" &&
     -f "$tree/occ" && ! -L "$tree/occ" &&
     -d "$tree/config" && ! -L "$tree/config" && ! -L "$tree/config/config.php" ]] ||
    die "Nextcloud archive has an unexpected layout."
  record_full_core_timing extraction "$started"
}

start_full_core_preparation() {
  local parent="${NCWWW_DIR%/*}" ownership
  local timing="$LOG_DIR/core-stage-timing.tsv"
  if printf 'phase\tduration_seconds\telapsed_seconds\n' | write_runtime_file "$timing" 0600; then
    FULL_CORE_TIMING="$timing"
  else
    warn "Could not create the Nextcloud preparation timing log."
  fi
  full_needs_codebase || return 0

  # Apache must be able to traverse a newly created /var/www under a strict caller umask.
  # shellcheck disable=SC2174
  mkdir -p -m 0755 -- "$parent" || die "Could not create the Nextcloud webroot parent."
  ownership=$(stat -Lc '%u:%a' -- "$parent") || die "Could not inspect the Nextcloud webroot parent."
  [[ "$(realpath -e -- "$parent")" == "$parent" && "$ownership" == 0:* ]] &&
    (( (8#${ownership#*:} & 8#022) == 0 )) ||
    die "Nextcloud webroot parent must be a root-owned directory without group or public write access."
  FULL_CORE_WORK=$(mktemp -d "$parent/.nextcloud-install.XXXXXXXX") ||
    die "Could not create the private Nextcloud preparation directory."
  substep "Preparing the signed Nextcloud archive in the background..."
  prepare_full_core_archive >> "$LOG_DIR/download.log" 2>&1 &
  FULL_CORE_PID=$!
}

allow_full_core_extraction() {
  if [[ -n "$FULL_CORE_WORK" ]]; then touch "$FULL_CORE_WORK/tools-ready"; fi
}

clean_full_core_preparation() {
  if [[ -n "$FULL_CORE_PID" ]]; then
    local running
    running=$(jobs -pr)
    if [[ $'\n'"$running"$'\n' == *$'\n'"$FULL_CORE_PID"$'\n'* ]]; then
      kill "$FULL_CORE_PID" 2>/dev/null || true
    fi
    wait "$FULL_CORE_PID" 2>/dev/null || true
    FULL_CORE_PID=""
  fi
  if [[ -n "$FULL_CORE_WORK" ]]; then
    rm -rf -- "$FULL_CORE_WORK"
    FULL_CORE_WORK=""
  fi
}

php_branch_matches_archive() (
  local php_binary="/usr/bin/php${PHP_VER}"
  cd -- "$1" || die "Could not enter the Nextcloud code directory."
  [[ ! -L occ && ! -L lib && ! -L lib/versioncheck.php ]] ||
    die "Unexpected symbolic link in the Nextcloud PHP compatibility check."
  nextcloud_without_locks runuser -u www-data -- "$php_binary" -l occ >/dev/null ||
    die "The Nextcloud archive cannot run on PHP ${PHP_VER}."
  if [[ -f lib/versioncheck.php ]]; then
    nextcloud_without_locks runuser -u www-data -- "$php_binary" lib/versioncheck.php >> "$LOG_DIR/deploy.log" 2>&1 ||
      die "Installed PHP is outside the supported range for this Nextcloud archive."
  fi
)

deploy_nextcloud_codebase() {
  local started
  info "Deploying Nextcloud codebase..."
  [[ ! -L "$NCWWW_DIR" && ! -L "$NCWWW_DIR/config" &&
     ! -L "$NCWWW_DIR/config/config.php" && ! -L "$NCDATA_DIR" ]] ||
    die "The code, config and data paths must not be symbolic links."

  if full_needs_codebase; then
    [[ -n "$FULL_CORE_PID" ]] || die "Nextcloud archive preparation was not started."
    started="$SECONDS"
    wait_or_die FULL_CORE_PID "Nextcloud archive preparation" download.log
    record_full_core_timing wait-prepared-core "$started"
    local tree="$FULL_CORE_WORK/tree"
    started="$SECONDS"
    php_branch_matches_archive "$tree" || return 1
    record_full_core_timing php-compatibility "$started"

    # Replace only a missing or empty webroot from this installation. The
    # prepared tree already lives on the webroot parent's filesystem.
    if [[ -d "$NCWWW_DIR/config" ]]; then
      rmdir -- "$NCWWW_DIR/config" || die "The existing Nextcloud config directory is not empty."
    fi
    if [[ -d "$NCWWW_DIR" ]]; then
      rmdir -- "$NCWWW_DIR" || die "The existing Nextcloud webroot is not empty."
    fi
    mv -T -- "$tree" "$NCWWW_DIR" || die "Could not publish the prepared Nextcloud webroot."
    rm -f -- "$PROJECT_DIR/latest.tar.bz2"{,.sha256,.asc}
    ok "Deployed to $NCWWW_DIR"
  else
    substep "Reusing code staged by an interrupted fresh installation."
    php_branch_matches_archive "$NCWWW_DIR" || return 1
  fi

  mkdir -p -- "$NCWWW_DIR/config" "$NCDATA_DIR"
  chown -hR www-data:www-data "$NCDATA_DIR"
  chmod 0750 "$NCDATA_DIR"
  set_webroot_permissions unlock
  clean_full_core_preparation
}

# Apache sites, the bootstrap gate and certificate provisioning.

certificate_pair_is_valid() {
  local cert="$1" key="$2" cert_pub key_pub
  [[ -r "$cert" && -r "$key" ]] || return 1
  openssl verify -purpose sslserver -verify_hostname "${NC_DOMAIN}" \
    -untrusted "$cert" "$cert" >/dev/null 2>&1 || return 1
  cert_pub=$(openssl x509 -in "$cert" -noout -pubkey 2>/dev/null) || return 1
  key_pub=$(openssl pkey -in "$key" -pubout 2>/dev/null) || return 1
  [[ -n "$cert_pub" && "$cert_pub" == "$key_pub" ]]
}

open_bootstrap_gate() {
  [[ -f "${BOOTSTRAP_GATE}" ]] || return 0
  mv -- "${BOOTSTRAP_GATE}" "${BOOTSTRAP_GATE}.closed"
  if ! apache2ctl configtest || ! systemctl reload apache2; then
    mv -- "${BOOTSTRAP_GATE}.closed" "${BOOTSTRAP_GATE}"
    systemctl reload apache2 || true
    die "Could not safely open public access. The bootstrap gate was restored."
  fi
  rm -f -- "${BOOTSTRAP_GATE}.closed" "${BOOTSTRAP_ADMIN}"
}

# -----------------------------------------------------------------------------
# SSL & vhosts
# -----------------------------------------------------------------------------
install_ssl_watcher() {
  write_runtime_file "${PROJECT_DIR}/ssl-auto-upgrade.sh" 0755 <<'EOF'
#!/bin/bash
set -eo pipefail
source /opt/nextcloud/lib/runtime.sh
full_load_environment /opt/nextcloud/.env
NCWWW_DIR="${NCWWW_DIR:-/var/www/nextcloud}"
source /opt/nextcloud/lib/tls.sh
source /opt/nextcloud/lib/office-ca.sh
source /opt/nextcloud/lib/talk.sh
PROJECT_DIR=/opt/nextcloud
exec 9<>/run/lock/nextcloud-maintenance/service.lock
flock -n 9 || exit 0
LOG_FILE="/var/log/nextcloud/ssl.log"
occ() { nextcloud_without_locks setpriv --reuid=www-data --regid=www-data --init-groups "/usr/bin/php${PHP_VER}" "${NCWWW_DIR}/occ" "$@"; }

# Existing Full installations may already route ACME to the webroot.
if ! grep -Fq "$ACME_ROOT" /etc/apache2/sites-available/nextcloud.conf; then
  ACME_ROOT="$NCWWW_DIR"
fi
if grep -q 'fallback\.crt' "$SSL_VHOST_CONF" 2>/dev/null; then
  echo "[$(full_timestamp)] Self-signed active. Trying LE for ${NC_DOMAIN}..." >> "$LOG_FILE"
  LE_FULL="/etc/letsencrypt/live/${NC_DOMAIN}/fullchain.pem"
  LE_KEY="/etc/letsencrypt/live/${NC_DOMAIN}/privkey.pem"
  existing=false
  for lineage in "/etc/letsencrypt/live/$NC_DOMAIN" /etc/letsencrypt/live/"$NC_DOMAIN"-[0-9]*; do
    if [[ -r "$lineage/fullchain.pem" && -r "$lineage/privkey.pem" ]] &&
       openssl verify -purpose sslserver -verify_hostname "$NC_DOMAIN"          -untrusted "$lineage/fullchain.pem" "$lineage/fullchain.pem" >> "$LOG_FILE" 2>&1; then
      LE_FULL="$lineage/fullchain.pem"
      LE_KEY="$lineage/privkey.pem"
      existing=true
      break
    fi
  done
  if { $existing || issue_webroot_certificate "$NC_DOMAIN" "$NC_ADMIN_EMAIL" "$ACME_ROOT" >> "$LOG_FILE" 2>&1; } &&
     openssl verify -purpose sslserver -verify_hostname "${NC_DOMAIN}" -untrusted "$LE_FULL" "$LE_FULL" >> "$LOG_FILE" 2>&1; then
    if activate_vhost_certificate "$SSL_VHOST_CONF" "$NC_DOMAIN" "$LE_FULL" "$LE_KEY"; then
      configure_coturn_certificate "$LE_FULL" "$LE_KEY"
      systemctl restart coturn 2>/dev/null || true
      full_log "$LOG_FILE" "Activated a trusted certificate."
    elif [[ $? == 1 ]]; then
      echo "[$(full_timestamp)] Candidate certificate failed validation; previous vhost restored." >> "$LOG_FILE"
    else
      echo "[$(full_timestamp)] Could not safely activate the certificate." >> "$LOG_FILE"
      exit 1
    fi
  fi
fi

# Euro-Office consumes the exact trust bundle served by Apache.
if sync_internal_ca_bundle && ${CA_BUNDLE_CHANGED:-false} &&
   [[ -f /opt/nextcloud-docker/docker-compose.yml ]] &&
   docker compose -f /opt/nextcloud-docker/docker-compose.yml ps --status running --services | grep -Fxq euro-office; then
  full_apply_eurooffice_egress /opt/nextcloud-docker >> "$LOG_FILE" 2>&1 &&
    docker compose -f /opt/nextcloud-docker/docker-compose.yml up -d --no-deps --force-recreate euro-office >> "$LOG_FILE" 2>&1 ||
    full_log "$LOG_FILE" "Euro-Office could not reload its trust bundle."
fi

# Leave registration pending until the served certificate passes validation.
# Still self-signed - retry on the next run.
if grep -q "fallback\.crt" "$SSL_VHOST_CONF" 2>/dev/null; then
  exit 0
fi

# Certbot's timer renews certificates and invokes the deploy hook.

# A failed local probe must not downgrade an existing certificate or HSTS.
if served_cert_is_trusted "$NC_DOMAIN" && ! grep -q 'Strict-Transport-Security' "$SSL_VHOST_CONF"; then
  if enable_hsts "$SSL_VHOST_CONF" >> "$LOG_FILE" 2>&1; then
    systemctl reload apache2
    echo "[$(full_timestamp)] Restored missing HSTS on the trusted vhost." >> "$LOG_FILE"
  fi
fi

if ! served_cert_is_trusted "$NC_DOMAIN"; then
  exit 0
fi

# A cold container can leave the connector's error flag set after it recovers.
if office_error=$(occ config:app:get eurooffice settings_error --default-value= 2>> "$LOG_FILE") &&
   [[ -n "$office_error" && "$(occ config:app:get eurooffice DocumentServerInternalUrl --default-value= 2>> "$LOG_FILE")" == http://127.0.0.1:9980/ ]] &&
   [[ "$(curl --noproxy '*' -fsS --max-time 5 http://127.0.0.1:9980/healthcheck 2>> "$LOG_FILE")" == true ]]; then
  if full_validate_eurooffice_templates "$NCWWW_DIR" "/usr/bin/php${PHP_VER}" >> "$LOG_FILE" 2>&1; then
    full_log "$LOG_FILE" "Euro-Office connection recovered; Office template categories refreshed."
  else
    full_log "$LOG_FILE" "Euro-Office still failed its connection check; will retry."
  fi
fi

full_sync_talk_hpb >> "$LOG_FILE" 2>&1 ||
  full_log "$LOG_FILE" "Talk HPB reconciliation failed; will retry."

# Check the PHP callback before registering an unavailable push backend.
if ! occ notify_push:self-test >> "$LOG_FILE" 2>&1; then
  if ! {
    full_notify_push_web_ready "$NC_DOMAIN" &&
    occ notify_push:setup "https://${NC_DOMAIN}/push" &&
    systemctl restart notify_push &&
    sleep 2 &&
    occ notify_push:self-test
  } >> "$LOG_FILE" 2>&1; then
    full_log "$LOG_FILE" "Notify Push setup or self-test failed; will retry."
    exit 0
  fi
fi
if grep -qx 'PUSH_OK=false' /opt/nextcloud/.env; then
  sed -i 's/^PUSH_OK=false$/PUSH_OK=true/' /opt/nextcloud/.env
  full_log "$LOG_FILE" "Notify Push setup verified."
fi
EOF
  # Avoid the minutes when Nextcloud launches background and maintenance jobs.
  configure_patch_job /etc/cron.d/certbot-nextcloud \
    '2-59/15 * * * * root /opt/nextcloud/ssl-auto-upgrade.sh' \
    '*/15 * * * * root /opt/nextcloud/ssl-auto-upgrade.sh' \
    '*/15 * * * * root flock -n /run/lock/nextcloud-maintenance/service.lock /opt/nextcloud/ssl-auto-upgrade.sh'
}

setup_ssl_and_vhosts() {
  info "Setting up vhosts and TLS..."

  local fallback_cert="${SSL_CERT_DIR}/fallback.crt"
  local fallback_key="${SSL_CERT_DIR}/fallback.key"

  if [[ -f "${fallback_cert}" ]] && ! openssl x509 -in "${fallback_cert}" -noout -text 2>/dev/null \
       | grep -q "DNS:${NC_DOMAIN}"; then
    substep "Existing fallback cert lacks SAN for ${NC_DOMAIN}; regenerating..."
    rm -f "${fallback_cert}" "${fallback_key}"
  fi
  if [[ ! -f "${fallback_cert}" || ! -f "${fallback_key}" ]]; then
    openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
      -keyout "${fallback_key}" -out "${fallback_cert}" \
      -subj "/CN=${NC_DOMAIN}/O=Nextcloud Fallback" \
      -addext "subjectAltName=DNS:${NC_DOMAIN},IP:${SERVER_IP}" 2>/dev/null
    chmod 600 "${fallback_key}"
    chmod 644 "${fallback_cert}"
  fi

  local active_cert="$fallback_cert" active_key="$fallback_key" active_hsts=""
  local previous_cert="" previous_key=""
  if [[ -f "${SSL_VHOST_CONF}" ]]; then
    previous_cert=$(awk '$1 == "SSLCertificateFile" {print $2; exit}' "${SSL_VHOST_CONF}")
    previous_key=$(awk '$1 == "SSLCertificateKeyFile" {print $2; exit}' "${SSL_VHOST_CONF}")
    previous_cert=${previous_cert#\"}; previous_cert=${previous_cert%\"}
    previous_key=${previous_key#\"}; previous_key=${previous_key%\"}
  fi
  if [[ "$previous_cert" =~ ^/[A-Za-z0-9_./-]+$ && "$previous_key" =~ ^/[A-Za-z0-9_./-]+$ ]] &&
     certificate_pair_is_valid "$previous_cert" "$previous_key"; then
    active_cert="$previous_cert"
    active_key="$previous_key"
  else
    local lineage
    for lineage in "/etc/letsencrypt/live/$NC_DOMAIN" /etc/letsencrypt/live/"$NC_DOMAIN"-[0-9]*; do
      if certificate_pair_is_valid "$lineage/fullchain.pem" "$lineage/privkey.pem"; then
        active_cert="$lineage/fullchain.pem"
        active_key="$lineage/privkey.pem"
        break
      fi
    done
  fi

  if [[ "$active_cert" != "$fallback_cert" ]]; then
    active_hsts="$HSTS_DIRECTIVE"
  fi

  install -d -m 0755 "${ACME_ROOT}" "${ACME_ROOT}/.well-known" "${ACME_ROOT}/.well-known/acme-challenge"
  cat > "${BOOTSTRAP_GATE}" <<'GATE'
<Location "/">
    Require all denied
</Location>
GATE

  cat > /etc/apache2/sites-available/nextcloud.conf <<EOF
<VirtualHost *:80>
    ServerName ${NC_DOMAIN}
    DocumentRoot ${NCWWW_DIR}
    # Block web requests to cron.php. The system cron invokes PHP directly.
    RewriteEngine On
    RewriteRule "^/?cron\.php(?:/|$)" "-" [F,END,NC]

    Alias /.well-known/acme-challenge/ "${ACME_ROOT}/.well-known/acme-challenge/"
    <Directory "${ACME_ROOT}/.well-known/acme-challenge/">
        Options None
        AllowOverride None
        Require all granted
    </Directory>

    RewriteEngine On
    RewriteCond %{REQUEST_URI} !^/\.well-known/acme-challenge/
    RewriteRule ^ https://%{SERVER_NAME}%{REQUEST_URI} [L,QSA,R=301]

    ErrorLog \${APACHE_LOG_DIR}/nextcloud_error.log
    CustomLog \${APACHE_LOG_DIR}/nextcloud_access.log combined
</VirtualHost>
EOF

  cat > /etc/apache2/sites-available/nextcloud-ssl.conf <<EOF
<VirtualHost *:443>
    ServerName ${NC_DOMAIN}
    DocumentRoot ${NCWWW_DIR}
    # Block web requests to cron.php. The system cron invokes PHP directly.
    RewriteEngine On
    RewriteRule "^/?cron\.php(?:/|$)" "-" [F,END,NC]

    Protocols h2 http/1.1
    LimitRequestBody 17179869184

    SSLEngine on
    SSLCertificateFile ${active_cert}
    SSLCertificateKeyFile ${active_key}
    IncludeOptional "${BOOTSTRAP_GATE}"

    <IfModule mod_headers.c>
        Header always set X-Content-Type-Options "nosniff"
        ${active_hsts}
        Header always set X-Frame-Options "SAMEORIGIN"
        Header always set X-Robots-Tag "noindex, nofollow"
        Header always set X-Permitted-Cross-Domain-Policies "none"
        Header always set Referrer-Policy "no-referrer"
    </IfModule>

    Redirect 301 /.well-known/carddav /remote.php/dav
    Redirect 301 /.well-known/caldav /remote.php/dav
    Redirect 301 /.well-known/webfinger /index.php/.well-known/webfinger
    Redirect 301 /.well-known/nodeinfo /index.php/.well-known/nodeinfo

    RedirectMatch 302 ^/index\.php/core/apps/recommended$ /apps/files/
    RedirectMatch 302 ^/core/apps/recommended$           /apps/files/

    ProxyPreserveHost On

    ProxyPass        /push/ws  ws://127.0.0.1:7867/ws
    ProxyPass        /push/    http://127.0.0.1:7867/
    ProxyPassReverse /push/    http://127.0.0.1:7867/

    ProxyPass        /standalone-signaling/spreed ws://127.0.0.1:8081/spreed
    ProxyPassReverse /standalone-signaling/spreed ws://127.0.0.1:8081/spreed
    ProxyPass        /standalone-signaling/       http://127.0.0.1:8081/
    ProxyPassReverse /standalone-signaling/       http://127.0.0.1:8081/

    ProxyPass        /eurooffice/    ws://127.0.0.1:9980/
    ProxyPassReverse /eurooffice/    http://127.0.0.1:9980/
    ProxyPass        /sdkjs/         http://127.0.0.1:9980/sdkjs/
    ProxyPassReverse /sdkjs/         http://127.0.0.1:9980/sdkjs/
    ProxyPass        /web-apps/      http://127.0.0.1:9980/web-apps/
    ProxyPassReverse /web-apps/      http://127.0.0.1:9980/web-apps/
    ProxyPass        /sdkjs-plugins/ http://127.0.0.1:9980/sdkjs-plugins/
    ProxyPassReverse /sdkjs-plugins/ http://127.0.0.1:9980/sdkjs-plugins/
    ProxyPass        /fonts/         http://127.0.0.1:9980/fonts/
    ProxyPassReverse /fonts/         http://127.0.0.1:9980/fonts/
    ProxyPass        /dictionaries/  http://127.0.0.1:9980/dictionaries/
    ProxyPassReverse /dictionaries/  http://127.0.0.1:9980/dictionaries/
    ProxyPass        /cache/files/   http://127.0.0.1:9980/cache/files/
    ProxyPassReverse /cache/files/   http://127.0.0.1:9980/cache/files/

    RewriteEngine On
    RewriteCond %{HTTP:Upgrade} =websocket [NC]
    RewriteRule /socket.io/(.*) ws://127.0.0.1:3002/socket.io/\$1 [P,L]
    RewriteCond %{HTTP:Upgrade} !=websocket [NC]
    RewriteRule /socket.io/(.*) http://127.0.0.1:3002/socket.io/\$1 [P,L]
    ProxyPassReverse /socket.io/ http://127.0.0.1:3002/socket.io/

    ProxyPass        /exapps/ http://127.0.0.1:8780/exapps/
    ProxyPassReverse /exapps/ http://127.0.0.1:8780/exapps/

    RequestHeader set X-Forwarded-Proto "https"
    RequestHeader set X-Forwarded-Port  "443"
    <Location /eurooffice>
        RequestHeader set X-Forwarded-Prefix "/eurooffice"
    </Location>

    <Directory ${NCWWW_DIR}>
        Options +FollowSymlinks
        AllowOverride All
        Require all granted
        <IfModule mod_dav.c>
            Dav off
        </IfModule>
        <FilesMatch "\.php$">
            SetHandler "proxy:unix:/run/php/php${PHP_VER}-fpm.sock|fcgi://localhost/"
        </FilesMatch>
        SetEnv HOME ${NCWWW_DIR}
        SetEnv HTTP_HOME ${NCWWW_DIR}
    </Directory>

    <IfModule mod_deflate.c>
        AddOutputFilterByType DEFLATE text/html text/plain text/xml text/css application/javascript application/json
    </IfModule>

    ErrorLog  \${APACHE_LOG_DIR}/nextcloud_ssl_error.log
    CustomLog \${APACHE_LOG_DIR}/nextcloud_ssl_access.log combined
</VirtualHost>
EOF

  a2ensite nextcloud.conf nextcloud-ssl.conf >/dev/null 2>&1
  local configtest_out
  if ! configtest_out=$(apache2ctl configtest 2>&1); then
    printf '%s\n' "$configtest_out" >&2
    die "Apache configtest failed. Fix the vhost config and re-run."
  fi
  if service_is_active apache2; then
    systemctl reload apache2
  else
    systemctl start apache2
  fi
  ok "Vhosts activated; Nextcloud is behind the maintenance gate."
  sync_internal_ca_bundle || die "Could not initialize the Euro-Office CA bundle."

  mkdir -p /etc/letsencrypt/renewal-hooks/deploy
  write_runtime_file /etc/letsencrypt/renewal-hooks/deploy/reload-nextcloud.sh 0755 <<'EOF'
#!/bin/bash
set -euo pipefail
source /opt/nextcloud/lib/runtime.sh
source /opt/nextcloud/lib/tls.sh
mkdir -p /var/log/nextcloud
LOG_FILE=/var/log/nextcloud/ssl.log
hook_log() { echo "[$(full_timestamp)] deploy-hook: $1" >> "$LOG_FILE"; }
trap 'hook_log "ERROR - failed: ${BASH_COMMAND} (line ${LINENO})"' ERR

if [ -z "${RENEWED_LINEAGE:-}" ]; then
  hook_log "ERROR - RENEWED_LINEAGE is not set; apache and coturn were NOT reloaded."
  exit 1
fi

systemctl reload apache2
hook_log "apache reloaded with the renewed certificate."

# coturn runs as user turnserver and cannot read /etc/letsencrypt (0700 root)
realm=$(awk -F= '$1 == "realm" {print $2; exit}' /etc/turnserver.conf 2>/dev/null || :)
if [[ -n "$realm" ]] && openssl x509 -in "$RENEWED_LINEAGE/fullchain.pem" -noout -checkhost "$realm" |
     grep -Fq 'does match certificate'; then
  if ! grep -q '^cert=' /etc/turnserver.conf 2>/dev/null; then
    hook_log "WARNING - turnserver.conf has no cert= entry; coturn will ignore this certificate."
  fi
  copy_coturn_certificate "$RENEWED_LINEAGE/fullchain.pem" "$RENEWED_LINEAGE/privkey.pem"
  systemctl restart coturn
  hook_log "coturn certificate refreshed."
else
  hook_log "WARNING - turnserver realm does not match $(basename "${RENEWED_LINEAGE}"); coturn keeps its OLD certificate."
fi
EOF

  local le_live="/etc/letsencrypt/live/${NC_DOMAIN}"
  if [[ "$active_cert" == /etc/letsencrypt/live/*/fullchain.pem ]]; then
    le_live="${active_cert%/*}"
  fi
  local le_fullchain="${le_live}/fullchain.pem"
  local le_privkey="${le_live}/privkey.pem"

  substep "Checking the current certificate and Let's Encrypt..."
  (
    SSL_STATUS="Self-Signed Fallback (Watcher Enabled)"
    if [[ "$active_cert" != "$fallback_cert" ]]; then
      SSL_STATUS="Trusted TLS (Existing)"
    elif issue_webroot_certificate "$NC_DOMAIN" "$NC_ADMIN_EMAIL" "$ACME_ROOT" >> "${LOG_DIR}/certbot.log" 2>&1 &&
         certificate_pair_is_valid "$le_fullchain" "$le_privkey"; then
      if activate_vhost_certificate "$SSL_VHOST_CONF" "$NC_DOMAIN" "$le_fullchain" "$le_privkey"; then
        SSL_STATUS="Trusted TLS (Certbot)"
      elif [[ $? != 1 ]]; then
        die "Could not safely activate the certificate."
      fi
    fi
    if [[ "$SSL_STATUS" != "Self-Signed Fallback (Watcher Enabled)" ]] &&
       ! grep -q 'Strict-Transport-Security' "${SSL_VHOST_CONF}"; then
      enable_hsts "$SSL_VHOST_CONF"
      systemctl reload apache2
    fi
    if [[ "$SSL_STATUS" != "Self-Signed Fallback (Watcher Enabled)" ]]; then
      if [[ "$SSL_STATUS" == "Trusted TLS (Existing)" ]]; then
        le_fullchain="$active_cert"
        le_privkey="$active_key"
      fi
      configure_coturn_certificate "${le_fullchain}" "${le_privkey}"
      systemctl restart coturn 2>/dev/null || true
    fi
    sync_internal_ca_bundle || die "Could not refresh the Euro-Office CA bundle."
    printf '%s\n' "${SSL_STATUS}" > "${PROJECT_DIR}/.ssl_status"
    # The container bind-mounts the finished bundle. Certbot may have
    # replaced the earlier fallback file atomically.
    touch "$FULL_IMAGE_WORK/office-tls-ready"
  ) >> "${LOG_DIR}/certbot.log" 2>&1 &
  LE_PID=$!

  install_ssl_watcher

  systemctl enable --now certbot.timer 2>/dev/null || true
  if systemctl is-active --quiet certbot.timer; then
    ok "SSL watcher scheduled."
  else
    warn "certbot.timer is inactive; automatic renewal is unavailable."
    warn "Fix it with: systemctl enable --now certbot.timer"
  fi
}

full_validate_eurooffice_templates() {
  local webroot="$1" php="$2"
  nextcloud_without_locks timeout --kill-after=5s 60s runuser -u www-data -- "$php" \
    "$webroot/occ" eurooffice:documentserver --check || return 1

  # The Office hub caches categories per user even after Euro-Office clears settings_error.
  nextcloud_without_locks runuser -u www-data -- "$php" -- "$webroot" <<'PHP'
<?php
$root = $argv[1];
chdir($root) || exit(1);
$_SERVER['SCRIPT_FILENAME'] = $_SERVER['SCRIPT_NAME'] = "$root/occ";
define('OC_CONSOLE', 1);
require "$root/lib/versioncheck.php";
require "$root/lib/base.php";
$cache = \OCP\Server::get(\OCP\ICacheFactory::class)->createDistributed('office-creator-categories');
$cache->clear();
PHP
}

sync_internal_ca_bundle() {
  local bundle="${SSL_CERT_DIR}/internal-ca.pem"
  local cert="" tmp=""
  CA_BUNDLE_CHANGED=false

  cert=$(grep -E '^[[:space:]]*SSLCertificateFile ' "${SSL_VHOST_CONF}" 2>/dev/null \
    | head -1 | awk '{print $2}' || true)
  if [[ -z "$cert" || ! -f "$cert" ]]; then
    cert="${SSL_CERT_DIR}/fallback.crt"
  fi
  [[ -f "$cert" ]] || return 1

  mkdir -p "${SSL_CERT_DIR}"
  tmp=$(mktemp "${bundle}.XXXXXXXX") || return 1
  if ! cat "$cert" > "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  chmod 644 "$tmp"
  if [[ -f "$bundle" ]] && cmp -s "$tmp" "$bundle"; then
    rm -f "$tmp"
    return 0
  fi
  mv "$tmp" "$bundle"
  # Exported into the runtime watcher.
  # shellcheck disable=SC2034
  CA_BUNDLE_CHANGED=true
  return 0
}

restrict_existing_web_cron() (
  local directory=/etc/apache2/sites-available
  local stage site file enabled
  local -a changed=() installed=()
  stage=$(mktemp -d "$directory/.nextcloud-cron.XXXXXXXX") || return 1
  trap 'rm -rf -- "$stage"' EXIT

  cat > "$stage/guard" <<'CRON_GUARD'
    # Block web requests to cron.php. The system cron invokes PHP directly.
    RewriteEngine On
    RewriteRule "^/?cron\.php(?:/|$)" "-" [F,END,NC]
CRON_GUARD
  for site in nextcloud.conf nextcloud-ssl.conf; do
    file="$directory/$site"
    enabled="/etc/apache2/sites-enabled/$site"
    is_nextcloud_vhost "$file" "$NC_DOMAIN" &&
      [[ "$(stat -c '%u' -- "$file")" == 0 &&
         -L "$enabled" && "$(realpath -e -- "$enabled")" == "$file" ]] || return 1
    if grep -Fqx -f <(tail -n1 "$stage/guard") "$file"; then
      continue
    fi
    cp -pT -- "$file" "$stage/$site.previous" &&
      cp -pT -- "$file" "$stage/$site" || return 1
    awk -v guard="$stage/guard" '
      { print }
      tolower($1) == "documentroot" {
        while ((getline line < guard) > 0) print line
        close(guard)
      }
    ' "$file" > "$stage/$site" || return 1
    changed+=("$site")
  done

  (( ${#changed[@]} > 0 )) || return 0
  for site in "${changed[@]}"; do
    if ! mv -fT -- "$stage/$site" "$directory/$site"; then break; fi
    installed+=("$site")
  done
  if (( ${#installed[@]} == ${#changed[@]} )) &&
     apache2ctl configtest && systemctl reload apache2; then
    return 0
  fi
  for site in "${installed[@]}"; do
    if ! mv -fT -- "$stage/$site.previous" "$directory/$site"; then
      trap - EXIT
      err "Could not restore $site. Previous configuration saved in $stage."
      return 1
    fi
  done
  apache2ctl configtest && systemctl reload apache2 || true
  return 1
)

configure_apps_read_only() {
  full_set_apps_writable false "$NCWWW_DIR" \
    nextcloud_without_locks runuser -u www-data -- "/usr/bin/php${PHP_VER}" "$NCWWW_DIR/occ" \
    >> "$LOG_DIR/app-install.log" 2>&1 ||
    die "Could not mark the Full apps directory read-only. See $LOG_DIR/app-install.log."
}

read_legacy_trusted_proxy_ip() {
  local env_file="${PROJECT_DIR}/.env" ip=""
  [[ -f "$env_file" ]] || return 0
  # Keep the original candidate across an interrupted migration, even if
  # SERVER_IP is rewritten by an installation using a different public IP.
  if grep -q '^NC_LEGACY_TRUSTED_PROXY_IP=' "$env_file"; then
    ip=$(awk '/^NC_LEGACY_TRUSTED_PROXY_IP=/ { sub(/^[^=]*=/, ""); print; exit }' "$env_file")
  else
    ip=$(awk '/^SERVER_IP=/ { sub(/^[^=]*=/, ""); print; exit }' "$env_file")
  fi
  if is_valid_ipv4 "$ip" && ! is_private_ip "$ip"; then
    printf '%s\n' "$ip"
  fi
}

configure_trusted_proxies() {
  local legacy_ip="$1" current proxies index
  local -a occ=(nextcloud_without_locks setpriv --reuid=www-data --regid=www-data --init-groups "/usr/bin/php${PHP_VER}" "${NCWWW_DIR}/occ")
  local log="${LOG_DIR}/installer.log"

  current=$("${occ[@]}" config:system:get trusted_proxies --output=json \
    --default-value=__full_unset__ 2>> "$log") || return 1
  proxies=$(jq -ce '
    if . == "__full_unset__" then {}
    elif (type == "array" or type == "object") and all(.[]; type == "string") then
      to_entries | map(.key |= tostring) | from_entries
    else error("trusted_proxies must be a list of addresses")
    end
  ' <<< "$current" 2>> "$log") || return 1

  # Older installers wrote loopback at index 0 and their public IP at index 1.
  # Never search-and-delete matching addresses at other, operator-managed indices.
  if [[ -n "$legacy_ip" && "${NC_KEEP_LEGACY_PUBLIC_PROXY:-0}" != 1 ]] &&
     jq -e --arg ip "$legacy_ip" '.["0"] == "127.0.0.1" and .["1"] == $ip' <<< "$proxies" >/dev/null; then
    "${occ[@]}" config:system:delete trusted_proxies 1 >> "$log" 2>&1 || return 1
    proxies=$(jq -ce 'del(.["1"])' <<< "$proxies") || return 1
    substep "Removed the installer-managed legacy public proxy entry."
  fi

  if ! jq -e 'any(.[]; . == "127.0.0.1")' <<< "$proxies" >/dev/null; then
    index=$(jq -er '
      keys as $used |
      first(range(0; ($used | length) + 1) |
        (tostring) as $candidate | select(($used | index($candidate)) == null))
    ' <<< "$proxies") || return 1
    "${occ[@]}" config:system:set trusted_proxies "$index" --value=127.0.0.1 >> "$log" 2>&1 || return 1
  fi
}

configure_nextcloud_scheduling() {
  local start_utc
  start_utc=$(date -u -d "$(TZ="$DETECTED_TZ" date -d 'today 02:00' '+%F %T %z')" +%H) || return 1
  "$@" config:system:set maintenance_window_start --type=integer --value="$((10#$start_utc))" || return 1
  "$@" config:app:set dav sendEventRemindersMode --value=occ || return 1
  "$@" config:app:set dav sendEventRemindersPush --value=1
}

prepare_full_instance_environment() {
  if [[ -f "${PROJECT_DIR}/.env" ]]; then
    source_env_keep \
      "NC_DOMAIN SERVER_IP NCWWW_DIR NCDATA_DIR" \
      "DETECTED_TZ REDIS_HOST REDIS_PORT NC_ADMIN_EMAIL NC_DB NC_DB_USER NC_DB_PASS"
  fi

  NC_ADMIN_USER="${CLI_ADMIN_USER:-${NC_ADMIN_USER:-ncadmin-$(openssl rand -hex 4)}}"
  NC_ADMIN_PASS="${CLI_ADMIN_PASS:-${NC_ADMIN_PASS:-$(openssl rand -base64 48 | tr -dc 'a-zA-Z0-9' | cut -c1-24)}}"

  ELASTIC_PASSWORD="${ELASTIC_PASSWORD:-$(openssl rand -hex 12)}"
  WHITEBOARD_SECRET="${WHITEBOARD_SECRET:-$(openssl rand -hex 32)}"
  EUROOFFICE_JWT_SECRET="${EUROOFFICE_JWT_SECRET:-$(openssl rand -hex 32)}"
  INTERNAL_SECRET="${INTERNAL_SECRET:-$(openssl rand -hex 32)}"
  HARP_SHARED_KEY="${HARP_SHARED_KEY:-$(openssl rand -hex 32)}"
  BORG_PASSPHRASE="${BORG_PASSPHRASE:-$(openssl rand -hex 32)}"
  SIGNALING_SECRET="${SIGNALING_SECRET:-$(openssl rand -hex 32)}"
  AUTO_UPDATE_IMAGINARY="${AUTO_UPDATE_IMAGINARY:-1}"
  AUTO_UPDATE_HARP="${AUTO_UPDATE_HARP:-1}"

  local token_name
  for token_name in ELASTIC_PASSWORD WHITEBOARD_SECRET EUROOFFICE_JWT_SECRET INTERNAL_SECRET HARP_SHARED_KEY SIGNALING_SECRET TURN_SECRET; do
    [[ "${!token_name}" =~ ^[A-Za-z0-9]+$ ]] ||
      die "Invalid character in $token_name; Full Compose credentials must be alphanumeric."
  done
  [[ "$AUTO_UPDATE_IMAGINARY" =~ ^[01]$ && "$AUTO_UPDATE_HARP" =~ ^[01]$ ]] ||
    die "AUTO_UPDATE_IMAGINARY and AUTO_UPDATE_HARP must be 0 or 1."

  write_runtime_file "$PROJECT_DIR/.env" 0600 <<FULL_ENV
# Nextcloud Environment Secrets -- chmod 600
NC_DOMAIN=${NC_DOMAIN}
NCWWW_DIR=${NCWWW_DIR}
NCDATA_DIR=${NCDATA_DIR}
SERVER_IP=${SERVER_IP}
NC_ADMIN_USER=$(env_escape "${NC_ADMIN_USER}")
NC_ADMIN_PASS=$(env_escape "${NC_ADMIN_PASS}")
NC_ADMIN_EMAIL=$(env_escape "${NC_ADMIN_EMAIL}")
NC_DB=${NC_DB}
NC_DB_USER=${NC_DB_USER}
NC_DB_PASS=${NC_DB_PASS}
TURN_SECRET=${TURN_SECRET}
REDIS_HOST=${REDIS_HOST}
REDIS_PORT=${REDIS_PORT}
PHP_VER=${PHP_VER}
DETECTED_TZ=${DETECTED_TZ}
DOCKER_DIR=${DOCKER_DIR}
ELASTIC_PASSWORD=${ELASTIC_PASSWORD}
WHITEBOARD_SECRET=${WHITEBOARD_SECRET}
EUROOFFICE_JWT_SECRET=${EUROOFFICE_JWT_SECRET}
INTERNAL_SECRET=${INTERNAL_SECRET}
HARP_SHARED_KEY=${HARP_SHARED_KEY}
BORG_PASSPHRASE=$(env_escape "$BORG_PASSPHRASE")
SIGNALING_SECRET=${SIGNALING_SECRET}
HPB_IMAGE=$(env_escape "$HPB_IMAGE")
FULL_IMAGE_MIRROR=$(env_escape "${FULL_IMAGE_MIRROR:-}")
AUTO_UPDATE_IMAGINARY=${AUTO_UPDATE_IMAGINARY}
AUTO_UPDATE_HARP=${AUTO_UPDATE_HARP}
FULL_ENV
}

install_nextcloud_instance() {
  info "Bootstrapping Nextcloud..."

  OCC="nextcloud_without_locks setpriv --reuid=www-data --regid=www-data --init-groups /usr/bin/php${PHP_VER} ${NCWWW_DIR}/occ"

  if $OCC status 2>/dev/null | grep -q "installed: true"; then
    substep "Existing instance; running migrations..."
    $OCC upgrade --no-interaction >> "$LOG_DIR/app-install.log" 2>&1 || die "Nextcloud migration failed."
  else
    substep "Running unattended install..."
    full_occ_private maintenance:install \
      --database       "pgsql" \
      --database-host  "127.0.0.1" \
      --database-name  "${NC_DB}" \
      --database-user  "${NC_DB_USER}" \
      --database-pass  "${NC_DB_PASS}" \
      --admin-user     "${NC_ADMIN_USER}" \
      --admin-pass     "${NC_ADMIN_PASS}" \
      --data-dir       "${NCDATA_DIR}" 2>&1
    printf '%s\n' "$NC_ADMIN_USER" | write_runtime_file "$BOOTSTRAP_ADMIN" 0600
    ok "Nextcloud core installed."
  fi

  substep "Applying configs..."
  $OCC config:system:set trusted_domains 0 --value="${NC_DOMAIN}"  2>/dev/null || true
  $OCC config:system:set trusted_domains 1 --value="127.0.0.1"    2>/dev/null || true
  $OCC config:system:set trusted_domains 2 --value="${SERVER_IP}" 2>/dev/null || true
  $OCC config:system:set overwrite.cli.url  --value="https://${NC_DOMAIN}" 2>/dev/null || true
  $OCC config:system:set overwriteprotocol  --value="https"                2>/dev/null || true
  $OCC config:system:set overwritehost      --value="${NC_DOMAIN}"         2>/dev/null || true
  configure_trusted_proxies "$(read_legacy_trusted_proxy_ip)" || die "Could not configure trusted proxies."
  # Managed trusted proxies are configured above.

  $OCC config:system:set upgrade.disable-web --type=boolean --value=true
  $OCC config:system:set memcache.local       --value='\OC\Memcache\APCu'   2>/dev/null || true
  $OCC config:system:set memcache.locking     --value='\OC\Memcache\Redis'  2>/dev/null || true
  $OCC config:system:set memcache.distributed --value='\OC\Memcache\Redis'  2>/dev/null || true
  $OCC config:system:set redis host           --value="${REDIS_HOST}"        2>/dev/null || true
  $OCC config:system:set redis port           --value="${REDIS_PORT}" --type=integer 2>/dev/null || true

  $OCC config:system:set logtimezone           --value="${DETECTED_TZ}"    2>/dev/null || true
  $OCC config:system:set default_phone_region  --value="IR"                2>/dev/null || true
  $OCC config:system:set skeletondirectory     --value=""                  2>/dev/null || true
  $OCC config:system:set trashbin_retention_obligation --value="auto, 30"  2>/dev/null || true
  $OCC config:system:set versions_retention_obligation --value="auto, 30"  2>/dev/null || true
  $OCC config:system:set htaccess.RewriteBase  --value="/"                 2>/dev/null || true
  configure_nextcloud_scheduling $OCC >> "$LOG_DIR/app-install.log" 2>&1 ||
    warn "Could not configure the maintenance window or calendar reminders."
  $OCC config:system:set server_id --value="$(hostname)"                   2>/dev/null || true
  $OCC config:system:delete allow_local_remote_servers 2>/dev/null || true

  full_occ_private config:app:set spreed turn_servers \
    --value="[{\"schemes\":\"turn\",\"server\":\"${NC_DOMAIN}:3478\",\"secret\":\"${TURN_SECRET}\",\"protocols\":\"udp,tcp\"},{\"schemes\":\"turns\",\"server\":\"${NC_DOMAIN}:5349\",\"secret\":\"${TURN_SECRET}\",\"protocols\":\"tcp\"}]" >/dev/null 2>&1 || true

  $OCC config:app:set spreed signaling_dev --value=0 2>/dev/null || true

  $OCC config:app:set admin_notifications push_to_talk --value=1           2>/dev/null || true

  substep "Installing apps..."
  local apps=(spreed calendar contacts mail deck notify_push twofactor_totp)
  local app
  for app in "${apps[@]}"; do
    install_or_enable_app "$app" "App ready: ${app}" "App install/enable failed (non-critical): ${app}"
  done

  full_configure_talk_stun fresh >> "$LOG_DIR/app-install.log" 2>&1 ||
    mark_fail talk-stun "Could not configure Talk STUN."
  for app in files_external twofactor_nextcloud_notification; do
    if $OCC app:enable "$app" >> "${LOG_DIR}/app-install.log" 2>&1; then
      mark_ok "app:${app}" "App enabled: ${app}"
    else
      mark_fail "app:${app}" "App enable failed (non-critical): ${app}"
    fi
  done
  $OCC app:disable firstrunwizard >> "${LOG_DIR}/app-install.log" 2>&1 || true

  local full_apps=(eurooffice assistant flow_notifications memories previewgenerator)
  for app in "${full_apps[@]}"; do
    install_or_enable_app "$app" "App ready: ${app}" "App install/enable failed (non-critical): ${app}"
  done

  if $OCC db:add-missing-indices >> "${LOG_DIR}/app-install.log" 2>&1 \
    && $OCC db:add-missing-columns >> "${LOG_DIR}/app-install.log" 2>&1 \
    && $OCC db:add-missing-primary-keys >> "${LOG_DIR}/app-install.log" 2>&1; then
    mark_ok "db-maintenance" "Database indices/columns/keys applied"
  else
    mark_fail "db-maintenance" "Database maintenance commands had errors (see app-install.log)"
  fi
  if $OCC maintenance:repair --include-expensive >> "${LOG_DIR}/app-install.log" 2>&1; then
    mark_ok "db-repair" "maintenance:repair completed"
  else
    mark_fail "db-repair" "maintenance:repair reported errors (non-critical)"
  fi
  $OCC maintenance:update:htaccess >> "${LOG_DIR}/app-install.log" 2>&1 || true

  $OCC status --output=json | full_status_is_ready || die "Nextcloud or its database is not ready."
  if [[ -s "$BOOTSTRAP_ADMIN" ]]; then
    $OCC user:info --output=json -- "$(<"$BOOTSTRAP_ADMIN")" |
      jq -e '(.groups // []) | index("admin") != null' >/dev/null || die "The expected administrator was not verified."
  fi
  ok "Nextcloud ready."
}

repair_legacy_full_turn() {
  local previous next
  previous=$("$@" config:app:get spreed turn_servers --default-value=null) || return 1
  next=$(FULL_TURN_SECRET="${TURN_SECRET:-}" jq -c --arg endpoint "$NC_DOMAIN:3478" --arg tls "$NC_DOMAIN:5349"  '
    if type != "array" then .
    else [ .[] | if env.FULL_TURN_SECRET != "" and . == {schemes:"turn,turns",server:$endpoint,secret:env.FULL_TURN_SECRET,protocols:"udp,tcp"}
                  then (. + {schemes:"turn"}), (. + {schemes:"turns",server:$tls,protocols:"tcp"})
                  else . end ]
    end
  ' <<< "$previous") || return 1
  if [[ "$(jq -c . <<< "$previous")" != "$next" ]]; then
    full_occ_private config:app:set spreed turn_servers --type=array --sensitive --value="$next" --no-interaction >> "$LOG_DIR/hpb.log" 2>&1
  fi
}

# Downloads share a bounded pool. Container startup depends only on the service's
# image and the setup steps that make its own Compose configuration safe to use.
FULL_IMAGE_WORK=""
FULL_HPB_PID=""
declare -A FULL_IMAGE_PIDS=() FULL_READINESS_PIDS=()
readonly FULL_PULL_CONCURRENCY=5
readonly -a FULL_DOCKER_SERVICES=(imaginary whiteboard euro-office harp elasticsearch)

full_service_image_ref() {
  case "$1" in
    elasticsearch|whiteboard) full_alias_image "$1" ;;
    imaginary) printf '%s\n' "$FULL_IMAGINARY_IMAGE" ;;
    euro-office) printf '%s\n' "$FULL_EURO_OFFICE_IMAGE" ;;
    harp) printf '%s\n' "$FULL_HARP_IMAGE" ;;
    nats) printf '%s\n' "$FULL_NATS_IMAGE" ;;
    signaling) printf '%s\n' "$HPB_IMAGE" ;;
    *) return 1 ;;
  esac
}

full_pull_image_with_retry() {
  local service="$1" ref="$2" attempts="${3:-}" attempt rc
  if [[ -z "$attempts" ]]; then
    case "$service" in nats|signaling) attempts=1 ;; *) attempts=3 ;; esac
  fi
  for ((attempt=1; attempt<=attempts; attempt++)); do
    case "$service" in
      elasticsearch|whiteboard)
        if full_pull_alias_image "$service"; then return 0; else rc=$?; fi ;;
      *)
        if full_pull_managed_image "$service" "$ref"; then return 0; else rc=$?; fi ;;
    esac
    if (( attempt < attempts )); then
      warn "Pull attempt $attempt/$attempts failed for $service (rc=$rc); retrying."
      sleep "$((attempt * 5))"
    fi
  done
  return "$rc"
}

full_pull_in_slot() (
  local slot
  while [[ -d "$FULL_IMAGE_WORK" ]]; do
    for ((slot=0; slot<FULL_PULL_CONCURRENCY; slot++)); do
      if flock -n 8; then
        full_pull_image_with_retry "$@"
        return
      fi 8>"$FULL_IMAGE_WORK/pull-slot.$slot"
    done
    sleep 0.25
  done
  return 1
)

wait_for_full_image_gate() {
  while [[ ! -f "$FULL_IMAGE_WORK/$1" ]]; do
    [[ -d "$FULL_IMAGE_WORK" ]] || return 1
    sleep 0.25
  done
}

pull_full_install_image() {
  local service="$1" ref="$2"
  if [[ ! -f "$FULL_IMAGE_WORK/pull-retry-ready" ]]; then
    full_pull_in_slot "$service" "$ref" 1 && return 0
    warn "Early pull failed for $service; retrying after base services are configured."
    wait_for_full_image_gate pull-retry-ready || return 1
  fi
  full_pull_in_slot "$service" "$ref"
}

full_image_job() {
  local service="$1" ref result start="$SECONDS" compose_file="$DOCKER_DIR/docker-compose.yml"
  ref=$(full_service_image_ref "$service") || return 1
  # The refresh/recovery paths can leave a retained Elasticsearch volume with
  # an in-progress migration. Never pull over or start that service mid-recovery.
  if [[ "$service" == elasticsearch &&
        ( -e "$DOCKER_DIR/.elasticsearch-update-pending" || -L "$DOCKER_DIR/.elasticsearch-update-pending" ||
          -e "$DOCKER_DIR/.elasticsearch-cutover" || -L "$DOCKER_DIR/.elasticsearch-cutover" ) ]]; then
    result=recovery
  elif pull_full_install_image "$service" "$ref"; then
    result=ok
  elif docker image inspect "$ref" >/dev/null 2>&1; then
    result=local
  else
    result=fail
  fi
  printf 'Image %s result=%s elapsed=%ss\n' "$service" "$result" "$((SECONDS - start))"
  printf '%s\n' "$result" > "$FULL_IMAGE_WORK/$service.result.part" &&
    mv -T -- "$FULL_IMAGE_WORK/$service.result.part" "$FULL_IMAGE_WORK/$service.result" || return 1

  case "$result" in fail|recovery) return 1 ;; esac
  case "$service" in nats|signaling) return 0 ;; esac

  local gate
  local -a gates=(compose-ready)
  if [[ "$service" == euro-office ]]; then
    gates=(office-compose-ready office-fonts-ready office-tls-ready)
  fi
  for gate in "${gates[@]}"; do
    wait_for_full_image_gate "$gate" || return 1
  done

  # Compose shares a project network. Serialize only its short create/start step,
  # never the downloads or the waits for application readiness.
  (
    flock -x -w 120 8 || return 1
    printf 'Starting %s at installation +%ss\n' "$service" "$((SECONDS - SCRIPT_START_TIME))"
    timeout --kill-after=5s 120s docker compose -f "$compose_file" up -d --no-deps --pull never "$service"
  ) 8>"$FULL_IMAGE_WORK/compose-start.lock"
}

load_full_image_preferences() {
  local saved
  local -a settings=()
  [[ -f "$PROJECT_DIR/.env" ]] || return 0
  # Read only the saved image settings before early pulls. The normal instance
  # bootstrap still owns the rest of the environment, including TLS and credentials.
  saved=$(full_load_environment "$PROJECT_DIR/.env" &&
    printf '%s\n' "$HPB_IMAGE" "${FULL_IMAGE_MIRROR:-}") || return 1
  mapfile -t settings <<< "$saved"
  HPB_IMAGE="${settings[0]}"
  FULL_IMAGE_MIRROR="${settings[1]:-}"
}

ensure_full_docker_workspace() {
  [[ -z "$FULL_IMAGE_WORK" ]] || return 0
  FULL_IMAGE_WORK=$(mktemp -d "$LOG_DIR/image-jobs.XXXXXXXX") ||
    die "Could not create the Docker job directory."
}

start_full_image_jobs() {
  local service
  ensure_full_docker_workspace
  substep "Downloading Full and Talk images in the background..."
  for service in "${FULL_DOCKER_SERVICES[@]}" nats signaling; do
    nextcloud_without_locks full_image_job "$service" > "$FULL_IMAGE_WORK/$service.log" 2>&1 &
    FULL_IMAGE_PIDS[$service]=$!
  done
}

read_full_image_result() {
  local service="$1" path="$FULL_IMAGE_WORK/$1.result" pid="${FULL_IMAGE_PIDS[$1]}"
  while [[ ! -f "$path" ]] && kill -0 "$pid" 2>/dev/null; do sleep 0.25; done
  if [[ -f "$path" ]]; then cat "$path"; else printf '%s\n' fail; fi
}

stop_full_docker_jobs() {
  local pid running
  running=$(jobs -pr)
  for pid in "${FULL_IMAGE_PIDS[@]}" "${FULL_READINESS_PIDS[@]}" ${FULL_HPB_PID:-}; do
    if [[ $'\n'"$running"$'\n' == *$'\n'"$pid"$'\n'* ]]; then
      kill "$pid" 2>/dev/null || true
    fi
    wait "$pid" 2>/dev/null || true
  done
  if [[ -n "$FULL_IMAGE_WORK" ]]; then rm -rf -- "$FULL_IMAGE_WORK"; fi
}

install_verified_font_archive() (
  local url="$1" checksum="$2" members="$3" target="$4" temp font source downloaded=false
  temp=$(mktemp -d) || return 1
  trap 'rm -rf -- "$temp"' EXIT
  chmod 0711 "$temp"
  install -d -o www-data -g www-data -m 0700 "$temp/fonts" || return 1
  local mirror_path version="${url%/*}"
  version="${version##*/}"
  case "${url##*/}" in
    vazirmatn-*.zip) mirror_path="vazirmatn/$version/${url##*/}" ;;
    Estedad-*.zip) mirror_path="estedad/$version/${url##*/}" ;;
    *) return 1 ;;
  esac
  local address
  for source in $(nextcloud_artifact_sources); do
    address="$url"
    if [[ "$source" == mirror ]]; then
      address="https://aene.5ere.ir/files/nextcloud-fonts/$mirror_path"
    fi
    fetch_nextcloud_file "$address" "$temp/archive.zip" 100 67108864 --retry 2 || continue
    if printf '%s  %s\n' "$checksum" "$temp/archive.zip" | sha256sum --check --status; then
      downloaded=true
      break
    fi
  done
  "$downloaded" || return 1
  chmod 0644 "$temp/archive.zip"
  nextcloud_without_locks runuser -u www-data -- python3 - "$temp/archive.zip" "$members" "$temp/fonts" <<'PYTHON' || return 1
"""Copy selected TrueType files from a verified release without extracting paths."""
from pathlib import Path, PurePosixPath
import re
import shutil
import sys
from zipfile import ZipFile

archive, folder, destination = sys.argv[1:]
selected_folder = PurePosixPath(folder).parts
with ZipFile(archive) as files:
    selected = set()
    for entry in files.infolist():
        path = PurePosixPath(entry.filename)
        if path.parent.parts[-len(selected_folder):] != selected_folder:
            continue
        if not re.fullmatch(r"[A-Za-z0-9_.-]+\.ttf", path.name) or entry.is_dir():
            continue
        if path.name in selected or entry.file_size > 16 * 1024 * 1024:
            sys.exit("Unexpected font entry in release archive.")
        selected.add(path.name)
        with files.open(entry) as source, (Path(destination) / path.name).open("xb") as output:
            shutil.copyfileobj(source, output)
    if not selected:
        sys.exit("No TrueType fonts found in release archive.")
PYTHON
  local -a fonts=("$temp/fonts/"*.ttf)
  for font in "${fonts[@]}"; do nc_font_magic "$font" || return 1; done
  install -m 0644 -t "$target" -- "${fonts[@]}"
)

install_ubuntu_docker_packages() {
  with_signed_ubuntu_apt --reuse-index install_docker_from_archive "$@"
}

install_docker_from_archive() {
  local candidate
  local -a install_args=(install -y -qq --no-remove --no-install-recommends "$@")
  if [[ "$1" == docker.io ]]; then
    candidate=$(apt-cache "${ubuntu_apt_options[@]}" policy docker.io | awk '/^[[:space:]]*Candidate:/ {print $2}') ||
      return 2
    [[ -n "$candidate" && "$candidate" != '(none)' ]] &&
      dpkg --compare-versions "${candidate#*:}" ge 28.0.0 ||
      { warn "Ubuntu must provide Docker Engine 28.0.0 or newer for this release."; return 2; }
  fi
  if "$ubuntu_apt_reused_index"; then
    # Check and fetch from the signed index before dpkg can change anything.
    apt-get "${ubuntu_apt_options[@]}" --download-only "${install_args[@]}" || return 2
  fi
  apt-get "${ubuntu_apt_options[@]}" "${install_args[@]}" || return 1
}

verify_full_docker_network() {
  local version endpoint pid flag daemon_config=/etc/docker/daemon.json next_is_config=false
  if [[ -n "${DOCKER_HOST:-}" && -z "${DOCKER_CONTEXT:-}" ]]; then
    endpoint="$DOCKER_HOST"
  else
    endpoint=$(docker context inspect --format '{{.Endpoints.docker.Host}}' "${DOCKER_CONTEXT:-$(docker context show)}") ||
      die "Could not identify Docker's local endpoint."
  fi
  [[ "$endpoint" == unix:///run/docker.sock || "$endpoint" == unix:///var/run/docker.sock ]] ||
    die "Full requires the local system Docker socket."
  version=$(docker version --format '{{.Server.Version}}') || die "Could not reach the Docker daemon."
  [[ "$version" =~ ^([0-9]+[.][0-9]+[.][0-9]+)([-+~].*)?$ ]] &&
    dpkg --compare-versions "${BASH_REMATCH[1]}" ge 28.0.0 ||
    die "Docker Engine 28.0.0 or newer is required to isolate published localhost ports."

  pid=$(systemctl show -p MainPID --value docker.service) || die "Could not identify the running Docker service."
  [[ "$pid" =~ ^[1-9][0-9]*$ && -r "/proc/$pid/cmdline" ]] ||
    die "Full requires Docker Engine managed by docker.service."
  while IFS= read -r -d '' flag; do
    if $next_is_config; then
      daemon_config="$flag"
      next_is_config=false
      continue
    fi
    case "$flag" in
      --config-file) next_is_config=true ;;
      --config-file=*) daemon_config="${flag#*=}" ;;
      --allow-direct-routing|--allow-direct-routing=true)
        die "Disable Docker direct routing before running Full." ;;
    esac
  done < "/proc/$pid/cmdline"
  if [[ -e "$daemon_config" ]]; then
    jq -e '
      type == "object" and .["allow-direct-routing"] != true and
      ((.["default-network-opts"].bridge // {}) as $b |
        ($b["com.docker.network.bridge.trusted_host_interfaces"] // "") == "" and
        ($b["com.docker.network.bridge.gateway_mode_ipv4"] // "nat") == "nat" and
        ($b["com.docker.network.bridge.gateway_mode_ipv6"] // "nat") == "nat")
    ' "$daemon_config" >/dev/null || die "Docker configuration permits direct routing or non-isolated published ports."
  fi
  local network model networks
  networks=$(docker network ls --format '{{.Name}}') || die "Could not check Docker networks."
  for network in nextcloud-docker_default talk-hpb_default; do
    grep -Fxq -- "$network" <<< "$networks" || continue
    model=$(docker network inspect "$network") || die "Could not check $network."
    jq -e '
      .[0] | .Driver == "bridge" and (.Options // {} |
        (.["com.docker.network.bridge.trusted_host_interfaces"] // "") == "" and
        (.["com.docker.network.bridge.gateway_mode_ipv4"] // "nat") == "nat" and
        (.["com.docker.network.bridge.gateway_mode_ipv6"] // "nat") == "nat")
    ' <<< "$model" >/dev/null || die "Unsafe network mode for $network."
  done
}

setup_docker() {
  info "Installing Docker & Docker Compose..."

  if ! command -v docker &>/dev/null; then
    wait_for_apt
    install_ubuntu_docker_packages docker.io containerd docker-compose-v2 ||
      die "Could not install Docker, containerd and Compose from the signed Ubuntu archive."
    systemctl enable --now docker || die "Could not start Docker."
    ok "Ubuntu Docker packages installed."
  else
    substep "Keeping the installed Docker Engine ($(docker --version))."
    if ! docker compose version &>/dev/null; then
      [[ "$(dpkg-query -W -f='${db:Status-Status}' docker.io 2>/dev/null)" == installed ]] ||
        die "Install a compatible Compose plugin for the existing Docker Engine before running Full."
      wait_for_apt
      install_ubuntu_docker_packages docker-compose-v2 ||
        die "Could not install Compose from the signed Ubuntu archive."
    fi
  fi

  docker compose version >/dev/null || die "Docker Compose v2 is unavailable."
  verify_full_docker_network
  ok "Docker Compose available: $(docker compose version --short)"
}

prepare_eurooffice_network() {
  local network=nextcloud-full-eurooffice model names
  if ! command -v nft >/dev/null; then
    wait_for_apt
    install_ubuntu_docker_packages nftables || return 1
  fi
  names=$(docker network ls --format '{{.Name}}') || return 1
  if ! grep -Fxq "$network" <<< "$names"; then
    if ip link show dev nc-eurooffice >/dev/null 2>&1; then return 1; fi
    docker network create --driver bridge --ipv6=false --label org.nextcloud.full.service=euro-office \
      --opt com.docker.network.bridge.name=nc-eurooffice "$network" >/dev/null || return 1
  fi
  model=$(docker network inspect "$network") || return 1
  EO_GATEWAY=$(jq -er '
    .[0] | select(.Driver == "bridge" and .EnableIPv6 == false and .Internal == false and
      .Labels["org.nextcloud.full.service"] == "euro-office" and
      .Options["com.docker.network.bridge.name"] == "nc-eurooffice" and
      ((.Options["com.docker.network.bridge.gateway_mode_ipv4"] // "nat") == "nat") and
      ((.Options["com.docker.network.bridge.trusted_host_interfaces"] // "") == "") and
      ((.Containers // {}) | all(.[]; .Name == "nc-euro-office"))) |
    .IPAM.Config | select(length == 1) | .[0].Gateway | select(type == "string")
  ' <<< "$model") || return 1
  python3 -c 'import ipaddress, sys; ipaddress.IPv4Address(sys.argv[1])' "$EO_GATEWAY" || return 1
  if ! ip -4 -j addr show dev nc-eurooffice |
      jq -e --arg gateway "$EO_GATEWAY" 'any(.[].addr_info[]; .local == $gateway)' >/dev/null; then
    return 1
  fi

  write_runtime_file "$DOCKER_DIR/eurooffice-egress.nft" 0600 <<NFT
# Managed by Nextcloud Full. Replace only this table in one transaction.
add table inet nextcloud_eurooffice
delete table inet nextcloud_eurooffice
table inet nextcloud_eurooffice {
    chain input {
        type filter hook input priority -5; policy accept;
        iifname "nc-eurooffice" ct direction reply ct state established accept
        iifname "nc-eurooffice" ip daddr $EO_GATEWAY tcp dport 443 accept
        iifname "nc-eurooffice" counter drop
    }

    chain forward {
        type filter hook forward priority -5; policy accept;
        iifname "nc-eurooffice" ct direction reply ct state established accept
        iifname "nc-eurooffice" counter drop
    }
}
NFT
  full_apply_eurooffice_egress "$DOCKER_DIR"
}

enable_eurooffice_boot_service() {
  write_runtime_file /etc/systemd/system/nextcloud-eurooffice.service 0644 <<'UNIT' || return 1
[Unit]
Description=Start the network-restricted Nextcloud Full Euro-Office container
Requires=docker.service
After=docker.service nftables.service ufw.service
PartOf=docker.service
ConditionPathExists=/var/www/nextcloud/config/config.php
ConditionPathExists=!/opt/nextcloud/.full-uninstalled

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /opt/nextcloud-docker/eurooffice-egress.nft
ExecStart=/usr/bin/docker compose --project-directory /opt/nextcloud-docker -p nextcloud-docker -f /opt/nextcloud-docker/docker-compose.yml up -d --no-deps --pull never euro-office

[Install]
WantedBy=docker.service
UNIT
  systemctl daemon-reload && systemctl enable nextcloud-eurooffice.service
}

migrate_eurooffice_network() (
  local file="$DOCKER_DIR/docker-compose.yml" work old_model new_model image
  local -a compose=(docker compose --project-directory "$DOCKER_DIR" -p nextcloud-docker)
  [[ -e "$file" || -L "$file" ]] || return 0
  [[ -d "$DOCKER_DIR" && ! -L "$DOCKER_DIR" && "$(stat -c '%u:%a' -- "$DOCKER_DIR")" == 0:700 &&
     -f "$file" && ! -L "$file" && "$(stat -c '%u' -- "$file")" == 0 ]] || return 1
  old_model=$("${compose[@]}" -f "$file" config --format json) || return 1
  image=$(jq -r '.services["euro-office"].image // empty' <<< "$old_model") || return 1
  [[ -n "$image" ]] || return 0
  prepare_eurooffice_network || return 1

  if jq -e --arg host "$NC_DOMAIN" --arg gateway "$EO_GATEWAY" '
      .services["euro-office"] as $s |
      ($s.networks | keys) == ["eurooffice"] and
      (($s.extra_hosts == [$host + "=" + $gateway]) or
       ($s.extra_hosts == {($host): [$gateway]})) and
      $s.restart == "on-failure" and $s.dns == ["127.0.0.1"] and
      ($s.cap_drop | index("NET_RAW")) != null and
      .networks.eurooffice.name == "nextcloud-full-eurooffice" and .networks.eurooffice.external == true
    ' <<< "$old_model" >/dev/null; then
    enable_eurooffice_boot_service
    return
  fi

  # Existing managed files have one extra_hosts entry and no top-level networks.
  # Keep the other services and YAML intact, including the Elasticsearch volume entry.
  work=$(mktemp -d "$DOCKER_DIR/.eurooffice-migration.XXXXXXXX") || return 1
  trap 'rm -rf -- "$work"' EXIT
  cp -- "$file" "$work/original.yml" || return 1
  awk -v host="$NC_DOMAIN" -v gateway="$EO_GATEWAY" '
    /^networks:/ { foreign_networks = 1 }
    /^  [^[:space:]][^:]*:[[:space:]]*$/ { in_service = ($0 ~ /^  euro-office:/) }
    in_service && /^    restart: unless-stopped[[:space:]]*$/ {
      print "    restart: on-failure"
      print "    networks: [eurooffice]"
      print "    dns: [127.0.0.1]"
      print "    cap_drop: [NET_RAW]"
      changed++
      next
    }
    in_service && /^    extra_hosts:[[:space:]]*$/ { print; getline; print "      - \"" host ":" gateway "\""; next }
    { print }
    END {
      if (foreign_networks || changed != 1) exit 1
      print "networks:"
      print "  eurooffice:"
      print "    name: nextcloud-full-eurooffice"
      print "    external: true"
    }
  ' "$work/original.yml" > "$work/next.yml" || return 1
  new_model=$("${compose[@]}" -f "$work/next.yml" config --format json) || return 1
  cmp -s <(jq -cS --arg host "$NC_DOMAIN" --arg gateway "$EO_GATEWAY" '
    .services["euro-office"] |= (
      .restart = "on-failure" | .networks = {eurooffice: null} | .dns = ["127.0.0.1"] |
      .cap_drop = ["NET_RAW"] |
      .extra_hosts = (if (.extra_hosts | type) == "array" then [$host + "=" + $gateway]
        else {($host): [$gateway]} end)) |
    .networks.eurooffice = {name:"nextcloud-full-eurooffice",external:true}
  ' <<< "$old_model") <(jq -cS 'if .networks.eurooffice.ipam == {} then del(.networks.eurooffice.ipam) else . end' \
    <<< "$new_model") || return 1
  write_runtime_file "$file" 0600 < "$work/next.yml" || return 1
  if docker image inspect "$image" >/dev/null 2>&1; then
    if ! "${compose[@]}" -f "$file" up -d --no-deps --pull never euro-office; then
      write_runtime_file "$file" 0600 < "$work/original.yml" &&
        "${compose[@]}" -f "$file" up -d --no-deps --pull never euro-office || return 1
      return 1
    fi
  fi
  enable_eurooffice_boot_service
)

write_full_compose() {
  local ES_HEAP="$1" ES_DATA_VOLUME="$2"
  write_runtime_file "${DOCKER_DIR}/docker-compose.yml" 0600 <<COMPOSEEOF
services:
  imaginary:
    image: ${FULL_IMAGINARY_IMAGE}
    container_name: nc-imaginary
    restart: unless-stopped
    environment:
      - PORT=9000
    command: -concurrency 20
    ports:
      - "127.0.0.1:9000:9000"
    cap_add:
      - SYS_NICE

  elasticsearch:
    image: localhost/nextcloud-full/elasticsearch:latest
    pull_policy: never
    container_name: nc-elasticsearch
    restart: unless-stopped
    environment:
      - discovery.type=single-node
      - ELASTIC_PASSWORD=${ELASTIC_PASSWORD}
      - xpack.security.enabled=true
      - xpack.security.http.ssl.enabled=false
      - ES_JAVA_OPTS=-Xms${ES_HEAP} -Xmx${ES_HEAP}
      - bootstrap.memory_lock=true
    ports:
      - "127.0.0.1:9200:9200"
    volumes:
      - nc-elasticsearch-data:/usr/share/elasticsearch/data
    ulimits:
      memlock:
        soft: 65536
        hard: 65536
      nofile:
        soft: 65536
        hard: 65536

  whiteboard:
    image: localhost/nextcloud-full/whiteboard:latest
    pull_policy: never
    container_name: nc-whiteboard
    restart: unless-stopped
    environment:
      - NEXTCLOUD_URL=https://${NC_DOMAIN}
      - JWT_SECRET_KEY=${WHITEBOARD_SECRET}
      - STORAGE_STRATEGY=nextcloud
    ports:
      - "127.0.0.1:3002:3002"
    healthcheck:
      test: ["CMD-SHELL", "node -e 'require(\"net\").createConnection(3002, \"localhost\").on(\"connect\", () => process.exit(0)).on(\"error\", () => process.exit(1))'"]
      interval: 5s
      timeout: 10s
      retries: 3
      start_period: 5s

  euro-office:
    image: ${FULL_EURO_OFFICE_IMAGE}
    container_name: nc-euro-office
    restart: on-failure
    networks: [eurooffice]
    dns: [127.0.0.1]
    cap_drop: [NET_RAW]
    extra_hosts:
      - "${NC_DOMAIN}:${EO_GATEWAY}"
    environment:
      - JWT_ENABLED=true
      - JWT_SECRET=${EUROOFFICE_JWT_SECRET}
      - JWT_HEADER=AuthorizationJwt
      - WOPI_ENABLED=true
      - ALLOW_PRIVATE_IP_ADDRESS=true
      # Trust the certificate Apache serves (self-signed fallback or LE) so DS can
      # fetch storageUrl/WOPI over https://${NC_DOMAIN} instead of curl(60).
      - NODE_EXTRA_CA_CERTS=/etc/ssl/nextcloud/internal-ca.pem
    ports:
      - "127.0.0.1:9980:80"
    volumes:
      - nc-eurooffice-data:/var/lib/euro-office
      - nc-eurooffice-config:/etc/euro-office
      - nc-eurooffice-logs:/var/log/euro-office
      - ${DOCKER_DIR}/shared-fonts/fonts:/usr/share/fonts:ro
      # Hardcoded: SSL_CERT_DIR is not exported to .env, so ${SSL_CERT_DIR} would not resolve.
      - /etc/ssl/nextcloud/internal-ca.pem:/etc/ssl/nextcloud/internal-ca.pem:ro
    healthcheck:
      test: ["CMD", "curl", "-fsS", "http://localhost/healthcheck"]
      interval: 5s
      retries: 5
      start_period: ${FULL_EURO_OFFICE_HEALTH_START_PERIOD}s
      timeout: 10s

  harp:
    image: ${FULL_HARP_IMAGE}
    container_name: appapi-harp
    hostname: appapi-harp
    restart: unless-stopped
    network_mode: host
    environment:
      - HP_SHARED_KEY=${HARP_SHARED_KEY}
      - NC_INSTANCE_URL=https://${NC_DOMAIN}
      - HP_EXAPPS_ADDRESS=127.0.0.1:8780
      - HP_FRP_ADDRESS=127.0.0.1:8782
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
      - harp-certs:/certs

volumes:
  nc-elasticsearch-data:
    name: ${ES_DATA_VOLUME}
  nc-eurooffice-data:
  nc-eurooffice-config:
  nc-eurooffice-logs:
  harp-certs:

networks:
  eurooffice:
    name: nextcloud-full-eurooffice
    external: true
COMPOSEEOF
}

install_eurooffice_base_fonts() {
  substep "Installing Farsi/Arabic fonts for Euro-Office..."
  wait_for_apt
  # List pending service restarts during this font-only APT operation.
  if NEEDRESTART_MODE=l installer_apt_get install -y -qq fonts-noto-core fonts-noto-extra fonts-freefont-ttf >/dev/null 2>&1; then
    ok "Euro-Office fonts installed."
  else
    mark_skip "euro-office-fonts" "Arabic/Farsi fonts not installed - Euro-Office rendering may be incomplete"
  fi
}

download_full_font() {
  local name="$1" url="$2" destination="$3" source
  for source in $(nextcloud_artifact_sources); do
    if [[ "$source" == mirror ]]; then
      nextcloud_mirror_font "$name" "$destination" || continue
    else
      fetch_nextcloud_file "$url" "$destination" 180 16777216 --retry 3 --retry-delay 2 || continue
    fi
    nc_font_magic "$destination" && return 0
  done
  return 1
}

prepare_full_docker_services() {
  info "Preparing Docker service configuration..."

  local RAM_MB ES_HEAP
  RAM_MB=$(free -m | awk '/^Mem:/{print $2}')
  if [ "${RAM_MB}" -lt 1800 ]; then
    warn "Server has ${RAM_MB}MB RAM. Elasticsearch recommends 2GB+. Adjusting heap..."
    ES_HEAP="256m"
  else
    ES_HEAP="512m"
  fi

  migrate_full_watchtower >> "$LOG_DIR/docker-update.log" 2>&1 ||
    die "Could not remove the Full-owned Watchtower. See $LOG_DIR/docker-update.log."
  [[ ! -e "$DOCKER_DIR/.elasticsearch-cutover" && ! -L "$DOCKER_DIR/.elasticsearch-cutover" ]] ||
    die "Recover the staged Elasticsearch upgrade before reinstalling Full."
  local ES_DATA_VOLUME=nextcloud-docker_nc-elasticsearch-data existing_model
  if [[ -f "$DOCKER_DIR/docker-compose.yml" ]]; then
    existing_model=$(docker compose --project-directory "$DOCKER_DIR" -p nextcloud-docker \
      -f "$DOCKER_DIR/docker-compose.yml" config --format json) ||
      die "Could not identify the existing Elasticsearch volume."
    if jq -e '.services | has("elasticsearch")' <<< "$existing_model" >/dev/null; then
      ES_DATA_VOLUME=$(full_elasticsearch_volume_name <<< "$existing_model") ||
        die "Unrecognized existing Elasticsearch volume. Review before reinstalling."
    fi
  fi
  prepare_eurooffice_network || die "Could not apply the Euro-Office network restriction."
  write_full_compose "$ES_HEAP" "$ES_DATA_VOLUME"

  substep "Configuring kernel for Elasticsearch..."
  sysctl -w vm.max_map_count=262144
  grep -q "vm.max_map_count" /etc/sysctl.conf 2>/dev/null \
    || echo "vm.max_map_count=262144" >> /etc/sysctl.conf

  touch "$FULL_IMAGE_WORK/office-compose-ready"
}

readonly FULL_OFFICE_FONT_ROOT="/usr/share/fonts"
FULL_FONT_WORK=""
FULL_FONT_PID=""
readonly -a FULL_OFFICE_FONTS=(
  "Shabnam-Regular.ttf|https://raw.githubusercontent.com/rastikerdar/shabnam-font/5283d80e0118d9d4439b1208e9b912588e563d06/dist/Shabnam.ttf"
  "Shabnam-Bold.ttf|https://raw.githubusercontent.com/rastikerdar/shabnam-font/5283d80e0118d9d4439b1208e9b912588e563d06/dist/Shabnam-Bold.ttf"
  "Sahel-Regular.ttf|https://raw.githubusercontent.com/rastikerdar/sahel-font/81ea305068b028ce311807c574fef50f3d4e2c54/dist/Sahel.ttf"
  "Sahel-Bold.ttf|https://raw.githubusercontent.com/rastikerdar/sahel-font/81ea305068b028ce311807c574fef50f3d4e2c54/dist/Sahel-Bold.ttf"
  "Samim-Regular.ttf|https://raw.githubusercontent.com/rastikerdar/samim-font/ee3ab5791d96818e0311d82e43a4887a059507e4/dist/Samim.ttf"
  "Samim-Bold.ttf|https://raw.githubusercontent.com/rastikerdar/samim-font/ee3ab5791d96818e0311d82e43a4887a059507e4/dist/Samim-Bold.ttf"
  "Tanha.ttf|https://raw.githubusercontent.com/rastikerdar/tanha-font/bd6f121ec33899e5b180c9fbdfff8e0b7bff8b55/dist/Tanha.ttf"
  "Gandom.ttf|https://raw.githubusercontent.com/rastikerdar/gandom-font/71fefea52f5b90616d227ff5c084b34c0e8c5c65/dist/Gandom.ttf"
  "Parastoo-Regular.ttf|https://raw.githubusercontent.com/rastikerdar/parastoo-font/ab17e3b12fe84456c93e2d66e3e28231ae40c2de/dist/Parastoo.ttf"
  "Parastoo-Bold.ttf|https://raw.githubusercontent.com/rastikerdar/parastoo-font/ab17e3b12fe84456c93e2d66e3e28231ae40c2de/dist/Parastoo-Bold.ttf"
  "Nahid.ttf|https://raw.githubusercontent.com/rastikerdar/nahid-font/ddbf092d368bec040d1cd3b1e85a1b68cb8b6291/dist/Nahid.ttf"
  "Nika-Regular.ttf|https://raw.githubusercontent.com/font-store/NikaFont/476b4ab5d2aa2b7466a1141618bd4ffcaf39cdd1/dist/Nika-Regular.ttf"
  "Lalezar.ttf|https://raw.githubusercontent.com/google/fonts/e9678a5385322c63730122ba464765baad83cfd8/ofl/lalezar/Lalezar-Regular.ttf"
  "Vazir-Code.ttf|https://raw.githubusercontent.com/rastikerdar/vazir-code-font/abc484a90c685430c09332c4a6a65b0b1314de1f/dist/Vazir-Code.ttf"
  "IranianSans-Regular.ttf|https://raw.githubusercontent.com/nekofar/iranian-sans-fontface/6ac95d3fe4b9ba216a854eee49013308d9de24ce/fonts/IranianSansRegular.ttf"
  "IranianSans-Bold.ttf|https://raw.githubusercontent.com/nekofar/iranian-sans-fontface/6ac95d3fe4b9ba216a854eee49013308d9de24ce/fonts/IranianSansBold.ttf"
)

download_full_office_fonts() {
  local cached="$FULL_OFFICE_FONT_ROOT/truetype/nc-persian"
  local persian="$FULL_FONT_WORK/nc-persian"
  local entry name url pid
  local -a pids=()

  for entry in "${FULL_OFFICE_FONTS[@]}"; do
    name="${entry%%|*}"
    url="${entry#*|}"
    [[ ! -s "$cached/$name" ]] || continue
    (
      if download_full_font "$name" "$url" "$persian/$name.part"; then
        mv -T -- "$persian/$name.part" "$persian/$name"
      fi
    ) &
    pids+=("$!")
  done

  if [[ ! -s "$cached/Estedad-Regular.ttf" ]]; then
    install_verified_font_archive \
      'https://github.com/aminabedi68/Estedad/releases/download/8.5/Estedad-v8.5.zip' \
      'e780f2c9527e9d9f673b61f1e093c17d6e217c1e4be15a957bb287e13344728e' \
      'Statics/ttf' "$persian" &
    pids+=("$!")
  fi

  install_verified_font_archive \
    'https://github.com/rastikerdar/vazirmatn/releases/download/v33.003/vazirmatn-v33.003.zip' \
    '0a9afd41967e6f57096a56a181a23f81a2b999b62f1f2a4e4b26736580854fdb' \
    'fonts/ttf' "$FULL_FONT_WORK/vazirmatn" &
  pids+=("$!")

  for pid in "${pids[@]}"; do wait "$pid" || true; done
}

start_full_office_font_job() {
  ensure_full_docker_workspace
  FULL_FONT_WORK=$(mktemp -d "$LOG_DIR/office-fonts.XXXXXXXX") ||
    die "Could not create the office font download directory."
  mkdir -m 0700 -- "$FULL_FONT_WORK/nc-persian" "$FULL_FONT_WORK/vazirmatn"
  substep "Preparing Euro-Office fonts in the background..."
  nextcloud_without_locks run_full_office_font_job &
  FULL_FONT_PID=$!
}

run_full_office_font_job() {
  local item download_pid
  download_full_office_fonts >> "$LOG_DIR/persian-fonts.log" 2>&1 &
  download_pid=$!
  trap 'kill "$download_pid" 2>/dev/null || true; exit 1' TERM INT

  # Only the parent owns the installer summary. Transfer the worker's results
  # after the font files are in the bind-mount directory.
  local -a COMPONENT_OK=() COMPONENT_FAILED=() COMPONENT_SKIPPED=()
  if ! wait_for_full_image_gate office-apt-ready; then
    kill "$download_pid" 2>/dev/null || true
    wait "$download_pid" 2>/dev/null || true
    return 1
  fi
  install_eurooffice_base_fonts
  wait "$download_pid" || warn "Some font downloads did not complete."
  trap - TERM INT
  prepare_full_office_fonts
  {
    for item in "${COMPONENT_OK[@]}"; do printf 'ok:%s\n' "$item"; done
    for item in "${COMPONENT_FAILED[@]}"; do printf 'fail:%s\n' "$item"; done
    for item in "${COMPONENT_SKIPPED[@]}"; do printf 'skip:%s\n' "$item"; done
  } > "$FULL_FONT_WORK/components"
  touch "$FULL_IMAGE_WORK/office-fonts-ready"
}

finish_full_office_font_job() {
  local item
  wait_or_die FULL_FONT_PID "Euro-Office font preparation" persian-fonts.log
  while IFS= read -r item; do
    case "$item" in
      ok:*) COMPONENT_OK+=("${item#*:}") ;;
      fail:*) COMPONENT_FAILED+=("${item#*:}") ;;
      skip:*) COMPONENT_SKIPPED+=("${item#*:}") ;;
    esac
  done < "$FULL_FONT_WORK/components"
  clean_full_office_font_job
}

clean_full_office_font_job() {
  if [[ -n "$FULL_FONT_PID" ]]; then
    local running
    running=$(jobs -pr)
    if [[ $'\n'"$running"$'\n' == *$'\n'"$FULL_FONT_PID"$'\n'* ]]; then
      kill "$FULL_FONT_PID" 2>/dev/null || true
    fi
    wait "$FULL_FONT_PID" 2>/dev/null || true
    FULL_FONT_PID=""
  fi
  if [[ -n "$FULL_FONT_WORK" ]]; then
    rm -rf -- "$FULL_FONT_WORK"
    FULL_FONT_WORK=""
  fi
}

publish_full_font_family() {
  local source="$FULL_FONT_WORK/$1" target="$FULL_OFFICE_FONT_ROOT/truetype/$1"
  local -a fonts=("$source/"*.ttf)
  [[ -f "${fonts[0]:-}" ]] || return 1
  install -d -m 0755 -- "$target" &&
    install -m 0644 -t "$target" -- "${fonts[@]}"
}

prepare_full_office_fonts() {
  if publish_full_font_family vazirmatn; then
    mark_ok "font:vazirmatn" "Vazirmatn font installed"
  else
    mark_skip "font:vazirmatn" "Vazirmatn download, verification or installation failed"
  fi
  publish_full_font_family nc-persian || true

  fc-cache -f >/dev/null 2>&1 || true
  mkdir -p "$DOCKER_DIR/shared-fonts/fonts"
  cp -r "$FULL_OFFICE_FONT_ROOT/"* "$DOCKER_DIR/shared-fonts/fonts/" 2>/dev/null || true

  local entry
  local -a missing=()
  for entry in "${FULL_OFFICE_FONTS[@]}" Estedad-Regular.ttf; do
    [[ -s "$DOCKER_DIR/shared-fonts/fonts/truetype/nc-persian/${entry%%|*}" ]] ||
      missing+=("${entry%%|*}")
  done
  if (( ${#missing[@]} == 0 )); then
    mark_ok "font:persian" "12 additional Persian font families ready"
  else
    mark_fail "font:persian" "Persian fonts unavailable: ${missing[*]} (non-critical)"
  fi

}

finish_full_docker_services() {
  local service result pid progressed
  local -a pending=("${FULL_DOCKER_SERVICES[@]}") remaining=()
  local pull_log="$LOG_DIR/docker-pull.log"
  : > "$pull_log"

  while (( ${#pending[@]} )); do
    progressed=false
    remaining=()
    for service in "${pending[@]}"; do
      pid="${FULL_IMAGE_PIDS[$service]}"
      if kill -0 "$pid" 2>/dev/null; then
        remaining+=("$service")
        continue
      fi
      progressed=true
      cat "$FULL_IMAGE_WORK/$service.log" >> "$pull_log"
      result=$(read_full_image_result "$service")
      if wait "$pid"; then
        DOCKER_AVAILABLE_SERVICES+=("$service")
        if [[ "$result" == local ]]; then
          mark_ok "image:$service" "Pull failed, using local image: $service"
        else
          mark_ok "image:$service" "Image ready: $service"
        fi
        mark_ok "start:$service" "Docker service started: $service"
        install_container_apps "$service"
      else
        DOCKER_FAILED_SERVICES+=("$service")
        case "$result" in
          recovery) mark_fail "image:$service" "Elasticsearch needs patch recovery before starting." ;;
          local|ok) mark_fail "start:$service" "Docker service did not start: $service (see $pull_log)" ;;
          *) mark_fail "image:$service" "Image unavailable, service skipped: $service (see $pull_log)" ;;
        esac
      fi
      unset 'FULL_IMAGE_PIDS[$service]'
    done
    pending=("${remaining[@]}")
    if ! $progressed && (( ${#pending[@]} )); then sleep 0.25; fi
  done
}

# Report final Docker health without making an aggregate health state a startup gate.
report_compose_health() {
  local svc
  local -a containers=()
  for svc in "${DOCKER_AVAILABLE_SERVICES[@]}"; do
    case "$svc" in
      whiteboard|euro-office) containers+=("nc-$svc") ;;
    esac
  done
  (( ${#containers[@]} )) || return 0
  substep "Final Docker health:"
  timeout 5s docker inspect --format '{{.Name}} state={{.State.Status}} health={{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' \
    "${containers[@]}" || warn "Could not read the final Docker health status."
}

docker_svc_available() {
  local name="$1"
  if [[ ${#DOCKER_AVAILABLE_SERVICES[@]} -gt 0 || ${#DOCKER_FAILED_SERVICES[@]} -gt 0 ]]; then
    if [[ " ${DOCKER_AVAILABLE_SERVICES[*]:-} " == *" ${name} "* ]]; then
      return 0
    fi
    if [[ " ${DOCKER_FAILED_SERVICES[*]:-} " == *" ${name} "* ]]; then
      return 1
    fi
  fi
  if [[ "$name" == harp ]]; then name=appapi-harp; else name="nc-$name"; fi
  docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq -- "$name"
}

install_container_apps() {
  local service="$1" app
  docker_svc_available "$service" || return 0
  case "$service" in
    elasticsearch)
      for app in fulltextsearch fulltextsearch_elasticsearch files_fulltextsearch; do
        install_or_enable_app "$app" "App ready: $app" "FTS app failed: $app"
      done ;;
    whiteboard) install_or_enable_app whiteboard "App ready: whiteboard" "Whiteboard app failed." ;;
    harp) install_or_enable_app app_api "App ready: app_api" "AppAPI app failed." ;;
  esac
}

set_app_config() {
  local app="$1" key="$2" value="$3"
  local -a app_occ=(nextcloud_without_locks runuser -u www-data -- "/usr/bin/php$PHP_VER" "$NCWWW_DIR/occ")
  local -a privacy=()
  [[ "$key" != jwt_secret_key ]] || privacy=(--sensitive)
  full_occ_private config:app:set "$app" "$key" "${privacy[@]}" --value="$value" > /dev/null 2>> "${LOG_DIR}/app-install.log" || true

  local current
  current=$("${app_occ[@]}" config:app:get "$app" "$key" 2>/dev/null || true)
  if [[ "$current" == "$value" ]]; then
    return 0
  fi

  substep "occ no-op for ${app}.${key}; writing to database..."
  local esc_value esc_key
  esc_value=${value//\'/\'\'}
  esc_key=${key//\'/\'\'}

  nextcloud_without_locks sudo -u postgres psql -d "${NC_DB}" -q <<< \
    "INSERT INTO oc_appconfig (appid, configkey, configvalue)
     VALUES ('${app}','${esc_key}','${esc_value}')
     ON CONFLICT (appid, configkey) DO UPDATE SET configvalue = EXCLUDED.configvalue;" \
    > /dev/null 2>&1 || true

  systemctl restart "php${PHP_VER}-fpm" 2>/dev/null || true
  sleep 1

  current=$("${app_occ[@]}" config:app:get "$app" "$key" 2>/dev/null || true)
  if [[ "$current" == "$value" ]]; then
    ok "${app}.${key} persisted."
  else
    warn "Failed to persist ${app}.${key}"
    return 1
  fi
}

migrate_full_watchtower() (
  local file="$DOCKER_DIR/docker-compose.yml" staged="" model expected candidate containers
  local -a compose=(docker compose --project-directory "$DOCKER_DIR" -p nextcloud-docker)
  [[ -d "$DOCKER_DIR" && ! -L "$DOCKER_DIR" && "$(stat -c '%u:%a' "$DOCKER_DIR")" == 0:700 ]] ||
    return 1
  trap '[[ -z "$staged" ]] || rm -f -- "$staged"' EXIT

  if [[ -e "$file" || -L "$file" ]]; then
    [[ -f "$file" && ! -L "$file" &&
       "$(stat -c '%u:%a' "$file")" =~ ^0:6(00|40|44)$ ]] || return 1
    model=$("${compose[@]}" -f "$file" config --format json) || return 1
    if jq -e '.services | has("watchtower")' <<< "$model" >/dev/null; then
      jq -e '.services.watchtower.image | test("^(docker[.]io/)?containrrr/watchtower:")' \
        <<< "$model" >/dev/null || return 1
      staged=$(mktemp "$DOCKER_DIR/.compose-without-watchtower.XXXXXXXX") || return 1
      awk '
        /^  watchtower:[[:space:]]*$/ { skip=1; next }
        /^[^[:space:]]/ || /^  [^[:space:]]/ { skip=0 }
        !skip { print }
      ' "$file" > "$staged" || return 1
      expected=$(jq -cS 'del(.services.watchtower)' <<< "$model") || return 1
      candidate=$("${compose[@]}" -f "$staged" config --format json | jq -cS .) || return 1
      [[ "$candidate" == "$expected" ]] || return 1
    fi
  fi

  # Compose labels let us retire only Full's watcher, including a previous orphan.
  containers=$(docker ps -aq --filter label=com.docker.compose.project=nextcloud-docker \
    --filter label=com.docker.compose.service=watchtower) || return 1
  if [[ -n "$containers" ]]; then
    local -a ids
    mapfile -t ids <<< "$containers"
    docker stop --time 15 "${ids[@]}" || return 1
    docker rm "${ids[@]}" || return 1
  fi
  if [[ -n "$staged" ]]; then
    mv -fT -- "$staged" "$file" || return 1
  fi
)

migrate_full_image_aliases() (
  local file="$DOCKER_DIR/docker-compose.yml" service source target id image running work model
  [[ -e "$file" || -L "$file" ]] || return 0
  [[ -d "$DOCKER_DIR" && ! -L "$DOCKER_DIR" && -f "$file" && ! -L "$file" &&
     "$(stat -c '%u:%a' -- "$DOCKER_DIR")" == 0:700 && "$(stat -c '%u' -- "$file")" == 0 ]] || return 1
  local -a compose=(docker compose --project-directory "$DOCKER_DIR" -p nextcloud-docker -f "$file")
  local -a changed=() restart=()

  model=$("${compose[@]}" config --format json) || return 1
  for service in elasticsearch whiteboard; do
    source=$(jq -r --arg service "$service" '.services[$service].image // empty' <<< "$model") || return 1
    case "$service:$source" in
      elasticsearch:docker.io/library/elasticsearch:9.5.3|whiteboard:ghcr.io/nextcloud-releases/whiteboard:release) ;;
      *) continue ;;
    esac
    target=$(full_alias_image "$service") || return 1
    id=$("${compose[@]}" ps -aq "$service") || return 1
    if [[ -n "$id" ]]; then
      [[ "$id" =~ ^[a-f0-9]+$ ]] || return 1
      image=$(docker inspect --format '{{.Image}}' "$id") || return 1
      docker image tag "$image" "$target" || return 1
      running=$(docker inspect --format '{{.State.Running}}' "$id") || return 1
      if [[ "$running" == true ]]; then restart+=("$service"); fi
    fi
    changed+=("$service")
  done
  (( ${#changed[@]} > 0 )) || return 0

  work=$(mktemp -d "$DOCKER_DIR/.image-migration.XXXXXXXX") || return 1
  trap 'rm -rf -- "$work"' EXIT
  cp -p -- "$file" "$work/original.yml" || return 1
  awk -v names=" ${changed[*]} " '
    /^  [a-z-]+:$/ {active=index(names, " " substr($1, 1, length($1)-1) " ")}
    /^[^ ]/ {active=0}
    active && /^    image:/ {
      print "    image: localhost/nextcloud-full/" (index($0, "elasticsearch") ? "elasticsearch" : "whiteboard") ":latest"
      print "    pull_policy: never"
      next
    }
    active && /^      com.centurylinklabs.watchtower.enable: "true"$/ {sub(/true/, "false")}
    {print}
  ' "$file" > "$work/candidate.yml" || return 1
  docker compose --project-directory "$DOCKER_DIR" -p nextcloud-docker -f "$work/candidate.yml" config --quiet ||
    return 1
  write_runtime_file "$file" 0600 < "$work/candidate.yml" || return 1
  if (( ${#restart[@]} == 0 )) ||
     "${compose[@]}" up -d --no-deps --pull never --wait --wait-timeout 120 "${restart[@]}"; then
    return 0
  fi
  mv -fT -- "$work/original.yml" "$file" || return 1
  "${compose[@]}" up -d --no-deps --pull never "${restart[@]}" || return 1
  return 1
)

# Probe services concurrently and apply Nextcloud settings in the installer process.

full_local_service_http_ready() {
  local url="$1" expected="$2" grep_mode="$3"
  shift 3
  curl --noproxy '*' -fsS --max-time 4 "$@" "$url" 2>/dev/null |
    grep "$grep_mode" -- "$expected" >/dev/null
}

probe_full_docker_service() {
  case "$1" in
    imaginary)
      wait_for_full_service full_container_may_start nc-imaginary full_local_service_http_ready \
        http://127.0.0.1:9000/health 'uptime|OK' -E ;;
    elasticsearch)
      wait_for_full_service full_container_may_start nc-elasticsearch full_elasticsearch_healthy \
        2>> "$LOG_DIR/docker-update.log" ;;
    whiteboard)
      wait_for_full_service full_container_may_start nc-whiteboard full_local_service_http_ready \
        http://127.0.0.1:3002/ 'whiteboard' -Ei ;;
    euro-office)
      wait_for_full_service full_container_may_start nc-euro-office full_local_service_http_ready \
        http://127.0.0.1:9980/healthcheck '^true[[:space:]]*$' -Ei ;;
    harp)
      wait_for_full_service full_container_may_start appapi-harp full_local_service_http_ready \
        http://127.0.0.1:8780/ 'not found|harp|ok' -Ei --no-fail ;;
  esac
}

run_full_docker_probe() {
  local service="$1" start="$SECONDS" status path="$FULL_IMAGE_WORK/$1.readiness"
  if ! docker_svc_available "$service"; then
    status=unavailable
  elif probe_full_docker_service "$service"; then
    status=ready
  else
    status=not-ready
  fi
  printf '%s\t%d\n' "$status" "$((SECONDS - start))" > "$path.part" &&
    mv -T -- "$path.part" "$path"
}

configure_full_imaginary() {
  case "$1" in
    unavailable) mark_skip "cfg:imaginary" "Imaginary image/service unavailable - preview provider not configured"; return ;;
    not-ready) mark_fail "cfg:imaginary" "Imaginary stopped or became unavailable before it was ready (non-critical)"; return ;;
  esac
  if $OCC config:system:set enabledPreviewProviders 0 --value="OC\\Preview\\Imaginary" 2>/dev/null \
    && $OCC config:system:set preview_imaginary_url --value="http://127.0.0.1:9000" 2>/dev/null \
    && $OCC config:system:set preview_max_x --value="2048" --type=integer 2>/dev/null \
    && $OCC config:system:set preview_max_y --value="2048" --type=integer 2>/dev/null; then
    mark_ok "cfg:imaginary" "Imaginary configured for previews"
  else
    mark_fail "cfg:imaginary" "Imaginary up but occ config failed (non-critical)"
  fi
}

configure_full_elasticsearch() {
  if [[ "$1" == unavailable ]]; then
    mark_skip "cfg:elasticsearch" "Elasticsearch unavailable - Full Text Search apps skipped"
    mark_skip "app:fulltextsearch" "fulltextsearch (depends on Elasticsearch)"
    mark_skip "app:fulltextsearch_elasticsearch" "fulltextsearch_elasticsearch"
    mark_skip "app:files_fulltextsearch" "files_fulltextsearch"
    return
  elif [[ "$1" == not-ready ]]; then
    mark_fail "cfg:elasticsearch" "Elasticsearch stopped or became unavailable before it was healthy - FTS not configured"
    mark_skip "app:fulltextsearch" "fulltextsearch (ES not healthy)"
    mark_skip "app:fulltextsearch_elasticsearch" "fulltextsearch_elasticsearch (ES not healthy)"
    mark_skip "app:files_fulltextsearch" "files_fulltextsearch (ES not healthy)"
    return
  fi

  if $OCC fulltextsearch:configure \
    '{"search_platform":"OCA\\FullTextSearch_Elasticsearch\\Platform\\ElasticSearchPlatform"}' \
    >> "${LOG_DIR}/app-install.log" 2>&1; then
    mark_ok "cfg:fts-platform" "fulltextsearch search_platform configured"
  else
    mark_fail "cfg:fts-platform" "fulltextsearch:configure failed (see app-install.log)"
  fi

  full_occ_private config:app:set fulltextsearch_elasticsearch elastic_host --sensitive \
    --value="http://elastic:${ELASTIC_PASSWORD}@127.0.0.1:9200" \
    > /dev/null 2>> "${LOG_DIR}/app-install.log" || true
  $OCC config:app:set fulltextsearch_elasticsearch elastic_index \
    --value="nextcloud" \
    >> "${LOG_DIR}/app-install.log" 2>&1 || true
  $OCC config:app:set fulltextsearch_elasticsearch elastic_user \
    --value="elastic" \
    >> "${LOG_DIR}/app-install.log" 2>&1 || true
  full_occ_private config:app:set fulltextsearch_elasticsearch elastic_password --sensitive \
    --value="${ELASTIC_PASSWORD}" \
    > /dev/null 2>> "${LOG_DIR}/app-install.log" || true

  local fts_platform
  fts_platform=$($OCC fulltextsearch:configure 2>/dev/null | grep -o '"search_platform"[^,]*' || true)
  if echo "$fts_platform" | grep -q "ElasticSearchPlatform"; then
    mark_ok "cfg:fts-verify" "Full Text Search platform verified"
  else
    mark_fail "cfg:fts-verify" "fulltextsearch search_platform not set; see ${LOG_DIR}/app-install.log"
  fi

  if $OCC fulltextsearch:test >> "${LOG_DIR}/app-install.log" 2>&1; then
    mark_ok "cfg:fts-test" "fulltextsearch:test passed"
  else
    mark_fail "cfg:fts-test" "fulltextsearch:test failed (non-critical)"
  fi
}

configure_full_whiteboard() {
  if [[ "$1" == unavailable ]]; then
    mark_skip "cfg:whiteboard" "Whiteboard image/service unavailable"
    mark_skip "app:whiteboard" "whiteboard app (depends on Whiteboard service)"
    return
  elif [[ "$1" == not-ready ]]; then
    mark_fail "cfg:whiteboard" "Whiteboard stopped or became unavailable before it returned the expected HTTP response on port 3002."
    mark_skip "app:whiteboard" "whiteboard app (service not reachable)"
    return
  fi
  local wb_cfg_ok=true
  set_app_config whiteboard collabBackendUrl "https://${NC_DOMAIN}" || wb_cfg_ok=false
  set_app_config whiteboard jwt_secret_key "${WHITEBOARD_SECRET}" || wb_cfg_ok=false
  if $wb_cfg_ok; then
    mark_ok "cfg:whiteboard" "Whiteboard configured"
  else
    mark_fail "cfg:whiteboard" "Whiteboard partially configured (JWT/backend keys)"
  fi
}

configure_full_euro_office() {
  case "$1" in
    unavailable) mark_skip "cfg:euro-office" "Euro-Office image/service unavailable"; return ;;
    not-ready) mark_fail "cfg:euro-office" "Euro-Office stopped or became unavailable before its health endpoint was ready."; return ;;
  esac
  local eo_cfg_ok=true
  $OCC config:app:set eurooffice DocumentServerUrl --value="https://${NC_DOMAIN}/eurooffice/" || eo_cfg_ok=false
  $OCC config:app:set eurooffice DocumentServerInternalUrl --value="http://127.0.0.1:9980/" || eo_cfg_ok=false
  $OCC config:app:set eurooffice storageUrl --value="https://${NC_DOMAIN}" || eo_cfg_ok=false
  full_occ_private config:app:set eurooffice jwt_secret --sensitive --value="${EUROOFFICE_JWT_SECRET}" > /dev/null 2>&1 || eo_cfg_ok=false
  $OCC config:app:set eurooffice jwt_header --value="AuthorizationJwt" || eo_cfg_ok=false

  if docker exec nc-euro-office getent hosts "${NC_DOMAIN}" 2>/dev/null | grep -q "^127\."; then
    warn "Euro-Office resolves ${NC_DOMAIN} to 127.0.0.1; recreating with extra_hosts..."
    docker compose -f "${DOCKER_DIR}/docker-compose.yml" up -d --force-recreate euro-office || true
    sleep 2
  fi
  if $eo_cfg_ok; then
    if full_validate_eurooffice_templates "$NCWWW_DIR" "/usr/bin/php${PHP_VER}" >> "$LOG_DIR/app-install.log" 2>&1; then
      mark_ok "cfg:euro-office" "Euro-Office Document Server connection verified"
    else
      mark_fail "cfg:euro-office" "Euro-Office connection verification failed (see app-install.log)"
    fi
  else
    mark_fail "cfg:euro-office" "Euro-Office up but occ config partially failed"
  fi
}

configure_full_harp() {
  if [[ "$1" != ready ]]; then
    mark_skip "cfg:harp" "HaRP unavailable - AppAPI not registered"
    mark_skip "app:app_api" "app_api (no AppAPI daemon)"
    return
  fi
  if full_occ_private app_api:daemon:register \
    --net=host \
    --set-default \
    --harp \
    --harp_frp_address '127.0.0.1:8782' \
    --harp_shared_key "${HARP_SHARED_KEY}" \
    harp_local "HaRP Proxy (Host)" docker-install \
    http "127.0.0.1:8780" "https://${NC_DOMAIN}" >> "${LOG_DIR}/app-install.log" 2>&1; then
    mark_ok "cfg:harp" "AppAPI configured with HaRP"
  else
    mark_fail "cfg:harp" "AppAPI HaRP daemon register failed (non-critical)"
  fi
}

configure_docker_services() {
  OCC="nextcloud_without_locks setpriv --reuid=www-data --regid=www-data --init-groups /usr/bin/php${PHP_VER} ${NCWWW_DIR}/occ"
  local service pid status probe_seconds config_start config_result failures_before progressed
  local timing="$LOG_DIR/docker-service-timing.tsv"
  if ! printf 'service\tprobe_result\tprobe_seconds\tconfig_result\tconfig_seconds\n' |
    write_runtime_file "$timing" 0600; then
    warn "Could not create the Docker service timing log."
    timing=""
  fi

  info "Checking Docker services in parallel..."
  for service in "${FULL_DOCKER_SERVICES[@]}"; do
    nextcloud_without_locks run_full_docker_probe "$service" &
    FULL_READINESS_PIDS[$service]=$!
  done

  # Only the parent applies OCC and database changes. A slow probe leaves this
  # loop free to apply settings for any other service that has reported readiness.
  while (( ${#FULL_READINESS_PIDS[@]} )); do
    progressed=false
    for service in "${!FULL_READINESS_PIDS[@]}"; do
      pid="${FULL_READINESS_PIDS[$service]}"
      if kill -0 "$pid" 2>/dev/null; then continue; fi
      progressed=true
      if ! wait "$pid" ||
        ! IFS=$'\t' read -r status probe_seconds < "$FULL_IMAGE_WORK/$service.readiness"; then
        status=not-ready
        probe_seconds=unknown
      fi
      unset 'FULL_READINESS_PIDS[$service]'

      config_start="$SECONDS"
      failures_before=${#COMPONENT_FAILED[@]}
      "configure_full_${service//-/_}" "$status"
      if (( ${#COMPONENT_FAILED[@]} > failures_before )); then
        config_result=failed
      elif [[ "$status" == ready ]]; then
        config_result=ok
      else
        config_result=skipped
      fi
      if [[ -n "$timing" ]] &&
        ! printf '%s\t%s\t%s\t%s\t%d\n' "$service" "$status" "$probe_seconds" "$config_result" \
          "$((SECONDS - config_start))" >> "$timing"; then
        warn "Could not write the Docker service timing log."
        timing=""
      fi
    done
    if ! $progressed && (( ${#FULL_READINESS_PIDS[@]} )); then sleep 0.25; fi
  done
}

configure_client_push() {
  info "Configuring notify_push..."

  local arch push_bin
  arch=$(uname -m)
  case "$arch" in
    x86_64)        push_bin="${NCWWW_DIR}/apps/notify_push/bin/x86_64/notify_push" ;;
    aarch64|arm64) push_bin="${NCWWW_DIR}/apps/notify_push/bin/aarch64/notify_push" ;;
    *)             push_bin="" ;;
  esac

  set_env_kv PUSH_OK false
  if [[ -n "$push_bin" && -f "$push_bin" && -x "$push_bin" &&
        "$(realpath -e -- "$push_bin")" == "$push_bin" ]]; then

    render_notify_push_unit "${NC_DOMAIN}" "$push_bin" > /etc/systemd/system/notify_push.service

    systemctl daemon-reload
    systemctl enable --now notify_push
    wait_for_full_service full_systemd_service_may_start notify_push port_is_listening 7867 || true

    local -a occ=(nextcloud_without_locks setpriv --reuid=www-data --regid=www-data --init-groups "/usr/bin/php${PHP_VER}" "${NCWWW_DIR}/occ")
    local attempt
    for attempt in 1 2; do
      if {
        full_notify_push_web_ready "$NC_DOMAIN" &&
        "${occ[@]}" notify_push:setup "https://${NC_DOMAIN}/push" &&
        systemctl restart notify_push &&
        wait_for_full_service full_systemd_service_may_start notify_push port_is_listening 7867 &&
        "${occ[@]}" notify_push:self-test
      } >> "${LOG_DIR}/notify_push.log" 2>&1; then
        set_env_kv PUSH_OK true
        ok "notify_push self-test passed."
        return 0
      fi
      if (( attempt == 1 )); then sleep 3; fi
    done
    mark_skip notify_push "Notify Push setup will be retried by scheduled maintenance. See notify_push.log."
  fi
}

write_full_nats_config() {
  local config="$1" token="$2"
  [[ "$token" =~ ^[A-Za-z0-9]+$ ]] || return 1
  printf 'authorization { token: "%s" }\n' "$token" | write_runtime_file "$config" 0644
}

start_talk_signaling() {
  info "Configuring Talk HPB (Signaling, Docker ${HPB_IMAGE})..."

  SIGNALING_SECRET="${SIGNALING_SECRET:-$(openssl rand -hex 32)}"

  local hashkey blockkey internal_secret mcu_url="${NC_TALK_MCU_URL:-}" mcu_config=""
  hashkey="$(openssl rand -hex 32)"
  blockkey="$(openssl rand -hex 16)"
  internal_secret="${INTERNAL_SECRET:-$(openssl rand -hex 32)}"

  if [[ -n "$mcu_url" ]]; then
    if [[ ! "$mcu_url" =~ ^wss?://[^[:space:]]+$ ]]; then
      mark_fail "hpb-mcu" "Invalid NC_TALK_MCU_URL."
      return 0
    fi
    printf -v mcu_config '\n[mcu]\ntype = janus\nurl = %s' "$mcu_url"
  fi
  install -d -m 0700 "$HPB_DIR" "$HPB_DIR/config"

  write_full_nats_config "$HPB_DIR/config/nats.conf" "$internal_secret" ||
    die "Could not configure authenticated NATS."
  write_runtime_file "${HPB_DIR}/docker-compose.yml" 0600 <<COMPOSEEOF
services:
  nats:
    image: ${FULL_NATS_IMAGE}
    command: ["--config", "/etc/nats/full.conf"]
    volumes:
      - ${HPB_DIR}/config/nats.conf:/etc/nats/full.conf:ro
    restart: unless-stopped
    ports:
      - "127.0.0.1:4222:4222"

  signaling:
    image: ${HPB_IMAGE}
    network_mode: host
    depends_on:
      - nats
    volumes:
      - ${HPB_DIR}/config/server.conf:/config/server.conf:ro
    environment:
      - CONFIG_FILE=/config/server.conf
    restart: unless-stopped
COMPOSEEOF

  write_runtime_file "${HPB_DIR}/config/server.conf" 0600 <<SIGCONF
[http]
listen = 127.0.0.1:8081

[nats]
url = nats://${internal_secret}@127.0.0.1:4222

[sessions]
hashkey = ${hashkey}
blockkey = ${blockkey}

[clients]
internalsecret = ${internal_secret}

[backend]
backendtype = static
backends = nextcloud
allowall = false

[nextcloud]
url = https://${NC_DOMAIN}
secret = ${SIGNALING_SECRET}
skipverify = false
${mcu_config}
SIGCONF
  local hpb_compose="${HPB_DIR}/docker-compose.yml"
  local hpb_pull_log="${LOG_DIR}/hpb.log"
  if ! hpb_image_available nats; then
    mark_fail "hpb" "Talk HPB skipped: NATS image unavailable. See $hpb_pull_log."
    return 0
  fi

  if docker compose -f "${hpb_compose}" up -d --pull never nats >> "${hpb_pull_log}" 2>&1; then
    HPB_START_NATS="started"
    mark_ok "start:hpb-nats" "HPB NATS started"
    local nats_cid=""
    nats_cid="$(docker compose -f "${hpb_compose}" ps -a -q nats 2>/dev/null || true)"
    if [[ -n "$nats_cid" ]] &&
      wait_for_full_service full_container_may_start "$nats_cid" full_nats_authenticated "$internal_secret"; then
      mark_ok "health:hpb-nats" "HPB NATS running (health)"
    else
      mark_fail "health:hpb-nats" "HPB NATS did not accept its configured token"
      mark_fail "hpb" "Talk HPB skipped (NATS unavailable)"
      return 0
    fi
  else
    HPB_START_NATS="failed"
    mark_fail "start:hpb-nats" "HPB NATS failed to start"
    mark_fail "hpb" "Talk HPB skipped (NATS unavailable)"
    return 0
  fi

  if ! hpb_image_available signaling; then
    mark_fail "hpb" "Talk HPB skipped: Signaling image unavailable. See $hpb_pull_log."
    return 0
  fi
  if ! full_set_hpb_config_permissions "$HPB_IMAGE" "$HPB_DIR/config/server.conf" >> "$hpb_pull_log" 2>&1; then
    mark_fail "hpb" "Could not set signaling configuration permissions. Talk will use internal signaling."
    return 0
  fi

  if docker compose -f "${hpb_compose}" up -d --no-deps --pull never signaling >> "${hpb_pull_log}" 2>&1; then
    HPB_START_SIGNALING="started"
    mark_ok "start:hpb-signaling" "HPB signaling started"
  else
    HPB_START_SIGNALING="failed"
    mark_fail "start:hpb-signaling" "HPB signaling failed to start"
    mark_fail "hpb" "Talk HPB skipped (signaling unavailable)"
    return 0
  fi

  substep "Waiting for signaling on :8081..."
  local signaling_cid signaling_version
  signaling_cid=$(docker compose -f "$hpb_compose" ps -a -q signaling 2>/dev/null || true)
  if [[ -z "$signaling_cid" ]] || ! signaling_version=$(wait_for_full_service full_container_may_start "$signaling_cid" \
    full_signaling_version 2>> "$hpb_pull_log"); then
    warn "Signaling stopped before it became ready. See: docker logs (signaling container)"
    HPB_RUNTIME="not-ready"
    mark_fail "hpb" "Talk HPB signaling not ready (non-critical)"
    return 0
  fi
  HPB_RUNTIME="ready"
  mark_ok "hpb-ready" "Signaling ready: $signaling_version"
}

full_signaling_version() {
  curl --noproxy '*' -fsS --max-time 2 http://127.0.0.1:8081/api/v1/welcome |
    jq -er '.version | strings | select(length > 0)'
}

hpb_image_available() {
  local service="$1" result
  result=$(read_full_image_result "$service")
  cat "$FULL_IMAGE_WORK/$service.log" >> "$LOG_DIR/hpb.log"
  printf -v "HPB_PULL_${service^^}" '%s' "$result"
  case "$result" in
    ok) mark_ok "image:hpb-$service" "HPB image ready: $service" ;;
    local) mark_ok "image:hpb-$service" "HPB pull failed, using local image: $service" ;;
    *) warn "HPB image unavailable: $service"; return 1 ;;
  esac
}

start_talk_hpb_job() {
  (
    local item
    COMPONENT_OK=()
    COMPONENT_FAILED=()
    COMPONENT_SKIPPED=()
    start_talk_signaling
    {
      printf '%s\n' "$HPB_PULL_NATS" "$HPB_PULL_SIGNALING" "$HPB_START_NATS" "$HPB_START_SIGNALING" "$HPB_RUNTIME"
      for item in "${COMPONENT_OK[@]}"; do printf 'ok:%s\n' "$item"; done
      for item in "${COMPONENT_FAILED[@]}"; do printf 'fail:%s\n' "$item"; done
      for item in "${COMPONENT_SKIPPED[@]}"; do printf 'skip:%s\n' "$item"; done
    } > "$FULL_IMAGE_WORK/hpb.state"
  ) 7>&- 8>&- 9>&- &
  FULL_HPB_PID=$!
}

finish_talk_hpb_job() {
  local -a state=()
  local item started=false
  if wait "$FULL_HPB_PID"; then started=true; fi
  FULL_HPB_PID=""
  if ! $started || ! mapfile -t state < "$FULL_IMAGE_WORK/hpb.state" || (( ${#state[@]} < 5 )); then
    mark_fail hpb "Talk HPB setup failed; see $LOG_DIR/hpb.log."
    set_env_kv HPB_OK false
    return
  fi

  HPB_PULL_NATS="${state[0]}"
  HPB_PULL_SIGNALING="${state[1]}"
  HPB_START_NATS="${state[2]}"
  HPB_START_SIGNALING="${state[3]}"
  HPB_RUNTIME="${state[4]}"
  for item in "${state[@]:5}"; do
    case "$item" in
      ok:*) COMPONENT_OK+=("${item#*:}") ;;
      fail:*) COMPONENT_FAILED+=("${item#*:}") ;;
      skip:*) COMPONENT_SKIPPED+=("${item#*:}") ;;
    esac
  done

  if [[ "$HPB_RUNTIME" != ready ]]; then
    set_env_kv HPB_OK false
  elif full_sync_talk_hpb && [[ "$(existing_install_value HPB_OK)" == true ]]; then
    mark_ok hpb "Talk HPB registered with verified TLS."
  else
    mark_skip hpb "Talk is using internal signaling or a custom backend."
  fi
}

repair_full_hpb_configuration() {
  local conf="$HPB_DIR/config/server.conf" compose_file="$HPB_DIR/docker-compose.yml"
  local image previous current cid restart=false
  [[ -e "$conf" || -L "$conf" ]] || return 0
  [[ ! -L "$HPB_DIR" && ! -L "$HPB_DIR/config" &&
     ! -L "$conf" && -f "$conf" && ! -L "$compose_file" && -f "$compose_file" &&
     "$(stat -c '%u:%a' "$HPB_DIR")" == 0:700 &&
     "$(stat -c '%u:%a' "$HPB_DIR/config")" == 0:700 &&
     "$(stat -c '%u' "$conf")" == 0 && "$(stat -c '%u' "$compose_file")" == 0 ]] || return 1
  local -a compose=(docker compose --project-directory "$HPB_DIR" -p talk-hpb -f "$compose_file")
  image=$(image_from_compose "$compose_file" signaling) || return 1
  [[ -n "$image" ]] || return 1
  previous=$(stat -c '%g:%a' -- "$conf") || return 1
  full_set_hpb_config_permissions "$image" "$conf" || return 1
  current=$(stat -c '%g:%a' -- "$conf") || return 1

  if grep -qE '^skipverify[[:space:]]*=[[:space:]]*true$' "$conf"; then
    sed -i -E 's/^skipverify[[:space:]]*=.*/skipverify = false/' "$conf" || return 1
    restart=true
  fi
  cid=$("${compose[@]}" ps --status running -q signaling) || return 1
  if $restart || [[ "$previous" != "$current" || -z "$cid" ]]; then
    "${compose[@]}" up -d --no-deps --pull never --force-recreate signaling || return 1
    wait_until 15 1 curl --silent --fail --max-time 2 -o /dev/null \
      http://127.0.0.1:8081/api/v1/welcome || return 1
  fi
}

migrate_full_nats() (
  local compose_file="$HPB_DIR/docker-compose.yml" conf="$HPB_DIR/config/server.conf" work url token gid
  [[ -e "$compose_file" || -L "$compose_file" ]] || return 0
  [[ ! -L "$HPB_DIR" && ! -L "$HPB_DIR/config" &&
     "$(stat -c '%u:%a' "$HPB_DIR")" == 0:700 &&
     "$(stat -c '%u' "$HPB_DIR/config")" == 0 &&
     -f "$compose_file" && ! -L "$compose_file" &&
     "$(stat -c '%u' "$compose_file")" == 0 &&
     -f "$conf" && ! -L "$conf" ]] || return 1
  if grep -Fxq '    command: ["--config", "/etc/nats/full.conf"]' "$compose_file"; then
    [[ -f "$HPB_DIR/config/nats.conf" && ! -L "$HPB_DIR/config/nats.conf" ]] || return 1
    return 0
  fi

  url=$(awk '/^\[nats\]$/{nats=1;next} /^\[/{nats=0} nats && /^url = /{print substr($0,7)}' "$conf")
  case "$url" in
    nats://127.0.0.1:4222) token=$(openssl rand -hex 32) || return 1 ;;
    nats://*@127.0.0.1:4222) token=${url#nats://}; token=${token%@*} ;;
    *) return 1 ;;
  esac
  [[ "$token" =~ ^[A-Za-z0-9]+$ ]] || return 1

  local -a compose=(docker compose --project-directory "$HPB_DIR" -p talk-hpb -f "$compose_file")
  local old_model
  old_model=$("${compose[@]}" config --format json) || return 1
  jq -e '
    (.services | keys == ["nats", "signaling"]) and
    (.services.nats.image == "nats:latest") and
    (.services.nats.volumes // [] | length == 0) and
    (.services.nats.ports | length == 1 and .[0].host_ip == "127.0.0.1" and .[0].target == 4222) and
    (.services.nats.command // [] | length == 0 or (length == 2 and .[0] == "--auth"))
  ' <<< "$old_model" >/dev/null || return 1

  work=$(mktemp -d "$HPB_DIR/.nats-migration.XXXXXXXX") || return 1
  trap 'rm -rf -- "$work"' EXIT
  cp -p -- "$compose_file" "$work/old-compose.yml" || return 1
  cp -p -- "$conf" "$work/old-server.conf" || return 1
  gid=$(stat -c %g -- "$conf") || return 1
  awk -v mount="$HPB_DIR/config/nats.conf" '
    /^    image: nats:latest$/ {
      print
      print "    command: [\"--config\", \"/etc/nats/full.conf\"]"
      print "    volumes:"
      print "      - " mount ":/etc/nats/full.conf:ro"
      count++
      next
    }
    /^    command: \["--auth", "[a-zA-Z0-9]+"\]$/ {next}
    {print}
    END {if (count != 1) exit 1}
  ' "$compose_file" > "$work/compose.yml" || return 1

  FULL_NATS_TOKEN="$token" awk '
    /^\[nats\]$/{nats=1}
    /^\[/ && !/^\[nats\]$/{nats=0}
    nats && /^url = nats:\/\// {
      print "url = nats://" ENVIRON["FULL_NATS_TOKEN"] "@127.0.0.1:4222"
      count++
      next
    }
    { print }
    END {if (count != 1) exit 1}
  ' "$conf" > "$work/server.conf" || return 1

  docker compose --project-directory "$HPB_DIR" -p talk-hpb -f "$work/compose.yml" config --quiet || return 1
  [[ ! -e "$HPB_DIR/config/nats.conf" && ! -L "$HPB_DIR/config/nats.conf" ]] || return 1
  write_full_nats_config "$HPB_DIR/config/nats.conf" "$token" || return 1

  local records_published=false
  if write_runtime_file "$conf" 0640 < "$work/server.conf" &&
     chgrp -- "$gid" "$conf" &&
     write_runtime_file "$compose_file" 0600 < "$work/compose.yml"; then
    records_published=true
  fi
  if $records_published && "${compose[@]}" up -d --wait --wait-timeout 45 --pull never --force-recreate nats signaling &&
     "${compose[@]}" exec -T nats nats-server --test --config /etc/nats/full.conf &&
     wait_until 15 1 full_nats_authenticated "$token"; then
    return 0
  fi
  mv -fT -- "$work/old-server.conf" "$conf" || return 1
  mv -fT -- "$work/old-compose.yml" "$compose_file" || return 1
  rm -- "$HPB_DIR/config/nats.conf"
  "${compose[@]}" up -d --pull never --force-recreate nats signaling || return 1
  return 1
)

nextcloud_unattended_policy() {
  printf '%s\n' '// Managed by Nextcloud. The 04:30 maintenance job runs unattended-upgrade under the Nextcloud lock.' \
    'APT::Periodic::Unattended-Upgrade "0";'
}

nextcloud_unattended_policy_path() {
  printf '%s\n' /etc/apt/apt.conf.d/99-nextcloud-unattended
}

ensure_nextcloud_unattended() (
  [[ ! -x /usr/bin/unattended-upgrade ]] || return 0
  local original_work="${INSTALL_APT_WORK:-}"
  trap 'if [[ -z "$original_work" && -n "${INSTALL_APT_WORK:-}" ]]; then rm -rf -- "$INSTALL_APT_WORK"; fi' EXIT
  if [[ -z "$original_work" ]]; then
    nextcloud_detect_network
    prepare_installer_apt || return 1
  fi
  wait_for_apt
  DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l \
    installer_apt_get install -y -qq --no-remove --no-install-recommends unattended-upgrades &&
    [[ -x /usr/bin/unattended-upgrade ]]
)

configure_nextcloud_unattended_policy() {
  local policy
  policy=$(nextcloud_unattended_policy_path)
  if [[ -e "$policy" || -L "$policy" ]]; then
    [[ -f "$policy" && ! -L "$policy" ]] && cmp -s "$policy" <(nextcloud_unattended_policy) ||
      die "Refusing to overwrite an existing APT policy at $policy."
  else
    nextcloud_unattended_policy | write_runtime_file "$policy" 0644 ||
      die "Could not configure the Ubuntu automatic update schedule."
  fi
}

remove_nextcloud_unattended_policy() {
  local policy
  policy=$(nextcloud_unattended_policy_path)
  if [[ -f "$policy" && ! -L "$policy" ]] && cmp -s "$policy" <(nextcloud_unattended_policy); then
    rm -f -- "$policy"
  fi
}

record_nextcloud_patch_country() {
  local record="$PROJECT_DIR/.patch-country"
  if [[ ! "${NC_DOWNLOAD_COUNTRY:-ZZ}" =~ ^[A-Z]{2}$ || "${NC_DOWNLOAD_COUNTRY:-ZZ}" == ZZ ]]; then
    nextcloud_detect_network
  fi
  if [[ "${NC_DOWNLOAD_COUNTRY:-ZZ}" =~ ^[A-Z]{2}$ && "$NC_DOWNLOAD_COUNTRY" != ZZ ]]; then
    printf '%s\n' "$NC_DOWNLOAD_COUNTRY" | write_runtime_file "$record" 0600 ||
      die "Could not save the Ubuntu patch mirror preference."
  fi
}

# Confirmed removal of resources owned by this Nextcloud instance.

existing_install_value() {
  local key="$1" record="${2:-$PROJECT_DIR/.env}"
  full_record_value "$key" "$record"
}

confirm_uninstall() {
  local prompt="$1" expected="$2" answer
  if $ASSUME_YES; then return 0; fi
  ${FULL_INTERACTIVE:-true} && [[ -t 0 ]] || die "Unattended removal requires --uninstall --yes."
  read -r -p "$prompt" answer || die "Cancelled."
  [[ "$answer" == "$expected" ]] || die "Cancelled."
}

check_removal_path() {
  local path="$1" mounts
  [[ "$(realpath -m -- "$path")" == "$path" ]] || die "Refusing linked path: $path"
  mounts=$(findmnt -rn -o TARGET) || die "Could not verify filesystem mounts."
  if awk -v root="$path" '
    $0 == root || index($0, root "/") == 1 { mounted=1 }
    END { exit !mounted }
  ' <<< "$mounts"; then
    die "Refusing to remove a mounted directory or a directory containing a mount: $path"
  fi
}

remove_nextcloud_jobs() {
  local name pattern file
  local -a jobs=("$@")
  if (( ${#jobs[@]} == 0 )); then
    jobs=(nextcloud nextcloud-calendar nextcloud-fulltextsearch nextcloud-docker-update nextcloud-autoupdate nextcloud-update-recovery nextcloud-backup certbot-nextcloud nextcloud-service-security nextcloud-pg-prepatch-retention nextcloud-es-snapshot-retention)
  fi
  # A file is removable only if every active line is a known Nextcloud job.
  for name in "${jobs[@]}"; do
    file="/etc/cron.d/$name"
    [[ -e "$file" || -L "$file" ]] || continue
    case "$name" in
      nextcloud) pattern='^\*/5 \* \* \* \* (root /usr/bin/flock --close -w 30 -s /run/lock/nextcloud-maintenance/service[.]lock /usr/sbin/runuser -u www-data -- |www-data )(flock (-n|-w 30) -s /run/lock/nextcloud-maintenance/service\.lock )?(php|/usr/bin/php[0-9]+\.[0-9]+) -f /var/www/nextcloud/cron\.php > /dev/null 2>&1$' ;;
      nextcloud-calendar) pattern='^\*/5 \* \* \* \* (root /usr/bin/flock --close -w 30 -s /run/lock/nextcloud-maintenance/service[.]lock /usr/sbin/runuser -u www-data -- |www-data )(flock (-n|-w 30) -s /run/lock/nextcloud-maintenance/service\.lock )?(php|/usr/bin/php[0-9]+\.[0-9]+) -f /var/www/nextcloud/occ dav:send-event-reminders > /dev/null 2>&1$' ;;
      nextcloud-docker-update) pattern='^\*/15 \* \* \* \* root /opt/nextcloud/run-daily[.]sh docker$' ;;
      nextcloud-es-snapshot-retention) pattern='^\*/15 \* \* \* \* root /opt/nextcloud/docker-update[.]sh --prune-elasticsearch-snapshots >> /var/log/nextcloud/docker-update[.]log 2>&1$' ;;
      nextcloud-fulltextsearch) pattern='^\*/15 \* \* \* \* (root /usr/bin/flock --close -w 30 -s /run/lock/nextcloud-maintenance/service[.]lock /usr/sbin/runuser -u www-data -- |www-data )(flock -w 30 -s /run/lock/nextcloud-maintenance/service[.]lock )?(php|/usr/bin/php[0-9]+[.][0-9]+) -f /var/www/nextcloud/occ fulltextsearch:index > /dev/null 2>&1$' ;;
      nextcloud-update-recovery) pattern='^\* \* \* \* \* root /opt/nextcloud/auto-update[.]sh --recover$' ;;
      nextcloud-autoupdate) pattern='(^0 3 \* \* \* root (flock -n /run/lock/(nextcloud-maintenance/service\.lock|nc-autoupdate\.lock) )?/opt/nextcloud/auto-update\.sh( >> /dev/null 2>&1)?$|^\*/15 \* \* \* \* root /opt/nextcloud/run-daily\.sh update$)' ;;
      nextcloud-backup) pattern='(^0 2 \* \* \* root /opt/nextcloud/backup\.sh >> /var/log/nextcloud/backup\.log 2>&1$|^\*/15 \* \* \* \* root /opt/nextcloud/run-daily\.sh backup$)' ;;
      nextcloud-pg-prepatch-retention) pattern='(^15 5 \* \* \* root /opt/nextcloud/service-security-update\.sh --prune-prepatch >> /var/log/nextcloud/service-security-update\.log 2>&1$|^\*/15 \* \* \* \* root /opt/nextcloud/run-daily\.sh prune$)' ;;
      nextcloud-service-security) pattern='(^30 4 \* \* \* root /opt/nextcloud/service-security-update\.sh >> /var/log/nextcloud/service-security-update\.log 2>&1$|^\*/15 \* \* \* \* root /opt/nextcloud/run-daily\.sh patches$)' ;;
      certbot-nextcloud) pattern='^(\*/15|2-59/15) \* \* \* \* root (flock -n /run/lock/(nextcloud-maintenance/service\.lock|nc-ssl-watcher\.lock) )?/opt/nextcloud/ssl-auto-upgrade\.sh$' ;;
      *) return 2 ;;
    esac
    if [[ -f "$file" && ! -L "$file" ]] && CRON_PATTERN="$pattern" awk '
      /^[[:space:]]*(#|$)/ { next }
      $0 ~ ENVIRON["CRON_PATTERN"] { known++; next }
      { unknown=1 }
      END { exit !(known && !unknown) }
    ' "$file"; then
      rm -- "$file"
    else
      warn "Schedule retained for manual review: $file"
    fi
  done
}

render_notify_push_unit() {
  local domain="$1" push_bin="$2"
  cat <<EOF
[Unit]
Description=Nextcloud Client Push (notify_push)
After=network.target postgresql.service redis-server.service apache2.service

[Service]
Environment=PORT=7867
Environment=NEXTCLOUD_URL=https://${domain}
ExecStart=${push_bin} --bind 127.0.0.1 ${NCWWW_DIR}/config/config.php
User=www-data
Group=www-data
Restart=always
RestartSec=5
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
}

is_managed_nextcloud_push() {
  local domain="$1" unit="/etc/systemd/system/notify_push.service" dropins fragment
  [[ -f "$unit" && ! -L "$unit" ]] || return 1
  dropins=$(systemctl show --property=DropInPaths --value notify_push.service) || return 1
  fragment=$(systemctl show --property=FragmentPath --value notify_push.service) || return 1
  [[ -z "$dropins" && ( -z "$fragment" || "$fragment" == "$unit" ) ]] || return 1

  cmp -s -- "$unit" <(render_notify_push_unit "$domain" "$NCWWW_DIR/apps/notify_push/bin/x86_64/notify_push") ||
    cmp -s -- "$unit" <(render_notify_push_unit "$domain" "$NCWWW_DIR/apps/notify_push/bin/aarch64/notify_push") ||
    { [[ "$fragment" == "$unit" ]] &&
      grep -Eq '^ExecStart=/var/www/nextcloud/apps/notify_push/bin/(x86_64|aarch64)/notify_push([[:space:]]|$)' "$unit"; }
}

remove_nextcloud_push() {
  local domain="$1" unit="/etc/systemd/system/notify_push.service"
  [[ -e "$unit" || -L "$unit" ]] || return 0
  if is_managed_nextcloud_push "$domain"; then
    systemctl disable --now notify_push.service
    rm -- "$unit"
    systemctl daemon-reload
  else
    warn "notify_push service retained for manual review: $unit"
  fi
}

is_nextcloud_vhost() {
  local file="$1" domain="$2"
  [[ -f "$file" && ! -L "$file" ]] && awk -v domain="$domain" '
    tolower($1) == "<virtualhost" { blocks++ }
    tolower($1) == "servername" { names++; if ($2 == domain) match_name++ }
    tolower($1) == "documentroot" {
      gsub(/^"|"$/, "", $2)
      roots++
      if ($2 == "/var/www/nextcloud") match_root++
    }
    tolower($1) == "serveralias" { custom=1 }
    tolower($1) ~ /^(proxypass|proxypassreverse)$/ && $2 !~ /^\/(push(\/|$)|standalone-signaling(\/|$)|eurooffice(\/|$)|sdkjs-plugins(\/|$)|fonts(\/|$)|dictionaries(\/|$)|socket[.]io(\/|$)|exapps(\/|$)|whiteboard(\/|$)|euro-office(\/|$)|office(\/|$)|harp(\/|$)|web-apps(\/|$)|docservice(\/|$)|sdkjs(\/|$)|cache(\/|$)|coauthoring(\/|$))/ { custom=1 }
    tolower($1) == "alias" && $2 != "/.well-known/acme-challenge/" { custom=1 }
    tolower($1) ~ /^(scriptalias|proxypassmatch)$/ { custom=1 }
    tolower($1) ~ /^include(optional)?$/ && $2 != "\"/etc/apache2/nextcloud-bootstrap.conf\"" { custom=1 }
    END { exit !(blocks == 1 && names == 1 && match_name && roots == 1 && match_root && !custom) }
  ' "$file"
}

remove_nextcloud_sites() {
  local domain="$1" site available enabled
  local -a owned=() active=()
  for site in nextcloud.conf nextcloud-ssl.conf; do
    available="/etc/apache2/sites-available/$site"
    enabled="/etc/apache2/sites-enabled/$site"
    if [[ ! -e "$available" && ! -L "$available" && ! -e "$enabled" && ! -L "$enabled" ]]; then
      continue
    fi
    if ! is_nextcloud_vhost "$available" "$domain"; then
      warn "Apache site retained for manual review: $available"
      continue
    fi
    if [[ -e "$enabled" || -L "$enabled" ]]; then
      if [[ ! -L "$enabled" || "$(realpath -e -- "$enabled")" != "$available" ]]; then
        warn "Apache site retained for manual review: $enabled"
        continue
      fi
      active+=("$site")
    fi
    owned+=("$available")
  done

  if (( ${#active[@]} > 0 )); then
    if ! a2dissite "${active[@]}" || ! apache2ctl configtest ||
       { service_is_active apache2 && ! systemctl reload apache2; }; then
      a2ensite "${active[@]}" || true
      if service_is_active apache2; then systemctl reload apache2 || true; fi
      die "Could not disable the Nextcloud sites safely. Check Apache before retrying."
    fi
  fi
  if (( ${#owned[@]} > 0 )); then rm -- "${owned[@]}"; fi
}

full_stop_compose() {
  local directory="$1" project="$2" file="$1/docker-compose.yml" services service
  [[ -e "$file" || -L "$file" ]] || return 0
  [[ ! -L "$directory" && ! -L "$file" && -f "$file" &&
    "$(stat -c '%u:%a' -- "$directory")" == 0:700 && "$(stat -c '%u' -- "$file")" == 0 ]] ||
    die "Cannot verify ownership of Compose project $project."
  command -v docker >/dev/null || die "Docker is required to stop $project safely."
  services=$(docker compose --project-directory "$directory" -p "$project" -f "$file" config --services) ||
    die "Could not read Compose project $project."
  [[ -n "$services" ]] || die "Empty Compose project $project."
  while IFS= read -r service; do
    case "$project:$service" in
      nextcloud-docker:imaginary|nextcloud-docker:elasticsearch|nextcloud-docker:whiteboard|nextcloud-docker:watchtower|nextcloud-docker:euro-office|nextcloud-docker:harp|talk-hpb:nats|talk-hpb:signaling) ;;
      *) die "Unrecognized Compose service $service in $project." ;;
    esac
  done <<< "$services"
  if [[ "$project" == nextcloud-docker && -f /etc/systemd/system/nextcloud-eurooffice.service ]]; then
    systemctl disable --now nextcloud-eurooffice.service ||
      die "Could not disable this installation’s Euro-Office boot service."
  fi
  docker compose --project-directory "$directory" -p "$project" -f "$file" down ||
    die "Could not stop Compose project $project. Its volumes and files were retained."
}

drop_full_instance_database() (
  local domain="$1" db="$2"
  local -a psql=("${@:3}")
  local push_paused=false sessions

  # On failure, resume only a service stopped by this uninstall attempt.
  trap 'if $push_paused; then systemctl start notify_push.service ||
    warn "Could not restart notify_push after aborting uninstall."; fi' EXIT
  if is_managed_nextcloud_push "$domain" && service_is_active notify_push.service; then
    systemctl stop notify_push.service || die "Could not stop this installation's notify_push."
    push_paused=true
  fi
  sessions=$("${psql[@]}" -Atqc "SELECT count(*) FROM pg_stat_activity WHERE datname = '${db}'") ||
    die "Could not check the Nextcloud database connections."
  [[ "$sessions" == 0 ]] ||
    die "Database has active connections. Close connections to this Nextcloud database and retry. Shared services were left running."

  full_stop_compose "$DOCKER_DIR" nextcloud-docker
  full_stop_compose "$HPB_DIR" talk-hpb
  "${psql[@]}" --set="target_db=${db}" <<'SQL' ||
DROP DATABASE :"target_db";
SQL
    die "Database removal failed. Code, data and local backups were retained. Resolve the error and retry."
  push_paused=false
)

run_uninstaller() {
  local domain db db_user owner path job
  local -a psql=(nextcloud_without_locks runuser -u postgres -- env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin
    psql -X -w -h /var/run/postgresql -p 5432 -d postgres -v ON_ERROR_STOP=1)

  [[ "$(realpath -m -- "$PROJECT_DIR")" == "$PROJECT_DIR" &&
     -f "${PROJECT_DIR}/.env" && ! -L "${PROJECT_DIR}/.env" &&
     "$(stat -c '%u:%a' -- "${PROJECT_DIR}/.env")" == 0:600 ]] ||
    die "Cannot identify a Full installation from its protected .env file."
  case "$(stat -c '%u:%a' -- "$PROJECT_DIR")" in
    0:700|0:750|0:755) ;;
    *) die "The installation record directory is not protected." ;;
  esac
  [[ "$(existing_install_value DOCKER_DIR)" == "$DOCKER_DIR" ]] || die "No Full installation record."
  domain=$(existing_install_value NC_DOMAIN)
  db=$(existing_install_value NC_DB)
  db_user=$(existing_install_value NC_DB_USER)
  is_valid_domain "$domain" || die "Invalid installation domain."
  [[ "$db" =~ ^[a-z_][a-z0-9_]{0,62}$ && "$db_user" =~ ^[a-z_][a-z0-9_]{0,62}$ &&
     "$db" != postgres && "$db" != template0 && "$db" != template1 && "$db_user" != postgres ]] ||
    die "Invalid or shared database identifier in the installation record."
  [[ "$(existing_install_value NCWWW_DIR)" == "$NCWWW_DIR" &&
     "$(existing_install_value NCDATA_DIR)" == "$NCDATA_DIR" ]] ||
    die "Recorded application paths do not match this installer. Review them manually."

  warn "Remove the Nextcloud instance for ${domain}"
  warn "  Database: ${db} (expected owner: ${db_user})"
  warn "  Code:     ${NCWWW_DIR}"
  warn "  Data:     ${NCDATA_DIR}"
  if $PURGE_BACKUPS; then
    warn "  DELETE local backups: ${BACKUP_DIR}"
  else
    info "  Preserve local backups: ${BACKUP_DIR}"
  fi
  info "  Preserve recovery keys, configuration and tools: ${PROJECT_DIR}"
  info "  Preserve shared services, packages, certificates, database roles, Docker volumes and firewall rules."
  confirm_uninstall "  Type 'yes' to remove this instance: " yes
  if $PURGE_BACKUPS; then
    confirm_uninstall "  Type 'PURGE BACKUPS' to erase the local backup directory: " "PURGE BACKUPS"
  fi

  acquire_maintenance_lock
  for path in "$NCWWW_DIR" "$NCDATA_DIR"; do check_removal_path "$path"; done
  if $PURGE_BACKUPS; then check_removal_path "$BACKUP_DIR"; fi

  # Check ownership before any removal. Do not start/stop a shared DB server,
  # force-disconnect its clients, or remove a role that backups may still need.
  owner=$("${psql[@]}" -Atqc "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = '${db}'") ||
    die "PostgreSQL is not reachable. No Nextcloud content was removed."
  [[ -z "$owner" || "$owner" == "$db_user" ]] ||
    die "Database owner does not match this installation. No Nextcloud content was removed."

  if service_is_active apache2; then
    apache2ctl configtest || die "Resolve the Apache configuration error before removing this instance."
  fi
  if [[ -n "$owner" ]]; then
    drop_full_instance_database "$domain" "$db" "${psql[@]}"
  else
    full_stop_compose "$DOCKER_DIR" nextcloud-docker
    full_stop_compose "$HPB_DIR" talk-hpb
  fi

  remove_nextcloud_sites "$domain"
  remove_nextcloud_jobs
  remove_nextcloud_unattended_policy
  remove_nextcloud_push "$domain"

  rm -rf --one-file-system -- "$NCWWW_DIR" "$NCDATA_DIR"
  if $PURGE_BACKUPS; then
    rm -rf --one-file-system -- "$BACKUP_DIR"
    ok "Local backup directory removed; recovery keys and offsite backups retained."
  else
    ok "Local backups and recovery keys retained under ${PROJECT_DIR}."
  fi

  if [[ -d "$PROJECT_DIR/job-state" ]]; then
    rm -f -- "$PROJECT_DIR/job-state/update.pending"
    for job in backup update docker patches prune; do
      rm -f -- "$PROJECT_DIR/job-state/$job.last-attempt" "$PROJECT_DIR/job-state/$job.last-success"
    done
  fi
  if [[ ! -f "$PROJECT_DIR/.db-created" ]]; then
    local password
    password=$(existing_install_value NC_DB_PASS)
    if [[ "$password" =~ ^[A-Za-z0-9]+$ ]]; then
      (umask 077; printf '%s\n' "NC_DB=$db" "NC_DB_USER=$db_user" "NC_DB_PASS=$password" > "$PROJECT_DIR/.db-created")
    fi
  fi
  (umask 077; touch "$PROJECT_DIR/.full-uninstalled")
  info "Shared services and packages, firewall, certificates, and system accounts were left available."
  ok "Nextcloud instance removed."
}

# Publish shared libraries before installing or updating tools that source them.
# Each replacement is atomic. Readers always see a complete library.

write_runtime_file() (
  local destination="$1" mode="$2" staged
  staged=$(mktemp -- "${destination}.XXXXXXXX") || return 1
  trap 'rm -f -- "$staged"' EXIT
  cat > "$staged" && chmod "$mode" "$staged" && mv -T -- "$staged" "$destination"
)

install_runtime_libraries() {
  local library_dir="$PROJECT_DIR/lib"
  [[ ! -L "$library_dir" ]] || die "The Full library directory must not be a symlink."
  if [[ ! -e "$library_dir" ]]; then mkdir -m 0700 -- "$library_dir"; fi
  [[ -d "$library_dir" && "$(stat -c '%u:%a' -- "$library_dir")" == 0:700 ]] ||
    die "The Full library directory must be private and root-owned."

  declare -f nextcloud_without_locks is_valid_ipv4 nextcloud_public_ipv4 nextcloud_local_public_ipv4 nextcloud_geo_record nextcloud_detect_network \
    protected_install_record full_record_value full_load_environment full_timestamp full_log \
    full_read_http_status full_status_is_ready full_verify_data_target full_borg_encryption_is_supported \
    full_pause_services full_resume_services full_set_apps_writable full_occ_private full_alias_image full_pull_alias_image \
    full_valid_image_mirror full_pull_registry_image full_pull_managed_image \
    write_runtime_file full_apply_eurooffice_egress full_elasticsearch_volume_name full_elasticsearch_request full_elasticsearch_healthy full_nats_authenticated full_set_hpb_config_permissions |
    write_runtime_file "$library_dir/runtime.sh" 0600
  declare -f ubuntu_apt_archive_pattern write_ubuntu_apt_sources export_pinned_key \
    apt_archive_matching_versions apt_archive_has_version full_php_package_names |
    write_runtime_file "$library_dir/apt-sources.sh" 0600
  declare -f fetch_nextcloud_file nextcloud_matches_sha256 nextcloud_mirror_release_url \
    nextcloud_mirror_range download_nextcloud_mirror_archive |
    write_runtime_file "$library_dir/release-download.sh" 0600
  {
    printf 'HSTS_DIRECTIVE=%q\nSSL_VHOST_CONF=%q\nACME_ROOT=%q\n' "$HSTS_DIRECTIVE" "$SSL_VHOST_CONF" "$ACME_ROOT"
    declare -f enable_hsts served_cert_is_trusted full_notify_push_web_ready copy_coturn_certificate configure_coturn_certificate \
      issue_webroot_certificate activate_vhost_certificate
  } | write_runtime_file "$library_dir/tls.sh" 0600
  {
    printf 'SSL_CERT_DIR=%q\n' "$SSL_CERT_DIR"
    declare -f sync_internal_ca_bundle full_validate_eurooffice_templates
  } | write_runtime_file "$library_dir/office-ca.sh" 0600
  declare -f write_runtime_file set_env_kv full_configure_talk_stun full_hpb_is_compatible full_sync_talk_hpb |
    write_runtime_file "$library_dir/talk.sh" 0600
  write_runtime_file "$library_dir/app-sources.php" 0600 <<'PHP'
<?php
/** Uses Nextcloud's native installer with per-process source selection. */
final class NextcloudAeneAppSources {
    private const MIRROR = 'https://aene.5ere.ir/files/nextcloud-apps';
    private const OFFICIAL = 'https://apps.nextcloud.com/api/v1';
    private array $installers = [];

    public function __construct(private string $country) {
    }

    private function config(): \OCP\IConfig {
        return \OCP\Server::get(\OCP\IConfig::class);
    }

    public function enabled(): bool {
        return $this->config()->getSystemValueBool('appstoreenabled', true);
    }

    private function sources(): array {
        return $this->country === 'IR' ? ['mirror', 'official'] : ['official', 'mirror'];
    }

    private function installer(string $source): ?\OC\Installer {
        if (array_key_exists($source, $this->installers)) {
            return $this->installers[$source];
        }
        try {
            if ($source === 'mirror') {
                return $this->installers[$source] = $this->mirrorInstaller();
            }
            if ($this->config()->getSystemValueBool('has_internet_connection', true)
                || $this->config()->getSystemValueString('appstoreurl', self::OFFICIAL) !== self::OFFICIAL) {
                return $this->installers[$source] = $this->newInstaller(
                    \OCP\Server::get(\OC\App\AppStore\Fetcher\AppFetcher::class), false);
            }
        } catch (\Exception $e) {
            fwrite(STDERR, "App source $source unavailable: " . $e->getMessage() . PHP_EOL);
        }
        return $this->installers[$source] = null;
    }

    private function mirrorInstaller(): \OC\Installer {
        $version = implode('.', array_slice(\OCP\Util::getVersion(), 0, 3));
        if (!preg_match('/^\d+\.\d+\.\d+$/D', $version)) {
            throw new \RuntimeException('Cannot determine the Nextcloud release for the mirror');
        }
        $service = \OCP\Server::get(\OCP\Http\Client\IClientService::class);
        $url = self::MIRROR . "/api/v1/platform/$version/apps.json";
        $response = $service->newClient()->get($url, ['timeout' => 15, 'allow_redirects' => false]);
        $apps = json_decode($response->getBody(), true, 64, JSON_THROW_ON_ERROR);
        if (!is_array($apps) || !array_is_list($apps)) {
            throw new \RuntimeException('Invalid mirror app index');
        }

        // This restricted index is already filtered by the official App Store for this release.
        $fetcher = new class($apps) extends \OC\App\AppStore\Fetcher\AppFetcher {
            public function __construct(private array $entries) {
            }

            public function get($allowUnstable = false): array {
                return $this->entries;
            }
        };

        return $this->newInstaller($fetcher, true);
    }

    private function newInstaller(\OC\App\AppStore\Fetcher\AppFetcher $fetcher, bool $mirror): \OC\Installer {
        // Keep enough of the outer timeout available to try the other source.
        $service = \OCP\Server::get(\OCP\Http\Client\IClientService::class);
        $verifiedService = new class($service, $mirror) implements \OCP\Http\Client\IClientService {
            public function __construct(private \OCP\Http\Client\IClientService $service, private bool $mirror) {
            }

            public function newClient(?callable $handler = null): \OCP\Http\Client\IClient {
                return new class($this->service->newClient($handler), $this->mirror) extends \OC\Http\Client\Client {
                    public function __construct(private \OCP\Http\Client\IClient $client, private bool $mirror) {
                    }

                    public function get(string $uri, array $options = []): \OCP\Http\Client\IResponse {
                        $options['timeout'] = 105;
                        $options['connect_timeout'] = 12;
                        if (!$this->mirror) {
                            return $this->client->get($uri, $options);
                        }
                        if (!preg_match('~^https://aene\.5ere\.ir/files/nextcloud-apps/([a-z0-9_]+)/'
                            . '(v?[0-9]+(?:\.[0-9]+){1,3})/[a-f0-9]{64}/\1-\2\.tar\.gz$~D', $uri)
                            || !isset($options['sink']) || !is_string($options['sink'])) {
                            throw new \RuntimeException('Unexpected mirror app archive location');
                        }
                        $checksum = $this->client->get($uri . '.sha256',
                            ['timeout' => 15, 'allow_redirects' => false])->getBody();
                        if (!preg_match('/^([a-f0-9]{64})  ' . preg_quote(basename($uri), '/') . '\r?\n?$/D',
                            $checksum, $match)) {
                            throw new \RuntimeException('Invalid mirror app checksum');
                        }
                        $options['allow_redirects'] = false;
                        $response = $this->client->get($uri, $options);
                        $actual = hash_file('sha256', $options['sink']);
                        if ($actual === false || !hash_equals($match[1], $actual)) {
                            throw new \RuntimeException('Mirror app SHA-256 verification failed');
                        }
                        return $response;
                    }
                };
            }
        };

        return new \OC\Installer($fetcher, $verifiedService, \OCP\Server::get(\OCP\ITempManager::class),
            \OCP\Server::get(\Psr\Log\LoggerInterface::class), $this->config(),
            \OCP\Server::get(\OC\App\AppManager::class), \OCP\Server::get(\OCP\L10N\IFactory::class), true);
    }

    public function install(string $app): bool {
        if (!$this->enabled()) {
            return false;
        }
        $manager = \OCP\Server::get(\OCP\App\IAppManager::class);
        try {
            $manager->getAppPath($app);
            return false; // The existing app:enable path handles bundled/installed apps.
        } catch (\OCP\App\AppPathNotFoundException) {
        }
        foreach ($this->sources() as $source) {
            $installer = $this->installer($source);
            if ($installer === null) {
                continue;
            }
            try {
                fwrite(STDERR, "Installing $app from $source." . PHP_EOL);
                $installer->downloadApp($app);
            } catch (\Exception $e) {
                fwrite(STDERR, "$source download rejected: " . $e->getMessage() . PHP_EOL);
                continue;
            }
            // Once extraction succeeds, do not repeat installation or migrations on another source.
            $installer->installApp($app);
            $manager->enableApp($app);
            return true;
        }
        return false;
    }

    public function hasUpdate(array $apps): bool {
        foreach ($this->sources() as $source) {
            $installer = $this->installer($source);
            if ($installer === null) {
                continue;
            }
            foreach ($apps as $app) {
                if ($installer->isUpdateAvailable($app) !== false) {
                    return true;
                }
            }
        }
        return false;
    }

    public function update(array $apps): bool {
        $failed = false;
        foreach ($apps as $app) {
            $downloadFailed = false;
            foreach ($this->sources() as $source) {
                $installer = $this->installer($source);
                if ($installer === null || $installer->isUpdateAvailable($app) === false) {
                    continue;
                }
                try {
                    fwrite(STDERR, "Updating $app from $source." . PHP_EOL);
                    $installer->downloadApp($app);
                } catch (\Exception $e) {
                    fwrite(STDERR, "$source download rejected: " . $e->getMessage() . PHP_EOL);
                    $downloadFailed = true;
                    continue;
                }
                // A failed migration must be handled by the existing snapshot recovery.
                if (!\OCP\Server::get(\OC\App\AppManager::class)->upgradeApp($app)) {
                    return false;
                }
                $downloadFailed = false;
                break;
            }
            $failed = $failed || $downloadFailed;
        }
        return !$failed;
    }
}
$root = $argv[1];
chdir($root);
$_SERVER['SCRIPT_FILENAME'] = $_SERVER['SCRIPT_NAME'] = "$root/occ";
define('OC_CONSOLE', 1);
require "$root/lib/versioncheck.php";
require "$root/lib/base.php";

$sources = new NextcloudAeneAppSources($argv[2]);
if ($argv[3] === 'install') {
    exit($sources->install($argv[4]) ? 0 : 1);
}
if ($argv[3] === 'update' && $sources->enabled()) {
    $manager = \OCP\Server::get(\OCP\App\IAppManager::class);
    exit($sources->update($manager->getAllAppsInAppsFolders()) ? 0 : 1);
}
exit(1);
PHP
  write_runtime_file "$library_dir/check-updates.php" 0600 <<'PHP'
<?php
declare(strict_types=1);

use OC\Updater\VersionCheck;
use OCP\IAppConfig;
use OCP\App\IAppManager;
use OCP\IConfig;
use OCP\ITempManager;
use OCP\Server;
use OCP\Util;

$root = $argv[1];
chdir($root) || exit(1);
$_SERVER['SCRIPT_FILENAME'] = $_SERVER['SCRIPT_NAME'] = "$root/occ";
define('OC_CONSOLE', 1);
require "$root/lib/versioncheck.php";
require "$root/lib/base.php";

/** Uses Nextcloud's native installer with per-process source selection. */
final class NextcloudAeneAppSources {
    private const MIRROR = 'https://aene.5ere.ir/files/nextcloud-apps';
    private const OFFICIAL = 'https://apps.nextcloud.com/api/v1';
    private array $installers = [];

    public function __construct(private string $country) {
    }

    private function config(): \OCP\IConfig {
        return \OCP\Server::get(\OCP\IConfig::class);
    }

    public function enabled(): bool {
        return $this->config()->getSystemValueBool('appstoreenabled', true);
    }

    private function sources(): array {
        return $this->country === 'IR' ? ['mirror', 'official'] : ['official', 'mirror'];
    }

    private function installer(string $source): ?\OC\Installer {
        if (array_key_exists($source, $this->installers)) {
            return $this->installers[$source];
        }
        try {
            if ($source === 'mirror') {
                return $this->installers[$source] = $this->mirrorInstaller();
            }
            if ($this->config()->getSystemValueBool('has_internet_connection', true)
                || $this->config()->getSystemValueString('appstoreurl', self::OFFICIAL) !== self::OFFICIAL) {
                return $this->installers[$source] = $this->newInstaller(
                    \OCP\Server::get(\OC\App\AppStore\Fetcher\AppFetcher::class), false);
            }
        } catch (\Exception $e) {
            fwrite(STDERR, "App source $source unavailable: " . $e->getMessage() . PHP_EOL);
        }
        return $this->installers[$source] = null;
    }

    private function mirrorInstaller(): \OC\Installer {
        $version = implode('.', array_slice(\OCP\Util::getVersion(), 0, 3));
        if (!preg_match('/^\d+\.\d+\.\d+$/D', $version)) {
            throw new \RuntimeException('Cannot determine the Nextcloud release for the mirror');
        }
        $service = \OCP\Server::get(\OCP\Http\Client\IClientService::class);
        $url = self::MIRROR . "/api/v1/platform/$version/apps.json";
        $response = $service->newClient()->get($url, ['timeout' => 15, 'allow_redirects' => false]);
        $apps = json_decode($response->getBody(), true, 64, JSON_THROW_ON_ERROR);
        if (!is_array($apps) || !array_is_list($apps)) {
            throw new \RuntimeException('Invalid mirror app index');
        }

        // This restricted index is already filtered by the official App Store for this release.
        $fetcher = new class($apps) extends \OC\App\AppStore\Fetcher\AppFetcher {
            public function __construct(private array $entries) {
            }

            public function get($allowUnstable = false): array {
                return $this->entries;
            }
        };

        return $this->newInstaller($fetcher, true);
    }

    private function newInstaller(\OC\App\AppStore\Fetcher\AppFetcher $fetcher, bool $mirror): \OC\Installer {
        // Keep enough of the outer timeout available to try the other source.
        $service = \OCP\Server::get(\OCP\Http\Client\IClientService::class);
        $verifiedService = new class($service, $mirror) implements \OCP\Http\Client\IClientService {
            public function __construct(private \OCP\Http\Client\IClientService $service, private bool $mirror) {
            }

            public function newClient(?callable $handler = null): \OCP\Http\Client\IClient {
                return new class($this->service->newClient($handler), $this->mirror) extends \OC\Http\Client\Client {
                    public function __construct(private \OCP\Http\Client\IClient $client, private bool $mirror) {
                    }

                    public function get(string $uri, array $options = []): \OCP\Http\Client\IResponse {
                        $options['timeout'] = 105;
                        $options['connect_timeout'] = 12;
                        if (!$this->mirror) {
                            return $this->client->get($uri, $options);
                        }
                        if (!preg_match('~^https://aene\.5ere\.ir/files/nextcloud-apps/([a-z0-9_]+)/'
                            . '(v?[0-9]+(?:\.[0-9]+){1,3})/[a-f0-9]{64}/\1-\2\.tar\.gz$~D', $uri)
                            || !isset($options['sink']) || !is_string($options['sink'])) {
                            throw new \RuntimeException('Unexpected mirror app archive location');
                        }
                        $checksum = $this->client->get($uri . '.sha256',
                            ['timeout' => 15, 'allow_redirects' => false])->getBody();
                        if (!preg_match('/^([a-f0-9]{64})  ' . preg_quote(basename($uri), '/') . '\r?\n?$/D',
                            $checksum, $match)) {
                            throw new \RuntimeException('Invalid mirror app checksum');
                        }
                        $options['allow_redirects'] = false;
                        $response = $this->client->get($uri, $options);
                        $actual = hash_file('sha256', $options['sink']);
                        if ($actual === false || !hash_equals($match[1], $actual)) {
                            throw new \RuntimeException('Mirror app SHA-256 verification failed');
                        }
                        return $response;
                    }
                };
            }
        };

        return new \OC\Installer($fetcher, $verifiedService, \OCP\Server::get(\OCP\ITempManager::class),
            \OCP\Server::get(\Psr\Log\LoggerInterface::class), $this->config(),
            \OCP\Server::get(\OC\App\AppManager::class), \OCP\Server::get(\OCP\L10N\IFactory::class), true);
    }

    public function install(string $app): bool {
        if (!$this->enabled()) {
            return false;
        }
        $manager = \OCP\Server::get(\OCP\App\IAppManager::class);
        try {
            $manager->getAppPath($app);
            return false; // The existing app:enable path handles bundled/installed apps.
        } catch (\OCP\App\AppPathNotFoundException) {
        }
        foreach ($this->sources() as $source) {
            $installer = $this->installer($source);
            if ($installer === null) {
                continue;
            }
            try {
                fwrite(STDERR, "Installing $app from $source." . PHP_EOL);
                $installer->downloadApp($app);
            } catch (\Exception $e) {
                fwrite(STDERR, "$source download rejected: " . $e->getMessage() . PHP_EOL);
                continue;
            }
            // Once extraction succeeds, do not repeat installation or migrations on another source.
            $installer->installApp($app);
            $manager->enableApp($app);
            return true;
        }
        return false;
    }

    public function hasUpdate(array $apps): bool {
        foreach ($this->sources() as $source) {
            $installer = $this->installer($source);
            if ($installer === null) {
                continue;
            }
            foreach ($apps as $app) {
                if ($installer->isUpdateAvailable($app) !== false) {
                    return true;
                }
            }
        }
        return false;
    }

    public function update(array $apps): bool {
        $failed = false;
        foreach ($apps as $app) {
            $downloadFailed = false;
            foreach ($this->sources() as $source) {
                $installer = $this->installer($source);
                if ($installer === null || $installer->isUpdateAvailable($app) === false) {
                    continue;
                }
                try {
                    fwrite(STDERR, "Updating $app from $source." . PHP_EOL);
                    $installer->downloadApp($app);
                } catch (\Exception $e) {
                    fwrite(STDERR, "$source download rejected: " . $e->getMessage() . PHP_EOL);
                    $downloadFailed = true;
                    continue;
                }
                // A failed migration must be handled by the existing snapshot recovery.
                if (!\OCP\Server::get(\OC\App\AppManager::class)->upgradeApp($app)) {
                    return false;
                }
                $downloadFailed = false;
                break;
            }
            $failed = $failed || $downloadFailed;
        }
        return !$failed;
    }
}

$config = Server::get(IConfig::class);
$online = $config->getSystemValueBool('has_internet_connection', true);
$sources = new NextcloudAeneAppSources($argv[2] ?? 'ZZ');
$appStore = $sources->enabled();
$release = [];
if ($online) {
    $versionCheck = Server::get(VersionCheck::class);
    $release = $versionCheck->check();
    if (!is_array($release)) {
        // Nextcloud marks the cache fresh before requesting release metadata.
        // An interrupted check may leave a fresh timestamp without a result.
        $appConfig = Server::get(IAppConfig::class);
        $appConfig->deleteKey('core', 'lastupdatedat');
        $release = $versionCheck->check();
        if (!is_array($release)) {
            $appConfig->deleteKey('core', 'lastupdatedat');
        }
    }
}
$coreCheckFailed = !is_array($release);
if ($coreCheckFailed) {
    fwrite(STDERR, "Could not check for Nextcloud server updates.\n");
}
$core = !$coreCheckFailed
    && !empty($release['version'])
    && ($release['autoupdater'] ?? '') === '1'
    && version_compare($release['version'], implode('.', Util::getVersion()), '>');
$apps = false;
if ($appStore) {
    $temp = Server::get(ITempManager::class);
    $scratch = $temp->getTemporaryFolder();
    if ($scratch === false) {
        fwrite(STDERR, "Could not create an isolated directory for the app update check.\n");
        exit(1);
    }
    try {
        // The Installer checks the first writable root even for metadata queries.
        // Add an empty root in this CLI process only, keeping the real apps intact.
        array_unshift(OC::$APPSROOTS, ['path' => $scratch, 'url' => '/apps', 'writable' => true]);
        $apps = $sources->hasUpdate(Server::get(IAppManager::class)->getEnabledApps());
    } finally {
        array_shift(OC::$APPSROOTS);
        $temp->clean();
    }
}
if ($coreCheckFailed && !$apps) {
    exit(1);
}
echo json_encode([
    'core' => $core,
    'apps' => $apps,
    'appStore' => $appStore,
    'coreUrl' => $core ? ($release['url'] ?? '') : '',
], JSON_THROW_ON_ERROR), PHP_EOL;
PHP
}

install_project_uninstaller() {
  {
    printf '%s\n' '#!/usr/bin/env bash' 'set -Eeuo pipefail'
    declare -p FULL_INTERACTIVE PROJECT_DIR NCWWW_DIR NCDATA_DIR BACKUP_DIR DOCKER_DIR HPB_DIR MAINTENANCE_LOCK C_BLUE C_RESET C_CYAN C_GREEN C_YELLOW C_RED
    declare -f nextcloud_unattended_policy nextcloud_unattended_policy_path remove_nextcloud_unattended_policy
    declare -f nextcloud_without_locks info ok warn err die acquire_maintenance_lock service_is_active is_valid_domain full_record_value existing_install_value \
      confirm_uninstall check_removal_path remove_nextcloud_jobs render_notify_push_unit \
      is_managed_nextcloud_push remove_nextcloud_push is_nextcloud_vhost remove_nextcloud_sites \
      full_stop_compose drop_full_instance_database run_uninstaller
    cat <<'FULL_UNINSTALL_ENTRY'
# shellcheck shell=bash
# Flags are consumed by the shared run_uninstaller function in the generated file.
# shellcheck disable=SC2034
# Appended to the dedicated uninstaller after its shared function definitions.
ASSUME_YES=false
PURGE_BACKUPS=false
DO_UNINSTALL=false
for flag in "$@"; do
  case "$flag" in
    --uninstall) DO_UNINSTALL=true ;;
    --yes|-y) ASSUME_YES=true ;;
    --purge-backups) PURGE_BACKUPS=true ;;
    --help|-h)
      printf '%s\n' 'Usage: sudo bash /opt/nextcloud/uninstall.sh --uninstall [--yes] [--purge-backups]'
      exit 0
      ;;
    *) die "Unknown option: $flag" ;;
  esac
done
[[ $EUID -eq 0 && "$DO_UNINSTALL" == true ]] ||
  die "Run as root with --uninstall [--yes] [--purge-backups]."
run_uninstaller
FULL_UNINSTALL_ENTRY
  } | write_runtime_file "$PROJECT_DIR/uninstall.sh" 0750
}

acquire_maintenance_lock() {
  local lock_dir="${MAINTENANCE_LOCK%/*}"
  if [[ ! -e "$lock_dir" && ! -L "$lock_dir" ]]; then
    install -d -m 0700 -o root -g root -- "$lock_dir" ||
      die "Could not create the maintenance lock directory."
  fi
  [[ -d "$lock_dir" && ! -L "$lock_dir" ]] || die "Unsafe maintenance lock directory."
  case "$(stat -c '%u:%G:%a' -- "$lock_dir")" in
    0:root:700|0:root:755|0:root:750|0:www-data:750) ;;
    *) die "Unsafe maintenance lock directory." ;;
  esac
  if [[ ! -e "$MAINTENANCE_LOCK" && ! -L "$MAINTENANCE_LOCK" ]]; then
    (umask 077; set -o noclobber; : > "$MAINTENANCE_LOCK") ||
      die "Could not create the maintenance lock."
  fi
  [[ -f "$MAINTENANCE_LOCK" && ! -L "$MAINTENANCE_LOCK" &&
     "$(stat -c '%h' -- "$MAINTENANCE_LOCK")" == 1 ]] || die "Unsafe maintenance lock file."
  case "$(stat -c '%u:%G:%a' -- "$MAINTENANCE_LOCK")" in
    0:root:600|0:root:644|0:root:640|0:www-data:640) ;;
    *) die "Unsafe maintenance lock file." ;;
  esac
  exec 9<>"$MAINTENANCE_LOCK"
  flock -n 9 || die "Another Nextcloud maintenance operation is running."
  chmod 0700 -- "$lock_dir" &&
    chmod 0600 -- "$MAINTENANCE_LOCK" &&
    chgrp root -- "$lock_dir" "$MAINTENANCE_LOCK" ||
    die "Could not protect the maintenance lock."
}

# Backup initialization, tool deployment and recurring jobs.

ensure_borg_repo_encrypted() {
  local repo="${BACKUP_DIR}/borg"
  [[ -d "$repo" ]] || return 0

  export BORG_PASSPHRASE="${BORG_PASSPHRASE:?BORG_PASSPHRASE missing from .env}"

  local enc
  enc=$(borg info --json "$repo" 2>/dev/null | jq -er '.encryption.mode' || true)
  if [[ -z "$enc" ]]; then
    enc=$(env -u BORG_PASSPHRASE borg info --json "$repo" 2>/dev/null | jq -er '.encryption.mode' || true)
  fi

  if [[ -z "$enc" ]]; then
    warn "Could not read borg repo encryption mode; leaving repo untouched."
    return 0
  fi

  if [[ "$enc" != "none" ]]; then
    ok "Borg repo already encrypted (${enc})."
    return 0
  fi

  substep "Migrating existing Borg repository to encrypted storage..."
  (
    local work tmp arch date_utc old
    work=$(mktemp -d "${BACKUP_DIR}/.borg-migration.XXXXXXXX") || exit 1
    tmp="${work}/new"
    old="${BACKUP_DIR}/borg-unencrypted-$(basename "$work")"
    # Keep the previous repository if the replacement fails or is interrupted.
    trap 'if [[ ! -e "$repo" && -d "$old" ]]; then mv -T -- "$old" "$repo" || exit 1; fi
          rm -rf -- "$work"' EXIT

    env -u BORG_PASSPHRASE borg list --short "$repo" > "${work}/archives" || exit 1
    [[ -s "${work}/archives" ]] || { warn "Cannot verify an empty legacy Borg list."; exit 1; }
    new_borg() {
      BORG_SECURITY_DIR="${work}/security" BORG_CACHE_DIR="${work}/cache" borg "$@"
    }
    new_borg init --encryption=repokey "$tmp" || exit 1

    while IFS= read -r arch; do
      [[ -n "$arch" ]] || exit 1
      date_utc=$(env -u BORG_PASSPHRASE borg info --json "${repo}::${arch}" \
        | python3 -c 'import json,sys; print(json.load(sys.stdin)["archives"][0]["start"])') || exit 1
      date_utc=$(date -u -d "$date_utc" '+%Y-%m-%dT%H:%M:%S') || exit 1
      mkdir -- "${work}/extract" || exit 1
      (
        cd "${work}/extract" || exit 1
        env -u BORG_PASSPHRASE borg extract "${repo}::${arch}" || exit 1
        [[ -d var/nextcloud-data && -d var/www/nextcloud/config ]] || exit 1
        shopt -s dotglob nullglob
        local -a roots=(*)
        new_borg create --timestamp "$date_utc" "${tmp}::${arch}" "${roots[@]}"
      ) || exit 1
      rm -rf -- "${work}/extract" || exit 1
    done < "${work}/archives"

    new_borg list --short "$tmp" > "${work}/new-archives" || exit 1
    sort -o "${work}/archives" "${work}/archives" || exit 1
    sort -o "${work}/new-archives" "${work}/new-archives" || exit 1
    cmp -s "${work}/archives" "${work}/new-archives" || exit 1
    new_borg check --verify-data "$tmp" || exit 1

    chmod 0700 -- "$repo" || exit 1
    mv -T -- "$repo" "$old" || exit 1
    mv -T -- "$tmp" "$repo" || exit 1
    ok "Encrypted Borg repository validated. Original retained at ${old}."
  ) >> "${LOG_DIR}/backup.log" 2>&1 || {
    warn "Borg migration failed. Original backup retained. See ${LOG_DIR}/backup.log."
    return 0
  }
}

configure_service_security_updates() {
  ensure_nextcloud_unattended || die "Could not install unattended-upgrades from the signed Ubuntu archive."
  write_runtime_file "${PROJECT_DIR}/service-security-update.sh" 0750 <<'FULL_PATCH_TOOL'
#!/bin/bash
set -Eeuo pipefail
# Cron supplies a minimal PATH that omits runuser and apache2ctl.
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C
PROJECT=/opt/nextcloud
source /opt/nextcloud/lib/runtime.sh
source /opt/nextcloud/lib/apt-sources.sh
STATE="$PROJECT/.service-security-ubuntu"
PROJECT_WWW=/var/www/nextcloud
PG_BACKUP_REPO="$PROJECT/backups/postgresql-prepatch"
PG_BORG_PASS=""
PGPASS=""
PG_DB=""
PG_USER=""
PG_MAJOR=""
PG_UNIT=""
PATCH_RUN_FAILED=false
PATCH_PACKAGE_GAPS=false
WORK=""
patch_log() { printf '[%s] %s\n' "$(full_timestamp)" "$*"; }
patch_cleanup() {
  local rc=$?
  [[ -z "$WORK" ]] || rm -rf -- "$WORK" || true
  if (( rc != 0 )); then
    logger -p daemon.err -t nextcloud-service-security "Security patch job failed; see /var/log/nextcloud/service-security-update.log"
  fi
}
trap patch_cleanup EXIT

run_general_ubuntu_updates() {
  local work="$1" lists="$2" series="$3" pattern unit attempt status=0
  shift 3
  local -a checks=()
  # APT_CONFIG points to the main override after the host's apt.conf.d files.
  printf 'Dir::Etc::main "%s/unattended.conf";\n' "$work" > "$work/unattended-bootstrap.conf" || return 1
  sed 's/ main universe$/ main restricted universe multiverse/' \
    "$work/sources.list" > "$work/general.list" || return 1

  {
    cat <<APT
Dir::Etc::sourcelist "$work/general.list";
Dir::Etc::sourceparts "$work/empty";
Dir::State::lists "$lists";
Dir::Cache::pkgcache "";
Dir::Cache::srcpkgcache "";
APT::Default-Release "";
APT::Get::AllowUnauthenticated "false";
APT::Get::allow-change-held-packages "false";
Acquire::AllowInsecureRepositories "false";
Acquire::AllowDowngradeToInsecureRepositories "false";
Acquire::Check-Valid-Until "true";
Acquire::Languages "none";
Acquire::http::Timeout "15";
Acquire::https::Timeout "15";
Acquire::Retries "2";
APT::Update::Error-Mode "any";
#clear Unattended-Upgrade::Allowed-Origins;
#clear Unattended-Upgrade::Origins-Pattern;
Unattended-Upgrade::Allowed-Origins { "Ubuntu:$series-security"; };
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Dependencies "false";
Unattended-Upgrade::Remove-New-Unused-Dependencies "false";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "false";
Unattended-Upgrade::Package-Blacklist {
  "^postgresql($|-)";
  "^libpq[0-9]+$";
  "^libpq-dev$";
  "^ufw$";
APT
    for pattern in "$@"; do printf '  "%s";\n' "$pattern"; done
    printf '};\n'
  } > "$work/unattended.conf" || return 1

  patch_log "Refreshing signed Ubuntu sources for unattended-upgrades."
  APT_CONFIG="$work/unattended-bootstrap.conf" apt-get -qq update || return 1
  for unit in apache2.service redis-server.service coturn.service nats-server.service \
    "php${PATCH_PHP_VERSION}-fpm.service" cron.service; do
    if service_healthy "$unit" >/dev/null 2>&1; then checks+=("$unit"); fi
  done

  patch_log "Applying general Ubuntu security patches with unattended-upgrades."
  APT_CONFIG="$work/unattended-bootstrap.conf" DEBIAN_FRONTEND=noninteractive \
    unattended-upgrade || status=1
  for unit in "${checks[@]}"; do
    for ((attempt=0; attempt<10; attempt++)); do
      if service_healthy "$unit" >/dev/null 2>&1; then break; fi
      sleep 2
    done
    if (( attempt == 10 )); then
      patch_log "$unit failed its health check after unattended-upgrades."
      status=1
    fi
  done
  return "$status"
}

run_security_update() {
  [[ $EUID -eq 0 ]] || return 1
  exec 9<>/run/lock/nextcloud-maintenance/service.lock
  if ! flock -n 9; then
    patch_log "Skipped: another Nextcloud maintenance job is running."
    return 75
  fi
  local postgres_only=false
  case "${1:-}" in
    "") ;;
    --postgresql-only) postgres_only=true ;;
    --prune-prepatch)
      (( $# == 1 )) || return 2
      [[ -e "$PG_BACKUP_REPO" ]] || return 0
      load_prepatch_passphrase || { patch_log "Missing protected PostgreSQL backup configuration."; return 1; }
      expire_postgresql_backups
      return
      ;;
    *) patch_log "Usage: $0 [--postgresql-only|--prune-prepatch]"; return 2 ;;
  esac
  (( $# <= 1 )) || return 2

  local audit
  audit=$(dpkg --audit) || return 1
  [[ -z "$audit" ]] || { patch_log "Skipped: dpkg has unfinished changes."; return 1; }

  umask 022
  local cache=/var/lib/apt/nextcloud-service-security
  install -d -m 0755 "$cache" "$cache/lists"
  WORK=$(mktemp -d "$cache/run.XXXXXXXX")
  chmod 0755 "$WORK"
  mkdir "$WORK/empty"
  source /etc/os-release
  local series="${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}"
  [[ "${ID:-}" == ubuntu ]] || return 1
  if protected_install_record "$PROJECT/.patch-country" &&
     [[ $(<"$PROJECT/.patch-country") =~ ^[A-Z]{2}$ ]]; then
    NC_DOWNLOAD_COUNTRY=$(<"$PROJECT/.patch-country")
  else
    nextcloud_detect_network
  fi
  write_ubuntu_apt_sources "$cache" > "$WORK/sources.list" || return 1
  awk -v suite="${series}-security" '$5 == suite' \
    "$WORK/sources.list" > "$WORK/security.list"
  [[ -s "$WORK/security.list" ]] || return 1
  : > "$WORK/preferences"
  install -d -m 0700 "$STATE"
  local pg_ready=false failures=0
  if prepare_postgresql_patch; then pg_ready=true; else failures=1; fi

  local -a apt_options=(
    -o "Dir::Etc::sourcelist=$WORK/sources.list"
    -o "Dir::Etc::sourceparts=$WORK/empty"
    -o "Dir::Etc::preferences=$WORK/preferences"
    -o "Dir::Etc::preferencesparts=$WORK/empty"
    -o "Dir::State::lists=$cache/lists"
    -o Dir::Cache::pkgcache=
    -o Dir::Cache::srcpkgcache=
    -o APT::Default-Release=
    -o APT::Get::AllowUnauthenticated=false
    -o Acquire::AllowInsecureRepositories=false
    -o Acquire::AllowDowngradeToInsecureRepositories=false
    -o Acquire::Languages=none
    -o Acquire::http::Timeout=15
    -o Acquire::https::Timeout=15
    -o DPkg::Lock::Timeout=0
    -o APT::Get::allow-downgrades=false
    -o APT::Get::allow-change-held-packages=false
  )
  local -a security_options=("${apt_options[@]}" -o "Dir::Etc::sourcelist=$WORK/security.list")
  patch_log "Refreshing signed official Ubuntu package metadata."
  apt-get "${apt_options[@]}" -o Acquire::Retries=2 -o APT::Update::Error-Mode=any update -qq
  local held
  held=$(apt-mark showhold)
  if $pg_ready; then
    local -a pg_common=()
    if postgresql_common_is_safe; then
      pg_common=(postgresql-common postgresql-client-common)
    else
      patch_log "PostgreSQL common tools need a separate maintenance window on a host with multiple or unknown clusters."
    fi
    update_family "$PG_UNIT" "postgresql-$PG_MAJOR" "postgresql-client-$PG_MAJOR" \
      "postgresql-contrib-$PG_MAJOR" postgresql postgresql-contrib libpq5 "${pg_common[@]}" || failures=1
  fi

  if ! $postgres_only && ! $PATCH_RUN_FAILED; then
    update_ubuntu_docker_packages || failures=1
    local PATCH_PHP_VERSION=""
    if protected_install_record "$PROJECT/.env"; then
      PATCH_PHP_VERSION=$(full_record_value PHP_VER "$PROJECT/.env") || PATCH_PHP_VERSION=""
    fi
    [[ "$PATCH_PHP_VERSION" =~ ^[0-9]+[.][0-9]+$ ]] || PATCH_PHP_VERSION=""
    ! $PATCH_RUN_FAILED && run_general_ubuntu_updates "$WORK" "$cache/lists" "$series" \
      '^(docker[.]io|docker-compose-v2|containerd|containerd-stable)$' || failures=1
  fi

  if $PATCH_PACKAGE_GAPS; then
    logger -p daemon.warning -t nextcloud-service-security "Some installed packages could not be matched to an approved source; see service-security-update.log"
  fi
  if [[ -e /run/reboot-required ]]; then
    patch_log "Ubuntu reports a pending reboot. Schedule it manually."
    logger -p daemon.warning -t nextcloud-service-security "Ubuntu reports a pending reboot"
  fi
  return "$failures"
}

installed_version() {
  dpkg-query -W -f='${Status}\t${Version}\n' "$1" 2>/dev/null |
    awk -F '\t' '$1 == "install ok installed" { print $2 }'
}

ubuntu_version_known() {
  local pkg="$1" version="$2"
  if [[ -f "$STATE/$pkg" && "$(<"$STATE/$pkg")" == "$version" ]]; then return 0; fi
  apt_archive_has_version "$pkg" "$version" \
    "$(ubuntu_apt_archive_pattern)" "${apt_options[@]}"
}


package_version_known() {
  local pkg="$1" version="$2"
  ubuntu_version_known "$pkg" "$version"
}

prepare_postgresql_patch() {
  if ! load_prepatch_passphrase; then
    patch_log "Skipped PostgreSQL: missing protected Nextcloud database configuration."
    return 1
  fi
  local result=0
  if ! prepare_postgresql_target; then
    patch_log "Skipped PostgreSQL: could not identify the active Nextcloud database cluster."
    result=1
  fi
  if ! expire_postgresql_backups; then
    patch_log "Could not enforce 10-day retention for PostgreSQL prepatch backups."
    result=1
  fi
  return "$result"
}

load_prepatch_passphrase() {
  protected_install_record "$PROJECT/.env" || return 1
  PG_BORG_PASS=$(
    full_load_environment "$PROJECT/.env" || exit 1
    printf '%s' "${BORG_PASSPHRASE:-}"
  ) || return 1
  [[ -n "$PG_BORG_PASS" ]]
}

pg_borg() {
  BORG_PASSPHRASE="$PG_BORG_PASS" borg "$@"
}

prepatch_repo_encrypted() {
  local mode
  mode=$(pg_borg info --json "$PG_BACKUP_REPO" | jq -er '.encryption.mode') || return 1
  if ! full_borg_encryption_is_supported "$mode"; then
    patch_log "Refusing to use an unencrypted PostgreSQL prepatch repository."; return 1
  fi
}

expire_postgresql_backups() {
  [[ -e "$PG_BACKUP_REPO" ]] || return 0
  [[ -n "$PG_BORG_PASS" ]] || return 1
  prepatch_repo_encrypted || return 1
  local changes
  changes=$(pg_borg prune --list --keep-within=10d \
    --glob-archives '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]_[0-9][0-9]-[0-9][0-9]-[0-9][0-9]' \
    "$PG_BACKUP_REPO" 2>&1) ||
    { printf '%s\n' "$changes"; return 1; }
  if grep -q 'Pruning archive' <<< "$changes"; then
    pg_borg compact "$PG_BACKUP_REPO" || return 1
  fi
}

postgres_query() {
  PGPASSFILE="$PGPASS" PGCONNECT_TIMEOUT=5 psql -X -w -A -t -q -h 127.0.0.1 -p 5432 \
    -U "$PG_USER" -d "$PG_DB" -c "$1"
}

read_postgresql_major() {
  local version
  version=$(postgres_query 'SHOW server_version_num') || return 1
  [[ "$version" =~ ^[0-9]{6}$ && "$version" -ge 100000 ]] || return 1
  printf '%s\n' "$((10#$version / 10000))"
}

postgresql_healthy() {
  [[ "$(read_postgresql_major)" == "$PG_MAJOR" ]] || return 1
  # Exercise a read using Nextcloud's actual credentials and config as well.
  nextcloud_without_locks runuser -u www-data -- "$PATCH_PHP_BIN" "$PROJECT_WWW/occ" user:list --limit=1 >/dev/null
}

prepare_postgresql_target() {
  local password cluster_rows cluster
  local php_branch
  php_branch=$(full_record_value PHP_VER "$PROJECT/.env") || return 1
  [[ "$php_branch" =~ ^[0-9]+\.[0-9]+$ ]] || return 1
  PATCH_PHP_BIN="/usr/bin/php$php_branch"
  PG_DB=$(full_record_value NC_DB "$PROJECT/.env") || return 1
  PG_USER=$(full_record_value NC_DB_USER "$PROJECT/.env") || return 1
  password=$(full_record_value NC_DB_PASS "$PROJECT/.env") || return 1
  [[ "$PG_DB" =~ ^[a-z_][a-z0-9_]{0,62}$ && "$PG_USER" =~ ^[a-z_][a-z0-9_]{0,62}$ &&
     "$password" =~ ^[A-Za-z0-9]+$ ]] || return 1

  local -a occ=(nextcloud_without_locks runuser -u www-data -- "$PATCH_PHP_BIN" "$PROJECT_WWW/occ" config:system:get)
  local db_type db_host db_name db_user
  db_type=$("${occ[@]}" dbtype) || return 1
  db_host=$("${occ[@]}" dbhost) || return 1
  db_name=$("${occ[@]}" dbname) || return 1
  db_user=$("${occ[@]}" dbuser) || return 1
  [[ "$db_type" == pgsql && ( "$db_host" == 127.0.0.1 || "$db_host" == 127.0.0.1:5432 ) &&
     "$db_name" == "$PG_DB" && "$db_user" == "$PG_USER" ]] || return 1

  PGPASS="$WORK/pgpass"
  (umask 077; printf '127.0.0.1:5432:%s:%s:%s\n' "$PG_DB" "$PG_USER" "$password" > "$PGPASS") || return 1
  PG_MAJOR=$(read_postgresql_major) || return 1
  cluster_rows=$(pg_lsclusters -h) || return 1
  cluster=$(awk -v major="$PG_MAJOR" '
    $1 == major && $3 == 5432 && $4 == "online" { name=$2; ++matches }
    END { if (matches == 1) print name; else exit 1 }
  ' <<< "$cluster_rows") || return 1
  [[ "$cluster" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*$ ]] || return 1
  PG_UNIT="postgresql@${PG_MAJOR}-${cluster}.service"
}

postgresql_common_is_safe() {
  local cluster_rows
  cluster_rows=$(pg_lsclusters -h) || return 1
  awk 'NF { count++ } END { exit !(count == 1) }' <<< "$cluster_rows"
}

backup_postgresql_before_patch() (
  local stage stamp dump archive
  [[ -n "$PG_BORG_PASS" && -r "$PROJECT/backup-auth.key" && -r "$PROJECT/backup-auth.py" ]] || return 1
  umask 077
  install -d -m 0700 "$PROJECT/backups" || return 1
  if [[ ! -e "$PG_BACKUP_REPO" ]]; then
    pg_borg init --encryption=repokey "$PG_BACKUP_REPO" || return 1
  fi
  prepatch_repo_encrypted || return 1
  stage=$(mktemp -d "$PROJECT/backups/.pg-prepatch.XXXXXXXX") || return 1
  trap 'rm -rf -- "$stage"' EXIT
  mkdir -- "$stage/database" || return 1
  stamp=$(date -u '+%Y-%m-%d_%H-%M-%S') || return 1
  dump="database/nc_db_${stamp}.sql.gz"
  archive="$PG_BACKUP_REPO::$stamp"

  patch_log "Taking a 10-day encrypted PostgreSQL backup before the patch."
  (
    cd "$stage" || exit 1
    PGPASSFILE="$PGPASS" PGCONNECT_TIMEOUT=5 "/usr/lib/postgresql/${PG_MAJOR}/bin/pg_dump" -w \
      -h 127.0.0.1 -p 5432 -U "$PG_USER" -d "$PG_DB" | gzip > "$dump" || exit 1
    gzip -t -- "$dump" || exit 1
    python3 "$PROJECT/backup-auth.py" sign "$dump" "$dump" || exit 1
    pg_borg create --compression lz4 "$archive" database || exit 1
    pg_borg extract --stdout "$archive" "$dump" | cmp -s -- "$dump" - || exit 1
    pg_borg extract --stdout "$archive" "$dump.hmac" | cmp -s -- "$dump.hmac" -
  ) || return 1
  patch_log "Verified PostgreSQL backup: $archive"
  patch_log "Database restore command: bash $PROJECT/restore.sh db-prepatch $stamp"
)

nextcloud_web_healthy() {
  local domain body
  domain=$(full_record_value NC_DOMAIN "$PROJECT/.env") || return 1
  [[ "$domain" =~ ^[A-Za-z0-9][A-Za-z0-9.-]{0,252}$ ]] || return 1

  body=$(full_read_http_status "$domain" /etc/ssl/nextcloud/fallback.crt 10 --connect-timeout 4) || return 1
  full_status_is_ready <<< "$body"
}

php_healthy() {
  nextcloud_web_healthy || return 1
  nextcloud_without_locks runuser -u www-data -- "/usr/bin/php${PATCH_PHP_VERSION}" "$PROJECT_WWW/occ" user:list --limit=1 >/dev/null
}

postgres_metapackage_matches_cluster() {
  local package="$1" candidate="$2"
  apt-cache "${security_options[@]}" show "$package=$candidate" |
    awk -v major="$PG_MAJOR" '
      /^Depends:/ {
        for (i=2; i<=NF; i++) {
          word=$i
          gsub(/[,|]/, "", word)
          if (word ~ /^postgresql-(contrib-)?[0-9]+$/) {
            if (word == ("postgresql-" major) || word == ("postgresql-contrib-" major)) found=1
            else other=1
          }
        }
      }
      END { exit !(found && !other) }
    '
}

update_ubuntu_docker_packages() {
  local docker_version failures=0
  docker_version=$(installed_version docker.io) || docker_version=""
  if [[ -z "$docker_version" ]]; then
    if [[ -n "$(installed_version docker-ce)" ]]; then
      patch_log "Docker CE uses a separate package source; the Ubuntu patch job leaves it in place."
    fi
    return 0
  fi
  update_family docker.service docker.io containerd containerd-stable || failures=1
  update_family docker-compose-tool docker-compose-v2 || failures=1
  return "$failures"
}

verify_docker_containers() {
  (( ${#docker_running[@]} > 0 )) || return 0
  docker inspect --format '{{json .State}}' "${docker_running[@]}" |
    jq -se --argjson count "${#docker_running[@]}" '
      length == $count and all(.[]; .Running and (.Health.Status // "healthy") == "healthy")
    ' >/dev/null
}

restart_docker_units_if_needed() {
  local previous_docker="$1" current
  if [[ -n "${expected[containerd]:-}${expected[containerd-stable]:-}" ]]; then
    current=$(systemctl show -p InvocationID --value containerd.service) || return 1
    if [[ -n "$containerd_invocation" && "$current" == "$containerd_invocation" ]]; then
      systemctl restart containerd.service || return 1
    fi
  fi
  if [[ -n "${expected[docker.io]:-}" ]]; then
    current=$(systemctl show -p InvocationID --value docker.service) || return 1
    if [[ -n "$previous_docker" && "$current" == "$previous_docker" ]]; then
      systemctl restart docker.service || return 1
    fi
  fi
}

service_healthy() {
  local unit="$1"
  if [[ "$unit" == *.service ]]; then
    systemctl is-active --quiet "$unit" || return 1
  fi
  case "$unit" in
    docker.service)
      local docker_version
      docker_version=$(docker version --format '{{.Server.Version}}') &&
        [[ "$docker_version" =~ ^[0-9]+[.][0-9]+[.][0-9]+([-+~].*)?$ ]] &&
        dpkg --compare-versions "$docker_version" ge 28.0.0 &&
        systemctl is-active --quiet containerd.service &&
        verify_docker_containers && nextcloud_web_healthy ;;
    docker-compose-tool)
      local file
      docker compose version >/dev/null || return 1
      for file in /opt/nextcloud-docker/docker-compose.yml /opt/talk-hpb/docker-compose.yml; do
        [[ -f "$file" ]] || continue
        docker compose -f "$file" config --quiet || return 1
      done ;;
    apache2.service) apache2ctl configtest && nextcloud_web_healthy ;;
    redis-server.service) [[ "$(nextcloud_without_locks runuser -u www-data -- redis-cli -s /run/redis/redis.sock ping)" == PONG ]] && nextcloud_web_healthy ;;
    coturn.service) [[ -n "$(ss -H -lun 'sport = :3478')" ]] ;;
    postgresql@*.service) postgresql_healthy ;;
    php*-fpm.service) php_healthy ;;
    cron.service) [[ "$(systemctl show -p KillMode --value cron.service)" == process ]] ;;
    *) return 1 ;;
  esac
}

# These helpers share update_family's transaction-local state. No package
# selection or verification is carried over into the next family.
validate_apt_plan() {
  local unit="$1" plan="$2" action package
  while read -r action package _; do
    case "$action" in
      Inst|Conf)
        package=${package%%:*}
        if [[ -z "$package" || -z "${expected[$package]:-}" ]]; then
          patch_log "Skipped ${unit}; APT proposed a change outside the requested packages: $package."
          return 1
        fi
        if [[ "$action" == Inst ]]; then
          planned=true
          if [[ "$unit" == postgresql@*.service && "$package" == "postgresql-$PG_MAJOR" ]]; then
            pg_server_changed=true
          fi
        fi
        ;;
      Remv|Purg)
        patch_log "Skipped ${unit}; APT proposed removing a package. Review this package family manually."
        return 1 ;;
    esac
  done <<< "$plan"
}

verify_installed_packages() {
  local package version
  for package in "${!expected[@]}"; do
    if ! version=$(installed_version "$package") || [[ "$version" != "${expected[$package]}" ]]; then
      patch_log "Security candidate was not installed for $package."
      return 1
    fi
    printf '%s\n' "$version" > "$STATE/$package" || return 1
  done
}

verify_patched_service() {
  local unit="$1" invocation="$2" pg_server_changed="$3" after
  if [[ "$unit" == docker.service ]]; then
    restart_docker_units_if_needed "$invocation" || return 1
  elif [[ "$unit" == *.service ]]; then
    after=$(systemctl show -p InvocationID --value "$unit") || return 1
    if [[ -n "$invocation" && "$after" == "$invocation" ]] &&
       { [[ "$unit" != postgresql@*.service ]] || $pg_server_changed; }; then
      systemctl restart "$unit" || { patch_log "Could not restart ${unit}."; return 1; }
    fi
  fi

  local attempts=10 attempt
  if [[ "$unit" == docker.service ]]; then attempts=60; fi
  for ((attempt=0; attempt<attempts; attempt++)); do
    if service_healthy "$unit" >/dev/null 2>&1; then
      patch_log "${unit} passed its post-update health check."
      case "$unit" in
        tls-tools|download-tools|network-tools|postgresql@*.service)
          patch_log "Review needrestart output above for processes still using old shared libraries." ;;
      esac
      return 0
    fi
    sleep 2
  done
  patch_log "${unit} failed its post-update health check."
  if [[ "$unit" == *.service ]]; then systemctl status "$unit" --no-pager || true; fi
  return 1
}

update_family() {
  local unit="$1" pkg version candidate invocation="" plan
  local planned=false pg_server_changed=false containerd_invocation="" running
  local -a docker_running=()
  shift
  if $PATCH_RUN_FAILED; then
    patch_log "Skipped ${unit}; a previous package transaction or post-update check failed."
    return 1
  fi
  local -a allowed=() requested=()
  local -A expected=()
  if [[ "$unit" == *.service ]] && ! systemctl is-active --quiet "$unit"; then
    patch_log "Skipped ${unit}; service is not active."
    return 0
  fi
  local origin_label="${PATCH_ORIGIN_LABEL:-official Ubuntu security}"
  local origin_pin="${PATCH_ORIGIN_PIN:-release o=Ubuntu,a=${series}-security}"
  local preferences="${PATCH_PREFERENCES:-$WORK/preferences}"

  for pkg in "$@"; do
    version=$(installed_version "$pkg") || continue
    [[ -n "$version" ]] || continue
    if grep -Fxq -- "$pkg" <<< "$held"; then
      patch_log "Skipped held package: $pkg."
    elif ! package_version_known "$pkg" "$version"; then
      PATCH_PACKAGE_GAPS=true
      patch_log "Skipped $pkg ($version); installed version could not be matched to the approved source."
    else
      printf '%s\n' "$version" > "$STATE/$pkg" || return 1
      allowed+=("$pkg")
    fi
  done
  (( ${#allowed[@]} > 0 )) || return 0

  # The resolver can use installed dependencies. It cannot install, remove or
  # upgrade packages outside the explicitly approved part of this family.
  cat > "$preferences" <<APT || return 1
Package: ${allowed[*]}
Pin: ${origin_pin}
Pin-Priority: 500

Package: *
Pin: release *
Pin-Priority: -1
APT
  for pkg in "${allowed[@]}"; do
    version=$(<"$STATE/$pkg")
    candidate=$(apt-cache "${security_options[@]}" policy "$pkg" | awk '/^[[:space:]]*Candidate:/ { print $2 }') || return 1
    if [[ -n "$candidate" && "$candidate" != '(none)' ]] &&
       dpkg --compare-versions "$candidate" gt "$version"; then
      if [[ "$pkg" == postgresql || "$pkg" == postgresql-contrib ]] &&
         ! postgres_metapackage_matches_cluster "$pkg" "$candidate"; then
        patch_log "Skipped $pkg; candidate might select a different PostgreSQL major branch."
        continue
      fi
      requested+=("$pkg=$candidate")
      expected[$pkg]="$candidate"
    fi
  done
  if (( ${#requested[@]} == 0 )); then
    patch_log "No pending ${origin_label} update for the eligible packages of ${unit}."
    return 0
  fi
  if ! service_healthy "$unit"; then
    patch_log "Skipped ${unit}; the pre-update health check failed."
    return 1
  fi
  if [[ "$unit" == *.service ]]; then
    invocation=$(systemctl show -p InvocationID --value "$unit") || return 1
  fi

  local -a install_flags=(--only-upgrade --no-install-recommends --no-remove)
  if ! plan=$(apt-get "${security_options[@]}" -s "${install_flags[@]}" install "${requested[@]}" 2>&1); then
    printf '%s\n' "$plan"
    patch_log "Skipped ${unit}; this patch needs an additional APT change or a held package."
    return 1
  fi
  validate_apt_plan "$unit" "$plan" || return 1
  if ! $planned; then
    patch_log "No package change is needed for ${unit}."
    return 0
  fi
  if [[ "$unit" == docker.service ]]; then
    running=$(docker ps --no-trunc --quiet) || return 1
    if [[ -n "$running" ]]; then mapfile -t docker_running <<< "$running"; fi
    containerd_invocation=$(systemctl show -p InvocationID --value containerd.service) || return 1
    if ! verify_docker_containers; then
      patch_log "Skipped Docker; a running container failed its pre-update health check."
      return 1
    fi
  fi
  if [[ "$unit" == postgresql@*.service ]] && ! backup_postgresql_before_patch; then
    patch_log "PostgreSQL patch skipped: a verified prepatch database backup could not be created."
    return 1
  fi

  patch_log "Applying ${origin_label} updates: ${requested[*]}"
  if DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get "${security_options[@]}" \
       -o APT::Get::AutomaticRemove=false -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
       -y "${install_flags[@]}" install "${requested[@]}"; then
    if verify_installed_packages && verify_patched_service "$unit" "$invocation" "$pg_server_changed"; then
      return 0
    fi
  else
    patch_log "APT failed for ${unit}. Check the package and service state before retrying."
    if [[ "$unit" == *.service ]]; then systemctl status "$unit" --no-pager || true; fi
  fi
  PATCH_RUN_FAILED=true
  return 1
}

run_security_update "$@"
FULL_PATCH_TOOL

  configure_patch_job /etc/cron.d/nextcloud-service-security \
    '*/15 * * * * root /opt/nextcloud/run-daily.sh patches' \
    '30 4 * * * root /opt/nextcloud/service-security-update.sh >> /var/log/nextcloud/service-security-update.log 2>&1'
  record_nextcloud_patch_country
  configure_nextcloud_unattended_policy
  configure_patch_job /etc/cron.d/nextcloud-pg-prepatch-retention \
    '*/15 * * * * root /opt/nextcloud/run-daily.sh prune' \
    '15 5 * * * root /opt/nextcloud/service-security-update.sh --prune-prepatch >> /var/log/nextcloud/service-security-update.log 2>&1'
}

configure_patch_job() {
  local cron_file="$1" schedule="$2" old
  shift 2
  for old in "$@"; do
    if [[ -n "$old" && -f "$cron_file" && ! -L "$cron_file" && $(<"$cron_file") == "$old" ]]; then
      printf '%s\n' "$schedule" > "$cron_file"
      break
    fi
  done
  if [[ -e "$cron_file" || -L "$cron_file" ]]; then
    if [[ -L "$cron_file" || ! -f "$cron_file" ]] || ! grep -Fxq -- "$schedule" "$cron_file"; then
      warn "Existing schedule retained. Review ${cron_file}."
      return 0
    fi
  else
    printf '%s\n' "$schedule" > "$cron_file"
    chmod 0644 "$cron_file"
  fi
  ok "Scheduled ${cron_file}."
}

configure_cron_and_tools() {
  info "Installing cron jobs and maintenance scripts..."
  install -d -m 0700 "$PROJECT_DIR/job-state"
  write_runtime_file "$PROJECT_DIR/run-daily.sh" 0750 <<'DAILY'
#!/usr/bin/env bash
set -Eeuo pipefail
ROOT=/opt/nextcloud
job="${1:?missing job}"
case "$job" in
  backup)        command=("$ROOT/backup.sh"); log=/var/log/nextcloud/backup.log; not_before=120 ;;
  update)        command=("$ROOT/auto-update.sh"); log=/var/log/nextcloud/autoupdate.log; not_before=195 ;;
  docker)
    export TZ=Asia/Tehran
    command=("$ROOT/docker-update.sh"); log=/var/log/nextcloud/docker-update.log; not_before=180 ;;
  patches)       command=("$ROOT/service-security-update.sh"); log=/var/log/nextcloud/service-security-update.log; not_before=270 ;;
  prune)         command=("$ROOT/service-security-update.sh" --prune-prepatch); log=/var/log/nextcloud/service-security-update.log; not_before=315 ;;
  *) exit 2 ;;
esac
exec >> "$log" 2>&1
exec 8>"$ROOT/job-state/$job.lock"
flock -n 8 || exit 0
# Recover interrupted Elasticsearch cutovers independently of the nightly window.
if [[ "$job" == docker && -d /opt/nextcloud-docker/.elasticsearch-cutover ]]; then
  "${command[@]}" --recover-elasticsearch
  exit
fi
read -r day hour minute < <(date '+%F %H %M')
(( 10#$hour * 60 + 10#$minute >= not_before )) || exit 0
stamp="$ROOT/job-state/$job.last-success"
[[ ! -f "$stamp" || "$(<"$stamp")" != "$day" ]] || exit 0
# Other maintenance jobs retry in the next hour. Docker checks once each night.
attempt="$ROOT/job-state/$job.last-attempt"
if [[ -f "$attempt" ]]; then
  last_attempt=$(<"$attempt")
  if [[ "$last_attempt" == "$day $hour" || ( "$job" == docker && "$last_attempt" == "$day "* ) ]]; then
    exit 0
  fi
fi
printf '%s\n' "$day $hour" > "$attempt"
if "${command[@]}"; then
  printf '%s\n' "$day" > "$stamp.tmp"
  mv -f -- "$stamp.tmp" "$stamp"
else
  rc=$?
  if [[ "$job" == docker && "$rc" == 75 ]]; then
    rm -- "$attempt"
    printf '[%s] Docker maintenance lock busy; will retry at the next interval.\n' "$(date -Is)"
    exit "$rc"
  fi
  if [[ "$job" == docker ]]; then
    printf '[%s] Docker update check exited with %s; will check again the next night.\n' "$(date -Is)" "$rc"
    exit "$rc"
  fi
  printf '[%s] %s exited with %s; will retry in the next hourly slot.\n' "$(date -Is)" "$job" "$rc"
  exit "$rc"
fi
DAILY
  configure_service_security_updates

  configure_patch_job /etc/cron.d/nextcloud \
    "*/5 * * * * root /usr/bin/flock --close -w 30 -s $MAINTENANCE_LOCK /usr/sbin/runuser -u www-data -- /usr/bin/php${PHP_VER} -f ${NCWWW_DIR}/cron.php > /dev/null 2>&1" \
    "*/5 * * * * www-data flock -w 30 -s $MAINTENANCE_LOCK /usr/bin/php${PHP_VER} -f ${NCWWW_DIR}/cron.php > /dev/null 2>&1" \
    "*/5 * * * * www-data flock -n -s $MAINTENANCE_LOCK /usr/bin/php${PHP_VER} -f ${NCWWW_DIR}/cron.php > /dev/null 2>&1" \
    "*/5 * * * * www-data php -f ${NCWWW_DIR}/cron.php > /dev/null 2>&1" \
    "*/5 * * * * www-data /usr/bin/php${PHP_VER} -f ${NCWWW_DIR}/cron.php > /dev/null 2>&1"
  configure_patch_job /etc/cron.d/nextcloud-calendar \
    "*/5 * * * * root /usr/bin/flock --close -w 30 -s $MAINTENANCE_LOCK /usr/sbin/runuser -u www-data -- /usr/bin/php${PHP_VER} -f ${NCWWW_DIR}/occ dav:send-event-reminders > /dev/null 2>&1" \
    "*/5 * * * * www-data flock -w 30 -s $MAINTENANCE_LOCK /usr/bin/php${PHP_VER} -f ${NCWWW_DIR}/occ dav:send-event-reminders > /dev/null 2>&1" \
    "*/5 * * * * www-data flock -n -s $MAINTENANCE_LOCK /usr/bin/php${PHP_VER} -f ${NCWWW_DIR}/occ dav:send-event-reminders > /dev/null 2>&1" \
    "*/5 * * * * www-data php -f ${NCWWW_DIR}/occ dav:send-event-reminders > /dev/null 2>&1" \
    "*/5 * * * * www-data /usr/bin/php${PHP_VER} -f ${NCWWW_DIR}/occ dav:send-event-reminders > /dev/null 2>&1"
  configure_patch_job /etc/cron.d/nextcloud-fulltextsearch \
    "*/15 * * * * root /usr/bin/flock --close -w 30 -s $MAINTENANCE_LOCK /usr/sbin/runuser -u www-data -- /usr/bin/php${PHP_VER} -f ${NCWWW_DIR}/occ fulltextsearch:index > /dev/null 2>&1" \
    "*/15 * * * * www-data flock -w 30 -s $MAINTENANCE_LOCK /usr/bin/php${PHP_VER} -f ${NCWWW_DIR}/occ fulltextsearch:index > /dev/null 2>&1" \
    "*/15 * * * * www-data flock -n -s $MAINTENANCE_LOCK /usr/bin/php${PHP_VER} -f ${NCWWW_DIR}/occ fulltextsearch:index > /dev/null 2>&1" \
    "*/15 * * * * www-data php -f ${NCWWW_DIR}/occ fulltextsearch:index > /dev/null 2>&1" \
    "*/15 * * * * www-data /usr/bin/php${PHP_VER} -f ${NCWWW_DIR}/occ fulltextsearch:index > /dev/null 2>&1"
  write_runtime_file "$PROJECT_DIR/docker-update.sh" 0750 <<'FULL_DOCKER_UPDATE'
#!/usr/bin/env bash
set -Eeuo pipefail
source /opt/nextcloud/lib/runtime.sh
source /opt/nextcloud/lib/talk.sh
full_load_environment /opt/nextcloud/.env
exec 9<>/run/lock/nextcloud-maintenance/service.lock
flock -n 9 || exit 75

log_file=/var/log/nextcloud/docker-update.log
occ=(nextcloud_without_locks runuser -u www-data -- "/usr/bin/php$PHP_VER" /var/www/nextcloud/occ)

log_update() {
  printf '[%s] %s\n' "$(full_timestamp)" "$*"
}

managed_compose_file() {
  local path="$1"
  [[ -d "$path" && ! -L "$path" && "$(stat -c '%u:%a' "$path")" == 0:700 &&
     -f "$path/docker-compose.yml" && ! -L "$path/docker-compose.yml" &&
     "$(stat -c '%u:%a' "$path/docker-compose.yml")" =~ ^0:6(00|40|44)$ ]]
}

talk_nats_health() {
  local token
  [[ -f "$project/config/nats.conf" && ! -L "$project/config/nats.conf" &&
     "$(stat -c '%u' "$project/config/nats.conf")" == 0 ]] || return 1
  token=$(sed -nE 's/^authorization \{ token: "([[:alnum:]]+)" \}$/\1/p' "$project/config/nats.conf") || return 1
  full_nats_authenticated "$token"
}

service_health() {
  case "$1" in
    whiteboard) curl --noproxy '*' -fsS --max-time 4 http://127.0.0.1:3002/ | grep -Ei 'whiteboard' ;;
    imaginary) curl --noproxy '*' -fsS --max-time 4 http://127.0.0.1:9000/health | grep -Ei 'uptime|ok' ;;
    euro-office)
      curl --disable --noproxy '*' -fsS --max-time 6 http://127.0.0.1:9980/healthcheck | grep -Fx true &&
        curl --disable --noproxy '*' -fsS --max-time 8 http://127.0.0.1:9980/hosting/discovery |
          grep -F '<wopi-discovery' ;;
    nats) talk_nats_health ;;
    signaling)
      talk_nats_health &&
        curl --disable --noproxy '*' -fsS --max-time 5 http://127.0.0.1:8081/api/v1/welcome |
          jq -e '.version | strings | length > 0' >/dev/null &&
        { [[ "${HPB_OK:-false}" != true ]] || full_hpb_is_compatible "$NC_DOMAIN"; } ;;
    harp)
      curl --noproxy '*' -sS --max-time 4 http://127.0.0.1:8780/ | grep -Ei 'not found|harp|ok' &&
        "${occ[@]}" app_api:daemon:list 2>/dev/null | grep -F harp_local ;;
  esac
}

running_image() {
  local id
  id=$("${compose[@]}" ps --status running -q "$1") || return 1
  [[ -n "$id" ]] || return 1
  docker inspect --format '{{.Image}}' "$id"
}

wait_health() {
  local service="$1" expected="$2" attempt attempts=45
  # Euro-Office initializes its document workers and fonts during startup.
  if [[ "$service" == euro-office ]]; then attempts=90; fi
  for ((attempt=0; attempt<attempts; attempt++)); do
    if [[ "$(running_image "$service")" == "$expected" ]] && service_health "$service" >/dev/null; then
      return 0
    fi
    sleep 3
  done
  return 1
}

latest_elasticsearch_patch() {
  local branch="$1" tags patch
  [[ "$branch" =~ ^[0-9]+\.[0-9]+$ ]] || return 1
  if tags=$(curl --disable --proto '=https' -fsS --max-time 15 \
      "https://api.github.com/repos/elastic/elasticsearch/git/matching-refs/tags/v$branch.") &&
     patch=$(jq -er --arg prefix "refs/tags/v$branch." '
       [.[] | .ref | select(startswith($prefix)) | ltrimstr("refs/tags/v") |
        select(test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))]
       | max_by(split(".") | map(tonumber)) // empty
     ' <<< "$tags"); then
    printf '%s\n' "$patch"
    return 0
  fi
  tags=$(curl --disable --proto '=https' -fsS --max-time 20 \
    "https://hub.docker.com/v2/namespaces/library/repositories/elasticsearch/tags?name=$branch.&page_size=100") ||
    return 1
  jq -er --arg branch "$branch" '
    if .next != null or (.results | type) != "array" then error("Incomplete image list")
    else
      [.results[].name | select(startswith($branch + ".")) |
       select(test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))]
      | max_by(split(".") | map(tonumber)) // error("No patch tag found")
    end
  ' <<< "$tags"
}

es_wait_for_version() {
  local url="$1" version="$2" attempt
  for ((attempt=0; attempt<45; attempt++)); do
    if full_elasticsearch_request --max-time 3 "$url/_cluster/health" 2>/dev/null |
       jq -e '.timed_out == false and (.status == "green" or .status == "yellow")' >/dev/null &&
       full_elasticsearch_request --max-time 3 "$url/" |
       jq -e --arg version "$version" '.version.number == $version' >/dev/null; then
      return 0
    fi
    sleep 3
  done
  return 1
}

es_set_staging_compose() {
  stage=(docker compose --project-directory "$project" -p "nextcloud-es-stage-${new_volume##*-}"
    -f "$state/stage.json")
}

es_finish_upgrade() {
  local old_image old_version new_volume
  local -a stage
  [[ -d "$state" && ! -L "$state" && "$(stat -c '%u:%a' -- "$state")" == 0:700 ]] || return 1
  read -r old_image old_version new_volume < "$state/previous" || return 1
  [[ "$old_image" =~ ^sha256:[a-f0-9]{64}$ && "$old_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ &&
     "$new_volume" =~ ^nextcloud-docker_nc-elasticsearch-data-[a-f0-9]{12}$ ]] || return 1
  es_set_staging_compose

  if [[ ! -f "$state/committed" ]]; then
    if [[ -f "$state/switching" ]]; then
      log_update "Elasticsearch: restoring $old_version and its original data volume."
      docker image tag "$old_image" "$ref" || return 1
      if ! cmp -s "$project/docker-compose.yml" "$state/original.yml" ||
         [[ "$(running_image elasticsearch)" != "$old_image" ]]; then
        write_runtime_file "$project/docker-compose.yml" 0600 < "$state/original.yml" &&
          "${compose[@]}" up -d --no-deps --pull never --force-recreate elasticsearch || return 1
      fi
    fi
    if [[ -f "$state/frozen" || -f "$state/switching" ]]; then
      [[ "$(running_image elasticsearch)" == "$old_image" ]] &&
        es_wait_for_version "$source_url" "$old_version" || return 1
      if [[ -f "$state/frozen" ]]; then
        full_elasticsearch_request --max-time 20 -X PUT "$source_url/nextcloud/_settings" \
          --data '{"index.blocks.write":null}' |
          jq -e '.acknowledged == true' >/dev/null || return 1
      fi
      log_update "Elasticsearch: $old_version is healthy again."
    fi
  fi

  "${stage[@]}" down --timeout 20 >/dev/null || return 1
  if [[ ! -f "$state/committed" ]]; then
    local volumes
    volumes=$(docker volume ls --format '{{.Name}}') || return 1
    if grep -Fxq -- "$new_volume" <<< "$volumes"; then
      docker volume rm "$new_volume" >/dev/null || return 1
    fi
  fi
  # Rename first so an interruption during cleanup cannot leave a partial journal.
  mv -T -- "$state" "$state.finished" || return 1
  rm -rf -- "$state.finished"
}

es_has_headroom() {
  local model="$1" heap available mount index_kb free_kb
  heap=$(jq -er '.services.elasticsearch.environment.ES_JAVA_OPTS |
    capture("^-Xms[0-9]+m -Xmx(?<heap>[0-9]+)m$").heap | tonumber' <<< "$model") || return 1
  available=$(awk '/^MemAvailable:/ { print int($2 / 1024); exit }' /proc/meminfo) || return 1
  # Budget for the JVM heap, native memory and a margin for the running stack.
  (( available >= 2 * heap + 512 )) || return 1
  mount=$(docker volume inspect --format '{{.Mountpoint}}' "$current_volume") || return 1
  [[ "$mount" == /* && -d "$mount" ]] || return 1
  index_kb=$(timeout 30 du -ks -- "$mount" | awk '{print $1}') || return 1
  free_kb=$(df -Pk -- "$mount" | awk 'NR == 2 {print $4}') || return 1
  [[ "$index_kb" =~ ^[0-9]+$ && "$free_kb" =~ ^[0-9]+$ ]] || return 1
  (( free_kb >= 2 * index_kb + 1048576 ))
}

es_prepare_compose() {
  local model="$1" current_volume="$2" candidate_model
  # Adapt only the managed top-level volume entry, then compare resolved models.
  awk -v volume="$new_volume" '
    /^volumes:[[:space:]]*$/ { in_volumes=1; print; next }
    /^[^[:space:]#]/ { in_volumes=0; target=0 }
    /^  [^[:space:]#]/ { target=0 }
    in_volumes && /^  nc-elasticsearch-data:[[:space:]]*$/ {
      print; print "    name: " volume; target=1; found++; next
    }
    target && /^    name:[[:space:]]*/ { next }
    { print }
    END { if (found != 1) exit 1 }
  ' "$work/original.yml" > "$work/next.yml" || return 1

  candidate_model=$("${compose[@]}" -f "$work/next.yml" config --format json) || return 1
  cmp -s <(jq -cS --arg volume "$new_volume" '.volumes["nc-elasticsearch-data"].name = $volume' <<< "$model") \
    <(jq -cS . <<< "$candidate_model") || return 1
  [[ "$current_volume" != "$new_volume" ]] || return 1

  jq --arg image "$candidate_ref" --arg volume "$new_volume" '
    {services: {candidate: (.services.elasticsearch |
      {environment, ulimits:(.ulimits // {})} |
      .image = $image | .restart = "no" | .pull_policy = "never" | .oom_score_adj = 500 |
      .environment["reindex.remote.whitelist"] = "elasticsearch:9200" |
      .environment["cluster.name"] = "nextcloud-es-staging" |
      .networks = {default: null} |
      .volumes = ["nc-elasticsearch-data:/usr/share/elasticsearch/data"] |
      .ports = [{target:9200, published:"0", protocol:"tcp", host_ip:"127.0.0.1"}])},
      networks:{default:{name:"nextcloud-docker_default",external:true}},
      volumes:{"nc-elasticsearch-data":{name:$volume,external:true}}}
  ' <<< "$model" > "$work/stage.json"
}

es_inspect_cluster() {
  local indices
  indices=$(full_elasticsearch_request --max-time 15 "$source_url/_resolve/index/*?expand_wildcards=all") || return 1
  jq -e '
    def elastic_history: . == ".logs-elasticsearch.deprecation-default" or . == "ilm-history-7";
    [.indices[] | select((.attributes | index("system")) != null) | .name] as $system |
    [.indices[] | select((.attributes | index("system")) == null and
      ((.data_stream // "" | elastic_history) and (.name | startswith(".ds-")) | not))] as $indices |
    ($indices | length) == 1 and $indices[0].name == "nextcloud" and
    ($indices[0].attributes | index("open")) != null and
    all(.aliases[]; .name == ".security" and all(.indices[]; . as $name | $system | index($name) != null)) and
    all(.data_streams[]; .name | elastic_history)
  ' <<< "$indices" >/dev/null || return 1
  full_elasticsearch_request --max-time 15 "$source_url/nextcloud" |
    jq -e '.nextcloud | select((.aliases | length) == 0 and
      ((.settings.index.blocks // {}) | all(.[]; . == "false")) and
      (.settings.index.final_pipeline // "_none") == "_none") |
      {mappings, settings} | del(.settings.index |
        .uuid, .creation_date, .provided_name, .version, .history_uuid, .verified_before_close, .blocks)
    ' > "$state/index.json" || return 1

  full_elasticsearch_request --max-time 15 "$source_url/_cluster/settings" |
    jq -e '.persistent == {} and .transient == {}' >/dev/null &&
    full_elasticsearch_request --max-time 15 "$source_url/_security/user" |
    jq -e 'to_entries | all(.value.metadata._reserved == true)' >/dev/null &&
    full_elasticsearch_request --max-time 15 "$source_url/_security/role" |
    jq -e 'to_entries | all(.value.metadata._reserved == true)' >/dev/null &&
    full_elasticsearch_request --max-time 15 "$source_url/_security/api_key?active_only=true" |
    jq -e '.api_keys == []' >/dev/null
}

# Elasticsearch returns named objects for legacy templates and lists for the
# other two APIs. Creation and modification timestamps are read-only metadata.
es_list_templates() {
  local url="$1" kind="$2"
  full_elasticsearch_request --max-time 20 "$url/$kind" |
    jq -ceS --arg kind "$kind" '
      def definition:
        select(type == "object") |
        del(.created_date, .created_date_millis, .modified_date, .modified_date_millis);
      if $kind == "_template" then
        if type == "object" and all(.[]; type == "object") then .
        else error("Unexpected legacy templates") end
      else
        .[($kind | ltrimstr("_")) + "s"] |
        if type == "array" and all(.[]; (.name | type) == "string" and
          (.[$kind | ltrimstr("_")] | type) == "object") then
          map({key:.name,value:(.[$kind | ltrimstr("_")] | definition)}) | from_entries
        else error("Unexpected template list") end
      end
    '
}

es_stage_templates() {
  local target="$1" kind name body original expected current
  # Component templates must exist before composable templates refer to them.
  for kind in _component_template _index_template _template; do
    original="$state/$kind.source.json"
    expected="$state/$kind.json"
    current="$state/$kind.candidate.json"
    es_list_templates "$source_url" "$kind" > "$original" &&
      es_list_templates "$target" "$kind" > "$current" || return 1

    # Preserve newer definitions supplied by Elasticsearch for its own templates.
    # The old Stack Monitoring templates predate the managed metadata flag.
    if ! jq -ceS --arg kind "$kind" --slurpfile current "$current" '
      def vendor_update($entry; $new):
        ($entry.value.version | type) == "number" and ($new.version | type) == "number" and
        $new.version > $entry.value.version and (
          ($entry.value._meta.managed == true and $entry.value._meta == $new._meta) or
          ($kind == "_index_template" and
            ($entry.key | test("^\\.monitoring-(beats|es|kibana|logstash)-mb$")) and
            $entry.value._meta == null and $new._meta == null and
            $entry.value.index_patterns == $new.index_patterns));
      with_entries(. as $entry | $current[0][$entry.key] as $new |
        if $new == null or $new == .value then .
        elif vendor_update($entry; $new) then .value = $new
        else error("Conflicting template " + ($entry.key | @json)) end)
    ' "$original" > "$expected"; then
      log_update "Elasticsearch: conflicting $kind definitions; kept the current release."
      return 1
    fi
    jq -c --slurpfile current "$current" '
      to_entries[] | select(. as $entry | $current[0] | has($entry.key) | not)
    ' "$expected" > "$state/templates-to-create" || return 1
    while IFS= read -r body; do
      name=$(jq -er '.key | select(length > 0 and . != "." and . != "..") | @uri' <<< "$body") || return 1
      jq -ce '.value' <<< "$body" > "$state/template-body.json" || return 1
      full_elasticsearch_request --max-time 25 --globoff --path-as-is -X PUT \
        "$target/$kind/$name?create=true" --data-binary "@$state/template-body.json" |
        jq -e '.acknowledged == true' >/dev/null || return 1
    done < "$state/templates-to-create"
  done
  es_verify_templates "$target"
}

es_verify_templates() {
  local target="$1" kind current
  for kind in _component_template _index_template _template; do
    current="$state/templates-check.json"
    es_list_templates "$target" "$kind" > "$current" || return 1
    # Extra built-in templates on the new release may coexist with the originals.
    jq -e --slurpfile expected "$state/$kind.json" '
      . as $actual | $expected[0] | to_entries | all(.[]; $actual[.key] == .value)
    ' "$current" >/dev/null || return 1
    if [[ "$target" != "$source_url" ]]; then
      es_list_templates "$source_url" "$kind" > "$current" &&
        cmp -s "$state/$kind.source.json" "$current" || return 1
    fi
  done
}

es_sample_search() {
  local url="$1"
  full_elasticsearch_request --max-time 20 "$url/nextcloud/_search" \
    --data-binary "@$state/search.json" |
    jq -cSe 'select(.timed_out == false and ._shards.failed == 0) |
      [.hits.hits[] | {id: ._id, document: ._source}] | sort_by(.id)'
}

es_verify_index() {
  local url="$1" count actual
  count=$(full_elasticsearch_request --max-time 20 "$url/nextcloud/_count" |
    jq -er 'select(._shards.failed == 0) | .count | numbers') || return 1
  [[ "$count" == "$expected_count" ]] || return 1
  actual=$(es_sample_search "$url") || return 1
  [[ "$actual" == "$expected_search" ]]
}

es_list_pipelines() {
  full_elasticsearch_request --max-time 5 "$1/_ingest/pipeline" |
    jq -ceS 'select(type == "object") | map_values(
      del(.created_date, .created_date_millis, .modified_date, .modified_date_millis))'
}

es_prepare_index() {
  local target_url="$1" attempt
  es_list_pipelines "$source_url" > "$state/pipelines.source" || return 1

  # Elasticsearch can report healthy shards before the packaged pipelines are
  # registered. Wait for that asynchronous initialization before comparing.
  for ((attempt=0; attempt<15; attempt++)); do
    if es_list_pipelines "$target_url" > "$state/pipelines.candidate" 2>/dev/null &&
      jq -e --slurpfile candidate "$state/pipelines.candidate" '
        type == "object" and (del(.attachment) | to_entries |
          all(.[]; $candidate[0][.key] == .value))
      ' "$state/pipelines.source" >/dev/null; then
      break
    fi
    sleep 2
  done
  if (( attempt == 15 )); then
    log_update "Elasticsearch: the candidate could not match the source ingest pipelines."
    return 1
  fi
  if jq -e 'has("attachment")' "$state/pipelines.source" >/dev/null; then
    jq -e '.attachment' "$state/pipelines.source" > "$state/attachment.json" &&
      full_elasticsearch_request --max-time 20 -X PUT "$target_url/_ingest/pipeline/attachment" \
        --data-binary "@$state/attachment.json" | jq -e '.acknowledged == true' >/dev/null ||
      { log_update "Elasticsearch: could not restore the Nextcloud attachment pipeline."; return 1; }
  fi
  full_elasticsearch_request --max-time 20 -X PUT "$target_url/nextcloud" \
    --data-binary "@$state/index.json" | jq -e '.acknowledged == true' >/dev/null
}

es_copy_index() {
  local target_url="$1" sample
  # The add-block API waits for in-flight writes to complete on all shards.
  touch "$state/frozen" && sync -f "$state" || return 1
  full_elasticsearch_request --max-time 45 -X PUT "$source_url/nextcloud/_block/write" |
    jq -e '.acknowledged and .shards_acknowledged' >/dev/null || return 1
  full_elasticsearch_request --max-time 20 -X POST "$source_url/nextcloud/_refresh" |
    jq -e '._shards.failed == 0' >/dev/null || return 1

  expected_count=$(full_elasticsearch_request --max-time 20 "$source_url/nextcloud/_count" |
    jq -er 'select(._shards.failed == 0) | .count | numbers') || return 1
  sample=$(full_elasticsearch_request --max-time 20 "$source_url/nextcloud/_search?size=8&_source=false" |
    jq -ce 'select(.timed_out == false and ._shards.failed == 0) | [.hits.hits[]._id]') || return 1
  jq -n --argjson ids "$sample" '
    {size:8,query:(if ($ids | length) > 0 then {ids:{values:$ids}} else {match_none:{}} end)}
  ' > "$state/search.json" || return 1
  expected_search=$(es_sample_search "$source_url") || return 1

  # Keep the remote password out of both process arguments and the log.
  printf '%s\n' "$ELASTIC_PASSWORD" | jq -Rn '
    input as $password |
    {source:{remote:{host:"http://elasticsearch:9200",username:"elastic",password:$password},index:"nextcloud",size:100},
     dest:{index:"nextcloud",version_type:"external",pipeline:"_none"}}
  ' > "$state/reindex.json" || return 1
  local copied=0
  full_elasticsearch_request --max-time 600 -X POST "$target_url/_reindex?refresh=true" \
    --data-binary "@$state/reindex.json" |
    jq -e --argjson count "$expected_count" '
      .timed_out == false and .failures == [] and .version_conflicts == 0 and .total == $count and .created == $count
    ' >/dev/null && copied=1
  rm -f -- "$state/reindex.json" || return 1
  [[ "$copied" == 1 ]] && es_verify_index "$target_url"
}

es_switch_to_patch() {
  local port target_url candidate_container expected_count expected_search
  docker volume create --label com.docker.compose.project=nextcloud-docker \
    --label com.docker.compose.volume=nc-elasticsearch-data "$new_volume" >/dev/null &&
    "${stage[@]}" up -d --pull never candidate || return 1
  candidate_container=$("${stage[@]}" ps -q --status running candidate) || return 1
  [[ -n "$candidate_container" && "$(docker inspect --format '{{.Image}}' "$candidate_container")" == "$candidate" ]] ||
    return 1
  port=$("${stage[@]}" port candidate 9200) || return 1
  [[ "$port" =~ ^127\.0\.0\.1:[0-9]+$ ]] || return 1
  target_url="http://$port"

  es_wait_for_version "$target_url" "$patch" || { log_update "Elasticsearch: staging health check failed."; return 1; }
  es_inspect_cluster || { log_update "Elasticsearch: cannot migrate this index or cluster configuration."; return 1; }
  # Create the existing index from its explicit settings before restoring templates.
  es_prepare_index "$target_url" || { log_update "Elasticsearch: could not prepare the existing index."; return 1; }
  es_stage_templates "$target_url" || { log_update "Elasticsearch: template transfer or verification failed."; return 1; }
  es_copy_index "$target_url" && es_verify_templates "$target_url" ||
    { log_update "Elasticsearch: index or template verification failed."; return 1; }

  "${stage[@]}" down --timeout 20 >/dev/null || return 1
  touch "$state/switching" && sync -f "$state" || return 1
  docker image tag "$candidate" "$ref" &&
    write_runtime_file "$project/docker-compose.yml" 0600 < "$state/next.yml" &&
    "${compose[@]}" up -d --no-deps --pull never --force-recreate elasticsearch &&
    [[ "$(running_image elasticsearch)" == "$candidate" ]] &&
    es_wait_for_version "$source_url" "$patch" && es_verify_index "$source_url" &&
    es_verify_templates "$source_url" &&
    timeout 90 "${occ[@]}" fulltextsearch:test --no-interaction >/dev/null 2>&1 || return 1
  touch "$state/committed" || return 1
  sync -f "$state"
}

upgrade_elasticsearch() (
  umask 077
  local state="$project/.elasticsearch-cutover" ref source_url=http://127.0.0.1:9200
  local id current patch old_image candidate candidate_ref model current_volume new_volume suffix work
  local -a stage
  ref=$(full_alias_image elasticsearch) || return 1
  if [[ -e "$state" || -L "$state" ]]; then
    log_update "Elasticsearch: finishing interrupted upgrade."
    es_finish_upgrade
    return
  fi
  if [[ -e "$project/.elasticsearch-update-pending" || -L "$project/.elasticsearch-update-pending" ]]; then
    log_update "Elasticsearch: legacy recovery record exists. Review it before upgrading."
    return 1
  fi
  if [[ -e "$state.finished" || -L "$state.finished" ]]; then
    [[ -d "$state.finished" && ! -L "$state.finished" && "$(stat -c '%u:%a' -- "$state.finished")" == 0:700 ]] ||
      return 1
    rm -rf -- "$state.finished" || return 1
  fi
  id=$("${compose[@]}" ps --status running -q elasticsearch) || return 1
  [[ -n "$id" ]] || return 0
  [[ "$(docker inspect --format '{{.Config.Image}}' "$id")" == "$ref" ]] || return 0
  current=$(full_elasticsearch_request --max-time 5 "$source_url/" | jq -er '.version.number') || return 1
  [[ "$current" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  patch=$(latest_elasticsearch_patch "${current%.*}") || return 1
  (( 10#${patch##*.} > 10#${current##*.} )) || return 0
  log_update "Elasticsearch: preparing patch $current -> $patch."

  full_elasticsearch_healthy &&
    [[ "$("${occ[@]}" config:app:get fulltextsearch_elasticsearch elastic_host)" == "http://elastic:$ELASTIC_PASSWORD@127.0.0.1:9200" &&
       "$("${occ[@]}" config:app:get fulltextsearch_elasticsearch elastic_index)" == nextcloud ]] ||
    { log_update "Elasticsearch: managed Nextcloud search or the source health check is unavailable."; return 1; }
  old_image=$(docker inspect --format '{{.Image}}' "$id") || return 1
  model=$("${compose[@]}" config --format json) || return 1
  current_volume=$(full_elasticsearch_volume_name <<< "$model") || return 1
  [[ "$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/usr/share/elasticsearch/data"}}{{.Name}}{{end}}{{end}}' "$id")" == "$current_volume" ]] ||
    return 1
  es_has_headroom "$model" ||
    { log_update "Elasticsearch: insufficient or unverified staging resources; kept $current."; return 1; }
  candidate_ref=$(full_pull_registry_image elasticsearch "$patch") || return 1
  candidate=$(docker image inspect --format '{{.Id}}' "$candidate_ref") || return 1
  [[ "$old_image" =~ ^sha256:[a-f0-9]{64}$ && "$candidate" =~ ^sha256:[a-f0-9]{64}$ &&
     "$old_image" != "$candidate" ]] || return 1

  suffix=$(openssl rand -hex 6) || return 1
  new_volume="nextcloud-docker_nc-elasticsearch-data-$suffix"
  work=$(mktemp -d "$project/.es-preparation.XXXXXXXX") || return 1
  trap 'if [[ -n "$work" ]]; then rm -rf -- "$work"; fi' EXIT
  cp -- "$project/docker-compose.yml" "$work/original.yml" &&
    printf '%s %s %s\n' "$old_image" "$current" "$new_volume" > "$work/previous" &&
    es_prepare_compose "$model" "$current_volume" &&
    mv -T -- "$work" "$state" || return 1
  work=""
  sync -f "$state" || return 1

  es_set_staging_compose
  trap 'if ! es_finish_upgrade; then log_update "Elasticsearch: recovery pending at $state."; exit 1; fi' EXIT
  trap 'exit 1' INT TERM
  if es_switch_to_patch; then
    log_update "Elasticsearch: installed $patch and verified the index and Nextcloud search."
    return 0
  fi
  return 1
)

prepare_container_image() {
  [[ "$1" == signaling ]] || return 0
  local conf="$project/config/server.conf"
  [[ -d "$project/config" && ! -L "$project/config" &&
     "$(stat -c '%u:%a' "$project/config")" == 0:700 &&
     -f "$conf" && ! -L "$conf" && "$(stat -c '%u' "$conf")" == 0 ]] || return 1
  full_set_hpb_config_permissions "$2" "$conf"
}

rollback_container() {
  local service="$1" ref="$2" previous="$3" pending="$4"
  log_update "$service: restoring image $previous."
  if ! docker image tag "$previous" "$ref" || ! prepare_container_image "$service" "$previous" ||
     { [[ "$(running_image "$service")" != "$previous" ]] &&
       ! "${compose[@]}" up -d --no-deps --pull never --force-recreate "$service"; } ||
     ! wait_health "$service" "$previous"; then
    log_update "$service: rollback failed its image or health check. Recovery record: $pending."
    return 1
  fi
  rm -- "$pending" || return 1
  log_update "$service: previous image restored and healthy."
}

update_container() {
  local service="$1" id ref previous candidate pending="$project/.update-${1}.pending"
  ref=$("${compose[@]}" config --format json |
    jq -r --arg service "$service" '.services[$service].image // empty') || return 1
  [[ -n "$ref" ]] || return 0
  # An explicitly digest-pinned service stays on the operator-selected image.
  [[ "$ref" == *:latest ]] || return 0
  if [[ "$service" == euro-office ]] && ! full_apply_eurooffice_egress "$project"; then
    log_update "Euro-Office update skipped: its network restriction could not be loaded."
    return 1
  fi
  if [[ -e "$pending" || -L "$pending" ]]; then
    protected_install_record "$pending" || return 1
    local -a saved
    mapfile -t saved < "$pending" || return 1
    [[ ${#saved[@]} == 2 && "${saved[0]}" == "$ref" && "${saved[1]}" =~ ^sha256:[a-f0-9]{64}$ ]] ||
      return 1
    rollback_container "$service" "$ref" "${saved[1]}" "$pending"
    return
  fi

  id=$("${compose[@]}" ps --status running -q "$service") || return 1
  [[ -n "$id" ]] || return 0
  [[ "$(docker inspect --format '{{.Config.Image}}' "$id")" == "$ref" ]] || return 1
  previous=$(docker inspect --format '{{.Image}}' "$id") || return 1
  [[ "$previous" =~ ^sha256:[a-f0-9]{64}$ ]] || return 1
  service_health "$service" >/dev/null || {
    log_update "$service: pre-update health check failed."
    return 1
  }
  (umask 077; set -o noclobber; printf '%s\n' "$ref" "$previous" > "$pending") || return 1

  if [[ "$service" == whiteboard && "$ref" == "$(full_alias_image whiteboard)" ]]; then
    full_pull_alias_image "$service" || { rollback_container "$service" "$ref" "$previous" "$pending"; return 1; }
  elif ! full_pull_managed_image "$service" "$ref"; then
    rollback_container "$service" "$ref" "$previous" "$pending"
    return 1
  fi
  candidate=$(docker image inspect --format '{{.Id}}' "$ref") || candidate=""
  if [[ "$candidate" == "$previous" ]]; then
    rm -- "$pending" || return 1
    log_update "$service: image unchanged."
    return 0
  fi
  if [[ "$candidate" =~ ^sha256:[a-f0-9]{64}$ ]] &&
     prepare_container_image "$service" "$candidate" &&
     "${compose[@]}" up -d --no-deps --pull never "$service" &&
     wait_health "$service" "$candidate"; then
    rm -- "$pending" || return 1
    log_update "$service: installed $candidate and verified health."
    return 0
  fi
  rollback_container "$service" "$ref" "$previous" "$pending"
  return 1
}

update_talk_containers() {
  local project=/opt/talk-hpb rc=0
  [[ -e "$project/docker-compose.yml" || -L "$project/docker-compose.yml" ]] || return 0
  managed_compose_file "$project" || return 1
  local -a compose=(docker compose --project-directory "$project" -p talk-hpb -f "$project/docker-compose.yml")
  update_container nats || rc=1
  update_container signaling || rc=1
  return "$rc"
}

[[ $# == 0 || ( $# == 1 && "$1" == --recover-elasticsearch ) ]] || exit 2
project=/opt/nextcloud-docker
[[ -e "$project/docker-compose.yml" || -L "$project/docker-compose.yml" ]] || exit 0
managed_compose_file "$project" || exit 1
compose=(docker compose --project-directory "$project" -p nextcloud-docker -f "$project/docker-compose.yml")
if [[ "${1:-}" == --recover-elasticsearch ]]; then
  [[ -e "$project/.elasticsearch-cutover" || -L "$project/.elasticsearch-cutover" ]] || exit 0
  upgrade_elasticsearch >> "$log_file" 2>&1
  exit
fi
full_read_http_status "$NC_DOMAIN" /etc/ssl/nextcloud/fallback.crt 10 9>&- | full_status_is_ready || exit 1
{
  rc=0
  nextcloud_detect_network
  upgrade_elasticsearch || { log_update "Elasticsearch patch check or staged upgrade failed."; rc=1; }
  if [[ ${AUTO_UPDATE_WHITEBOARD:-1} != 0 ]]; then update_container whiteboard || rc=1; fi
  if [[ ${AUTO_UPDATE_IMAGINARY:-1} != 0 ]]; then update_container imaginary || rc=1; fi
  if [[ ${AUTO_UPDATE_HARP:-1} != 0 ]]; then update_container harp || rc=1; fi
  update_container euro-office || rc=1
  update_talk_containers || rc=1
} >> "$log_file" 2>&1
exit "$rc"
FULL_DOCKER_UPDATE
  configure_patch_job /etc/cron.d/nextcloud-docker-update \
    '*/15 * * * * root /opt/nextcloud/run-daily.sh docker'
  remove_nextcloud_jobs nextcloud-es-snapshot-retention
  systemctl enable --now cron

  nextcloud_without_locks runuser -u www-data -- /usr/bin/php${PHP_VER} ${NCWWW_DIR}/occ background:cron \
    >> "${LOG_DIR}/installer.log" 2>&1 || true

  write_runtime_file "${PROJECT_DIR}/auto-update.sh" 0755 <<'EOF'
#!/bin/bash
set -Eeuo pipefail

STATE=/opt/nextcloud/job-state
JOURNAL="$STATE/update.pending"
CORE_STAGE=/var/lib/nextcloud-core-update
RECOVER_ONLY=false
case "$#:${1:-}" in
  0:) ;;
  1:--recover)
    [[ -e "$JOURNAL" || -L "$JOURNAL" ]] || exit 0
    RECOVER_ONLY=true ;;
  *) exit 2 ;;
esac

source /opt/nextcloud/lib/runtime.sh
source /opt/nextcloud/lib/release-download.sh
full_load_environment /opt/nextcloud/.env
NCWWW_DIR=/var/www/nextcloud
LOG_FILE=/var/log/nextcloud/autoupdate.log
FPM="php${PHP_VER:?PHP version missing from .env}-fpm"
OCC=(runuser -u www-data -- "/usr/bin/php${PHP_VER}" "$NCWWW_DIR/occ")
PERMISSIONS=/opt/nextcloud/webroot-permissions.py
SERVICES=("$FPM" apache2 notify_push)
declare -A PAUSED_SERVICES=()
ORIGINAL_SERVICES=()
DOWNLOAD_DIR=""
OWN_TRANSACTION=false

update_command() {
  local duration="$1" grace="$2"
  shift 2
  # timeout itself retains the root-owned lock until its worker terminates.
  timeout --kill-after="$grace" "$duration" /bin/bash -c 'exec "$@" 7>&- 8>&- 9>&-' bash "$@"
}

web_ready() {
  local status
  status=$(full_read_http_status "$NC_DOMAIN" /etc/ssl/nextcloud/fallback.crt 10) || return 1
  full_status_is_ready <<< "$status" &&
    update_command 90s 15s "${OCC[@]}" user:list --limit=1 >/dev/null
}

close_app_writes() {
  python3 "$PERMISSIONS" lock >> "$LOG_FILE" 2>&1 &&
    full_set_apps_writable false "$NCWWW_DIR" update_command 90s 15s "${OCC[@]}" >> "$LOG_FILE" 2>&1
}

record_update() {
  local pending
  pending=$(mktemp "$STATE/.update.XXXXXXXX") || return 1
  if ! printf '%s\n' "$@" > "$pending" || ! sync -d "$pending" ||
     ! mv -fT -- "$pending" "$JOURNAL"; then
    rm -f -- "$pending"
    return 1
  fi
  sync "$STATE"
}

is_snapshot() {
  [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}$ ]]
}

recover_update() {
  local -a saved=()
  local snapshot service
  protected_install_record "$JOURNAL" || return 1
  mapfile -t saved < "$JOURNAL" || return 1
  (( ${#saved[@]} >= 3 && ${#saved[@]} <= 4 )) || return 1
  snapshot=${saved[0]}
  for service in "${saved[@]:1}"; do
    case "$service" in "$FPM"|apache2|notify_push) ;; *) return 1 ;; esac
  done
  [[ " ${saved[*]:1} " == *" $FPM "* && " ${saved[*]:1} " == *" apache2 "* ]] || return 1

  if [[ "$snapshot" != - ]]; then
    is_snapshot "$snapshot" || return 1
    full_log "$LOG_FILE" "Update interrupted. Restoring verified snapshot $snapshot."
    systemctl stop apache2 "$FPM" >> "$LOG_FILE" 2>&1 || return 1
    if systemctl is-active --quiet notify_push; then
      systemctl stop notify_push >> "$LOG_FILE" 2>&1 || return 1
    fi
    if ! NC_RESTORE_OFFSITE=0 /opt/nextcloud/restore.sh all "$snapshot" --with-code --inherited-lock --yes >> "$LOG_FILE" 2>&1; then
      close_app_writes || true
      return 1
    fi
    close_app_writes || return 1
    record_update - "${saved[@]:1}" || return 1
  fi

  update_command 90s 15s "${OCC[@]}" maintenance:mode --off >> "$LOG_FILE" 2>&1 || return 1
  systemctl start "${saved[@]:1}" >> "$LOG_FILE" 2>&1 || return 1
  web_ready || return 1
  rm -f -- "$JOURNAL" || return 1
  full_log "$LOG_FILE" "Interrupted update recovered; Nextcloud is serving requests."
}

recover_or_alert() {
  if ! recover_update; then
    full_log "$LOG_FILE" "Automatic recovery could not finish. The recovery record was retained."
    logger -t nextcloud-autoupdate -p daemon.err "Nextcloud update recovery needs attention; see $LOG_FILE"
    return 1
  fi
}

finish() {
  local result=$?
  trap - EXIT INT TERM
  if [[ -n "$DOWNLOAD_DIR" ]]; then
    rm -f -- "$DOWNLOAD_DIR/nextcloud-update.zip" "$DOWNLOAD_DIR/signature" "$DOWNLOAD_DIR/sha256" || true
  fi
  if $OWN_TRANSACTION && [[ -e "$JOURNAL" ]]; then
    recover_or_alert || exit 1
  fi
  exit "$result"
}

core_stage_is_owned() {
  [[ -d "$CORE_STAGE" && ! -L "$CORE_STAGE" &&
     "$(realpath -e -- "$CORE_STAGE")" == "$CORE_STAGE" &&
     "$(stat -c '%u:%a' -- "$CORE_STAGE")" == 0:711 ]]
}

stage_core_package() {
  local url version filename signature
  local version_pattern='([0-9]+\.[0-9]+\.[0-9]+(rc[0-9]+|beta[0-9]+)?)'
  url=$(jq -er '.coreUrl | strings' <<< "$1") || return 1
  if [[ "$url" =~ ^https://download\.nextcloud\.com/server/releases/nextcloud-${version_pattern}\.zip$ ]]; then
    version="${BASH_REMATCH[1]}"
  elif [[ "$url" =~ ^https://github\.com/nextcloud-releases/server/releases/download/v${version_pattern}/nextcloud-${version_pattern}\.zip$ &&
          "${BASH_REMATCH[1]}" == "${BASH_REMATCH[3]}" ]]; then
    version="${BASH_REMATCH[1]}"
  else
    full_log "$LOG_FILE" "Core update deferred: unsupported release archive URL."
    return 1
  fi
  if [[ ! -e "$CORE_STAGE" && ! -L "$CORE_STAGE" ]]; then
    mkdir -m 0711 -- "$CORE_STAGE" || return 1
  fi
  core_stage_is_owned || return 1
  DOWNLOAD_DIR="$CORE_STAGE"
  filename="nextcloud-$version.zip"
  local archive="$DOWNLOAD_DIR/nextcloud-update.zip"
  local sig_file="$DOWNLOAD_DIR/signature" sums="$DOWNLOAD_DIR/sha256"
  local -a release_urls=("https://download.nextcloud.com/server/releases/$filename")
  if url=$(nextcloud_mirror_release_url "$version" zip); then
    if [[ "${NC_DOWNLOAD_COUNTRY:-ZZ}" == IR ]]; then
      release_urls=("$url" "${release_urls[@]}")
    else
      release_urls+=("$url")
    fi
  fi
  release_urls+=("https://github.com/nextcloud-releases/server/releases/download/v$version/$filename")
  for url in "${release_urls[@]}"; do
    rm -f -- "$archive" "$sig_file" "$sums" || return 1
    if fetch_nextcloud_file "$url.sig" "$sig_file" 45 4096 &&
       signature=$(tr -d '[:space:]' < "$sig_file") &&
       [[ "$signature" =~ ^[A-Za-z0-9+/]{64,1024}={0,2}$ ]] &&
       fetch_nextcloud_file "$url.sha256" "$sums" 45 16384 &&
       { if [[ "$url" == https://aene.5ere.ir/files/nextcloud/* ]]; then
           download_nextcloud_mirror_archive "$url" "$archive" 900
         else
           fetch_nextcloud_file "$url" "$archive" 900 2147483648 --speed-time 45 --speed-limit 32768
         fi; } &&
       nextcloud_matches_sha256 "$archive" "$sums" "$filename"; then
      chmod 0644 "$archive" || return 1
      CORE_SIGNATURE="$signature"
      return 0
    fi
    full_log "$LOG_FILE" "Core update archive unavailable or failed SHA-256 verification at $url."
  done
  return 1
}

trap finish EXIT
trap 'exit 130' INT TERM
exec 7>"$STATE/update-execution.lock"
flock -n 7 || { if $RECOVER_ONLY; then exit 0; fi; exit 75; }
exec 9<>/run/lock/nextcloud-maintenance/service.lock
flock -n 9 || { if $RECOVER_ONLY; then exit 0; fi; exit 75; }

if [[ -e "$JOURNAL" || -L "$JOURNAL" ]]; then
  if core_stage_is_owned; then DOWNLOAD_DIR="$CORE_STAGE"; fi
  recover_or_alert
  exit
fi
$RECOVER_ONLY && exit 0

full_log "$LOG_FILE" "Checking for Nextcloud updates..."
status=$(update_command 90s 15s "${OCC[@]}" status --output=json)
if jq -e '.maintenance == true' <<< "$status" >/dev/null; then
  full_log "$LOG_FILE" "The instance is already in maintenance mode; deferred."
  exit 75
fi
web_ready

nextcloud_detect_network
plan=$(update_command 90s 15s runuser -u www-data -- "/usr/bin/php${PHP_VER}" -- "$NCWWW_DIR" "${NC_DOWNLOAD_COUNTRY:-ZZ}" \
  < /opt/nextcloud/lib/check-updates.php 2>> "$LOG_FILE") ||
  { full_log "$LOG_FILE" "Update availability could not be determined."; exit 1; }
jq -e 'type == "object" and ([.core, .apps, .appStore] | all(type == "boolean"))' <<< "$plan" >/dev/null ||
  { full_log "$LOG_FILE" "Invalid update check result."; exit 1; }
if ! jq -e '.core or .apps' <<< "$plan" >/dev/null; then
  full_log "$LOG_FILE" "No installable Nextcloud or enabled-app updates found."
  exit 0
fi
if jq -e '.core' <<< "$plan" >/dev/null; then
  [[ -f "$NCWWW_DIR/updater/updater.phar" ]] || {
    full_log "$LOG_FILE" "The Nextcloud core update requires updater.phar."
    exit 1
  }
  version=$(jq -er '.version | strings' <<< "$status")
  flock -u 9
  full_log "$LOG_FILE" "Downloading core update while Nextcloud remains online."
  stage_core_package "$plan" || {
    full_log "$LOG_FILE" "Core download failed; Nextcloud was left online."
    exit 1
  }
  flock -n 9 || exit 75
  status=$(update_command 90s 15s "${OCC[@]}" status --output=json)
  jq -e --arg version "$version" '.version == $version and .maintenance == false' <<< "$status" >/dev/null || exit 75
  web_ready
fi

for service in "${SERVICES[@]}"; do
  if systemctl is-active --quiet "$service"; then ORIGINAL_SERVICES+=("$service"); fi
done
[[ " ${ORIGINAL_SERVICES[*]} " == *" $FPM "* && " ${ORIGINAL_SERVICES[*]} " == *" apache2 "* ]] || exit 75
OWN_TRANSACTION=true
record_update - "${ORIGINAL_SERVICES[@]}"
full_log "$LOG_FILE" "Creating a verified local snapshot before the update."
update_command 90s 15s "${OCC[@]}" maintenance:mode --on >> "$LOG_FILE" 2>&1
snapshot=$(timeout --kill-after=90s 60m /opt/nextcloud/backup.sh --local-only --inherited-lock | tee -a "$LOG_FILE" | tail -n1)
is_snapshot "$snapshot" ||
  { full_log "$LOG_FILE" "Verified backup did not return a snapshot name."; exit 1; }

full_log "$LOG_FILE" "Starting controlled Nextcloud update..."
full_pause_services PAUSED_SERVICES apache2 "$FPM" notify_push
record_update "$snapshot" "${ORIGINAL_SERVICES[@]}"
python3 "$PERMISSIONS" unlock >> "$LOG_FILE" 2>&1
full_set_apps_writable true "$NCWWW_DIR" update_command 90s 15s "${OCC[@]}" >> "$LOG_FILE" 2>&1
if [[ -n "$DOWNLOAD_DIR" ]]; then
  update_command 20m 30s runuser -u www-data -- "/usr/bin/php${PHP_VER}" \
    "$NCWWW_DIR/updater/updater.phar" --no-interaction \
    --url "file://$DOWNLOAD_DIR/nextcloud-update.zip" --signature "$CORE_SIGNATURE" >> "$LOG_FILE" 2>&1
  update_command 15m 30s "${OCC[@]}" upgrade --no-interaction >> "$LOG_FILE" 2>&1
fi
update_command 90s 15s "${OCC[@]}" maintenance:mode --off >> "$LOG_FILE" 2>&1
if jq -e '.appStore' <<< "$plan" >/dev/null; then
  update_command 5m 30s runuser -u www-data -- "/usr/bin/php${PHP_VER}" -- \
    "$NCWWW_DIR" "${NC_DOWNLOAD_COUNTRY:-ZZ}" update < /opt/nextcloud/lib/app-sources.php >> "$LOG_FILE" 2>&1
fi
update_command 90s 15s "${OCC[@]}" maintenance:update:htaccess >> "$LOG_FILE" 2>&1
close_app_writes
full_resume_services PAUSED_SERVICES "$FPM" apache2 notify_push
web_ready
rm -f -- "$JOURNAL"
OWN_TRANSACTION=false
full_log "$LOG_FILE" "Update completed."
EOF

  configure_patch_job /etc/cron.d/nextcloud-update-recovery \
    '* * * * * root /opt/nextcloud/auto-update.sh --recover'

  configure_patch_job /etc/cron.d/nextcloud-autoupdate \
    '*/15 * * * * root /opt/nextcloud/run-daily.sh update' \
    '0 3 * * * root /opt/nextcloud/auto-update.sh'

  BORG_PASSPHRASE="${BORG_PASSPHRASE:-$(openssl rand -hex 24)}"
  set_env_kv BORG_PASSPHRASE "$(env_escape "$BORG_PASSPHRASE")"
  export BORG_PASSPHRASE
  ensure_borg_repo_encrypted

  # The signing key stays on the server and must be kept separately from exported dumps.
  # Never generate a replacement if this key already exists.
  if [[ ! -e "${PROJECT_DIR}/backup-auth.key" ]]; then
    (umask 077; set -o noclobber; openssl rand -hex 32 > "${PROJECT_DIR}/backup-auth.key")
  fi
  chmod 0600 "${PROJECT_DIR}/backup-auth.key"
  if ! id nextcloud-restore >/dev/null 2>&1; then
    useradd --system --user-group --no-create-home --home-dir /nonexistent \
      --shell /usr/sbin/nologin nextcloud-restore
  fi
  [[ "$(id -u nextcloud-restore)" != 0 && "$(id -g nextcloud-restore)" != 0 ]] ||
    die "nextcloud-restore must be an unprivileged account."

  write_runtime_file "${PROJECT_DIR}/backup-auth.py" 0600 <<'PYTHON'
"""Authenticate a dump before restore. The key is available only to root."""
import hashlib
import hmac
import os
from pathlib import Path
import sys
import tempfile

mode, source, identity = sys.argv[1:]
dump = Path(identity)
signature = dump.with_name(dump.name + ".hmac")
key = bytes.fromhex(Path("/opt/nextcloud/backup-auth.key").read_text().strip())
if len(key) != 32:
    sys.exit("Invalid backup authentication key.")
mac = hmac.new(key, b"nextcloud-sql-v1\0" + os.fsencode(dump.name) + b"\0", hashlib.sha256)
with open(source, "rb") as stream:
    for chunk in iter(lambda: stream.read(1024 * 1024), b""):
        mac.update(chunk)
if mode == "verify":
    if not signature.is_file() or not hmac.compare_digest(mac.hexdigest(), signature.read_text().strip()):
        sys.exit("Dump signature missing or invalid. Database was not changed.")
elif mode == "sign":
    with tempfile.NamedTemporaryFile(dir=dump.parent, prefix=".hmac.", delete=False) as temp:
        try:
            temp.write(mac.hexdigest().encode("ascii") + b"\n")
            temp.flush()
            os.fsync(temp.fileno())
            os.replace(temp.name, signature)
        finally:
            Path(temp.name).unlink(missing_ok=True)
else:
    sys.exit("Unknown backup authentication mode.")
PYTHON

  write_runtime_file "${PROJECT_DIR}/backup.sh" 0755 <<'EOF'
#!/bin/bash
set -Eeuo pipefail
source /opt/nextcloud/lib/runtime.sh
full_load_environment /opt/nextcloud/.env
export BORG_PASSPHRASE="${BORG_PASSPHRASE:?BORG_PASSPHRASE missing from .env}"
NCWWW_DIR="/var/www/nextcloud"
NCDATA_DIR="/var/nextcloud-data"
BACKUP_DIR="/opt/nextcloud/backups"
BORG_REPO="${BACKUP_DIR}/borg"
OFFSITE_CONFIG="/opt/nextcloud/offsite-backup.conf"
LOG_FILE="/var/log/nextcloud/backup.log"
TIMESTAMP=$(date '+%Y-%m-%d_%H-%M-%S')
OCC=(nextcloud_without_locks runuser -u www-data -- "/usr/bin/php${PHP_VER}" "${NCWWW_DIR}/occ")
MAINTENANCE_ON=false
STOPPED_COMPANIONS=()
STAGING=""
LOCAL_ONLY=false
LOCK_INHERITED=false
for flag in "$@"; do
  case "$flag" in
    --local-only) LOCAL_ONLY=true ;;
    --inherited-lock) LOCK_INHERITED=true ;;
    *) exit 2 ;;
  esac
done

# Included in backup.sh. Store protected recovery files and managed local volumes.
backup_restart_companions() {
  local id
  local -a failed=()
  for id in "${STOPPED_COMPANIONS[@]}"; do
    docker start "$id" >> "$LOG_FILE" 2>&1 || failed+=("$id")
  done
  STOPPED_COMPANIONS=("${failed[@]}")
  (( ${#failed[@]} == 0 ))
}

backup_full_state() {
  local destination="$1" docker_dir=/opt/nextcloud-docker hpb_dir=/opt/talk-hpb
  local path volume service id mount docker_root metadata source active model es_data_volume
  local -A used=()
  local -a recorded=() members=()
  install -d -m 0700 "$destination/config" "$destination/volumes" || return 1

  # Recovery credentials for Borg and signed dumps are managed separately.
  awk '!/^(BORG_PASSPHRASE|NC_ADMIN_PASS)=/' /opt/nextcloud/.env > "$destination/config/full.env" || return 1
  local -a managed_files=(
    "$docker_dir/docker-compose.yml"
    "$docker_dir/eurooffice-egress.nft"
    "$hpb_dir/docker-compose.yml"
    "$hpb_dir/config/server.conf"
    "$hpb_dir/config/nats.conf"
  )
  for path in "${managed_files[@]}"; do
    [[ -e "$path" || -L "$path" ]] || continue
    [[ -f "$path" && ! -L "$path" && "$(realpath -e "$path")" == "$path" ]] || return 1
    install -D -m 0600 -- "$path" "$destination/config/${path#/opt/}" || return 1
  done
  : > "$destination/volume-images.tsv"
  if [[ ! -f "$docker_dir/docker-compose.yml" ]]; then return 0; fi

  model=$(docker compose --project-directory "$docker_dir" -p nextcloud-docker \
    -f "$docker_dir/docker-compose.yml" config --format json) || return 1
  es_data_volume=""
  if jq -e '.services | has("elasticsearch")' <<< "$model" >/dev/null; then
    es_data_volume=$(full_elasticsearch_volume_name <<< "$model") || return 1
  fi
  docker_root=$(docker info --format '{{.DockerRootDir}}') || return 1
  [[ "$docker_root" == /* && "$(realpath -e "$docker_root")" == "$docker_root" ]] || return 1
  for volume in nc-elasticsearch-data nc-eurooffice-data nc-eurooffice-config nc-eurooffice-logs harp-certs; do
    source="nextcloud-docker_$volume"
    case "$volume" in
      nc-elasticsearch-*) service=elasticsearch; source="$es_data_volume"; [[ -n "$source" ]] || continue ;;
      nc-eurooffice-*) service=euro-office ;;
      harp-certs) service=harp ;;
    esac
    if ! metadata=$(docker volume inspect "$source" 2>/dev/null); then
      # Distinguish an absent optional volume from a daemon failure.
      docker volume ls --format '{{.Name}}' > "$STAGING/volume-list" || return 1
      grep -Fxq -- "$source" "$STAGING/volume-list" && return 1
      continue
    fi
    mount=$(jq -er '
      .[0] | select(.Driver == "local" and ((.Options // {}) | length == 0)
        and .Labels["com.docker.compose.project"] == "nextcloud-docker") | .Mountpoint
    ' <<< "$metadata") || return 1
    [[ "$mount" == "$docker_root/volumes/$source/_data" &&
       "$(realpath -e "$mount")" == "$mount" ]] || return 1
    active=$(docker ps -a --filter "volume=$source" --format '{{.ID}}') || return 1
    local image="" running
    if [[ -n "$active" ]]; then
      for id in $active; do
        metadata=$(docker inspect "$id") || return 1
        image=$(jq -er --arg service "$service" '
          .[0] | select(.Config.Labels["com.docker.compose.project"] == "nextcloud-docker"
            and .Config.Labels["com.docker.compose.service"] == $service) | .Image
        ' <<< "$metadata") || return 1
        running=$(jq -er '.[0].State.Running | tostring' <<< "$metadata") || return 1
        if [[ "$running" == true && -z "${used[$id]:-}" ]]; then
          members+=("$id")
          used[$id]=1
        fi
      done
    fi
    printf '%s\t%s\t%s\n' "$source" "$service" "$image" >> "$destination/volume-images.tsv"
    recorded+=("$source" "$mount")
  done

  # Keep all related volumes at the same point in time and only restart containers
  # that were running before the backup.
  for id in "${members[@]}"; do
    STOPPED_COMPANIONS+=("$id")
    docker stop --time 30 "$id" >> "$LOG_FILE" 2>&1 || return 1
  done
  local i
  for ((i=0; i<${#recorded[@]}; i+=2)); do
    volume="${recorded[i]}"
    mount="${recorded[i+1]}"
    tar --numeric-owner --acls --xattrs -cf "$destination/volumes/$volume.tar" -C "$mount" . ||
      return 1
  done
  backup_restart_companions || return 1

  (
    cd "$destination"
    find config volumes -type f -print0 | sort -z |
      xargs -0 -r sha256sum
    sha256sum volume-images.tsv
  ) > "$destination/SHA256SUMS"
}

backup_cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  backup_restart_companions || rc=1
  if [[ -n "$STAGING" ]]; then
    rm -rf -- "$STAGING" || rc=1
  fi
  if $MAINTENANCE_ON; then
    "${OCC[@]}" maintenance:mode --off >> "$LOG_FILE" 2>&1 || rc=1
  fi
  exit "$rc"
}
trap backup_cleanup EXIT
trap 'exit 130' INT TERM

require_encrypted_repo() {
  local mode
  mode=$(timeout --kill-after=10s 90s borg info --json "$1" | jq -er '.encryption.mode') || return 1
  if ! full_borg_encryption_is_supported "$mode"; then
    full_log "$LOG_FILE" "Backup refused: repository is not encrypted."; return 1
  fi
}

create_archive() {
  borg create --compression lz4 --exclude-caches "${1}::${TIMESTAMP}" \
    "$NCDATA_DIR" "$NCWWW_DIR" database manifest.json full-state >> "$LOG_FILE" 2>&1
}

if $LOCK_INHERITED; then
  [[ /proc/$$/fd/9 -ef /run/lock/nextcloud-maintenance/service.lock ]] || exit 2
else
  exec 9<>/run/lock/nextcloud-maintenance/service.lock
fi
flock -n 9 || { full_log "$LOG_FILE" "Another Nextcloud maintenance operation is running."; exit 75; }
umask 077
[[ -d "$BORG_REPO" ]] || borg init --encryption=repokey "$BORG_REPO"
require_encrypted_repo "$BORG_REPO"

if [[ ! -e "$BACKUP_DIR/borg-key-export.txt" && ! -L "$BACKUP_DIR/borg-key-export.txt" ]]; then
  key_stage=$(mktemp -d "$BACKUP_DIR/.key-export.XXXXXXXX")
  if borg key export "$BORG_REPO" "$key_stage/recovery-key" >> "$LOG_FILE" 2>&1; then
    chmod 0600 "$key_stage/recovery-key"
    mv -T -- "$key_stage/recovery-key" "$BACKUP_DIR/borg-key-export.txt"
  else
    full_log "$LOG_FILE" "Could not export the Borg recovery key."
  fi
  rm -rf -- "$key_stage"
fi

if ! $LOCAL_ONLY && [[ -f "$OFFSITE_CONFIG" ]]; then
  protected_install_record "$OFFSITE_CONFIG" ||
    { full_log "$LOG_FILE" "Offsite config must be root-owned with mode 600."; exit 1; }
  # shellcheck source=/dev/null
  source "$OFFSITE_CONFIG"
  [[ "${BORG_REMOTE_REPO:-}" == ssh://* && -n "${BORG_REMOTE_PASSPHRASE:-}" ]] ||
    { full_log "$LOG_FILE" "Configure an encrypted ssh:// repository and its passphrase."; exit 1; }
fi

STAGING=$(mktemp -d "${BACKUP_DIR}/.backup.XXXXXXXX")
mkdir -- "$STAGING/database"
dump="$STAGING/database/nc_db_${TIMESTAMP}.sql.gz"

full_log "$LOG_FILE" "Starting backup: ${TIMESTAMP}"
status=$("${OCC[@]}" status --output=json)
jq -e --arg php "$PHP_VER" --arg domain "$NC_DOMAIN"   '. | select(.installed and (.needsDbUpgrade | not)) | {version, versionstring, php: $php, domain: $domain}'   <<< "$status" > "$STAGING/manifest.json"
full_verify_data_target "${OCC[@]}" || { full_log "$LOG_FILE" "Live Nextcloud settings differ from the installation record."; exit 1; }
if jq -e '.maintenance == false' <<< "$status" >/dev/null; then
  MAINTENANCE_ON=true
  "${OCC[@]}" maintenance:mode --on >> "$LOG_FILE" 2>&1
fi
(
  export PGPASSWORD="${NC_DB_PASS}" PGCONNECT_TIMEOUT=5
  server_version=$(psql -X -w -h 127.0.0.1 -p 5432 -U "$NC_DB_USER" -d "$NC_DB" -Atqc 'SHOW server_version_num')
  [[ "$server_version" =~ ^[0-9]{6}$ ]] || exit 1
  server_major=$((10#$server_version / 10000))
  "/usr/lib/postgresql/$server_major/bin/pg_dump" -w -U "$NC_DB_USER" \
    -h 127.0.0.1 -p 5432 "$NC_DB" | gzip > "$dump"
)
python3 /opt/nextcloud/backup-auth.py sign "$dump" "$dump"
backup_full_state "$STAGING/full-state" ||
  { full_log "$LOG_FILE" "Full service state backup failed."; exit 1; }
(cd "$STAGING"; create_archive "$BORG_REPO")
for item in manifest.json full-state/SHA256SUMS "database/${dump##*/}" "database/${dump##*/}.hmac"; do
  borg extract --stdout "${BORG_REPO}::${TIMESTAMP}" "$item" | cmp -s -- "$STAGING/$item" -
done
if $MAINTENANCE_ON; then
  "${OCC[@]}" maintenance:mode --off >> "$LOG_FILE" 2>&1
  MAINTENANCE_ON=false
fi
full_log "$LOG_FILE" "Local archive verified: ${TIMESTAMP}"
if ! $LOCAL_ONLY; then
  borg prune --keep-daily=7 --keep-weekly=4 --keep-monthly=3 "$BORG_REPO" >> "$LOG_FILE" 2>&1
  if borg help compact >/dev/null 2>&1; then
    borg compact "$BORG_REPO" >> "$LOG_FILE" 2>&1
  fi
fi
if ! $LOCAL_ONLY && [[ -f "$OFFSITE_CONFIG" ]]; then
  mirror="$STAGING/mirror"
  mkdir "$mirror"
  (
    cd "$mirror"
    timeout --kill-after=60s 4h borg extract "${BORG_REPO}::${TIMESTAMP}"
    export BORG_PASSPHRASE="$BORG_REMOTE_PASSPHRASE"
    require_encrypted_repo "$BORG_REMOTE_REPO"
    timeout --kill-after=60s 4h borg create --compression lz4 "${BORG_REMOTE_REPO}::${TIMESTAMP}" var database manifest.json full-state
  ) >> "$LOG_FILE" 2>&1 || { full_log "$LOG_FILE" "Local archive saved, but offsite backup failed."; exit 1; }
  full_log "$LOG_FILE" "Offsite archive saved: ${TIMESTAMP}"
fi
full_log "$LOG_FILE" "Backup completed: ${BORG_REPO}::${TIMESTAMP}"
printf 'Restore: bash /opt/nextcloud/restore.sh all %s\n' "$TIMESTAMP"
if $LOCAL_ONLY; then printf '%s\n' "$TIMESTAMP"; fi
EOF

  write_runtime_file "${PROJECT_DIR}/backup-manager.sh" 0755 <<'EOF'
#!/bin/bash
set -e
CRON_FILE="/etc/cron.d/nextcloud-backup"
OPT_OUT="/opt/nextcloud/.backup-disabled"
case "${1:-}" in
  enable)
    echo '*/15 * * * * root /opt/nextcloud/run-daily.sh backup' > "$CRON_FILE"
    chmod 644 "${CRON_FILE}"
    rm -f -- "$OPT_OUT"
    echo "[OK] Daily backup enabled (from 02:00, local time)."
    ;;
  disable)
    (umask 077; touch "$OPT_OUT")
    rm -f -- "${CRON_FILE}"
    echo "[OK] Disabled."
    ;;
  status)  [[ -f "${CRON_FILE}" ]] && echo "[ON] Enabled." || echo "[OFF] Disabled." ;;
  now)     bash /opt/nextcloud/backup.sh ;;
  *) echo "Usage: $0 [enable|disable|status|now]" ;;
esac
EOF
  if [[ ! -f "${PROJECT_DIR}/.backup-disabled" ]]; then
    configure_patch_job /etc/cron.d/nextcloud-backup \
      '*/15 * * * * root /opt/nextcloud/run-daily.sh backup' \
      '0 2 * * * root /opt/nextcloud/backup.sh >> /var/log/nextcloud/backup.log 2>&1'
  fi

  write_runtime_file "${PROJECT_DIR}/restore.sh" 0755 <<'EOF'
#!/bin/bash
set -eo pipefail
source /opt/nextcloud/lib/runtime.sh
full_load_environment /opt/nextcloud/.env
export BORG_PASSPHRASE="${BORG_PASSPHRASE:-}"
NCWWW_DIR="${NCWWW_DIR:-/var/www/nextcloud}"
NCDATA_DIR="${NCDATA_DIR:-/var/nextcloud-data}"
BACKUP_DIR="/opt/nextcloud/backups"
BORG_REPO="${BACKUP_DIR}/borg"
PREPATCH_REPO="${BACKUP_DIR}/postgresql-prepatch"
PREPATCH_MODE=false
WITH_CODE=false
INHERITED_LOCK=false
FINGERPRINT=false
LOG_FILE="/var/log/nextcloud/restore.log"
OCC=(nextcloud_without_locks runuser -u www-data -- "/usr/bin/php${PHP_VER}" "${NCWWW_DIR}/occ")
restore_error() { echo "[ERROR] $1" >&2; exit 1; }

if [[ "${NC_RESTORE_OFFSITE:-0}" == 1 ]]; then
  OFFSITE_CONFIG=/opt/nextcloud/offsite-backup.conf
  protected_install_record "$OFFSITE_CONFIG" ||
    restore_error "Offsite configuration must be a root-owned file with mode 600."
  # shellcheck source=/dev/null
  source "$OFFSITE_CONFIG"
  [[ "${BORG_REMOTE_REPO:-}" == ssh://* && -n "${BORG_REMOTE_PASSPHRASE:-}" ]] ||
    restore_error "Offsite repository and passphrase are required."
  BORG_REPO="$BORG_REMOTE_REPO"
  export BORG_PASSPHRASE="$BORG_REMOTE_PASSPHRASE"
fi

repo_available() { [[ "$BORG_REPO" == ssh://* || -d "$BORG_REPO" ]]; }

# Encrypted repos need the passphrase from .env before any borg call
if repo_available && [[ -z "${BORG_PASSPHRASE}" ]]; then
  restore_error "BORG_PASSPHRASE missing from /opt/nextcloud/.env (required for encrypted borg repo)."
fi

restore_usage() {
  cat <<'USAGE'
Nextcloud Backup Restore

Usage:
  bash /opt/nextcloud/restore.sh list
  bash /opt/nextcloud/restore.sh latest
  bash /opt/nextcloud/restore.sh all <timestamp> [--with-code] [--data-fingerprint] [-y]
  bash /opt/nextcloud/restore.sh files <timestamp> [-y]
  bash /opt/nextcloud/restore.sh db <timestamp|path/to/nc_db_....sql.gz> [-y]
  bash /opt/nextcloud/restore.sh full-state <timestamp>
  bash /opt/nextcloud/restore.sh list-prepatch
  bash /opt/nextcloud/restore.sh db-prepatch <UTC timestamp> [-y]

Commands:
  list     List available backups (borg archives + db dumps)
  latest   Print newest snapshot timestamp (for scripts)
  all      Restore files + config + database (with confirmation)
  files    Restore files + config only
  db       Restore database only from an archive timestamp or a signed dump
  full-state     Recover the companion configuration and volume archives to a private directory
  list-prepatch  List unexpired temporary database archives (timestamps in UTC)
  db-prepatch    Restore the database from a verified prepatch archive (10 days)

For offsite backups, provision an encrypted Borg SSH repository and put
BORG_REMOTE_REPO and BORG_REMOTE_PASSPHRASE in /opt/nextcloud/offsite-backup.conf
as root with mode 600. Schedule remote retention separately.
For offsite restore, run with NC_RESTORE_OFFSITE=1 and the same configuration.

Database restore requires a dump signed by the server that created it and the
matching /opt/nextcloud/backup-auth.key. Keep the key separate from exported dumps.
Unsigned legacy dumps are rejected. Keep them for a separately reviewed migration.
Previous data, config and database are retained after a successful restore. Check
restore.log for their locations. Remove them separately when they are no longer
needed.

Examples:
  bash /opt/nextcloud/restore.sh list
  bash /opt/nextcloud/restore.sh latest
  bash /opt/nextcloud/restore.sh all 2026-09-22_16-41-22
  bash /opt/nextcloud/restore.sh files 2026-09-22_16-41-22
  bash /opt/nextcloud/restore.sh db 2026-09-22_16-41-22
USAGE
  exit 0
}

list_snapshots() {
  if repo_available; then
    borg list --json "$BORG_REPO" | jq -r '
      .archives | sort_by(.start // .time) | .[] |
      (.archive // .name) | select(test("^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}$"))'
  fi
}

get_latest_ts() {
  local archives
  archives=$(list_snapshots) || restore_error "Could not read complete archives from $BORG_REPO."
  [[ -n "$archives" ]] && tail -n1 <<< "$archives"
}

list_backups() {
  local archives
  archives=$(list_snapshots) || restore_error "Could not read complete archives from $BORG_REPO."
  printf 'Borg archives in %s\n' "$BORG_REPO"
  if [[ -n "$archives" ]]; then printf '%s\n' "$archives"; else printf 'No complete archives.\n'; fi
  if [[ "$BORG_REPO" != ssh://* ]]; then
    local dump
    for dump in "$BACKUP_DIR"/nc_db_*.sql.gz; do
      [[ -f "$dump.hmac" ]] && printf 'Standalone signed database dump: %s\n' "$dump"
    done
  fi
  return 0
}

confirm() {
  local prompt="$1"
  if [[ "$SKIP_YES" == "true" ]]; then
    return 0
  fi
  read -r -p "$prompt [yes/N] " answer
  [[ "$answer" == "yes" ]] || restore_error "Aborted."
}

MAINTENANCE_ON=false
RESTORE_COMMITTED=false
RESTORE_CHANGED=false
declare -A PAUSED_SERVICES=()
FPM="php${PHP_VER}-fpm"
WORK_DIR=""
DATA_STAGE=""
WEB_STAGE=""
WAS_IN_MAINTENANCE=false
RESTORE_DB=""
PREVIOUS_DB=""

admin_psql() {
  nextcloud_without_locks runuser -u postgres -- env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin PGCONNECT_TIMEOUT=5 \
    psql -X -w -h /var/run/postgresql -p 5432 -d postgres -v ON_ERROR_STOP=1 "$@"
}

rollback_directory() {
  local stage="$1" live="$2"
  [[ -n "$stage" && -d "${stage}/previous" ]] || return 0
  if [[ -e "$live" ]]; then
    mv -T -- "$live" "${stage}/failed" || return 1
  fi
  mv -T -- "${stage}/previous" "$live"
}

pause_services() {
  full_pause_services PAUSED_SERVICES apache2 notify_push "$FPM"
}

resume_services() {
  full_resume_services PAUSED_SERVICES "$FPM" apache2 notify_push >> "$LOG_FILE" 2>&1 ||
    { full_log "$LOG_FILE" "Could not resume all restore services. See ${LOG_FILE}."; return 1; }
}

web_restore_target() {
  if $WITH_CODE; then printf '%s\n' "$NCWWW_DIR"; else printf '%s\n' "$NCWWW_DIR/config"; fi
}

# PostgreSQL changes both names in one transaction. Cleanup uses the same
# operation in reverse after checking whether the original transaction committed.
exchange_databases() {
  local incoming="$1" outgoing="$2"
  admin_psql >> "$LOG_FILE" 2>&1 <<SQL
BEGIN;
SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '${NC_DB}';
ALTER DATABASE ${NC_DB} RENAME TO ${outgoing};
ALTER DATABASE ${incoming} RENAME TO ${NC_DB};
COMMIT;
SQL
}

rollback_database() {
  [[ -n "$PREVIOUS_DB" ]] || return 0
  local previous_exists
  previous_exists=$(admin_psql -Atqc "SELECT 1 FROM pg_database WHERE datname = '${PREVIOUS_DB}'") ||
    return 1
  [[ "$previous_exists" != 1 ]] || exchange_databases "$PREVIOUS_DB" "$RESTORE_DB"
}

rollback_restore() {
  local ok=true
  if $RESTORE_CHANGED; then pause_services || return 1; fi
  rollback_database || ok=false
  rollback_directory "$WEB_STAGE" "$(web_restore_target)" || ok=false
  rollback_directory "$DATA_STAGE" "$NCDATA_DIR" || ok=false
  if $ok && $MAINTENANCE_ON; then
    "${OCC[@]}" maintenance:mode --off >> "$LOG_FILE" 2>&1 || ok=false
  fi
  $ok
}

restore_cleanup() {
  local rc=$? directory
  trap - EXIT INT TERM
  if ! $RESTORE_COMMITTED; then
    if ! rollback_restore; then
      full_log "$LOG_FILE" "Automatic rollback failed. Previous state retained: DB=${PREVIOUS_DB}, data=${DATA_STAGE}, web=${WEB_STAGE}."
      exit 1
    fi
    if [[ -n "$RESTORE_DB" ]]; then
      admin_psql -c "DROP DATABASE IF EXISTS ${RESTORE_DB} WITH (FORCE)" >> "$LOG_FILE" 2>&1 || true
    fi
  fi
  resume_services || exit 1
  [[ -z "$WORK_DIR" ]] || rm -rf -- "$WORK_DIR"
  if ! $RESTORE_COMMITTED; then
    for directory in "$DATA_STAGE" "$WEB_STAGE"; do
      [[ -z "$directory" ]] || rm -rf -- "$directory"
    done
  fi
  return "$rc"
}
trap restore_cleanup EXIT
trap 'exit 130' INT TERM

check_staging_space() {
  local archive="$1" archive_bytes directory free_kib
  archive_bytes=$(borg info --json "$archive" | jq -er '.archives[0].stats.original_size')
  for directory in "$DATA_STAGE" "$WEB_STAGE"; do
    free_kib=$(df -Pk -- "$directory" | awk 'NR==2 {print $4}')
    (( free_kib * 1024 > archive_bytes + 64 * 1024 * 1024 )) ||
      restore_error "Insufficient staging space for the selected restore."
  done
}

stage_archive_directory() {
  local archive="$1" entry="$2" directory="$3"
  (cd "$directory"; borg extract "$archive" "$entry") >> "$LOG_FILE" 2>&1
  mv -T -- "$directory/$entry" "$directory/new"
}

validate_restore_manifest() {
  local archive="$1" manifest
  if ! manifest=$(borg extract --stdout "$archive" manifest.json 2>> "$LOG_FILE"); then
    local manifest_present
    manifest_present=$(borg list --json-lines "$archive" | jq -r 'select(.path == "manifest.json") | .path') ||
      restore_error "Could not inspect the selected Borg archive."
    [[ -z "$manifest_present" ]] || restore_error "The archive metadata exists but could not be extracted."
    manifest=""
  fi
  if [[ -n "$manifest" ]]; then
    local current_version snapshot_version snapshot_php
    read -r snapshot_version snapshot_php < <(jq -er '[.version, .php] | @tsv' <<< "$manifest")
    if $WITH_CODE; then
      [[ "$snapshot_php" == "$PHP_VER" ]] || restore_error "The PHP branch must match the archive for a code restore."
    else
      current_version=$("${OCC[@]}" status --output=json | jq -er '.version')
      [[ "$current_version" == "$snapshot_version" ]] ||
        restore_error "Snapshot version $snapshot_version differs from installed version $current_version. Restore matching code with all --with-code."
    fi
  elif $WITH_CODE; then
    restore_error "This legacy archive does not contain recoverable code metadata."
  else
    full_log "$LOG_FILE" "Legacy snapshot: code compatibility must be checked by the operator."
  fi
}

stage_files() {
  local archive="$BORG_REPO::$1" live_config="$NCWWW_DIR/config" code_path stage_kind
  [[ -d "$NCDATA_DIR" && ! -L "$NCDATA_DIR" && -d "$live_config" && ! -L "$live_config" ]] ||
    restore_error "Restore requires a prepared Full instance and real code, data and config directories."
  local live
  for live in "$NCDATA_DIR" "$NCWWW_DIR" "$live_config"; do
    mountpoint -q -- "$live" && restore_error "Restore does not support a direct mount at $live."
  done

  validate_restore_manifest "$archive"
  DATA_STAGE=$(mktemp -d "${NCDATA_DIR%/*}/.nextcloud-data-restore.XXXXXXXX")
  code_path=var/www/nextcloud
  stage_kind=code
  if ! $WITH_CODE; then
    code_path+=/config
    stage_kind=config
  fi
  WEB_STAGE=$(mktemp -d "${NCWWW_DIR%/*}/.nextcloud-$stage_kind-restore.XXXXXXXX")
  [[ "$(stat -c %d "$DATA_STAGE")" == "$(stat -c %d "$NCDATA_DIR")" &&
     "$(stat -c %d "$WEB_STAGE")" == "$(stat -c %d "$NCWWW_DIR")" ]] ||
    restore_error "Restore cannot safely rename across filesystems."
  check_staging_space "$archive"
  stage_archive_directory "$archive" var/nextcloud-data "$DATA_STAGE"
  stage_archive_directory "$archive" "$code_path" "$WEB_STAGE"
  [[ -f "$DATA_STAGE/new/.ocdata" || -f "$DATA_STAGE/new/.ncdata" ]] ||
    restore_error "Snapshot does not contain a Nextcloud data directory."
  local config="$WEB_STAGE/new"
  if $WITH_CODE; then
    [[ -f "$config/occ" && -f "$config/version.php" ]] || restore_error "Snapshot code is incomplete."
    config="$config/config"
  fi
  [[ -f "$config/config.php" && ! -L "$config/config.php" ]] || restore_error "Snapshot has no regular config.php."
  chown -hR www-data:www-data "$DATA_STAGE/new" "$config"
  chmod 0750 "$DATA_STAGE/new" "$config"
  chmod 0640 "$config/config.php"
  nextcloud_without_locks runuser -u www-data -- "/usr/bin/php${PHP_VER}" -l < "$config/config.php" >> "$LOG_FILE" 2>&1
}

valid_backup_timestamp() {
  [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}$ ]]
}

valid_prepatch_timestamp() {
  local stamp="$1" epoch now
  valid_backup_timestamp "$stamp" || return 1
  local time_part="${stamp#*_}"
  epoch=$(date -u -d "${stamp%_*} ${time_part//-/:}" +%s 2>/dev/null) || return 1
  now=$(date -u +%s) || return 1
  (( epoch <= now && now - epoch < 10 * 24 * 60 * 60 ))
}

stage_archive_database() {
  local ts="$1" dump="nc_db_${1}.sql.gz" allow_standalone="${2:-false}"
  valid_backup_timestamp "$ts" || restore_error "Invalid archive timestamp."
  [[ -n "$WORK_DIR" ]] || WORK_DIR=$(mktemp -d "${BACKUP_DIR}/.restore.XXXXXXXX")
  mkdir -- "${WORK_DIR}/database-only"
  if (cd "${WORK_DIR}/database-only"; borg extract "${BORG_REPO}::${ts}" "database/${dump}" "database/${dump}.hmac") \
       >> "$LOG_FILE" 2>&1 &&
     [[ -f "${WORK_DIR}/database-only/database/${dump}" ]]; then
    stage_database "${WORK_DIR}/database-only/database/${dump}"
  elif $allow_standalone && ! $PREPATCH_MODE && [[ "$BORG_REPO" != ssh://* && -f "${BACKUP_DIR}/${dump}" ]]; then
    stage_database "${BACKUP_DIR}/${dump}"
  else
    restore_error "No signed database dump found for ${ts}."
  fi
}

stage_database() {
  local dump="$1" staging_db previous_db
  [[ -f "$dump" ]] || restore_error "Database dump not found: $dump"
  [[ "$NC_DB" =~ ^[a-z_][a-z0-9_]{0,62}$ && "$NC_DB_USER" =~ ^[a-z_][a-z0-9_]{0,62}$ ]] ||
    restore_error "Invalid database identifiers."
  [[ -n "$WORK_DIR" ]] || WORK_DIR=$(mktemp -d "${BACKUP_DIR}/.restore.XXXXXXXX")
  cp -- "$dump" "${WORK_DIR}/dump.sql.gz"
  python3 /opt/nextcloud/backup-auth.py verify "${WORK_DIR}/dump.sql.gz" "$dump" ||
    restore_error "Expected a signed backup from this installation and its matching .hmac file."
  gzip -t -- "${WORK_DIR}/dump.sql.gz" || restore_error "Database dump is corrupt."

  local suffix
  suffix=$(openssl rand -hex 8)
  staging_db="${NC_DB:0:32}_new_${suffix}"
  previous_db="${NC_DB:0:32}_prev_${suffix}"
  admin_psql -c "CREATE DATABASE ${staging_db} OWNER ${NC_DB_USER} TEMPLATE template0 ENCODING 'UTF8'" >> "$LOG_FILE" 2>&1
  RESTORE_DB="$staging_db"
  PREVIOUS_DB="$previous_db"
  (
    cd /
    unset BORG_PASSPHRASE BORG_REMOTE_PASSPHRASE
    export PGPASSWORD="${NC_DB_PASS}"
    gunzip -c -- "${WORK_DIR}/dump.sql.gz" |
      nextcloud_without_locks runuser -u nextcloud-restore -- psql -X -w -U "${NC_DB_USER}" -h 127.0.0.1 -p 5432 \
        -d "$RESTORE_DB" -v ON_ERROR_STOP=1
  ) >> "$LOG_FILE" 2>&1 || restore_error "Database import failed. The live database was not changed."
  [[ "$(admin_psql -d "$RESTORE_DB" -Atqc "SELECT EXISTS (SELECT 1 FROM pg_tables WHERE schemaname = 'public')")" == t ]] ||
    restore_error "The staged database does not contain application tables."
}

begin_restore() {
  full_log "$LOG_FILE" "Rollback locations: database=${PREVIOUS_DB}, data=${DATA_STAGE}, web=${WEB_STAGE}."
  pause_services
  if $INHERITED_LOCK && $WITH_CODE; then
    [[ "${PAUSED_SERVICES[apache2]:-false}" == false && "${PAUSED_SERVICES[$FPM]:-false}" == false ]] ||
      restore_error "Stop Apache before an internal code rollback."
    return
  fi
  local status
  status=$("${OCC[@]}" status --output=json) || restore_error "Cannot determine the previous maintenance state."
  if jq -e '.maintenance' <<< "$status" >/dev/null; then
    WAS_IN_MAINTENANCE=true
  else
    MAINTENANCE_ON=true
    "${OCC[@]}" maintenance:mode --on >> "$LOG_FILE" 2>&1
  fi
}

swap_directory() {
  local live="$1" stage="$2"
  mv -T -- "$live" "$stage/previous"
  mv -T -- "$stage/new" "$live"
}

swap_files() {
  RESTORE_CHANGED=true
  swap_directory "$NCDATA_DIR" "$DATA_STAGE"
  swap_directory "$(web_restore_target)" "$WEB_STAGE"
  if $WITH_CODE; then
    python3 /opt/nextcloud/webroot-permissions.py lock >> "$LOG_FILE" 2>&1
  fi
}

swap_database() {
  RESTORE_CHANGED=true
  exchange_databases "$RESTORE_DB" "$PREVIOUS_DB"
}

finish_restore() {
  # Apache stays stopped while the new files and database are checked.
  "${OCC[@]}" maintenance:mode --off >> "$LOG_FILE" 2>&1
  "${OCC[@]}" status --output=json |
    full_status_is_ready ||
    restore_error "Restored Nextcloud failed its status check."
  "${OCC[@]}" user:list --limit=1 >/dev/null 2>> "$LOG_FILE" ||
    restore_error "Restored Nextcloud could not read its user database."
  if [[ "$CMD" == files ]]; then
    full_log "$LOG_FILE" "Files restored with the current database. Review file-cache differences before running a scan."
  fi

  if $FINGERPRINT; then "${OCC[@]}" maintenance:data-fingerprint >> "$LOG_FILE" 2>&1; fi
  if $WAS_IN_MAINTENANCE; then "${OCC[@]}" maintenance:mode --on >> "$LOG_FILE" 2>&1; fi
  full_verify_data_target "${OCC[@]}" || restore_error "Restored settings do not match the recovery instance."
  if [[ "$CMD" == files || "$CMD" == all ]]; then
    full_set_apps_writable false "$NCWWW_DIR" "${OCC[@]}" >> "$LOG_FILE" 2>&1 ||
      restore_error "Could not mark the restored Full apps directory read-only."
  fi
  local check_web=${PAUSED_SERVICES[apache2]:-false} status
  resume_services
  if $check_web && ! $WAS_IN_MAINTENANCE; then
    status=$(full_read_http_status "$NC_DOMAIN" /etc/ssl/nextcloud/fallback.crt 15) || {
      PAUSED_SERVICES[apache2]=true
      systemctl stop apache2
      restore_error "Restored instance failed the HTTP readiness check."
    }
    if ! full_status_is_ready <<< "$status"; then
      PAUSED_SERVICES[apache2]=true; systemctl stop apache2
      restore_error "Restored instance reports a pending upgrade or maintenance."
    fi
  fi
  # Keep the old database and directories for operator recovery.
  RESTORE_COMMITTED=true
  MAINTENANCE_ON=false
  [[ -z "$PREVIOUS_DB" ]] || full_log "$LOG_FILE" "Previous database retained: ${PREVIOUS_DB}"
  [[ -z "$DATA_STAGE" ]] || full_log "$LOG_FILE" "Previous data retained: ${DATA_STAGE}/previous"
  if [[ -n "$WEB_STAGE" ]]; then
    local component=config
    if $WITH_CODE; then component=code; fi
    full_log "$LOG_FILE" "Previous $component retained: ${WEB_STAGE}/previous"
  fi
}

prepare_restore_command() {
  local -a positional=()
  SKIP_YES=false
  while (( $# )); do
    case "$1" in
      -y|--yes) SKIP_YES=true ;;
      --with-code) WITH_CODE=true ;;
      --data-fingerprint) FINGERPRINT=true ;;
      --inherited-lock) INHERITED_LOCK=true ;;
      *) positional+=("$1") ;;
    esac
    shift
  done
  if $INHERITED_LOCK; then
    [[ /proc/$$/fd/9 -ef /run/lock/nextcloud-maintenance/service.lock ]] || restore_error "No inherited maintenance lock."
  else
    exec 9<>/run/lock/nextcloud-maintenance/service.lock
  fi
  flock -n 9 || restore_error "Another Nextcloud maintenance operation is running."
  if $WITH_CODE && [[ "$CMD" != all ]]; then restore_error "--with-code requires all."; fi

  RESTORE_SOURCE=${positional[0]:-}
  if [[ "$CMD" == db ]]; then
    (( ${#positional[@]} )) ||
      restore_error "db requires a dump path. Example: bash $0 db ${BACKUP_DIR}/nc_db_<timestamp>.sql.gz"
    if $PREPATCH_MODE; then
      valid_prepatch_timestamp "$RESTORE_SOURCE" || restore_error "Prepatch timestamp is invalid or older than 10 days."
    else
      valid_backup_timestamp "$RESTORE_SOURCE" || [[ -f "$RESTORE_SOURCE" ]] ||
        restore_error "Database dump not found: ${RESTORE_SOURCE}"
    fi
  else
    (( ${#positional[@]} )) || restore_error "$CMD requires a timestamp. Example: bash $0 $CMD 2026-09-22_16-41-22"
    valid_backup_timestamp "$RESTORE_SOURCE" || restore_error "Invalid archive timestamp."
  fi
}

run_restore() {
  local source="$1" label warning
  case "$CMD" in
    db)
      label='Database restore'
      warning='This overwrites the current Nextcloud database.'
      printf 'Will restore DATABASE ONLY from:\n  %s\n  target DB: %s\n' "$source" "$NC_DB"
      ;;
    all)
      label='Full restore'
      warning='This overwrites current Nextcloud data and database.'
      printf 'Will restore FULL backup:\n  Files+config : %s::%s\n  Database     : signed dump from the same snapshot\n  Data dir     : %s\n  Config dir   : %s/config\n' \
        "$BORG_REPO" "$source" "$NCDATA_DIR" "$NCWWW_DIR"
      ;;
    files)
      label='Files+config restore'
      warning='This overwrites current data and config (database unchanged).'
      printf 'Will restore FILES+CONFIG ONLY:\n  Archive : %s::%s\n  Data    : %s\n  Config  : %s/config\n' \
        "$BORG_REPO" "$source" "$NCDATA_DIR" "$NCWWW_DIR"
      ;;
  esac
  printf '\nWARNING: %s\n' "$warning"
  confirm "Type 'yes' to continue"
  full_log "$LOG_FILE" "Starting $label: $source"

  if [[ "$CMD" != db ]]; then stage_files "$source"; fi
  case "$CMD" in
    all) stage_archive_database "$source" ;;
    db)
      if valid_backup_timestamp "$source"; then
        stage_archive_database "$source" true
      else
        stage_database "$source"
      fi
      ;;
  esac

  begin_restore
  if [[ "$CMD" != db ]]; then swap_files; fi
  if [[ "$CMD" != files ]]; then swap_database; fi
  finish_restore

  full_log "$LOG_FILE" "$label completed: $source"
  case "$CMD" in
    db) printf '\nDatabase restore completed.\n  Dump : %s\n  Log  : %s\n' "$source" "$LOG_FILE" ;;
    all|files)
      printf '\n%s completed: %s\n  Data   : %s\n  Config : %s/config\n' "$label" "$source" "$NCDATA_DIR" "$NCWWW_DIR"
      if [[ "$CMD" == all ]]; then printf '  Snapshot: %s\n' "$source"; fi
      printf '  Log    : %s\n' "$LOG_FILE"
      ;;
  esac
  printf '%s\n' "The previous maintenance state was preserved."
}

[[ $# -ge 1 ]] || restore_usage
CMD="$1"
shift

if [[ "$CMD" == list-prepatch || "$CMD" == db-prepatch ]]; then
  [[ "${NC_RESTORE_OFFSITE:-0}" != 1 ]] || restore_error "Prepatch archives are local."
  [[ -d "$PREPATCH_REPO" && -n "$BORG_PASSPHRASE" ]] || restore_error "No accessible PostgreSQL prepatch repository."
  BORG_REPO="$PREPATCH_REPO"
  if [[ "$CMD" == list-prepatch ]]; then
    snapshots=$(borg list --short "$BORG_REPO") || restore_error "Could not list prepatch archives."
    while IFS= read -r snapshot; do
      if valid_prepatch_timestamp "$snapshot"; then printf '%s\n' "$snapshot"; fi
    done <<< "$snapshots"
    exit 0
  fi
  PREPATCH_MODE=true
  CMD=db
fi

restore_full_state() (
  local ts="$1" mode directory
  [[ $EUID == 0 ]] || restore_error "Run restore as root."
  valid_backup_timestamp "$ts" || restore_error "Invalid archive timestamp."
  mode=$(borg info --json "$BORG_REPO" | jq -er '.encryption.mode') ||
    restore_error "Could not verify the Borg repository."
  full_borg_encryption_is_supported "$mode" || restore_error "The repository must be encrypted."
  umask 077
  directory=$(mktemp -d "$BACKUP_DIR/full-state.$ts.XXXXXXXX")
  trap 'rm -rf -- "$directory"' EXIT
  (
    cd "$directory"
    borg extract --noacls --noxattrs "${BORG_REPO}::${ts}" full-state
    cd full-state
    [[ -f SHA256SUMS && -f volume-images.tsv ]]
    sha256sum --check --strict SHA256SUMS
  ) >> "$LOG_FILE" 2>&1 || restore_error "Companion state is missing or could not be verified."
  trap - EXIT
  printf '%s\n' "$directory/full-state"
)

case "$CMD" in
  -h|--help|help)
    restore_usage
    ;;

  list|ls)
    list_backups
    exit 0
    ;;

  latest)
    latest=$(get_latest_ts)
    [[ -n "$latest" ]] || restore_error "No backups found."
    echo "$latest"
    exit 0
    ;;

  full-state)
    [[ $# == 1 ]] || restore_error "full-state requires one timestamp."
    restore_full_state "$1"
    ;;

  all|files|db)
    [[ $EUID -eq 0 ]] || restore_error "Run restore as root."
    umask 077
    prepare_restore_command "$@"
    run_restore "$RESTORE_SOURCE"
    ;;
  *)
    restore_error "Unknown command: $CMD. Run: bash $0 --help"
    ;;
esac
EOF

  cat > /etc/logrotate.d/nextcloud <<'LOGROTATE'
/var/log/nextcloud/*.log {
    daily
    missingok
    rotate 14
    compress
    delaycompress
    notifempty
    create 0640 root root
}
LOGROTATE

  ok "Maintenance scripts installed."
}

print_summary() {
  local title="Nextcloud Full Installation Completed Successfully" hpb_status="unknown" item total_duration
  total_duration=$(elapsed)
  if [[ -f "${PROJECT_DIR}/.env" ]]; then
    hpb_status=$(grep '^HPB_OK=' "${PROJECT_DIR}/.env" | tail -1 | cut -d= -f2 || echo "unknown")
  fi

  if (( ${#COMPONENT_FAILED[@]} + ${#COMPONENT_SKIPPED[@]} > 0 )); then
    title="Nextcloud Full Installation Completed with Warnings"
  fi
  printf "\n"
  printf "${C_GREEN}============================================================${C_RESET}\n"
  printf "${C_GREEN}${C_BOLD}      %s${C_RESET}\n" "$title"
  printf "${C_GREEN}============================================================${C_RESET}\n\n"

  printf "  ${C_BOLD}Instance URL:${C_RESET}     ${C_CYAN}https://%s${C_RESET}\n" "$NC_DOMAIN"
  printf "  ${C_BOLD}Admin User:${C_RESET}       ${C_CYAN}%s${C_RESET}\n" "$NC_ADMIN_USER"
  printf "  ${C_BOLD}Admin Pass:${C_RESET}       ${C_CYAN}%s${C_RESET}\n" "$NC_ADMIN_PASS"
  printf "  ${C_BOLD}TLS Status:${C_RESET}       ${C_CYAN}%s${C_RESET}\n" "$SSL_STATUS"
  if [[ -n "${TLS_RUNTIME_NOTE:-}" ]]; then
    printf "  ${C_YELLOW}TLS note:${C_RESET}         %s\n" "$TLS_RUNTIME_NOTE"
  fi
  printf "  ${C_BOLD}Setup Time:${C_RESET}       ${C_CYAN}%s${C_RESET}\n" "$total_duration"
  printf "  ${C_BOLD}Components:${C_RESET}       ${C_GREEN}%d OK${C_RESET}, ${C_YELLOW}%d failed${C_RESET}, ${C_CYAN}%d skipped${C_RESET}\n" \
    "${#COMPONENT_OK[@]}" "${#COMPONENT_FAILED[@]}" "${#COMPONENT_SKIPPED[@]}"
  for item in "${COMPONENT_FAILED[@]}"; do
    printf "    ${C_YELLOW}Failed:${C_RESET} %s\n" "$item"
  done
  for item in "${COMPONENT_SKIPPED[@]}"; do
    printf "    ${C_CYAN}Skipped:${C_RESET} %s\n" "$item"
  done
  if (( ${#COMPONENT_FAILED[@]} + ${#COMPONENT_SKIPPED[@]} > 0 )); then
    printf "    Logs: %s/\n" "$LOG_DIR"
  fi
  printf "  ${C_BOLD}Docker Services:${C_RESET}  ${C_CYAN}Imaginary (9000), Elasticsearch (9200), Whiteboard (3002), Euro-Office (9980), Talk HPB (8081)${C_RESET}\n\n"

  printf "${C_BOLD}Management:${C_RESET}\n"
  printf "  Auto Update:      ${C_CYAN}bash %s/auto-update.sh${C_RESET}\n" "$PROJECT_DIR"
  printf "  Uninstaller:      ${C_CYAN}sudo bash %s/uninstall.sh --uninstall${C_RESET}\n\n" "$PROJECT_DIR"

  printf "${C_BOLD}Backup & Restore:${C_RESET}\n"
  printf "  Backup location:  ${C_CYAN}%s${C_RESET}\n" "$BACKUP_DIR"
  printf "  Borg passphrase:  ${C_CYAN}BORG_PASSPHRASE in %s/.env${C_RESET}\n" "$PROJECT_DIR"
  printf "  Enable daily:     ${C_CYAN}bash %s/backup-manager.sh enable${C_RESET}\n" "$PROJECT_DIR"
  if [[ ! -f /etc/cron.d/nextcloud-backup ]]; then
    warn "Daily backup is disabled."
  fi
  printf "  Run backup now:   ${C_CYAN}bash %s/backup-manager.sh now${C_RESET}\n" "$PROJECT_DIR"
  printf "  Restore latest:   ${C_CYAN}bash %s/restore.sh all \"\$(bash %s/restore.sh latest)\"${C_RESET}\n\n" \
    "$PROJECT_DIR" "$PROJECT_DIR"

  if [[ "$hpb_status" == false ]]; then
    info "Talk can use internal signaling while the verified HPB is unavailable."
  fi
}


finalize_full_tls_summary() {
  TLS_RUNTIME_MODE="self-signed fallback"
  TLS_RUNTIME_LE="no"
  if served_cert_is_trusted "$NC_DOMAIN"; then
    TLS_RUNTIME_MODE="trusted HTTPS"
    TLS_RUNTIME_LE="yes"
  fi
  TLS_RUNTIME_CERT="active"
  TLS_RUNTIME_HTTPS="ok"
  TLS_RUNTIME_VERIFY="pass"
  TLS_RUNTIME_HSTS="off"
  if grep -q 'Strict-Transport-Security' "$SSL_VHOST_CONF"; then TLS_RUNTIME_HSTS="on"; fi
  TLS_RUNTIME_WATCHER="active"
  if ! systemctl is-active --quiet certbot.timer; then TLS_RUNTIME_WATCHER="timer unavailable"; fi
}


install_marker() {
  (umask 077; touch "$PROJECT_DIR/$1")
}

verify_full_record() {
  local path
  for path in .env .db-created .full-installing .full-uninstalled; do
    if [[ -e "$PROJECT_DIR/$path" || -L "$PROJECT_DIR/$path" ]]; then
      protected_install_record "$PROJECT_DIR/$path" || die "Untrusted Full record: $path."
    fi
  done
  if [[ -f "$PROJECT_DIR/.env" ]]; then
    [[ "$(existing_install_value DOCKER_DIR)" == "$DOCKER_DIR" &&
       "$(existing_install_value NCWWW_DIR)" == "$NCWWW_DIR" &&
       "$(existing_install_value NCDATA_DIR)" == "$NCDATA_DIR" ]] ||
      die "Installation record does not identify a managed Full instance."
  fi
}

set_full_php_version() {
  if [[ -z "${PHP_VER:-}" ]]; then
    local candidate count=0 branch
    for candidate in /etc/apache2/conf-enabled/php*-fpm.conf; do
      [[ "${candidate##*/}" =~ ^php([0-9]+[.][0-9]+)-fpm[.]conf$ ]] || continue
      branch="${BASH_REMATCH[1]}"
      if systemctl is-active --quiet "php$branch-fpm"; then
        PHP_VER="$branch"
        ((count+=1))
      fi
    done
    [[ "$count" == 1 ]] || die "Could not identify the active PHP-FPM branch."
    set_env_kv PHP_VER "$PHP_VER"
  fi
  [[ "$PHP_VER" =~ ^[0-9]+[.][0-9]+$ && -x "/usr/bin/php$PHP_VER" ]] ||
    die "Invalid or unavailable PHP version."
}

refresh_existing_full() {
  local requested_domain="${CLI_DOMAIN:-${NC_DOMAIN:-}}" requested_ip="${CLI_IP:-${SERVER_IP_OVERRIDE:-}}"
  local requested_admin="${CLI_ADMIN_USER:-${NC_ADMIN_USER:-}}" requested_pass="${CLI_ADMIN_PASS:-${NC_ADMIN_PASS:-}}"
  protected_install_record "$PROJECT_DIR/.env" || die "Untrusted Full installation record."
  full_load_environment "$PROJECT_DIR/.env"
  [[ -z "$requested_domain" || "$requested_domain" == "$NC_DOMAIN" ]] || die "Domain changes require a separate migration."
  [[ -z "$requested_ip" || "$requested_ip" == "$SERVER_IP" ]] || die "IP changes require a separate migration."
  [[ -z "$requested_admin" && -z "$requested_pass" ]] || die "Admin options apply to new installations only."
  if [[ -f "$DOCKER_DIR/docker-compose.yml" || -f "$HPB_DIR/docker-compose.yml" ]]; then
    verify_full_docker_network
  fi
  set_full_php_version
  local -a occ=(nextcloud_without_locks runuser -u www-data -- "/usr/bin/php$PHP_VER" "$NCWWW_DIR/occ")
  "${occ[@]}" status --output=json | full_status_is_ready || die "The existing Nextcloud instance is not ready."
  full_verify_data_target "${occ[@]}" || die "Recorded database or data paths do not match."
  restrict_existing_web_cron || die "Could not safely block web access to cron.php. Check the managed Apache sites."
  install_runtime_libraries
  install_webroot_permissions_tool
  set_webroot_permissions lock
  configure_trusted_proxies "$SERVER_IP" || die "Could not update trusted proxies."
  "${occ[@]}" config:system:set upgrade.disable-web --type=boolean --value=true
  full_configure_talk_stun existing >> "$LOG_DIR/hpb.log" 2>&1 || warn "Talk STUN could not be repaired."
  repair_legacy_full_turn "${occ[@]}" || warn "Legacy Talk TURN could not be repaired."
  install_ssl_watcher
  migrate_full_watchtower >> "$LOG_DIR/docker-update.log" 2>&1 ||
    die "Could not remove the Full-owned Watchtower. See $LOG_DIR/docker-update.log."
  migrate_eurooffice_network >> "$LOG_DIR/docker-update.log" 2>&1 ||
    die "Could not restrict the existing Euro-Office network. See $LOG_DIR/docker-update.log."
  configure_cron_and_tools
  configure_apps_read_only
  install_project_uninstaller
  nextcloud_detect_network
  migrate_full_image_aliases >> "$LOG_DIR/docker-update.log" 2>&1 ||
    die "Could not migrate installed containers to latest aliases. Check $LOG_DIR/docker-update.log."
  migrate_full_nats >> "$LOG_DIR/hpb.log" 2>&1 ||
    die "Could not migrate installed NATS to protected authentication. Check $LOG_DIR/hpb.log."
  repair_full_hpb_configuration >> "$LOG_DIR/hpb.log" 2>&1 || warn "Could not repair the installed HPB configuration."
  full_sync_talk_hpb || warn "Talk HPB could not be reconciled."
  if $FORCE_DEPLOY; then flock -u 9; exec "$PROJECT_DIR/auto-update.sh"; fi
  ok "Full maintenance tools refreshed for https://$NC_DOMAIN."
}

main() {
  parse_args "$@"
  [[ $EUID -eq 0 ]] || die "Must run as root."
  [[ ! -L "$PROJECT_DIR" ]] || die "The project path may not be a symlink."
  if [[ -e "$PROJECT_DIR" ]]; then
    [[ -d "$PROJECT_DIR" && "$(realpath -e "$PROJECT_DIR")" == "$PROJECT_DIR" ]] || die "Invalid project path."
    case "$(stat -c '%u:%a' "$PROJECT_DIR")" in
      0:700|0:750|0:755) ;;
      *) die "The project folder must be writable only by root." ;;
    esac
  fi
  verify_full_record
  if $DO_UNINSTALL; then run_uninstaller; return; fi
  ! $PURGE_BACKUPS || die "--purge-backups requires --uninstall."
  trap on_exit EXIT
  export DEBIAN_FRONTEND=noninteractive
  acquire_maintenance_lock
  install -d -m 0755 /etc/tmpfiles.d
  printf '%s\n' 'd /run/lock/nextcloud-maintenance 0700 root root -' \
    'f /run/lock/nextcloud-maintenance/service.lock 0600 root root -' > /etc/tmpfiles.d/nextcloud-maintenance.conf
  if [[ -f "$NCWWW_DIR/config/config.php" && ! -e "$PROJECT_DIR/.full-installing" ]]; then
    refresh_existing_full
    return
  fi
  ! $FORCE_DEPLOY || die "--force requires an installed Full instance."
  load_full_image_preferences || die "Could not read the saved Docker image settings."
  full_valid_image_mirror "${FULL_IMAGE_MIRROR:-}" || die "Invalid FULL_IMAGE_MIRROR registry path."
  [[ "$HPB_IMAGE" =~ ^[a-zA-Z0-9._:/-]+:latest(@sha256:[a-f0-9]{64})?$ ]] || die "Invalid HPB image reference."
  preflight_checks
  resolve_network_and_domain
  start_install_timing
  finish_install_phase preflight-and-package-index
  install_marker .full-installing
  install_runtime_libraries
  start_full_core_preparation
  prepare_system
  configure_parspack_host_dep11 || warn "Could not disable DEP-11 for the host's ParsPack APT entries."
  allow_full_core_extraction
  finish_install_phase base-packages
  start_full_office_font_job
  setup_firewall
  finish_install_phase firewall
  setup_docker
  finish_install_phase docker-packages
  start_full_image_jobs
  setup_php
  finish_install_phase php-packages
  setup_webserver
  setup_database
  setup_redis
  finish_install_phase apache-postgresql-redis
  TURN_SECRET="${TURN_SECRET:-$(openssl rand -hex 32)}"
  setup_turn_server >> "$LOG_DIR/turn.log" 2>&1 &
  TURN_PID=$!
  # A package transaction can restart Docker while image jobs are running.
  verify_full_docker_network
  touch "$FULL_IMAGE_WORK/pull-retry-ready"
  install_webroot_permissions_tool
  CODE_PERMISSIONS_OPEN=true
  deploy_nextcloud_codebase
  local coturn_wait_started="$SECONDS"
  wait_or_die TURN_PID "Coturn setup" turn.log
  record_full_core_timing wait-coturn "$coturn_wait_started"
  finish_install_phase core-deployment-and-coturn
  setup_ssl_and_vhosts
  prepare_full_instance_environment
  prepare_full_docker_services
  # The guarded network may have needed nftables. Release the font APT job
  # only after the parent has finished that last package transaction.
  touch "$FULL_IMAGE_WORK/office-apt-ready"
  finish_install_phase vhosts-and-docker-configuration
  install_nextcloud_instance
  wait_le_certificate
  finish_install_phase core-apps-and-tls
  touch "$FULL_IMAGE_WORK/compose-ready"
  start_talk_hpb_job
  finish_full_office_font_job
  enable_eurooffice_boot_service || die "Could not enable guarded Euro-Office startup."
  finish_install_phase docker-release-and-fonts
  finish_full_docker_services
  configure_apps_read_only
  set_webroot_permissions lock
  CODE_PERMISSIONS_OPEN=false
  open_bootstrap_gate
  finish_install_phase docker-image-completion-and-apps
  configure_docker_services
  finish_install_phase docker-service-readiness-and-config
  configure_client_push
  finish_talk_hpb_job
  finish_install_phase talk-hpb-and-notify-push
  configure_cron_and_tools
  seed_ubuntu_package_receipts || warn "Could not record initial Ubuntu package origins."
  install_project_uninstaller
  wait_for_full_service full_web_stack_may_start apache2 full_nextcloud_http_ready ||
    die "Nextcloud failed its HTTP/database readiness check."
  for unit in apache2 "php$PHP_VER-fpm" redis-server cron; do
    wait_for_full_service full_systemd_service_may_start "$unit" service_is_active "$unit" ||
      die "$unit stopped before it became ready."
  done
  rm -f -- "$PROJECT_DIR/.full-installing" "$PROJECT_DIR/.full-uninstalled"
  finalize_full_tls_summary
  report_compose_health
  finish_install_phase maintenance-and-final-checks
  print_summary
  if (( ${#COMPONENT_FAILED[@]} > 0 )); then return 3; fi
}

main "$@"
