#!/bin/bash
set -eo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

log_success() { echo -e "${GREEN}[OK]${NC}    $1"; }
log_warn()    { echo -e "${YELLOW}[WARN]${NC}  $1"; }
log_info()    { echo -e "${CYAN}[INFO]${NC}  $1"; }
log_step()    { echo -e "\n${BOLD}${CYAN}══ $1 ══${NC}"; }

PROJECT_DIR="/opt/n8n"
BACKUP_DIR="${PROJECT_DIR}/backups"
DETECTED_TZ=$(cat /etc/timezone 2>/dev/null || timedatectl show -p Timezone --value 2>/dev/null || echo "UTC")

# ─────────────────────────────────────────────
log_step "Step 1: Installing Docker"
# ─────────────────────────────────────────────
if command -v docker &>/dev/null; then
  log_warn "Docker already installed: $(docker --version)"
else
  log_info "Installing Docker..."
  apt-get update -qq
  apt-get install -y -qq ca-certificates curl gnupg lsb-release
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
    | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
  chmod a+r /etc/apt/keyrings/docker.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
    https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -qq
  apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-compose-plugin
  systemctl enable --now docker
  log_success "Docker installed."
fi

# ─────────────────────────────────────────────
log_step "Step 2: Creating project structure"
# ─────────────────────────────────────────────
mkdir -p "${PROJECT_DIR}/local-files"
mkdir -p "${BACKUP_DIR}"
log_success "Directory '${PROJECT_DIR}' created."

# ─────────────────────────────────────────────
log_step "Step 3: Detecting server IP & building domain"
# ─────────────────────────────────────────────
SERVER_IP=$(curl -s ifconfig.me 2>/dev/null \
  || curl -s api.ipify.org 2>/dev/null \
  || hostname -I | awk '{print $1}')
DOMAIN_IP=$(echo "${SERVER_IP}" | tr '.' '-')
N8N_DOMAIN="n8n.${DOMAIN_IP}.sslip.io"
log_success "Server IP: ${SERVER_IP}"
log_success "Domain:    ${N8N_DOMAIN}"

# ─────────────────────────────────────────────
log_step "Step 4: Generating .env file"
# ─────────────────────────────────────────────
POSTGRES_PASSWORD=$(openssl rand -base64 32 | tr -dc 'a-zA-Z0-9' | head -c 32)
POSTGRES_NON_ROOT_PASSWORD=$(openssl rand -base64 32 | tr -dc 'a-zA-Z0-9' | head -c 32)
RUNNERS_AUTH_TOKEN=$(openssl rand -base64 32 | tr -dc 'a-zA-Z0-9' | head -c 32)

cat > "${PROJECT_DIR}/.env" <<EOF
POSTGRES_USER=n8n_root
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}
POSTGRES_DB=n8n
POSTGRES_NON_ROOT_USER=n8n_user
POSTGRES_NON_ROOT_PASSWORD=${POSTGRES_NON_ROOT_PASSWORD}
N8N_VERSION=stable
RUNNERS_AUTH_TOKEN=${RUNNERS_AUTH_TOKEN}
GENERIC_TIMEZONE=${DETECTED_TZ}
TZ=${DETECTED_TZ}
N8N_DOMAIN=${N8N_DOMAIN}
WEBHOOK_URL=https://${N8N_DOMAIN}
N8N_SECURE_COOKIE=true
N8N_PROXY_HOPS=1
EOF

chmod 600 "${PROJECT_DIR}/.env"
log_success ".env created (timezone: ${DETECTED_TZ})."

# ─────────────────────────────────────────────
log_step "Step 5: Creating DB init script"
# ─────────────────────────────────────────────
cat > "${PROJECT_DIR}/init-data.sh" <<'INITEOF'
#!/bin/bash
set -e
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<-EOSQL
    CREATE USER ${POSTGRES_NON_ROOT_USER} WITH PASSWORD '${POSTGRES_NON_ROOT_PASSWORD}';
    GRANT ALL PRIVILEGES ON DATABASE ${POSTGRES_DB} TO ${POSTGRES_NON_ROOT_USER};
    GRANT ALL ON SCHEMA public TO ${POSTGRES_NON_ROOT_USER};
EOSQL
INITEOF
chmod +x "${PROJECT_DIR}/init-data.sh"
log_success "DB init script created."

