#!/usr/bin/env bash

# nextcloud-lite-noninteractive.sh
# Production Nextcloud automated installer for Ubuntu 24.04 and 26.04 LTS

# Domain sources (priority):
#   1. -d/--domain flag
#   2. NC_DOMAIN env var
#   3. NC_DOMAIN from an existing /opt/nextcloud/.env
#   4. Auto <prefix>.<ip-dashed>.abrhaland.net

set -Eeuo pipefail
readonly LITE_INTERACTIVE=false

readonly SCRIPT_START_TIME=$SECONDS
SCRIPT_PATH=""
if [[ -f "${BASH_SOURCE[0]:-}" ]]; then
  SCRIPT_PATH=$(readlink -f -- "${BASH_SOURCE[0]}")
fi
readonly SCRIPT_PATH


PROJECT_DIR="/opt/nextcloud"
NCWWW_DIR="/var/www/nextcloud"
NCDATA_DIR="/var/nextcloud-data"
BACKUP_DIR="${PROJECT_DIR}/backups"
LOG_DIR="/var/log/nextcloud"
SSL_CERT_DIR="/etc/ssl/nextcloud"
ACME_ROOT="/var/lib/nextcloud-acme"
BOOTSTRAP_GATE="/etc/apache2/nextcloud-bootstrap.conf"
BOOTSTRAP_ADMIN="/etc/apache2/nextcloud-bootstrap-admin"
MAINTENANCE_LOCK="/run/lock/nextcloud-maintenance/service.lock"
SIGNALING_CONF="/etc/nextcloud-spreed-signaling/server.conf"

CLI_DOMAIN=""
CLI_EMAIL=""
CLI_ADMIN_USER=""
CLI_ADMIN_PASS=""
CLI_IP=""
FORCE_DEPLOY=false
INSTALL_APT_WORK=""
INSTALL_APT_INDEX_READY=false
CODE_PERMISSIONS_OPEN=false
DO_UNINSTALL=false
ASSUME_YES=false
REMOVE_INSTALLER=false
PURGE_BACKUPS=false
SUBDOMAIN_PREFIX="${SUBDOMAIN_PREFIX:-nxcloud}"

# Source: lite-src/lib/runtime.sh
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

lite_record_value() {
  local key="$1" record="$2"
  awk -v key="$key" 'index($0, key "=") == 1 { print substr($0, length(key)+2); exit }' "$record"
}

lite_load_environment() {
  local record="$1"
  if ! protected_install_record "$record"; then
    printf '%s\n' 'Lite requires a root-owned .env with mode 600.' >&2
    return 1
  fi
  # shellcheck source=/dev/null
  source "$record"
}

lite_timestamp() {
  date '+%Y-%m-%d %H:%M:%S'
}

lite_log() {
  local file="$1"
  shift
  printf '[%s] %s\n' "$(lite_timestamp)" "$*" | tee -a "$file"
}

lite_read_http_status() {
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

lite_status_is_ready() {
  jq -e '.installed == true and .maintenance == false and .needsDbUpgrade == false' >/dev/null
}

# Change only the installer-managed apps root and preserve any custom roots.
lite_set_apps_writable() {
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

lite_verify_data_target() {
  local setting value
  for setting in dbtype dbhost dbname dbuser datadirectory; do
    value=$("$@" config:system:get "$setting") || return 1
    case "$setting:$value" in
      dbtype:pgsql|dbhost:127.0.0.1|dbhost:127.0.0.1:5432|"dbname:$NC_DB"|"dbuser:$NC_DB_USER"|"datadirectory:$NCDATA_DIR") ;;
      *) printf '%s\n' "$setting differs from the Lite installation record." >&2; return 1 ;;
    esac
  done
}

lite_borg_encryption_is_supported() {
  case "$1" in
    repokey|repokey-blake2|keyfile|keyfile-blake2) return 0 ;;
    *) return 1 ;;
  esac
}

# Callers supply service order and their own state so a failed stop still
# leaves enough information for the exit handler to resume the service.
lite_pause_services() {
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

lite_resume_services() {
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

lite_occ_private() (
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

# Source: shared/network-location.sh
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

# Source: lite-src/lib/apt-sources.sh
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

morph027_pin() {
  local dir="/etc/nextcloud-hpb" file="/etc/nextcloud-hpb/morph027.fingerprint" pin
  [[ ! -L "$dir" && ! -L "$file" && -f "$file" ]] || return 1
  case "$(stat -c '%u:%a' -- "$dir")" in
    0:700|0:755) ;;
    *) return 1 ;;
  esac
  [[ "$(stat -c '%u:%a' -- "$file")" == 0:600 ]] || return 1
  pin=$(<"$file")
  [[ "$pin" =~ ^[0-9A-Fa-f]{40}$ ]] || return 1
  printf '%s\n' "${pin^^}"
}

write_morph027_apt_source() {
  local work="$1" pin="$2" arch keyring="$1/morph027.gpg"
  [[ "$pin" =~ ^[A-F0-9]{40}$ ]] || return 1
  arch=$(dpkg --print-architecture) || return 1
  mkdir -m 0700 "$work/gnupg" || return 1
  curl --proto '=https' --proto-redir '=https' --fail --silent --show-error --location \
    --connect-timeout 6 --max-time 15 \
    https://packaging.gitlab.io/nextcloud-spreed-signaling/gpg.key \
    -o "$work/morph027.asc" || return 1
  gpg --no-options --homedir "$work/gnupg" --batch --import "$work/morph027.asc" || return 1
  export_pinned_key "$work/gnupg" "$pin" "$keyring" || return 1
  chmod 0644 "$keyring" || return 1
  printf 'deb [arch=%s signed-by=%s,%s] %s signaling main\n' \
    "$arch" "$keyring" "$pin" https://packaging.gitlab.io/nextcloud-spreed-signaling
}

ubuntu_apt_archive_pattern() {
  printf '%s\n' '(^|[[:space:]])(https?://(archive[.]ubuntu[.]com|security[.]ubuntu[.]com|ports[.]ubuntu[.]com)/|mirror[+]file:/+var/lib/apt/nextcloud-[^[:space:]]+/ubuntu-(archive|security)[.]mirrors([[:space:]]|/|$))'
}

prepare_installer_apt() {
  [[ -z "${INSTALL_APT_WORK:-}" ]] || return 0
  local transport=https
  if [[ ! -s /etc/ssl/certs/ca-certificates.crt ]]; then transport=http; fi
  INSTALL_APT_WORK=$(mktemp -d /var/lib/apt/nextcloud-bootstrap.XXXXXXXX) || return 1
  # APT can reuse its parsed cache only within this installer's source and list directory.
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
  mark_phase "preflight: APT lock"
  wait_for_apt
  mark_phase "preflight: signed APT index"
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

lite_can_reuse_ubuntu_apt_index() {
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

lite_php_package_names() {
  local branch="$1" module
  printf '%s\n' php-common
  for module in fpm cli common opcache readline pgsql gd curl xml zip mbstring intl \
    bcmath gmp bz2 imagick redis apcu igbinary; do
    printf 'php%s-%s\n' "$branch" "$module"
  done
}

# Source: shared/ubuntu-apt.sh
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

# Source: lite-src/lib/release-download.sh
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

# Source: shared/mirror-downloads.sh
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

# Source: lite-src/lib/tls.sh
# TLS policy shared by first-time setup, the certificate watcher and the renewal hook.
HSTS_DIRECTIVE='Header always set Strict-Transport-Security "max-age=15552000; includeSubDomains"'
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

lite_notify_push_web_ready() {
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

# Source: lite-src/lib/talk.sh
# Talk expects STUN addresses as strings, unlike its structured TURN entries.
lite_configure_talk_stun() {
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

# Reconcile the Lite-owned HPB endpoint using authenticated HTTPS and Talk's
# required protocol features. Keep the package eligible for signed APT updates.
lite_hpb_is_compatible() {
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

lite_sync_talk_hpb() (
  local endpoint="wss://$NC_DOMAIN/standalone-signaling" state managed custom verified log
  local -a talk_occ=(nextcloud_without_locks runuser -u www-data -- "/usr/bin/php${PHP_VER}" "$NCWWW_DIR/occ")
  [[ -n "${SIGNALING_SECRET:-}" ]] || return 0
  log="${LOG_DIR:-/var/log/nextcloud}/hpb.log"
  state=$("${talk_occ[@]}" config:app:get spreed signaling_servers --default-value='{}' 2>>"$log") || return 1
  jq -e 'type == "object" and ((.servers // []) | type == "array")' <<< "$state" >/dev/null || return 1

  # Talk shares one secret across all endpoints. Never replace a manual secret.
  if LITE_SIGNALING_SECRET="$SIGNALING_SECRET" jq -e '
    ((.servers // [] | length) > 0 and .secret != env.LITE_SIGNALING_SECRET)
  ' <<< "$state" >/dev/null; then
    return 0
  fi
  managed=$(jq --arg url "$endpoint" '[.servers[]? | select(.server == $url)] | length' <<< "$state") || return 1
  custom=$(jq --arg url "$endpoint" '[.servers[]? | select(.server != $url)] | length' <<< "$state") || return 1
  verified=$(jq -r '.servers[0].verify // false' <<< "$state") || return 1

  if ! lite_hpb_is_compatible "$NC_DOMAIN"; then
    if (( managed > 0 )); then
      "${talk_occ[@]}" talk:signaling:delete "$endpoint" >> "$log" 2>&1 || return 1
      lite_log "$log" "Removed the unavailable or incompatible Lite HPB endpoint."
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
  lite_occ_private talk:signaling:add --verify "$endpoint" "$SIGNALING_SECRET" >> "$log" 2>&1 || return 1
  set_env_kv HPB_OK true
)

# Source: lite-src/installer/reporting.sh
# Installer output, timing and background job handling.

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

set_env_kv() {
  local key="$1" value="$2" file="$PROJECT_DIR/.env"
  protected_install_record "$file" || return 1
  LITE_RECORD_VALUE="$value" awk -v key="$key" '
    index($0, key "=") == 1 {
      if (!found) print key "=" ENVIRON["LITE_RECORD_VALUE"]
      found=1
      next
    }
    { print }
    END { if (!found) print key "=" ENVIRON["LITE_RECORD_VALUE"] }
  ' "$file" | write_runtime_file "$file" 0600
}

elapsed() {
  local duration=$((SECONDS - SCRIPT_START_TIME))
  printf "%dm %ds" "$((duration / 60))" "$((duration % 60))"
}

wait_for_apt() {
  local until=$((SECONDS + 180))
  while fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; do
    (( SECONDS < until )) || die "Timed out waiting for dpkg. Finish the other APT operation and retry."
    sleep 2
  done
}

wait_until() {
  local timeout="$1"; shift
  local waited=0
  while ! "$@" >/dev/null 2>&1; do
    if (( waited >= timeout * 2 )); then
      return 1
    fi
    sleep 0.5
    waited=$((waited + 1))
  done
}

service_is_active() { systemctl is-active --quiet "$1" 2>/dev/null; }

port_is_listening() { ss -tlnH 2>/dev/null | grep -qE ":${1}([^0-9]|$)"; }

journal_has_line() {
  journalctl -u "$1" --since "$2" --no-pager 2>/dev/null | grep -qF "$3"
}

PHASE_LAST=${SCRIPT_START_TIME:-${SECONDS:-0}}
PHASE_NAME="startup"
declare -a PHASE_NAMES=()
declare -a PHASE_SECS=()

mark_phase() {
  local now=${SECONDS:-0}
  PHASE_NAMES+=("${PHASE_NAME}")
  PHASE_SECS+=($((now - PHASE_LAST)))
  mkdir -p "${LOG_DIR}" 2>/dev/null || true
  printf '%s\t+%02ds\tt=%04ds\t%s\n' "$(date +%H:%M:%S)" \
    "$((now - PHASE_LAST))" "$now" "${PHASE_NAME}" \
    >> "${LOG_DIR}/phase-timing.log" 2>/dev/null || true
  PHASE_LAST=$now
  PHASE_NAME="$1"
}

write_phase_report() {
  {
    printf '=== %s  total=%ss (%s) ===\n' \
      "$(date '+%Y-%m-%d %H:%M:%S')" "${SECONDS:-0}" "$(elapsed)"
    local i
    for i in "${!PHASE_NAMES[@]}"; do
      printf '  %-32s %5ds\n' "${PHASE_NAMES[$i]}" "${PHASE_SECS[$i]}"
    done
    printf '  %-32s %5ds (open)\n' "${PHASE_NAME}" "$((SECONDS - PHASE_LAST))"
  } >> "${LOG_DIR}/phase-timing.log" 2>/dev/null || true
}

record_lite_apt_timing() {
  local phase="$1" started="$2" now=$SECONDS
  [[ -n "${LITE_APT_TIMING:-}" ]] || return 0
  printf '%s\t%d\t%d\n' "$phase" "$((now - started))" "$((now - SCRIPT_START_TIME))" \
    2>/dev/null >> "$LITE_APT_TIMING" || true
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

on_exit() {
  local exit_code=$?
  local bg_pid
  clean_lite_core_preparation
  for bg_pid in ${TURN_PID:-} \
                ${PREWARM_PID:-} ${LE_PID:-} ${CRON_PID:-}; do
    [[ -n "$bg_pid" ]] && kill "$bg_pid" 2>/dev/null || true
  done
  if [[ -n "${INSTALL_APT_WORK:-}" ]]; then rm -rf -- "$INSTALL_APT_WORK"; fi
  if $CODE_PERMISSIONS_OPEN; then
    if ! set_webroot_permissions lock >> "${LOG_DIR}/installer.log" 2>&1; then
      err "Could not relock Nextcloud code; public access remains blocked."
    fi
  fi
  if [[ $exit_code -ne 0 ]]; then
    printf "\n${C_RED}[!] Installation failed with exit status %d${C_RESET}\n" "$exit_code" >&2
    printf "Check the logs in %s for details.\n" "${LOG_DIR}" >&2

  fi
}

# Source: lite-src/installer/cli.sh
# Installer options and argument parsing.

usage() {
  cat << 'EOF'
Nextcloud Production Automated Installer (non-interactive)

Usage:
  sudo bash nextcloud-lite-noninteractive.sh [options]

Options:
  -d, --domain <fqdn>       Fully qualified domain name
                            (auto <prefix>.<ip-dashed>.abrhaland.net if omitted)
  -e, --email <email>       Admin email for Let's Encrypt
  -u, --admin-user <user>   Admin username (auto-generated if omitted)
      --admin-pass-file <file>
                            Read admin password from a root-owned mode 600 file
      --ip <address>        Override public IP (required when behind NAT
                            and external IP detection fails)
  -f, --force               Check for an approved step-by-step update on an existing instance
      --remove-installer    Delete the input script after a successful installation
      --uninstall           Remove this Nextcloud instance and retain local backups
      --purge-backups       With --uninstall, also erase the local backup directory
  -y, --yes                 Explicitly approve uninstall when running unattended
  -h, --help                Show this help

Updates use /opt/nextcloud/auto-update.sh. It stops web services, updates code,
and makes code read-only to web workers again before restarting services.

Optional Morph027 repository:
  Set a separately verified primary fingerprint in the root-owned file
  /etc/nextcloud-hpb/morph027.fingerprint (mode 0600). Otherwise HPB uses
  official Ubuntu APT sources only.

Environment:
  NC_DOMAIN, NC_ADMIN_EMAIL, NC_ADMIN_USER, NC_ADMIN_PASS,
  SUBDOMAIN_PREFIX, SERVER_IP_OVERRIDE
  NC_TALK_MCU_URL connects signaling to an already provisioned Janus WebSocket.
  NC_KEEP_LEGACY_PUBLIC_PROXY=1 preserves the old index 1 entry when an
  operator intentionally uses that same public IP as a reverse proxy.
EOF
  exit 0
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -d|--domain)      [[ -n "${2:-}" && "${2}" != --* && "${2}" != -[deupfyh] ]] || die "Option $1 requires a domain.";      CLI_DOMAIN="$2"; shift 2 ;;
      -e|--email)       [[ -n "${2:-}" && "${2}" != --* && "${2}" != -[deupfyh] ]] || die "Option $1 requires an email.";      CLI_EMAIL="$2"; shift 2 ;;
      -u|--admin-user)  [[ -n "${2:-}" && "${2}" != --* && "${2}" != -[deupfyh] ]] || die "Option $1 requires a username.";    CLI_ADMIN_USER="$2"; shift 2 ;;
      --admin-pass-file) [[ -n "${2:-}" ]] || die "Option $1 requires a file."
                        protected_install_record "$2" || die "Password file must be root-owned with mode 600."
                        CLI_ADMIN_PASS=$(<"$2")
                        [[ -n "$CLI_ADMIN_PASS" ]] || die "Password file is empty."
                        shift 2 ;;
      -p|--admin-pass|--admin-pass=*) die "Use --admin-pass-file or NC_ADMIN_PASS for a custom password." ;;
      --ip)             [[ -n "${2:-}" && "${2}" != --* && "${2}" != -[deupfyh] ]] || die "Option $1 requires an IP.";         CLI_IP="$2"; shift 2 ;;
      -f|--force)       FORCE_DEPLOY=true; shift ;;
      --remove-installer) REMOVE_INSTALLER=true; shift ;;
      --uninstall)      DO_UNINSTALL=true; shift ;;
      --purge-backups)  PURGE_BACKUPS=true; shift ;;
      -y|--yes)         ASSUME_YES=true; shift ;;
      -h|--help)        usage ;;
      *)                die "Unknown parameter: $1. Run --help." ;;
    esac
  done
}

