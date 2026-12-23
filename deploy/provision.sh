#!/usr/bin/env bash
# Set up an Ubuntu 24.04 LTS server to host the Climate ReAssemblies site
# with nginx and PHP-FPM, deploying itself from GitHub. See deploy/README.md.
#
# Run as root from a clone of the repository; safe to run again:
#
#   sudo SERVER_NAME=example.org LETSENCRYPT_EMAIL=you@example.org ./deploy/provision.sh
#
# Settings (environment variables). Those marked * are saved in
# /etc/climate-reassemblies/deploy.conf and reused when the script runs again.
#   SERVER_NAME*        Host name(s) of the site, space-separated; the first is
#                       the main one. Required on the first run.
#   LETSENCRYPT_EMAIL*  Get a Let's Encrypt certificate, registered to this
#                       address. Leave unset to skip, or to use your own:
#   TLS_CERT_FILE*      Certificate chain and private key to use for HTTPS.
#   TLS_KEY_FILE*       Default: Let's Encrypt's files for the first host name.
#   REBOOT_TIME*        When to reboot after updates that need it, if
#                       CONFIGURE_UPDATES is "yes". Default 04:00.
#   KEEP_RELEASES*      Releases to keep for rolling back. Default 5.
#   REPO_URL*           Public Git repository to deploy from.
#                       Default https://github.com/rcgsheffield/climate-reassemblies.git
#   DEPLOY_BRANCH*      Branch to deploy. Default production.
#   DATA_DIR*           Where content, accounts and thumbnails are kept, e.g. a
#                       folder on a separate data disk, which must be mounted.
#                       Default /srv/climate-reassemblies/shared.
#   BACKUP_DIR*         Where nightly backups go, best on a different disk from
#                       DATA_DIR. Default /var/backups/climate-reassemblies.
#   KEEP_BACKUPS*       Nightly backups to keep. Default 14.
#   CONFIGURE_UPDATES*  "yes" to upgrade packages now, install updates every
#                       night and reboot when needed. Default "no": for servers
#                       whose operating system someone else looks after.
#   UPGRADE_PACKAGES    Upgrade installed packages now. Default: the same as
#                       CONFIGURE_UPDATES.
#   CONFIGURE_FIREWALL* "yes" to set up ufw and fail2ban. Default "no", as above.
set -euo pipefail

APP=climate-reassemblies
CONFIG_DIR="/etc/$APP"
CONFIG_FILE="$CONFIG_DIR/deploy.conf"
APP_ROOT="/srv/$APP"
# The PHP version in Ubuntu 24.04, which gets security updates from Ubuntu
PHP_VERSION=8.3
PHP_FPM_SERVICE="php$PHP_VERSION-fpm"
# Runs deployments, and owns the releases
DEPLOY_USER=deploy
# Runs PHP, and owns the files Kirby writes
PHP_USER="$APP"
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEMPLATES="$REPO_DIR/deploy"