# ─────────────────────────────────────────────
log_step "Step 6: Creating compose.yaml"
# ─────────────────────────────────────────────
cat > "${PROJECT_DIR}/compose.yaml" <<'COMPOSEEOF'
volumes:
  db_storage:
    name: n8n_db_storage
  n8n_storage:
    name: n8n_app_storage

networks:
  n8n_net:
    name: n8n_net

services:

  postgres:
    image: postgres:16
    container_name: n8n_postgres
    restart: unless-stopped
    environment:
      - POSTGRES_USER
      - POSTGRES_PASSWORD
      - POSTGRES_DB
      - POSTGRES_NON_ROOT_USER
      - POSTGRES_NON_ROOT_PASSWORD
    volumes:
      - db_storage:/var/lib/postgresql/data
      - ./init-data.sh:/docker-entrypoint-initdb.d/init-data.sh
    networks:
      - n8n_net
    healthcheck:
      test: ['CMD-SHELL', 'pg_isready -h localhost -U ${POSTGRES_USER} -d ${POSTGRES_DB}']
      interval: 5s
      timeout: 5s
      retries: 10
      start_period: 30s

  n8n:
    image: docker.n8n.io/n8nio/n8n:${N8N_VERSION}
    container_name: n8n_app
    restart: unless-stopped
    ports:
      - "127.0.0.1:5678:5678"
    environment:
      - DB_TYPE=postgresdb
      - DB_POSTGRESDB_HOST=postgres
      - DB_POSTGRESDB_PORT=5432
      - DB_POSTGRESDB_DATABASE=${POSTGRES_DB}
      - DB_POSTGRESDB_USER=${POSTGRES_NON_ROOT_USER}
      - DB_POSTGRESDB_PASSWORD=${POSTGRES_NON_ROOT_PASSWORD}
      - N8N_RUNNERS_MODE=external
      - N8N_RUNNERS_AUTH_TOKEN=${RUNNERS_AUTH_TOKEN}
      - N8N_RUNNERS_BROKER_LISTEN_ADDRESS=0.0.0.0
      - GENERIC_TIMEZONE=${GENERIC_TIMEZONE}
      - TZ=${TZ}
      - N8N_ENFORCE_SETTINGS_FILE_PERMISSIONS=true
      - N8N_SECURE_COOKIE=${N8N_SECURE_COOKIE}
      - WEBHOOK_URL=${WEBHOOK_URL}
      - N8N_HOST=${N8N_DOMAIN}
      - N8N_PROTOCOL=https
      - N8N_PROXY_HOPS=${N8N_PROXY_HOPS}
    volumes:
      - n8n_storage:/home/node/.n8n
      - ./local-files:/files
    networks:
      - n8n_net
    depends_on:
      postgres:
        condition: service_healthy

  n8n-runner:
    image: n8nio/runners:${N8N_VERSION}
    container_name: n8n_runner
    restart: unless-stopped
    environment:
      - N8N_RUNNERS_AUTH_TOKEN=${RUNNERS_AUTH_TOKEN}
      - N8N_RUNNERS_TASK_BROKER_URI=http://n8n:5679
    networks:
      - n8n_net
    depends_on:
      - n8n
COMPOSEEOF
log_success "compose.yaml created."

# ─────────────────────────────────────────────
log_step "Step 7: Creating auto-update script"
# ─────────────────────────────────────────────
cat > "${PROJECT_DIR}/auto-update.sh" <<'UPDATEEOF'
#!/bin/bash
set -eo pipefail

PROJECT_DIR="/opt/n8n"
LOG_FILE="/var/log/n8n-autoupdate.log"
COMPOSE_FILE="${PROJECT_DIR}/compose.yaml"
ENV_FILE="${PROJECT_DIR}/.env"
TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S')

log() { echo "[${TIMESTAMP}] $1" | tee -a "${LOG_FILE}"; }

log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
log "Checking for n8n updates..."

ID_BEFORE_N8N=$(docker inspect --format='{{.Image}}' n8n_app 2>/dev/null || echo "none")
ID_BEFORE_RUNNER=$(docker inspect --format='{{.Image}}' n8n_runner 2>/dev/null || echo "none")

log "Current n8n image:    ${ID_BEFORE_N8N:0:19}..."
log "Current runner image: ${ID_BEFORE_RUNNER:0:19}..."