# Source: lite-src/installer/preflight.sh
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
  mark_phase "preflight: network tools and retry"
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
  check_host_requirements Lite
  if [[ ! -f "$PROJECT_DIR/.lite-installing" && ! -f "$PROJECT_DIR/.lite-uninstalled" ]]; then
    check_fresh_host_conflicts
  fi
  mark_phase "preflight: IP and location"
  prepare_network_apt
  INSTALL_APT_INDEX_READY=true
  mkdir -p "$PROJECT_DIR" "$BACKUP_DIR" "$LOG_DIR" "$SSL_CERT_DIR"
  chmod 750 "$PROJECT_DIR" "$LOG_DIR"
  LITE_APT_TIMING="$LOG_DIR/apt-stage-timing.tsv"
  printf 'phase\tduration_seconds\telapsed_seconds\n' 2>/dev/null > "$LITE_APT_TIMING" || true
  (umask 077; touch "$PROJECT_DIR/.lite-installing")
}

# Source: lite-src/installer/network.sh
# Address and domain selection, UFW and local NATS.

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

is_valid_fqdn() {
  [[ "$1" == *.* ]] && is_valid_domain "$1"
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
  # This combined rule was created by older Lite installers. Separate rules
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

prepare_local_nats() {
  local dir=/etc/nextcloud-nats token
  install -d -m 0700 "$dir"
  if [[ ! -f "$dir/token" ]]; then
    (umask 077; openssl rand -hex 32 > "$dir/token")
  fi
  token=$(<"$dir/token")
  [[ "$token" =~ ^[a-f0-9]{64}$ ]] || die "NATS authentication token is invalid."
  (umask 077; cat > "$dir/nats.conf" <<NATS
listen: "127.0.0.1:4222"
authorization {
  token: "${token}"
}
NATS
  )
  install -d -m 0755 /etc/systemd/system/nats-server.service.d
  cat > /etc/systemd/system/nats-server.service.d/nextcloud-lite.conf <<'UNIT'
[Service]
LoadCredential=nextcloud-nats.conf:/etc/nextcloud-nats/nats.conf
ExecStart=
ExecStart=/usr/sbin/nats-server -c %d/nextcloud-nats.conf
IPAddressDeny=any
IPAddressAllow=localhost
UNIT
  systemctl daemon-reload
  if service_is_active nats-server; then
    systemctl restart nats-server || die "Could not restrict the existing NATS service."
  fi
}

nats_is_local() {
  local bindings
  bindings=$(ss -H -ltn 'sport = :4222' | awk '{print $4}') || return 1
  [[ "$bindings" == "127.0.0.1:4222" ]]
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
    if is_valid_fqdn "$input"; then
      PROMPTED_DOMAIN="$input"
      return 0
    fi
    warn "Invalid domain: '${input}' - re-enter, or press Enter for the auto domain."
  done
}

resolve_network_and_domain() {
  if $LITE_INTERACTIVE; then
    info "Resolving network configuration..."
  else
    info "Resolving network configuration (non-interactive)..."
  fi

  SERVER_IP=$(detect_public_ip)
  [[ -n "$SERVER_IP" ]] || die "Unable to detect public IP."

  local ip_dashed fallback_domain
  ip_dashed=$(echo "${SERVER_IP}" | tr '.' '-')
  fallback_domain="${SUBDOMAIN_PREFIX}.${ip_dashed}.abrhaland.net"

  local domain_input="${CLI_DOMAIN:-${NC_DOMAIN:-}}"
  local domain_src="flag/env"
  if [[ -z "$domain_input" && -f "${PROJECT_DIR}/.env" ]]; then
    local env_domain=""
    env_domain=$(grep '^NC_DOMAIN=' "${PROJECT_DIR}/.env" 2>/dev/null | head -1 | cut -d= -f2- || true)
    env_domain="${env_domain//\"/}"
    if [[ -n "$env_domain" ]] && is_valid_domain "$env_domain"; then
      domain_input="$env_domain"
      domain_src="existing .env"
    fi
  fi
  if [[ -n "$domain_input" ]]; then
    if [[ "$domain_src" != "existing .env" ]]; then
      is_valid_fqdn "$domain_input" || die "A fully qualified domain is required: ${domain_input}"
    fi
    substep "Domain from ${domain_src}: ${domain_input}"
  else
    if $LITE_INTERACTIVE && [[ -t 0 ]]; then
      prompt_for_domain "$fallback_domain"
      domain_input="$PROMPTED_DOMAIN"
    fi
    if [[ -z "$domain_input" ]]; then
      domain_input="$fallback_domain"
      if $LITE_INTERACTIVE; then
        substep "No domain entered. Auto-selected: ${fallback_domain}"
      else
        substep "No domain supplied. Auto-selected: ${fallback_domain}"
      fi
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

  if ! grep -qE "[[:space:]]${NC_DOMAIN//./\\.}([[:space:]]|$)" /etc/hosts; then
    echo "127.0.0.1 ${NC_DOMAIN}" >> /etc/hosts
    substep "Added '127.0.0.1 ${NC_DOMAIN}' to /etc/hosts"
  fi
}

# Source: lite-src/installer/packages.sh
# Base packages and signaling package installation.

disable_legacy_hpb_repo() {
  local source backup=""
  for source in /etc/apt/sources.list.d/morph027.list \
                /etc/apt/sources.list.d/morph027-nextcloud-spreed-signaling.list; do
    [[ -f "$source" ]] || continue
    # Archive the dedicated source files. Leave mixed or unrelated files alone.
    if awk '
      /^[[:space:]]*(#|$)/ { next }
      /https?:\/\/packaging\.gitlab\.io\/nextcloud-spreed-signaling\/?[[:space:]]/ { found=1; next }
      { other=1 }
      END { exit !(found && !other) }
    ' "$source"; then
      if [[ -z "$backup" ]]; then
        backup=$(mktemp -d "${PROJECT_DIR}/legacy-hpb-apt.XXXXXXXX")
      fi
      mv -- "$source" "$backup/"
    fi
  done
  if [[ -n "$backup" ]]; then
    warn "Legacy Morph027 APT source archived at ${backup}. HPB now uses isolated APT sources."
  fi
}

install_hpb_from_apt() (
  local pin="${1:-}" work
  work=$(mktemp -d /var/lib/apt/nextcloud-hpb.XXXXXXXX) || return 1
  trap 'rm -rf -- "$work"' EXIT
  chmod 0755 "$work" || return 1
  mkdir "$work/lists" "$work/empty" || return 1
  write_ubuntu_apt_sources "$work" > "$work/sources.list" || return 1
  : > "$work/preferences" || return 1

  local -a install_args=(install -y -qq --no-install-recommends nextcloud-spreed-signaling)
  if [[ -z "$pin" ]] && lite_can_reuse_ubuntu_apt_index "$work"; then
    wait_for_apt
    # Stage authenticated packages first. A stale package URL can then fall
    # back to a fresh index before any package or service state is changed.
    if installer_apt_get --download-only "${install_args[@]}"; then
      substep "Reusing the signed Ubuntu package index for Talk Signaling."
      installer_apt_get "${install_args[@]}"
      return
    fi
    substep "Could not download Talk Signaling using the earlier Ubuntu index. Refreshing APT metadata."
  fi

  if [[ -n "$pin" ]]; then
    write_morph027_apt_source "$work" "$pin" >> "$work/sources.list" || return 1
    # Allow only the HPB server package from this third party, not the keyring
    # package or arbitrary dependencies published by the same APT repository.
    cat > "$work/preferences" <<'PREF' || return 1
Package: nextcloud-spreed-signaling
Pin: origin "packaging.gitlab.io"
Pin-Priority: 700

Package: *
Pin: origin "packaging.gitlab.io"
Pin-Priority: -1
PREF
  fi

  local -a options=(
    -o "Dir::Etc::sourcelist=$work/sources.list"
    -o "Dir::Etc::sourceparts=$work/empty"
    -o "Dir::Etc::preferences=$work/preferences"
    -o "Dir::Etc::preferencesparts=$work/empty"
    -o "Dir::State::lists=$work/lists"
    -o Dir::Cache::pkgcache=
    -o Dir::Cache::srcpkgcache=
    -o APT::Get::AllowUnauthenticated=false
    -o Acquire::AllowInsecureRepositories=false
    -o Acquire::AllowDowngradeToInsecureRepositories=false
    -o Acquire::Languages=none
    -o Acquire::http::Timeout=15
    -o Acquire::https::Timeout=15
  )
  wait_for_apt
  apt-get "${options[@]}" -o APT::Update::Error-Mode=any update -qq || return 1
  apt-get "${options[@]}" "${install_args[@]}" || return 1
  if [[ -n "$pin" ]]; then
    local version receipt
    version=$(dpkg-query -W -f='${Version}' nextcloud-spreed-signaling) || return 1
    if apt_archive_has_version nextcloud-spreed-signaling "$version" \
         'https://packaging[.]gitlab[.]io/nextcloud-spreed-signaling[/]?([[:space:]]|$)' "${options[@]}" &&
       ! apt_archive_has_version nextcloud-spreed-signaling "$version" \
         "$(ubuntu_apt_archive_pattern)" "${options[@]}"; then
      receipt="${PROJECT_DIR}/.service-security-morph027/$pin"
      if ! install -d -m 0700 "$receipt" ||
         ! (umask 077; printf '%s\n' "$version" > "$receipt/nextcloud-spreed-signaling"); then
        warn "Morph027 installed, but the update provenance receipt could not be saved."
      fi
    fi
  fi
)

install_hpb_package() {
  local log="$1" pin=""
  if [[ "$(dpkg-query -W -f='${Status}' nextcloud-spreed-signaling 2>/dev/null)" == "install ok installed" ]]; then
    local installed_version
    installed_version=$(dpkg-query -W -f='${Version}' nextcloud-spreed-signaling) || return 1
    printf 'Existing HPB package %s retained. Original provenance was not reverified.\n' "$installed_version" >> "$log"
    substep "HPB already installed; its original package provenance was not reverified."
    return 0
  fi
  if pin=$(morph027_pin); then
    if install_hpb_from_apt "$pin" >> "$log" 2>&1; then
      (umask 077; printf '%s\n' morph027-or-ubuntu > "${PROJECT_DIR}/.hpb-package-source")
      return 0
    fi
    warn "Pinned Morph027 setup or installation failed. Trying official Ubuntu sources only."
  else
    substep "No verified Morph027 fingerprint configured. Trying official Ubuntu sources only."
  fi
  install_hpb_from_apt >> "$log" 2>&1 || return 1
  (umask 077; printf '%s\n' ubuntu > "${PROJECT_DIR}/.hpb-package-source")
}

prewarm_optional_packages() {
  local pkgs=() p
  if ! dpkg -s nats-server >/dev/null 2>&1; then
    installer_apt_get install -y -qq nats-server || true
  fi
  installer_apt_get install -y -qq imagemagick libmagickcore-*-extra 2>/dev/null || true

  pkgs=()
  for p in ffmpeg borgbackup; do
    if ! dpkg -s "$p" >/dev/null 2>&1; then
      pkgs+=("$p")
    fi
  done
  if ((${#pkgs[@]} > 0)); then
    installer_apt_get install -y -qq "${pkgs[@]}"
  fi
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

prepare_system() {
  info "Optimizing system and installing base packages..."

  export NEEDRESTART_MODE=a
  echo 'Acquire::Retries "5";' > /etc/apt/apt.conf.d/80-retries

  cat > /etc/sysctl.d/99-nextcloud.conf <<'EOF'
fs.file-max = 2097152
fs.inotify.max_user_watches = 524288
net.core.somaxconn = 4096
vm.overcommit_memory = 1
EOF
  sysctl -p /etc/sysctl.d/99-nextcloud.conf >/dev/null 2>&1 || true

  mark_phase "base package APT lock"
  wait_for_apt
  mark_phase "base package install"
  installer_apt_get install -y -qq -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" \
    curl wget unzip bzip2 gnupg2 lsb-release ca-certificates \
    software-properties-common openssl apt-transport-https \
    sudo cron git make jq dnsutils iproute2 python3 \
    apache2 postgresql postgresql-contrib redis-server coturn \
    certbot

  allow_lite_core_extraction
  mark_phase "Ubuntu PHP package install"
  install_ubuntu_php_packages
  mark_phase "Ubuntu package origin receipts"
  seed_ubuntu_package_receipts || warn "Could not record installed Ubuntu package versions."
  ok "Base packages installed."
}

# Source: lite-src/installer/web-stack.sh
# PHP packages and Apache setup.

install_ubuntu_php_packages() {
  local package
  PHP_PACKAGES=()
  while IFS= read -r package; do
    # PHP 8.5 has built-in OPcache. Ubuntu ships a separate package for 8.3.
    [[ "$PHP_VER:$package" == 8.5:php8.5-opcache ]] && continue
    PHP_PACKAGES+=("$package")
  done < <(lite_php_package_names "$PHP_VER")
  install_php_from_signed_ubuntu_archive "${PHP_PACKAGES[@]}" ||
    die "Could not install PHP ${PHP_VER} and its modules from the signed Ubuntu archive."
}

install_php_from_signed_ubuntu_archive() (
  local work index_work package version archive candidates verified installed
  local started=$SECONDS
  export LC_ALL=C
  work=$(mktemp -d /var/lib/apt/nextcloud-lite-php.XXXXXXXX) || return 1
  trap 'rm -rf -- "$work"' EXIT
  chmod 0755 "$work" || return 1
  mkdir "$work/lists" "$work/empty" && mkdir -m 0700 "$work/cache" || return 1
  write_ubuntu_apt_sources "$work" > "$work/sources.list" || return 1
  archive=$(ubuntu_apt_archive_pattern)
  local -a index_paths=("$work") options=() requested=()
  local -A versions=()
  if lite_can_reuse_ubuntu_apt_index "$work"; then
    index_paths=("$INSTALL_APT_WORK" "$work")
  fi

  for index_work in "${index_paths[@]}"; do
    options=(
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
      wait_for_apt
      apt-get "${options[@]}" -o APT::Update::Error-Mode=any update -qq || return 1
    fi

    candidates=$(apt-cache "${options[@]}" policy "$@" | awk '
      /^[^[:space:]]+:$/ { package=$0; sub(/:$/, "", package) }
      package && $1 == "Candidate:" && NF == 2 && $2 != "(none)" {
        print package "\t" $2
      }
    ') || candidates=""
    verified=$(apt_archive_matching_versions "$archive" "$candidates" "${options[@]}") || verified=""
    versions=()
    if [[ -n "$verified" ]]; then
      while IFS=$'\t' read -r package version; do
        versions["$package"]="$version"
      done <<< "$verified"
    fi

    requested=()
    for package in "$@"; do
      [[ -n "${versions[$package]:-}" ]] || break
      requested+=("$package=${versions[$package]}")
    done
    if (( ${#requested[@]} == $# )); then break; fi
    if [[ "$index_work" == "$work" ]]; then
      warn "No verified Ubuntu candidate for $package. Check the installed PHP packages and Ubuntu archive."
      return 1
    fi
  done
  if [[ "$index_work" != "$work" ]]; then
    substep "Reusing the signed Ubuntu package index for PHP."
  fi
  record_lite_apt_timing php-candidates "$started"
  started=$SECONDS
  wait_for_apt
  record_lite_apt_timing php-lock "$started"
  started=$SECONDS
  apt-get "${options[@]}" install -y -qq --reinstall --no-remove \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "${requested[@]}" || return 1
  record_lite_apt_timing php-transaction "$started"
  started=$SECONDS
  installed=$(dpkg-query -W -f='${Package}\t${Version}\n' "$@") || return 1
  versions=()
  while IFS=$'\t' read -r package version; do
    [[ -n "$package" ]] || continue
    versions["$package"]="$version"
  done <<< "$installed"
  local selected state="$PROJECT_DIR/.service-security-ubuntu"
  for selected in "${requested[@]}"; do
    package=${selected%%=*}
    [[ "${versions[$package]:-}" == "${selected#*=}" ]] || return 1
  done
  if ! install -d -m 0700 "$state"; then
    warn "Could not save PHP package origin receipts."
    return 0
  fi
  for selected in "${requested[@]}"; do
    package=${selected%%=*}
    printf '%s\n' "${selected#*=}" | write_runtime_file "$state/$package" 0600 ||
      warn "Could not save the Ubuntu origin receipt for $package."
  done
  record_lite_apt_timing php-post-install-verification "$started"
)

setup_php() {
  info "Configuring PHP ${PHP_VER}..."
  local package
  for package in "${PHP_PACKAGES[@]}"; do
    [[ "$(dpkg-query -W -f='${Status}' "$package" 2>/dev/null)" == "install ok installed" ]] ||
      die "Missing PHP package: $package"
  done

  local fpm_ini="/etc/php/${PHP_VER}/fpm/php.ini"
  local cli_ini="/etc/php/${PHP_VER}/cli/php.ini"

  local memory_limit=512M
  if (( $(awk '/^MemTotal:/ {print $2}' /proc/meminfo) < 1536 * 1024 )); then memory_limit=256M; fi
  for ini in "$fpm_ini" "$cli_ini"; do
    [[ -f "$ini" ]] || continue
    sed -i "s/^memory_limit =.*/memory_limit = ${memory_limit}/"              "$ini"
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
opcache.jit=disable
opcache.jit_buffer_size=0
EOF
  fi

  local apcu_ini="/etc/php/${PHP_VER}/mods-available/apcu.ini"
  if [[ -f "$apcu_ini" ]] && ! grep -q "apc.enable_cli=1" "$apcu_ini"; then
    cat >> "$apcu_ini" <<'EOF'
apc.enable_cli=1
apc.shm_size=128M
EOF
  fi

  systemctl enable "php${PHP_VER}-fpm"
  systemctl restart "php${PHP_VER}-fpm"
  ok "PHP ${PHP_VER}-FPM ready."
}

# -----------------------------------------------------------------------------
# Apache
# -----------------------------------------------------------------------------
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

setup_webserver() {
  info "Configuring Apache..."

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
  write_runtime_file /etc/apache2/conf-available/nextcloud-lite-workers.conf 0644 <<'APACHE_WORKERS'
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
  a2enconf nextcloud-lite-workers >/dev/null
  systemctl enable apache2
  ok "Apache configured."
}

# Source: lite-src/installer/database.sh
# PostgreSQL identity, initialization and Redis setup.

wait_for_postgres() {
  local attempt=0
  local max_attempts=180
  substep "Waiting for PostgreSQL to be ready..."
  while ! nextcloud_without_locks runuser -u postgres -- psql -X -w -h /var/run/postgresql -p 5432 -d postgres -c "SELECT 1;" >/dev/null 2>&1; do
    attempt=$((attempt + 1))
    if (( attempt >= max_attempts )); then
      die "PostgreSQL did not become ready within ${max_attempts}s. Check: journalctl -u postgresql"
    fi
    if (( attempt % 15 == 0 )); then
      substep "Still waiting for PostgreSQL... (${attempt} attempts, ${attempt}s elapsed)"
    fi
    sleep 1
  done
  ok "PostgreSQL is ready (took ${attempt}s)."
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
    die "Lite requires its local PostgreSQL cluster on port 5432."
  wait_for_postgres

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
setup_redis() {
  info "Configuring Redis..."

  local redis_conf="/etc/redis/redis.conf"
  local redis_limit=256mb
  if (( $(awk '/^MemTotal:/ {print $2}' /proc/meminfo) < 1536 * 1024 )); then redis_limit=96mb; fi
  sed -i "s/^# maxmemory <bytes>/maxmemory ${redis_limit}/"                "$redis_conf"
  sed -i 's/^# maxmemory-policy.*/maxmemory-policy noeviction/'  "$redis_conf"
  sed -i 's|^# unixsocket .*|unixsocket /run/redis/redis.sock|'  "$redis_conf"
  sed -i 's/^# unixsocketperm.*/unixsocketperm 770/'              "$redis_conf"

  systemctl enable redis-server
  systemctl restart redis-server
  wait_until 10 service_is_active redis-server || true

  usermod -aG redis www-data 2>/dev/null || true
  chown redis:redis /run/redis/redis.sock 2>/dev/null || true
  chmod 770 /run/redis/redis.sock 2>/dev/null || true

  local socket_ok=false
  for _ in {1..5}; do
    if redis-cli -s /run/redis/redis.sock ping 2>/dev/null | grep -q PONG; then
      socket_ok=true; break
    fi
    sleep 1
  done

  if $socket_ok; then
    sed -i 's/^port 6379/port 0/' "$redis_conf"
    systemctl restart redis-server
    if ! redis-cli -s /run/redis/redis.sock ping 2>/dev/null | grep -q PONG; then
      die "Redis Unix socket failed after disabling TCP."
    fi
    REDIS_HOST="/run/redis/redis.sock"
    REDIS_PORT=0
    systemctl restart "php${PHP_VER}-fpm"
    ok "Redis on Unix socket."
  else
    die "Redis Unix socket is unavailable; refusing insecure TCP fallback."
  fi
}

# Source: lite-src/installer/media.sh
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
  if service_is_active coturn; then
    ok "Coturn active."
  else
    warn "Coturn is not active - check: journalctl -u coturn -n 20"
  fi
}

# Source: lite-src/installer/codebase.sh
# Prepare a verified release privately while system packages and services install.
LITE_CORE_WORK=""
LITE_CORE_PID=""
LITE_CORE_TIMING=""

record_lite_core_timing() {
  local phase="$1" started="$2" now="$SECONDS"
  if [[ -n "$LITE_CORE_TIMING" ]]; then
    printf '%s\t%d\t%d\n' "$phase" "$((now - started))" "$((now - SCRIPT_START_TIME))" \
      >> "$LITE_CORE_TIMING" || true
  fi
}

lite_needs_codebase() {
  [[ ! -s "$NCWWW_DIR/config/config.php" && ! -e "$NCWWW_DIR/occ" ]]
}

prepare_lite_core_archive() {
  local archive="$PROJECT_DIR/latest.tar.bz2" tree="$LITE_CORE_WORK/tree" started="$SECONDS"
  download_nextcloud_installer_archive ||
    die "Could not download and verify the SHA-256 of the Nextcloud release."
  [[ -f "$archive" && ! -L "$archive" && -s "$archive" &&
     -f "$archive.asc" && ! -L "$archive.asc" && -s "$archive.asc" ]] ||
    die "The verified Nextcloud download is incomplete."
  record_lite_core_timing download-and-sha256 "$started"

  # Base packages provide GnuPG and bzip2. Start the download before they are ready.
  started="$SECONDS"
  while [[ ! -f "$LITE_CORE_WORK/tools-ready" ]]; do
    [[ -d "$LITE_CORE_WORK" ]] || return 1
    sleep 0.25
  done
  record_lite_core_timing wait-base-tools "$started"

  started="$SECONDS"
  if ! verify_nextcloud_archive "$archive" "$archive.asc"; then
    rm -f -- "$archive" "$archive.sha256" "$archive.asc"
    die "Archive is not signed by the approved Nextcloud release key."
  fi
  record_lite_core_timing signature "$started"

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
  record_lite_core_timing extraction "$started"
}

start_lite_core_preparation() {
  local parent="${NCWWW_DIR%/*}" ownership
  local timing="$LOG_DIR/core-stage-timing.tsv"
  if printf 'phase\tduration_seconds\telapsed_seconds\n' | write_runtime_file "$timing" 0600; then
    LITE_CORE_TIMING="$timing"
  else
    warn "Could not create the Nextcloud preparation timing log."
  fi
  lite_needs_codebase || return 0

  # Apache must be able to traverse a newly created parent under a strict caller umask.
  mkdir -p -m 0755 -- "$parent" || die "Could not create the Nextcloud webroot parent."
  ownership=$(stat -Lc '%u:%a' -- "$parent") || die "Could not inspect the Nextcloud webroot parent."
  [[ "$(realpath -e -- "$parent")" == "$parent" && "$ownership" == 0:* ]] &&
    (( (8#${ownership#*:} & 8#022) == 0 )) ||
    die "Nextcloud webroot parent must be a root-owned directory without group or public write access."
  LITE_CORE_WORK=$(mktemp -d "$parent/.nextcloud-install.XXXXXXXX") ||
    die "Could not create the private Nextcloud preparation directory."
  substep "Preparing the signed Nextcloud archive in the background..."
  prepare_lite_core_archive >> "$LOG_DIR/download.log" 2>&1 &
  LITE_CORE_PID=$!
}

allow_lite_core_extraction() {
  if [[ -n "$LITE_CORE_WORK" ]]; then touch "$LITE_CORE_WORK/tools-ready"; fi
}

clean_lite_core_preparation() {
  if [[ -n "$LITE_CORE_PID" ]]; then
    local running
    running=$(jobs -pr)
    if [[ $'\n'"$running"$'\n' == *$'\n'"$LITE_CORE_PID"$'\n'* ]]; then
      kill "$LITE_CORE_PID" 2>/dev/null || true
    fi
    wait "$LITE_CORE_PID" 2>/dev/null || true
    LITE_CORE_PID=""
  fi
  if [[ -n "$LITE_CORE_WORK" ]]; then
    rm -rf -- "$LITE_CORE_WORK"
    LITE_CORE_WORK=""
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

  if lite_needs_codebase; then
    [[ -n "$LITE_CORE_PID" ]] || die "Nextcloud archive preparation was not started."
    started="$SECONDS"
    wait_or_die LITE_CORE_PID "Nextcloud archive preparation" download.log
    record_lite_core_timing wait-prepared-core "$started"
    local tree="$LITE_CORE_WORK/tree"
    started="$SECONDS"
    php_branch_matches_archive "$tree" || return 1
    record_lite_core_timing php-compatibility "$started"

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
  CODE_PERMISSIONS_OPEN=true
  set_webroot_permissions unlock
  clean_lite_core_preparation
}

# Source: lite-src/installer/tls.sh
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
# Cron may omit the system administration commands used by the watcher.
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
source /opt/nextcloud/lib/runtime.sh
lite_load_environment /opt/nextcloud/.env
ACME_ROOT="/var/lib/nextcloud-acme"
NCWWW_DIR="${NCWWW_DIR:-/var/www/nextcloud}"
source /opt/nextcloud/lib/tls.sh
source /opt/nextcloud/lib/talk.sh
PROJECT_DIR=/opt/nextcloud
exec 9<>/run/lock/nextcloud-maintenance/service.lock
flock -n 9 || exit 0
LOG_FILE="/var/log/nextcloud/ssl.log"
occ() { nextcloud_without_locks setpriv --reuid=www-data --regid=www-data --init-groups "/usr/bin/php${PHP_VER}" "${NCWWW_DIR}/occ" "$@"; }

if grep -q 'fallback\.crt' "$SSL_VHOST_CONF" 2>/dev/null; then
  echo "[$(lite_timestamp)] Self-signed active. Trying LE for ${NC_DOMAIN}..." >> "$LOG_FILE"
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
      lite_log "$LOG_FILE" "Activated a trusted certificate."
    elif [[ $? == 1 ]]; then
      echo "[$(lite_timestamp)] Candidate certificate failed validation; previous vhost restored." >> "$LOG_FILE"
    else
      echo "[$(lite_timestamp)] Could not safely activate the certificate." >> "$LOG_FILE"
      exit 1
    fi
  fi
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
    echo "[$(lite_timestamp)] Restored missing HSTS on the trusted vhost." >> "$LOG_FILE"
  fi
fi

if ! served_cert_is_trusted "$NC_DOMAIN"; then
  exit 0
fi

lite_sync_talk_hpb >> "$LOG_FILE" 2>&1 ||
  lite_log "$LOG_FILE" "Talk HPB reconciliation failed; will retry."

# Check the PHP callback before registering an unavailable push backend.
if ! occ notify_push:self-test >> "$LOG_FILE" 2>&1; then
  if ! {
    lite_notify_push_web_ready "$NC_DOMAIN" &&
    occ notify_push:setup "https://${NC_DOMAIN}/push" &&
    systemctl restart notify_push &&
    sleep 2 &&
    occ notify_push:self-test
  } >> "$LOG_FILE" 2>&1; then
    lite_log "$LOG_FILE" "Notify Push setup or self-test failed; will retry."
    exit 0
  fi
fi
if grep -qx 'PUSH_OK=false' /opt/nextcloud/.env; then
  sed -i 's/^PUSH_OK=false$/PUSH_OK=true/' /opt/nextcloud/.env
  lite_log "$LOG_FILE" "Notify Push setup verified."
fi
EOF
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
      -addext "subjectAltName=DNS:${NC_DOMAIN}" 2>/dev/null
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

  mkdir -p /etc/letsencrypt/renewal-hooks/deploy
  write_runtime_file /etc/letsencrypt/renewal-hooks/deploy/reload-nextcloud.sh 0755 <<'EOF'
#!/bin/bash
set -euo pipefail
source /opt/nextcloud/lib/runtime.sh
source /opt/nextcloud/lib/tls.sh
mkdir -p /var/log/nextcloud
LOG_FILE=/var/log/nextcloud/ssl.log
hook_log() { echo "[$(lite_timestamp)] deploy-hook: $1" >> "$LOG_FILE"; }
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
    printf '%s\n' "${SSL_STATUS}" > "${PROJECT_DIR}/.ssl_status"
  ) >> "${LOG_DIR}/certbot.log" 2>&1 &
  LE_PID=$!

  install_ssl_watcher

  cat > /etc/cron.d/certbot-nextcloud <<EOF
# The watcher locks itself. Use minutes away from the main Nextcloud jobs.
2-59/15 * * * * root ${PROJECT_DIR}/ssl-auto-upgrade.sh
EOF
  chmod 644 /etc/cron.d/certbot-nextcloud
  systemctl enable --now certbot.timer 2>/dev/null || true
  if systemctl is-active --quiet certbot.timer; then
    ok "SSL watcher scheduled."
  else
    warn "certbot.timer is inactive; automatic renewal is unavailable."
    warn "Fix it with: systemctl enable --now certbot.timer"
  fi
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

# Source: lite-src/installer/application.sh
# Nextcloud bootstrap, instance settings and feature installation.

configure_apps_read_only() {
  lite_set_apps_writable false "$NCWWW_DIR" \
    nextcloud_without_locks runuser -u www-data -- "/usr/bin/php${PHP_VER}" "$NCWWW_DIR/occ" \
    >> "$LOG_DIR/app-install.log" 2>&1 ||
    die "Could not mark the Lite apps directory read-only. See $LOG_DIR/app-install.log."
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
    --default-value=__lite_unset__ 2>> "$log") || return 1
  proxies=$(jq -ce '
    if . == "__lite_unset__" then {}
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

install_nextcloud_instance() {
  info "Bootstrapping Nextcloud..."
  local legacy_proxy_ip
  legacy_proxy_ip=$(read_legacy_trusted_proxy_ip)

  NC_ADMIN_USER="${CLI_ADMIN_USER:-${NC_ADMIN_USER:-ncadmin-$(openssl rand -hex 4)}}"
  NC_ADMIN_PASS="${CLI_ADMIN_PASS:-${NC_ADMIN_PASS:-$(openssl rand -base64 48 | tr -dc 'a-zA-Z0-9' | cut -c1-24)}}"
  BORG_PASSPHRASE="${BORG_PASSPHRASE:-$(openssl rand -hex 24)}"

  (
    umask 077
    local temporary_env
    temporary_env=$(mktemp "$PROJECT_DIR/.env.XXXXXXXX")
    trap 'rm -f -- "$temporary_env"' EXIT
    cat > "$temporary_env" <<EOF
# Nextcloud Environment Secrets -- chmod 600
NC_DOMAIN=${NC_DOMAIN}
NCWWW_DIR=${NCWWW_DIR}
NCDATA_DIR=${NCDATA_DIR}
SERVER_IP=${SERVER_IP}
NC_LEGACY_TRUSTED_PROXY_IP=${legacy_proxy_ip}
NC_ADMIN_USER=$(printf '%q' "${NC_ADMIN_USER}")
NC_ADMIN_PASS=$(printf '%q' "${NC_ADMIN_PASS}")
NC_ADMIN_EMAIL=$(printf '%q' "${NC_ADMIN_EMAIL}")
PHP_VER=${PHP_VER}
NC_DB=${NC_DB}
NC_DB_USER=${NC_DB_USER}
NC_DB_PASS=${NC_DB_PASS}
TURN_SECRET=${TURN_SECRET}
REDIS_HOST=${REDIS_HOST}
REDIS_PORT=${REDIS_PORT}
DETECTED_TZ=${DETECTED_TZ}
BORG_PASSPHRASE=${BORG_PASSPHRASE}
EOF
    mv -T -- "$temporary_env" "$PROJECT_DIR/.env"
  )

  OCC="nextcloud_without_locks setpriv --reuid=www-data --regid=www-data --init-groups /usr/bin/php${PHP_VER} ${NCWWW_DIR}/occ"

  mark_phase "NC: database install"
  if $OCC status 2>/dev/null | grep -q "installed: true"; then
    substep "Existing instance; running migrations..."
    if ! $OCC upgrade --no-interaction >> "${LOG_DIR}/installer.log" 2>&1; then
      $OCC maintenance:mode --off 2>/dev/null || true
      die "occ upgrade failed - see ${LOG_DIR}/installer.log"
    fi
    $OCC maintenance:mode --off 2>/dev/null || true
  else
    if [[ -f "${BOOTSTRAP_GATE}" ]]; then
      (umask 077; printf '%s\n' "${NC_ADMIN_USER}" > "${BOOTSTRAP_ADMIN}")
    fi
    substep "Running unattended install..."
    if ! lite_occ_private maintenance:install \
      --database      "pgsql" \
      --database-host "127.0.0.1" \
      --database-name "${NC_DB}" \
      --database-user "${NC_DB_USER}" \
      --database-pass "${NC_DB_PASS}" \
      --admin-user    "${NC_ADMIN_USER}" \
      --admin-pass    "${NC_ADMIN_PASS}" \
      --data-dir      "${NCDATA_DIR}" 2>&1; then
      $OCC maintenance:mode --off 2>/dev/null || true
      die "Nextcloud maintenance:install failed."
    fi
    ok "Nextcloud core installed."
  fi
  $OCC maintenance:mode --off 2>/dev/null || true

  mark_phase "NC: configs"
  substep "Applying configs..."
  $OCC config:system:set trusted_domains 0 --value="${NC_DOMAIN}"  2>/dev/null || true
  $OCC config:system:set trusted_domains 1 --value="127.0.0.1"    2>/dev/null || true
  $OCC config:system:set trusted_domains 2 --value="${SERVER_IP}" 2>/dev/null || true
  $OCC config:system:set overwrite.cli.url  --value="https://${NC_DOMAIN}" 2>/dev/null || true
  $OCC config:system:set overwriteprotocol  --value="https"                2>/dev/null || true
  $OCC config:system:set overwritehost      --value="${NC_DOMAIN}"         2>/dev/null || true
  configure_trusted_proxies "$legacy_proxy_ip" || die "Could not configure trusted proxies. See ${LOG_DIR}/installer.log."
  set_env_kv NC_LEGACY_TRUSTED_PROXY_IP ""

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

  lite_occ_private config:app:set spreed turn_servers --type=array \
    --value "[{\"schemes\":\"turn\",\"server\":\"${NC_DOMAIN}:3478\",\"secret\":\"${TURN_SECRET}\",\"protocols\":\"udp,tcp\"},{\"schemes\":\"turns\",\"server\":\"${NC_DOMAIN}:5349\",\"secret\":\"${TURN_SECRET}\",\"protocols\":\"tcp\"}]" >/dev/null 2>&1 || true

  $OCC config:app:set spreed signaling_dev --value=0 2>/dev/null || true

  mark_phase "NC: apps + repair"
  substep "Installing apps..."
  local apps=(spreed calendar contacts mail deck notify_push twofactor_totp)
  for app in "${apps[@]}"; do
    nextcloud_run_app_sources install "$app" >> "${LOG_DIR}/app-install.log" 2>&1 \
      || $OCC app:enable "$app" >> "${LOG_DIR}/app-install.log" 2>&1 \
      || warn "App install/enable failed: ${app} (see ${LOG_DIR}/app-install.log)"
  done

  lite_configure_talk_stun fresh >> "${LOG_DIR}/app-install.log" 2>&1 ||
    warn "Talk STUN could not be configured. See ${LOG_DIR}/app-install.log."

  $OCC app:enable files_external                   >> "${LOG_DIR}/app-install.log" 2>&1 || true
  $OCC app:enable twofactor_nextcloud_notification >> "${LOG_DIR}/app-install.log" 2>&1 || true
  $OCC app:disable firstrunwizard                  >> "${LOG_DIR}/app-install.log" 2>&1 || true

  $OCC db:add-missing-indices       >> "${LOG_DIR}/app-install.log" 2>&1 || true
  $OCC db:add-missing-columns       >> "${LOG_DIR}/app-install.log" 2>&1 || true
  $OCC db:add-missing-primary-keys  >> "${LOG_DIR}/app-install.log" 2>&1 || true
  $OCC maintenance:repair --include-expensive >> "${LOG_DIR}/app-install.log" 2>&1 || true
  $OCC maintenance:update:htaccess  >> "${LOG_DIR}/app-install.log" 2>&1 || true

  if [[ -f "${BOOTSTRAP_GATE}" ]]; then
    $OCC status --output=json | jq -e '.installed == true and .maintenance == false and .needsDbUpgrade == false' >/dev/null \
      || die "Nextcloud installation is incomplete; public access remains blocked."
    if [[ -f "${BOOTSTRAP_ADMIN}" ]]; then
      local expected_admin
      expected_admin=$(cat -- "${BOOTSTRAP_ADMIN}")
      $OCC user:info --output=json -- "$expected_admin" \
        | jq -e '(.groups // []) | index("admin") != null' >/dev/null \
        || die "The requested administrator was not verified; public access remains blocked."
    fi
  fi
  ok "Nextcloud ready."
}

# Source: lite-src/installer/collaboration.sh
# Client push and Talk signaling integration.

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
    wait_until 10 port_is_listening 7867 || true

    local -a occ=(nextcloud_without_locks setpriv --reuid=www-data --regid=www-data --init-groups "/usr/bin/php${PHP_VER}" "${NCWWW_DIR}/occ")
    local attempt
    for attempt in 1 2; do
      if {
        lite_notify_push_web_ready "$NC_DOMAIN" &&
        "${occ[@]}" notify_push:setup "https://${NC_DOMAIN}/push" &&
        systemctl restart notify_push &&
        wait_until 10 port_is_listening 7867 &&
        "${occ[@]}" notify_push:self-test
      } >> "${LOG_DIR}/notify_push.log" 2>&1; then
        set_env_kv PUSH_OK true
        ok "notify_push self-test passed."
        return 0
      fi
      if (( attempt == 1 )); then sleep 3; fi
    done
    warn "Notify Push setup will be retried by scheduled maintenance. See notify_push.log."
  fi
}

# -----------------------------------------------------------------------------
# Talk HPB signaling
# -----------------------------------------------------------------------------
configure_talk_signaling() {
  info "Configuring Talk HPB (Signaling)..."

  SIGNALING_SECRET="${SIGNALING_SECRET:-$(existing_install_value SIGNALING_SECRET)}"
  SIGNALING_SECRET="${SIGNALING_SECRET:-$(openssl rand -hex 32)}"
  set_env_kv SIGNALING_SECRET "${SIGNALING_SECRET}"

  local hashkey blockkey internal_secret
  hashkey="$(openssl rand -hex 32)"
  blockkey="$(openssl rand -hex 16)"
  internal_secret="$(openssl rand -hex 32)"

  local hpblog="${LOG_DIR}/hpb.log"
  if ! dpkg -s nats-server >/dev/null 2>&1; then
    installer_apt_get install -y -qq nats-server >> "$hpblog" 2>&1 || true
  fi
  if ! systemctl enable --now nats-server >> "$hpblog" 2>&1 ||
     ! wait_until 8 nats_is_local; then
    systemctl stop nats-server || die "Could not stop an unverified NATS service."
    warn "NATS did not start on localhost only; signaling will use its internal message bus."
  fi

  if ! install_hpb_package "$hpblog"; then
    warn "Signaling package not installable. Talk will run without HPB (see ${hpblog})."
    set_env_kv HPB_OK false
    return 0
  fi

  local sig_ver
  sig_ver="$(dpkg-query -W -f='${Version}' nextcloud-spreed-signaling 2>/dev/null || echo "0")"
  if dpkg --compare-versions "${sig_ver}" lt 2.1.1; then
    substep "HPB ${sig_ver} is older than recommended. Registration requires protocol compatibility."
  else
    substep "HPB version: ${sig_ver}"
  fi

  if ! getent group signaling >/dev/null 2>&1; then
    groupadd --system signaling 2>/dev/null || true
  fi
  if ! id -u signaling >/dev/null 2>&1; then
    useradd --system --gid signaling --home-dir /var/lib/nextcloud-spreed-signaling \
      --shell /usr/sbin/nologin signaling 2>/dev/null \
      || useradd --system --home-dir /var/lib/nextcloud-spreed-signaling \
           --shell /usr/sbin/nologin signaling 2>/dev/null \
      || true
  fi

  local svc_unit=""
  for candidate in signaling nextcloud-spreed-signaling; do
    if [[ -f "/lib/systemd/system/${candidate}.service" ]] \
       || [[ -f "/usr/lib/systemd/system/${candidate}.service" ]] \
       || [[ -f "/etc/systemd/system/${candidate}.service" ]]; then
      svc_unit="$candidate"
      break
    fi
  done

  if [[ -z "$svc_unit" ]]; then
    warn "Signaling unit not found. Skipping HPB registration."
    set_env_kv HPB_OK false
    return 0
  fi
  substep "Detected unit: ${svc_unit}.service"

  local svc_user svc_cfg
  svc_user="$(systemctl show -p User --value "$svc_unit" 2>/dev/null | tr -d '[:space:]' || true)"
  svc_cfg="$(systemctl show -p ExecStart --value "$svc_unit" 2>/dev/null \
             | sed -nE 's/.*--config[= ]+([^ ;]+).*/\1/p' | head -n1)"
  if [[ -n "$svc_user" ]]; then
    if ! getent group "$svc_user" >/dev/null 2>&1; then
      groupadd --system "$svc_user" 2>/dev/null || true
    fi
    if ! id -u "$svc_user" >/dev/null 2>&1; then
      useradd --system --gid "$svc_user" --home-dir /var/lib/nextcloud-spreed-signaling \
        --shell /usr/sbin/nologin "$svc_user" 2>/dev/null || true
    fi
    substep "Unit runs as ${svc_user}; config: ${svc_cfg:-${SIGNALING_CONF}}"
  fi

  mkdir -p /var/lib/nextcloud-spreed-signaling /var/log/nextcloud-spreed-signaling
  if [[ -n "$svc_user" ]]; then
    chown -R "${svc_user}:${svc_user}" /var/lib/nextcloud-spreed-signaling \
      /var/log/nextcloud-spreed-signaling 2>/dev/null || true
  else
    chown -R signaling:signaling /var/lib/nextcloud-spreed-signaling \
      /var/log/nextcloud-spreed-signaling 2>/dev/null || true
  fi

  mkdir -p /etc/nextcloud-spreed-signaling /etc/signaling

  local nats_url="nats://loopback" nats_token
  if service_is_active nats-server && nats_is_local; then
    nats_token=$(</etc/nextcloud-nats/token)
    nats_url="nats://${nats_token}@127.0.0.1:4222"
  fi

  local signaling_body mcu_url="${NC_TALK_MCU_URL:-}"
  if [[ -n "$mcu_url" && ! "$mcu_url" =~ ^wss?://[^[:space:]]+$ ]]; then
    warn "Invalid NC_TALK_MCU_URL; signaling media configuration was skipped."
    set_env_kv HPB_OK false
    return 0
  fi
  signaling_body="$(cat <<EOF
[http]
listen = 127.0.0.1:8081

[nats]
url = ${nats_url}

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
EOF
)"
  if [[ -n "$mcu_url" ]]; then
    printf -v signaling_body '%s\n\n[mcu]\ntype = janus\nurl = %s' "$signaling_body" "$mcu_url"
  fi
  local cfg_paths=("${SIGNALING_CONF}" "/etc/signaling/server.conf")
  if [[ -n "${svc_cfg}" && "${svc_cfg}" != "${SIGNALING_CONF}" \
     && "${svc_cfg}" != "/etc/signaling/server.conf" ]]; then
    cfg_paths+=("${svc_cfg}")
  fi
  local cfg_path
  for cfg_path in "${cfg_paths[@]}"; do
    mkdir -p "$(dirname "${cfg_path}")" 2>/dev/null || true
    local temporary_config
    temporary_config=$(mktemp /etc/nextcloud-signaling.XXXXXXXX)
    printf '%s\n' "${signaling_body}" > "$temporary_config"
    chown "root:${svc_user:-root}" "$temporary_config"
    chmod 0640 "$temporary_config"
    mv -T -- "$temporary_config" "$cfg_path"
  done

  systemctl stop nextcloud-spreed-signaling 2>/dev/null || true
  systemctl stop signaling 2>/dev/null || true
  if port_is_listening 8081; then
    warn "Port 8081 is occupied. Talk signaling was skipped."
    set_env_kv HPB_OK false
    return 0
  fi

  systemctl daemon-reload 2>/dev/null || true
  systemctl reset-failed "${svc_unit}" 2>/dev/null || true
  systemctl enable "$svc_unit" 2>/dev/null || true
  local restart_ts
  restart_ts="$(date '+%Y-%m-%d %H:%M:%S')"
  if ! systemctl restart "$svc_unit" >> "$hpblog" 2>&1; then
    warn "systemctl restart ${svc_unit} reported an error (see ${hpblog})."
  fi
  wait_until 10 service_is_active "$svc_unit" || true
  wait_until 10 port_is_listening 8081 || true

  if ! systemctl is-active --quiet "$svc_unit"; then
    journalctl -u "$svc_unit" -n 40 --no-pager >> "$hpblog" 2>&1 || true
    warn "Signaling failed to start - last journal lines:"
    journalctl -u "$svc_unit" -n 15 --no-pager 2>/dev/null \
      | tail -n 15 | sed 's/^/      /' >&2 || true
    warn "Talk will run without HPB (full log: ${hpblog})."
    set_env_kv HPB_OK false
    return 0
  fi

  if ! ss -tlnp 2>/dev/null | grep -q ':8081'; then
    warn "Signaling running but not listening on 8081."
    set_env_kv HPB_OK false
    return 0
  fi

  wait_until 5 journal_has_line "$svc_unit" "$restart_ts" "Backend nextcloud added" || true
  local hpb_logs
  hpb_logs=$(journalctl -u "$svc_unit" --since "$restart_ts" --no-pager 2>/dev/null || true)

  if echo "$hpb_logs" | grep -q "Backend nextcloud added"; then
    ok "Signaling backend loaded."
  else
    if echo "$hpb_logs" | grep -q "No backends configured"; then
      warn "Signaling reports 'No backends configured'. Check ${SIGNALING_CONF}."
      set_env_kv HPB_OK false
      return 0
    fi
    warn "Signaling did not log 'Backend nextcloud added' yet. Proceeding anyway."
  fi

  lite_sync_talk_hpb || warn "Talk HPB reconciliation failed. See ${hpblog}."
  if [[ "$(existing_install_value HPB_OK)" == true ]]; then
    ok "Talk HPB registered with verified TLS."
  else
    info "Talk uses internal signaling until a compatible HPB is available."
  fi
}

# Source: lite-src/installer/uninstall.sh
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
  lite_record_value "$key" "$record"
}

confirm_uninstall() {
  local prompt="$1" expected="$2" answer
  if $ASSUME_YES; then return 0; fi
  [[ -t 0 ]] || die "Unattended removal requires --uninstall --yes."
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
  # A file is removable only if every active line is a known Nextcloud job.
  for name in nextcloud nextcloud-calendar nextcloud-autoupdate nextcloud-update-recovery nextcloud-backup certbot-nextcloud nextcloud-service-security nextcloud-pg-prepatch-retention; do
    file="/etc/cron.d/$name"
    [[ -e "$file" || -L "$file" ]] || continue
    case "$name" in
      nextcloud) pattern='^\*/5 \* \* \* \* (root /usr/bin/flock --close -w 30 -s /run/lock/nextcloud-maintenance/service[.]lock /usr/sbin/runuser -u www-data -- |www-data )(flock (-n|-w 30) -s /run/lock/nextcloud-maintenance/service\.lock )?(php|/usr/bin/php[0-9]+\.[0-9]+) -f /var/www/nextcloud/cron\.php > /dev/null 2>&1$' ;;
      nextcloud-calendar) pattern='^\*/5 \* \* \* \* (root /usr/bin/flock --close -w 30 -s /run/lock/nextcloud-maintenance/service[.]lock /usr/sbin/runuser -u www-data -- |www-data )(flock (-n|-w 30) -s /run/lock/nextcloud-maintenance/service\.lock )?(php|/usr/bin/php[0-9]+\.[0-9]+) -f /var/www/nextcloud/occ dav:send-event-reminders > /dev/null 2>&1$' ;;
      nextcloud-update-recovery) pattern='^\* \* \* \* \* root /opt/nextcloud/auto-update[.]sh --recover$' ;;
      nextcloud-autoupdate) pattern='(^0 3 \* \* \* root (flock -n /run/lock/(nextcloud-maintenance/service\.lock|nc-autoupdate\.lock) )?/opt/nextcloud/auto-update\.sh( >> /dev/null 2>&1)?$|^\*/15 \* \* \* \* root /opt/nextcloud/run-daily\.sh update$)' ;;
      nextcloud-backup) pattern='(^0 2 \* \* \* root /opt/nextcloud/backup\.sh >> /var/log/nextcloud/backup\.log 2>&1$|^\*/15 \* \* \* \* root /opt/nextcloud/run-daily\.sh backup$)' ;;
      nextcloud-pg-prepatch-retention) pattern='(^15 5 \* \* \* root /opt/nextcloud/service-security-update\.sh --prune-prepatch >> /var/log/nextcloud/service-security-update\.log 2>&1$|^\*/15 \* \* \* \* root /opt/nextcloud/run-daily\.sh prune$)' ;;
      nextcloud-service-security) pattern='(^30 4 \* \* \* root /opt/nextcloud/service-security-update\.sh >> /var/log/nextcloud/service-security-update\.log 2>&1$|^\*/15 \* \* \* \* root /opt/nextcloud/run-daily\.sh patches$)' ;;
      certbot-nextcloud) pattern='^(\*/15|2-59/15) \* \* \* \* root (flock -n /run/lock/(nextcloud-maintenance/service\.lock|nc-ssl-watcher\.lock) )?/opt/nextcloud/ssl-auto-upgrade\.sh$' ;;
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

remove_nextcloud_push() {
  local domain="$1" unit="/etc/systemd/system/notify_push.service" dropins fragment
  [[ -e "$unit" || -L "$unit" ]] || return 0
  dropins=$(systemctl show --property=DropInPaths --value notify_push.service) ||
    die "Could not determine notify_push overrides."
  fragment=$(systemctl show --property=FragmentPath --value notify_push.service) ||
    die "Could not determine the active notify_push unit file."
  if [[ -f "$unit" && ! -L "$unit" && -z "$dropins" && ( -z "$fragment" || "$fragment" == "$unit" ) ]] &&
     { cmp -s -- "$unit" <(render_notify_push_unit "$domain" "$NCWWW_DIR/apps/notify_push/bin/x86_64/notify_push") ||
       cmp -s -- "$unit" <(render_notify_push_unit "$domain" "$NCWWW_DIR/apps/notify_push/bin/aarch64/notify_push"); }; then
    systemctl stop notify_push.service
    systemctl disable notify_push.service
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
    tolower($1) ~ /^(proxypass|proxypassreverse)$/ && $2 !~ /^\/(push(\/|$)|standalone-signaling(\/|$))/ { custom=1 }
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

run_uninstaller() {
  local domain db db_user owner path job
  local -a psql=(nextcloud_without_locks runuser -u postgres -- env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin
    psql -X -w -h /var/run/postgresql -p 5432 -d postgres -v ON_ERROR_STOP=1)

  [[ "$(realpath -m -- "$PROJECT_DIR")" == "$PROJECT_DIR" &&
     -f "${PROJECT_DIR}/.env" && ! -L "${PROJECT_DIR}/.env" &&
     "$(stat -c '%u:%a' -- "${PROJECT_DIR}/.env")" == 0:600 ]] ||
    die "Cannot identify a Lite installation from its protected .env file."
  case "$(stat -c '%u:%a' -- "$PROJECT_DIR")" in
    0:700|0:750|0:755) ;;
    *) die "The installation record directory is not protected." ;;
  esac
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
  info "  Preserve shared services, packages, certificates, database roles and firewall rules."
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
    local sessions
    sessions=$("${psql[@]}" -Atqc "SELECT count(*) FROM pg_stat_activity WHERE datname = '${db}'")
    [[ "$sessions" == 0 ]] || die "Database has active connections. Close connections to this Nextcloud database and retry. Shared services were left running."

    "${psql[@]}" --set="target_db=${db}" <<'SQL' ||
DROP DATABASE :"target_db";
SQL
      die "Database removal failed. Code, data and local backups were retained. Resolve the error and retry."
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
    for job in backup update patches prune; do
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
  (umask 077; touch "$PROJECT_DIR/.lite-uninstalled")
  info "Shared services and packages, firewall, certificates, and system accounts were left available."
  ok "Nextcloud instance removed."
}

# Source: lite-src/installer/runtime-files.sh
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
  [[ ! -L "$library_dir" ]] || die "The Lite library directory must not be a symlink."
  if [[ ! -e "$library_dir" ]]; then mkdir -m 0700 -- "$library_dir"; fi
  [[ -d "$library_dir" && "$(stat -c '%u:%a' -- "$library_dir")" == 0:700 ]] ||
    die "The Lite library directory must be private and root-owned."

  declare -f nextcloud_without_locks is_valid_ipv4 nextcloud_public_ipv4 nextcloud_local_public_ipv4 nextcloud_geo_record nextcloud_detect_network \
    protected_install_record lite_record_value lite_load_environment lite_timestamp lite_log \
    lite_read_http_status lite_status_is_ready lite_verify_data_target lite_borg_encryption_is_supported \
    lite_pause_services lite_resume_services lite_set_apps_writable lite_occ_private |
    write_runtime_file "$library_dir/runtime.sh" 0600
  declare -f ubuntu_apt_archive_pattern write_ubuntu_apt_sources morph027_pin export_pinned_key write_morph027_apt_source apt_archive_matching_versions apt_archive_has_version lite_php_package_names |
    write_runtime_file "$library_dir/apt-sources.sh" 0600
  declare -f fetch_nextcloud_file nextcloud_matches_sha256 nextcloud_mirror_release_url \
    nextcloud_mirror_range download_nextcloud_mirror_archive |
    write_runtime_file "$library_dir/release-download.sh" 0600
  {
    printf '%s=%q\n' HSTS_DIRECTIVE "$HSTS_DIRECTIVE" SSL_VHOST_CONF "$SSL_VHOST_CONF"
    declare -f enable_hsts served_cert_is_trusted lite_notify_push_web_ready copy_coturn_certificate configure_coturn_certificate \
      issue_webroot_certificate activate_vhost_certificate
  } | write_runtime_file "$library_dir/tls.sh" 0600
  declare -f write_runtime_file set_env_kv lite_configure_talk_stun lite_hpb_is_compatible lite_sync_talk_hpb |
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
    declare -p PROJECT_DIR NCWWW_DIR NCDATA_DIR BACKUP_DIR MAINTENANCE_LOCK C_BLUE C_RESET C_CYAN C_GREEN C_YELLOW C_RED
    declare -f nextcloud_unattended_policy nextcloud_unattended_policy_path remove_nextcloud_unattended_policy
    declare -f nextcloud_without_locks info ok warn err die acquire_maintenance_lock service_is_active is_valid_domain lite_record_value existing_install_value \
      confirm_uninstall check_removal_path remove_nextcloud_jobs render_notify_push_unit \
      remove_nextcloud_push is_nextcloud_vhost remove_nextcloud_sites run_uninstaller
    cat <<'LITE_UNINSTALL_ENTRY'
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
LITE_UNINSTALL_ENTRY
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

# Source: lite-src/installer/maintenance.sh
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
  write_runtime_file "${PROJECT_DIR}/service-security-update.sh" 0750 <<'LITE_PATCH_TOOL'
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
patch_log() { printf '[%s] %s\n' "$(lite_timestamp)" "$*"; }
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
  local held hpb_unit=nextcloud-spreed-signaling.service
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
    if systemctl is-active --quiet signaling.service; then hpb_unit=signaling.service; fi
    update_hpb_packages "$hpb_unit" || failures=1
    local PATCH_PHP_VERSION=""
    if protected_install_record "$PROJECT/.env"; then
      PATCH_PHP_VERSION=$(lite_record_value PHP_VER "$PROJECT/.env") || PATCH_PHP_VERSION=""
    fi
    [[ "$PATCH_PHP_VERSION" =~ ^[0-9]+[.][0-9]+$ ]] || PATCH_PHP_VERSION=""
    ! $PATCH_RUN_FAILED && run_general_ubuntu_updates "$WORK" "$cache/lists" "$series" \
      '^nextcloud-spreed-signaling($|-)' || failures=1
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

update_hpb_packages() {
  local unit="$1" package=nextcloud-spreed-signaling version source="" pin temp_dir
  local -a ubuntu_packages=("$package" nextcloud-spreed-signaling-common)
  if $PATCH_RUN_FAILED || ! systemctl is-active --quiet "$unit"; then
    update_family "$unit" "${ubuntu_packages[@]}"
    return
  fi
  version=$(installed_version "$package") || return 0
  [[ -n "$version" ]] || return 0

  if [[ -f "$PROJECT/.hpb-package-source" ]]; then
    source=$(<"$PROJECT/.hpb-package-source")
  fi
  if [[ "$source" == ubuntu ]]; then
    update_family "$unit" "${ubuntu_packages[@]}"
    return
  fi
  if ! pin=$(morph027_pin); then
    if [[ "$source" == morph027-or-ubuntu || -e /etc/nextcloud-hpb/morph027.fingerprint ]]; then
      patch_log "Skipped HPB: the optional source needs a protected, verified Morph027 fingerprint."
      return 1
    fi
    update_family "$unit" "${ubuntu_packages[@]}"
    return
  fi

  temp_dir="$WORK/morph027"
  mkdir -m 0755 -- "$temp_dir" "$temp_dir/lists" || return 1
  write_morph027_apt_source "$temp_dir" "$pin" > "$temp_dir/sources.list" ||
    { patch_log "Skipped HPB: could not validate the Morph027 signing key."; return 1; }
  : > "$temp_dir/preferences" || return 1
  local -a morph_options=("${apt_options[@]}"
    -o "Dir::Etc::sourcelist=$temp_dir/sources.list"
    -o "Dir::Etc::preferences=$temp_dir/preferences"
    -o "Dir::State::lists=$temp_dir/lists")
  if ! apt-get "${morph_options[@]}" -o Acquire::Retries=2 -o APT::Update::Error-Mode=any update -qq; then
    patch_log "Skipped HPB: authenticated Morph027 metadata could not be refreshed."
    return 1
  fi

  local morph_state="$PROJECT/.service-security-morph027/$pin" in_morph=false in_ubuntu=false
  if [[ -f "$morph_state/$package" && "$(<"$morph_state/$package")" == "$version" ]]; then
    in_morph=true
  else
    if apt_archive_has_version "$package" "$version" \
         'https://packaging[.]gitlab[.]io/nextcloud-spreed-signaling[/]?([[:space:]]|$)' "${morph_options[@]}"; then
      in_morph=true
    fi
    if ubuntu_version_known "$package" "$version"; then in_ubuntu=true; fi
  fi

  case "$in_ubuntu:$in_morph" in
    true:true) patch_log "Skipped HPB: the installed version is published by both sources and its origin is ambiguous."; return 1 ;;
    true:false) update_family "$unit" "${ubuntu_packages[@]}"; return ;;
    false:false) patch_log "Skipped HPB: the currently installed package could not be tied to an approved source."; return 1 ;;
  esac

  # Limit the shared updater to this repository, this installed package, and
  # a version receipt bound to the approved key. No distro/third-party switch.
  local STATE="$morph_state"
  local PATCH_ORIGIN_PIN='origin "packaging.gitlab.io"'
  local PATCH_ORIGIN_LABEL="signed Morph027"
  local MORPH_APPROVED_CURRENT="$version" PATCH_PREFERENCES="$temp_dir/preferences"
  local -a security_options=("${morph_options[@]}")
  install -d -m 0700 "$STATE" || return 1
  update_family "$unit" "$package"
}

package_version_known() {
  local pkg="$1" version="$2"
  if [[ -n "${MORPH_APPROVED_CURRENT:-}" ]]; then
    [[ "$pkg" == nextcloud-spreed-signaling && "$version" == "$MORPH_APPROVED_CURRENT" ]]
  else
    ubuntu_version_known "$pkg" "$version"
  fi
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
  PG_BORG_PASS=$(lite_record_value BORG_PASSPHRASE "$PROJECT/.env") || return 1
  [[ -n "$PG_BORG_PASS" ]]
}

pg_borg() {
  BORG_PASSPHRASE="$PG_BORG_PASS" borg "$@"
}

prepatch_repo_encrypted() {
  local mode
  mode=$(pg_borg info --json "$PG_BACKUP_REPO" | jq -er '.encryption.mode') || return 1
  if ! lite_borg_encryption_is_supported "$mode"; then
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
  php_branch=$(lite_record_value PHP_VER "$PROJECT/.env") || return 1
  [[ "$php_branch" =~ ^[0-9]+\.[0-9]+$ ]] || return 1
  PATCH_PHP_BIN="/usr/bin/php$php_branch"
  PG_DB=$(lite_record_value NC_DB "$PROJECT/.env") || return 1
  PG_USER=$(lite_record_value NC_DB_USER "$PROJECT/.env") || return 1
  password=$(lite_record_value NC_DB_PASS "$PROJECT/.env") || return 1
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
  domain=$(lite_record_value NC_DOMAIN "$PROJECT/.env") || return 1
  [[ "$domain" =~ ^[A-Za-z0-9][A-Za-z0-9.-]{0,252}$ ]] || return 1

  body=$(lite_read_http_status "$domain" /etc/ssl/nextcloud/fallback.crt 10 --connect-timeout 4) || return 1
  lite_status_is_ready <<< "$body"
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

service_healthy() {
  local unit="$1"
  if [[ "$unit" == *.service ]]; then
    systemctl is-active --quiet "$unit" || return 1
  fi
  case "$unit" in
    apache2.service) apache2ctl configtest && nextcloud_web_healthy ;;
    redis-server.service) [[ "$(nextcloud_without_locks runuser -u www-data -- redis-cli -s /run/redis/redis.sock ping)" == PONG ]] && nextcloud_web_healthy ;;
    coturn.service) [[ -n "$(ss -H -lun 'sport = :3478')" ]] ;;
    nats-server.service) [[ "$(ss -H -ltn 'sport = :4222' | awk '{print $4}')" == 127.0.0.1:4222 ]] ;;
    signaling.service|nextcloud-spreed-signaling.service)
      [[ -n "$(ss -H -ltn 'sport = :8081')" ]] ;;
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
  if [[ "$unit" == *.service ]]; then
    after=$(systemctl show -p InvocationID --value "$unit") || return 1
    if [[ -n "$invocation" && "$after" == "$invocation" ]] &&
       { [[ "$unit" != postgresql@*.service ]] || $pg_server_changed; }; then
      systemctl restart "$unit" || { patch_log "Could not restart ${unit}."; return 1; }
    fi
  fi

  for _ in {1..10}; do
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
  local planned=false pg_server_changed=false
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
LITE_PATCH_TOOL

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
  update)        command=("$ROOT/auto-update.sh"); log=/var/log/nextcloud/autoupdate.log; not_before=180 ;;
  patches)       command=("$ROOT/service-security-update.sh"); log=/var/log/nextcloud/service-security-update.log; not_before=270 ;;
  prune)         command=("$ROOT/service-security-update.sh" --prune-prepatch); log=/var/log/nextcloud/service-security-update.log; not_before=315 ;;
  *) exit 2 ;;