log() { printf '\n==> %s\n' "$*"; }
die() { echo "error: $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "run this script as root (sudo)"
# shellcheck source=/dev/null
source /etc/os-release
[[ "$ID" == ubuntu && "$VERSION_ID" == 24.04 ]] \
  || echo "warning: written for Ubuntu 24.04, this is $PRETTY_NAME" >&2

# Saved settings, overridden by the environment
env_server_name="${SERVER_NAME:-}"
env_email="${LETSENCRYPT_EMAIL:-}"
env_cert="${TLS_CERT_FILE:-}"
env_key="${TLS_KEY_FILE:-}"
env_reboot="${REBOOT_TIME:-}"
env_keep="${KEEP_RELEASES:-}"
env_repo="${REPO_URL:-}"
env_branch="${DEPLOY_BRANCH:-}"
env_data="${DATA_DIR:-}"
env_backup="${BACKUP_DIR:-}"
env_keep_backups="${KEEP_BACKUPS:-}"
env_updates="${CONFIGURE_UPDATES:-}"
env_firewall="${CONFIGURE_FIREWALL:-}"
if [[ -f "$CONFIG_FILE" ]]; then
  # shellcheck source=/dev/null
  source "$CONFIG_FILE"
fi
SERVER_NAME="${env_server_name:-${SERVER_NAME:-}}"
LETSENCRYPT_EMAIL="${env_email:-${LETSENCRYPT_EMAIL:-}}"
REBOOT_TIME="${env_reboot:-${REBOOT_TIME:-04:00}}"
KEEP_RELEASES="${env_keep:-${KEEP_RELEASES:-5}}"
saved_data="${DATA_DIR:-}"
DATA_DIR="${env_data:-${DATA_DIR:-$APP_ROOT/shared}}"
BACKUP_DIR="${env_backup:-${BACKUP_DIR:-/var/backups/$APP}}"
KEEP_BACKUPS="${env_keep_backups:-${KEEP_BACKUPS:-14}}"
CONFIGURE_UPDATES="${env_updates:-${CONFIGURE_UPDATES:-no}}"
CONFIGURE_FIREWALL="${env_firewall:-${CONFIGURE_FIREWALL:-no}}"
UPGRADE_PACKAGES="${UPGRADE_PACKAGES:-$CONFIGURE_UPDATES}"
REPO_URL="${env_repo:-${REPO_URL:-https://github.com/rcgsheffield/climate-reassemblies.git}}"
DEPLOY_BRANCH="${env_branch:-${DEPLOY_BRANCH:-production}}"

[[ -n "$SERVER_NAME" ]] || die "set SERVER_NAME to the site's host name"
[[ "$SERVER_NAME" =~ ^[A-Za-z0-9.\ -]+$ ]] || die "SERVER_NAME has unexpected characters"
[[ "$REBOOT_TIME" =~ ^[0-2][0-9]:[0-5][0-9]$ ]] || die "REBOOT_TIME must look like 04:00"
[[ "$KEEP_RELEASES" =~ ^[1-9][0-9]*$ ]] || die "KEEP_RELEASES must be a positive number"
[[ "$KEEP_BACKUPS" =~ ^[1-9][0-9]*$ ]] || die "KEEP_BACKUPS must be a positive number"
for dir in "$DATA_DIR" "$BACKUP_DIR"; do
  [[ "$dir" =~ ^/[A-Za-z0-9._/-]+$ ]] || die "'$dir' must be an absolute path without spaces"
done
for setting in "$CONFIGURE_UPDATES" "$CONFIGURE_FIREWALL"; do
  [[ "$setting" == yes || "$setting" == no ]] || die "CONFIGURE_* settings must be yes or no"
done
# Otherwise the site would switch to a fresh copy of the content from Git
[[ -z "$saved_data" || "$saved_data" == "$DATA_DIR" || -d "$DATA_DIR/content" ]] \
  || die "DATA_DIR was $saved_data: copy it to $DATA_DIR first (see deploy/README.md)"
PRIMARY_HOST="${SERVER_NAME%% *}"
own_cert="${env_cert:-${TLS_CERT_FILE:-}}"
own_key="${env_key:-${TLS_KEY_FILE:-}}"
TLS_CERT_FILE="${own_cert:-/etc/letsencrypt/live/$PRIMARY_HOST/fullchain.pem}"
TLS_KEY_FILE="${own_key:-/etc/letsencrypt/live/$PRIMARY_HOST/privkey.pem}"

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

# Wait for automatic updates that are already running, rather than failing
apt_get() { apt-get -o DPkg::Lock::Timeout=900 "$@"; }

log "Installing packages"
apt_get update -q
if [[ "$UPGRADE_PACKAGES" == yes ]]; then
  apt_get -yq -o Dpkg::Options::=--force-confold full-upgrade
fi
apt_get install -yq --no-install-recommends \
  nginx \
  "php$PHP_VERSION-fpm" "php$PHP_VERSION-curl" "php$PHP_VERSION-gd" \
  "php$PHP_VERSION-intl" "php$PHP_VERSION-mbstring" "php$PHP_VERSION-xml" \
  "php$PHP_VERSION-zip" \
  certbot python3-certbot-nginx curl git rsync
[[ "$CONFIGURE_UPDATES" == no ]] \
  || apt_get install -yq --no-install-recommends unattended-upgrades apt-listchanges needrestart
[[ "$CONFIGURE_FIREWALL" == no ]] || apt_get install -yq --no-install-recommends ufw fail2ban

log "Saving settings in $CONFIG_FILE"
install -d -m 755 "$CONFIG_DIR"
{
  echo "# Written by deploy/provision.sh. Edit, then run it again to apply."
  printf 'SERVER_NAME=%q\n' "$SERVER_NAME"
  printf 'LETSENCRYPT_EMAIL=%q\n' "$LETSENCRYPT_EMAIL"
  # Empty for Let's Encrypt, whose path depends on SERVER_NAME
  printf 'TLS_CERT_FILE=%q\n' "$own_cert"
  printf 'TLS_KEY_FILE=%q\n' "$own_key"
  printf 'REBOOT_TIME=%q\n' "$REBOOT_TIME"
  printf 'KEEP_RELEASES=%q\n' "$KEEP_RELEASES"
  printf 'REPO_URL=%q\n' "$REPO_URL"
  printf 'DEPLOY_BRANCH=%q\n' "$DEPLOY_BRANCH"
  printf 'DATA_DIR=%q\n' "$DATA_DIR"
  printf 'BACKUP_DIR=%q\n' "$BACKUP_DIR"
  printf 'KEEP_BACKUPS=%q\n' "$KEEP_BACKUPS"
  printf 'CONFIGURE_UPDATES=%q\n' "$CONFIGURE_UPDATES"
  printf 'CONFIGURE_FIREWALL=%q\n' "$CONFIGURE_FIREWALL"
  printf 'APP_ROOT=%q\n' "$APP_ROOT"
  printf 'PHP_FPM_SERVICE=%q\n' "$PHP_FPM_SERVICE"
} > "$CONFIG_FILE.tmp"
chmod 644 "$CONFIG_FILE.tmp"
mv "$CONFIG_FILE.tmp" "$CONFIG_FILE"

if [[ "$CONFIGURE_UPDATES" == yes ]]; then
  log "Configuring automatic updates"
  sed "s/@REBOOT_TIME@/$REBOOT_TIME/" "$TEMPLATES/system/52climate-reassemblies-upgrades" \
    > /etc/apt/apt.conf.d/52climate-reassemblies-upgrades
  install -D -m 644 "$TEMPLATES/system/needrestart.conf" \
    /etc/needrestart/conf.d/50-climate-reassemblies.conf
  # Install updates in the early morning, so that a reboot, if one is needed,
  # happens at REBOOT_TIME the same night
  install -d /etc/systemd/system/apt-daily-upgrade.timer.d
  cat > /etc/systemd/system/apt-daily-upgrade.timer.d/50-climate-reassemblies.conf <<'EOF'
[Timer]
OnCalendar=
OnCalendar=*-*-* 02:00
RandomizedDelaySec=30m
EOF
  systemctl daemon-reload
  systemctl enable --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer
fi

log "Creating users"
if ! id "$PHP_USER" &> /dev/null; then
  useradd --system --user-group --no-create-home --home-dir /nonexistent \
    --shell /usr/sbin/nologin "$PHP_USER"
fi
if ! id "$DEPLOY_USER" &> /dev/null; then
  useradd --system --user-group --create-home --shell /usr/sbin/nologin "$DEPLOY_USER"
fi

log "Creating $APP_ROOT and $DATA_DIR"
install -d -o "$DEPLOY_USER" -g "$DEPLOY_USER" -m 755 "$APP_ROOT" "$APP_ROOT/releases"
install -d -o root -g root -m 755 "$DATA_DIR" "$DATA_DIR/site"
# Written by PHP. Only media/ is served by nginx directly.
install -d -o "$PHP_USER" -g "$PHP_USER" -m 755 "$DATA_DIR/media"
install -d -o "$PHP_USER" -g "$PHP_USER" -m 750 \
  "$DATA_DIR/content" "$DATA_DIR/site/accounts" "$DATA_DIR/site/cache" \
  "$DATA_DIR/site/sessions" "$DATA_DIR/site/config"

if [[ -z "$(find "$DATA_DIR/content" -mindepth 1 -print -quit)" ]]; then
  log "Copying content from $REPO_DIR/content"
  cp -a "$REPO_DIR/content/." "$DATA_DIR/content/"
  chown -R "$PHP_USER:$PHP_USER" "$DATA_DIR/content"
else
  echo "$DATA_DIR/content already has content: leaving it alone"
fi

log "Configuring PHP-FPM"
sed "s/@PHP_VERSION@/$PHP_VERSION/" "$TEMPLATES/php/climate-reassemblies.conf" \
  > "/etc/php/$PHP_VERSION/fpm/pool.d/$APP.conf"
"php-fpm$PHP_VERSION" -t
# Don't start PHP without the disk that holds the content
install -d "/etc/systemd/system/$PHP_FPM_SERVICE.service.d"
printf '[Unit]\nRequiresMountsFor=%s\n' "$DATA_DIR" \
  > "/etc/systemd/system/$PHP_FPM_SERVICE.service.d/50-$APP.conf"
systemctl daemon-reload
systemctl enable "$PHP_FPM_SERVICE"
systemctl restart "$PHP_FPM_SERVICE"

write_nginx_site() {
  local site="/etc/nginx/sites-available/$APP"
  if [[ -f "$TLS_CERT_FILE" && -f "$TLS_KEY_FILE" ]]; then
    cat > "$site" <<EOF
# Written by deploy/provision.sh
server {
    listen 80;
    listen [::]:80;
    server_name $SERVER_NAME;

    # Certbot's nginx plugin answers certificate challenges before this
    return 301 https://\$host\$request_uri;
}

server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name $SERVER_NAME;

    ssl_certificate $TLS_CERT_FILE;
    ssl_certificate_key $TLS_KEY_FILE;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_cache shared:SSL:10m;
    ssl_session_timeout 1d;

    add_header Strict-Transport-Security "max-age=31536000" always;

    include snippets/$APP.conf;
}
EOF
  else
    cat > "$site" <<EOF
# Written by deploy/provision.sh. Serves HTTP only until there is a certificate.
server {
    listen 80;
    listen [::]:80;
    server_name $SERVER_NAME;

    include snippets/$APP.conf;
}
EOF
  fi
  ln -sfn "$site" "/etc/nginx/sites-enabled/$APP"
  nginx -t
  systemctl reload nginx
}