docker compose -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" pull >> "${LOG_FILE}" 2>&1

ID_AFTER_N8N=$(docker image inspect --format='{{.Id}}' "docker.n8n.io/n8nio/n8n:stable" 2>/dev/null || echo "unknown")
ID_AFTER_RUNNER=$(docker image inspect --format='{{.Id}}' "n8nio/runners:stable" 2>/dev/null || echo "unknown")

log "Latest n8n image:     ${ID_AFTER_N8N:0:19}..."
log "Latest runner image:  ${ID_AFTER_RUNNER:0:19}..."

if [ "${ID_BEFORE_N8N}" != "${ID_AFTER_N8N}" ] || [ "${ID_BEFORE_RUNNER}" != "${ID_AFTER_RUNNER}" ]; then
  log "New image detected — starting update..."
  docker compose -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" down >> "${LOG_FILE}" 2>&1
  log "Old containers stopped."
  docker compose -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" up -d >> "${LOG_FILE}" 2>&1
  log "n8n updated and restarted successfully."
  docker image prune -f >> "${LOG_FILE}" 2>&1
  log "Old images cleaned up."
else
  log "Already up to date. No action needed."
fi

log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
UPDATEEOF
chmod +x "${PROJECT_DIR}/auto-update.sh"
log_success "auto-update.sh created."

# ─────────────────────────────────────────────
log_step "Step 8: Creating backup script (disabled by default)"
# ─────────────────────────────────────────────
cat > "${PROJECT_DIR}/backup.sh" <<BACKUPEOF
#!/bin/bash
set -eo pipefail

PROJECT_DIR="/opt/n8n"
BACKUP_DIR="${PROJECT_DIR}/backups"
LOG_FILE="/var/log/n8n-backup.log"
TIMESTAMP=\$(date '+%Y-%m-%d_%H-%M-%S')
BACKUP_FILE="\${BACKUP_DIR}/n8n_db_\${TIMESTAMP}.sql.gz"
RETAIN_DAYS=7

log() { echo "[\$(date '+%Y-%m-%d %H:%M:%S')] \$1" | tee -a "\${LOG_FILE}"; }

log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
log "Starting database backup..."

source "${PROJECT_DIR}/.env"

docker exec n8n_postgres pg_dump \
  -U "\${POSTGRES_USER}" \
  "\${POSTGRES_DB}" \
  | gzip > "\${BACKUP_FILE}"

if [ -f "\${BACKUP_FILE}" ]; then
  SIZE=\$(du -sh "\${BACKUP_FILE}" | cut -f1)
  log "Backup created: \${BACKUP_FILE} (\${SIZE})"
else
  log "ERROR: Backup file not created!"
  exit 1
fi

DELETED=\$(find "\${BACKUP_DIR}" -name "n8n_db_*.sql.gz" -mtime +\${RETAIN_DAYS} -print -delete | wc -l)
if [ "\${DELETED}" -gt 0 ]; then
  log "Cleaned up \${DELETED} old backup(s) (older than \${RETAIN_DAYS} days)."
fi

log "Backup completed successfully."
log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
BACKUPEOF
chmod +x "${PROJECT_DIR}/backup.sh"

cat > "${PROJECT_DIR}/backup-manager.sh" <<'MANAGEREOF'
#!/bin/bash

CRON_TAG="n8n-auto-backup"
CRON_JOB="0 2 * * * /opt/n8n/backup.sh >> /var/log/n8n-backup.log 2>&1 # ${CRON_TAG}"
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