esac
exec >> "$log" 2>&1
read -r day hour minute < <(date '+%F %H %M')
(( 10#$hour * 60 + 10#$minute >= not_before )) || exit 0
exec 8>"$ROOT/job-state/$job.lock"
flock -n 8 || exit 0
stamp="$ROOT/job-state/$job.last-success"
[[ ! -f "$stamp" || "$(<"$stamp")" != "$day" ]] || exit 0
# One attempt per elapsed hour keeps repeated failures observable and bounded.
attempt="$ROOT/job-state/$job.last-attempt"
if [[ -f "$attempt" && "$(<"$attempt")" == "$day $hour" ]]; then exit 0; fi
printf '%s\n' "$day $hour" > "$attempt"
if "${command[@]}"; then
  printf '%s\n' "$day" > "$stamp.tmp"
  mv -f -- "$stamp.tmp" "$stamp"
else
  rc=$?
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
lite_load_environment /opt/nextcloud/.env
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
  status=$(lite_read_http_status "$NC_DOMAIN" /etc/ssl/nextcloud/fallback.crt 10) || return 1
  lite_status_is_ready <<< "$status" &&
    update_command 90s 15s "${OCC[@]}" user:list --limit=1 >/dev/null
}

close_app_writes() {
  python3 "$PERMISSIONS" lock >> "$LOG_FILE" 2>&1 &&
    lite_set_apps_writable false "$NCWWW_DIR" update_command 90s 15s "${OCC[@]}" >> "$LOG_FILE" 2>&1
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
    lite_log "$LOG_FILE" "Update interrupted. Restoring verified snapshot $snapshot."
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
  lite_log "$LOG_FILE" "Interrupted update recovered; Nextcloud is serving requests."
}

recover_or_alert() {
  if ! recover_update; then
    lite_log "$LOG_FILE" "Automatic recovery could not finish. The recovery record was retained."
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
    lite_log "$LOG_FILE" "Core update deferred: unsupported release archive URL."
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
    lite_log "$LOG_FILE" "Core update archive unavailable or failed SHA-256 verification at $url."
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

lite_log "$LOG_FILE" "Checking for Nextcloud updates..."
status=$(update_command 90s 15s "${OCC[@]}" status --output=json)
if jq -e '.maintenance == true' <<< "$status" >/dev/null; then
  lite_log "$LOG_FILE" "The instance is already in maintenance mode; deferred."
  exit 75
fi
web_ready

nextcloud_detect_network
plan=$(update_command 90s 15s runuser -u www-data -- "/usr/bin/php${PHP_VER}" -- "$NCWWW_DIR" "${NC_DOWNLOAD_COUNTRY:-ZZ}" \
  < /opt/nextcloud/lib/check-updates.php 2>> "$LOG_FILE") ||
  { lite_log "$LOG_FILE" "Update availability could not be determined."; exit 1; }
jq -e 'type == "object" and ([.core, .apps, .appStore] | all(type == "boolean"))' <<< "$plan" >/dev/null ||
  { lite_log "$LOG_FILE" "Invalid update check result."; exit 1; }
if ! jq -e '.core or .apps' <<< "$plan" >/dev/null; then
  lite_log "$LOG_FILE" "No installable Nextcloud or enabled-app updates found."
  exit 0
fi
if jq -e '.core' <<< "$plan" >/dev/null; then
  [[ -f "$NCWWW_DIR/updater/updater.phar" ]] || {
    lite_log "$LOG_FILE" "The Nextcloud core update requires updater.phar."
    exit 1
  }
  version=$(jq -er '.version | strings' <<< "$status")
  flock -u 9
  lite_log "$LOG_FILE" "Downloading core update while Nextcloud remains online."
  stage_core_package "$plan" || {
    lite_log "$LOG_FILE" "Core download failed; Nextcloud was left online."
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
lite_log "$LOG_FILE" "Creating a verified local snapshot before the update."
update_command 90s 15s "${OCC[@]}" maintenance:mode --on >> "$LOG_FILE" 2>&1
snapshot=$(timeout --kill-after=90s 60m /opt/nextcloud/backup.sh --local-only --inherited-lock | tee -a "$LOG_FILE" | tail -n1)
is_snapshot "$snapshot" ||
  { lite_log "$LOG_FILE" "Verified backup did not return a snapshot name."; exit 1; }

lite_log "$LOG_FILE" "Starting controlled Nextcloud update..."
lite_pause_services PAUSED_SERVICES apache2 "$FPM" notify_push
record_update "$snapshot" "${ORIGINAL_SERVICES[@]}"
python3 "$PERMISSIONS" unlock >> "$LOG_FILE" 2>&1
lite_set_apps_writable true "$NCWWW_DIR" update_command 90s 15s "${OCC[@]}" >> "$LOG_FILE" 2>&1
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
lite_resume_services PAUSED_SERVICES "$FPM" apache2 notify_push
web_ready
rm -f -- "$JOURNAL"
OWN_TRANSACTION=false
lite_log "$LOG_FILE" "Update completed."
EOF

  configure_patch_job /etc/cron.d/nextcloud-update-recovery \
    '* * * * * root /opt/nextcloud/auto-update.sh --recover'

  configure_patch_job /etc/cron.d/nextcloud-autoupdate \
    '*/15 * * * * root /opt/nextcloud/run-daily.sh update' \
    '0 3 * * * root /opt/nextcloud/auto-update.sh >> /dev/null 2>&1'

  BORG_PASSPHRASE="${BORG_PASSPHRASE:-$(openssl rand -hex 24)}"
  set_env_kv BORG_PASSPHRASE "${BORG_PASSPHRASE}"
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
lite_load_environment /opt/nextcloud/.env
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

backup_cleanup() {
  local rc=$?
  trap - EXIT INT TERM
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
  if ! lite_borg_encryption_is_supported "$mode"; then
    lite_log "$LOG_FILE" "Backup refused: repository is not encrypted."; return 1
  fi
}

create_archive() {
  borg create --compression lz4 --exclude-caches "${1}::${TIMESTAMP}" \
    "$NCDATA_DIR" "$NCWWW_DIR" database manifest.json >> "$LOG_FILE" 2>&1
}

if $LOCK_INHERITED; then
  [[ /proc/$$/fd/9 -ef /run/lock/nextcloud-maintenance/service.lock ]] || exit 2
else
  exec 9<>/run/lock/nextcloud-maintenance/service.lock
fi
flock -n 9 || { lite_log "$LOG_FILE" "Another Nextcloud maintenance operation is running."; exit 75; }
umask 077
[[ -d "$BORG_REPO" ]] || borg init --encryption=repokey "$BORG_REPO"
require_encrypted_repo "$BORG_REPO"

if ! $LOCAL_ONLY && [[ -f "$OFFSITE_CONFIG" ]]; then
  protected_install_record "$OFFSITE_CONFIG" ||
    { lite_log "$LOG_FILE" "Offsite config must be root-owned with mode 600."; exit 1; }
  # shellcheck source=/dev/null
  source "$OFFSITE_CONFIG"
  [[ "${BORG_REMOTE_REPO:-}" == ssh://* && -n "${BORG_REMOTE_PASSPHRASE:-}" ]] ||
    { lite_log "$LOG_FILE" "Configure an encrypted ssh:// repository and its passphrase."; exit 1; }
fi

STAGING=$(mktemp -d "${BACKUP_DIR}/.backup.XXXXXXXX")
mkdir -- "$STAGING/database"
dump="$STAGING/database/nc_db_${TIMESTAMP}.sql.gz"

lite_log "$LOG_FILE" "Starting backup: ${TIMESTAMP}"
status=$("${OCC[@]}" status --output=json)
jq -e --arg php "$PHP_VER" --arg domain "$NC_DOMAIN"   '. | select(.installed and (.needsDbUpgrade | not)) | {version, versionstring, php: $php, domain: $domain}'   <<< "$status" > "$STAGING/manifest.json"
lite_verify_data_target "${OCC[@]}" || { lite_log "$LOG_FILE" "Live Nextcloud settings differ from the installation record."; exit 1; }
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
(cd "$STAGING"; create_archive "$BORG_REPO")
for item in manifest.json "database/${dump##*/}" "database/${dump##*/}.hmac"; do
  borg extract --stdout "${BORG_REPO}::${TIMESTAMP}" "$item" | cmp -s -- "$STAGING/$item" -
done
if $MAINTENANCE_ON; then
  "${OCC[@]}" maintenance:mode --off >> "$LOG_FILE" 2>&1
  MAINTENANCE_ON=false
fi
lite_log "$LOG_FILE" "Local archive verified: ${TIMESTAMP}"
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
    timeout --kill-after=60s 4h borg create --compression lz4 "${BORG_REMOTE_REPO}::${TIMESTAMP}" var database manifest.json
  ) >> "$LOG_FILE" 2>&1 || { lite_log "$LOG_FILE" "Local archive saved, but offsite backup failed."; exit 1; }
  lite_log "$LOG_FILE" "Offsite archive saved: ${TIMESTAMP}"
fi
lite_log "$LOG_FILE" "Backup completed: ${BORG_REPO}::${TIMESTAMP}"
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
lite_load_environment /opt/nextcloud/.env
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
  bash /opt/nextcloud/restore.sh list-prepatch
  bash /opt/nextcloud/restore.sh db-prepatch <UTC timestamp> [-y]

Commands:
  list     List available backups (borg archives + db dumps)
  latest   Print newest snapshot timestamp (for scripts)
  all      Restore files + config + database (with confirmation)
  files    Restore files + config only
  db       Restore database only from an archive timestamp or a signed dump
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
  lite_pause_services PAUSED_SERVICES apache2 notify_push "$FPM"
}

resume_services() {
  lite_resume_services PAUSED_SERVICES "$FPM" apache2 notify_push >> "$LOG_FILE" 2>&1 ||
    { lite_log "$LOG_FILE" "Could not resume all restore services. See ${LOG_FILE}."; return 1; }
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
      lite_log "$LOG_FILE" "Automatic rollback failed. Previous state retained: DB=${PREVIOUS_DB}, data=${DATA_STAGE}, web=${WEB_STAGE}."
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

stage_files() {
  local ts="$1" archive="${BORG_REPO}::${1}" live_config="${NCWWW_DIR}/config" manifest code_path
  [[ -d "$NCDATA_DIR" && ! -L "$NCDATA_DIR" && -d "$live_config" && ! -L "$live_config" ]] ||
    restore_error "Restore requires a prepared Lite instance and real code, data and config directories."
  local live
  for live in "$NCDATA_DIR" "$NCWWW_DIR" "$live_config"; do
    mountpoint -q -- "$live" && restore_error "Restore does not support a direct mount at $live."
  done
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
    lite_log "$LOG_FILE" "Legacy snapshot: code compatibility must be checked by the operator."
  fi

  DATA_STAGE=$(mktemp -d "${NCDATA_DIR%/*}/.nextcloud-data-restore.XXXXXXXX")
  if $WITH_CODE; then
    code_path=var/www/nextcloud
    WEB_STAGE=$(mktemp -d "${NCWWW_DIR%/*}/.nextcloud-code-restore.XXXXXXXX")
  else
    code_path=var/www/nextcloud/config
    WEB_STAGE=$(mktemp -d "${NCWWW_DIR%/*}/.nextcloud-config-restore.XXXXXXXX")
  fi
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
  lite_log "$LOG_FILE" "Rollback locations: database=${PREVIOUS_DB}, data=${DATA_STAGE}, web=${WEB_STAGE}."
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
    lite_status_is_ready ||
    restore_error "Restored Nextcloud failed its status check."
  "${OCC[@]}" user:list --limit=1 >/dev/null 2>> "$LOG_FILE" ||
    restore_error "Restored Nextcloud could not read its user database."
  if [[ "$CMD" == files ]]; then
    lite_log "$LOG_FILE" "Files restored with the current database. Review file-cache differences before running a scan."
  fi

  if $FINGERPRINT; then "${OCC[@]}" maintenance:data-fingerprint >> "$LOG_FILE" 2>&1; fi
  if $WAS_IN_MAINTENANCE; then "${OCC[@]}" maintenance:mode --on >> "$LOG_FILE" 2>&1; fi
  lite_verify_data_target "${OCC[@]}" || restore_error "Restored settings do not match the recovery instance."
  if [[ "$CMD" == files || "$CMD" == all ]]; then
    lite_set_apps_writable false "$NCWWW_DIR" "${OCC[@]}" >> "$LOG_FILE" 2>&1 ||
      restore_error "Could not mark the restored Lite apps directory read-only."
  fi
  local check_web=${PAUSED_SERVICES[apache2]:-false} status
  resume_services
  if $check_web && ! $WAS_IN_MAINTENANCE; then
    status=$(lite_read_http_status "$NC_DOMAIN" /etc/ssl/nextcloud/fallback.crt 15) || {
      PAUSED_SERVICES[apache2]=true
      systemctl stop apache2
      restore_error "Restored instance failed the HTTP readiness check."
    }
    if ! lite_status_is_ready <<< "$status"; then
      PAUSED_SERVICES[apache2]=true; systemctl stop apache2
      restore_error "Restored instance reports a pending upgrade or maintenance."
    fi
  fi
  # Keep the old database and directories for operator recovery.
  RESTORE_COMMITTED=true
  MAINTENANCE_ON=false
  [[ -z "$PREVIOUS_DB" ]] || lite_log "$LOG_FILE" "Previous database retained: ${PREVIOUS_DB}"
  [[ -z "$DATA_STAGE" ]] || lite_log "$LOG_FILE" "Previous data retained: ${DATA_STAGE}/previous"
  if [[ -n "$WEB_STAGE" ]]; then
    local component=config
    if $WITH_CODE; then component=code; fi
    lite_log "$LOG_FILE" "Previous $component retained: ${WEB_STAGE}/previous"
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
  lite_log "$LOG_FILE" "Starting $label: $source"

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

  lite_log "$LOG_FILE" "$label completed: $source"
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

# Source: lite-src/installer/summary.sh
# Readiness and the installation summary.

instance_http_ready() {
  local status
  status=$(lite_read_http_status "$NC_DOMAIN" "$SSL_CERT_DIR/fallback.crt" 10) || return 1
  lite_status_is_ready <<< "$status" &&
    nextcloud_without_locks runuser -u www-data -- "/usr/bin/php${PHP_VER}" "$NCWWW_DIR/occ" user:list --limit=1 >/dev/null
}

print_summary() {
  local total_duration
  total_duration=$(elapsed)

  local hpb_status="unknown"
  if [[ -f "${PROJECT_DIR}/.env" ]]; then
    hpb_status=$(grep '^HPB_OK=' "${PROJECT_DIR}/.env" | tail -1 | cut -d= -f2 || echo "unknown")
  fi

  printf "\n"
  printf "${C_GREEN}============================================================${C_RESET}\n"
  printf "${C_GREEN}${C_BOLD}        Nextcloud Installation Completed Successfully       ${C_RESET}\n"
  printf "${C_GREEN}============================================================${C_RESET}\n\n"

  printf "  ${C_BOLD}Instance URL:${C_RESET}     ${C_CYAN}https://%s${C_RESET}\n" "${NC_DOMAIN}"
  printf "  ${C_BOLD}Admin User:${C_RESET}       ${C_CYAN}%s${C_RESET}\n" "${NC_ADMIN_USER}"
  printf "  ${C_BOLD}Admin Pass:${C_RESET}       ${C_CYAN}%s${C_RESET}\n" "${NC_ADMIN_PASS}"
  printf "  ${C_BOLD}TLS Status:${C_RESET}       ${C_CYAN}%s${C_RESET}\n" "${SSL_STATUS}"
  printf "  ${C_BOLD}Server IP:${C_RESET}        ${C_CYAN}%s${C_RESET}\n" "${SERVER_IP}"
  printf "  ${C_BOLD}Database:${C_RESET}         ${C_CYAN}PostgreSQL (%s)${C_RESET}\n" "${NC_DB}"
  printf "  ${C_BOLD}App check:${C_RESET}        %s\n" "$LOG_DIR/app-install.log"
  printf "  ${C_BOLD}Setup Time:${C_RESET}       ${C_CYAN}%s${C_RESET}\n\n" "${total_duration}"

  printf "${C_BOLD}Management:${C_RESET}\n"
  printf "  Config Secrets:   ${C_CYAN}%s/.env${C_RESET}\n" "${PROJECT_DIR}"
  printf "  OCC:              ${C_CYAN}runuser -u www-data -- /usr/bin/php${PHP_VER} ${NCWWW_DIR}/occ${C_RESET}\n"
  printf "  Backup:           ${C_CYAN}bash ${PROJECT_DIR}/backup-manager.sh [enable|status|now]${C_RESET}\n"
  printf "  Auto Update:      ${C_CYAN}bash ${PROJECT_DIR}/auto-update.sh${C_RESET}\n"
  printf "  Service patches:  ${C_CYAN}Daily 04:30; ${LOG_DIR}/service-security-update.log${C_RESET}\n"
  printf "  Uninstaller:      ${C_CYAN}sudo bash ${PROJECT_DIR}/uninstall.sh --uninstall${C_RESET}\n\n"

  printf "${C_BOLD}Backup & Restore:${C_RESET}\n"
  printf "  Backup location:  ${C_CYAN}%s${C_RESET}\n" "${BACKUP_DIR}"
  printf "  Borg passphrase:  ${C_CYAN}BORG_PASSPHRASE in %s/.env${C_RESET}\n" "${PROJECT_DIR}"
  printf "  Enable daily:     ${C_CYAN}bash ${PROJECT_DIR}/backup-manager.sh enable${C_RESET}\n"
  if [[ ! -f /etc/cron.d/nextcloud-backup ]]; then
    warn "Daily backup is disabled."
  fi
  printf "  Run backup now:   ${C_CYAN}bash ${PROJECT_DIR}/backup-manager.sh now${C_RESET}\n"
  printf "  Restore full:     ${C_CYAN}bash ${PROJECT_DIR}/restore.sh all \$(bash ${PROJECT_DIR}/restore.sh latest)${C_RESET}\n\n"

  local latest_ts=""
  latest_ts=$(bash "${PROJECT_DIR}/restore.sh" latest 2>/dev/null || true)
  if [[ -z "$latest_ts" ]]; then
    latest_ts=$(find "${BACKUP_DIR}" -maxdepth 1 -name 'nc_db_*.sql.gz' -printf '%f\n' 2>/dev/null \
      | sed 's|^nc_db_||; s|\.sql\.gz$||' | sort | tail -1 || true)
  fi

  if [[ -n "$latest_ts" ]]; then
    printf "  ${C_BOLD}Restore commands (latest snapshot: ${latest_ts}):${C_RESET}\n"
    printf "    Restore list:   ${C_CYAN}bash ${PROJECT_DIR}/restore.sh list${C_RESET}\n"
    printf "    Restore files:  ${C_CYAN}bash ${PROJECT_DIR}/restore.sh files ${latest_ts}${C_RESET}\n"
    printf "    Restore DB:     ${C_CYAN}bash ${PROJECT_DIR}/restore.sh db ${latest_ts}${C_RESET}\n"
    printf "    Latest only:    ${C_CYAN}bash ${PROJECT_DIR}/restore.sh latest${C_RESET}\n\n"
  fi

  if [[ "${hpb_status}" == "false" ]]; then
    info "The TLS watcher checks for a compatible HPB and enables it when available."
  fi
}

# Source: lite-src/installer/main.sh
# Entry points for fresh installation, existing instances and removal.

finish_installation() {
  install_project_uninstaller
  if $REMOVE_INSTALLER && [[ -n "$SCRIPT_PATH" && "$SCRIPT_PATH" != "$PROJECT_DIR/uninstall.sh" ]]; then
    rm -f -- "$SCRIPT_PATH"
  fi
}

refresh_existing_installation() {
  local recorded_domain requested_domain requested_admin requested_password recorded_ip ready
  requested_domain="${CLI_DOMAIN:-${NC_DOMAIN:-}}"
  requested_admin="${CLI_ADMIN_USER:-${NC_ADMIN_USER:-}}"
  requested_password="${CLI_ADMIN_PASS:-${NC_ADMIN_PASS:-}}"
  recorded_domain=$(existing_install_value NC_DOMAIN)
  recorded_ip=$(existing_install_value SERVER_IP)
  [[ -z "$requested_domain" || "$requested_domain" == "$recorded_domain" ]] ||
    die "Changing an existing instance domain requires a separate migration."
  [[ -z "${CLI_IP:-}" || "$CLI_IP" == "$recorded_ip" ]] ||
    die "Changing an existing instance IP requires a separate network migration."
  [[ -z "$requested_admin" && -z "$requested_password" ]] ||
    die "Admin creation options apply to a fresh installation. Use occ user commands for the existing account."
  protected_install_record "$PROJECT_DIR/.env" || die "Untrusted .env installation record."
  source "$PROJECT_DIR/.env"
  [[ "$PHP_VER" =~ ^[0-9]+\.[0-9]+$ ]] || die "The saved PHP version is invalid."
  [[ -x "/usr/bin/php${PHP_VER}" ]] || die "The saved PHP version is unavailable."
  ready=$(nextcloud_without_locks runuser -u www-data -- "/usr/bin/php${PHP_VER}" "$NCWWW_DIR/occ" status --output=json)
  jq -e '.installed and (.needsDbUpgrade | not)' <<< "$ready" >/dev/null ||
    die "An active Nextcloud installation could not be verified. Review occ status and recover it before retrying."
  install_webroot_permissions_tool
  restrict_existing_web_cron || die "Could not safely block web access to cron.php. Check the managed Apache sites."
  install_runtime_libraries
  install_ssl_watcher
  configure_cron_and_tools
  configure_apps_read_only
  lite_configure_talk_stun existing \
    >> "${LOG_DIR}/hpb.log" 2>&1 || warn "Talk STUN could not be repaired. See ${LOG_DIR}/hpb.log."
  lite_sync_talk_hpb || warn "Could not refresh Talk signaling. See ${LOG_DIR}/hpb.log."
  finish_installation
  if $FORCE_DEPLOY; then
    flock -u 9
    exec "$PROJECT_DIR/auto-update.sh"
  fi
  ok "Maintenance tools refreshed for https://${NC_DOMAIN}."
  info "Application and host settings can be migrated during a separate maintenance window."
}

main() {
  parse_args "$@"
  if $DO_UNINSTALL; then
    [[ $EUID -eq 0 ]] || die "Must run as root (sudo bash $0 --uninstall)."
    run_uninstaller
    return
  fi
  if $PURGE_BACKUPS; then
    die "--purge-backups requires --uninstall."
  fi

  [[ $EUID -eq 0 ]] || die "Must run as root."
  trap on_exit EXIT
  mark_phase "preflight"
  acquire_maintenance_lock
  install -d -m 0755 /etc/tmpfiles.d
  printf "%s\n" "d /run/lock/nextcloud-maintenance 0700 root root -" "f /run/lock/nextcloud-maintenance/service.lock 0600 root root -" > /etc/tmpfiles.d/nextcloud-maintenance.conf
  if [[ -e "$PROJECT_DIR" || -L "$PROJECT_DIR" ]]; then
    [[ -d "$PROJECT_DIR" && ! -L "$PROJECT_DIR" && "$(realpath -e -- "$PROJECT_DIR")" == "$PROJECT_DIR" ]] ||
      die "Lite project directory is not a real directory."
    case "$(stat -c '%u:%a' -- "$PROJECT_DIR")" in
      0:700|0:750|0:755) ;;
      *) die "Lite project directory must belong to root and allow writes only by its owner." ;;
    esac
  fi
  local record
  for record in .env .db-created .lite-installing .lite-uninstalled; do
    if [[ -e "$PROJECT_DIR/$record" || -L "$PROJECT_DIR/$record" ]]; then
      protected_install_record "$PROJECT_DIR/$record" || die "Untrusted installation record: $record"
    fi
  done
  if [[ -f "$NCWWW_DIR/config/config.php" && ! -e "$PROJECT_DIR/.lite-installing" ]]; then
    [[ -f "$PROJECT_DIR/.env" ]] || die "Existing unmanaged Nextcloud detected."
    refresh_existing_installation
    write_phase_report
    return
  fi
  $FORCE_DEPLOY && die "--force applies to a completed Lite installation."
  # Keep the domain prompt interactive, including on hosts where APT needs debconf.
  export DEBIAN_FRONTEND=noninteractive
  preflight_checks
  install_runtime_libraries
  disable_legacy_hpb_repo
  mark_phase "network/domain"
  resolve_network_and_domain
  start_lite_core_preparation

  setup_firewall
  mark_phase "base packages"
  prepare_system
  configure_parspack_host_dep11 || warn "Could not disable DEP-11 for the host's ParsPack APT entries."
  prepare_local_nats

  if service_is_active apache2; then systemctl stop apache2; fi
  if service_is_active notify_push; then systemctl stop notify_push; fi
  local unit
  for unit in signaling nextcloud-spreed-signaling; do
    if service_is_active "$unit"; then systemctl stop "$unit"; fi
  done
  install_webroot_permissions_tool
  mark_phase "database"
  setup_database
  TURN_SECRET="${TURN_SECRET:-$(openssl rand -hex 32)}"
  substep "Configuring Coturn (background)..."
  setup_turn_server >> "${LOG_DIR}/turn.log" 2>&1 &
  TURN_PID=$!
  mark_phase "PHP"
  setup_php
  systemctl stop "php${PHP_VER}-fpm"
  mark_phase "apache + redis"
  setup_webserver
  setup_redis
  substep "Installing remaining packages (background)..."
  prewarm_optional_packages >> "${LOG_DIR}/prewarm.log" 2>&1 &
  PREWARM_PID=$!
  mark_phase "wait codebase/coturn"
  deploy_nextcloud_codebase
  wait_or_die TURN_PID "Coturn setup" turn.log
  ok "Coturn configured."
  mark_phase "vhosts + TLS"
  setup_ssl_and_vhosts
  mark_phase "Nextcloud bootstrap"
  install_nextcloud_instance
  configure_apps_read_only
  set_webroot_permissions lock
  CODE_PERMISSIONS_OPEN=false
  systemctl start "php${PHP_VER}-fpm"
  mark_phase "wait background packages"
  wait_or_die PREWARM_PID "Background package installation" prewarm.log
  ok "Background packages installed."
  mark_phase "Let's Encrypt"
  wait_le_certificate
  open_bootstrap_gate
  mark_phase "push + Talk HPB"
  configure_client_push
  configure_talk_signaling
  mark_phase "cron + tools"
  substep "Installing cron jobs and maintenance scripts (background)..."
  configure_cron_and_tools >> "${LOG_DIR}/installer.log" 2>&1 &
  CRON_PID=$!
  wait_or_die CRON_PID "Cron/maintenance tools setup"
  ok "Maintenance scripts installed."
  mark_phase "summary"
  instance_http_ready || die "Nextcloud failed its HTTP or database readiness check."
  for unit in apache2 "php${PHP_VER}-fpm" redis-server cron; do
    service_is_active "$unit" || die "$unit is not ready."
  done
  rm -f -- "$PROJECT_DIR/.lite-installing" "$PROJECT_DIR/.lite-uninstalled"
  print_summary
  write_phase_report
  finish_installation
}

main "$@"