log "Configuring nginx"
sed "s|@APP_ROOT@|$APP_ROOT|g" "$TEMPLATES/nginx/$APP.conf" > "/etc/nginx/snippets/$APP.conf"
rm -f /etc/nginx/sites-enabled/default
systemctl enable --now nginx
write_nginx_site

if [[ -n "$LETSENCRYPT_EMAIL" && ! -f "$TLS_CERT_FILE" ]]; then
  log "Getting a Let's Encrypt certificate"
  domains=()
  for host in $SERVER_NAME; do domains+=(-d "$host"); done
  # certonly: the nginx plugin answers the challenge without editing the
  # configuration. Certbot's timer renews the certificate and reloads nginx.
  certbot certonly --nginx --non-interactive --agree-tos --email "$LETSENCRYPT_EMAIL" \
    --cert-name "$PRIMARY_HOST" --deploy-hook 'systemctl reload nginx' "${domains[@]}"
  write_nginx_site
fi

log "Installing the deploy commands"
install -m 755 "$TEMPLATES/bin/$APP-deploy" "$TEMPLATES/bin/$APP-update" \
  "$TEMPLATES/bin/$APP-backup" /usr/local/bin/
sudoers="/etc/sudoers.d/$APP-deploy"
echo "$DEPLOY_USER ALL=(root) NOPASSWD: /usr/bin/systemctl reload $PHP_FPM_SERVICE" > "$sudoers.tmp"
chmod 440 "$sudoers.tmp"
visudo -cqf "$sudoers.tmp"
mv "$sudoers.tmp" "$sudoers"