case "$1" in
  enable)
    EXISTING=$(crontab -l 2>/dev/null || true)
    if echo "${EXISTING}" | grep -q "${CRON_TAG}"; then
      echo -e "${YELLOW}[WARN]${NC}  Auto-backup is already enabled."
    else
      (echo "${EXISTING}"; echo "${CRON_JOB}") | crontab -
      echo -e "${GREEN}[OK]${NC}    Auto-backup enabled — runs every day at 02:00 AM."
      echo -e "${CYAN}        Backups stored in: /opt/n8n/backups/${NC}"
      echo -e "${CYAN}        Retention: 7 days${NC}"
    fi
    ;;
  disable)
    EXISTING=$(crontab -l 2>/dev/null || true)
    if echo "${EXISTING}" | grep -q "${CRON_TAG}"; then
      echo "${EXISTING}" | grep -v "${CRON_TAG}" | crontab -
      echo -e "${GREEN}[OK]${NC}    Auto-backup disabled."
    else
      echo -e "${YELLOW}[WARN]${NC}  Auto-backup is already disabled."
    fi
    ;;
  status)
    EXISTING=$(crontab -l 2>/dev/null || true)
    if echo "${EXISTING}" | grep -q "${CRON_TAG}"; then
      echo -e "${GREEN}[ON]${NC}    Auto-backup is ENABLED (daily at 02:00 AM)."
      BACKUP_COUNT=$(find /opt/n8n/backups -name "n8n_db_*.sql.gz" 2>/dev/null | wc -l)
      BACKUP_SIZE=$(du -sh /opt/n8n/backups 2>/dev/null | cut -f1)
      echo -e "${CYAN}        Stored backups: ${BACKUP_COUNT} file(s) — ${BACKUP_SIZE}${NC}"
    else
      echo -e "${YELLOW}[OFF]${NC}   Auto-backup is DISABLED."
    fi
    ;;
  now)
    echo -e "${CYAN}[INFO]${NC}  Running manual backup..."
    bash /opt/n8n/backup.sh
    ;;
  *)
    echo ""
    echo "  Usage: bash /opt/n8n/backup-manager.sh [command]"
    echo ""
    echo "  Commands:"
    echo "    enable    — Enable automatic daily backup (02:00 AM)"
    echo "    disable   — Disable automatic daily backup"
    echo "    status    — Show current backup status"
    echo "    now       — Run a manual backup immediately"
    echo ""
    ;;
esac
MANAGEREOF
chmod +x "${PROJECT_DIR}/backup-manager.sh"
log_success "backup.sh and backup-manager.sh created (auto-backup: disabled by default)."

# ─────────────────────────────────────────────
log_step "Step 9: Registering Cron Job (daily 3:00 AM)"
# ─────────────────────────────────────────────
CRON_UPDATE="0 3 * * * /opt/n8n/auto-update.sh >> /var/log/n8n-autoupdate.log 2>&1"
(
  set +eo pipefail
  EXISTING=$(crontab -l 2>/dev/null || true)
  if echo "${EXISTING}" | grep -q "auto-update.sh"; then
    log_warn "Auto-update cron already registered — skipped."
  else
    (echo "${EXISTING}"; echo "${CRON_UPDATE}") | crontab -
    log_success "Auto-update cron registered: every day at 03:00 AM."
  fi
) || true

# ─────────────────────────────────────────────
log_step "Step 10: Configuring UFW firewall"
# ─────────────────────────────────────────────
if command -v ufw &>/dev/null; then
  ufw allow 22/tcp  2>/dev/null || true
  ufw allow 80/tcp  2>/dev/null || true
  ufw allow 443/tcp 2>/dev/null || true
  ufw --force enable
  ufw reload
  log_success "UFW rules set (ports 22, 80, 443)."
else
  log_warn "UFW not found — skipping."
fi

# ─────────────────────────────────────────────
log_step "Step 11: Installing Nginx & Certbot"
# ─────────────────────────────────────────────
apt-get install -y -qq nginx certbot python3-certbot-nginx
systemctl stop nginx 2>/dev/null || true
log_success "Nginx and Certbot installed."

# ─────────────────────────────────────────────
log_step "Step 12: Obtaining SSL certificate (Let's Encrypt)"
# ─────────────────────────────────────────────
log_info "Requesting certificate for: ${N8N_DOMAIN}"
certbot certonly \
  --standalone \
  --non-interactive \
  --agree-tos \
  --register-unsafely-without-email \
  -d "${N8N_DOMAIN}"
log_success "SSL certificate obtained."

# ─────────────────────────────────────────────
log_step "Step 13: Configuring Nginx reverse proxy"
# ─────────────────────────────────────────────
cat > /etc/nginx/sites-available/n8n <<NGINXEOF
server {
    listen 80;
    server_name ${N8N_DOMAIN};
    return 301 https://\$host\$request_uri;
}