if [[ "$CONFIGURE_FIREWALL" == yes ]]; then
  log "Configuring the firewall"
  # Allow the port(s) SSH listens on, so enabling the firewall can't lock us out
  for port in $(sshd -T 2> /dev/null | awk '$1 == "port" { print $2 }'); do
    ufw allow "$port/tcp" comment SSH
  done
  ufw allow 80/tcp comment HTTP
  ufw allow 443/tcp comment HTTPS
  ufw --force enable
  systemctl enable --now fail2ban
fi

if [[ ! -L "$APP_ROOT/current" ]]; then
  log "Deploying the checked-out commit"
  git_repo=(git -c "safe.directory=$REPO_DIR" -C "$REPO_DIR")
  "${git_repo[@]}" archive --format=tar.gz HEAD \
    | sudo -u "$DEPLOY_USER" "/usr/local/bin/$APP-deploy" deploy "$("${git_repo[@]}" rev-parse HEAD)"
fi

log "Turning on automatic deployment and backups"
install -m 644 "$TEMPLATES/system/$APP-update.service" "$TEMPLATES/system/$APP-update.timer" \
  "$TEMPLATES/system/$APP-backup.service" "$TEMPLATES/system/$APP-backup.timer" \
  /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now "$APP-update.timer" "$APP-backup.timer"

log "Done"
if [[ -f "$TLS_CERT_FILE" ]]; then
  echo "The site is at https://$PRIMARY_HOST/"
else
  echo "The site is at http://$PRIMARY_HOST/ (no HTTPS certificate yet)"
fi
echo "Settings: $CONFIG_FILE"
echo "Deploy status: sudo -u $DEPLOY_USER /usr/local/bin/$APP-deploy status"