server {
    listen 443 ssl;
    server_name ${N8N_DOMAIN};

    ssl_certificate     /etc/letsencrypt/live/${N8N_DOMAIN}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${N8N_DOMAIN}/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_ciphers         HIGH:!aNULL:!MD5;

    location / {
        proxy_pass         http://127.0.0.1:5678;
        proxy_http_version 1.1;
        proxy_set_header   Upgrade \$http_upgrade;
        proxy_set_header   Connection "upgrade";
        proxy_set_header   Host \$host;
        proxy_set_header   X-Real-IP \$remote_addr;
        proxy_set_header   X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header   X-Forwarded-Proto https;
        proxy_cache_bypass \$http_upgrade;
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
    }
}
NGINXEOF

ln -sf /etc/nginx/sites-available/n8n /etc/nginx/sites-enabled/n8n
rm -f /etc/nginx/sites-enabled/default
nginx -t
systemctl enable --now nginx
log_success "Nginx configured and started."

# ─────────────────────────────────────────────
log_step "Step 14: Registering SSL auto-renew cron"
# ─────────────────────────────────────────────
SSL_CRON="0 3 1 * * certbot renew --quiet --deploy-hook 'systemctl reload nginx'"
(
  set +eo pipefail
  EXISTING=$(crontab -l 2>/dev/null || true)
  if echo "${EXISTING}" | grep -q "certbot renew"; then
    log_warn "SSL renew cron already registered — skipped."
  else
    (echo "${EXISTING}"; echo "${SSL_CRON}") | crontab -
    log_success "SSL auto-renew cron registered: 1st of every month at 03:00 AM."
  fi
) || true

# ─────────────────────────────────────────────
log_step "Step 15: Starting n8n services"
# ─────────────────────────────────────────────
docker compose -f "${PROJECT_DIR}/compose.yaml" --env-file "${PROJECT_DIR}/.env" up -d
log_success "All services started."

echo ""
echo -e "${BOLD}${GREEN}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}${GREEN}║         n8n is up and running                            ║${NC}"
echo -e "${BOLD}${GREEN}╚══════════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "  🌐 URL:         ${CYAN}https://${N8N_DOMAIN}${NC}"
echo -e "  🔒 SSL:         ${CYAN}Let's Encrypt (auto-renew enabled)${NC}"
echo -e "  📁 Project:     ${CYAN}${PROJECT_DIR}${NC}"
echo -e "  🔑 Secrets:     ${CYAN}${PROJECT_DIR}/.env${NC}"
echo -e "  💾 Backups:     ${CYAN}${BACKUP_DIR} (disabled by default)${NC}"
echo -e "  🕐 Timezone:    ${CYAN}${DETECTED_TZ}${NC}"
echo -e "  🔄 Auto-Update: ${CYAN}Every day at 03:00 AM${NC}"
echo ""
echo -e "${BOLD}Docker Containers:${NC}"
echo -e "  n8n App:     ${CYAN}n8n_app${NC}"
echo -e "  Database:    ${CYAN}n8n_postgres${NC}"
echo -e "  Runner:      ${CYAN}n8n_runner${NC}"
echo ""
echo -e "${BOLD}Backup Management:${NC}"
echo -e "  Enable:      ${CYAN}bash ${PROJECT_DIR}/backup-manager.sh enable${NC}"
echo -e "  Disable:     ${CYAN}bash ${PROJECT_DIR}/backup-manager.sh disable${NC}"
echo -e "  Status:      ${CYAN}bash ${PROJECT_DIR}/backup-manager.sh status${NC}"
echo -e "  Run now:     ${CYAN}bash ${PROJECT_DIR}/backup-manager.sh now${NC}"
echo ""
echo -e "${BOLD}Useful commands:${NC}"
echo -e "  Logs:          ${CYAN}docker compose -f ${PROJECT_DIR}/compose.yaml logs -f${NC}"
echo -e "  Stop:          ${CYAN}docker compose -f ${PROJECT_DIR}/compose.yaml stop${NC}"
echo -e "  Manual Update: ${CYAN}bash ${PROJECT_DIR}/auto-update.sh${NC}"
echo -e "  Update Logs:   ${CYAN}tail -f /var/log/n8n-autoupdate.log${NC}"
echo -e "  Backup Logs:   ${CYAN}tail -f /var/log/n8n-backup.log${NC}"
echo -e "  Cron Status:   ${CYAN}crontab -l${NC}"
echo ""